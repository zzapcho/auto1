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
if grep -q 'CAKE_RECOVERY_V1' "$B"; then echo "Already installed. Send /journal"; exit; fi
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
python3 - "$B" "$O" "$T" "$TMP" <<'PYCODE'
import pathlib,sys,hashlib,json
patches=json.loads(r"""{"broker.py": ["2f14d76e29a75f54aafbdfbc59e40e7df87f3d31ffd2f015eb065796e1a62b94", "83c7acc07c30905bdbcb894322b4165a6a5668e15272b34ee4905341fb001b83", [[5, 5, ["# CAKE_RECOVERY_V1\n"]], [154, 156, ["   attempts=[]; errors=[]; used=choice; used_ctx=ctx\n", "   def call(model,limit):\n"]], [157, 157, ["    nonlocal used,used_ctx\n", "    if attempts:\n", "     with connect() as c:\n", "      if cfg(c,'paused')=='1':return 409,{'error':'paused'}\n", "      n=c.execute('SELECT n FROM calls WHERE day=?',(day(),)).fetchone()\n", "      if not n or n[0]>=DAY_LIMIT:return 429,{'error':'daily request cap reached'}\n", "      c.execute('UPDATE calls SET n=n+1 WHERE day=?',(day(),))\n"]], [158, 161, ["    attempts.append(model);used=model\n", "    used_ctx=0 if model=='codex' else (ctx if model==choice else min(ctx or 16384,16384))\n", "    res=codex_invoke(cap_prompt(text,15000)) if model=='codex' else ollama_provider.invoke(cap_prompt(text,32000),model,used_ctx,limit)\n", "    if res[0]!=200:errors.append(model+':'+str(res[1].get('error','failed'))[:80])\n", "    return res\n"]], [163, 168, ["    # Reserve time for at most two fallback attempts, only in auto mode.\n", "    first=timeout if not automatic or selected==SMALL[0] and route=='local' else max(30,timeout-180)\n", "    result=call(selected,first) if ollama_provider.ready(selected) else (503,{'error':'local model unavailable'})\n", "    if not attempts:errors.append(selected+':unavailable')\n", "    if automatic and result[0]!=200:\n", "     remaining=timeout-int(time.monotonic()-start)\n", "     if selected!=SMALL[0] and remaining>=35 and ollama_provider.ready(SMALL[0]):\n", "      result=call(SMALL[0],max(15,remaining-(105 if route!='local' else 5)))\n", "     if result[0]!=200 and route!='local' and timeout-(time.monotonic()-start)>=95:result=call('codex',90)\n", "   else:result=call('codex',90)\n"]], [177, 178, ["    line=f\"{'/'.join(attempts) or 'unavailable'}:{action}; \"+('['+', '.join(errors)+']; ' if errors else '')\n"]], [179, 179, ["    if automatic and result[0]==200 and used!=choice:\n", "     setcfg(c,'job_model',used);setcfg(c,'job_ctx',str(used_ctx));choice=used;ctx=used_ctx\n"]], [245, 245, ["     if self.path=='/retry':\n", "      jid=d.get('id')\n", "      if type(jid)!=int or jid<1:return self.reply(400,{})\n", "      c.execute('BEGIN IMMEDIATE')\n", "      old=c.execute(\"SELECT j.goal,r.root,r.step,r.remaining,r.improve FROM jobs j JOIN rounds r ON r.id=j.id WHERE j.id=? AND j.status='failed'\",(jid,)).fetchone()\n", "      if not old:return self.reply(409,{'error':'only failed jobs with session records can be retried'})\n", "      if c.execute(\"SELECT 1 FROM rounds r JOIN jobs j ON j.id=r.id WHERE r.root=? AND j.status IN ('queued','running','waiting_approval')\",(old['root'],)).fetchone():return self.reply(409,{'error':'related work already active'})\n", "      if c.execute(\"SELECT count(*) FROM jobs WHERE status='queued'\").fetchone()[0]>=20:return self.reply(409,{})\n", "      now=int(time.time())\n", "      child=c.execute('INSERT INTO jobs(goal,created) VALUES(?,?)',(old['goal'],now)).lastrowid\n", "      c.execute('INSERT INTO rounds VALUES(?,?,?,?,?)',(child,old['root'],old['step']+1,old['remaining'],old['improve']))\n", "      c.execute(\"UPDATE jobs SET status='retried' WHERE id=?\",(jid,))\n", "      return self.reply(200,{'id':child})\n"]]]], "ollama_provider.py": ["f38cef724284ed152a2a2b1200e0ee2450ca861712bbb7c477a66ad560136192", "c8bfff9db07d0c33aeb5c1c48349db6d09e89e7a3e0f4a7b4bd398dfb9a8bc13", [[31, 32, ["    except subprocess.TimeoutExpired:return 502,{\"error\":\"Ollama timeout\"}\n", "    except subprocess.CalledProcessError as e:return 502,{\"error\":\"Ollama curl exit \"+str(e.returncode)}\n", "    except (ValueError,KeyError,TypeError):return 502,{\"error\":\"Ollama invalid response schema\"}\n", "    except Exception:return 502,{\"error\":\"Ollama request failed\"}\n"]]]], "bot.py": ["ed1df9aea9f2f4c306492b9cf9f227818826048f58a2d0892e2c99de32df16b9", "cfbdbe8a97f3a9f00460f7c4c2188d53dae977df895a6743b3b5de227cf4bdaf", [[3, 4, ["HELP = \"CAKE 원격 제어\\n일반 메시지: 작업 등록\\n/status 상태 확인\\n/jobs 최근 작업\\n/result 번호 결과 보기\\n/pause 신규 작업 시작 중단\\n/resume 재개\\n/model 모델 선택\\n/route 자동 모델 정책\\n/journal 세션 일지 (번호 선택 가능)\\n/retry 번호 실패 작업 재등록\\n/tune 추론 및 세션 설정\\n/bootstrap 도구 개발 시작\\n/requests 권한 요청 목록\\n/request 번호 상세\\n/approve 번호 승인\\n/deny 번호 거절\\n/resolve 번호 수동 작업 결과\\n/help 도움말\\n호스트 임의 명령 및 권한 상승은 지원하지 않습니다.\"\n"]], [25, 26, ["    s=s.encode('utf-8','replace').decode('utf-8')\n", "    s=re.sub(r'[\\x00-\\x08\\x0b-\\x1f\\x7f]', '', s)\n", "    return s.encode('utf-16-le')[:7000].decode('utf-16-le','ignore')\n"]], [92, 92, ["            elif text.startswith(\"/retry \"):\n", "                arg=text[7:].strip()\n", "                if not arg.isascii() or not arg.isdigit() or len(arg)>10:self.send(cid,\"/retry 실패 작업 번호\");return\n", "                r=self.broker(\"retry\",{\"id\":int(arg)})\n", "                self.send(cid,f\"후속 작업 #{r['id']} 등록. 기존 목표 및 체크포인트 유지. 일시정지 상태는 /resume\")\n"]], [161, 162, ["        except Exception as e:\n", "            print(\"Bot command failed:\",type(e).__name__,flush=True)\n"]], [197, 198, ["        if method not in {\"status\",\"submit\",\"pause\",\"resume\",\"model-selection\",\"tune\",\"improve\",\"requests\",\"approve\",\"deny\",\"resolve\",\"journal\",\"route\",\"retry\"}:raise ValueError(\"method\")\n"]], [205, 206, ["    telegram(\"setMyCommands\",{\"commands\":[{\"command\":x,\"description\":y} for x,y in [(\"status\",\"상태 확인\"),(\"jobs\",\"최근 작업\"),(\"result\",\"작업 결과\"),(\"pause\",\"신규 작업 일시정지\"),(\"resume\",\"작업 재개\"),(\"model\",\"모델 선택\"),(\"route\",\"자동 모델 정책\"),(\"journal\",\"세션 일지\"),(\"retry\",\"실패 작업 재등록\"),(\"tune\",\"설정 확인\"),(\"ctx\",\"로컬 컨텍스트\"),(\"timeout\",\"로컬 응답 제한\"),(\"again\",\"자동 후속 세션\"),(\"improve\",\"개선 및 재검토\"),(\"bootstrap\",\"도구 개발 시작\"),(\"requests\",\"권한 요청 목록\"),(\"request\",\"권한 요청 상세\"),(\"approve\",\"권한 요청 승인\"),(\"deny\",\"권한 요청 거절\"),(\"resolve\",\"수동 조치 결과 등록\"),(\"help\",\"도움말\")]]})\n"]]]]}""")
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
SAVE=$(mktemp -d /var/backups/cake-recovery.XXXXXX)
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

if [[ $initial == 0 ]]; then ctl resume >/dev/null; fi
trap - ERR
echo "SUCCESS: model fallback and Telegram journal/retry fixed. Send /journal 2, /retry 2, /resume in Telegram. Backup: $SAVE"

