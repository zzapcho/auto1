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
if grep -q "CREATE TABLE IF NOT EXISTS rounds" "$B"; then echo "Already installed. Send /tune"; exit; fi
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
python3 - "$B" "$O" "$T" "$TMP" <<'PY'
import pathlib,sys,hashlib,json
patches=json.loads(r'''{"broker.py": ["44ead8865d1bce39700d049431fa043af57e9facba78d80b2a25d65cc8bf5c3f", "cafdda8b2e198addbffb61836ff3d324ccbdc78f7d8e9f16343b5990b926213b", [[40, 40, ["  CREATE TABLE IF NOT EXISTS rounds(id INTEGER PRIMARY KEY,root INTEGER,step INTEGER,remaining INTEGER,improve INTEGER);\n", "  INSERT OR IGNORE INTO config VALUES('ctx','8192'),('timeout','180'),('again','1'),('job_ctx','8192'),('job_timeout','180');\n"]], [89, 89, ["   ctx=int(cfg(c,'job_ctx')); timeout=int(cfg(c,'job_timeout'))\n"]], [96, 97, ["     result=ollama_provider.invoke(text,selected,ctx,timeout)\n"]], [137, 138, ["    # HTTP/1.0 close-delimited JSON. Whitespace keeps urllib reads alive.\n", "    import queue\n", "    q=queue.Queue(1)\n", "    def run_model():\n", "     try:q.put(invoke(d.get('text')))\n", "     except Exception:q.put((500,{}))\n", "    threading.Thread(target=run_model,daemon=True).start()\n", "    self.send_response(200); self.send_header('Content-Type','application/json'); self.send_header('Connection','close'); self.end_headers()\n", "    self.close_connection=True\n", "    for _ in range(10):\n", "     try:\n", "      code,res=q.get(timeout=40)\n", "      self.wfile.write(json.dumps(res if code==200 else {'error':'model unavailable'}).encode())\n", "      return\n", "     except queue.Empty:self.wfile.write(b' '); self.wfile.flush()\n", "    return\n"]], [153, 154, ["     if self.path=='/tune':\n", "      k=d.get('key'); val=d.get('value')\n", "      opts={'ctx':(4096,8192,16384,32768,65536,131072,262144),'timeout':(90,120,180,240,300),'again':(0,1,2,3)}\n", "      if val is not None:\n", "       if k not in opts or type(val)!=int or val not in opts[k]:return self.reply(400,{})\n", "       setcfg(c,k,str(val))\n", "      return self.reply(200,{x:cfg(c,x) for x in opts})\n", "     if self.path in ('/submit','/improve'):\n"]], [158, 158, ["      if self.path=='/improve':\n", "       c.execute('INSERT INTO rounds VALUES(?,?,1,1,1)',(j.lastrowid,j.lastrowid))\n"]], [167, 168, ["      c.execute(\"UPDATE jobs SET status='interrupted',result='Lease expired; inspect before retry' WHERE status='running' AND started<?\",(int(time.time())-3600,))\n"]], [171, 171, ["       if cfg(c,'paused')=='1':return self.reply(200,{'job':None})\n", "       for k in ('ctx','timeout'):setcfg(c,'job_'+k,cfg(c,k))\n", "       c.execute('INSERT OR IGNORE INTO rounds VALUES(?,?,1,?,0)',(job['id'],job['id'],int(cfg(c,'again'))))\n", "       r=c.execute('SELECT * FROM rounds WHERE id=?',(job['id'],)).fetchone()\n", "       job=dict(job)\n", "       note=f\"Session {r['step']}. Use workspace checkpoint progress-{r['root']}.md. Inspect existing progress before acting. Never repeat completed actions. Save progress before step 7. Report in Korean. \"\n", "       if r['improve']:note+=\"Improve only a candidate copy in lab-\"+str(r['root'])+\"/. Compare tests before and after. Save test results and next steps. Review previous round if present. No live deployment or changes to policy, runner, credentials or permissions. \"\n", "       job['goal']=note+job['goal']\n"]], [177, 178, ["      jid=int(d['id'])\n", "      c.execute('BEGIN IMMEDIATE')\n", "      r=c.execute(\"SELECT rounds.*,jobs.goal FROM rounds JOIN jobs USING(id) WHERE id=? AND status='running'\",(jid,)).fetchone()\n", "      ok=d.get('ok') is True\n", "      exhausted=not ok and result=='Step limit reached; inspect workspace and submit another task if needed.'\n", "      if r and r['remaining']>0 and (exhausted or (ok and r['improve'])) and cfg(c,'paused')=='0' and (r['improve'] or int(cfg(c,'again'))>0) and c.execute(\"SELECT COUNT(*) FROM jobs WHERE status='queued'\").fetchone()[0]<20:\n", "       child=c.execute('INSERT INTO jobs(goal,created) VALUES(?,?)',(r['goal'],int(time.time()))).lastrowid\n", "       c.execute('INSERT INTO rounds VALUES(?,?,?,?,?)',(child,r['root'],r['step']+1,r['remaining']-1,r['improve']))\n", "       result=f'후속 작업 #{child} 등록. '+result\n", "      c.execute(\"UPDATE jobs SET status=?,result=? WHERE id=? AND status='running'\",('done' if ok else 'failed',result[:8000],jid))\n"]]]], "ollama_provider.py": ["83d39d499fe3d9919159921c46cc5683bd0d811ea193412b33ed06e8aa1b5159", "5541905a75693ff58ff7c75abd2e7ea6eb14e0ec985eb1c8e9797e5bba3e5afd", [[19, 20, ["def invoke(text,model=MODEL,ctx=8192,timeout=180):\n"]], [23, 24, ["    payload={\"model\":model,\"messages\":[{\"role\":\"system\",\"content\":system},{\"role\":\"user\",\"content\":text}],\"format\":SCHEMA,\"stream\":False,\"think\":False,\"keep_alive\":\"5m\",\"options\":{\"num_ctx\":ctx,\"num_predict\":1200,\"temperature\":0.1}}\n"]], [25, 26, ["        r=request(\"/api/chat\",payload,timeout)\n"]]]], "bot.py": ["4e1870a283aada002c942f39f525095c5600a76fc9f296d554340079286dada0", "ec356882d2f8aef92f40c045665a60510a97df7b90c04dfb85421bc37d60fd53", [[68, 68, ["            elif text.split(\" \",1)[0] in (\"/tune\",\"/ctx\",\"/timeout\",\"/again\",\"/improve\"):\n", "                cmd,_,arg=text.partition(\" \")\n", "                arg=arg.strip().lower() if cmd!=\"/improve\" else arg.strip()\n", "                if cmd==\"/improve\":\n", "                    if not 1<=len(arg)<=3500:self.send(cid,\"/improve 개선할 대상과 목표 (최대 3500자)\")\n", "                    else:\n", "                        r=self.broker(\"improve\",{\"goal\":arg})\n", "                        self.send(cid,f\"개선 작업 #{r['id']} 등록. 최대 두 세션, 운영 배포 없음.\")\n", "                    return\n", "                data={}\n", "                if arg:\n", "                    k=cmd[1:]\n", "                    try:\n", "                        val=int(arg[:-1])*1024 if k==\"ctx\" and arg.endswith(\"k\") else int(arg)\n", "                        if val not in {\"ctx\":[4096,8192,16384,32768,65536,131072,262144],\"timeout\":[90,120,180,240,300],\"again\":[0,1,2,3]}[k]:raise ValueError()\n", "                    except (ValueError,KeyError):\n", "                        self.send(cid,\"지원하지 않는 값. /tune 확인\")\n", "                        return\n", "                    data={\"key\":k,\"value\":val}\n", "                r=self.broker(\"tune\",data)\n", "                self.send(cid,f\"다음 작업 설정 · 로컬 {int(r['ctx'])//1024}K / {r['timeout']}초 · 일반 작업 추가 {r['again']}회\\n/ctx 4k 8k 16k 32k 64k 128k 256k 중 하나\\n/timeout 90 120 180 240 300 중 하나\\n/again 0~3\\n/improve 목표 (최대 2세션)\")\n"]], [133, 134, ["        if method not in {\"status\",\"submit\",\"pause\",\"resume\",\"model-selection\",\"tune\",\"improve\"}:raise ValueError(\"method\")\n"]], [141, 142, ["    telegram(\"setMyCommands\",{\"commands\":[{\"command\":x,\"description\":y} for x,y in [(\"status\",\"상태 확인\"),(\"jobs\",\"최근 작업\"),(\"result\",\"작업 결과\"),(\"pause\",\"신규 작업 일시정지\"),(\"resume\",\"작업 재개\"),(\"model\",\"모델 선택\"),(\"tune\",\"설정 확인\"),(\"ctx\",\"로컬 컨텍스트\"),(\"timeout\",\"로컬 응답 제한\"),(\"again\",\"자동 후속 세션\"),(\"improve\",\"개선 및 재검토\"),(\"help\",\"도움말\")]]})\n"]]]]}''')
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
ctl status | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["provider"]=="hybrid" and "active_job_model" in s'
if [[ $initial == 0 ]]; then ctl resume >/dev/null; fi
trap - ERR
echo "SUCCESS: send /tune in Telegram. Backup: $SAVE"
