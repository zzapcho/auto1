#!/usr/bin/env bash
# Read-only inventory for N100, Raspberry Pi and AMD Linux hosts.
# No package install, sudo, service changes, network scans or credential collection.
set -uo pipefail
umask 077
export LC_ALL=C
VERSION=1.0.0

usage() {
  cat <<'HELP'
Usage: bash server-audit.sh [--local-only] [--pi USER@HOST|skip]
                            [--amd USER@HOST|skip]
Examples:
  bash server-audit.sh
  bash server-audit.sh --pi pi@192.168.45.100 --amd agent@192.168.45.50
  bash server-audit.sh --local-only

Runs on N100 and optionally inventories Pi and AMD via SSH.
SSH may prompt for host-key verification and password on the terminal.
No sudo required. Restricted checks are reported as unavailable.
Reports are saved in a private directory in the current working directory.
HELP
}

collect() {
  export LC_ALL=C
  local node="${1:-node}" p x
  section() { printf '\n--- %s ---\n' "$*"; }
  run() {
    printf '\n$ %s\n' "$*"
    if ! command -v "$1" >/dev/null 2>&1; then
      printf '[unavailable: %s]\n' "$1"; return 0
    fi
    if command -v timeout >/dev/null 2>&1; then
      timeout 12s "$@" 2>&1 || printf '[check failed, timed out, or permission denied]\n'
    else
      "$@" 2>&1 || printf '[check failed or permission denied]\n'
    fi
  }

  printf '\n========== %s ==========' "$node"
  printf '\nCollected UTC: '; date -u +'%Y-%m-%dT%H:%M:%SZ'
  section "System"
  run hostname
  run uname -srmo
  if [ -r /etc/os-release ]; then grep -E '^(PRETTY_NAME|VERSION_ID|ID)=' /etc/os-release; fi
  run uptime
  run id
  run systemd-detect-virt
  section "CPU, RAM, virtualization"
  run lscpu
  run free -h
  printf '\nKVM: '
  if [ -e /dev/kvm ]; then
    ls -l /dev/kvm
    [ -r /dev/kvm ] && [ -w /dev/kvm ] && echo 'Current user can access /dev/kvm' || echo 'Current user cannot access /dev/kvm'
  else
    echo '/dev/kvm not present (may be missing support or kernel module)'
  fi
  if [ -r /proc/cpuinfo ]; then
    grep -m1 -E 'flags.* (vmx|svm)( |$)' /proc/cpuinfo >/dev/null && echo 'CPU virtualization flag detected' || echo 'x86 virtualization flag not detected'
  fi
  if [ -r /proc/device-tree/model ]; then
    printf 'Board: '; tr -d '\000' </proc/device-tree/model; printf '\n'
  fi
  section "Storage and temperatures"
  run lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS
  run df -hT -x tmpfs -x devtmpfs
  for p in /sys/class/thermal/thermal_zone*; do
    [ -r "$p/temp" ] || continue
    printf '%s: ' "$(cat "$p/type" 2>/dev/null || echo sensor)"
    awk '{printf "%.1f C\n", $1/1000}' "$p/temp"
  done
  if command -v sensors >/dev/null 2>&1; then run sensors; fi
  section "Network (no changes)"
  run ip -br link
  run ip -br addr
  run ip route
  run ip -6 route
  if command -v lspci >/dev/null 2>&1; then
    printf '\nPCI network/GPU controllers and drivers:\n'
    lspci -nnk | grep -iE -A3 'Ethernet controller|Network controller|VGA compatible controller|Display controller|3D controller' || true
  fi
  for p in /sys/class/net/*; do
    [ -e "$p" ] || continue
    printf '\n%s: ' "${p##*/}"
    for x in operstate carrier speed duplex; do
      if [ -r "$p/$x" ]; then
        printf '%s=%s ' "$x" "$(cat "$p/$x" 2>/dev/null || echo unknown)"
      fi
    done
    printf '\n'
    if [ -e "$p/device/driver" ]; then
      printf 'driver=%s\n' "$(basename "$(readlink "$p/device/driver")")"
    fi
  done
  if command -v nmcli >/dev/null 2>&1; then run nmcli -t -f DEVICE,TYPE,STATE device status; fi
  if command -v networkctl >/dev/null 2>&1; then run networkctl list --no-pager; fi
  run ss -lntu
  section "Services and packages"
  run systemctl list-units --type=service --state=running --no-pager --no-legend
  run systemctl list-unit-files --type=service --state=enabled --no-pager --no-legend
  run systemctl --failed --no-pager --no-legend
  run systemctl list-timers --all --no-pager --no-legend
  if command -v dpkg-query >/dev/null 2>&1; then
    printf '\nRelevant installed packages:\n'
    dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Abbrev}\n' 2>/dev/null | grep -Ei '^(openssh|tailscale|docker|containerd|podman|qemu|libvirt|virtinst|cloud-init|network-manager|firmware-|git[[:space:]]|python3[[:space:]]|nodejs[[:space:]]|npm[[:space:]]|java|openjdk|nginx|caddy|apache2|ufw|nftables|wireguard|curl[[:space:]]|wget[[:space:]])' | grep -F $'\tii' || true
  fi
  for x in ssh curl wget git python3 node npm java qemu-system-x86_64 virsh virt-install docker podman tailscale; do
    printf '%-22s %s\n' "$x" "$(command -v "$x" 2>/dev/null || echo not-installed)"
  done
  section "Existing workload inventory (metadata only)"
  if command -v tailscale >/dev/null 2>&1; then run tailscale ip; fi
  if command -v docker >/dev/null 2>&1; then
    run docker ps -a --format '{{.Names}}  {{.Image}}  {{.Status}}  {{.Ports}}'
    run docker volume ls --format '{{.Name}}'
  fi
  if command -v podman >/dev/null 2>&1; then
    run podman ps -a --format '{{.Names}}  {{.Image}}  {{.Status}}'
  fi
  if command -v virsh >/dev/null 2>&1; then
    run virsh -r -c qemu:///system list --all
  fi
  printf '\nKnown possible migration directories (existence only):\n'
  for p in /opt /srv /var/lib/docker /var/lib/containers /var/lib/libvirt /var/lib/tailscale /var/lib/odama /var/lib/odamaa /var/lib/minecraft /var/lib/velocity /etc/tailscale /etc/odama /etc/odamaa /etc/nginx /etc/caddy /etc/letsencrypt /etc/wireguard /etc/systemd/system "$HOME/minecraft" "$HOME/velocity" "$HOME/odama" "$HOME/odamaa" "$HOME/mc-proxy"; do
    [ -d "$p" ] || continue
    printf '%s\n' "$p"
  done
  printf '\nTop-level workload directories (names only):\n'
  for p in /opt /srv; do
    [ -d "$p" ] && find "$p" -mindepth 1 -maxdepth 1 -type d -printf '%p\n' 2>/dev/null | head -80
  done
  section "Audit coverage"
  printf '%s\n' 'No secrets, environment variables, credential files, service contents, process command lines or raw logs collected.'
  printf '%s\n' 'No elevated commands were run. Root-only workloads may require later manual inspection.'
  return 0
}

pi_target=''
amd_target=''
local_only=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --local-only) local_only=1; shift ;;
    --pi|--amd)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      if [ "$1" = --pi ]; then pi_target="$2"; else amd_target="$2"; fi
      shift 2 ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

valid_target() {
  [[ "$1" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*@[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]
}
prompt_target() {
  local label="$1" default="$2" answer=''
  if [ -t 0 ]; then
    printf '%s SSH target (user@host; %s; skip to omit): ' "$label" "$default" >&2
    IFS= read -r answer || answer=skip
    printf '%s' "${answer:-$default}"
  else
    printf '%s' skip
  fi
}
if [ "$local_only" -eq 0 ]; then
  [ -n "$pi_target" ] || pi_target="$(prompt_target Pi pi@192.168.45.100)"
  [ -n "$amd_target" ] || amd_target="$(prompt_target AMD skip)"
else
  pi_target=skip; amd_target=skip
fi
for target in "$pi_target" "$amd_target"; do
  [ "$target" = skip ] || valid_target "$target" || {
    printf 'Invalid SSH target (expected user@hostname or user@IPv4): %s\n' "$target" >&2
    exit 2
  }
done

report_dir="$(mktemp -d "./server-audit-$(date +%Y%m%d-%H%M%S)-XXXXXX")" || exit 1
report="$report_dir/report.txt"
: > "$report" || exit 1
chmod 600 "$report"
printf 'Server audit %s\nReport: %s\n' "$VERSION" "$report" | tee -a "$report"
collect N100 2>&1 | tee -a "$report"

remote_collect() {
  local label="$1" target="$2" rc
  if [ "$target" = skip ]; then
    printf '\n[%s skipped]\n' "$label" | tee -a "$report"; return 0
  fi
  if ! command -v ssh >/dev/null 2>&1; then
    printf '\n[%s: SSH client not installed]\n' "$label" | tee -a "$report"; return 1
  fi
  printf '\nConnecting to %s (%s). Verify new host keys before trusting.\n' "$label" "$target" | tee -a "$report"
  # Passwords are entered directly into SSH's controlling terminal, never read by this script.
  { declare -f collect; printf '\ncollect %s\n' "$label"; } |
    ssh -T -o ConnectTimeout=8 -o ConnectionAttempts=1 -o ServerAliveInterval=10 \
      -o ServerAliveCountMax=2 -o NumberOfPasswordPrompts=2 -o StrictHostKeyChecking=ask \
      -o ForwardAgent=no -o ClearAllForwardings=yes -- "$target" 'bash -s' 2>&1 |
    tee -a "$report"
  rc=${PIPESTATUS[1]}
  if [ "$rc" -ne 0 ]; then
    printf '[%s: SSH/remote collector failed, exit %s]\n' "$label" "$rc" | tee -a "$report"; return 1
  fi
  printf '[%s: remote collection completed]\n' "$label" | tee -a "$report"
}
failures=0
remote_collect Pi "$pi_target" || failures=$((failures+1))
remote_collect AMD "$amd_target" || failures=$((failures+1))
printf '\nComplete. Remote connection/collection failures: %s\nReport: %s\n' "$failures" "$(realpath "$report")" | tee -a "$report"
printf 'Review report before sharing: it contains private network and system metadata.\n'
[ "$failures" -eq 0 ] || exit 1
