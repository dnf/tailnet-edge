#!/usr/bin/env bash
# The native (no Docker) edge on macOS: Caddy under launchd, with the
# Cloudflare token in the login Keychain. setup.sh installs the LaunchAgent
# that calls `edge.sh run`; the other commands are for you.
#   macos/edge.sh run          start Caddy in the foreground (what launchd runs)
#   macos/edge.sh validate     check the Caddyfile (renders nothing, starts nothing)
#   macos/edge.sh reload       reload the running Caddy through its admin socket
#   macos/edge.sh store-token  prompt for the token and keep it in the Keychain
#   macos/edge.sh env          print the (non-secret) environment Caddy gets
set -euo pipefail
cd "$(dirname "$0")/.."
here=$PWD
# shellcheck source-path=SCRIPTDIR/.. source=lib.sh
. ./lib.sh

KC_SERVICE=tailnet-edge
KC_ACCOUNT=cloudflare-api-token

[ -f .env ] || die "no .env: run ./setup.sh first"
domain=$(env_get DOMAIN)
[ -n "$domain" ] || die ".env: DOMAIN is empty"

# MAC_MODE: how clients reach Caddy (README, "macOS").
#   serve  Caddy listens on 127.0.0.1:HTTPS_PORT; `tailscale serve --tcp=443`
#          forwards the tailnet's 443 to it (TLS is still Caddy's).
#   bind   Caddy listens on the tailnet addresses, HTTPS_PORT (URLs carry it).
mode=$(env_get MAC_MODE); mode=${mode:-serve}
state=$(env_get EDGE_STATE); state=${state:-$HOME/.local/state/tailnet-edge}
port=$(env_get HTTPS_PORT); port=${port:-8443}
case "$mode" in
  serve) bind=127.0.0.1 ;;
  bind)
    ip4=$(env_get TAILNET_IPV4); ip6=$(env_get TAILNET_IPV6)
    [ -n "$ip4" ] || die ".env: TAILNET_IPV4 is empty (run ./setup.sh)"
    bind="$ip4${ip6:+ [$ip6]}" ;;
  *) die ".env: MAC_MODE must be serve or bind, not '$mode'" ;;
esac
[ "$port" -ge 1024 ] 2>/dev/null || die ".env: HTTPS_PORT $port: macOS lets only root bind below 1024 (use 8443; serve mode gives the tailnet 443)"

caddy_bin() {
  if [ -x bin/caddy ]; then caddy="$here/bin/caddy"
  elif command -v caddy >/dev/null 2>&1 && caddy list-modules 2>/dev/null | grep -x dns.providers.cloudflare >/dev/null; then caddy=$(command -v caddy)
  else die "no caddy with the Cloudflare module: run ./setup.sh (it builds bin/caddy with xcaddy)"
  fi
}

export_env() {
  export DOMAIN="$domain" HTTPS_PORT="$port" EDGE_BIND="$bind"
  export ACME_CA; ACME_CA=$(env_get ACME_CA); ACME_CA=${ACME_CA:-https://acme-v02.api.letsencrypt.org/directory}
  export ADMIN_ADDR="unix/$state/admin.sock" SITE_DIR="$here/site"
  export XDG_DATA_HOME="$state" XDG_CONFIG_HOME="$state"
  mkdir -p "$state"; chmod 700 "$state"
}

keychain_token() { security find-generic-password -s "$KC_SERVICE" -a "$KC_ACCOUNT" -w 2>/dev/null || true; }

export_token() {
  local t=${CF_API_TOKEN:-}
  [ -n "$t" ] || t=$(keychain_token)
  [ -n "$t" ] || die "no Cloudflare token in the Keychain: run macos/edge.sh store-token"
  check_token "$t"
  export CF_API_TOKEN="$t"
}

caddy_bin

case "${1:-}" in
  env)
    export_env
    for v in DOMAIN HTTPS_PORT EDGE_BIND ACME_CA ADMIN_ADDR SITE_DIR XDG_DATA_HOME XDG_CONFIG_HOME; do
      printf '%s=%s\n' "$v" "${!v}"
    done ;;
  store-token)
    # -w as the last option makes `security` prompt (hidden, twice): the token
    # is in no argument list, no file and no output.
    echo "Paste the Cloudflare token (Zone > DNS > Edit on the zone); it is not shown." >&2
    security add-generic-password -U -s "$KC_SERVICE" -a "$KC_ACCOUNT" -D "tailnet-edge Cloudflare API token" -w
    check_token "$(keychain_token)"
    echo "stored in the login Keychain (service $KC_SERVICE, account $KC_ACCOUNT)" ;;
  validate)
    export_env
    # Validation provisions the DNS module, which needs some token value; the
    # real one is used when there is one, else a placeholder of the shape the
    # module accepts (40 characters).
    CF_API_TOKEN=${CF_API_TOKEN:-$(keychain_token)}; export CF_API_TOKEN=${CF_API_TOKEN:-validate-only-validate-only-validate-0}
    log=$(mktemp)
    "$caddy" validate --config caddy/Caddyfile >"$log" 2>&1 || { cat "$log" >&2; rm -f "$log"; exit 1; }
    rm -f "$log" ;;
  reload)
    export_env
    export_token
    "$caddy" reload --config caddy/Caddyfile --address "$ADMIN_ADDR" ;;
  run)
    export_env
    export_token
    exec "$caddy" run --config caddy/Caddyfile ;;
  *) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
