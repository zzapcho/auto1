#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C LANGUAGE=C
umask 077
die(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID == 0 && $(hostname -s) == n100 ]] || die "Run on N100 with sudo."
VM=cake-agent
OLD=cake-agent-original
NET=cake-isolated
MAC=52:54:00:ca:82:10
DIR=/var/lib/libvirt/images/cake-agent
OPERATOR=${SUDO_USER:-n100}
v(){ virsh -c qemu:///system "$@"; }
ctl(){ runuser -u "$OPERATOR" -- /usr/local/bin/cakectl "$@"; }
exec 9>/run/lock/cake-vm-repair.lock
flock -n 9 || die "Another repair is running."
systemctl is-active --quiet cake-guard || die "Isolation service inactive."
nft list table inet cake_guard >/dev/null || die "Isolation firewall missing."
systemctl is-active --quiet cake-broker || die "Broker inactive."
v net-list --name | grep -Fx "$NET" >/dev/null || die "Isolated network inactive."
v net-dumpxml "$NET" | python3 -c 'import xml.etree.ElementTree as E,sys; r=E.parse(sys.stdin).getroot(); assert r.find("forward") is None and r.find("bridge").get("name")=="virbr-cake" and any(x.get("address")=="10.231.82.1" for x in r.findall("ip"))' || die "Unexpected network definition."
v dominfo "$OLD" >/dev/null || die "Preserved original domain missing."
if v list --name | grep -Fx "$VM" >/dev/null; then die "Replacement is already running. Run cakectl status instead."; fi
if v list --name | grep -Fx "$OLD" >/dev/null; then die "Preserved original is running."; fi
v autostart "$OLD" --disable
ctl status | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["provider"]=="codex" and s["api_configured"] and str(s["paused"])=="1" and s["guest_last_poll_age_s"] is None and not any(j["status"]=="running" for j in s["jobs"])' || die "Queue is not in expected paused recovery state."
for f in root.qcow2 seed.iso root-repair.qcow2 seed-repair.iso; do
 [[ -f "$DIR/$f" && ! -L "$DIR/$f" ]] || die "Missing file: $f"
done
qemu-img check "$DIR/root-repair.qcow2"
echo "==> Preserving original XML and disconnecting its virtual NIC"
BACKUP="$DIR/original-before-nic-detach.xml"
if [[ ! -e "$BACKUP" ]]; then
 v dumpxml "$OLD" --inactive > "$BACKUP.tmp"
 mv "$BACKUP.tmp" "$BACKUP"
fi
v dumpxml "$OLD" --inactive | python3 -c 'import sys,xml.etree.ElementTree as E; r=E.parse(sys.stdin).getroot(); d=r.findall("./devices/interface"); assert len(d)<=1; assert not d or (d[0].find("mac").get("address")=="52:54:00:ca:82:10" and d[0].find("source").get("network")=="cake-isolated"); assert any(x.get("file")=="/var/lib/libvirt/images/cake-agent/root.qcow2" for x in r.findall("./devices/disk/source")); print(len(d))' > /dev/null || die "Original layout unexpected."
if v dumpxml "$OLD" --inactive | python3 -c 'import sys,xml.etree.ElementTree as E; sys.exit(0 if E.parse(sys.stdin).getroot().find("./devices/interface") is not None else 1)'; then
 v detach-interface "$OLD" network --mac "$MAC" --config
fi
v dumpxml "$OLD" --inactive | python3 -c 'import sys,xml.etree.ElementTree as E; assert not E.parse(sys.stdin).getroot().findall("./devices/interface")' || die "Original NIC not detached."
echo "==> Preparing and checking replacement XML"
TMP=$(mktemp -d /var/tmp/cake-boot.XXXXXX)
trap 'rm -rf -- "$TMP"' EXIT
if v dominfo "$VM" >/dev/null 2>&1; then
 v dumpxml "$VM" --inactive > "$TMP/initial.xml"
else
 virt-install --connect qemu:///system --name "$VM" --memory 4096 --vcpus 2 \
  --os-variant generic --import --graphics none --noautoconsole \
  --machine q35 --boot uefi --console pty,target.type=virtio \
  --disk "path=$DIR/root-repair.qcow2,format=qcow2,bus=virtio" \
  --disk "path=$DIR/seed-repair.iso,device=cdrom" \
  --network "network=$NET,mac=$MAC,model=virtio" \
  --print-xml --dry-run > "$TMP/initial.xml"
fi
python3 - "$TMP/initial.xml" "$TMP/fixed.xml" <<'PY'
import xml.etree.ElementTree as E, sys
r=E.parse(sys.argv[1])
root=r.getroot()
assert root.findtext("name")=="cake-agent"
d=root.find("devices")
assert d is not None
assert not d.findall("hostdev") and not d.findall("filesystem")
n=d.findall("interface")
assert len(n)==1 and n[0].get("type")=="network" and n[0].find("source").get("network")=="cake-isolated" and n[0].find("mac").get("address")=="52:54:00:ca:82:10"
paths={x.get("file") for x in d.findall("disk/source")}
assert paths=={"/var/lib/libvirt/images/cake-agent/root-repair.qcow2","/var/lib/libvirt/images/cake-agent/seed-repair.iso"}
assert len(d.findall("disk"))==2
for t in ("serial","console"):
    for x in d.findall(t):
        d.remove(x)
console=E.SubElement(d,"console",{"type":"pty"})
E.SubElement(console,"target",{"type":"virtio","port":"0"})
os=root.find("os")
assert os.get("firmware")=="efi" or (os.find("loader") is not None and os.find("loader").get("type")=="pflash")
r.write(sys.argv[2],encoding="utf-8",xml_declaration=True)
PY
v define "$TMP/fixed.xml"
v start "$VM"
echo "==> Waiting for real guest heartbeat (up to 4 minutes)"
for i in {1..48}; do
 if ctl status | python3 -c 'import json,sys; a=json.load(sys.stdin).get("guest_last_poll_age_s"); sys.exit(0 if isinstance(a,int) and 0<=a<=30 else 1)'; then
  v autostart "$VM"
  ctl resume >/dev/null
  echo "SUCCESS: worker reached broker; original VM and disks preserved; queue resumed."
  ctl status
  exit 0
 fi
 if ((i%6==0)); then echo "Waiting: $((i*5)) seconds"; fi
 sleep 5
done
echo "NO HEARTBEAT: queue remains paused. Original VM and disks preserved."
v domstate "$VM" || true
v domiflist "$VM" || true
ip neigh show dev virbr-cake || true
ctl status || true
exit 1
