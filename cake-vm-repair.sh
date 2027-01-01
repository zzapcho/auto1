#!/usr/bin/env bash
# CAKE boot repair: preserves original domain, disks, broker, credentials and queue.
set -Eeuo pipefail
export LC_ALL=C LANGUAGE=C
umask 077
die(){ echo "ERROR: $*" >&2; exit 1; }
say(){ printf '\n==> %s\n' "$*"; }
[[ $EUID == 0 ]] || die "Run with sudo."
[[ $(hostname -s) == n100 ]] || die "Run on N100 only."
VM=cake-agent
OLD=cake-agent-original
NET=cake-isolated
MAC=52:54:00:ca:82:10
DIR=/var/lib/libvirt/images/cake-agent
IMAGE=debian-13-genericcloud-amd64.qcow2
OPERATOR=${SUDO_USER:-n100}
v(){ virsh -c qemu:///system "$@"; }
ctl(){ runuser -u "$OPERATOR" -- /usr/local/bin/cakectl "$@"; }
exec 9>/run/lock/cake-vm-repair.lock
flock -n 9 || die "Another repair is running."
for c in virsh virt-install qemu-img xorriso python3 nft; do command -v "$c" >/dev/null || die "Missing $c"; done
v dominfo "$VM" >/dev/null || die "Original VM missing."
if v dominfo "$OLD" >/dev/null 2>&1; then die "Original has already been preserved. Run cakectl status; do not repeat repair."; fi
for f in "$DIR/$IMAGE" "$DIR/verified.sha512" "$DIR/user-data" "$DIR/root.qcow2" "$DIR/seed.iso"; do
 [[ -f $f && ! -L $f ]] || die "Missing or unexpected file: $f"
done
for f in "$DIR/root-repair.qcow2" "$DIR/seed-repair.iso"; do [[ ! -e $f ]] || die "Repair file already exists: $f"; done
systemctl is-active --quiet cake-broker || die "Broker inactive."
systemctl is-active --quiet cake-guard || die "Isolation service inactive."
nft list table inet cake_guard >/dev/null || die "Isolation firewall missing."

v net-dumpxml "$NET" | python3 -c 'import xml.etree.ElementTree as E,sys; r=E.parse(sys.stdin).getroot(); assert r.find("forward") is None and r.find("bridge").get("name")=="virbr-cake" and any(x.get("address")=="10.231.82.1" for x in r.findall("ip"))' || die "Unexpected network definition."
v dumpxml "$VM" --inactive | python3 -c 'import xml.etree.ElementTree as E,sys; r=E.parse(sys.stdin).getroot(); d=r.findall("./devices/interface"); assert len(d)==1 and d[0].find("mac").get("address")=="52:54:00:ca:82:10" and d[0].find("source").get("network")=="cake-isolated"; assert any(x.get("file")=="/var/lib/libvirt/images/cake-agent/root.qcow2" for x in r.findall("./devices/disk/source"))' || die "VM does not match bootstrap layout."
status=$(ctl status)
initial=$(python3 -c 'import json,sys; s=json.load(sys.stdin); assert s.get("api_configured") and s.get("provider")=="codex"; assert "guest_last_poll_age_s" in s and s["guest_last_poll_age_s"] is None; assert not any(j["status"]=="running" for j in s["jobs"]); assert str(s["paused"]) in ("0","1"); print(s["paused"])' <<<"$status") || die "Unexpected state or worker already reached broker; no repair performed."
if ! v net-list --name | grep -Fx "$NET" >/dev/null; then
 say "Starting the existing isolated network (validated XML, firewall remains active)"
 v net-start "$NET" || die "Could not start isolated network."
fi
v net-list --name | grep -Fx "$NET" >/dev/null || die "Isolated network not active."
say "Checking cached Debian image"
(cd "$DIR"; sha512sum -c --strict verified.sha512)
[[ $(df --output=avail -B1 "$DIR" | tail -1) -gt 10737418240 ]] || die "Need at least 10 GiB free."
TMP=$(mktemp -d /var/tmp/cake-vm-repair.XXXXXX)
trap 'rm -rf -- "$TMP"' EXIT
say "Preparing independent replacement disk and NoCloud seed"
qemu-img convert -O qcow2 "$DIR/$IMAGE" "$TMP/root.qcow2"
qemu-img resize "$TMP/root.qcow2" 32G
install -m 600 "$DIR/user-data" "$TMP/user-data"
printf 'instance-id: cake-agent-repair-v2\nlocal-hostname: cake-agent\n' > "$TMP/meta-data"
cat > "$TMP/network-config" <<'YAML'
version: 2
ethernets:
  eth0:
    match:
      macaddress: "52:54:00:ca:82:10"
    set-name: eth0
    dhcp4: false
    dhcp6: false
    addresses:
      - 10.231.82.10/24
YAML
xorriso -as mkisofs -quiet -V cidata -J -r -o "$TMP/seed.iso" "$TMP/user-data" "$TMP/meta-data" "$TMP/network-config"
chown libvirt-qemu:libvirt-qemu "$TMP/root.qcow2"
chmod 600 "$TMP/root.qcow2"
chown root:libvirt-qemu "$TMP/seed.iso"
chmod 640 "$TMP/seed.iso"
# Keep files even on failure; never overwrite the original disk or ISO.
mv -n "$TMP/root.qcow2" "$DIR/root-repair.qcow2"
mv -n "$TMP/seed.iso" "$DIR/seed-repair.iso"
say "Pausing queue for the repair"
ctl pause >/dev/null
ctl status | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["guest_last_poll_age_s"] is None and not any(j["status"]=="running" for j in s["jobs"])' || die "Worker state changed; queue remains paused."
was_auto=0
if v list --all --autostart --name | grep -Fx "$VM" >/dev/null; then was_auto=1; fi
is_running(){ v list --name | grep -Fx "$1" >/dev/null; }
v autostart "$VM" --disable
if is_running "$VM"; then
 v shutdown "$VM" || true
 for i in {1..20}; do ! is_running "$VM" && break; sleep 1; done
 if is_running "$VM"; then
  echo "Original guest did not shut down; power off its VM only (disk retained)."
  v destroy "$VM"
 fi
fi
if ! v domrename "$VM" "$OLD"; then
 [[ $was_auto != 1 ]] || v autostart "$VM"
 v start "$VM" || true
 die "Could not preserve original definition; queue remains paused."
fi
say "Starting replacement with UEFI and virtio console"
# No host filesystem mount, host device passthrough, extra network, or public console.
if ! virt-install --connect qemu:///system --name "$VM" --memory 4096 --vcpus 2 \
 --os-variant generic --import --graphics none --noautoconsole \
 --machine q35 --boot uefi --serial none --console pty,target.type=virtio \
 --disk "path=$DIR/root-repair.qcow2,format=qcow2,bus=virtio" \
 --disk "path=$DIR/seed-repair.iso,device=cdrom" \
 --network "network=$NET,mac=$MAC,model=virtio"; then
 echo "Replacement start failed. Original VM and disks remain under $OLD; queue stays paused."
 echo "Send this output. Do not start both VMs (same MAC/IP)."
 exit 1
fi
say "Waiting up to 4 minutes for a real worker heartbeat"
for i in {1..48}; do
 if ctl status | python3 -c 'import json,sys; a=json.load(sys.stdin).get("guest_last_poll_age_s"); sys.exit(0 if isinstance(a,int) and 0<=a<=30 else 1)'; then
  v autostart "$VM"
  # Only resume if the system was not paused before the repair.
  if [[ $initial == 0 ]]; then ctl resume >/dev/null; fi
  say "SUCCESS: guest has contacted the broker. Existing queue preserved."
  ctl status
  exit 0
 fi
 if (( i % 6 == 0 )); then echo "Still waiting: $((i*5)) seconds"; fi
 sleep 5
done
say "NO HEARTBEAT: queue stays paused; original VM and all disks retained."
v domstate "$VM" || true
v domiflist "$VM" || true
ip neigh show dev virbr-cake || true
ctl status || true
echo "Send this output; do not start both VMs."
exit 1
