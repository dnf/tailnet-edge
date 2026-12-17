#!/usr/bin/env bash
# Add (or update) a service: NAME.$DOMAIN -> 127.0.0.1:PORT.
#   ./add-service.sh NAME PORT [description]
# Writes the entry to site/tools.json (the directory page and its status dot),
# renders caddy/sites.caddy and reloads Caddy through its admin socket.
# Hand-written sites (paths, headers, other upstreams): caddy/custom/*.caddy.
set -euo pipefail
cd "$(dirname "$0")"
[ $# -ge 2 ] && [ $# -le 3 ] || { echo "usage: $0 NAME PORT [description]" >&2; exit 2; }
python3 -I render.py add "$1" "$2" "${3:-}"
if [ "$(uname -s)" = Darwin ]; then
  macos/edge.sh reload
else
  docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile --address unix//data/admin.sock
fi
domain=$(sed -n 's/^DOMAIN=//p' .env | tail -n 1)
echo "added https://$1.$domain/ -> 127.0.0.1:$2"
printf '%s\n' "check: curl -sS -o /dev/null -w '%{http_code} %{ssl_verify_result}\n' https://$1.$domain/"
