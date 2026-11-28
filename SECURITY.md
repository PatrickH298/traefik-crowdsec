# Security policy

This repository holds the configuration of an internet-facing ingress
(Traefik with CrowdSec). A weakness in it can expose every service behind it.

## Reporting a vulnerability

Please report privately, through GitHub: the repository's **Security** tab,
then **Report a vulnerability**. Do not open a public issue or pull request for
a security problem.

Useful details: the file and setting concerned, what an attacker can do, and
how to reproduce it against a stack started from this repository.

## Scope

- In scope: the compose files, Traefik and CrowdSec configuration, overlays,
  examples and CI in this repository.
- Out of scope: vulnerabilities in Traefik, CrowdSec, the bouncer plugin or the
  socket proxy themselves; report those to their projects. Updates to them
  arrive here through Renovate.
