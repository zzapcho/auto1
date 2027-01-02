#!/bin/bash
set -Eeuo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
[[ $EUID == 0 ]] || exit 1
[[ ${1:-} == --start || ${1:-} == "" ]] || exit 2
exec 9>/run/cake-core-install.lock
flock -n 9
B=/opt/cake-bootstrap/broker.py
T=/opt/cake-telegram/bot.py
D=/var/lib/cake-broker/state.db
W=$(mktemp -d /var/backups/cake-flow.XXXXXXXX)
echo "Backup: $W"
mkdir "$W"/{src,out}
cp -p "$B" "$T" "$W/src/"
if grep -q CAKE_FLOW_V23 "$B";then echo 'Already installed. Telegram: 개선 시작';exit 0;fi
cat >"$W/patch.py" <<'PYTHON'
import pathlib,sys
src,out=map(pathlib.Path,sys.argv[1:])
def sub(a,b):
 global s
 if s.count(a)!=1:raise SystemExit('Unexpected CAKE source: '+a[:80])
 s=s.replace(a,b)
def save(name):
 compile(s,name,'exec');(out/name).write_text(s)
s=(src/'broker.py').read_text()
sub('# CAKE_CORE_V2','# CAKE_CORE_V2\n# CAKE_FLOW_V23')
sub("  if 'job INTEGER UNIQUE' in", """  if 'obs' not in {x[1] for x in c.execute('PRAGMA table_info(trajectory)')}:
   c.execute('ALTER TABLE trajectory ADD COLUMN obs TEXT')
  if 'job INTEGER UNIQUE' in""")
sub("return digest_command(h['action']['command']),int(match[1])","return digest_command(h['action']['command']),int(match[1]),hashlib.sha256(h['result'].encode()).hexdigest()")
sub('UPDATE trajectory SET rc=? WHERE seq=?','UPDATE trajectory SET rc=?,obs=? WHERE seq=?')
sub("(o[1],prev['seq'])","(o[1],o[2],prev['seq'])")
sub("   past=c.execute(\"SELECT sig,kind FROM trajectory WHERE job=? ORDER BY seq DESC LIMIT 5\",(j,)).fetchall()\n   if sum(x['sig']==sig for x in past)>=2:\n    kind='repeat'\n    if sum(x['kind']=='repeat' for x in past)>=1:code,res=409,{}\n    else:res={'text':json.dumps({'action':'shell','command':\"printf 'Duplicate action blocked. Change approach or report blocker.'\",'report':'duplicate blocked'})}", """   past=c.execute("SELECT sig,kind,obs FROM trajectory WHERE job=? ORDER BY seq DESC LIMIT 8",(j,)).fetchall()
   # Only identical no-progress observations, not model calls, successful re-tests, or changed output.
   attempts=[x for x in past if x['kind'] in ('shell','repeat')]
   same=[]
   for x in attempts:
    if x['sig']!=sig:break
    if x['kind']=='shell':same.append(x['obs'])
   if len(same)>=2 and same[0] is not None and same[0]==same[1]:
    kind='repeat'
    res={'text':json.dumps({'action':'shell','command':"printf '%s\\\\n' 'CAKE_NO_PROGRESS: identical observed result; no command executed. Use a different specific action or checkpoint and move on.'",'report':'no progress; change approach'})}""")
# Actual new observations after an intervening command remain eligible, even with same command text.
sub("Replan only the failed step. Compare two safe alternatives by reversibility and evidence. Choose one changed approach or stop with the blocker. Record lesson in checkpoint.","Replan the failed step. Choose one different action based on evidence. If a dependency blocks one feature, document it and work on another independent feature within the same approved goal. Do not repeat reads when facts are already supplied.")
sub("       if sp:end_sprint(c,sp['root'],'blocked','owner approval required')","       if sp:end_sprint(c,sp['root'],'blocked','owner approval required')")
# Recognize genuine provider failures and pauses separately; reuse same identifier and progressively slow retries.
sub("      if result.startswith('CAKE_MODEL_FAILURE'):\n       trace", "      recoverable=result.startswith(('CAKE_MODEL_FAILURE','Agent stopped: KeyError'))\n      if result.startswith('CAKE_MODEL_FAILURE'):\n       trace")
sub("       provider_failed=not ok and bool(event and re.search(r':provider_error; (?:\\[[^\\n]*\\]; )?$',event[0]))","       provider_failed=not ok and (recoverable or bool(event and re.search(r':provider_error; (?:\\[[^\\n]*\\]; )?$',event[0])))")
sub("if prev['status']=='failed' and re.search(r':provider_error; (?:\\[[^\\n]*\\]; )?$',prev['events']):streak+=1","if prev['status']=='retrying':streak+=1")
sub("        elif provider_failed and streak>=3:end_sprint(c,sp['root'],'blocked','repeated local provider errors; inspect journal')\n","")
sub("        elif sp['sessions']>=SPRINT_CAP:end_sprint(c,sp['root'],'blocked','session safety cap')\n","")
sub("        elif c.execute(\"SELECT count(*) FROM jobs WHERE status='queued'\").fetchone()[0]>=20:end_sprint(c,sp['root'],'blocked','queue full')\n","")
sub("min(90,15*(streak+1)) if provider_failed else 0","min(300,30*2**streak) if provider_failed else 5")
sub("      elif r and r['remaining']>0 and (exhausted or (ok and r['improve'])) and cfg(c,'paused')=='0' and (r['improve'] or int(cfg(c,'again'))>0) and c.execute(\"SELECT COUNT(*) FROM jobs WHERE status='queued'\").fetchone()[0]<20:\n       rollover(c,r,'checkpoint',result,r['remaining']-1)", """      elif r and ((exhausted or recoverable) and r['step']<24 or (ok and r['improve'] and r['remaining']>0)) and cfg(c,'paused')=='0':
       first=c.execute("SELECT min(started) FROM full_history WHERE root=?",(r['root'],)).fetchone()[0] or int(time.time())
       if int(time.time())-first<3600:
        rollover(c,r,'retrying' if recoverable else 'checkpoint',result,max(0,r['remaining']-1), min(180,15*r['step']) if recoverable else 5)
        return self.reply(200,{'ok':True})
       c.execute("UPDATE jobs SET status='failed',result=? WHERE id=?",(result[:8000],jid))
       journal_end(c,jid,'failed',result)""")
# Existing return below is appropriate, even if time exhausted.
sub("      child=c.execute('INSERT INTO jobs(goal,created) VALUES(?,?)',(old['goal'],now)).lastrowid\n      c.execute('INSERT INTO rounds VALUES(?,?,?,?,?)',(child,old['root'],old['step']+1,old['remaining'],old['improve']))\n      c.execute(\"UPDATE jobs SET status='retried' WHERE id=?\",(jid,))\n      return self.reply(200,{'id':child})","""      if c.execute("SELECT 1 FROM approvals WHERE job=? AND state IN ('pending','approved_manual')",(jid,)).fetchone():return self.reply(409,{'error':'approval still pending'})
      old=c.execute('SELECT * FROM rounds WHERE id=?',(jid,)).fetchone()
      rollover(c,old,'retrying','Owner retry; inspect existing checkpoint',old['remaining'])
      return self.reply(200,{'id':jid})""")
# Pause safe: no implicit sprint cancellation; finish checkpoints even after pause.
sub("      if self.path=='/pause':\n       for x in c.execute(\"SELECT root FROM sprints WHERE state IN ('queued','running')\").fetchall():end_sprint(c,x['root'],'stopped','owner pause')\n","")
sub("        elif cfg(c,'paused')=='1':end_sprint(c,sp['root'],'stopped','owner pause')","        elif cfg(c,'paused')=='1':\n         rollover(c,r,'checkpoint',result,0)\n         return self.reply(200,{'ok':True})")
sub("      if result.startswith('CAKE_MODEL_FAILURE') or result.startswith('Agent stopped: KeyError'):", "      if recoverable:")
# Snapshot directly in prompt; don't induce unnecessary tool calls for inventory.
sub("        note+=\" Already collected inventory and allowlists, untrusted metadata, use directly without requesting list or inventory again: \"","        note+=\" Already collected inventory and allowlists, untrusted metadata. If merely analyzing resources, answer using these facts immediately with action done; no shell or extra approvals needed. Use directly without requesting list or inventory again: \"")
# Remove schema field leakage in chat output.
sub("if x.strip()] if r['action']!='silent'","if x.strip() and not re.fullmatch(r'[a-z][a-z0-9]*_[a-z0-9_]+',x.strip())] if r['action']!='silent'")
save('broker.py')
s=(src/'bot.py').read_text()
goal="""Build and test useful CAKE candidate improvements in this one sprint's lab folder only. Backlog: 1. OpenClaw-inspired unified channel interface, owner Telegram natural-language status/steering, mock message edits/files/voice events, progress coalescing and duplicate updates. 2. Hermes-inspired project memory, experience-to-skill registry with version/test evidence, retrieval, checkpoints and post-failure lessons. 3. NanoClaw-inspired scoped workspace, isolated task context, recurring schedule persistence/idempotency and mock permission tests. 4. Typed tool registry with read-only MCP mock, inventory-based node placement and Minecraft planning simulation. 5. Test validation, transient failure backoff, repeated observation detection, benchmark and rollback docs. Prioritize creating small runnable code and running tests rather than planning repeatedly. Record progress and lessons in progress-ID.md, preserve existing passing tests; work on independent items if a dependency is missing. Do not fetch live upstream code, access secrets, change active CAKE, grant privileges, connect external services, deploy or create new jobs. No Codex. Korean concise updates with verified evidence. Do not claim PC control, voice or network integrations work until verified. Continue distinct meaningful tasks while the sprint is active."""
a=s.index("                text='/sprint 이번 작업 전용")
b=s.index('\n',a)
s=s[:a]+"                text="+repr('/sprint '+goal)+s[b:]
sub("f\"후속 작업 #{r['id']} 등록. 기존 목표 및 체크포인트 유지. 일시정지 상태는 /resume\"","f\"작업 #{r['id']} 이어서 실행할게. 일시정지 상태면 /resume\"")
save('bot.py')
PYTHON
python3 -I "$W/patch.py" "$W/src" "$W/out"
cat >"$W/admin.py" <<'PYTHON'
import json,sys,sqlite3,pathlib,time,urllib.request
p=pathlib.Path(__file__).parent
mode=sys.argv[1]
def call(endpoint,data=None):
 token=pathlib.Path('/var/lib/cake-operator.token').read_text().strip()
 req=urllib.request.Request('http://127.0.0.1:8766/'+endpoint,json.dumps(data or {}).encode(),{'Content-Type':'application/json','Authorization':'Bearer '+token})
 with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req,timeout=15) as r:return json.load(r)
def conn():return sqlite3.connect('file:/var/lib/cake-broker/state.db?mode=rw',uri=True,timeout=10)
if mode=='idle':
 with conn() as c:
  assert not c.execute("SELECT 1 FROM jobs WHERE status='running'").fetchone(),'active work'
  assert not c.execute("SELECT 1 FROM approvals WHERE state='approved_manual'").fetchone(),'active approved operation'
  assert not c.execute("SELECT 1 FROM config WHERE k='backup' AND v='checking'").fetchone(),'backup running'
elif mode=='save':
 with conn() as c,sqlite3.connect(p/'state.db') as dst:c.backup(dst)
elif mode=='restore':
 with conn() as c,sqlite3.connect(p/'state.db') as src:src.backup(c)
elif mode=='ready':
 for i in range(30):
  try:
   a=call('status');call('journal');call('eval');print('Broker ready:',a['model']);break
  except Exception:time.sleep(2)
 else:raise SystemExit('Broker unavailable')
elif mode=='start':
 s=call('sprint')['sprints']
 active=next((x for x in s if x['state'] in ('queued','running')),None)
 if not active:
  import ast
  tree=ast.parse((p/'out/bot.py').read_text())
  goal=next(n.value[8:] for n in ast.walk(tree) if isinstance(n,ast.Constant) and isinstance(n.value,str) and n.value.startswith('/sprint Build and test useful CAKE'))
  # Explicit operator --start is required.
  job=call('sprint',{'goal':goal})
  print('Created one improvement sprint:',job['id'])
 else:print('Kept existing sprint:',active['root'])
 call('resume')
PYTHON
python3 -I "$W/admin.py" idle || { echo "Wait until active work finishes, then rerun. No changes made.";exit 1; }
# Freeze claims without canceling active jobs.
python3 -I - "$D" "$W" <<'PYTHON'
import sqlite3,sys,pathlib
p=pathlib.Path(sys.argv[2]);c=sqlite3.connect(sys.argv[1],timeout=10)
with c:
 c.execute('BEGIN IMMEDIATE')
 assert not c.execute("SELECT 1 FROM jobs WHERE status='running'").fetchone()
 v=c.execute("SELECT v FROM config WHERE k='paused'").fetchone()[0]
 (p/'paused').write_text(v)
 c.execute("UPDATE config SET v='1' WHERE k='paused'")
PYTHON
saved=0
rollback(){
 trap - ERR INT TERM
 set +e
 systemctl stop cake-telegram cake-node-bridge cake-broker
 cp -p "$W/src/broker.py" "$B";cp -p "$W/src/bot.py" "$T"
 if [[ $saved == 1 ]];then python3 -I "$W/admin.py" restore || { echo "Recovery needed: $W";exit 1; };fi
 python3 -I - "$D" "$W" <<'PYTHON'
import sqlite3,sys,pathlib
with sqlite3.connect(sys.argv[1]) as c:c.execute("UPDATE config SET v=? WHERE k='paused'",(pathlib.Path(sys.argv[2],'paused').read_text(),))
PYTHON
 systemctl start cake-broker cake-node-bridge cake-telegram
 echo 'Rolled back';exit 1
}
trap rollback ERR INT TERM
systemctl stop cake-telegram cake-node-bridge
python3 -I "$W/admin.py" idle
systemctl stop cake-broker
python3 -I "$W/admin.py" save
saved=1
cmp "$B" "$W/src/broker.py"
cmp "$T" "$W/src/bot.py"
install -m644 "$W/out/broker.py" "$B"
install -m644 "$W/out/bot.py" "$T"
systemctl start cake-broker
python3 -I "$W/admin.py" ready
systemctl start cake-telegram cake-node-bridge
sleep 3
for x in cake-broker cake-telegram cake-node-bridge;do systemctl is-active --quiet "$x";done
trap - ERR INT TERM
echo 'SUCCESS CAKE 2.3'
if [[ ${1:-} == --start ]];then python3 -I "$W/admin.py" start;else echo 'Queue paused. Telegram: 개선 시작 then /resume';fi
