#!/usr/bin/env bash
# Build and start the tailnet edge (README.md). Idempotent: run it again after
# any change to .env, the Caddyfile, site/tools.json or the Dockerfile pins.
#   ./setup.sh          check, render, build, start (or reload), install the status timer
#   ./setup.sh --check  check, render, build and validate the config; start nothing
set -euo pipefail
cd "$(dirname "$0")"
here=$PWD
check_only=0
[ "${1:-}" = "--check" ] && check_only=1

die() { echo "setup.sh: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is not installed${2:+ ($2)}"; }

need docker
docker compose version >/dev/null 2>&1 || die "docker compose (v2 plugin) is not installed"
need python3

if [ ! -f .env ]; then
  (umask 077; cp .env.example .env)
  die "wrote .env from .env.example: set DOMAIN and CF_API_TOKEN there, then run setup.sh again"
fi
chmod 600 .env

env_get() { sed -n "s/^$1=//p" .env | tail -n 1; }
env_set() {  # replace KEY=... in .env, or append it; keeps mode 600
  local tmp
  tmp=$(mktemp .env.XXXXXX)
  awk -v k="$1" -v v="$2" 'BEGIN{d=0} $0 ~ "^"k"=" {print k"="v; d=1; next} {print} END{if(!d) print k"="v}' .env > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" .env
}

domain=$(env_get DOMAIN)
token=$(env_get CF_API_TOKEN)
[ -n "$domain" ] || die ".env: DOMAIN is empty"
[ -n "$token" ] || die ".env: CF_API_TOKEN is empty"
# A token pasted into a terminal can carry bracketed-paste markers (ESC[200~),
# a CR or quotes; Cloudflare then answers 400/403 with no hint why.
case "$token" in
  *$'\e'*|*'[200~'*|*'[201~'*|*$'\r'*|*' '*|*'"'*|*"'"*) die ".env: CF_API_TOKEN has stray characters (paste markers, CR, spaces or quotes): write the bare token" ;;
esac

# The tailnet addresses: from .env, else from tailscale.
ip4=$(env_get TAILNET_IPV4)
ip6=$(env_get TAILNET_IPV6)
if [ -z "$ip4" ] || [ -z "$ip6" ]; then
  need tailscale "or set TAILNET_IPV4 and TAILNET_IPV6 in .env"
  [ -n "$ip4" ] || { ip4=$(tailscale ip -4 | head -n 1); env_set TAILNET_IPV4 "$ip4"; }
  [ -n "$ip6" ] || { ip6=$(tailscale ip -6 | head -n 1 || true); env_set TAILNET_IPV6 "$ip6"; }
fi
[ -n "$ip4" ] || die "no tailnet IPv4 address (is tailscale up?)"
echo "tailnet addresses: $ip4 ${ip6:-(no IPv6)}"

python3 -I render.py

compose=(docker compose -f compose.yaml)
[ -f caddy/custom/old-name.caddy ] && compose+=(-f compose.old-name.yaml)
[ -f compose.override.yaml ] && compose+=(-f compose.override.yaml)

nice -n 10 "${compose[@]}" build
# Parse and provision the whole config in a throwaway container: catches a bad
# Caddyfile before the running edge sees it.
"${compose[@]}" run --rm --no-deps -T caddy caddy validate --config /etc/caddy/Caddyfile >/dev/null \
  || die "caddy validate failed (output above)"
echo "config is valid"
[ "$check_only" = 1 ] && exit 0

"${compose[@]}" up -d
# A Caddyfile changed in place is not reloaded by `up`: reload it.
for _ in $(seq 1 20); do "${compose[@]}" exec -T caddy test -S /data/admin.sock && break; sleep 0.5; done
"${compose[@]}" exec -T caddy caddy reload --config /etc/caddy/Caddyfile --address unix//data/admin.sock
"${compose[@]}" ps

# The directory page's status dots: status.py every minute, as a systemd user
# timer. It runs while you're logged out only with lingering on:
#   sudo loginctl enable-linger "$USER"
if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  units=$HOME/.config/systemd/user
  mkdir -p "$units"
  printf '%s\n' '[Unit]' "Description=Probe the tailnet edge's services ($here/site/status.json)" '' \
    '[Service]' 'Type=oneshot' "ExecStart=/usr/bin/env python3 -I $here/status.py" 'Nice=10' \
    > "$units/tailnet-edge-status.service"
  printf '%s\n' '[Unit]' "Description=Probe the tailnet edge's services every minute" '' \
    '[Timer]' 'OnBootSec=30s' 'OnUnitActiveSec=1min' 'AccuracySec=5s' '' \
    '[Install]' 'WantedBy=timers.target' \
    > "$units/tailnet-edge-status.timer"
  systemctl --user daemon-reload
  systemctl --user enable --now tailnet-edge-status.timer
  systemctl --user start tailnet-edge-status.service
  [ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || true)" = yes ] \
    || echo "note: run 'sudo loginctl enable-linger $USER' so the status timer runs while you're logged out"
else
  python3 -I status.py || true
  echo "note: no systemd user session; run status.py every minute some other way (cron) for the status dots"
fi

port=$(env_get HTTPS_PORT); port=${port:-443}
p=""; [ "$port" = 443 ] || p=":$port"
cat <<MSG

DNS (Cloudflare, DNS only / grey cloud):
  *.$domain  A $ip4${ip6:+  AAAA $ip6}
  $domain    A $ip4${ip6:+  AAAA $ip6}

Watch the certificates arrive (about a minute):
  docker compose logs -f caddy | grep -iE 'certificate|error'

Verify from another tailnet device:
  dig +short anything.$domain
  curl -sS -o /dev/null -w '%{http_code} %{ssl_verify_result}\n' https://$domain$p/
  echo | openssl s_client -connect $domain:$port -servername $domain 2>/dev/null | openssl x509 -noout -issuer -dates
MSG
