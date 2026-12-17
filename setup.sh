#!/usr/bin/env bash
# Build and start the tailnet edge (README.md). Idempotent: run it again after
# any change to .env, the Caddyfile, site/tools.json or the Dockerfile pins.
#   ./setup.sh          check, render, build, start (or reload), install the status job
#   ./setup.sh --check  check, render, build and validate the config; start nothing
#   ./setup.sh --print  macOS: print what would be installed and run; change nothing
# Linux runs Caddy in Docker with a systemd user timer; macOS runs it natively
# under launchd (README, "macOS"). The checks, the rendering and the DNS
# instructions are the same.
set -euo pipefail
cd "$(dirname "$0")"
here=$PWD
# shellcheck source=lib.sh
. ./lib.sh
check_only=0
PRINT=
for a in "$@"; do
  case "$a" in
    --check) check_only=1 ;;
    --print) PRINT=1 ;;
    *) die "unknown option $a (--check, --print)" ;;
  esac
done
os=$(uname -s)
[ -z "$PRINT" ] || [ "$os" = Darwin ] || die "--print is for macOS"
export PRINT

need python3

if [ ! -f .env ]; then
  if [ -n "$PRINT" ]; then ENV_FILE=.env.example; export ENV_FILE
  else
    (umask 077; cp .env.example .env)
    die "wrote .env from .env.example: set DOMAIN$([ "$os" = Darwin ] || echo ' and CF_API_TOKEN') there, then run setup.sh again"
  fi
else
  chmod 600 .env
fi

domain=$(env_get DOMAIN)
[ -n "$domain" ] || die ".env: DOMAIN is empty"
fill_tailnet_ips
echo "tailnet addresses: $ip4 ${ip6:-(no IPv6)}"

# ---------------------------------------------------------------- macOS ----
if [ "$os" = Darwin ]; then
  need tailscale "the Tailscale app's CLI or: brew install tailscale"
  mode=$(env_get MAC_MODE); mode=${mode:-serve}
  port=$(env_get HTTPS_PORT); port=${port:-8443}
  state=$(env_get EDGE_STATE); state=${state:-$HOME/.local/state/tailnet-edge}
  agents=$HOME/Library/LaunchAgents
  uid=$(id -u)
  label_caddy=io.github.dnf.tailnet-edge
  label_status=io.github.dnf.tailnet-edge-status
  py=$(command -v python3)
  public_port=$port; [ "$mode" = serve ] && public_port=443

  # The pins live in the Dockerfile; the native build uses the same ones.
  cv=$(sed -n 's/^ARG CADDY_VERSION=//p' Dockerfile)
  dv=$(sed -n 's/^ARG CLOUDFLARE_DNS_VERSION=//p' Dockerfile)
  [ -n "$cv" ] && [ -n "$dv" ] || die "cannot read the version pins from the Dockerfile"

  plist_caddy() {
    cat <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>$label_caddy</string>
	<key>ProgramArguments</key><array><string>/bin/bash</string><string>$here/macos/edge.sh</string><string>run</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>15</integer>
	<key>ProcessType</key><string>Background</string>
	<key>StandardOutPath</key><string>$state/caddy.log</string>
	<key>StandardErrorPath</key><string>$state/caddy.log</string>
</dict></plist>
PL
  }
  plist_status() {
    cat <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>$label_status</string>
	<key>ProgramArguments</key><array><string>$py</string><string>-I</string><string>$here/status.py</string></array>
	<key>RunAtLoad</key><true/>
	<key>StartInterval</key><integer>60</integer>
	<key>ProcessType</key><string>Background</string>
	<key>Nice</key><integer>10</integer>
</dict></plist>
PL
  }
  install_agent() {  # label, plist generator; (re)loads the agent when it changed or isn't loaded
    local label=$1 gen=$2 file=$agents/$1.plist tmp
    tmp=$(mktemp)
    "$gen" > "$tmp"
    plutil -lint "$tmp" >/dev/null || die "generated plist for $label is invalid"
    if ! cmp -s "$tmp" "$file" || ! launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
      mkdir -p "$agents"
      launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 || true
      cp "$tmp" "$file"
      launchctl bootstrap "gui/$uid" "$file"
    fi
    rm -f "$tmp"
  }

  if [ -n "$PRINT" ]; then
    echo "mode: $mode (clients reach https://$domain$([ "$public_port" = 443 ] || echo ":$public_port"))"
    echo "state dir: $state"
    echo
    echo "# build, unless bin/caddy is $cv with the Cloudflare module:"
    echo "xcaddy build v$cv --with github.com/caddy-dns/cloudflare@$dv --output $here/bin/caddy"
    echo "# once, by you: macos/edge.sh store-token  (Keychain: service tailnet-edge)"
    echo
    echo "# $agents/$label_caddy.plist"; plist_caddy; echo
    echo "# $agents/$label_status.plist"; plist_status; echo
    echo "# then:"
    echo "launchctl bootstrap gui/$uid $agents/$label_caddy.plist"
    echo "launchctl bootstrap gui/$uid $agents/$label_status.plist"
    [ "$mode" != serve ] || echo "tailscale serve --bg --tcp=443 tcp://127.0.0.1:$port"
    exit 0
  fi

  need security
  need launchctl
  [ "$mode" = serve ] || [ "$mode" = bind ] || die ".env: MAC_MODE must be serve or bind"
  [ "$port" -ge 1024 ] 2>/dev/null || die ".env: HTTPS_PORT $port: below 1024 only root can bind on macOS (use 8443; serve mode gives the tailnet 443)"
  if [ -n "$(env_get CF_API_TOKEN)" ]; then
    echo "note: .env has CF_API_TOKEN; macOS reads the token from the Keychain only (macos/edge.sh store-token), then remove the line"
  fi
  [ -n "$(security find-generic-password -s tailnet-edge -a cloudflare-api-token 2>/dev/null)" ] \
    || die "no Cloudflare token in the Keychain: run macos/edge.sh store-token, then setup.sh again"

  python3 -I render.py

  have=
  [ -x bin/caddy ] && have=$(bin/caddy version 2>/dev/null | awk '{print $1}')
  if [ "$have" != "v$cv" ] || ! bin/caddy list-modules 2>/dev/null | grep -x dns.providers.cloudflare >/dev/null; then
    need xcaddy "brew install xcaddy (it brings Go)"
    mkdir -p bin
    nice -n 10 xcaddy build "v$cv" --with "github.com/caddy-dns/cloudflare@$dv" --output bin/caddy
  fi
  macos/edge.sh validate || die "caddy validate failed (output above)"
  echo "config is valid"
  [ "$check_only" = 1 ] && exit 0

  mkdir -p "$state"; chmod 700 "$state"
  was_loaded=0
  launchctl print "gui/$uid/$label_caddy" >/dev/null 2>&1 && was_loaded=1
  install_agent "$label_caddy" plist_caddy
  if [ "$was_loaded" = 1 ]; then
    # Already running: a changed Caddyfile or site list is a reload, not a restart.
    for _ in $(seq 1 20); do [ -S "$state/admin.sock" ] && break; sleep 0.5; done
    macos/edge.sh reload
  fi
  install_agent "$label_status" plist_status

  if [ "$mode" = serve ]; then
    # Only the tailnet's 443, forwarded as raw TCP: Caddy still terminates TLS
    # with its own certificate. Never `tailscale funnel` (that is the internet).
    case "$(tailscale serve status 2>&1)" in
      *"Funnel on"*) die "tailscale serve has Funnel on: turn it off ('tailscale funnel reset'), this edge is for the tailnet only" ;;
    esac
    tailscale serve --bg --tcp=443 "tcp://127.0.0.1:$port" \
      || die "tailscale serve failed; an existing web handler on 443? see README, \"macOS\", Keeping old URLs"
  fi
  print_next_steps "tail -f $state/caddy.log | grep -iE 'certificate|error'" "$public_port"
  exit 0
fi

# ---------------------------------------------------------------- Linux ----
need docker
docker compose version >/dev/null 2>&1 || die "docker compose (v2 plugin) is not installed"

token=$(env_get CF_API_TOKEN)
[ -n "$token" ] || die ".env: CF_API_TOKEN is empty"
check_token "$token"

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

port=$(env_get HTTPS_PORT)
print_next_steps "docker compose logs -f caddy | grep -iE 'certificate|error'" "${port:-443}"
