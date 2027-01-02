#!/bin/bash
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
[[ $EUID == 0 ]] || { echo 'Run with sudo'; exit 1; }
exec 9>/run/cake-core-install.lock
flock -n 9 || { echo 'Installer in progress'; exit 1; }
V=(virsh -c qemu:///system)
VM=cake-agent
D=/var/lib/cake-broker/state.db
python3 -I - "$D" <<'PY'
import sqlite3,sys
c=sqlite3.connect('file:'+sys.argv[1]+'?mode=ro',uri=True,timeout=10)
assert c.execute("SELECT v FROM config WHERE k='paused'").fetchone()==('1',), 'Pause CAKE first'
assert not c.execute("SELECT 1 FROM jobs WHERE status='running'").fetchone(),'Job still running'
assert not c.execute("SELECT 1 FROM sprints WHERE state IN ('queued','running')").fetchone(),'Sprint still active'
assert not c.execute("SELECT 1 FROM approvals WHERE state='approved_manual'").fetchone(),'Approved operation active'
assert not c.execute("SELECT 1 FROM config WHERE k='backup' AND v='checking'").fetchone(),'Backup active'
print('=== Broker trajectory, job 21 ===')
for row in c.execute("SELECT kind,count(*),sum(CASE WHEN rc=0 THEN 1 ELSE 0 END),sum(CASE WHEN rc<>0 THEN 1 ELSE 0 END),sum(CASE WHEN rc IS NULL THEN 1 ELSE 0 END) FROM trajectory WHERE job=21 GROUP BY kind"):
 print('kind/count/rc0/rc_nonzero/unknown:',*row)
print('distinct command signatures and output hashes:',*c.execute("SELECT count(DISTINCT NULLIF(sig,'')),count(DISTINCT obs) FROM trajectory WHERE job=21").fetchone())
print('session outcomes:',c.execute("SELECT status,count(*) FROM full_history WHERE root=21 GROUP BY status").fetchall())
PY
command -v qemu-nbd >/dev/null
command -v lsblk >/dev/null
state=$("${V[@]}" domstate "$VM")
case "$state" in running|'shut off') ;; *) echo "Unsupported VM state: $state";exit 1;; esac
disk=$("${V[@]}" domblklist "$VM" --details | awk '$2=="disk"{print $4}')
[[ -n "$disk" && "$disk" != *$'\n'* && -f "$disk" ]] || { echo 'Expected one regular VM disk';exit 1; }
m=$(mktemp -d /run/cake-audit.XXXXXXXX)
attached=0; nbd=; restore=0
cleanup(){
  rc=$?; trap - EXIT; set +e
  if mountpoint -q "$m";then umount "$m" || { echo "Manual unmount required: $m";exit 1; };fi
  if [[ $attached == 1 ]];then qemu-nbd --disconnect "$nbd" || { echo "Manual NBD disconnect required: $nbd";exit 1; };fi
  rmdir "$m"
  if [[ $restore == 1 ]];then
    if [[ $("${V[@]}" domstate "$VM") == 'shut off' ]];then
      "${V[@]}" start "$VM" || { echo 'Guest restart failed; CAKE stays paused'; exit 1; }
    fi
  fi
  echo 'CAKE queue remains paused. No model calls, no guest writes.'
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
if [[ $state == running ]];then
  restore=1
  echo 'Gracefully shutting down the idle isolated VM for consistent read-only inspection...'
  "${V[@]}" shutdown "$VM"
  for i in {1..60};do [[ $("${V[@]}" domstate "$VM") == 'shut off' ]] && break; sleep 2;done
  [[ $("${V[@]}" domstate "$VM") == 'shut off' ]] || { echo 'Guest did not shut down; no force-off';exit 1; }
fi
modprobe nbd max_part=16
for s in /sys/class/block/nbd[0-9]*;do
  [[ -d "$s" && ! -e "$s/pid" && $(cat "$s/size") == 0 ]] || continue
  nbd=/dev/${s##*/};break
done
[[ -n "$nbd" && -b "$nbd" ]] || { echo 'No unused NBD device';exit 1; }
fmt=$(qemu-img info --output=json "$disk" | python3 -I -c 'import sys,json; print(json.load(sys.stdin)["format"])')
[[ $fmt == qcow2 || $fmt == raw ]] || { echo "Unsupported disk format: $fmt";exit 1; }
qemu-nbd --read-only --format="$fmt" --connect="$nbd" "$disk"
attached=1
udevadm settle
sleep 2
found=0
while read -r part fs;do
  [[ $fs == ext4 && ( "$part" == "$nbd" || "$part" == "$nbd"p* ) && -b "$part" ]] || continue
  mount -t ext4 -o ro,noload,nodev,nosuid,noexec "$part" "$m" || continue
  if [[ -f "$m/opt/cake-agent/agent.py" && -d "$m/home/cakeagent/workspace" ]];then found=1;break;fi
  umount "$m"
done < <(lsblk -nrpo NAME,FSTYPE "$nbd")
[[ $found == 1 ]] || { echo 'Could not locate CAKE guest ext4 root. No modification made.';exit 1; }
python3 -I - "$m" <<'PY'
from pathlib import Path
import hashlib,os,re,sys,stat
root=Path(sys.argv[1]).resolve()
def safe(p):
 return p.resolve().is_relative_to(root) and not any(x.is_symlink() for x in [p,*p.parents] if x!=root and x.is_relative_to(root))
def clean(t):
 t=re.sub(r'(?i)(bearer\s+|(?:api[_-]?key|token|password|secret)\s*[:=]\s*)\S+',r'\1[REDACTED]',t)
 return ''.join(c for c in t if c in '\n\t' or (c.isprintable() and c!='\x1b'))
def read(p,maxsize=80000):
 if not safe(p) or not p.is_file() or p.stat().st_size>maxsize:return ''
 return p.read_text(errors='replace')
w=root/'home/cakeagent/workspace'
assert safe(w)
runner=root/'opt/cake-agent/agent.py'
print('=== Guest runner evidence ===')
src=read(runner)
if src:
 print('SHA256:',hashlib.sha256(runner.read_bytes()).hexdigest())
 for i,line in enumerate(src.splitlines(),1):
  if any(v in line for v in ('range(7)','hist=[]','History:', 'Step limit','timeout=','Seven model steps')):
   print(i,clean(line)[:350])
print('=== Workspace top-level names (no contents) ===')
for entry in sorted(w.iterdir())[:100]:
 if safe(entry):
  print(clean(entry.name), '<dir>' if entry.is_dir() else '<file>')
print('=== Candidate artifact inventory ===')
lab=w/'lab-21'; files=[]
if lab.is_dir() and safe(lab):
 for d,dirs,names in os.walk(lab,followlinks=False):
  dirs[:]=[x for x in dirs if x not in ('.git','__pycache__','.venv','node_modules') and safe(Path(d)/x)]
  for n in names:
   p=Path(d)/n
   if safe(p) and p.is_file() and stat.S_ISREG(p.stat().st_mode):
    files.append(p)
  if len(files)>=500:break
else:print('lab-21 missing or unsafe')
for p in sorted(files)[:100]:
 print(clean(str(p.relative_to(w))),p.stat().st_size,'bytes')
print('files counted (up to 500):',len(files))
print('=== Saved progress / test evidence, not independently executed ===')
for p in [w/'progress-21.md',w/'task-21.txt']+[p for p in sorted(files) if re.search(r'(progress|test.*(result|log)|report|checkpoint)',p.name,re.I) and p.suffix.lower() in ('.md','.txt','.json','.log')][:4]:
 t=read(p)
 if t:
  print('---',clean(str(p.relative_to(w))), '---')
  print(clean(t[-2500:]))
print('=== Complete ===')
PY
