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
if grep -q "CAKE_MODEL_MENU_V1" "$B"; then echo "Model menu already installed."; ctl status; exit; fi
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
python3 - "$B" "$O" "$T" "$TMP" <<'PY'
import pathlib,sys
b,o,t,tmp=map(pathlib.Path,sys.argv[1:])
def patch(s,a,v):
 if s.count(a)!=1:raise SystemExit("Unexpected installed code; no files modified: "+a[:65])
 return s.replace(a,v,1)
bs=b.read_text(); os=o.read_text(); ts=t.read_text()
os=patch(os,'def ready():','ALLOWED=(MODEL,"gemma4:12b","qwen3.5:35b","gemma4:26b","nemotron-3.5-lightning:30b")\ndef ready(model=MODEL):\n    if model not in ALLOWED:return False')
os=patch(os,'m.get("name")==MODEL','m.get("name")==model')
os=patch(os,'def invoke(text):','def invoke(text,model=MODEL):\n    if model not in ALLOWED:return 400,{"error":"model not allowed"}')
os=patch(os,'payload={"model":MODEL,','payload={"model":model,')
bs=patch(bs,"LAST_PROVIDER='not used yet'","LAST_PROVIDER='not used yet'\n# CAKE_MODEL_MENU_V1\nMODEL_CHOICES=('auto','codex')+ollama_provider.ALLOWED")
bs=patch(bs,"  INSERT OR IGNORE INTO config VALUES('guest_poll','0');","  INSERT OR IGNORE INTO config VALUES('guest_poll','0');\n  INSERT OR IGNORE INTO config VALUES('model_choice','auto');\n  INSERT OR IGNORE INTO config VALUES('job_model','auto');")
bs=patch(bs,"   c.execute('UPDATE calls SET n=n+1 WHERE day=?',(day(),))","   c.execute('UPDATE calls SET n=n+1 WHERE day=?',(day(),))\n   choice=cfg(c,'job_model')")
bs=patch(bs,"   if PROVIDER=='hybrid' and ollama_provider.ready():\n    LAST_PROVIDER='ollama'\n    result=ollama_provider.invoke(text)\n    # Guest request has a 100-second deadline; only retry fast failures.\n    if result[0]!=200 and time.monotonic()-start<5:\n     LAST_PROVIDER='codex'\n     result=codex_invoke(text)\n   else:\n    LAST_PROVIDER='codex'\n    result=codex_invoke(text)","""   if PROVIDER=='hybrid' and choice!='codex':
    selected=ollama_provider.MODEL if choice=='auto' else choice
    if ollama_provider.ready(selected):
     LAST_PROVIDER='ollama:'+selected
     result=ollama_provider.invoke(text,selected)
     if choice=='auto' and result[0]!=200 and time.monotonic()-start<5:
      LAST_PROVIDER='codex'
      result=codex_invoke(text)
    elif choice=='auto':
     LAST_PROVIDER='codex'
     result=codex_invoke(text)
    else:
     LAST_PROVIDER='unavailable:'+selected
     result=(503,{'error':'Selected local model unavailable; choose auto or codex and resume'})
   else:
    LAST_PROVIDER='codex'
    result=codex_invoke(text)""")
bs=patch(bs,"'model':MODEL,'paused'","'model':cfg(c,'model_choice'),'active_job_model':cfg(c,'job_model') if c.execute(\"SELECT 1 FROM jobs WHERE status='running'\").fetchone() else None,'paused'")
bs=patch(bs,"     if self.path in ('/pause','/resume'):","""     if self.path=='/model-selection':
      choice=d.get('choice')
      if choice is not None:
       if not isinstance(choice,str) or choice not in MODEL_CHOICES: return self.reply(400,{'error':'model not allowed'})
       setcfg(c,'model_choice',choice)
      return self.reply(200,{'choice':cfg(c,'model_choice'),'choices':MODEL_CHOICES,'active_job_model':cfg(c,'job_model') if c.execute("SELECT 1 FROM jobs WHERE status='running'").fetchone() else None,'last_provider':LAST_PROVIDER})
     if self.path in ('/pause','/resume'):""")
bs=patch(bs,'      if job: c.execute("UPDATE jobs SET status=\'running\',started=? WHERE id=?",(int(time.time()),job[\'id\']))','      if job:\n       setcfg(c,\'job_model\',cfg(c,\'model_choice\'))\n       c.execute("UPDATE jobs SET status=\'running\',started=? WHERE id=?",(int(time.time()),job[\'id\']))')
ts=patch(ts,'/help 도움말\\n','/model 모델 선택\\n/help 도움말\\n'.replace('\\\\n','\\n')) if '/help 도움말\\n' in ts else ts
# Add commands only within existing authenticated private-chat branch.
ts=patch(ts,'            elif text in ("/status","/jobs") or text.startswith("/result "):','''            elif text in ("/model","/models") or text.startswith("/model "):
                r=self.broker("model-selection",{})
                choices=r["choices"]
                if text.startswith("/model "):
                    arg=text[7:].strip().lower()
                    if arg.isascii() and arg.isdigit() and len(arg)<=2:
                        i=int(arg)
                        arg=choices[i-1] if 1<=i<=len(choices) else ""
                    if arg not in choices:
                        self.send(cid,"지원하지 않는 모델입니다. /model 로 목록 확인")
                        return
                    r=self.broker("model-selection",{"choice":arg})
                    self.send(cid,"선택 완료: "+r["choice"]+"\\n다음 작업부터 적용됩니다. 일시정지 상태라면 /resume")
                else:
                    lines=["현재 선택: "+r["choice"],"실행 중 작업: "+str(r.get("active_job_model") or "없음"),"최근 사용: "+str(r.get("last_provider") or "없음"),""]
                    lines.extend(f"/model {i} — {name}" for i,name in enumerate(choices,1))
                    lines.append("\\nauto: Qwen 9B 우선, 연결 불가 시 Codex\\n개별 로컬 모델 선택 시 Codex 자동 전환 없음.")
                    self.send(cid,"\\n".join(lines))
            elif text in ("/status","/jobs") or text.startswith("/result "):''')
ts=patch(ts,'f"모델: {s.get(\'model\')}\\nAPI 연결:', 'f"모델: {s.get(\'model\')}\\n최근 사용: {s.get(\'last_provider\')}\\nAPI 연결:')
ts=patch(ts,'{"status","submit","pause","resume"}','{"status","submit","pause","resume","model-selection"}')
ts=patch(ts,'("help","도움말")','("model","모델 선택"),("help","도움말")')
for name,content in [('broker.py',bs),('ollama_provider.py',os),('bot.py',ts)]:
 compile(content,name,'exec')
 (tmp/name).write_text(content)
print("Exact source patches and Python syntax validated.")
PY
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
SAVE=$(mktemp -d /var/backups/cake-model-menu.XXXXXX)
rollback(){
 echo "Restoring previous code; job DB and pairing preserved."
 for p in "$B" "$O" "$T"; do [[ ! -f "$SAVE/$(basename "$p")" ]] || install -m 644 "$SAVE/$(basename "$p")" "$p"; done
 systemctl restart cake-broker || true
 systemctl start cake-telegram || true
 restore_pause
}
trap rollback ERR
for p in "$B" "$O" "$T"; do install -m 600 "$p" "$SAVE/$(basename "$p")"; done
for p in "$B" "$O" "$T"; do install -m 644 "$TMP/$(basename "$p")" "$p"; done
systemctl restart cake-broker
systemctl start cake-telegram
sleep 3
systemctl is-active --quiet cake-broker
systemctl is-active --quiet cake-telegram
ctl status | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["model"]=="auto" and s["provider"]=="hybrid" and "active_job_model" in s'
# Test operator endpoint read-only without printing or exposing token.
runuser -u "$OPERATOR" -- python3 - <<'PY'
import pathlib,json,urllib.request
t=pathlib.Path("/var/lib/cake-operator.token").read_text().strip()
r=urllib.request.Request("http://127.0.0.1:8766/model-selection",b"{}",{"Authorization":"Bearer "+t,"Content-Type":"application/json"})
with urllib.request.urlopen(r,timeout=5) as f:d=json.load(f)
assert d["choice"]=="auto" and len(d["choices"])==7
print("Operator model menu verified.")
PY
if [[ $initial == 0 ]]; then ctl resume >/dev/null; fi
trap - ERR
echo "SUCCESS: Telegram /model menu installed; choice applies to next claimed job."
ctl status
