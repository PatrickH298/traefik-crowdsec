# Deploying on AWS with Terraform

The stack needs nothing from the host beyond Docker, so a host is: an instance,
a first-boot file that installs Docker and starts the stack from a release tag,
and the network and IAM around it. This page is the contract and the settings
that matter; [`deploy/aws/cloud-init.yaml.tftpl`](../deploy/aws/cloud-init.yaml.tftpl)
is a working first-boot template for Ubuntu 24.04.

The same applies on any provider with cloud-init: only the instance, network
and secrets sections are AWS-specific.

## What a host needs

| Input | Where it comes from |
| --- | --- |
| This repository at a release tag | `git clone --branch <tag>` at first boot. Tags are immutable ([github-repository-settings.md](github-repository-settings.md)). |
| `.env` | Rendered by Terraform from non-secret variables (`ingress_env`), plus `DOCKER_GID` read on the host. |
| Secrets | The wildcard overlay's Cloudflare token, from SSM Parameter Store (`cf_token_param`), fetched by the instance role at boot: never through Terraform variables or user data. None without the overlay. |
| The host's own networks | Optional `compose.override.yaml`, kept per host in the Terraform repository and passed as `compose_override`; the template adds it to `COMPOSE_FILE`. |
| CA certificates of mTLS endpoints | Optional `mtls_client_cas` (name => PEM, read with `file()`); the template writes them to `traefik/client-ca/` and sets `MTLS_CLIENT_CAS`. Public certificates: user data is fine. The CA keys never go near Terraform or the host. |
| Applications | Their own repositories and tags, started after the ingress. |

What it produces: TCP 80 and 443 answered by Traefik on IPv4 and IPv6, the
`edge` network for applications, logs rotated by Docker (or shipped to
CloudWatch), state in two Docker volumes ([operations.md](operations.md#backups)).

## Instance

```hcl
resource "aws_instance" "ingress" {
  ami                    = data.aws_ami.ubuntu_2404.id
  instance_type          = "t4g.small"           # 2 GiB is comfortable for the stack plus a small application
  subnet_id              = aws_subnet.public.id  # with an IPv6 CIDR block
  ipv6_address_count     = 1
  vpc_security_group_ids = [aws_security_group.ingress.id]
  iam_instance_profile   = aws_iam_instance_profile.ingress.name
  user_data              = templatefile("${path.module}/cloud-init.yaml.tftpl", { /* see the template */ })
  user_data_replace_on_change = true             # a new tag means a new instance

  metadata_options {
    http_tokens                 = "required"     # IMDSv2 only
    http_put_response_hop_limit = 1              # containers (one hop further) cannot reach the metadata service
    http_endpoint               = "enabled"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
    volume_size = 20
  }
}

resource "aws_eip" "ingress" {
  instance = aws_instance.ingress.id
  domain   = "vpc"
}
```

**`http_put_response_hop_limit = 1` matters.** Containers reach the network
through Docker's bridge, one hop further than the host. With a hop limit of 1
and IMDSv2 required, nothing in a container can obtain the instance role's
credentials, even if Traefik, CrowdSec or an application is compromised. The
host's own tools (the AWS CLI at boot, Docker's awslogs driver) still can.

## Network

```hcl
resource "aws_security_group" "ingress" {
  vpc_id = aws_vpc.main.id
}

resource "aws_vpc_security_group_ingress_rule" "web" {
  for_each          = { http4 = [80, "0.0.0.0/0", null], https4 = [443, "0.0.0.0/0", null],
                        http6 = [80, null, "::/0"], https6 = [443, null, "::/0"] }
  security_group_id = aws_security_group.ingress.id
  ip_protocol       = "tcp"
  from_port         = each.value[0]
  to_port           = each.value[0]
  cidr_ipv4         = each.value[1]
  cidr_ipv6         = each.value[2]
}

resource "aws_vpc_security_group_egress_rule" "all" {
  for_each          = { v4 = ["0.0.0.0/0", null], v6 = [null, "::/0"] }
  security_group_id = aws_security_group.ingress.id
  ip_protocol       = "-1"
  cidr_ipv4         = each.value[0]
  cidr_ipv6         = each.value[1]
}
```

- **No SSH rule.** Use SSM Session Manager (`AmazonSSMManagedInstanceCore`
  on the role); port forwarding through it reaches loopback-only admin ports
  such as ip-valet's dashboard.
- **IPv6** needs the subnet to have an IPv6 block and a route to the internet
  gateway. ip-valet's IPv6-only detection host depends on it.
- **DNS:** A records to the Elastic IP, AAAA to the instance's IPv6 address
  (Route 53 records in the same Terraform).
- **In front of it:** nothing, or an NLB with instance targets (it preserves
  client addresses). Not an ALB or CloudFront: they terminate HTTP, and
  CrowdSec would see their addresses instead of clients'
  ([operations.md](operations.md#putting-something-in-front-of-traefik)).
- **Egress** is open: Traefik needs Let's Encrypt and plugins.traefik.io (with
  the wildcard overlay also api.cloudflare.com, and DNS to 1.1.1.1 and 1.0.0.1
  for propagation checks), CrowdSec its hub and the community blocklist, the
  host Docker Hub and Ubuntu mirrors. Restricting it by host name needs an
  egress proxy or firewall.
- **Cloudflare token client-IP filter:** list the Elastic IP and the
  instance's IPv6 address. Both are stable for the instance's life; a replaced
  instance keeps the Elastic IP but gets a new IPv6 address unless you assign
  a fixed one (`ipv6_addresses`) in Terraform.

## IAM

The instance role needs:

- `AmazonSSMManagedInstanceCore` (managed policy), for Session Manager;
- with `overlays/logging-awslogs.yaml`: `logs:CreateLogStream` and
  `logs:PutLogEvents` on the log group (create the group, with its retention,
  in Terraform);
- with the wildcard overlay: `ssm:GetParameter` on that one parameter, and
  `kms:Decrypt` on its key if it is not the AWS-managed one.

Nothing else. In particular, no `ec2:*`: the host does not manage itself.

## Updating a host

Two ways, pick one per host:

- **Replace** (immutable): bump the tag variable, `terraform apply`. With
  `user_data_replace_on_change`, the instance is rebuilt from scratch.
  Certificates are issued again unless `ingress_traefik-acme` lives on an EBS
  volume that outlives the instance; Let's Encrypt allows 5 identical
  certificates per week, which is plenty for occasional replacement.
- **In place**: run the [update commands](operations.md#updating) through SSM
  Run Command or Session Manager. Faster, keeps state, and Terraform does not
  notice; fine for patch releases.

Ubuntu's `unattended-upgrades` (installed by the template) applies OS security
updates; reboot when it asks (`/var/run/reboot-required`), or let Terraform
replace the instance on a schedule.

## Two hosts today

Both with the wildcard overlay:

| Host | `ingress_env` | `compose_override` | `mtls_client_cas` | Applications |
| --- | --- | --- | --- | --- |
| authentik | `COMPOSE_FILE=compose.yaml:overlays/acme-dns-cloudflare.yaml`, `ACME_DNS_DOMAIN`, plus `overlays/crowdsec-authentik.yaml` in `COMPOSE_FILE` when authentik's log is opted in | none: authentik is alone on `edge` | none | authentik, with [`examples/authentik/`](../examples/authentik/compose.override.yaml) |
| ip-valet | same `COMPOSE_FILE`, `ACME_DNS_DOMAIN` | none needed | `{ ipvalet = file(...) }`: the API is mTLS only | ip-valet, with [`examples/ip-valet/`](../examples/ip-valet/compose.override.yaml) |

ip-valet's detection hosts (`v4.ip.example.com`, `v6.ip.example.com`) sit two
labels below `example.com`, outside its wildcard: they get certificates of their
own through DNS-01, or a wildcard of their own with the router label shown in
the overlay.

Both run the same tag of this repository. A third host is another instance
with its own `ingress_env`, perhaps a `compose_override` for applications that
should not share `edge`, and its applications; nothing in the repository
changes.
