#!/usr/bin/env bash
# AUTO1 stage 2: run as root on DEV, after onboarding and phone setup.
# No business runs, no new external accounts, no automatic model loop.
set -Eeuo pipefail
export LC_ALL=C
umask 077
die(){ echo "ERROR: $*" >&2; exit 1; }
step(){ printf '\n=== %s ===\n' "$*"; }
[[ $EUID == 0 ]] || die "Run on DEV with sudo"
[[ $(hostname -s) == dev ]] || die "This is for DEV, not the AUTO1 guest"
exec 9>/run/lock/auto1-bootstrap.lock
flock -n 9 || die "Another AUTO1 setup is running"
install -d -m 0700 /var/log/auto1
exec > >(tee -a /var/log/auto1/stage2.log) 2>&1
V(){ virsh -c qemu:///system "$@"; }
S(){ ssh -i /var/lib/auto1/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o ForwardAgent=no -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/var/lib/auto1/known_hosts -o ConnectTimeout=5 agent@10.231.81.10 "$@"; }
STATE=/var/lib/auto1
IMG=/var/lib/libvirt/images/auto1
BACKUP=$IMG/stage2-backups
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
[[ -f $STATE/owned && -f $STATE/known_hosts ]] || die "Missing bootstrap ownership or SSH pin"
[[ $(V domstate auto1) == running ]] || die "Start AUTO1 manually first"
V domblklist auto1 --details | awk -v p="$IMG/root.qcow2" '$2=="disk" && $4==p {ok=1} END{exit !ok}' || die "Unexpected guest disk"
nft list table inet auto1_guard >/dev/null
nft list table inet auto1_web >/dev/null
systemctl is-active --quiet auto1-firewall.service
systemctl is-active --quiet auto1-web.service
systemctl is-enabled --quiet auto1-web.service
S 'set -e; test "$(hostname -s)" = auto1; test -f "$HOME/.openclaw/openclaw.json"; test -f "$HOME/auto1/RULES.md"'
install -d -m 0700 "$BACKUP"
resume=0
cleanup(){
  rc=$?
  trap - EXIT
  if [[ $resume == 1 && $(V domstate auto1 2>/dev/null || true) == 'shut off' ]]; then
    if nft list table inet auto1_guard >/dev/null 2>&1; then
      V start auto1 || echo "MANUAL ACTION: start VM after checking firewall"
    else
      echo "VM left stopped: network guard missing"
    fi
  fi
  if [[ $rc != 0 ]]; then echo "Stage 2 failed (code $rc). Inspect /var/log/auto1/stage2.log; backups are retained."; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
wait_ssh(){
  local i
  for i in $(seq 1 90); do
    if S true </dev/null >/dev/null 2>&1; then return 0; fi
    sleep 3
  done
  die "Guest SSH did not return"
}
backup(){
  local label=$1 dest="$BACKUP/$STAMP-$1.qcow2" i free
  free=$(df -PB1 "$BACKUP" | awk 'NR==2{print $4}')
  [[ $free -ge 96636764160 ]] || die "Need 90 GiB free before offline backup"
  [[ ! -e $dest && ! -e $dest.tmp ]] || die "Backup path exists"
  step "Offline recovery point: $label (phone briefly unavailable)"
  resume=1
  V shutdown auto1
  for i in $(seq 1 120); do
    [[ $(V domstate auto1) == 'shut off' ]] && break
    sleep 2
  done
  [[ $(V domstate auto1) == 'shut off' ]] || die "Graceful shutdown timed out; no forced shutdown or live copy"
  qemu-img convert -O qcow2 "$IMG/root.qcow2" "$dest.tmp"
  qemu-img check "$dest.tmp"
  chmod 0600 "$dest.tmp"
  mv "$dest.tmp" "$dest"
  V dumpxml auto1 > "$BACKUP/$STAMP-$label.xml"
  (cd "$BACKUP"; sha256sum "$STAMP-$label.qcow2" > "$STAMP-$label.sha256")
  nft list table inet auto1_guard >/dev/null
  V start auto1
  resume=0
  wait_ssh
}
step "Check host boundary and web tunnel"
S 'for addr in 10.231.81.1 192.168.0.101 192.168.0.102; do if nc -z -w 2 "$addr" 22; then echo "Unexpected guest access to $addr:22" >&2; exit 1; fi; done; curl -fsS --max-time 15 -o /dev/null https://ubuntu.com/'
backup before
step "Guest configuration (no new inference)"
S 'bash -s' <<'GUEST'
set -Eeuo pipefail
umask 077
export PATH="$HOME/.openclaw/bin:$PATH"
WS="$HOME/.openclaw/workspace"
LAB="$HOME/auto1"
[[ $(hostname -s) == auto1 && $(id -un) == agent ]]
sudo -n true
# SSH readiness is not Gateway readiness. Establish the persistent user
# manager before touching config, then perform writes with Gateway stopped.
sudo loginctl enable-linger agent
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
for i in $(seq 1 60); do
  if systemctl --user show-environment >/dev/null 2>&1; then break; fi
  [[ $i != 60 ]] || { echo "User systemd unavailable"; exit 1; }
  sleep 2
done
systemctl --user enable openclaw-gateway.service
openclaw config validate
restore_gateway(){
  rc=$?
  trap - EXIT
  if [[ $rc != 0 ]]; then
    echo "Configuration step failed; trying to restore Gateway service"
    systemctl --user start openclaw-gateway.service || true
  fi
  exit "$rc"
}
trap restore_gateway EXIT
systemctl --user stop openclaw-gateway.service
for i in $(seq 1 60); do
  state=$(systemctl --user show -p ActiveState --value openclaw-gateway.service)
  if [[ $state == inactive || $state == failed ]] &&
     ! nc -z -w 1 127.0.0.1 18789; then break; fi
  [[ $i != 60 ]] || { echo "Gateway did not stop"; exit 1; }
  sleep 2
done
echo "Gateway stopped; applying offline configuration"
# Keep the existing authentication, HTTPS origins, model and execution approval policy.
# Do not change Codex sandbox, sudo, or host network settings.
# Do not start a scheduled model loop before explicit operator approval.
openclaw config set cron.enabled false --strict-json
openclaw config set agents.defaults.maxConcurrent 1 --strict-json
openclaw config set agents.defaults.subagents.maxConcurrent 2 --strict-json
openclaw config set agents.defaults.subagents.maxChildrenPerAgent 2 --strict-json
openclaw config set agents.defaults.subagents.maxSpawnDepth 1 --strict-json
openclaw config set agents.defaults.subagents.runTimeoutSeconds 900 --strict-json
openclaw config set agents.defaults.timeoutSeconds 1800 --strict-json
# Bounded optional private-chat recall; do not install unknown plugins.
if openclaw plugins enable active-memory; then
  if ! openclaw config set plugins.entries.active-memory.config.agents '["main"]' --strict-json ||
     ! openclaw config set plugins.entries.active-memory.config.allowedChatTypes '["direct"]' --strict-json ||
     ! openclaw config set plugins.entries.active-memory.config.mode '"escalate"' --strict-json; then
    echo "NOTICE: Active Memory settings not accepted; disabling plugin"
    openclaw plugins disable active-memory
  fi
else
  echo "NOTICE: Active Memory unavailable; manual memory files remain usable"
fi
openclaw config validate
mkdir -p "$WS/memory" "$LAB/projects" "$LAB/improvements" "$LAB/records"
if [[ ! -e "$WS/MEMORY.md" ]]; then
  printf '# AUTO1 memory\n\nRecord verified facts, decisions and lessons. Never store tokens or passwords here.\n' > "$WS/MEMORY.md"
fi
# Do not delete or overwrite an existing .git directory, even if broken.
if [[ ! -e "$WS/.git" && ! -L "$WS/.git" ]]; then
  git -C "$WS" init -b main
fi
if [[ $(git -C "$WS" rev-parse --show-toplevel 2>/dev/null || true) == "$WS" ]]; then
  # Commit only explicitly named baseline files; never stage all workspace contents.
  if ! git -C "$WS" rev-parse --verify HEAD >/dev/null 2>&1 &&
     [[ -z $(git -C "$WS" diff --cached --name-only) ]]; then
    if [[ -f "$WS/AGENTS.md" && ! -L "$WS/AGENTS.md" ]]; then
      git -C "$WS" -c user.name=AUTO1 -c user.email=auto1@localhost add -- AGENTS.md
      git -C "$WS" -c user.name=AUTO1 -c user.email=auto1@localhost commit -m 'AUTO1 operating rules baseline'
    fi
  fi
  echo "Workspace Git: recognized by guest shell; sandbox Git writes still require testing"
else
  echo "NOTICE: Existing workspace Git needs manual diagnosis; not overwritten"
fi
git -C "$LAB" rev-parse --is-inside-work-tree >/dev/null || { echo "Missing original lab Git repository"; exit 1; }
if [[ ! -e "$LAB/records/OPERATING.md" ]]; then
cat > "$LAB/records/OPERATING.md" <<'RULES'
# Stage 2 operating plan
Status: INACTIVE until the human explicitly starts a bounded task.
Use the existing RULES.md and workspace AGENTS.md. They remain authoritative.
First task: propose one legitimate low-cost opportunity; gather public evidence;
make a small local prototype only if useful. No trading, spam, fake reviews,
public posting, account creation, contracts, payments, or secret handling.
Per task: define acceptance tests, record baseline, use a separate Git branch
or worktree, test changes, record results, and retain rollback.
Initial limits: one primary run; at most two child runs; no nested children;
30 minutes per primary attempt; 15 minutes per child. These are runtime limits,
not a monetary cap. Do not start paid activity or unattended repetitive runs.
Check provider usage before and after work; stop and ask if near a provider
limit or if usage cannot be verified. No automated spending authorization.
Do not modify active runtime, guardrails, permissions, credentials, scheduler,
external integrations or host isolation without separate operator approval.
Do not put secrets, personal data, session databases or backups in Git.
RULES
fi
# Keep gateway available after operator SSH disconnects.
sudo loginctl enable-linger agent
# Improve graceful shutdown within the guest only.
sudo install -d -m 0755 /etc/systemd/system/user@1000.service.d
printf '[Service]\nTimeoutStopSec=330\n' | sudo tee /etc/systemd/system/user@1000.service.d/zz-auto1-stop-timeout.conf >/dev/null
sudo systemctl daemon-reload
systemctl --user enable --now openclaw-gateway.service
# Avoid printing config/auth tokens in persistent logs.
for i in $(seq 1 60); do
  if systemctl --user is-active --quiet openclaw-gateway.service &&
     curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:18789/; then
    echo "Gateway HTTP ready"
    break
  fi
  [[ $i != 60 ]] || exit 1
  sleep 2
done
trap - EXIT
GUEST
backup after
step "Final host and guest checks"
systemctl is-active --quiet auto1-web.service
nft list table inet auto1_guard >/dev/null
nft list table inet auto1_web >/dev/null
S 'set -e; export PATH="$HOME/.openclaw/bin:$PATH"; openclaw config validate; for i in $(seq 1 60); do if systemctl --user is-active --quiet openclaw-gateway.service && curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:18789/; then exit 0; fi; sleep 2; done; exit 1'
# Keep the bootstrap's manual VM startup policy, including after DEV reboot.
echo "STAGE 2 COMPLETE. Business remains inactive; scheduled inference disabled."
echo "Private backups contain credentials: $BACKUP (root only; never upload)."
echo "Host emergency stop: sudo virsh -c qemu:///system destroy auto1"
echo "Phone: https://auto1.zzapcho.kr (verify separately; proxy ACL/DNS not checked here)"
echo "Operator: verify model reply and private access; secrets migration and hard cost cap remain manual."
echo "DEV and Pi must stay powered on; gaming PC may be off."
