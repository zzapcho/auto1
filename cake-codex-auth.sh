#!/bin/bash
set -euo pipefail
umask 077
[[ $EUID == 0 ]] || { echo 'Run with sudo bash cake-codex-auth.sh'; exit 1; }
U=cake-codex
H=/var/lib/cake-codex
if ! id "$U" >/dev/null 2>&1; then
 useradd --system --user-group --home-dir "$H" --create-home --shell /usr/sbin/nologin "$U"
fi
[[ "$(getent passwd "$U" | cut -d: -f6)" == "$H" ]] || { echo 'Unexpected service account home'; exit 1; }
[[ "$(id -u "$U")" != 0 ]] || exit 1
install -d -o "$U" -g "$U" -m 700 "$H"
install -d -o "$U" -g "$U" -m 700 "$H/.codex"
if [[ ! -e "$H/.codex/config.toml" ]]; then
 cat > "$H/.codex/config.toml" <<'TOML'
cli_auth_credentials_store = "file"
forced_login_method = "chatgpt"
sandbox_mode = "read-only"
approval_policy = "never"
TOML
 chown "$U:$U" "$H/.codex/config.toml"
 chmod 600 "$H/.codex/config.toml"
fi
runuser -u "$U" -- env -i HOME="$H" USER="$U" LOGNAME="$U" CODEX_HOME="$H/.codex" TERM="${TERM:-xterm}" PATH="$H/.local/bin:$H/.codex/bin:/usr/local/bin:/usr/bin:/bin" bash -s -- "${1:-login}" <<'USER_SCRIPT'
set -euo pipefail
umask 077
cd "$HOME"
find_codex() {
 for p in "$HOME/.local/bin/codex" "$HOME/.codex/bin/codex" "$HOME/bin/codex"; do
  if [[ -x "$p" && -f "$p" ]]; then printf '%s\n' "$p"; return; fi
 done
 return 1
}
cmd="${1:-login}"
if [[ "$cmd" != login && "$cmd" != --status && "$cmd" != --logout ]]; then echo 'Invalid command'; exit 1; fi
if ! BIN=$(find_codex); then
 [[ "$cmd" == login ]] || { echo 'Dedicated Codex CLI is not installed'; exit 1; }
 echo 'Installing official Codex CLI under dedicated unprivileged account...'
 tmp=$(mktemp)
 trap 'rm -f "$tmp"' EXIT
 curl -fL --proto '=https' --tlsv1.2 --retry 2 --connect-timeout 15 --max-time 120 https://chatgpt.com/codex/install.sh -o "$tmp"
 sh "$tmp"
 rm -f "$tmp"
 trap - EXIT
 BIN=$(find_codex) || { echo 'CLI installed but executable not found in expected directories'; exit 1; }
fi
"$BIN" --version
case "$cmd" in
 --status) "$BIN" login status;;
 --logout) "$BIN" logout;;
 login)
  if "$BIN" login status; then
   echo 'Already authenticated. No login changed.'
  else
   echo 'Open the device authorization URL on your own phone. Do not share the code.'
   "$BIN" login --device-auth </dev/tty
   "$BIN" login status
  fi
  echo 'Authentication completed. Existing CAKE broker/VM unchanged; provider adapter not installed yet.'
 ;;
esac
USER_SCRIPT
