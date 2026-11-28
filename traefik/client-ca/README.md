# traefik/client-ca/

CA certificates for endpoints that only accept clients presenting a
certificate (mutual TLS). Everything here except this README is ignored by
git: each host holds the CAs of its own endpoints.

For each endpoint, a file `<name>.pem` and the name in `MTLS_CLIENT_CAS` in
`.env`. Traefik then has a TLS option `mtls-<name>` that accepts only client
certificates chaining to that file
([`traefik/dynamic/mtls.yaml`](../dynamic/mtls.yaml)). Routers opt in with
`tls.options=mtls-<name>@file`.

- These are certificates, not keys: public, readable by Traefik (mode 0644).
  **The CA's private key never comes to this host.**
- A file may hold several CA certificates, concatenated: put the new CA next
  to the old one while you rotate, remove the old one afterwards.
- Traefik reads the files when its TLS configuration loads. After changing
  one, `docker compose restart traefik`.

Creating a CA and issuing client certificates:
[docs/operations.md](../../docs/operations.md#client-certificate-mtls-endpoints).
