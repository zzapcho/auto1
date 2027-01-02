#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
[[ $EUID == 0 ]] || { echo "Run with sudo"; exit 1; }
[[ $(hostname -s) == n100 ]] || { echo "Run on N100, not Pi or AMD."; exit 1; }
MODE=${1:---install}
[[ $MODE == --install || $MODE == --rollback ]] || { echo "Usage: --install | --rollback";exit 2; }
exec 9>/run/cake-hermes-migrate.lock
flock -n 9
U=hermes-cake
H=/var/lib/hermes-cake
V=/etc/cake-hermes-vault
UNIT=/etc/systemd/system/cake-hermes.service
if [[ $MODE == --rollback ]]; then
 systemctl disable --now cake-hermes.service cake-hermes-fleet.timer 2>/dev/null || true
 echo "Hermes stopped. Original CAKE files, VM, nodes and credentials were not replaced."
 echo "Original CAKE remains paused until you explicitly /resume it in cake1."
 exit 0
fi
[[ -f /var/lib/cake-broker/state.db && -f /var/lib/cake-telegram/state.db ]] || { echo "No matching CAKE installation"; exit 1; }
# The previous engine must be idle; pause it from Telegram first.
python3 -I - <<'PY'
import sqlite3
with sqlite3.connect('file:/var/lib/cake-broker/state.db?mode=ro',uri=True) as c:
 if c.execute("SELECT v FROM config WHERE k='paused'").fetchone()!=('1',):raise SystemExit('Send /pause to cake1 first.')
 if c.execute("SELECT 1 FROM jobs WHERE status IN ('running','waiting_approval')").fetchone():raise SystemExit('Existing active job or approval; finish or resolve first.')
 if c.execute("SELECT 1 FROM sprints WHERE state IN ('queued','running')").fetchone():raise SystemExit('Stop existing sprint first.')
PY
for c in curl git python3 systemd-creds runuser;do command -v "$c" >/dev/null || { echo "Missing prerequisite: $c (install from Debian packages first)";exit 1;};done
# No remote host exposure or Ollama modifications.
curl --noproxy '*' -fsS --max-time 10 http://127.0.0.1:11435/v1/models | python3 -I -c 'import json,sys; m=json.load(sys.stdin); assert any(x.get("id")=="nemotron-3.5-lightning:30b" for x in m.get("data",[])), "Nemotron not available at existing tunnel"'
# Hermes relies on native tool calling, unlike the previous JSON shell loop.
# This harmless probe must succeed before any migration changes.
python3 -I - <<'PYPROBE'
import urllib.request,json
payload={"model":"nemotron-3.5-lightning:30b","messages":[{"role":"user","content":"Call the health_probe tool now with value 7. Do not answer in prose."}],"tools":[{"type":"function","function":{"name":"health_probe","description":"A harmless local compatibility check","parameters":{"type":"object","properties":{"value":{"type":"integer"}},"required":["value"]}}}],"stream":False,"temperature":0,"max_tokens":256}
r=urllib.request.Request("http://127.0.0.1:11435/v1/chat/completions",json.dumps(payload).encode(),{"Content-Type":"application/json"})
try:
 with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(r,timeout=180) as f:d=json.load(f)
 calls=d["choices"][0]["message"].get("tool_calls",[])
 assert any(x["function"]["name"]=="health_probe" and json.loads(x["function"]["arguments"]).get("value")==7 for x in calls)
 print("Nemotron OpenAI-compatible native tool calling confirmed.")
except Exception:raise SystemExit("Native tool-call probe failed. No migration changes made. Check Ollama model/tool support.")
PYPROBE
OWNER=$(python3 -I - <<'PY'
import sqlite3,re
with sqlite3.connect('file:/var/lib/cake-telegram/state.db?mode=ro',uri=True) as c:
 r=c.execute("SELECT v FROM cfg WHERE k='owner'").fetchone()
 if not r or not re.fullmatch(r'[1-9][0-9]{3,19}',r[0]):raise SystemExit('Existing Telegram owner not paired')
 print(r[0])
PY
)
if [[ -e "$UNIT" || -e "$V" || -e "$H" ]] || id "$U" >/dev/null 2>&1;then
 echo "Hermes migration paths/account already exist. Refusing overwrite; inspect before retry."
 exit 1
fi
echo "Create a NEW Telegram bot via @BotFather /newbot. Existing cake1 remains separate for approvals/history."
read -rsp 'New Telegram bot token (hidden, not stored in shell history): ' NEW </dev/tty
echo
[[ $NEW =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]] || { echo "Invalid token format";exit 1; }
OLD_ID=$(systemd-creds decrypt --name=telegram /etc/cake-telegram/telegram.cred - | python3 -I -c 'import sys;print(sys.stdin.read().strip().split(":")[0])')
[[ ${NEW%%:*} != "$OLD_ID" ]] || { unset NEW;echo "Use a separate new bot, not cake1";exit 1; }
# getMe only (no token in process arguments or output).
printf '%s' "$NEW" | python3 -I -c 'import sys,json,urllib.request; t=sys.stdin.read(); r=urllib.request.build_opener(urllib.request.ProxyHandler({})).open("https://api.telegram.org/bot"+t+"/getMe",timeout=15); a=json.load(r); assert a.get("ok"); print("New bot: @"+a["result"]["username"])' || { unset NEW;echo "Bot token check failed";exit 1;}
useradd --system --user-group --home-dir "$H" --shell /usr/sbin/nologin "$U"
install -d -m700 -o "$U" -g "$U" "$H" "$H/data" "$H/workspace"
install -d -m700 -o root -g root "$V"
printf '%s' "$NEW" | systemd-creds encrypt --name=telegram - "$V/telegram.cred"
unset NEW OLD_ID
chmod 600 "$V/telegram.cred"
# Original node SSH keys and policies stay root-only in /etc/cake-nodes.
# This vault is a host-encrypted credential store, not an agent-readable key file.
printf '%s\n' "$OWNER" > "$V/owner"
install -d -m755 /usr/local/libexec/cake-hermes
echo "Downloading official Hermes stable installer. CAKE remains untouched and paused."
curl --proto '=https' --tlsv1.2 -fsSL https://hermes-agent.nousresearch.com/install.sh -o "$H/install.sh"
chown root:root "$H/install.sh";chmod 644 "$H/install.sh"
# Upstream installer runs under an unprivileged account; no sudo or docker group.
runuser -u "$U" -- env HOME="$H" HERMES_HOME="$H/data" PATH="$H/.local/bin:/usr/local/bin:/usr/bin:/bin"  bash "$H/install.sh" --channel stable --hermes-home "$H/data" --dir "$H/runtime" --non-interactive --no-gateway-service --skip-browser --skip-computer-use
CLI="$H/.local/bin/hermes"
[[ -x "$CLI" ]] || { echo "Hermes CLI missing after installer; inspect install output";exit 1; }
# Config written as service account; no API subscription, no Codex credentials.
runuser -u "$U" -- env HOME="$H" HERMES_HOME="$H/data" python3 -I - "$OWNER" <<'PY'
import pathlib,sys
h=pathlib.Path('/var/lib/hermes-cake'); d=h/'data'
(d/'config.yaml').write_text("""model:
  default: nemotron-3.5-lightning:30b
  provider: custom
  base_url: http://127.0.0.1:11435/v1
  context_length: 131072
terminal:
  backend: local
  cwd: /var/lib/hermes-cake/workspace
approvals:
  mode: manual
  timeout: 300
  cron_mode: deny
""")
(d/'SOUL.md').write_text("""너는 잡초의 동료 CAKE야. 한국어 반말로 편하게 대화해. 보고서를 남발하지 말고 필요한 경우에만 여러 메시지를 보내. 대화와 작업을 구분하고, 확인하지 않은 기능을 완료했다고 주장하지 마. 코딩뿐 아니라 도구, 기억, 워크플로, 자동화를 개선해. 테스트로 검증하고 무의미한 반복은 중단해. 사용자에게 실질적 가치를 제공해.
기존 장비는 /var/lib/hermes-cake/fleet.json 의 읽기 전용 자료를 확인해. 자료에 없는 상태는 추측하지 마. 원격 변경, 운영 설정 변경, 권한 확대 및 승인 정책은 독립적인 소유자 승인 경로가 준비될 때까지 요청만 하고 실행하지 마. 인증정보를 파일에 복사하거나 출력하지 마. 승인 채널과 vault는 변경하지 마.
""")
# Keep agent-authored candidate work separate from original VM / CAKE data.
(h/'workspace'/'README.md').write_text('Hermes candidate workspace. Original CAKE VM and node registry are preserved. No autonomous production deployment.\n')
PY
# Non-sensitive inventory export. The agent never receives the existing SSH keys.
cat > /usr/local/libexec/cake-hermes/fleet-export.py <<'PY'
import json,os,pathlib,tempfile,time
p=pathlib.Path('/run/cake-fleet/state.json')
dst=pathlib.Path('/var/lib/hermes-cake-fleet.json')
try:
 x=json.loads(p.read_text());nodes=x.get('nodes',{})
 assert isinstance(nodes,dict)
 data={'collected':x.get('time'),'nodes':{k:{'inventory':v.get('inventory'),'capabilities':v.get('capabilities')} for k,v in nodes.items() if isinstance(v,dict)}}
except Exception:data={'collected':None,'nodes':{},'error':'Existing CAKE fleet snapshot unavailable'}
with tempfile.NamedTemporaryFile(dir=dst.parent,delete=False) as f:
 n=f.name;f.write(json.dumps(data,ensure_ascii=False).encode());f.flush();os.fchmod(f.fileno(),0o644)
os.replace(n,dst)
PY
python3 -I /usr/local/libexec/cake-hermes/fleet-export.py
runuser -u "$U" -- ln -s /var/lib/hermes-cake-fleet.json "$H/fleet.json"
cat >/etc/systemd/system/cake-hermes-fleet.service <<'UNIT'
[Unit]
Description=Export existing CAKE read-only fleet snapshot for Hermes
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I /usr/local/libexec/cake-hermes/fleet-export.py
UNIT
cat >/etc/systemd/system/cake-hermes-fleet.timer <<'UNIT'
[Unit]
Description=Refresh Hermes fleet snapshot
[Timer]
OnBootSec=30
OnUnitActiveSec=60
[Install]
WantedBy=timers.target
UNIT
cat > /usr/local/libexec/cake-hermes/start <<'START'
#!/bin/bash
set -eu
export TELEGRAM_BOT_TOKEN="$(cat "$CREDENTIALS_DIRECTORY/telegram")"
export TELEGRAM_ALLOWED_USERS="$(cat "$CREDENTIALS_DIRECTORY/owner")"
export GATEWAY_ALLOW_ALL_USERS=false
exec /var/lib/hermes-cake/.local/bin/hermes gateway run
START
chmod 755 /usr/local/libexec/cake-hermes/start
cat > "$UNIT" <<'UNIT'
[Unit]
Description=CAKE Hermes Agent Telegram gateway
After=network-online.target
Wants=network-online.target
[Service]
User=hermes-cake
Group=hermes-cake
Environment=HOME=/var/lib/hermes-cake
Environment=HERMES_HOME=/var/lib/hermes-cake/data
Environment=PATH=/var/lib/hermes-cake/.local/bin:/usr/local/bin:/usr/bin:/bin
WorkingDirectory=/var/lib/hermes-cake/workspace
LoadCredentialEncrypted=telegram:/etc/cake-hermes-vault/telegram.cred
LoadCredential=owner:/etc/cake-hermes-vault/owner
ExecStart=/usr/local/libexec/cake-hermes/start
Restart=on-failure
RestartSec=10
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
UMask=0077
ReadWritePaths=/var/lib/hermes-cake
ReadOnlyPaths=/var/lib/hermes-cake/runtime
InaccessiblePaths=-/etc/cake-bootstrap -/etc/cake-telegram -/etc/cake-nodes -/etc/cake-hermes-vault -/var/lib/cake-broker -/var/lib/cake-telegram -/var/lib/cake-nodes -/var/lib/libvirt -/run/libvirt -/var/lib/cake-operator.token -/run/cake-codex-provider.sock
MemoryMax=4G
CPUQuota=200%
TasksMax=256
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now cake-hermes-fleet.timer
systemctl start cake-hermes.service
sleep 12
if ! systemctl is-active --quiet cake-hermes.service;then
 systemctl stop cake-hermes.service || true
 echo "Hermes did not stay active; original CAKE unchanged. Check sudo journalctl -u cake-hermes -n 40 --no-pager."
 exit 1
fi
systemctl enable cake-hermes.service
echo "Hermes gateway started. Complete smoke test in NEW Telegram bot; prior cake1 paused."
echo 'Test: "현재 컴퓨터 목록을 실제 조회해서 알려줘. 코드 변경은 하지 마."'
echo "NOTE: 128K is configured in Hermes only; Ollama server actual context and native tool calling still need verification."
echo "Remote shell approval/deployment bridge is NOT installed in this phase. No root access or SSH credential shared."
echo "Rollback: sudo bash cake-hermes-migrate.sh --rollback"
