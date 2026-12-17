# tailnet-edge

Private HTTPS names for the services on a [Tailscale](https://tailscale.com)
host: `https://grafana.internal.example.com` instead of
`http://100.x.y.z:3000`. Real Let's Encrypt certificates, no ports in URLs,
and still **reachable from the tailnet only**.

One Caddy container, one wildcard certificate, one list of services, and an
optional directory page with an up/down dot per service.

## How it works

- **DNS:** a public wildcard record `*.internal.example.com` (A and AAAA,
  *DNS only*) points at the host's tailnet addresses. Anyone can resolve the
  names, but `100.x.y.z` reaches nothing off the tailnet.
- **Caddy** (built with `xcaddy` and the `caddy-dns/cloudflare` module) binds
  the tailnet addresses only, on TCP 443: no :80, no HTTP/3, nothing on
  `0.0.0.0` or the LAN.
- **Certificate:** one wildcard `*.internal.example.com` from Let's Encrypt
  by the DNS-01 challenge: Caddy writes a TXT record through the Cloudflare
  API, so Let's Encrypt never has to reach the host.
- **Services** stay on `127.0.0.1`. Each one gets a site block
  `NAME.internal.example.com` that proxies to its port.

```mermaid
flowchart LR
  subgraph req [Request path]
    B[Browser on a tailnet device] -- "1. DNS: grafana.internal.example.com" --> CF[(Cloudflare DNS)]
    CF -- "A 100.x.y.z" --> B
    B -- "2. HTTPS over the tailnet" --> C["Caddy on 100.x.y.z:443"]
    C -- "http://127.0.0.1:3000" --> S[Service]
  end
  subgraph cert [Certificate path]
    C -. "a. TXT _acme-challenge (API token)" .-> CF
    LE[Let's Encrypt] -. "b. checks the TXT record" .-> CF
    LE -. "c. wildcard certificate" .-> C
  end
```

## Quick start

On the host (Linux with Docker, the Compose plugin, Tailscale and Python 3;
on a Mac without Docker, see [macOS](#macos)):

```sh
git clone https://github.com/dnf/tailnet-edge && cd tailnet-edge
cp .env.example .env && chmod 600 .env
$EDITOR .env                  # DOMAIN and CF_API_TOKEN (step 1)
./setup.sh                    # staging certificates first (step 4)
./add-service.sh grafana 3000 "Dashboards"
```

## Steps

### 1. Cloudflare: a token and the records

The zone (`example.com`) must be on Cloudflare DNS.

- **API token:** My Profile > API Tokens > Create Token > "Edit zone DNS"
  template, with Zone Resources set to the one zone. Put it in `.env` as
  `CF_API_TOKEN` (see "Pitfalls" on pasting it).
- **Records:** in the zone, with the proxy **off** (grey cloud, "DNS only"),
  TTL 5 min. `tailscale ip -4` and `tailscale ip -6` print the addresses;
  setup.sh prints the records at the end.

  | Name | Type | Content |
  |---|---|---|
  | `*.internal` | A | `100.x.y.z` |
  | `*.internal` | AAAA | `fd7a:115c:a1e0::…` |
  | `internal` | A / AAAA | the same (only for the directory page) |

### 2. Build Caddy

The [Dockerfile](Dockerfile) builds Caddy from the official
`caddy:*-builder-alpine` image with `xcaddy` and
`github.com/caddy-dns/cloudflare`, onto `caddy:*-alpine`. Both versions are
pinned there. setup.sh builds it.

### 3. The Caddyfile

[caddy/Caddyfile](caddy/Caddyfile) is generic; everything specific comes from
`.env` and [site/tools.json](site/tools.json):

- global options: admin API on a unix socket, `default_bind` the tailnet
  addresses, no redirects (no :80), `acme_dns cloudflare`, h1/h2 only;
- a `(proxy)` snippet: `reverse_proxy` with `flush_interval -1`;
- the wildcard site, which holds the certificate and answers unknown names
  with a 404;
- the apex site, the directory page;
- `import sites.caddy`: one site per service, which `render.py` writes from
  `site/tools.json`;
- `import custom/*.caddy`: your own hand-written sites (paths, headers,
  other upstreams). They use the wildcard certificate too:

  ```caddyfile
  app.{$DOMAIN} {
  	handle_path /files/* {
  		import proxy 127.0.0.1:8081
  	}
  	handle {
  		import proxy 127.0.0.1:8080
  	}
  }
  ```

### 4. Run it

```sh
./setup.sh           # render, build, validate, start (or reload), install the timer
./setup.sh --check   # render, build and validate only
```

setup.sh is idempotent: run it after any change. It checks the
prerequisites, fills `TAILNET_IPV4`/`TAILNET_IPV6` in `.env` from
`tailscale ip`, validates the config in a throwaway container, starts Caddy
with `restart: unless-stopped`, and reloads it through the admin socket.

The first run uses **Let's Encrypt staging** (`ACME_CA` in `.env`): watch
`docker compose logs -f caddy` until both certificates (`*.DOMAIN` and
`DOMAIN`) are obtained, then comment out `ACME_CA` and run setup.sh again for
trusted ones. Keep the `caddy-data` volume: it holds the certificates and the
ACME account, and Let's Encrypt issues at most 5 identical certificates a
week.

### 5. The directory page (optional)

`https://internal.example.com` lists every service in `site/tools.json` with
a link and a dot: green (up), red (down) or grey (no fresh status).

- [site/index.html](site/index.html) renders `tools.json` in the browser.
- [status.py](status.py) probes each service on `127.0.0.1` (any HTTP answer
  below 500 is up) and writes `site/status.json`. setup.sh installs a systemd
  user timer, `tailnet-edge-status.timer`, that runs it every minute. User
  timers run while you're logged out only with lingering on:
  `sudo loginctl enable-linger $USER`.
- Nothing new listens: the probes stay on loopback and the same Caddy serves
  the files.

Without the page, drop the apex records and the `{$DOMAIN}` site block.

## macOS

The same edge without Linux or Docker: Caddy runs natively under a launchd
LaunchAgent (your user, no sudo), the Cloudflare token lives in your login
Keychain, and `setup.sh` detects the OS. Everything else (`.env`, DNS records,
`add-service.sh`, the directory page, the Caddyfile) is shared with Linux.

**What differs**

| | Linux | macOS |
|---|---|---|
| Caddy | Docker container | `bin/caddy`, built by `xcaddy` with the pins in the [Dockerfile](Dockerfile) |
| Runs as | Docker, `restart: unless-stopped` | LaunchAgent `io.github.dnf.tailnet-edge` (`KeepAlive`) |
| Cloudflare token | `.env` | Keychain (service `tailnet-edge`); never in a file, argument or output |
| Status dots | systemd user timer | LaunchAgent `io.github.dnf.tailnet-edge-status`, every 60 s |
| Port 443 | Caddy binds the tailnet address | see below |
| State | `caddy-data` volume | `~/.local/state/tailnet-edge` (`EDGE_STATE`) |

**Why not bind 443 directly.** On macOS a non-root process can bind a port
below 1024 only on the wildcard address (`0.0.0.0`), never on one address.
This edge never listens on the wildcard, so it can't have 443 without root.
Two ways around it, chosen by `MAC_MODE` in `.env`:

- `serve` (default, no sudo): Caddy listens on `127.0.0.1:8443` and
  `tailscale serve --tcp=443 tcp://127.0.0.1:8443` forwards the tailnet's
  443 to it as raw TCP. Caddy still terminates TLS with its own certificate;
  Tailscale only moves bytes, and only on the tailnet. URLs have no port.
- `bind` (no sudo): Caddy listens on the tailnet addresses, port 8443
  (`HTTPS_PORT`). Nothing else is involved, but every URL carries `:8443`.

A third way needs root and isn't automated: a `pf` redirect from 443 to 8443
on the tailnet interface, or a root LaunchDaemon running Caddy on 443 (the
token would then need a root-owned file instead of your Keychain). If you
want one, install it yourself; the rest of this setup doesn't change.

`tailscale funnel` is never used: setup.sh refuses to continue if Funnel is
on.

**Steps**

1. Prerequisites. Tailscale signed in (the app or `brew install tailscale`;
   `tailscale ip -4` must print an address), Python 3 (Xcode command line
   tools have one), and a Go toolchain with xcaddy for the build:

   ```sh
   brew install xcaddy        # brings Go; the stock `brew install caddy` has no Cloudflare module
   ```

2. Clone and configure. Do step 1 of [Steps](#steps) (token, DNS records) as
   on Linux, then:

   ```sh
   git clone https://github.com/dnf/tailnet-edge && cd tailnet-edge
   cp .env.example .env && chmod 600 .env
   $EDITOR .env                  # DOMAIN only; leave CF_API_TOKEN empty
   macos/edge.sh store-token     # prompts, hidden; the token goes to the Keychain
   ```

3. See what setup would do, changing nothing:

   ```sh
   ./setup.sh --print
   ```

4. Run it. It renders the sites, builds `bin/caddy` (first time, a few
   minutes), validates the config, installs and loads the two LaunchAgents and,
   in `serve` mode, sets up the 443 forward:

   ```sh
   ./setup.sh          # staging certificates first, as on Linux
   tail -f ~/.local/state/tailnet-edge/caddy.log | grep -iE 'certificate|error'
   ```

   Then comment out `ACME_CA` in `.env` and run `./setup.sh` again for trusted
   certificates (a running Caddy is reloaded, not restarted).

5. Add services with `./add-service.sh grafana 3000 "Dashboards"`: it reloads
   through `macos/edge.sh reload`.

**Notes**

- LaunchAgents run while you are logged in (a Mac that is logged out, or
  asleep, serves nothing). For an always-on Mac, enable automatic login or
  use a Mac that stays logged in, and turn off sleep (`pmset`, Energy
  settings).
- Reading the Keychain item should not prompt: the
  item was created by `security`, which is the one that reads it (if macOS
  asks, choose Always Allow for `security`).
- Old `tailscale serve --https=443` URLs: `tailscale serve --https=443 off`
  first; the TCP forward and a web handler can't share 443. The "Keeping old
  URLs" section below is Linux-only.
- Caddy's log (`caddy.log`) isn't rotated by this setup.
- Rotate the token: `macos/edge.sh store-token`, then
  `launchctl kickstart -k gui/$(id -u)/io.github.dnf.tailnet-edge`.
- Update Caddy: change the pins in the Dockerfile, `rm bin/caddy`, run
  `./setup.sh`.

**Uninstall (macOS)**

```sh
launchctl bootout gui/$(id -u)/io.github.dnf.tailnet-edge
launchctl bootout gui/$(id -u)/io.github.dnf.tailnet-edge-status
rm ~/Library/LaunchAgents/io.github.dnf.tailnet-edge{,-status}.plist
tailscale serve --tcp=443 off                  # serve mode only
security delete-generic-password -s tailnet-edge -a cloudflare-api-token
rm -r ~/.local/state/tailnet-edge              # deletes the certificates
```

## Adding a service

```sh
./add-service.sh NAME PORT [description]
```

It adds (or updates) the entry in `site/tools.json`, renders
`caddy/sites.caddy`, and reloads Caddy. No DNS change and no new certificate:
the wildcard covers it. Before you run it:

1. The service listens on `127.0.0.1:PORT`, not `0.0.0.0` (see "Pitfalls").
2. `NAME` is a DNS label: lowercase letters, digits, `-`.
3. If it streams (SSE, logs), nothing to do: the proxy doesn't buffer.

Optional fields in `tools.json`: `name` (display name), `path` (where the
page links to), `probe` (the URL status.py checks, default
`http://127.0.0.1:PORT/`), `old_url` (shown as "also:"). After editing the
file by hand, run `./setup.sh`.

## Keeping old `tailscale serve` URLs (Linux)

URLs like `https://host.tailnet-name.ts.net/` may be baked into things you
can't change at once. Caddy can serve that name on 443 too, with the
certificate from tailscaled:

```sh
tailscale serve --https=443 off
cp examples/old-name.caddy caddy/custom/   # then edit the name and port
./setup.sh                                 # adds compose.old-name.yaml
```

[compose.old-name.yaml](compose.old-name.yaml) mounts `/var/run/tailscale`
(the directory, so a tailscaled restart doesn't break it). **Trade-off:**
that socket is tailscaled's full LocalAPI, and the container runs as root:
anything that takes over Caddy can reconfigure Tailscale on the host. Retire
the old name when you can.

Retiring it is more than a redirect when the old origin is part of an
identity: tokens or proofs with the old audience must be issued again,
passkeys are bound to their RP ID (the old hostname) and stop working, and
apps with the old URL built in need new builds. Then delete
`caddy/custom/old-name.caddy` and run setup.sh, which drops the mount.

## Pitfalls

- **A router that intercepts DNS.** Some routers answer every port-53 query
  themselves, even ones sent to Cloudflare's nameservers, and cache the miss.
  Caddy's check that the challenge record is visible then never succeeds.
  The Caddyfile turns it off (`propagation_timeout -1`) and waits a fixed
  `propagation_delay 30s` instead; Cloudflare has the record within seconds.
- **Negative caching.** A lookup of a name before its record existed is
  cached as "no such name" for the zone's SOA minimum, often 30 minutes.
  Create the records before you try the names, or flush the client's cache.
- **DNS-rebinding protection.** Some routers and filtering resolvers
  (Pi-hole, OPNsense Unbound, NextDNS and others) drop public answers that
  point at private or CGNAT addresses, so the names don't resolve on that
  network even though `dig @1.1.1.1` works. Allow `100.64.0.0/10` (and
  `fd7a:115c:a1e0::/48`) for your domain in the rebinding settings, or use
  Tailscale's DNS on the device.
- **Rate limits.** Test with staging. Each wipe of the `caddy-data` volume
  orders new certificates, and Let's Encrypt allows 5 duplicates a week.
- **Buffered streams.** Without `flush_interval -1`, SSE and other long
  responses arrive in bursts or at the end. Keep custom sites on `import proxy`.
- **Cloudflare proxy.** Records must be "DNS only". An orange cloud points
  the name at Cloudflare, which can't reach a tailnet address.
- **The token.** (On macOS it is in the Keychain, not `.env`.)
  - Keep `.env` mode 600 (setup.sh enforces it); never commit it.
  - Scope the token to DNS Edit on one zone.
  - A token pasted into a terminal can pick up bracketed-paste markers
    (`^[[200~`), a CR or quotes, and Cloudflare then refuses it with no clear
    reason. setup.sh checks for them.
- **Services bound to `0.0.0.0`.** They stay reachable on the LAN address
  over plain HTTP, around Caddy. Bind them to `127.0.0.1`.
- **Boot order.** If Caddy starts before tailscaled has its addresses, the
  bind fails; Docker (or launchd's `KeepAlive` on macOS) restarts it until it
  works.

## Troubleshooting

Test one hop at a time, from the inside out:

1. **The service**, on the host: `curl -sS http://127.0.0.1:3000/`. If this
   fails, the problem isn't the proxy.
2. **Caddy, bypassing DNS**, from a tailnet device:
   `curl -sS --resolve grafana.internal.example.com:443:100.x.y.z https://grafana.internal.example.com/`.
   A 502 means Caddy can't reach the service (wrong port, or the service
   isn't on `127.0.0.1`); a 404 "No service at" means the site block is
   missing or Caddy wasn't reloaded.
3. **DNS**, on the same device: `dig +short grafana.internal.example.com`,
   then the same against `@1.1.1.1`. Public answers but no local answer
   points at the resolver (rebinding protection, negative caching).
4. **The browser.** Try a private window to rule out cached redirects and
   HSTS from an earlier setup.

## Verify

From another tailnet device:

```sh
dig +short grafana.internal.example.com              # 100.x.y.z (and the AAAA)
curl -sS -o /dev/null -w '%{http_code} %{ssl_verify_result}\n' https://grafana.internal.example.com/
                                                      # 200 0 (0: certificate verified)
echo | openssl s_client -connect grafana.internal.example.com:443 \
  -servername grafana.internal.example.com 2>/dev/null | openssl x509 -noout -subject -issuer -dates
                                                      # CN *.internal.example.com, Let's Encrypt
curl -N https://grafana.internal.example.com/stream  # a stream prints as it comes, not at the end
curl -sS -o /dev/null -w '%{http_code}\n' https://nothing.internal.example.com/   # 404
```

From the LAN, without Tailscale, the host's LAN address must refuse:

```sh
curl -m 5 -k https://192.0.2.10/      # the host's LAN IP: connection refused
curl -m 5 http://192.0.2.10:3000/     # refused too, if the service is on 127.0.0.1
```

On the host: `docker compose logs --tail 50 caddy`, and
`docker compose exec caddy caddy list-modules | grep dns`.

## Security notes

- **Public DNS reveals** the names under `*.internal.example.com` that people
  look up, the host's tailnet addresses, and that you use Tailscale.
  Certificate Transparency logs show only `*.internal.example.com` and the
  apex, not the service names: they come from the wildcard.
- **The tailnet is the only access control.** Caddy adds no login: anyone on
  the tailnet who can reach the host on 443 reaches every service. Limit
  that with [Tailscale ACLs/grants](https://tailscale.com/kb/1018/acls), and
  keep each service's own authentication on. For example, to let only your
  own devices reach the edge host's HTTPS while servers on the tailnet keep
  everything else:

  ```jsonc
  "hosts": { "edge": "100.x.y.z", "laptop": "100.a.b.c", "phone": "100.d.e.f", "server": "100.g.h.i" },
  "acls": [
    { "action": "accept", "src": ["laptop", "phone"], "dst": ["*:*"] },
    { "action": "accept", "src": ["edge"], "dst": ["*:*"] },
    // Servers: everything except the edge's 443 (and any `tailscale serve` ports on it)
    { "action": "accept", "src": ["server"], "dst": ["laptop:*", "phone:*", "server:*", "edge:1-442", "edge:444-65535"] }
  ]
  ```

  ACLs are allow-lists, so writing them replaces the default allow-all:
  list everything that should still work. Add `tests` to the policy to
  check it before saving.
- The Cloudflare token can change every record in its zone. It lives in
  `.env` and in the container's environment.
- The admin API is a unix socket inside the data volume, not a TCP port.

## Uninstall (Linux)

```sh
docker compose down                 # add -v to delete the certificates too
systemctl --user disable --now tailnet-edge-status.timer
rm ~/.config/systemd/user/tailnet-edge-status.{service,timer}
systemctl --user daemon-reload
```

Then delete the DNS records and the Cloudflare token, and turn `tailscale
serve` back on for any old URLs you kept.

## Files

| File | What |
|---|---|
| `.env.example` | the configuration: copy to `.env` |
| `setup.sh` | check, render, build, validate, start, install the status job (Linux and macOS; `--print` on macOS) |
| `lib.sh` | helpers shared by the scripts |
| `macos/edge.sh` | macOS: run, validate and reload native Caddy, store the token in the Keychain |
| `add-service.sh` | add a service and reload |
| `render.py` | `site/tools.json` to `caddy/sites.caddy` |
| `status.py` | probes for the directory page |
| `Dockerfile`, `compose.yaml` | Caddy with the Cloudflare DNS module |
| `caddy/Caddyfile` | the configuration; `caddy/custom/` for your own sites |
| `site/index.html` | the directory page |
| `examples/old-name.caddy`, `compose.old-name.yaml` | keeping a ts.net name |

## License

[MIT](LICENSE)
