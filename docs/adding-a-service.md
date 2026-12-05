# Putting a service behind the ingress

Applications run from their own compose projects. The ingress stack must be
up first on the host: it creates the `edge` network they join.

The smallest working example is [`examples/whoami/compose.yaml`](../examples/whoami/compose.yaml).
For the two services this stack was built for, see
[`examples/authentik/`](../examples/authentik/compose.override.yaml) and
[`examples/ip-valet/`](../examples/ip-valet/compose.override.yaml).

## The contract

1. **Join `edge`**, declared as external, with the one container that serves
   HTTP. Databases, workers and caches stay on the project's own network,
   where neither Traefik nor other applications can reach them. (To keep the
   application away from other applications too, give it a network of its
   own: [below](#a-network-of-its-own).)

   ```yaml
   services:
     web:
       networks: [default, edge]
   networks:
     edge:
       external: true
   ```

2. **Label it.** `traefik.enable=true` (nothing is exposed without it), a router
   rule naming the host, and the container port when the image exposes none or
   several:

   ```yaml
       labels:
         traefik.enable: "true"
         traefik.http.routers.myapp.rule: Host(`app.example.com`)
         traefik.http.services.myapp.loadbalancer.server.port: "8080"
   ```

   Router, service and middleware names are global across every application
   on the host. Prefix them with the application's name.

3. **Publish no ports.** A published port is reachable from the internet
   without TLS, CrowdSec or Traefik's header handling, and it lets anyone forge
   `X-Forwarded-For`. Docker's published ports also bypass host firewalls such
   as UFW. If an upstream compose file publishes ports, clear them in your
   override with `ports: !reset []`, or bind administrative ports to loopback
   (`"127.0.0.1:8090:8090"`) and reach them over SSH or SSM port forwarding.

4. **Trust Traefik's addresses only** for `X-Forwarded-For`. Traefik always
   connects from fixed addresses on `edge`:

   | | Address |
   | --- | --- |
   | IPv4 | `172.30.255.2` |
   | IPv6 | `fd27:5cba:a08c:1::2` |

   Trusting the whole `edge` subnet, or "all private ranges" (a common
   default), would let any other application on the host claim any client
   address. If a host changes the edge addressing in `.env`, use its values.
   On a network of its own, Traefik's address there is the one in that host's
   `compose.override.yaml`.

5. **Point DNS at the host** (A, and AAAA when the host has IPv6). With the
   wildcard overlay, names under the wildcard need nothing more. Without it,
   Traefik obtains a certificate on the first request for a new host name,
   through TLS-ALPN-01 on port 443, so the name must already resolve to this
   host.

## What every router gets without asking

From the entry points, so no router can turn them off:

- HTTPS with a Let's Encrypt certificate (the host's wildcard, or one of its
  own), TLS 1.2+ with AEAD
  ciphers only, and no answer at all for unknown host names (strict SNI).
- Port 80 redirecting permanently to HTTPS.
- CrowdSec: banned addresses get 403, and every request is inspected by the
  AppSec WAF (virtual patches for known CVEs plus generic attack rules).
- `Strict-Transport-Security` for one year, `X-Content-Type-Options: nosniff`,
  no `Server` or `X-Powered-By` headers.
- Request headers clients could use to lie to your application are removed or
  replaced: `X-Forwarded-*` and `X-Real-Ip` (Traefik sets its own), the
  vendor client-address headers IP-detection libraries often check first
  (`X-Client-IP`, `True-Client-IP`, `CF-Connecting-IP`, `Fastly-Client-IP`,
  `X-Cluster-Client-IP`, `Forwarded`, `Forwarded-For`), the scheme hints
  `X-Forwarded-Ssl`, `X-Url-Scheme` and `Front-End-Https`, the path overrides
  `X-Original-URL` and `X-Rewrite-URL`, and any header whose name aliases
  another (`X_Forwarded_For`, `X.Auth.User`).
- Paths with an encoded NUL or backslash are refused; `;` in a query string
  reaches the application as `%3B` instead of splitting parameters.

## Opt-in middlewares

Add them to a router with
`traefik.http.routers.<name>.middlewares=<a>@file,<b>@file`:

| Middleware | Does | Use when |
| --- | --- | --- |
| `secure-headers@file` | `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: strict-origin-when-cross-origin`, a restrictive `Permissions-Policy`, `Cross-Origin-Opener-Policy: same-origin` | The application sets none of these itself. **Not** when it does: Traefik would overwrite its values, which may be stricter (ip-valet sets `DENY` and `same-origin`). |
| `compress@file` | gzip/brotli/zstd responses | The application does not compress and its responses do not mix secrets with attacker-controlled input (BREACH). |
| `rate-limit@file` | 10 requests/s per client address, bursts of 30 | Login forms and APIs without their own throttling. |
| `authentik@docker` | Forward authentication through authentik | authentik runs on this host with the labels from [`examples/authentik/`](../examples/authentik/compose.override.yaml). |

For TLS 1.3 only: `traefik.http.routers.<name>.tls.options=modern@file`.

## Requiring a client certificate (mTLS)

For an API whose callers are machines you issue certificates to, such as
ip-valet's API, Traefik can refuse the TLS handshake to anyone without a
certificate from the endpoint's own CA:

```yaml
    labels:
      traefik.http.routers.myapi.tls.options: mtls-myapi@file
```

The ingress host needs `MTLS_CLIENT_CAS=myapi` in `.env` and the CA
certificate in `traefik/client-ca/myapi.pem`. Everything above still applies
behind the certificate, including CrowdSec and the WAF. Certificates cannot be
revoked, so keep a per-client credential in the application too. Setup,
issuing certificates and troubleshooting:
[operations.md](operations.md#client-certificate-mtls-endpoints).

Define your own middlewares as labels on your container; they are then
`<name>@docker`. Example, redirecting `www` to the apex:

```yaml
    labels:
      traefik.http.routers.site-www.rule: Host(`www.example.com`)
      traefik.http.routers.site-www.middlewares: site-www-to-apex
      traefik.http.middlewares.site-www-to-apex.redirectregex.regex: ^https://www\.(.+)
      traefik.http.middlewares.site-www-to-apex.redirectregex.replacement: https://$${1}
      traefik.http.middlewares.site-www-to-apex.redirectregex.permanent: "true"
```

(`$$` is Compose's escape for a literal `$`.)

## A network of its own

Every application on `edge` can reach every other one there. To isolate one,
the host gets a network shared by Traefik and that application alone, defined
in the host's `compose.override.yaml` (start from
[`compose.override.example.yaml`](../compose.override.example.yaml), which
explains each setting). The application then joins that network instead of
`edge` and tells Traefik to use it:

```yaml
services:
  web:
    networks: [default, edge-myapp]
    labels:
      traefik.enable: "true"
      traefik.docker.network: edge-myapp # required: Traefik defaults to edge
      traefik.http.routers.myapp.rule: Host(`app.example.com`)
networks:
  edge-myapp:
    external: true
```

Everything else is unchanged: the entry points still apply TLS, CrowdSec and
the edge headers, and clients' addresses still arrive in `X-Forwarded-For`,
now from Traefik's fixed address on `edge-myapp`. The ingress stack must be up
(with the override loaded) before the application starts, since it creates the
network.

## Letting CrowdSec read the application's own log

CrowdSec reads any container on the host that opts in by label, for example
failed logins for authentik:

```yaml
    labels:
      crowdsec.enable: "true"
      crowdsec.labels.type: authentik
```

The parser for that type must be loaded on that host, and nowhere else needs
it. Bans then use the client address the application logs, which is only
right if step 4 above is done. Either way, the parser reads only containers
labelled with its type, so other applications on the host are unaffected.

- **authentik**: add [`overlays/crowdsec-authentik.yaml`](../overlays/crowdsec-authentik.yaml)
  to `COMPOSE_FILE` in the ingress stack's `.env` and run
  `docker compose up -d --wait` there. It loads the hub collection
  `firix/authentik`, vendored and pinned in
  [`crowdsec/authentik/`](../crowdsec/authentik/README.md), not installed
  from the hub at every start.
- **Anything else**: add its hub collection to `CROWDSEC_EXTRA_COLLECTIONS` in
  the ingress stack's `.env`. The image installs and upgrades it at every
  start, and stops before CrowdSec runs if it cannot, so a community
  collection that disappears from the hub takes the host's CrowdSec down
  with it (and every site, five minutes later). For one you depend on,
  vendor it in an overlay like authentik's.

## Checklist

- [ ] Only the HTTP container is on `edge` (or its own network, with
      `traefik.docker.network`); nothing publishes ports.
- [ ] Router, service and middleware names carry the application's prefix.
- [ ] The application trusts `X-Forwarded-For` from Traefik's address(es) on its network only.
- [ ] DNS resolves to the host before the first request.
- [ ] `curl -sI https://<host>` shows the certificate is valid and HSTS is set.
