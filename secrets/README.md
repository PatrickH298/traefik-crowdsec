# secrets/

Files here are mounted into containers as Docker secrets. Everything in this
directory except this README is ignored by git.

The base stack needs none: the CrowdSec bouncer key is generated on the host at
first start and kept in CrowdSec's data volume.

| File | Needed by | Contents |
| --- | --- | --- |
| `cf_dns_api_token` | `overlays/acme-dns-cloudflare.yaml` | Cloudflare API token with *Zone / Zone / Read* and *Zone / DNS / Edit*, limited to the certificate's zone and to the host's addresses (details in the overlay) |

## Ownership

Outside Swarm, Compose bind-mounts secret files with their permissions from
the host (it ignores `uid`, `gid` and `mode`). Traefik runs as uid 65532, so
its files must belong to that uid, readable by it alone:

```bash
sudo chmod 0700 secrets
```

```bash
read -rsp 'Token: ' TOKEN && printf '%s' "$TOKEN" | sudo install -o 65532 -g 65532 -m 0400 /dev/stdin secrets/cf_dns_api_token; unset TOKEN
```

`read -s` keeps the token out of the terminal and the shell history. Uid 65532
is not a user on the host, so only root and the container can read the file.
