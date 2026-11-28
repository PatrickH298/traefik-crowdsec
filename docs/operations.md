# Operations

Commands run from the repository checkout on the host. `docker compose` finds
`compose.yaml`, `.env` and any overlays listed in `COMPOSE_FILE` there.

## Bringing up a new host

1. **Host:** Linux with Docker Engine 28 or later and the Compose plugin
   2.30 or later. Nothing else is configured on the host: no logrotate, no
   daemon.json, no volume permissions.
2. **Firewall / security group:** inbound TCP 80 and 443 from anywhere, IPv4
   and IPv6. Nothing else; administer the host over SSH or SSM.
3. **DNS:** point each application's host name at the host (A, and AAAA when
   it has IPv6).
4. **Checkout:** clone this repository and check out a release tag.
5. **`.env`:** `cp .env.example .env`, set `DOCKER_GID`
   (`getent group docker | cut -d: -f3`), and anything else this host needs.
6. **Wildcard certificate** (recommended): in `.env`, add
   `overlays/acme-dns-cloudflare.yaml` to `COMPOSE_FILE` and set
   `ACME_DNS_DOMAIN`; put the Cloudflare token in `secrets/cf_dns_api_token`
   ([secrets/README.md](../secrets/README.md); the overlay's header says which
   permissions the token needs).
7. **Own networks**, if the host has any: `cp compose.override.example.yaml
   compose.override.yaml` and edit it. With `COMPOSE_FILE` set, list
   `compose.override.yaml` last in it, or Compose ignores the file.
8. **Start:** `docker compose up -d --wait`. The first start takes a minute
   or two while CrowdSec installs its collections.
9. **Applications:** start them from their own projects
   ([adding-a-service.md](adding-a-service.md)), then verify as below.

## Verifying

```bash
docker compose ps
```

All four services `healthy`, `volume-init` exited with 0.

```bash
docker compose config --networks
```

Lists `edge` and this host's own networks: if one from `compose.override.yaml`
is missing, `COMPOSE_FILE` does not list the file.

```bash
docker compose exec crowdsec cscli bouncers list
```

One `traefik` entry with a recent *Last API pull*: the bouncer authenticates.

```bash
docker compose exec crowdsec cscli metrics show acquisition appsec-engine
```

`docker:/ingress-traefik-1` must show lines **parsed**, not only read: read
without parsed means the access log is not understood and nothing will ever
be banned. Some unparsed lines are normal: Traefik's own log shares the stream.
`traefik-appsec` shows the requests the WAF inspected and blocked.

End to end, ban yourself for two minutes (decisions reach Traefik within 15 s):

```bash
docker compose exec crowdsec cscli decisions add --ip "$(curl -s https://ifconfig.me)" --duration 2m
```

```bash
docker compose exec crowdsec cscli decisions delete --ip "$(curl -s https://ifconfig.me)"
```

The WAF: a request for `/.env` on any site answers 403.

The same checks, and many more, run in CI against every change:
[`ci/smoke-test.sh`](../ci/smoke-test.sh).

## Updating

Renovate keeps `main` current. A host changes only when you deploy:

```bash
git fetch --tags && git checkout <new tag>
```

```bash
docker compose pull && docker compose up -d --wait
```

```bash
docker image prune --all --force --filter until=168h
```

Docker never removes superseded images on its own; the last command deletes
those unused for a week. Images are the one thing on the host that grows with
updates.

## Logs

Every container logs to stdout, kept by Docker's `local` driver: rotated at
`LOG_MAX_SIZE` (10 MB), `LOG_MAX_FILE` (5) files kept, compressed. That is the
whole retention policy; nothing grows without bound and nothing needs host
configuration. On AWS, [`overlays/logging-awslogs.yaml`](../overlays/logging-awslogs.yaml)
sends them to CloudWatch Logs instead.

Traefik's access log is JSON, one line per request, alongside its own log:

```bash
docker compose logs --no-log-prefix traefik | jq -c 'select(.RequestHost) | {StartUTC, ClientHost, RequestHost, RequestPath, DownstreamStatus}'
```

CrowdSec's database is bounded too: at most 5000 alerts, none older than 7
days ([`crowdsec/config.yaml.local`](../crowdsec/config.yaml.local)).

## CrowdSec day to day

```bash
docker compose exec crowdsec cscli decisions list
```

```bash
docker compose exec crowdsec cscli alerts list
```

```bash
docker compose exec crowdsec cscli decisions delete --ip 203.0.113.7
```

**Never ban an address** (a monitoring service, your office):

```bash
docker compose exec crowdsec cscli allowlists create trusted -d "never banned"
```

```bash
docker compose exec crowdsec cscli allowlists add trusted 203.0.113.7 -d "uptime monitor"
```

**AppSec false positive.** Find the rule in `cscli metrics show appsec-rule` or
`cscli alerts inspect <id>`. Then, narrowest first:

1. Report it to the CrowdSec hub, if the rule is plainly wrong.
2. Exclude only that host and path from AppSec with
   `crowdsecAppsecExcludedLocations` in
   [`traefik/dynamic/crowdsec.yaml`](../traefik/dynamic/crowdsec.yaml)
   (`app.example.com/api/upload`). IP bans still apply there, but the WAF no
   longer looks: keep entries narrow and bound to a host.

**Console:** set `CROWDSEC_ENROLL_KEY` (and optionally
`CROWDSEC_INSTANCE_NAME`) in `.env` and `docker compose up -d`, then accept the
instance at app.crowdsec.net.

## How it fails

| Situation | Effect |
| --- | --- |
| CrowdSec down or restarting, under about 5 minutes | Traffic flows. Existing bans keep applying from the bouncer's cache; requests are not WAF-inspected. |
| CrowdSec unreachable for longer | Every request gets 403 until it is back. The IP bouncer fails closed after 20 missed pulls, so a broken CrowdSec cannot silently leave the sites unprotected. Change `updateMaxFailure` in `traefik/dynamic/crowdsec.yaml` to choose otherwise (`-1`: never block). |
| AppSec answers with an error | That request gets 403 (a payload that crashes the WAF must not pass). |
| Bouncer key not accepted by CrowdSec | Every request gets 403. See *Rotating the bouncer key*. |
| plugins.traefik.io unreachable when Traefik starts | Traefik downloads the plugin at every start. Without it, the entry point middlewares are missing and every router fails: sites answer 404 until Traefik restarts with the catalog reachable. A running Traefik is unaffected. |
| Let's Encrypt unreachable or rate-limited | Existing certificates keep working; Traefik renews them with a third of their lifetime left, so there is time. A new host name gets no certificate and no TLS handshake. |
| Docker restarted | `socket-proxy-*` watch the socket and restart themselves; everything restarts with `unless-stopped`. |

**Expected at every Traefik start**, one line:
`middleware "crowdsec@file" does not exist` for router `web-to-443@internal`.
Traefik builds its internal redirect router before the file provider has
loaded; it is rebuilt with the middleware a moment later.

## Host-specific networks

`compose.override.yaml` (git-ignored, one per host) adds networks Traefik
joins, typically one per application that should not share `edge` with the
others. [`compose.override.example.yaml`](../compose.override.example.yaml)
is the template and explains each setting; the application side is in
[adding-a-service.md](adding-a-service.md#a-network-of-its-own).

- Compose loads it on its own only while `COMPOSE_FILE` is unset. Once `.env`
  sets `COMPOSE_FILE` (for an overlay), list it last there:
  `COMPOSE_FILE=compose.yaml:overlays/acme-dns-cloudflare.yaml:compose.override.yaml`.
- After editing it, `docker compose up -d --wait` attaches Traefik to new
  networks; it restarts Traefik.
- Removing a network from the file detaches Traefik on the next `up`; the
  network itself stays until `docker network rm <name>`, which Docker refuses
  while an application is still attached.
- Traefik's default route stays on `edge` whatever is added
  (`gw_priority` in `compose.yaml`), so ports 80 and 443, and the client
  addresses CrowdSec sees, are unaffected. CI checks this with a network that
  would otherwise take the route.

## Host-specific Traefik configuration

For what labels cannot express (a route to something that is not a container
on this host, a host-specific redirect), add a file named
`traefik/dynamic/<name>.local.yaml`. Git ignores it; Traefik loads and watches
it with the shared files. Traefik renders these files as Go templates, comments
included: never write `{{` in them unless you mean it.

Subdirectories are loaded too, but only watched at their top level: after
changing a file inside one, `docker compose restart traefik`.

**One broken file breaks them all.** Traefik loads the directory as a single
configuration: if any file fails to parse, it rejects the whole directory,
including the `crowdsec` and `edge` middlewares the entry points require, and
at startup that leaves every router failing. After editing, check
`docker compose logs traefik` for errors before you restart anything.

## Client-certificate (mTLS) endpoints

An endpoint can accept only clients that present a certificate from its own
CA: Traefik refuses the TLS handshake otherwise, before any request exists.
ip-valet's API is the first ([`examples/ip-valet/`](../examples/ip-valet/compose.override.yaml)).

**How it works.** For each name in `MTLS_CLIENT_CAS` (`.env`),
[`traefik/dynamic/mtls.yaml`](../traefik/dynamic/mtls.yaml) defines a TLS
option `mtls-<name>` trusting only `traefik/client-ca/<name>.pem`. A router
opts in with the label `tls.options=mtls-<name>@file`. The option is TLS 1.3
only (TLS 1.2 would send the client certificate in clear), keeps strict SNI,
and requires the *clientAuth* key usage. A request whose Host is an mTLS
router but whose TLS session was opened for another name (another host on the
same wildcard, HTTP/2 connection reuse) gets 421 Misdirected Request: no
request reaches the router without a verified certificate. CrowdSec, the WAF
and the edge headers still apply behind the certificate. CI tests each of
these.

**There is no revocation.** Traefik checks no CRL and no OCSP: a client
certificate works until it expires, even if its key is stolen. Issue
certificates with the shortest lifetime you can renew (the commands below use
30 days), and keep a second, revocable credential per client in the
application: ip-valet's API keys can be revoked one by one. To cut off every
certificate at once, replace the CA.

### Setting up an endpoint

1. **Create the CA**, on an administration machine, never on the ingress
   host. The key is encrypted with a passphrase you are asked for; keep it
   offline.

   ```bash
   openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 1825 -subj "/CN=ip-valet client CA" -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout ipvalet-ca.key -out ipvalet.pem
   ```

2. **Put the CA certificate on the ingress host** as
   `traefik/client-ca/ipvalet.pem` (public, mode 0644), and add the name to
   `.env`: `MTLS_CLIENT_CAS=ipvalet` (space-separated for several endpoints).
3. **Apply:** `docker compose up -d --wait`. Traefik reads CA files when its
   TLS configuration loads: after replacing a CA file later,
   `docker compose restart traefik`.
4. **Opt the router in** in the application's labels:
   `traefik.http.routers.<name>.tls.options: mtls-ipvalet@file`.

### Issuing a client certificate

The client generates its key, which never leaves it, and sends you the
request:

```bash
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=unifi-worker-office" -keyout client.key -out client.csr
```

You sign it with the CA, for 30 days:

```bash
openssl x509 -req -in client.csr -CA ipvalet.pem -CAkey ipvalet-ca.key -set_serial "0x$(openssl rand -hex 16)" -days 30 -out client.pem -extfile <(printf '%s\n' basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature extendedKeyUsage=clientAuth)
```

and the client checks it can connect:

```bash
curl --cert client.pem --key client.key https://api.ip.example.com/healthz
```

For lifetimes of hours instead of weeks, renewed automatically, run a small
CA service such as smallstep's `step-ca` instead of signing by hand; the
ingress only ever needs its root certificate.

### Rotating the CA

Append the new CA certificate to `traefik/client-ca/<name>.pem` (a file may
hold several), restart Traefik, reissue every client certificate from the new
CA, then remove the old certificate from the file and restart again.

### When something is wrong

| Client sees | Meaning |
| --- | --- |
| `alert certificate required` | No certificate sent. |
| `alert unknown ca` | Certificate from another CA, or the CA file on the host is not the one that signed it. |
| `alert certificate expired` | Time to issue a new one. |
| `alert bad certificate` | Certificate lacks the *clientAuth* extended key usage, or is otherwise invalid. |
| `alert protocol version` | Client limited to TLS 1.2 or older. |
| `421 Misdirected Request` | The connection was opened for another host name; the client must connect to the endpoint's own name. |
| Handshake fails for everyone, `building TLS config` in Traefik's log | The CA file is missing or unreadable. |
| `unknown TLS options: mtls-<name>@file` in Traefik's log | The name is not in `MTLS_CLIENT_CAS`, or is not lowercase letters, digits and hyphens. Only that router fails. |

## Rotating the bouncer key

The key is generated at first start into CrowdSec's data volume. To replace it:

```bash
docker compose exec crowdsec cscli bouncers delete traefik
```

```bash
docker compose run --rm --no-deps --entrypoint rm volume-init /volumes/crowdsec-data/traefik-bouncer/bouncer_key_traefik
```

```bash
docker compose up -d --wait --force-recreate crowdsec traefik
```

`volume-init` generates a new key, CrowdSec registers it and Traefik reads it.
The same three commands repair a key mismatch (every request answering 403,
`invalid API key` in CrowdSec's log).

## Backups

| Volume | Holds | Without a backup |
| --- | --- | --- |
| `ingress_traefik-acme` | ACME account and certificates | Certificates are issued again. Fine occasionally; Let's Encrypt allows 5 identical certificates per week. |
| `ingress_crowdsec-data` | Decisions, alerts, the bouncer key, its registration | Starts empty and registers a new key. Local ban history is lost; the community blocklist returns within minutes. |
| `ingress_crowdsec-config` | Hub items, machine credentials | Recreated at start. |

Keep the bouncer key and CrowdSec's database together: restore
`ingress_crowdsec-data` whole, never one without the other.

```bash
docker run --rm -v ingress_traefik-acme:/from:ro -v "$PWD":/to alpine tar -czf /to/traefik-acme.tgz -C /from .
```

## Putting something in front of Traefik

The stack assumes clients connect to Traefik directly, so the address on the
connection is the client's.

- **A TCP load balancer that preserves the client address** (AWS NLB with
  instance targets, the default): nothing to change.
- **Anything that terminates HTTP** (Cloudflare proxied mode, an ALB, a CDN):
  every request arrives from the proxy's addresses. Unchanged, CrowdSec would
  ban the proxy and take every site down. Before switching, all at once: set
  the proxy's ranges in `TRAEFIK_ENTRYPOINTS_WEBSECURE_FORWARDEDHEADERS_TRUSTEDIPS`
  (an overlay), the same ranges in `forwardedHeadersTrustedIPs` in
  `traefik/dynamic/crowdsec.yaml`, remove that vendor's client-address header
  from the `edge` middleware's list if you want applications to read it, and
  make CrowdSec's log parsing use `X-Forwarded-For` rather than `ClientHost`.
  This is a design change, not a setting; test it in staging.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| TLS error / connection reset for a host | No certificate for that name. With the wildcard overlay: the token lacks *Zone / Zone / Read* or *Zone / DNS / Edit*, is limited to other addresses, or the name is two levels below the wildcard. Without it: DNS does not point here, or port 443 is closed to Let's Encrypt. `docker compose logs traefik \| grep -i acme`. |
| 404 | No router matches: `traefik.enable` missing, a typo in `Host(...)`, or the container is not running. |
| 502 or 504 | Router found, container unreachable: not on `edge`, wrong port label, or the application is down. |
| 403 everywhere | You are banned (`cscli decisions list`), CrowdSec has been unreachable for over 5 minutes, or the bouncer key does not match. |
| 403 on one request type | AppSec blocked it: `cscli metrics show appsec-rule`. |
| `DOCKER_GID` error from compose | `.env` is missing or does not set it. |
| Pool overlaps with other one on this address space | Another Docker network uses `172.30.255.0/24`, `172.30.254.0/28` or a subnet from `compose.override.yaml`: change the addressing block in `.env`, or the override. |
| An application on its own network gets 502 or 504 | Its `traefik.docker.network` label is missing, so Traefik tries `edge`; or the network is missing from Traefik (`docker compose config --networks`). |
