# traefik-crowdsec

Public ingress for Docker hosts: [Traefik](https://traefik.io/traefik) terminates
TLS and routes to applications; [CrowdSec](https://www.crowdsec.net/) bans
abusive addresses and inspects every request with its AppSec WAF, through the
[bouncer plugin](https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin).

One repository, many hosts. Applications are not defined here: each runs from
its own compose project, joins the `edge` network (or a network of its own)
and describes its routes with labels. Everything that differs between hosts is
untracked: `.env`, and `compose.override.yaml` for a host's own networks.

```
                  internet: TCP 80 and 443, IPv4 and IPv6
                      │
                      ▼
  ┌──────────────────────────────────────┐  LAPI + AppSec   ┌───────────────┐
  │ traefik                              │────────────────► │ crowdsec      │──► hub, community
  │  :80  redirect to HTTPS              │ "crowdsec" net   │               │    blocklist
  │  :443 TLS, crowdsec, edge headers    │ (internal)       │               │
  └──────┬───────────────────────┬───────┘                  └───────┬───────┘
         │ "edge" (shared)       │ internal                         │ internal
         ▼                       ▼                                  ▼
  ┌──────────────┐   ┌────────────────────────┐   ┌──────────────────────────────┐
  │ applications │   │ socket-proxy-traefik   │   │ socket-proxy-crowdsec        │
  │ own projects │   │ GET containers, events │   │ GET containers, events, logs │
  └──────────────┘   └───────────┬────────────┘   └──────────────┬───────────────┘
                                 └── /var/run/docker.sock (ro) ──┘
```

## What it does

- **TLS**: a Let's Encrypt wildcard through Cloudflare DNS-01
  ([overlay](overlays/acme-dns-cloudflare.yaml), with a token limited to one
  zone and the host's addresses), or without it a certificate per host name via
  TLS-ALPN-01 and no DNS credentials at all. TLS 1.2+ with forward-secret AEAD
  suites, post-quantum key exchange where clients support it, strict SNI, HSTS.
- **CrowdSec on every router, no opt-out**: IP decisions (local scenarios plus
  the community blocklist) and request-time WAF inspection, on both ports.
  CrowdSec reads Traefik's access log through the Docker API: no log file, no
  shared volume, no logrotate. Applications can opt their own logs in, per
  host: authentik's failed sign-ins through an
  [overlay](overlays/crowdsec-authentik.yaml).
- **Clients cannot lie about themselves**: forwarded headers, vendor
  client-address headers, scheme hints, path overrides and aliasing header
  names are stripped; applications trust Traefik's fixed addresses.
- **mTLS endpoints**: a route can require a client certificate from its own
  CA (TLS 1.3 only, no domain fronting through other hosts), for machine APIs
  such as ip-valet's ([docs](docs/operations.md#client-certificate-mtls-endpoints)).
- **Per-host networks**: an application can get a network shared with Traefik
  alone ([template](compose.override.example.yaml)); Traefik's default route,
  and so the published ports and the client addresses CrowdSec sees, stay on
  `edge` whatever a host adds.
- **Least privilege throughout**: every long-running container has a read-only
  root filesystem, no capabilities and `no-new-privileges`; Traefik runs as
  uid 65532; each Docker API client gets its own socket proxy allowing only
  the read-only calls it makes; internal networks have no route out.
- **Bounded**: container logs rotate (Docker's `local` driver), CrowdSec's
  database keeps 5000 alerts / 7 days, memory and process limits on every
  service. The host needs Docker and nothing else.
- **Maintained**: images pinned by tag and digest, actions by commit SHA, lint
  tools by hash; Renovate keeps them current, and CI runs an end-to-end smoke
  test of the security behaviour on every change.

## Quick start

On a host with Docker Engine 28+ and Compose 2.30+, ports 80 and 443 open:

```bash
git clone --branch <release tag> https://github.com/PatrickH298/traefik-crowdsec.git && cd traefik-crowdsec
```

```bash
cp .env.example .env && sed -i "s/^DOCKER_GID=.*/DOCKER_GID=$(getent group docker | cut -d: -f3)/" .env
```

For the wildcard certificate, also set `COMPOSE_FILE` and `ACME_DNS_DOMAIN` in
`.env` and add the token ([secrets/README.md](secrets/README.md)). Then:

```bash
docker compose up -d --wait
```

Then put an application behind it: [docs/adding-a-service.md](docs/adding-a-service.md),
starting with [examples/whoami](examples/whoami/compose.yaml).

## Documentation

| | |
| --- | --- |
| [docs/adding-a-service.md](docs/adding-a-service.md) | The contract for applications: network, labels, trusted addresses, opt-in middlewares |
| [docs/operations.md](docs/operations.md) | Bring-up, verification, updates, logs, CrowdSec, failure modes, backups, troubleshooting |
| [docs/deploy-aws.md](docs/deploy-aws.md) | Terraform on AWS: instance hardening, network, IAM, first boot, updates |
| [docs/github-repository-settings.md](docs/github-repository-settings.md) | Branch and tag rulesets, Actions, security features, Renovate: what to set and why |
| [examples/authentik](examples/authentik/compose.override.yaml), [examples/ip-valet](examples/ip-valet/compose.override.yaml) | Overrides that put each service behind this ingress |
| [SECURITY.md](SECURITY.md) | Reporting vulnerabilities |

## Layout

| Path | Purpose |
| --- | --- |
| `compose.yaml` | The stack. Traefik's static configuration is its `TRAEFIK_*` environment |
| `.env.example` | Per-host settings; copy to `.env` |
| `compose.override.example.yaml` | Template for a host's own networks; copy to `compose.override.yaml` |
| `overlays/` | Optional features, enabled per host through `COMPOSE_FILE` in `.env` |
| `traefik/dynamic/` | TLS options (including the per-host mTLS ones) and middlewares, bind-mounted read-only and hot-reloaded |
| `traefik/client-ca/` | Per-host CA certificates for mTLS endpoints (git-ignored) |
| `crowdsec/` | Acquisition (Docker logs, AppSec listener), config overrides, and hub items vendored for overlays (`crowdsec/authentik/`), bind-mounted read-only |
| `secrets/` | Per-host secret files for overlays (git-ignored) |
| `examples/` | Applications behind the ingress |
| `deploy/aws/` | cloud-init template for Terraform |
| `ci/` | Smoke test and pinned lint tools |

The repository is the deployed state: configuration is bind-mounted from the
checkout, never copied into volumes, so a host runs exactly what its tag holds.

## Changes from traefik-ingress-prod

| Before | Now | Why |
| --- | --- | --- |
| Config copied into volumes by hand; repo and deployed state differed | Bind-mounted read-only from the checkout | A tag fully describes a host. |
| Access log file in a shared volume, logrotate on the host, `create 0640 2001 2001` load-bearing | Traefik logs to stdout; Docker rotates; CrowdSec reads it via the Docker API | No host configuration, nothing that silently stops logging. |
| Volumes chowned by hand on each host | One-shot `volume-init` | No host configuration. |
| Wildcard via Cloudflare DNS-01, built into the stack | Wildcard as an overlay, token as a file secret limited to one zone and the host's addresses; per-host TLS-ALPN-01 without it | The DNS token is the most dangerous secret on the host: kept out of environments and scoped down. Hosts that need no wildcard carry no DNS credentials. |
| CrowdSec key in `.env` and container environments | Generated on the host, stored beside CrowdSec's database, passed as files | No secret to manage or leak through `docker inspect`; key and registration cannot drift apart. |
| One socket proxy for both clients | One per client, each on its own internal network | Traefik cannot read container logs; neither can reach the other's proxy. |
| CrowdSec as root with Docker's default capabilities, writable filesystem | Root with every capability dropped, read-only filesystem | Root in name only: it cannot override file permissions, change ownership or use raw sockets. (The image's bootstrap needs uid 0.) |
| `compress` and frame/referrer headers forced on every router | Edge headers only where they cannot weaken an application; the rest opt-in | ip-valet sets `X-Frame-Options: DENY`; the old edge value would have overwritten it with `SAMEORIGIN`. Compression risks BREACH. |
| Plugin defaults on failure: blocks everything on the first missed CrowdSec pull | Five minutes' grace, then fail closed | Survives CrowdSec restarts and upgrades, still cannot fail open for ever. |
| `:latest` images | Tag and digest, updated by Renovate | Reproducible, reviewable updates. |
| Per-host networks in an override file; whichever came first could carry the published ports | Shared `edge` plus optional per-host networks in `compose.override.yaml`, Traefik at fixed addresses on each; `gw_priority` keeps ports on `edge` | Isolation where wanted, no YAML where not; IPv6 client addresses cannot be lost to docker-proxy by adding a network. |
| Redirect via a catch-all router | Entry-point redirect to `:443` | Simpler; no `:8443` in redirects. |
| — | Traefik 3.8 hardening: alias-header stripping, encoded-character rejection, strict TLS options | Settings that did not exist when the old stack was written. |
