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
if grep -q 'CAKE_FILE_ACTIONS_V1' "$B"; then echo "Already installed. Send /sprint_retry ID"; exit; fi
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
python3 - "$B" "$O" "$T" "$TMP" <<'PYCODE'
import pathlib,sys,hashlib,json
patches=json.loads('{"broker.py": ["f5831ad7018396e6b10cbcf7546ab5ef47af4d351f92e6bf9c7c199f13f9e308", "02013423ef314076cb96f0054f806ce9010dc1e51a231f72e8ee1530668c95dc", [[10, 10, ["# CAKE_FILE_ACTIONS_V1\\n"]], [223, 223, ["     if parsed==ollama_provider.FEEDBACK:action=\'validation_rejected\'\\n"]], [226, 226, ["    if action==\'validation_rejected\':\\n", "     old=c.execute(\\"SELECT events FROM journal WHERE id=?\\",(jid,)).fetchone()\\n", "     if old and old[0].count(\':validation_rejected;\')>=2:\\n", "      action=\'provider_error\'\\n", "      errors.append(\'repeated validation rejection; no command executed\')\\n", "      result=(502,{\'error\':\'Repeated command validation rejection\'})\\n"]], [243, 244, ["    if result[0]!=200 and not sp and choice==\'codex\':setcfg(c,\'paused\',\'1\')\\n"]], [565, 567, ["      final_state=\'continued\' if exhausted and result.startswith(\'스프린트 후속 작업 #\') else (\'done\' if ok else \'failed\')\\n", "      c.execute(\\"UPDATE jobs SET status=?,result=? WHERE id=? AND status=\'running\'\\",(final_state,result[:8000],jid))\\n", "      journal_end(c,jid,final_state,result)\\n"]]]], "bot.py": ["46386b143cfd16f3da6f77520f7bfa4a57d62ea08fa12d172865d190330e83e6", "46386b143cfd16f3da6f77520f7bfa4a57d62ea08fa12d172865d190330e83e6", []], "ollama_provider.py": ["0b81ffc6cd5208b9a0b1fcaa025e6d39f9349092c243d375665529d358b682a7", "653b8871b4c3cff35e0709bad9f548b6e405203820ba6bd98c8a8bf25ec3debd", [[0, 1, ["import json, subprocess, time, re, base64, zlib, shlex\\n"]], [4, 5, ["MODEL_ACTIONS=ACTIONS+[\\"write_file\\",\\"write_chunk\\"]\\n", "SCHEMA={\\"type\\":\\"object\\",\\"properties\\":{\\"action\\":{\\"type\\":\\"string\\",\\"enum\\":MODEL_ACTIONS},\\"command\\":{\\"type\\":\\"string\\",\\"maxLength\\":2000},\\"report\\":{\\"type\\":\\"string\\",\\"maxLength\\":7000}},\\"required\\":[\\"action\\",\\"command\\",\\"report\\"],\\"additionalProperties\\":False}\\n"]], [20, 20, ["# CAKE_FILE_ACTIONS_V1\\n", "# The guest worker remains unchanged. Only validated, bounded local file operations\\n", "# are lowered to its existing shell action; never run a model\'s oversized shell.\\n", "FEEDBACK={\\"action\\":\\"shell\\",\\"command\\":\\"printf \'%s\\\\\\\\n\' \'CAKE_VALIDATION_REJECTED: no requested action ran. Use write_file for code, or write_chunk with PATH:OFFSET (UTF-8 bytes); keep shell commands under 2000 characters.\'\\",\\"report\\":\\"CAKE_VALIDATION_REJECTED: no requested action executed\\"}\\n", "FILE_ERRORS=(\\"invalid candidate path\\",\\"invalid chunk offset\\",\\"file action payload too large\\",\\"file action exceeds transport limit\\")\\n", "RECOVERABLE=(\\"command exceeds limit\\",)+FILE_ERRORS\\n", "FILE_PROGRAM=\\"\\"\\"import pathlib,sys,os,zlib,base64,tempfile\\n", "p=pathlib.Path(sys.argv[1]);root=pathlib.Path.cwd()\\n", "if p.is_absolute() or \'..\' in p.parts or (root/p).resolve()!=root/p:raise ValueError(\'unsafe path\')\\n", "p.parent.mkdir(parents=True,exist_ok=True)\\n", "if (root/p).resolve()!=root/p:raise ValueError(\'unsafe path\')\\n", "b=zlib.decompress(base64.b64decode(sys.argv[2]))\\n", "o=int(sys.argv[3])\\n", "if o<0:\\n", " f=tempfile.NamedTemporaryFile(dir=p.parent,delete=False)\\n", " try:\\n", "  with f:f.write(b)\\n", "  os.replace(f.name,p)\\n", " finally:\\n", "  if os.path.exists(f.name):os.unlink(f.name)\\n", "else:\\n", " fd=os.open(p,os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)\\n", " with os.fdopen(fd,\'r+b\') as f:\\n", "  f.seek(0,2);n=f.tell()\\n", "  if n>=o+len(b):\\n", "   f.seek(o)\\n", "   if f.read(len(b))!=b:raise ValueError(\'offset conflict\')\\n", "  else:\\n", "   if n!=o:raise ValueError(\'offset conflict\')\\n", "   f.write(b)\\n", "print(\'CAKE_FILE_OK bytes=\'+str(p.stat().st_size))\\"\\"\\"\\n", "def file_action(action,command,content):\\n", "    offset=-1\\n", "    path=command\\n", "    if action==\\"write_chunk\\":\\n", "        path,sep,raw=command.rpartition(\\":\\")\\n", "        if not sep or not re.fullmatch(r\\"[0-9]{1,7}\\",raw):raise ValueError(\\"invalid chunk offset\\")\\n", "        offset=int(raw)\\n", "    # Candidate workspace only; no dot components or shell metacharacters.\\n", "    if len(path)>160 or not re.fullmatch(r\\"(?:lab-[0-9]+/(?:[A-Za-z0-9_][A-Za-z0-9_.-]*/)*[A-Za-z0-9_][A-Za-z0-9_.-]*|progress-[0-9]+[.]md)\\",path):\\n", "        raise ValueError(\\"invalid candidate path\\")\\n", "    raw=content.encode(\\"utf-8\\")\\n", "    if len(raw)>8192:raise ValueError(\\"file action payload too large\\")\\n", "    data=base64.b64encode(zlib.compress(raw,9)).decode(\\"ascii\\")\\n", "    cmd=\\"python3 -c \\"+shlex.quote(FILE_PROGRAM)+\\" \\"+shlex.quote(path)+\\" \\"+shlex.quote(data)+\\" \\"+str(offset)\\n", "    if len(cmd)>2000:raise ValueError(\\"file action exceeds transport limit\\")\\n", "    return {\\"action\\":\\"shell\\",\\"command\\":cmd,\\"report\\":\\"Candidate file write requested: \\"+path+\\"; verify tool output.\\"}\\n"]], [33, 34, ["    if not isinstance(d,dict) or d.get(\\"action\\") not in MODEL_ACTIONS:raise ValueError(\\"invalid action\\")\\n"]], [41, 42, ["    if action in (\\"write_file\\",\\"write_chunk\\"):\\n", "        return file_action(action,d[\\"command\\"],d[\\"report\\"])\\n", "    if len(d[\\"command\\"])>2000:\\n", "        # Strictly recognize ONLY a single quoted heredoc, no chained shell.\\n", "        m=re.fullmatch(r\\"cat\\\\s*>\\\\s*([A-Za-z0-9_./-]+)\\\\s*<<\\\\s*\'([A-Za-z0-9_]+)\'[ \\\\t]*\\\\n([\\\\s\\\\S]*?)(?:\\\\n)\\\\2[ \\\\t]*\\\\n?\\",d[\\"command\\"])\\n", "        if m and not re.search(r\\"(?m)^\\"+re.escape(m[2])+r\\"$\\",m[3]):\\n", "            return file_action(\\"write_file\\",m[1],m[3]+\\"\\\\n\\")\\n", "        raise ValueError(\\"command exceeds limit\\")\\n"]], [50, 50, ["    system+=(\\" FILE TOOLS: For code use action write_file, command = relative path like lab-6/module.py, report = full text content. \\"\\n", "             \\"For larger files use action write_chunk, command = path:byte_offset (for example lab-6/module.py:0), report = next small UTF-8 text segment, at most 600 bytes recommended. \\"\\n", "             \\"Read actual byte size or the CAKE_FILE_OK bytes output to choose the next offset; repeated identical chunks are safe. Only lab-N directories and progress-N.md files are allowed. \\"\\n", "             \\"Do not use shell heredocs or giant Python -c commands for source files. A validation rejection means nothing was written. Continue with a smaller chunk. \\"\\n", "             \\"Example: {\\\\\\"action\\\\\\":\\\\\\"write_file\\\\\\",\\\\\\"command\\\\\\":\\\\\\"lab-6/demo.py\\\\\\",\\\\\\"report\\\\\\":\\\\\\"print(123)\\\\\\\\n\\\\\\"}.\\")\\n"]], [52, 52, ["    rejected=False\\n"]], [56, 57, ["        prompt=system if not i else system+\\" Previous reply was rejected. If writing code, use write_chunk with at most 600 UTF-8 bytes and the correct byte offset. Otherwise use a small shell action. Return exactly action, command, report.\\"\\n"]], [64, 65, ["        except ValueError as e:\\n", "            reason=str(e)\\n", "            if reason in RECOVERABLE:rejected=True\\n", "            error=\\"Ollama schema: \\"+reason if reason in (\\"missing message\\",\\"empty content\\",\\"truncated or invalid JSON\\",\\"invalid action\\",\\"unexpected fields\\",\\"missing fields\\",\\"invalid field type\\",\\"command exceeds limit\\",\\"missing shell command\\",\\"missing report\\",\\"report exceeds limit\\")+FILE_ERRORS else \\"Ollama invalid response\\"\\n"]], [66, 66, ["    if rejected:return 200,{\\"text\\":json.dumps(FEEDBACK,ensure_ascii=False)}\\n"]]]]}')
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
SAVE=$(mktemp -d /var/backups/cake-file-actions.XXXXXX)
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
echo "SUCCESS: bounded candidate file actions installed. Send /sprint_retry ID then /resume. Backup: $SAVE"





