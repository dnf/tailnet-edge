# shellcheck shell=bash disable=SC2154  # domain, ip4, ip6 are the caller's
# Shared helpers for setup.sh, add-service.sh and macos/edge.sh. Sourced, not run.
# The caller has set -euo pipefail and is in the repo directory.

die() { echo "${0##*/}: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is not installed${2:+ ($2)}"; }

env_get() { sed -n "s/^$1=//p" "${ENV_FILE:-.env}" | tail -n 1; }
env_set() {  # replace KEY=... in .env, or append it; keeps mode 600
  local tmp
  tmp=$(mktemp .env.XXXXXX)
  awk -v k="$1" -v v="$2" 'BEGIN{d=0} $0 ~ "^"k"=" {print k"="v; d=1; next} {print} END{if(!d) print k"="v}' .env > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" .env
}

# A token pasted into a terminal can carry bracketed-paste markers (ESC[200~),
# a CR or quotes; Cloudflare then answers 400/403 with no hint why.
check_token() {
  case "$1" in
    *$'\e'*|*'[200~'*|*'[201~'*|*$'\r'*|*' '*|*'"'*|*"'"*) die "the Cloudflare token has stray characters (paste markers, CR, spaces or quotes): write the bare token" ;;
  esac
}

# The tailnet addresses: from .env, else from tailscale (and saved to .env).
fill_tailnet_ips() {
  ip4=$(env_get TAILNET_IPV4)
  ip6=$(env_get TAILNET_IPV6)
  if [ -z "$ip4" ] || [ -z "$ip6" ]; then
    need tailscale "or set TAILNET_IPV4 and TAILNET_IPV6 in .env"
    [ -n "$ip4" ] || { ip4=$(tailscale ip -4 | head -n 1); [ -n "${PRINT:-}" ] || env_set TAILNET_IPV4 "$ip4"; }
    [ -n "$ip6" ] || { ip6=$(tailscale ip -6 | head -n 1 || true); [ -n "${PRINT:-}" ] || env_set TAILNET_IPV6 "$ip6"; }
  fi
  [ -n "$ip4" ] || die "no tailnet IPv4 address (is tailscale up?)"
}

# The DNS records and the checks to run, printed after setup.
# Needs $domain, $ip4, $ip6.  $1 = how to watch the logs, $2 = the port clients use.
print_next_steps() {
  local p=""
  [ "$2" = 443 ] || p=":$2"
  cat <<MSG

DNS (Cloudflare, DNS only / grey cloud):
  *.$domain  A $ip4${ip6:+  AAAA $ip6}
  $domain    A $ip4${ip6:+  AAAA $ip6}

Watch the certificates arrive (about a minute):
  $1

Verify from another tailnet device:
  dig +short anything.$domain
  curl -sS -o /dev/null -w '%{http_code} %{ssl_verify_result}\n' https://$domain$p/
  echo | openssl s_client -connect $domain:$2 -servername $domain 2>/dev/null | openssl x509 -noout -issuer -dates
MSG
}
