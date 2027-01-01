#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
[[ $EUID == 0 && $(hostname -s) == n100 ]] || { echo "Run on N100 with sudo."; exit 1; }
B=/opt/cake-bootstrap/broker.py
O=/opt/cake-bootstrap/ollama_provider.py
T=/opt/cake-telegram/bot.py
OPERATOR=${SUDO_USER:-n100}
ctl(){ runuser -u "$OPERATOR" -- /usr/local/bin/cakectl "$@"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
exec 9>/run/lock/cake-provider-switch.lock
flock -n 9 || die "Provider change already running."
systemctl is-active --quiet cake-broker || die "Broker inactive."
systemctl is-active --quiet cake-telegram || die "Telegram inactive."
systemctl is-active --quiet cake-codex-provider.socket || die "Codex socket inactive."
for p in "$B" "$O" "$T"; do [[ -f "$p" && ! -L "$p" ]] || die "Missing file: $p"; done
if grep -q 'CAKE_LOCAL_BUDGET_V1' "$B"; then echo "Already installed. Send /journal"; exit; fi
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
python3 - "$B" "$O" "$T" "$TMP" <<'PYCODE'
import pathlib,sys,hashlib,json
patches=json.loads(r"""{"broker.py": ["83c7acc07c30905bdbcb894322b4165a6a5668e15272b34ee4905341fb001b83", "4b65c5c1c172c9ce863e3874140f7759d1a44363de97030e88ed41d671843817", [[6, 6, ["# CAKE_LOCAL_BUDGET_V1\n"]], [51, 51, ["  CREATE TABLE IF NOT EXISTS provider_calls(day TEXT PRIMARY KEY,local INTEGER NOT NULL DEFAULT 0,codex INTEGER NOT NULL DEFAULT 0,legacy INTEGER NOT NULL DEFAULT 0);\n", "  INSERT OR IGNORE INTO provider_calls(day,legacy) SELECT day,n FROM calls;\n"]], [64, 64, ["def counts(c):\n", " row=c.execute('SELECT local,codex,legacy FROM provider_calls WHERE day=?',(day(),)).fetchone()\n", " return tuple(row) if row else (0,0,0)\n", "def charge(c,model):\n", " # Existing undifferentiated calls count conservatively against cloud allowance only.\n", " c.execute('INSERT OR IGNORE INTO provider_calls(day) VALUES(?)',(day(),))\n", " local,cloud,legacy=counts(c)\n", " if model!='local' and cloud+legacy>=DAY_LIMIT:return False\n", " c.execute('UPDATE provider_calls SET '+('local' if model=='local' else 'codex')+'='+('local' if model=='local' else 'codex')+'+1 WHERE day=?',(day(),))\n", " c.execute('INSERT OR IGNORE INTO calls VALUES(?,0)',(day(),))\n", " c.execute('UPDATE calls SET n=n+1 WHERE day=?',(day(),))\n", " return True\n"]], [98, 99, ["   if want in allowed_route(route):\n"]], [100, 101, ["  if PROVIDER=='codex':model=SMALL[0];reason='No automatic cloud access'\n"]], [145, 149, []], [159, 165, ["    with connect() as c:\n", "     if cfg(c,'paused')=='1':return 409,{'error':'paused'}\n", "     if model=='codex' and (automatic or cfg(c,'model_choice')!='codex'):\n", "      return 403,{'error':'Codex requires explicit owner selection'}\n", "     if not charge(c,'codex' if model=='codex' else 'local'):\n", "      return 429,{'error':'Codex daily request cap reached'}\n"]], [174, 175, ["    first=timeout if not automatic or selected==SMALL[0] else max(30,timeout-120)\n"]], [180, 183, ["      result=call(SMALL[0],max(15,remaining-5))\n", "   elif choice=='codex' and not automatic:result=call('codex',90)\n", "   else:result=(403,{'error':'Automatic cloud inference disabled'})\n"]], [198, 199, ["     if want not in allowed_route(route):want=''\n"]], [211, 211, ["  if automatic:return 403,{'error':'Automatic cloud inference disabled'}\n", "  with connect() as c:\n", "   if not charge(c,'codex'):return 429,{'error':'Cloud daily request cap reached'}\n"]], [261, 262, ["      local,cloud,legacy=counts(c)\n", "      return self.reply(200,{'api_configured':available(),'provider':PROVIDER,'last_provider':LAST_PROVIDER,'guest_last_poll_age_s':int(time.time())-int(cfg(c,'guest_poll')) if cfg(c,'guest_poll')!='0' else None,'model':cfg(c,'model_choice'),'active_job_model':cfg(c,'job_model') if c.execute(\"SELECT 1 FROM jobs WHERE status='running'\").fetchone() else None,'active_ctx':int(cfg(c,'job_ctx')),'route':cfg(c,'route'),'paused':cfg(c,'paused'),'daily_calls':row[0] if row else 0,'daily_limit':None,'local_calls':local,'codex_calls':cloud,'legacy_unknown_calls':legacy,'codex_limit':DAY_LIMIT,'codex_auto':False,'backup':cfg(c,'backup'),'jobs':jobs})\n"]], [356, 358, ["      if cfg(c,'model_choice')=='codex' and sum(counts(c)[1:])>=DAY_LIMIT:return self.reply(200,{'job':None})\n"]], [373, 374, ["       note+=\"Automatic Codex/cloud calls are disabled by owner. Only select allowed local models. Write a dated session diary in progress-\"+str(r['root'])+\".md (goal, actions, tests/results, blockers, next steps), updating after each meaningful action; read it first on later sessions. In your report distinguish evidence and assumptions. For auto routing, optionally put NEXT_MODEL: exact allowed model and NEXT_CONTEXT: 8192, 16384 or 32768 on separate lines in shell/done report for the following turn/session; never change model/provider configuration or policy yourself. \"\n"]]]], "ollama_provider.py": ["c8bfff9db07d0c33aeb5c1c48349db6d09e89e7a3e0f4a7b4bd398dfb9a8bc13", "c8bfff9db07d0c33aeb5c1c48349db6d09e89e7a3e0f4a7b4bd398dfb9a8bc13", []], "bot.py": ["cfbdbe8a97f3a9f00460f7c4c2188d53dae977df895a6743b3b5de227cf4bdaf", "0616140fbaedf3431ae8240bc24e65b156d549bf2b682f0e9b1d7e9e188135c0", [[104, 105, ["                    self.send(cid,\"자동 정책: \"+r[\"choice\"]+\"\\nbalanced/local: 9B/12B 자동 선택\\ndeep: 큰 로컬 모델 허용 (느릴 수 있음)\\n모든 자동 정책에서 Codex 차단. /model codex 직접 선택만 허용.\")\n"]], [146, 147, ["                    lines.append(\"\\nauto: 작업 및 일지 기반 모델 선택. /route로 정책 설정\\nCodex 자동 전환은 모든 정책에서 차단. /model codex 직접 선택만 허용.\")\n"]], [152, 153, ["                    self.send(cid,f\"모델: {s.get('model')} / {s.get('route')}\\n현재 작업: {s.get('active_job_model')} · {int(s.get('active_ctx',0))//1024}K\\n최근 사용: {s.get('last_provider')}\\nAPI 연결: {'설정됨' if s.get('api_configured') else '미연결'}\\n일시정지: {s.get('paused')=='1'}\\n로컬 호출: {s.get('local_calls',0)} / 제한 없음\\nCodex 호출: {s.get('codex_calls',0)} / {s.get('codex_limit',24)} (수동 전용)\\n이전 미분류 호출: {s.get('legacy_unknown_calls',0)} (오늘 Codex 한도에 보수적 반영)\\n백업: {s.get('backup')}\\n\"+ \"\\n\".join(f\"#{j['id']} {j['status']}\" for j in jobs))\n"]]]]}""")
for filename in sys.argv[1:4]:
 p=pathlib.Path(filename)
 source=p.read_text()
 old,new,changes=patches[p.name]
 digest=lambda s:hashlib.sha256(s.encode()).hexdigest()
 if digest(source)!=old:sys.exit('Version mismatch: '+p.name+'; unchanged')
 lines=source.splitlines(True)
 for a,b,repl in reversed(changes):lines[a:b]=repl
 out=''.join(lines)
 assert digest(out)==new
 compile(out,p.name,'exec')
 (pathlib.Path(sys.argv[4])/p.name).write_text(out)
PYCODE
initial=$(ctl status | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["provider"]=="hybrid"; assert str(s["paused"]) in ("0","1"); print(s["paused"])')
idle(){ python3 - <<'PY'
import sqlite3,sys
with sqlite3.connect("file:/var/lib/cake-broker/state.db?mode=ro",uri=True) as c:
 sys.exit(1 if c.execute("SELECT 1 FROM jobs WHERE status='running'").fetchone() or c.execute("SELECT v FROM config WHERE k='backup'").fetchone()[0]=="checking" else 0)
PY
}
echo "==> Waiting for active work to finish before restarting services"
for i in {1..36}; do if idle; then break; fi; sleep 5; done
idle || die "Still busy. No files modified; retry later."
ctl pause >/dev/null
restore_pause(){ if [[ $initial == 0 ]]; then ctl resume >/dev/null || true; fi; }
sleep 2
if ! idle; then restore_pause; die "Work became active; no changes."; fi
SAVE=$(mktemp -d /var/backups/cake-local.XXXXXX)
python3 - "$SAVE/settings.json" <<'SETTINGS'
import sqlite3,json,sys
with sqlite3.connect('/var/lib/cake-broker/state.db') as c:
 data=dict(c.execute("SELECT k,v FROM config WHERE k IN ('model_choice','ctx','timeout','again','route')"))
open(sys.argv[1],'w').write(json.dumps(data))
SETTINGS
rollback(){
 echo "Restoring previous code; job DB and pairing preserved."
 for p in "$B" "$O" "$T"; do [[ ! -f "$SAVE/$(basename "$p")" ]] || install -m 644 "$SAVE/$(basename "$p")" "$p"; done
 python3 - "$SAVE/settings.json" <<'RESTORE' || true
import sqlite3,json,sys
with sqlite3.connect('/var/lib/cake-broker/state.db') as c:
 for k,v in json.load(open(sys.argv[1])).items():c.execute('UPDATE config SET v=? WHERE k=?',(v,k))
RESTORE
 systemctl restart cake-broker || true
 systemctl restart cake-telegram || true
 restore_pause
}
trap rollback ERR
for p in "$B" "$O" "$T"; do install -m 600 "$p" "$SAVE/$(basename "$p")"; done
for p in "$B" "$O" "$T"; do install -m 644 "$TMP/$(basename "$p")" "$p"; done
systemctl restart cake-broker
systemctl restart cake-telegram
sleep 3
systemctl is-active --quiet cake-broker
systemctl is-active --quiet cake-telegram
ctl status | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["provider"]=="hybrid" and "active_job_model" in s'
runuser -u "$OPERATOR" -- python3 - <<'CHECK'
import pathlib,json,urllib.request
t=pathlib.Path('/var/lib/cake-operator.token').read_text().strip()
for path,key in [('tune','ctx'),('requests','requests'),('journal','journal'),('route','choice')]:
 r=urllib.request.Request('http://127.0.0.1:8766/'+path,b'{}',{'Authorization':'Bearer '+t,'Content-Type':'application/json'})
 with urllib.request.urlopen(r,timeout=5) as f:assert key in json.load(f)
print('Broker journal, route, tuning and permissions endpoints verified.')
CHECK

python3 - <<'DEFAULTS'
import sqlite3
with sqlite3.connect('/var/lib/cake-broker/state.db') as c:
 for k,v in {'model_choice':'auto','route':'local'}.items():
  c.execute('UPDATE config SET v=? WHERE k=?',(v,k))
DEFAULTS
if [[ $initial == 0 ]]; then ctl resume >/dev/null; fi
trap - ERR
echo "SUCCESS: local unlimited; automatic Codex blocked. Send /status, /journal 4, /retry 4, /resume. Backup: $SAVE"

