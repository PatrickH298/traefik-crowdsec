# crowdsec/authentik/

The parser and scenarios of the CrowdSec hub collection
[`firix/authentik`](https://github.com/crowdsecurity/hub/blob/5b30d36c5ef98bec35da2009b24c27b9d4d5d95b/collections/firix/authentik.yaml),
vendored unmodified and loaded only through
[`overlays/crowdsec-authentik.yaml`](../../overlays/crowdsec-authentik.yaml).

| File | Hub item | Version | SHA-256 |
| --- | --- | --- | --- |
| `authentik-logs.yaml` | parser `firix/authentik-logs` (`s01-parse`) | 0.2 | `f9bbaa202dc638e63042bd5a3c00a2ad3b93f6ef1226a6980614a8c6fc199480` |
| `authentik-bf.yaml` | scenarios `firix/authentik-bf`, `firix/authentik-bf_user-enum` | 0.2 | `aacc48254b1bbb05eb25ba445530e7685520738ef22bfee323af0ee305598c4c` |

Fetched from [crowdsecurity/hub](https://github.com/crowdsecurity/hub) at
commit `5b30d36c5ef98bec35da2009b24c27b9d4d5d95b`. The digests are the ones
the hub index in `crowdsecurity/crowdsec:v1.8.2` lists for version 0.2, and
CI checks the files against `SHA256SUMS`.

## Why vendored

The base stack installs its collections from the hub at every start. That
is fine for CrowdSec's own collections, but this one is a community item:
if it were removed or renamed, the image's startup script would stop before
CrowdSec runs, and after five minutes the bouncer would answer 403 to every
site on the host. Vendored, it cannot disappear, and it only changes through
a reviewed pull request. The cost: updates are by hand (below).

## What it reads

authentik's server logs one JSON line per audit event. The parser takes the
`login_failed` and `invalid_identifier` events and reads the client's address
from `client_ip`, which is right only because authentik trusts
`X-Forwarded-For` from Traefik alone. Tested against authentik 2026.11:
CrowdSec bans an address after 6 wrong passwords in a row, or after 6
different unknown usernames, and ignores the same lines from a container
labelled with any other type. Each authentik upgrade is checked the same way
in the authentik-server repository's smoke test.

## Updating

Renovate does not track these files. To take a new hub version, read its
diff on the hub first, then:

```bash
hub=<commit of crowdsecurity/hub>
```

```bash
curl -fsSo crowdsec/authentik/authentik-logs.yaml "https://raw.githubusercontent.com/crowdsecurity/hub/$hub/parsers/s01-parse/firix/authentik-logs.yaml"
```

```bash
curl -fsSo crowdsec/authentik/authentik-bf.yaml "https://raw.githubusercontent.com/crowdsecurity/hub/$hub/scenarios/firix/authentik-bf.yaml"
```

```bash
(cd crowdsec/authentik && sha256sum authentik-logs.yaml authentik-bf.yaml > SHA256SUMS)
```

Then update the table and commit above, and compare the digests with the hub
index (`.parsers["firix/authentik-logs"].versions` in `/etc/crowdsec/hub/.index.json`).
