#!/bin/bash
set -euo pipefail
umask 077
[[ $EUID == 0 ]] || { echo 'Run with sudo bash cake-telegram.sh'; exit 1; }
for x in python3 systemd-creds systemctl install; do command -v "$x" >/dev/null; done
test -s /var/lib/cake-operator.token || { echo 'CAKE broker not installed'; exit 1; }
systemctl is-active --quiet cake-broker.service || { echo 'CAKE broker is not active'; exit 1; }
BASE=/opt/cake-telegram
ETC=/etc/cake-telegram
STATE=/var/lib/cake-telegram
if [[ "${1:-}" == "--pair" ]]; then
 test -s "$STATE/state.db" || { echo 'Install first'; exit 1; }
 runuser -u cake-telegram -- python3 - <<'PAIR'
import sqlite3,secrets,hashlib,time
p='/var/lib/cake-telegram/state.db'
c=sqlite3.connect(p,timeout=10)
with c:
 c.execute("BEGIN IMMEDIATE")
 if c.execute("SELECT 1 FROM cfg WHERE k='owner'").fetchone():
  raise SystemExit("Already paired; existing owner unchanged.")
 code=secrets.token_urlsafe(12)
 c.executemany("INSERT INTO cfg VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v",[("pair_hash",hashlib.sha256(code.encode()).hexdigest()),("expires",str(int(time.time())+900))])
print("Send within 15 minutes: /pair "+code)
PAIR
 exit 0
fi
if [[ -e "$STATE/state.db" || -e "$ETC/telegram.cred" ]]; then
 echo 'Already configured or partial installation. No credentials or owner overwritten.'
 echo 'Check: sudo systemctl status cake-telegram --no-pager'
 exit 1
fi
install -d -m 755 "$BASE"
install -d -m 700 "$ETC"
cat > "$BASE/bot.py" <<'PY'
import hashlib, hmac, json, os, pathlib, re, sqlite3, sys, time
import urllib.request, urllib.error

HELP = "CAKE 원격 제어\n일반 메시지: 작업 등록\n/status 상태 확인\n/jobs 최근 작업\n/result 번호 결과 보기\n/pause 신규 작업 시작 중단\n/resume 재개\n/help 도움말\n진행 중인 작업 강제 종료나 호스트 sudo 승인은 아직 지원하지 않습니다."
END = {"done", "failed", "interrupted"}

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

def post(url, data, headers=None, timeout=12):
    req = urllib.request.Request(url, json.dumps(data).encode(), {"Content-Type":"application/json", **(headers or {})}, method="POST")
    with OPENER.open(req, timeout=timeout) as r:
        body = r.read(2_000_001)
        if len(body)>2_000_000: raise ValueError("response too large")
        return json.loads(body)

def scrub(s, secrets=()):
    s=str(s)
    for t in secrets:
        if t: s=s.replace(t,"[redacted]")
    s=re.sub(r'(?i)(?:sk-[a-z0-9_-]{12,}|[0-9]{6,}:[a-z0-9_-]{20,}|bearer\s+[a-z0-9_.-]{10,})','[redacted]',s)
    s=re.sub(r'(?i)(password|passwd|api[_ -]?key|token|secret)\s*[:=]\s*\S+',r'\1=[redacted]',s)
    s=re.sub(r'-----BEGIN [^-\n]*PRIVATE KEY-----[\s\S]*?(?:-----END [^-\n]*PRIVATE KEY-----|$)','[redacted private key]',s)
    return s[:3500]

class Bot:
    def __init__(self, db, telegram, broker, clock=time.time):
        self.db=db; self.telegram=telegram; self.broker=broker; self.clock=clock
        self.db.executescript("CREATE TABLE IF NOT EXISTS cfg(k TEXT PRIMARY KEY,v TEXT NOT NULL); CREATE TABLE IF NOT EXISTS seen(id INTEGER PRIMARY KEY,status TEXT NOT NULL);")
    def get(self,k,default=""):
        r=self.db.execute("SELECT v FROM cfg WHERE k=?",(k,)).fetchone()
        return r[0] if r else default
    def put(self,k,v):
        self.db.execute("INSERT INTO cfg VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v",(k,str(v)))
        self.db.commit()
    def send(self,chat,text):
        self.telegram("sendMessage",{"chat_id":chat,"text":scrub(text),"link_preview_options":{"is_disabled":True}})
    def update(self,u):
        if not isinstance(u.get("update_id"),int): return
        n=u["update_id"]
        if n<int(self.get("offset","0")): return
        # At most once: never re-run a possibly submitted job after restart.
        self.put("offset",n+1)
        m=u.get("message") or {}
        chat=m.get("chat") or {}; user=m.get("from") or {}
        cid=chat.get("id"); uid=user.get("id")
        if chat.get("type")!="private" or type(cid)!=int or cid<=0 or cid!=uid or user.get("is_bot") or m.get("forward_origin") or m.get("forward_date"): return
        text=m.get("text")
        if not isinstance(text,str): return
        text=text.strip()
        owner=self.get("owner")
        if not owner:
            if not text.startswith("/pair "): return
            digest=hashlib.sha256(text[6:].strip().encode()).hexdigest()
            # Commit owner and consume pairing code atomically before replying.
            with self.db:
                self.db.execute("BEGIN IMMEDIATE")
                if self.get("owner") or self.clock()>int(self.get("expires","0")): return
                if not hmac.compare_digest(digest,self.get("pair_hash")): return
                self.db.execute("INSERT INTO cfg VALUES('owner',?)",(str(uid),))
                self.db.execute("DELETE FROM cfg WHERE k IN ('pair_hash','expires')")
            self.send(cid,"등록 완료. 이 계정만 CAKE를 사용할 수 있습니다.\n"+HELP)
            return
        if str(uid)!=owner: return
        try:
            if text in ("/start","/help"): self.send(cid,HELP)
            elif text in ("/status","/jobs") or text.startswith("/result "):
                s=self.broker("status",{})
                jobs=s.get("jobs",[])
                if text=="/status":
                    self.send(cid,f"모델: {s.get('model')}\nAPI 연결: {'설정됨' if s.get('api_configured') else '미연결'}\n일시정지: {s.get('paused')=='1'}\n호출: {s.get('daily_calls')}/{s.get('daily_limit')}\n백업: {s.get('backup')}\n"+ "\n".join(f"#{j['id']} {j['status']}" for j in jobs))
                elif text=="/jobs":
                    self.send(cid,"\n".join(f"#{j['id']} {j['status']} — {str(j['goal'])[:160]}" for j in jobs) or "작업 없음")
                else:
                    arg=text[8:].strip()
                    j=next((x for x in jobs if str(x['id'])==arg),None)
                    self.send(cid, (f"#{j['id']} {j['status']}\n"+str(j.get('result') or '아직 결과 없음')) if j else '최근 10개 작업에서 번호를 찾지 못했습니다.')
            elif text in ("/pause","/resume"):
                self.broker(text[1:],{})
                self.send(cid,"신규 작업 일시정지. 이미 실행 중인 작업은 강제 종료하지 않습니다." if text=="/pause" else "작업 재개.")
            elif text.startswith("/"):
                self.send(cid,"지원하지 않는 명령입니다. /help")
            elif 1<=len(text)<=4000:
                r=self.broker("submit",{"goal":text})
                self.send(cid,f"작업 #{r['id']} 등록. 모델 미연결 시 대기합니다.")
            else: self.send(cid,"작업은 1~4000자로 입력해주세요.")
        except Exception:
            self.send(cid,"요청 처리 중 오류가 발생했습니다. /status 또는 /jobs에서 실제 상태를 확인해주세요.")
    def notify_jobs(self):
        owner=self.get("owner")
        if not owner:return
        jobs=self.broker("status",{}).get("jobs",[])
        initialized=self.get("initialized")=="1"
        for j in jobs:
            i=j["id"]; s=j["status"]
            r=self.db.execute("SELECT status FROM seen WHERE id=?",(i,)).fetchone()
            if initialized and s in END and (not r or r[0]!=s):
                self.send(int(owner),f"작업 #{i}: {s}. /result {i} 로 결과를 확인하세요.")
            self.db.execute("INSERT INTO seen VALUES(?,?) ON CONFLICT(id) DO UPDATE SET status=excluded.status",(i,s))
            self.db.commit()
        self.put("initialized","1")

def main():
    cred=pathlib.Path(os.environ["CREDENTIALS_DIRECTORY"])
    token=(cred/"telegram").read_text().strip()
    operator=(cred/"operator").read_text().strip()
    def telegram(method,data):
        if method not in {"getUpdates","sendMessage","getMe","getWebhookInfo","setMyCommands"}: raise ValueError("method")
        if method=="sendMessage": data={**data,"text":scrub(data["text"],(token,operator))}
        r=post("https://api.telegram.org/bot"+token+"/"+method,data,timeout=35)
        if not r.get("ok"):raise RuntimeError("telegram rejected")
        return r["result"]
    def broker(method,data):
        if method not in {"status","submit","pause","resume"}:raise ValueError("method")
        return post("http://127.0.0.1:8766/"+method,data,{"Authorization":"Bearer "+operator})
    db=sqlite3.connect("/var/lib/cake-telegram/state.db")
    bot=Bot(db,telegram,broker)
    # Avoid competing with a webhook or a different bot application.
    if telegram("getWebhookInfo",{}).get("url"): raise RuntimeError("bot has webhook; use a dedicated bot")
    identity=telegram("getMe",{})
    print("Telegram connected: @"+str(identity.get("username","unknown")),flush=True)
    telegram("setMyCommands",{"commands":[{"command":x,"description":y} for x,y in [("status","상태 확인"),("jobs","최근 작업"),("result","작업 결과"),("pause","신규 작업 일시정지"),("resume","작업 재개"),("help","도움말")]]})
    last=0
    while True:
        try:
            updates=telegram("getUpdates",{"offset":int(bot.get("offset","0")),"timeout":15,"allowed_updates":["message"],"limit":50})
            for u in updates:bot.update(u)
            if time.monotonic()-last>=20:
                last=time.monotonic()
                try:bot.notify_jobs()
                except Exception as e:print("Broker status error:",type(e).__name__,flush=True)
        except Exception as e:
            print("Telegram loop error:",type(e).__name__,flush=True)
            time.sleep(5)

if __name__=="__main__":
    try:main()
    except Exception as e:
        print("Startup failed:",type(e).__name__,file=sys.stderr)
        sys.exit(1)
PY
chmod 644 "$BASE/bot.py"
python3 -m py_compile "$BASE/bot.py"
read -rsp 'Telegram bot token (hidden): ' TOKEN </dev/tty
echo
[[ "$TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]] || { echo 'Invalid token format'; exit 1; }
# Validate token before writing any persistent credential; no URL or token in logs.
printf '%s' "$TOKEN" | python3 -c 'import sys; sys.path.insert(0,"/opt/cake-telegram"); from bot import post; t=sys.stdin.read()
try:
 base="https://api.telegram.org/bot"+t+"/"
 r=post(base+"getMe",{}); assert r["ok"]; w=post(base+"getWebhookInfo",{}); assert w["ok"]
 if w["result"].get("url"): sys.exit("Bot already uses a webhook; use a dedicated bot")
 print("Bot: @"+r["result"]["username"])
except Exception: sys.exit("Telegram validation failed")'
printf '%s' "$TOKEN" | systemd-creds encrypt --name=telegram - "$ETC/telegram.cred"
unset TOKEN
chmod 600 "$ETC/telegram.cred"
if ! id cake-telegram >/dev/null 2>&1; then
 useradd --system --user-group --home-dir "$STATE" --shell /usr/sbin/nologin cake-telegram
fi
install -d -m 700 -o cake-telegram -g cake-telegram "$STATE"
python3 - <<'PY'
import sqlite3,secrets,hashlib,time,os,pwd
p='/var/lib/cake-telegram/state.db'
code=secrets.token_urlsafe(12)
with sqlite3.connect(p) as c:
 c.execute("CREATE TABLE cfg(k TEXT PRIMARY KEY,v TEXT NOT NULL)")
 c.executemany("INSERT INTO cfg VALUES(?,?)",[("pair_hash",hashlib.sha256(code.encode()).hexdigest()),("expires",str(int(time.time())+900))])
u=pwd.getpwnam("cake-telegram");os.chown(p,u.pw_uid,u.pw_gid);os.chmod(p,0o600)
print("\nOpen your bot in Telegram and send this within 15 minutes:\n/pair "+code+"\n",flush=True)
PY
cat > /etc/systemd/system/cake-telegram.service <<'UNIT'
[Unit]
Description=CAKE private Telegram gateway
After=network-online.target cake-broker.service
Wants=network-online.target
Requires=cake-broker.service
PartOf=cake-broker.service
[Service]
User=cake-telegram
Group=cake-telegram
Type=simple
LoadCredentialEncrypted=telegram:/etc/cake-telegram/telegram.cred
LoadCredential=operator:/var/lib/cake-operator.token
ExecStart=/usr/bin/python3 /opt/cake-telegram/bot.py
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=
StateDirectory=cake-telegram
StateDirectoryMode=0700
UMask=0077
MemoryMax=128M
TasksMax=16
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now cake-telegram.service
sleep 2
systemctl is-active --quiet cake-telegram.service
echo 'Service started. Send the pairing command above. Then send /status in Telegram.'
echo 'No VM, network, remote server, or model settings changed.'
