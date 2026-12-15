# Caddy with the Cloudflare DNS provider (for DNS-01), built from the official
# images with xcaddy: no third-party prebuilt image. Versions are pinned; to
# update, change the pins and run setup.sh, then check
# `docker compose exec caddy caddy list-modules | grep dns`.
ARG CADDY_VERSION=2.11.9
FROM caddy:${CADDY_VERSION}-builder-alpine AS builder
ARG CADDY_VERSION
ARG CLOUDFLARE_DNS_VERSION=v0.2.4
RUN xcaddy build v${CADDY_VERSION} --with github.com/caddy-dns/cloudflare@${CLOUDFLARE_DNS_VERSION}

FROM caddy:${CADDY_VERSION}-alpine
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
