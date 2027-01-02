#!/usr/bin/env bash
# CAKE node bridge v1.3. One installer, Linux systemd hub and Linux SSH nodes.
# Root setup is explicit; no unrestricted remote shell, stored passwords or cloud calls.
set -Eeuo pipefail
umask 077
SELF=$(readlink -f "$0")
BASE=/usr/local/libexec
CONF=/etc/cake-nodes
ST=/var/lib/cake-nodes
UNIT=/etc/systemd/system/cake-node-bridge.service
die(){ echo "ERROR: $*" >&2; exit 1; }
usage(){
 cat <<'USAGE'
sudo bash cake-node-setup-v1.sh --hub          # existing CAKE N100
sudo bash cake-node-setup-v1.sh --enroll pi pi@192.168.0.101
sudo bash cake-node-setup-v1.sh --allow-service example.service
sudo bash cake-node-setup-v1.sh --allow-package nginx
sudo cake-nodes list
sudo cake-nodes inspect n100
sudo cake-nodes forget pi
sudo systemctl disable --now cake-node-bridge.service
--enroll requires SSH and sudo on the remote; verify SSH host fingerprint.
--allow-* applies only to the machine where invoked. Owner should review unit and package.
USAGE
}
[[ "${1:-}" != --help && "${1:-}" != -h ]] || { usage; exit; }
[[ $EUID == 0 ]] || die 'Run with sudo'
for x in python3 install systemctl; do command -v "$x" >/dev/null || die "Missing $x"; done
[[ -d /run/systemd/system ]] || die 'Requires Linux with systemd'
install -d -m 0755 "$BASE"
install -d -m 0700 "$CONF" "$ST"
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
cat > "$TMP/cake-node-op" <<'PY'
#!/usr/bin/python3 -I
import json, os, re, sys, shutil, subprocess, platform, socket, pathlib, tempfile
P = pathlib.Path('/etc/cake-nodes/policy.json')
DEFAULT = {'packages':['git','curl','jq','sqlite3','tmux','unzip','python3-venv','openjdk-21-jre-headless'],
           'services':[]}
PKG = re.compile(r'[a-z0-9](?:[a-z0-9+.-]{0,62}[a-z0-9])?\Z')
UNIT = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9_.@-]{0,95}\.service\Z')
ENV = {'PATH':'/usr/sbin:/usr/bin:/sbin:/bin','LANG':'C.UTF-8','LC_ALL':'C.UTF-8','DEBIAN_FRONTEND':'noninteractive'}
READ = {'inventory','capabilities','service-status'}
WRITE = {'package-install','service-start','service-stop','service-restart'}
def policy():
    if not P.exists(): return DEFAULT
    with P.open() as f: return json.load(f)
def run(argv, timeout=20):
    # Commands and arguments determined by the capability, never shell.
    with tempfile.TemporaryFile() as out:
        try:
            p=subprocess.run(argv,stdin=subprocess.DEVNULL,stdout=out,stderr=out,
                             env=ENV,cwd='/',timeout=timeout,check=False)
            out.seek(0)
            return p.returncode,out.read(16384).decode('utf8','replace')
        except subprocess.TimeoutExpired:
            return 124,'timeout; result uncertain; check host status before retry'
        except OSError:
            return 127,'command not available'
def inventory():
    m={}
    for line in pathlib.Path('/proc/meminfo').read_text().splitlines():
        k,_,v=line.partition(':')
        if k in ('MemTotal','MemAvailable'):m[k]=round(int(v.split()[0])/1048576,2)
    d=shutil.disk_usage('/')
    osname=platform.system()
    try: osname=platform.freedesktop_os_release().get('PRETTY_NAME',osname)
    except OSError: pass
    ret={'host':socket.gethostname(),'os':osname,'arch':platform.machine(),'cpus':os.cpu_count(),
         'ram_gib':m.get('MemTotal'),'free_ram_gib':m.get('MemAvailable'),
         'root_free_gib':round(d.free/2**30,1),'root_total_gib':round(d.total/2**30,1),
         'load1':round(os.getloadavg()[0],2)}
    code,out=run(['/usr/bin/nvidia-smi','--query-gpu=name,memory.total,memory.free,utilization.gpu','--format=csv,noheader,nounits'],4)
    if code==0: ret['nvidia_gpus']=out.strip().splitlines()[:4]
    else:
        code,out=run(['/usr/bin/lspci','-mm'],4)
        if code==0:ret['display_devices']=[s[:160] for s in out.splitlines() if 'VGA compatible controller' in s or '3D controller' in s][:4]
    return ret
def validate(req, pol):
    if not isinstance(req,dict) or set(req)!={'action','arg'}:raise ValueError('invalid request fields')
    a,b=req['action'],req['arg']
    if type(a) is not str or type(b) is not str:raise ValueError('invalid request types')
    if a in ('inventory','capabilities') and b=='':return
    if a=='package-install' and PKG.fullmatch(b) and b in pol['packages']:return
    if a in ('service-status','service-start','service-stop','service-restart') and UNIT.fullmatch(b) and b in pol['services']:return
    raise ValueError('action or target not allowed on this node')
def operate(req):
    pol=policy(); validate(req,pol); a,b=req['action'],req['arg']
    if a=='inventory':return {'ok':True,'data':inventory()}
    if a=='capabilities':return {'ok':True,'data':pol}
    if a=='package-install':
        if not pathlib.Path('/usr/bin/apt-get').is_file():return {'ok':False,'data':'apt-get unavailable'}
        # Prevent apt pattern matching: require an exact known package record.
        code,meta=run(['/usr/bin/apt-cache','show','--no-all-versions',b],15)
        if code!=0 or not any(line=='Package: '+b for line in meta.splitlines()):
            return {'ok':False,'data':f'{b}: no exact package in current apt index; owner may need apt-get update'}
        # Only packages explicitly allowed by the owner, no user flags or foreign repositories.
        code,_=run(['/usr/bin/apt-get','-y','--no-install-recommends','--no-remove','install',b],420)
        return {'ok':code==0,'data':f'apt-get install {b}: exit {code}; verify before retrying' if code else f'{b}: installed or already present'}
    if a=='service-status':
        code,out=run(['/usr/bin/systemctl','show','--no-pager','-p','LoadState','-p','ActiveState','-p','SubState','--',b])
        return {'ok':code==0,'data':out.strip()[:300] if code==0 else f'systemctl show exit {code}'}
    code,_=run(['/usr/bin/systemctl',a.removeprefix('service-'),'--',b],90)
    return {'ok':code==0,'data':f'{a} {b}: exit {code}'}
def main():
    try:
        raw=sys.stdin.buffer.read(2049)
        if len(raw)>2048:raise ValueError('request too large')
        if len(sys.argv)!=1:raise ValueError('arguments not permitted')
        result=operate(json.loads(raw))
    except (ValueError,TypeError,KeyError,OSError) as e:
        result={'ok':False,'data':str(e)[:160] if isinstance(e,ValueError) else type(e).__name__}
    print(json.dumps(result,ensure_ascii=True,separators=(',',':')))
if __name__=='__main__':main()
PY
cat > "$TMP/cake-node-hub" <<'PY'
#!/usr/bin/python3 -I
import os,sys,re,json,sqlite3,time,subprocess,pathlib,urllib.request,urllib.error,ipaddress
CONF=pathlib.Path('/etc/cake-nodes')
STATE=pathlib.Path('/var/lib/cake-nodes')
REG=CONF/'nodes.json'
TOKEN=pathlib.Path('/var/lib/cake-operator.token')
ID=re.compile(r'[a-z0-9][a-z0-9-]{0,31}\Z')
HOST=re.compile(r'[A-Za-z0-9][A-Za-z0-9.-]{0,252}\Z')
ACTION=re.compile(r'manual: node ([a-z0-9][a-z0-9-]{0,31}) (inventory|capabilities|service-status|service-start|service-stop|service-restart|package-install)(?: ([A-Za-z0-9][A-Za-z0-9_.@+-]{0,95}))?\Z')
READ={'inventory','capabilities','service-status','list'}
def registry():return json.loads(REG.read_text()) if REG.exists() else {'n100':{'kind':'local'}}
def save(reg):
    p=REG.with_suffix('.tmp')
    with p.open('w') as f:json.dump(reg,f,indent=2)
    os.chmod(p,0o600);p.replace(REG)
def parse(detail):
    if detail=='manual: node list':return ('','list','')
    m=ACTION.fullmatch(detail)
    if not m:return None
    n,a,b=m.groups(); b=b or ''
    if (a in ('inventory','capabilities')) != (b==''):return None
    return n,a,b
def api(method,data):
    token=TOKEN.read_text().strip()
    req=urllib.request.Request('http://127.0.0.1:8766/'+method,
        json.dumps(data).encode(),{'Authorization':'Bearer '+token,'Content-Type':'application/json'})
    # Fixed loopback URL; ignore environment proxies.
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req,timeout=12) as f:
        return json.load(f)
def ssh_args(host):
    return ['/usr/bin/ssh','-T','-F','/dev/null','-o','BatchMode=yes','-o','IdentitiesOnly=yes',
            '-o','StrictHostKeyChecking=yes','-o','UserKnownHostsFile='+str(CONF/'known_hosts'),
            '-o','GlobalKnownHostsFile=/dev/null','-o','ConnectTimeout=10','-o','ClearAllForwardings=yes',
            '-o','ServerAliveInterval=15','-o','ServerAliveCountMax=2','-i',str(CONF/'hub_id_ed25519'),
            'cake-node@'+host,'cake-node']
def dispatch(n,a,b):
    reg=registry()
    if a=='list':
        return {'ok':True,'data':sorted(reg)}
    node=reg.get(n)
    if not node:return {'ok':False,'data':'node not registered'}
    cmd=['/usr/local/libexec/cake-node-op'] if node['kind']=='local' else ssh_args(node['host'])
    try:
        cp=subprocess.run(cmd,input=json.dumps({'action':a,'arg':b}),text=True,
                          stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=465,check=False)
        if cp.returncode:return {'ok':False,'data':f'node transport exit {cp.returncode}; outcome may be uncertain'}
        result=json.loads(cp.stdout)
        if not isinstance(result,dict) or type(result.get('ok')) is not bool or 'data' not in result:raise ValueError()
        return result
    except (ValueError,OSError,subprocess.TimeoutExpired) as e:
        return {'ok':False,'data':f'{type(e).__name__}; outcome may be uncertain; inspect before retry'}
def clip(result,n,a,b):
    # Existing broker only accepts 800 chars in /resolve. Preserve a valid human-readable summary.
    body=json.dumps(result['data'],ensure_ascii=False,separators=(',',':'))
    return ('CAKE NODE '+('OK' if result['ok'] else 'FAILED')+' '+(n or 'hub')+' '+a+' '+b+' : '+body)[:780]
def process_once(db,call=api,execute=dispatch,min_id=0):
    rows=call('requests',{}).get('requests',[])
    for row in rows:
        action=parse(row.get('detail',''))
        if not action or row.get('kind')!='manual':continue
        rid=row['id']; state=row['state']
        if state not in ('pending','approved_manual'):continue
        if type(rid) is not int or rid<=min_id:continue
        n,a,b=action
        if state=='pending':
            if a not in READ:continue
            # Read-only capabilities pre-authorized at hub installation.
            if call('approve',{'id':rid}).get('state')!='approved_manual':continue
        record=db.execute('SELECT state,note FROM ops WHERE id=?',(rid,)).fetchone()
        if record is None:
            # Persist intent BEFORE side effect. Never automatically re-run an ambiguous mutation.
            with db:db.execute('INSERT INTO ops VALUES(?,?,?,?)',(rid,'running','',int(time.time())))
            result=execute(*action); note=clip(result,*action)
            with db:db.execute('UPDATE ops SET state=?,note=? WHERE id=?',('report',note,rid))
        elif record[0]=='running':
            note='CAKE NODE outcome uncertain after interruption. Check node state. Automatic repeat blocked.'
            with db:db.execute('UPDATE ops SET state=?,note=? WHERE id=?',('report',note,rid))
        else:note=record[1]
        if record and record[0]=='resolved':continue
        resolved=call('resolve',{'id':rid,'note':note})
        if resolved.get('state')=='resolved':
            with db:db.execute('UPDATE ops SET state=? WHERE id=?',('resolved',rid))
def daemon():
    db=sqlite3.connect(STATE/'operations.db',timeout=10)
    db.execute('CREATE TABLE IF NOT EXISTS ops(id INTEGER PRIMARY KEY,state TEXT NOT NULL,note TEXT NOT NULL,created INTEGER NOT NULL)')
    min_id=int((STATE/'initial-approval-id').read_text())
    while True:
        try:process_once(db,min_id=min_id)
        except Exception as e:print('bridge:',type(e).__name__,flush=True)
        time.sleep(3)
def main():
    args=sys.argv[1:]
    if args==['daemon']:daemon()
    elif args==['list']:print(json.dumps(registry(),indent=2))
    elif len(args)==2 and args[0]=='inspect' and ID.fullmatch(args[1]):print(json.dumps(dispatch(args[1],'inventory',''),indent=2))
    elif len(args)==2 and args[0]=='forget' and ID.fullmatch(args[1]) and args[1]!='n100':
        reg=registry();reg.pop(args[1],None);save(reg);print('Removed from hub registry; revoke hub key on remote to fully disconnect.')
    elif len(args)==3 and args[0]=='register' and ID.fullmatch(args[1]) and args[1]!='n100' and HOST.fullmatch(args[2]):
        reg=registry()
        if args[1] in reg and reg[args[1]]!={'kind':'ssh','host':args[2]}:raise SystemExit('ID already used')
        reg[args[1]]={'kind':'ssh','host':args[2]}
        # Verify actual restricted SSH capability before committing.
        cp=subprocess.run(ssh_args(args[2]),input='{"action":"inventory","arg":""}',text=True,
                          stdout=subprocess.PIPE,timeout=30,check=True)
        result=json.loads(cp.stdout)
        if not result.get('ok'):raise SystemExit('Node probe failed')
        save(reg);print('Registered '+args[1]);print(json.dumps(result,indent=2))
    else:raise SystemExit('usage: cake-nodes list | inspect NODE | forget NODE | register ID HOST')
if __name__=='__main__':main()
PY
init_policy(){
 if [[ ! -e $CONF/policy.json ]]; then
  python3 - "$CONF/policy.json" <<'PY'
import json,sys
json.dump({'packages':['git','curl','jq','sqlite3','tmux','unzip','python3-venv','openjdk-21-jre-headless'],'services':[]},open(sys.argv[1],'w'),indent=2)
PY
 fi
}
install_op(){ init_policy; install -o root -g root -m 0755 "$TMP/cake-node-op" "$BASE/cake-node-op"; }
configure_remote(){
 local pub="$1" sshhome=/var/lib/cake-node-login
 [[ "$pub" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+$ ]] || die 'Invalid hub public key'
 command -v visudo >/dev/null && command -v sshd >/dev/null || die 'Requires sudo and openssh-server'
 printf '%s\n' "$pub" > "$TMP/key"
 ssh-keygen -lf "$TMP/key" >/dev/null || die 'Invalid public key'
 if getent passwd cake-node >/dev/null; then
  [[ "$(getent passwd cake-node | cut -d: -f6)" == "$sshhome" ]] || die 'Existing cake-node account has different home'
  [[ "$(id -Gn cake-node)" == "cake-node" ]] || die 'Unexpected groups on existing node account' 
 else
  useradd --system --user-group --home-dir "$sshhome" --shell /bin/sh cake-node
 fi
 install -d -o root -g root -m 0755 "$sshhome" "$sshhome/.ssh"
 printf 'restrict,command="/usr/bin/sudo -n /usr/local/libexec/cake-node-op" %s\n' "$pub" > "$TMP/authorized_keys"
 if [[ -e "$sshhome/.ssh/authorized_keys" ]] && ! cmp -s "$TMP/authorized_keys" "$sshhome/.ssh/authorized_keys"; then die 'Different hub key already enrolled; owner must revoke it first'; fi
 printf 'cake-node ALL=(root) NOPASSWD: /usr/local/libexec/cake-node-op ""\n' > "$TMP/sudoers"
 visudo -cf "$TMP/sudoers" >/dev/null
 install_op
 install -o root -g root -m 0440 "$TMP/sudoers" /etc/sudoers.d/cake-node
 install -o root -g root -m 0644 "$TMP/authorized_keys" "$sshhome/.ssh/authorized_keys"
 echo 'Restricted Linux node ready. No password stored. SSH configuration unchanged.'
}
hub_setup(){
 local broker=/opt/cake-bootstrap/broker.py initial
 [[ -f "$broker" && ! -L "$broker" && -s /var/lib/cake-operator.token ]] || die 'Existing CAKE broker required'
 systemctl is-active --quiet cake-broker.service || die 'CAKE broker inactive'
 systemctl is-active --quiet cake-telegram.service || die 'CAKE Telegram inactive'
 command -v ssh-keygen >/dev/null && command -v flock >/dev/null || die 'Missing OpenSSH client or flock'
 exec 9>/run/lock/cake-provider-switch.lock
 flock -n 9 || die 'Another node setup is running'
 install_op
 install -o root -g root -m 0755 "$TMP/cake-node-hub" /usr/local/sbin/cake-nodes
 if [[ ! -s $CONF/hub_id_ed25519 ]]; then ssh-keygen -q -t ed25519 -N '' -C cake-node-hub -f "$CONF/hub_id_ed25519"; fi
 if [[ ! -f $CONF/nodes.json ]]; then printf '{"n100":{"kind":"local"}}\n' > "$CONF/nodes.json"; fi
 # Requests approved before installation were manual-only, never execution grants.
 if [[ ! -e "$ST/initial-approval-id" ]]; then
  python3 - "$ST/initial-approval-id" <<'CUTOFF'
import sqlite3,sys,pathlib
with sqlite3.connect('file:/var/lib/cake-broker/state.db?mode=ro',uri=True) as c:
 n=c.execute('SELECT COALESCE(MAX(id),0) FROM approvals').fetchone()[0]
p=pathlib.Path(sys.argv[1]);p.write_text(str(n)+'\n');p.chmod(0o600)
CUTOFF
 fi
 # Append to the existing guest task instruction only; no change to its permissions.
 python3 - "$broker" "$TMP/broker.py" <<'PATCH'
import pathlib,re,sys
src=pathlib.Path(sys.argv[1]).read_text()
marker='CAKE_NODE_BRIDGE_V1'
if marker not in src:
    # Known exact assignment forms from the foundation and adaptive journal upgrades.
    # The adaptive form is retained by the later local/chat/sprint/schema/file-action upgrades.
    anchors=(
        "job['goal']=note+job['goal']",
        "job['goal']=note+memory(c,r['root'])+\"Original owner goal: \"+job['goal']",
    )
    pattern=r"(?m)^([ ]+)(?:"+"|".join(re.escape(a) for a in anchors)+r")[ ]*$"
    ms=list(re.finditer(pattern,src))
    if len(ms)!=1:
        raise SystemExit("Broker prompt version mismatch; unchanged. Diagnostic: grep -nF \"job['goal']=\" /opt/cake-bootstrap/broker.py")
    m=ms[0]
    instruction=("CAKE_NODE_BRIDGE_V1: Managed-node tools use action approval and report EXACTLY one of the following, without extra text: "
      "manual: node list ; manual: node NODE inventory ; manual: node NODE capabilities ; manual: node NODE service-status UNIT.service ; "
      "manual: node NODE package-install PACKAGE ; manual: node NODE service-start UNIT.service ; manual: node NODE service-stop UNIT.service ; manual: node NODE service-restart UNIT.service. "
      "Use list then inventory/capabilities to select a registered node. Read-only requests are automatically processed by the owner-installed bridge. "
      "Mutation requests require owner approval and a target allowlisted on the node. Wait for follow-up with actual outcome. Do not repeat successful or uncertain actions. "
      "No arbitrary shell on host, no policy changes, no credentials, no guest isolation changes. For code/config deployment not supported by these capabilities, request a specific manual step. ")
    src=src[:m.start()]+m[1]+'note+='+repr(instruction)+'\n'+src[m.start():]
compile(src,sys.argv[1],'exec')
pathlib.Path(sys.argv[2]).write_text(src)
PATCH
 cat > "$TMP/api.py" <<'PY'
import json,sys,urllib.request,urllib.error,pathlib,time
t=pathlib.Path('/var/lib/cake-operator.token').read_text().strip()
opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
def call(method,timeout=8):
 r=urllib.request.Request('http://127.0.0.1:8766/'+method,b'{}',{'Authorization':'Bearer '+t,'Content-Type':'application/json'})
 with opener.open(r,timeout=timeout) as f:return json.load(f)
def brief(e):
 return 'HTTP '+str(e.code) if isinstance(e,urllib.error.HTTPError) else type(e).__name__
mode=sys.argv[1]
if mode=='wait':
 deadline=time.monotonic()+45
 last='no response'
 while time.monotonic()<deadline:
  try:
   status=call('status',8);requests=call('requests',5)
   if not isinstance(status,dict) or 'paused' not in status or not isinstance(requests,dict) or not isinstance(requests.get('requests'),list):
    raise ValueError('unexpected response')
   print('Broker HTTP ready (status and requests)')
   sys.exit(0)
  except (OSError,ValueError,TypeError,KeyError) as e:
   last=brief(e)
   if isinstance(e,urllib.error.HTTPError) and e.code in (401,403,404):break
   time.sleep(1)
 print('Broker HTTP not ready: '+last,file=sys.stderr);sys.exit(1)
try:print(json.dumps(call(mode)))
except (OSError,ValueError,TypeError,KeyError) as e:
 print('Broker request failed: '+brief(e),file=sys.stderr);sys.exit(1)
PY
 # No app restart while jobs are running. Do not change provider, VM or pairing.
 echo 'Checking existing broker readiness'
 python3 "$TMP/api.py" wait || die 'Existing broker is not ready. Check: sudo journalctl -u cake-broker -n 25 --no-pager'
 initial=$(python3 "$TMP/api.py" status | python3 -c 'import sys,json; s=json.load(sys.stdin)["paused"]; print("1" if s in (True,1,"1") else "0")')
 if ! cmp -s "$broker" "$TMP/broker.py"; then
  local save
  save=$(mktemp -d /var/backups/cake-nodes.XXXXXX)
  restore_paused(){
   if [[ "$initial" == 0 ]]; then
    if ! python3 "$TMP/api.py" resume >/dev/null; then
     echo 'Could not restore running state. Use /resume only when the broker is healthy.' >&2
     return 1
    fi
   fi
  }
  restore_old(){
   echo 'Restoring previous broker source.'
   cp -a "$save/broker.py" "$broker" || return 1
   if ! systemctl restart cake-broker.service || ! python3 "$TMP/api.py" wait; then
    echo 'Original broker source restored but service not ready. Check: sudo journalctl -u cake-broker -n 25 --no-pager' >&2
    return 1
   fi
   systemctl restart cake-telegram.service || return 1
   restore_paused
  }
  idle(){ python3 - <<'PY'
import sqlite3,sys
with sqlite3.connect('file:/var/lib/cake-broker/state.db?mode=ro',uri=True) as c:
 running=c.execute("SELECT 1 FROM jobs WHERE status='running'").fetchone()
 sprint_table=c.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='sprints'").fetchone()
 sprint=sprint_table and c.execute("SELECT 1 FROM sprints WHERE state IN ('queued','running')").fetchone()
 backup=c.execute("SELECT v FROM config WHERE k='backup'").fetchone()
 sys.exit(1 if running or sprint or (backup and backup[0]=='checking') else 0)
PY
  }
  echo 'Waiting for active work/sprint/backup to finish (up to 120s).'
  for i in {1..24}; do idle && break; sleep 5; done
  if ! idle; then die 'Work/sprint/backup still active. Broker left unchanged; retry once idle.'; fi
  python3 "$TMP/api.py" pause >/dev/null
  sleep 2
  if ! idle; then restore_paused || true; die 'New job started. Broker left unchanged; retry later.'; fi
  cp -a "$broker" "$save/broker.py"
  # Type=simple returns before Python binds its HTTP sockets. Verify readiness,
  # not just systemctl's return code, on both new code and rollback.
  if ! install -o root -g root -m 0644 "$TMP/broker.py" "$broker" ||
     ! systemctl restart cake-broker.service ||
     ! python3 "$TMP/api.py" wait ||
     ! systemctl restart cake-telegram.service ||
     ! python3 "$TMP/api.py" wait; then
    echo 'New broker did not become ready. Rolling back.' >&2
    if restore_old; then
     die 'Previous broker restored and HTTP verified. Check the broker journal for the failed start.'
    else
     die 'Rollback source restored if possible; broker readiness unconfirmed. Check the broker journal.'
    fi
  fi
  restore_paused || echo 'Broker installed; owner must check paused state.'
  echo "Previous broker saved in $save"
 fi
 cat > "$TMP/unit" <<'UNIT'
[Unit]
Description=CAKE bounded managed-node approval bridge
After=network-online.target cake-broker.service
Wants=network-online.target
[Service]
Type=simple
ExecStart=/usr/local/sbin/cake-nodes daemon
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
UNIT
 install -o root -g root -m 0644 "$TMP/unit" "$UNIT"
 systemctl daemon-reload
 systemctl enable --now cake-node-bridge.service
 systemctl restart cake-node-bridge.service
 systemctl is-active --quiet cake-node-bridge.service || die 'Bridge inactive'
 /usr/local/sbin/cake-nodes inspect n100
 echo 'SUCCESS: N100 local node available. Read-only requests auto-run; mutations require Telegram approval.'
 echo 'Existing model, guest, network, and Telegram credentials unchanged.'
}
case "${1:---hub}" in
 --hub) [[ $# -le 1 ]] || die 'Unexpected arguments'; hub_setup ;;
 --node) [[ $# == 2 ]] || die 'Public key required'; configure_remote "$2" ;;
 --enroll)
  [[ $# == 3 ]] || die 'Usage: --enroll ID user@host'
  [[ -x /usr/local/sbin/cake-nodes && -s $CONF/hub_id_ed25519.pub ]] || die 'Run --hub first'
  [[ "$2" =~ ^[a-z0-9][a-z0-9-]{0,31}$ && "$2" != n100 && "$3" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*@[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || die 'Invalid node ID or SSH address'
  [[ -f "$SELF" ]] || die 'Run from saved script file'
  python3 - "$SELF" "$2" "$3" <<'ENROLL'
import sys,pathlib,base64,shlex,subprocess,os
script,id,target=sys.argv[1:]
conf=pathlib.Path('/etc/cake-nodes')
pub=' '.join((conf/'hub_id_ed25519.pub').read_text().split()[:2])
b64=base64.b64encode(pathlib.Path(script).read_bytes()).decode()
# Single interactive SSH login; sudo asks for the remote owner's password if needed.
remote='set -eu; p=$(mktemp); trap \'rm -f "$p"\' EXIT; printf %s '+shlex.quote(b64)+' | base64 -d > "$p"; sudo bash "$p" --node '+shlex.quote(pub)
# Python itself is fed through a heredoc; never inherit that stdin for interactive SSH.
# Attach all SSH streams to the actual controlling terminal so SSH can enable raw
# mode and the remote sudo prompt can disable input echo.
try:
 tty=os.open('/dev/tty',os.O_RDWR|os.O_CLOEXEC)
except OSError:
 raise SystemExit('Enrollment requires an interactive terminal (SSH or local console).')
try:
 if not os.isatty(tty):raise SystemExit('Enrollment requires a real terminal.')
 subprocess.run(['ssh','-tt','-F','/dev/null','-o','StrictHostKeyChecking=ask','-o','UserKnownHostsFile='+str(conf/'known_hosts'),'-o','GlobalKnownHostsFile=/dev/null','-o','ClearAllForwardings=yes',target,remote],stdin=tty,stdout=tty,stderr=tty,check=True)
finally:
 os.close(tty)
subprocess.run(['/usr/local/sbin/cake-nodes','register',id,target.split('@',1)[1]],check=True)
ENROLL
  ;;
 --allow-service|--allow-package)
  [[ $# == 2 ]] || die 'Provide one exact unit or package'
  init_policy
  python3 - "$CONF/policy.json" "$1" "$2" <<'POLICY'
import json,sys,pathlib,re,os
p,flag,v=sys.argv[1:];p=pathlib.Path(p)
k='services' if flag=='--allow-service' else 'packages'
pat=r'[a-zA-Z0-9][a-zA-Z0-9_.@-]{0,95}\.service' if k=='services' else r'[a-z0-9](?:[a-z0-9+.-]{0,62}[a-z0-9])?'
if not re.fullmatch(pat,v):raise SystemExit('Invalid name')
r=json.loads(p.read_text())
if v not in r[k]:r[k].append(v)
t=p.with_suffix('.tmp');t.write_text(json.dumps(r,indent=2));os.chmod(t,0o600);t.replace(p)
print('Allowed '+v+'; each mutation still requires approval')
POLICY
  ;;
 *) usage; exit 2;;
esac
