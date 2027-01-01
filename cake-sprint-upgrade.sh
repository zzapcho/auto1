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
if grep -q 'CAKE_SPRINT_V1' "$B"; then echo "Already installed. Send /sprint"; exit; fi
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
python3 - "$B" "$O" "$T" "$TMP" <<'PYCODE'
import pathlib,sys,hashlib,json
patches=json.loads(r"""{"broker.py": ["8bdc5e182cd4724fef2489c9d418cacf5a3a0dd3d9b24e70aeac75072f4ccadb", "20499df71f42d48b8d4677f20937134b72a3ae7de8a66c4695176e612b5114e8", [[8, 8, ["# CAKE_SPRINT_V1\n"]], [52, 52, ["  CREATE TABLE IF NOT EXISTS sprints(root INTEGER PRIMARY KEY,created INTEGER,started INTEGER,ended INTEGER,state TEXT,reason TEXT DEFAULT \"\",sessions INTEGER DEFAULT 0);\n"]], [64, 64, ["  c.execute(\"UPDATE sprints SET state='blocked',ended=strftime('%s','now'),reason='broker restarted; inspect checkpoint' WHERE state='running' AND root IN (SELECT r.root FROM rounds r JOIN jobs j ON j.id=r.id WHERE j.status='interrupted')\")\n"]], [66, 66, ["SPRINT_MIN=10800\n", "SPRINT_MAX=18000\n", "SPRINT_CAP=180\n", "def end_sprint(c,root,state,reason):\n", " c.execute(\"UPDATE sprints SET state=?,reason=?,ended=? WHERE root=? AND state IN ('queued','running')\",(state,reason,int(time.time()),root))\n", " c.execute(\"UPDATE jobs SET status='cancelled',result=? WHERE status='queued' AND id IN (SELECT id FROM rounds WHERE root=?)\",(reason,root))\n", "def sprint_rows(c):\n", " now=int(time.time())\n", " return [dict(x,elapsed=max(0,(x['ended'] or now)-x['started']) if x['started'] else 0,min_seconds=SPRINT_MIN,max_seconds=SPRINT_MAX) for x in c.execute(\"SELECT * FROM sprints ORDER BY root DESC LIMIT 5\")]\n"]], [165, 165, ["   sp=c.execute(\"SELECT s.* FROM sprints s JOIN rounds r ON r.root=s.root WHERE r.id=?\",(jid,)).fetchone()\n", "   if sp and sp['started'] and time.time()-sp['started']>=SPRINT_MAX:return 409,{'error':'sprint deadline reached'}\n"]], [174, 174, ["     if sp:\n", "      if model=='codex':return 403,{'error':'sprint local only'}\n", "      left=SPRINT_MAX-int(time.time()-sp['started'])\n", "      if left<=1:return 409,{'error':'sprint deadline reached'}\n", "      limit=min(limit,left)\n"]], [330, 330, ["     if self.path in ('/sprint','/sprint-stop'):\n", "      c.execute('BEGIN IMMEDIATE')\n", "      if self.path=='/sprint-stop':\n", "       for x in c.execute(\"SELECT root FROM sprints WHERE state IN ('queued','running')\").fetchall():end_sprint(c,x['root'],'stopped','owner stop')\n", "       return self.reply(200,{'sprints':sprint_rows(c)})\n", "      goal=d.get('goal')\n", "      if goal is None:return self.reply(200,{'sprints':sprint_rows(c)})\n", "      if not isinstance(goal,str) or not 1<=len(goal)<=3500:return self.reply(400,{'error':'bad goal'})\n", "      if c.execute(\"SELECT 1 FROM sprints WHERE state IN ('queued','running')\").fetchone():return self.reply(409,{'error':'sprint already active'})\n", "      if c.execute(\"SELECT count(*) FROM jobs WHERE status='queued'\").fetchone()[0]>=20:return self.reply(409,{'error':'queue full'})\n", "      now=int(time.time())\n", "      jid=c.execute('INSERT INTO jobs(goal,created) VALUES(?,?)',(goal,now)).lastrowid\n", "      c.execute('INSERT INTO rounds VALUES(?,?,1,0,1)',(jid,jid))\n", "      c.execute(\"INSERT INTO sprints(root,created,state) VALUES(?,?,'queued')\",(jid,now))\n", "      return self.reply(200,{'id':jid,'sprints':sprint_rows(c)})\n"]], [336, 336, ["      if c.execute('SELECT 1 FROM sprints WHERE root=?',(old['root'],)).fetchone():return self.reply(409,{'error':'start a new sprint to retry; retain the checkpoint'})\n"]], [362, 362, ["      if self.path=='/pause':\n", "       for x in c.execute(\"SELECT root FROM sprints WHERE state IN ('queued','running')\").fetchall():end_sprint(c,x['root'],'stopped','owner pause')\n"]], [399, 400, ["      if old and c.execute('SELECT 1 FROM sprints WHERE root=?',(old['root'],)).fetchone():\n", "       c.execute('INSERT INTO rounds VALUES(?,?,1,0,1)',(child,child))\n", "       c.execute('UPDATE jobs SET goal=? WHERE id=?',(f'Prior sprint candidate lab-{old[\"root\"]}/; inspect and copy to new candidate only. '+prefix+r['goal'][:2200],child))\n", "      elif old:c.execute('INSERT INTO rounds VALUES(?,?,?,?,?)',(child,old['root'],old['step']+1,0,old['improve']))\n"]], [424, 425, []], [429, 429, ["      for sp in c.execute(\"SELECT * FROM sprints WHERE state IN ('queued','running')\").fetchall():\n", "       if sp['started'] and time.time()-sp['started']>=SPRINT_MAX:end_sprint(c,sp['root'],'done','time budget ended')\n", "       elif c.execute(\"SELECT 1 FROM jobs j JOIN rounds r USING(id) WHERE r.root=? AND j.status='interrupted'\",(sp['root'],)).fetchone():end_sprint(c,sp['root'],'blocked','worker interrupted')\n"]], [440, 440, ["       sp=c.execute(\"SELECT * FROM sprints WHERE root=?\",(r['root'],)).fetchone()\n", "       if sp and sp['state'] not in ('queued','running'):\n", "        c.execute(\"UPDATE jobs SET status='cancelled',result='Sprint ended' WHERE id=?\",(job['id'],))\n", "        return self.reply(200,{'job':None})\n", "       if sp:\n", "        now=int(time.time())\n", "        c.execute(\"UPDATE sprints SET started=COALESCE(started,?),state='running',sessions=sessions+1 WHERE root=?\",(now,r['root']))\n", "        if model=='codex':model=SMALL[0];ctx=int(cfg(c,'ctx')) or 32768;reason='sprint local only'\n", "        elapsed=now-(sp['started'] or now)\n", "        note+=f\"Timed sprint: {elapsed//60} minutes elapsed; minimum 180 minutes, deadline 300 minutes. Do useful distinct work, never sleep to fill time. Persist checkpoint and test evidence each session. If backlog complete, do additional meaningful tests, review, docs, and benchmark simulations until minimum. Put SPRINT_COMPLETE on its own line in done report only when all backlog and useful follow-up are completed. Stop for real blockers; no privilege changes, live deployment or changes outside candidate workspace. \"\n", "       elif model=='codex' and sum(counts(c)[1:])>=DAY_LIMIT:return self.reply(200,{'job':None})\n"]], [443, 444, ["       setcfg(c,'job_auto',str(int(bool(sp) or cfg(c,'model_choice')=='auto')));setcfg(c,'job_ctx_auto',str(int(cfg(c,'ctx')=='0')));setcfg(c,'job_switches','0')\n"]], [455, 455, ["      sp=c.execute(\"SELECT * FROM sprints WHERE root=?\",(r['root'],)).fetchone() if r else None\n"]], [456, 456, ["       if sp:end_sprint(c,sp['root'],'blocked','owner approval required')\n"]], [468, 469, ["      if sp:\n", "       elapsed=int(time.time())-(sp['started'] or int(time.time()))\n", "       if sp['state'] in ('queued','running'):\n", "        if elapsed>=SPRINT_MAX:end_sprint(c,sp['root'],'done','time budget ended')\n", "        elif cfg(c,'paused')=='1':end_sprint(c,sp['root'],'stopped','owner pause')\n", "        elif not (ok or exhausted):end_sprint(c,sp['root'],'blocked','session error; inspect journal')\n", "        elif elapsed>=SPRINT_MIN and ok and re.search(r'(?m)^SPRINT_COMPLETE\\s*$',result):end_sprint(c,sp['root'],'done','backlog complete')\n", "        elif sp['sessions']>=SPRINT_CAP:end_sprint(c,sp['root'],'blocked','session safety cap')\n", "        elif c.execute(\"SELECT count(*) FROM jobs WHERE status='queued'\").fetchone()[0]>=20:end_sprint(c,sp['root'],'blocked','queue full')\n", "        else:\n", "         child=c.execute('INSERT INTO jobs(goal,created) VALUES(?,?)',(r['goal'],int(time.time()))).lastrowid\n", "         c.execute('INSERT INTO rounds VALUES(?,?,?,?,?)',(child,r['root'],r['step']+1,0,1))\n", "         result=f'스프린트 후속 작업 #{child} 등록. '+result\n", "      elif r and r['remaining']>0 and (exhausted or (ok and r['improve'])) and cfg(c,'paused')=='0' and (r['improve'] or int(cfg(c,'again'))>0) and c.execute(\"SELECT COUNT(*) FROM jobs WHERE status='queued'\").fetchone()[0]<20:\n"]]]], "bot.py": ["c38c2c88e37f729e87b8010a4399f1eb7a4ff8aef447ac297af295d7123217ed", "19372eb6d9b758cf6bd17a15a3103673e599926a92162e2cb93a52107228c809", [[4, 5, ["HELP = \"CAKE 원격 제어\\n일반 메시지: 자연스러운 대화 및 작업 분류\\n/task 목표: 즉시 작업 등록\\n/sprint 목표: 3~5시간 로컬 개발\\n/sprint: 진행 상태\\n/sprint_stop: 후속 작업 중지\\n/proactive on|off: 자발적 대화 설정\\n/status 상태 확인\\n/jobs 최근 작업\\n/result 번호 결과 보기\\n/pause 신규 작업 시작 중단\\n/resume 재개\\n/model 모델 선택\\n/route 자동 모델 정책\\n/journal 세션 일지 (번호 선택 가능)\\n/retry 번호 실패 작업 재등록\\n/tune 추론 및 세션 설정\\n/bootstrap 도구 개발 시작\\n/requests 권한 요청 목록\\n/request 번호 상세\\n/approve 번호 승인\\n/deny 번호 거절\\n/resolve 번호 수동 작업 결과\\n/help 도움말\\n호스트 임의 명령 및 권한 상승은 지원하지 않습니다.\"\n"]], [102, 102, ["            elif text==\"/sprint\" or text.startswith(\"/sprint \") or text==\"/sprint_stop\":\n", "                arg=text.partition(\" \")[2].strip()\n", "                if text==\"/sprint_stop\":\n", "                    self.broker(\"sprint-stop\",{});self.send(cid,\"스프린트 후속 작업 중지. 현재 세션은 안전하게 마칠 수 있어.\");return\n", "                if arg:\n", "                    if len(arg)>3500:self.send(cid,\"목표는 최대 3500자야.\");return\n", "                    r=self.broker(\"sprint\",{\"goal\":arg})\n", "                    self.send(cid,f\"스프린트 #{r['id']} 등록! 3시간 목표, 최대 5시간. 로컬 모델만 사용해.\");return\n", "                rows=self.broker(\"sprint\",{}).get(\"sprints\",[])\n", "                self.send(cid,\"\\n\".join(f\"#{r['root']} · {r['state']} · {r['elapsed']//60}분 / 180~300분 · {r['sessions']}세션 · {r['reason']}\" for r in rows) or \"스프린트 기록 없음\")\n"]], [224, 225, ["            if initialized and s in END and (not r or r[0]!=s) and not j.get(\"result\",\"\").startswith(\"스프린트 후속 작업 #\"):\n"]], [228, 228, ["        for sp in self.broker(\"sprint\",{}).get(\"sprints\",[]):\n", "            key=\"sprint_seen_\"+str(sp[\"root\"])\n", "            if sp[\"state\"] in (\"done\",\"blocked\",\"stopped\") and self.get(key)!=sp[\"state\"]:\n", "                self.send(int(owner),f\"스프린트 #{sp['root']}: {sp['state']} · {sp['elapsed']//60}분, {sp['sessions']}세션. {sp['reason']}. /journal 또는 /jobs로 확인해.\")\n", "                self.put(key,sp[\"state\"])\n"]], [246, 247, ["        if method not in {\"status\",\"submit\",\"pause\",\"resume\",\"model-selection\",\"tune\",\"improve\",\"requests\",\"approve\",\"deny\",\"resolve\",\"journal\",\"route\",\"retry\",\"conversation\",\"sprint\",\"sprint-stop\"}:raise ValueError(\"method\")\n"]], [254, 255, ["    telegram(\"setMyCommands\",{\"commands\":[{\"command\":x,\"description\":y} for x,y in [(\"status\",\"상태 확인\"),(\"jobs\",\"최근 작업\"),(\"result\",\"작업 결과\"),(\"pause\",\"신규 작업 일시정지\"),(\"resume\",\"작업 재개\"),(\"model\",\"모델 선택\"),(\"route\",\"자동 모델 정책\"),(\"journal\",\"세션 일지\"),(\"retry\",\"실패 작업 재등록\"),(\"tune\",\"설정 확인\"),(\"ctx\",\"로컬 컨텍스트\"),(\"timeout\",\"로컬 응답 제한\"),(\"again\",\"자동 후속 세션\"),(\"improve\",\"개선 및 재검토\"),(\"bootstrap\",\"도구 개발 시작\"),(\"requests\",\"권한 요청 목록\"),(\"request\",\"권한 요청 상세\"),(\"approve\",\"권한 요청 승인\"),(\"deny\",\"권한 요청 거절\"),(\"resolve\",\"수동 조치 결과 등록\"),(\"task\",\"작업 직접 등록\"),(\"sprint\",\"장시간 개발 스프린트\"),(\"sprint_stop\",\"스프린트 중지\"),(\"proactive\",\"먼저 말 걸기 설정\"),(\"help\",\"도움말\")]]})\n"]]]], "ollama_provider.py": ["c8bfff9db07d0c33aeb5c1c48349db6d09e89e7a3e0f4a7b4bd398dfb9a8bc13", "c8bfff9db07d0c33aeb5c1c48349db6d09e89e7a3e0f4a7b4bd398dfb9a8bc13", []]}""")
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
SAVE=$(mktemp -d /var/backups/cake-sprint.XXXXXX)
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
import pathlib,json,urllib.request,urllib.error
t=pathlib.Path('/var/lib/cake-operator.token').read_text().strip()
for path,key in [('tune','ctx'),('requests','requests'),('journal','journal'),('route','choice'),('sprint','sprints')]:
 r=urllib.request.Request('http://127.0.0.1:8766/'+path,b'{}',{'Authorization':'Bearer '+t,'Content-Type':'application/json'})
 with urllib.request.urlopen(r,timeout=5) as f:assert key in json.load(f)
try:
 r=urllib.request.Request('http://127.0.0.1:8766/conversation',b'{"mode":"invalid"}',{'Authorization':'Bearer '+t,'Content-Type':'application/json'})
 urllib.request.urlopen(r,timeout=5)
 raise AssertionError('expected validation error')
except urllib.error.HTTPError as e:assert e.code==400
print('Broker journal, route, tuning, permissions and conversation endpoint verified.')
CHECK


if [[ $initial == 0 ]]; then ctl resume >/dev/null; fi
trap - ERR
echo "SUCCESS: timed local sprint installed. Send /sprint goal, /sprint, /sprint_stop in Telegram. Backup: $SAVE"



