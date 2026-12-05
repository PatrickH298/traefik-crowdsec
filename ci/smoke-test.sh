#!/usr/bin/env bash
# End-to-end smoke test for the ingress stack, run by CI on every pull request.
#
# Brings the stack up with the whoami example behind it and checks behaviour,
# not just that containers start: redirects, TLS policy, header stripping,
# WAF blocking, IP bans, log acquisition, authentik brute-force bans, socket
# proxy allowlists, per-host networks, a client-certificate (mTLS) endpoint
# and the container hardening.
# It changes nothing in the repository except git-ignored test certificates,
# removed on exit.
#
# The stack is started with overlays/crowdsec-authentik.yaml,
# compose.override.example.yaml (an isolated per-host network, with a second
# application on it) and ci/compose.test.yaml (a network with a route out, to
# check Traefik's default route stays on edge), and with
# MTLS_CLIENT_CAS=ci-test and a test CA in traefik/client-ca/.
#
# Needs Docker with compose, curl, openssl and jq. Run from anywhere:
#   ci/smoke-test.sh
# Variables:
#   INGRESS_COMPOSE  command to run compose for the stack (default: docker compose
#                    with compose.yaml, overlays/crowdsec-authentik.yaml,
#                    compose.override.example.yaml, ci/compose.test.yaml)
#   KEEP_RUNNING=1   leave the stack up afterwards
#   SKIP_IPV6=1      skip the IPv6 checks (for kernels without IPv6)
set -euo pipefail

cd "$(dirname "$0")/.."
read -r -a ingress <<< "${INGRESS_COMPOSE:-docker compose -f compose.yaml -f overlays/crowdsec-authentik.yaml -f compose.override.example.yaml -f ci/compose.test.yaml}"
app=(docker compose -f examples/whoami/compose.yaml)
host=whoami.test
iso_host=isolated.test # served from the per-host network edge-example
mtls_host=mtls.test    # requires a client certificate
certdir=traefik/dynamic/ci-test.local
client_ca=traefik/client-ca/ci-test.pem
pki=$(mktemp -d) # test CA keys and client certificates, never in the repository
failures=0

log()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
pass() { printf '  \033[32mok\033[0m   %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }
check() { # check <description> <command...>: passes when the command succeeds
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}
check_not() { # check_not <description> <command...>: passes when the command fails
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then fail "$d"; else pass "$d"; fi
}
# curl straight to the published ports, never through a proxy from the environment
c() {
  env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy \
    curl -sS --max-time 10 --resolve "$host:443:127.0.0.1" --resolve "$host:80:127.0.0.1" \
    --resolve "$iso_host:443:127.0.0.1" --resolve "$mtls_host:443:127.0.0.1" \
    --cacert "$certdir/cert.pem" "$@"
}
with_cert() { c --cert "$pki/$1.pem" --key "$pki/$1.key" "${@:2}"; } # with_cert <client> <curl args>
status() { c -o /dev/null -w '%{http_code}' "$@" || true; }
tls_alert() { # tls_alert <alert text> <openssl s_client options...>
  local want=$1 out; shift
  # s_client fails when the handshake does, which is the point: keep its output only
  out=$(openssl s_client -connect 127.0.0.1:443 -servername "$host" "$@" </dev/null 2>&1 || true)
  grep -q "$want" <<< "$out"
}
cscli() { "${ingress[@]}" exec -T crowdsec cscli "$@"; }

cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ] || [ "$failures" -ne 0 ]; then
    log "logs (failure)"
    "${ingress[@]}" ps -a || true
    "${ingress[@]}" logs --no-color --tail=80 || true
  fi
  if [ "${KEEP_RUNNING:-0}" != 1 ]; then
    docker rm -f ci-isolated ci-mtls ci-authentik-log ci-other-log >/dev/null 2>&1 || true
    WHOAMI_HOST=$host "${app[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
    "${ingress[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
  fi
  rm -rf "$certdir" "$pki"
  rm -f "$client_ca"
}
trap cleanup EXIT

log "test server certificate (Let's Encrypt cannot issue for .test)"
mkdir -p "$certdir"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=$host" -addext "subjectAltName=DNS:$host,DNS:$iso_host,DNS:$mtls_host" \
  -keyout "$certdir/key.pem" -out "$certdir/cert.pem" 2>/dev/null
chmod 0644 "$certdir/key.pem" # read by Traefik's uid in the container
cat > "$certdir/certificate.yaml" <<'EOF'
tls:
  certificates:
    - certFile: /etc/traefik/dynamic/ci-test.local/cert.pem
      keyFile: /etc/traefik/dynamic/ci-test.local/key.pem
EOF

log "test CA and client certificates for the mTLS endpoint"
# The same commands as docs/operations.md, shortened to one day.
make_ca() { # make_ca <name>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
    -subj "/CN=$1" -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$pki/$1.key" -out "$pki/$1.pem" 2>/dev/null
}
issue() { # issue <ca> <client> <extendedKeyUsage>
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$2" \
    -keyout "$pki/$2.key" -out "$pki/$2.csr" 2>/dev/null
  openssl x509 -req -in "$pki/$2.csr" -CA "$pki/$1.pem" -CAkey "$pki/$1.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days 1 -out "$pki/$2.pem" -extfile <(printf '%s\n' \
      "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature" \
      "extendedKeyUsage=$3") 2>/dev/null
}
make_ca ci-test-ca
issue ci-test-ca worker clientAuth
issue ci-test-ca server-only serverAuth # right CA, wrong usage
make_ca rogue-ca
issue rogue-ca rogue clientAuth
install -m 0644 "$pki/ci-test-ca.pem" "$client_ca"
export MTLS_CLIENT_CAS=ci-test

log "start the stack"
"${ingress[@]}" up -d --wait --wait-timeout 600
WHOAMI_HOST=$host "${app[@]}" up -d --wait --wait-timeout 120

log "routing ready"
for _ in $(seq 1 60); do
  [ "$(status "https://$host/")" = 200 ] && break
  sleep 2
done
check "HTTPS request reaches the application" test "$(status "https://$host/")" = 200

log "HTTP to HTTPS redirect"
redirect=$(c -o /dev/null -w '%{http_code} %{redirect_url}' "http://$host/a/b?c=d" || true)
check "port 80 redirects permanently to https://$host/a/b?c=d (no :443)" \
  test "$redirect" = "301 https://$host/a/b?c=d"

log "TLS policy"
check "TLS 1.2 is accepted" c -o /dev/null --tlsv1.2 --tls-max 1.2 "https://$host/"
check "TLS 1.3 is accepted" c -o /dev/null --tlsv1.3 "https://$host/"
# The server's own alert, so a client that refuses old protocols itself
# cannot make these pass.
check "TLS 1.1 is refused by the server" \
  tls_alert 'alert protocol version' -tls1_1 -cipher 'DEFAULT:@SECLEVEL=0'
check "TLS 1.2 CBC suites are refused by the server" \
  tls_alert 'alert handshake failure' -tls1_2 -cipher ECDHE-ECDSA-AES128-SHA:ECDHE-RSA-AES128-SHA
check_not "unknown SNI gets no certificate (sniStrict)" \
  c -k -o /dev/null --resolve unknown.test:443:127.0.0.1 https://unknown.test/

log "response headers"
headers=$(c -D - -o /dev/null "https://$host/")
check "HSTS for one year" grep -qi '^strict-transport-security: max-age=31536000' <<< "$headers"
check "X-Content-Type-Options: nosniff" grep -qi '^x-content-type-options: nosniff' <<< "$headers"
check_not "no Server header" grep -qi '^server:' <<< "$headers"

log "spoofable request headers are stripped before the application"
echo_body=$(c "https://$host/" \
  -H 'Forwarded: for=1.2.3.4' -H 'X-Original-URL: /admin' -H 'X-Rewrite-URL: /admin' \
  -H 'X-Forwarded-For: 6.6.6.6' -H 'X-Real-Ip: 9.9.9.9' -H 'X_Auth_User: spoof')
check "the application answered" grep -qi "^Host: $host" <<< "$echo_body"
check_not "Forwarded removed" grep -qi '^Forwarded:' <<< "$echo_body"
check_not "X-Original-URL removed" grep -qi '^X-Original-Url:' <<< "$echo_body"
check_not "X-Rewrite-URL removed" grep -qi '^X-Rewrite-Url:' <<< "$echo_body"
check_not "aliasing header X_Auth_User removed" grep -qi '^X_Auth_User:' <<< "$echo_body"
check_not "client X-Forwarded-For discarded" grep -q '6\.6\.6\.6' <<< "$echo_body"
check_not "client X-Real-Ip discarded" grep -q '9\.9\.9\.9' <<< "$echo_body"
vendor_body=$(c "https://$host/" \
  -H 'X-Client-IP: 7.7.7.7' -H 'True-Client-IP: 7.7.7.7' -H 'CF-Connecting-IP: 7.7.7.7' \
  -H 'X-Cluster-Client-IP: 7.7.7.7' -H 'Fastly-Client-IP: 7.7.7.7' -H 'Forwarded-For: 7.7.7.7' \
  -H 'X-Forwarded-Prefix: /evil' -H 'X-Forwarded-Uri: /evil' -H 'X-Forwarded-Ssl: off')
check_not "vendor client-address headers removed" grep -q '7\.7\.7\.7' <<< "$vendor_body"
check_not "client X-Forwarded-Prefix and -Uri removed" grep -qi '/evil' <<< "$vendor_body"
check_not "client X-Forwarded-Ssl removed" grep -qi '^X-Forwarded-Ssl:' <<< "$vendor_body"

log "path policy"
check "encoded NUL in the path is rejected" test "$(status "https://$host/a%00b")" = 400
check "encoded backslash in the path is rejected" test "$(status "https://$host/a%5Cb")" = 400

log "CrowdSec AppSec (WAF)"
check "GET /.env is blocked (crowdsecurity/vpatch-env-access)" test "$(status "https://$host/.env")" = 403
check "a normal request still passes" test "$(status "https://$host/index.html")" = 200

log "CrowdSec reads Traefik's access log through the Docker API"
parsed=0
for _ in $(seq 1 30); do
  parsed=$(cscli metrics show acquisition -o json 2>/dev/null \
    | jq '[.acquisition // {} | to_entries[] | select(.key | test("ingress-traefik")) | .value.parsed // 0] | add // 0')
  [ "${parsed:-0}" -gt 0 ] && break
  sleep 2
done
check "access log lines parsed by crowdsecurity/traefik-logs (got ${parsed:-0})" test "${parsed:-0}" -gt 0

log "bouncer"
bouncers=$(cscli bouncers list -o json)
check "Traefik bouncer registered and pulling" \
  jq -e 'map(select(.name == "traefik" and (.last_pull // "") != "")) | length == 1' <<< "$bouncers"

log "IP ban end to end"
client_ip=$(c "https://$host/" | sed -n 's/^X-Real-Ip: //Ip' | tr -d '\r')
check "Traefik sees a client address ($client_ip)" test -n "$client_ip"
cscli decisions add --ip "$client_ip" --duration 5m --reason smoke-test >/dev/null
banned=no
for _ in $(seq 1 30); do # stream mode pulls every 15s
  [ "$(status "https://$host/")" = 403 ] && { banned=yes; break; }
  sleep 2
done
check "banned address gets 403" test "$banned" = yes
check "banned address gets no redirect on port 80 either" test "$(status "http://$host/")" = 403
cscli decisions delete --ip "$client_ip" >/dev/null
unbanned=no
for _ in $(seq 1 30); do
  [ "$(status "https://$host/")" = 200 ] && { unbanned=yes; break; }
  sleep 2
done
check "address is served again once the decision is deleted" test "$unbanned" = yes

log "authentik brute-force bans (overlays/crowdsec-authentik.yaml)"
check "the overlay's parser is loaded (firix/authentik-logs)" \
  jq -e '[.parsers[] | select(.name == "firix/authentik-logs" and (.status | test("enabled")))] | length == 1' \
  <<< "$(cscli parsers list -o json)"
check "the overlay's scenarios are loaded (firix/authentik-bf)" \
  jq -e '[.scenarios[] | select(.name == "firix/authentik-bf" and (.status | test("enabled")))] | length == 1' \
  <<< "$(cscli scenarios list -o json)"
# Six failed sign-ins as authentik's server logs them (authentik 2026.11), from
# a container that opts in by label the way authentik's does, and the same
# lines from a container labelled as any other application. CrowdSec reads
# both through the Docker API; only the first may lead to a ban.
authentik_failure() { # authentik_failure <client address> <username>
  printf '{"action":"login_failed","client_ip":"%s","context":{"username":"%s"},"event":"Created Event","level":"info","logger":"authentik.events.models","timestamp":"%s"}' \
    "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%S.%6N)"
}
log_container() { # log_container <name> <crowdsec.labels.type> <client address>
  local lines=() i
  for i in 1 2 3 4 5 6; do lines+=("$(authentik_failure "$3" "smoke-$i")"); done
  # Waits a moment so CrowdSec is attached before the lines are written.
  docker run -d --name "$1" --network none \
    --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --label crowdsec.enable=true --label "crowdsec.labels.type=$2" \
    --entrypoint /bin/sh "$(docker inspect -f '{{.Config.Image}}' "$("${ingress[@]}" ps -q traefik)")" \
    -c 'sleep 3; for line in "$@"; do echo "$line"; done; sleep 120' sh "${lines[@]}" >/dev/null
}
attacker=203.0.113.77 # documentation range: never on any allowlist
bystander=203.0.113.88
log_container ci-authentik-log authentik "$attacker"
log_container ci-other-log another-app "$bystander"
banned=no
for _ in $(seq 1 30); do
  cscli decisions list --ip "$attacker" -o json | jq -e 'length > 0' >/dev/null 2>&1 && { banned=yes; break; }
  sleep 2
done
check "six failed sign-ins in authentik's log get the client banned" test "$banned" = yes
check "the ban comes from firix/authentik-bf" \
  jq -e '[.[].decisions[] | select(.scenario | startswith("firix/authentik-bf"))] | length > 0' \
  <<< "$(cscli decisions list --ip "$attacker" -o json)"
# Only once CrowdSec has read all six lines can "no ban" mean anything.
other_lines='{}'
for _ in $(seq 1 30); do
  other_lines=$(cscli metrics show acquisition -o json 2>/dev/null | jq -c '.acquisition["docker:/ci-other-log"] // {}')
  jq -e '(.reads // 0) >= 6' <<< "$other_lines" >/dev/null && break
  sleep 2
done
check "the same lines from another application are read ($other_lines)" jq -e '(.reads // 0) >= 6' <<< "$other_lines"
check "but none is parsed" jq -e '(.parsed // 0) == 0' <<< "$other_lines"
check_not "and nobody is banned for them" \
  jq -e 'length > 0' <<< "$(cscli decisions list --ip "$bystander" -o json)"
cscli decisions delete --ip "$attacker" >/dev/null || true
docker rm -f ci-authentik-log ci-other-log >/dev/null

log "recreating Traefik keeps one bouncer identity"
"${ingress[@]}" up -d --wait --force-recreate --no-deps traefik >/dev/null 2>&1
for _ in $(seq 1 30); do
  [ "$(status "https://$host/")" = 200 ] && break
  sleep 2
done
sleep 20 # at least one decision pull after the restart
bouncers=$(cscli bouncers list -o json)
check "still exactly one bouncer entry (no traefik@<address> copies)" \
  jq -e 'map(select(.name | startswith("traefik"))) | length == 1' <<< "$bouncers"
check "Traefik authenticates after the restart" test "$(status "https://$host/.env")" = 403

log "Docker socket proxies"
in_traefik() { "${ingress[@]}" exec -T traefik wget -q -T 5 -O /dev/null "$@"; }
in_crowdsec() { "${ingress[@]}" exec -T crowdsec wget -q -T 5 -O /dev/null "$@"; }
traefik_api=http://socket-proxy-traefik:2375/v1.44
traefik_id=$("${ingress[@]}" ps -q traefik)
check "Traefik may list containers" in_traefik "$traefik_api/containers/json"
check_not "Traefik may not create containers" in_traefik --post-data '{}' "$traefik_api/containers/create"
check_not "Traefik may not read container logs" in_traefik "$traefik_api/containers/$traefik_id/logs?stdout=1"
check_not "Traefik may not exec into containers" in_traefik --post-data '{}' "$traefik_api/containers/$traefik_id/exec"
check_not "Traefik cannot reach CrowdSec's socket proxy" in_traefik http://socket-proxy-crowdsec:2375/_ping
check_not "CrowdSec cannot reach Traefik's socket proxy" in_crowdsec http://socket-proxy-traefik:2375/_ping
check_not "CrowdSec may not create containers" \
  in_crowdsec --post-data '{}' http://socket-proxy-crowdsec:2375/v1.44/containers/create

log "per-host network (compose.override.example.yaml)"
whoami_image=$(docker inspect -f '{{.Config.Image}}' "$(WHOAMI_HOST=$host "${app[@]}" ps -q whoami)")
docker run -d --name ci-isolated --network edge-example \
  --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
  --label traefik.enable=true \
  --label traefik.docker.network=edge-example \
  --label "traefik.http.routers.ci-isolated.rule=Host(\`$iso_host\`)" \
  --label traefik.http.services.ci-isolated.loadbalancer.server.port=8080 \
  "$whoami_image" --port 8080 >/dev/null
for _ in $(seq 1 30); do
  [ "$(status "https://$iso_host/")" = 200 ] && break
  sleep 2
done
check "an application on edge-example is served through Traefik" test "$(status "https://$iso_host/")" = 200
check "Traefik reaches it from its fixed address 172.30.253.2" \
  grep -q '^RemoteAddr: 172\.30\.253\.2:' <<< "$(c "https://$iso_host/")"
check "it still goes through CrowdSec (/.env blocked)" test "$(status "https://$iso_host/.env")" = 403
iso_ip=$(docker inspect -f '{{index .NetworkSettings.Networks "edge-example" "IPAddress"}}' ci-isolated)
traefik_image=$(docker inspect -f '{{.Config.Image}}' "$traefik_id") # has wget; whoami has no tools
probe() { # probe <network>: fetch the isolated application from a throwaway container on <network>
  docker run --rm --network "$1" --user 65532:65532 --read-only --cap-drop ALL \
    --entrypoint wget "$traefik_image" -q -T 3 -O /dev/null "http://$iso_ip:8080/"
}
check "a container on edge-example reaches it (control for the next check)" probe edge-example
check_not "containers on edge cannot reach it" probe edge
# Read from Traefik's own routing table: the interface holding the default
# route must be the one carrying Traefik's edge address. (Docker does not
# report an automatically assigned gateway in `network inspect` on every
# version, so the gateway address itself is no reliable reference.)
default_route=$("${ingress[@]}" exec -T traefik ip route | grep '^default' || true)
route_dev=$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' <<< "$default_route")
route_dev_addrs=$("${ingress[@]}" exec -T traefik ip addr show dev "${route_dev:-none}" 2>&1 || true)
check "Traefik's default route, and so its published ports, stays on edge (${default_route% })" \
  grep -q 'inet 172\.30\.255\.2/' <<< "$route_dev_addrs"
docker rm -f ci-isolated >/dev/null

log "mTLS-only endpoint (MTLS_CLIENT_CAS, traefik/dynamic/mtls.yaml)"
docker run -d --name ci-mtls --network edge \
  --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
  --label traefik.enable=true \
  --label "traefik.http.routers.ci-mtls.rule=Host(\`$mtls_host\`)" \
  --label traefik.http.routers.ci-mtls.tls.options=mtls-ci-test@file \
  --label traefik.http.services.ci-mtls.loadbalancer.server.port=8080 \
  "$whoami_image" --port 8080 >/dev/null
cert_status() { with_cert "$1" -o /dev/null -w '%{http_code}' "${@:2}" || true; }
for _ in $(seq 1 30); do
  [ "$(cert_status worker "https://$mtls_host/")" = 200 ] && break
  sleep 2
done
check "a certificate from the endpoint's CA is accepted" test "$(cert_status worker "https://$mtls_host/")" = 200
# Each refusal must be the server's, for the right reason: the TLS alert it sends.
alert_for() { # alert_for <alert> <curl args...>: the handshake ends with that alert
  local want=$1 out; shift
  out=$(c -o /dev/null "$@" 2>&1 || true)
  grep -q "alert $want" <<< "$out"
}
check "no client certificate: refused (alert certificate required)" \
  alert_for "certificate required" "https://$mtls_host/"
check "a certificate from another CA: refused (alert unknown ca)" \
  alert_for "unknown ca" --cert "$pki/rogue.pem" --key "$pki/rogue.key" "https://$mtls_host/"
check "right CA but no clientAuth usage: refused (alert bad certificate)" \
  alert_for "bad certificate" --cert "$pki/server-only.pem" --key "$pki/server-only.key" "https://$mtls_host/"
check "TLS 1.2, even with a valid certificate: refused (alert protocol version)" \
  alert_for "protocol version" --tls-max 1.2 --cert "$pki/worker.pem" --key "$pki/worker.key" "https://$mtls_host/"
check "a session opened for another host cannot reach it (421: no domain fronting)" \
  test "$(status -H "Host: $mtls_host" "https://$host/")" = 421
check "CrowdSec still applies behind the certificate (/.env blocked)" \
  test "$(cert_status worker "https://$mtls_host/.env")" = 403
check_not "clients cannot forge the client-certificate headers" grep -qi forged <<< \
  "$(with_cert worker "https://$mtls_host/" -H 'X-Forwarded-Tls-Client-Cert: forged' -H 'X-Forwarded-Tls-Client-Cert-Info: forged')"
check "other hosts still need no client certificate" test "$(status "https://$host/")" = 200
docker rm -f ci-mtls >/dev/null

log "container hardening"
for svc in traefik crowdsec socket-proxy-traefik socket-proxy-crowdsec; do
  id=$("${ingress[@]}" ps -q "$svc")
  inspect=$(docker inspect "$id")
  check "$svc: read-only root filesystem" jq -e '.[0].HostConfig.ReadonlyRootfs == true' <<< "$inspect"
  check "$svc: all capabilities dropped, none added" \
    jq -e '(.[0].HostConfig.CapDrop | index("ALL")) and ((.[0].HostConfig.CapAdd // []) | length == 0)' <<< "$inspect"
  check "$svc: no-new-privileges" jq -e '.[0].HostConfig.SecurityOpt | index("no-new-privileges:true")' <<< "$inspect"
  check "$svc: rotated logs (local driver, max-size set)" \
    jq -e '.[0].HostConfig.LogConfig.Type == "local" and (.[0].HostConfig.LogConfig.Config["max-size"] // "") != ""' <<< "$inspect"
  check "$svc: memory limit" jq -e '.[0].HostConfig.Memory > 0' <<< "$inspect"
done
check "traefik runs as uid 65532" test "$("${ingress[@]}" exec -T traefik id -u)" = 65532
check "socket proxies run as nobody" test "$(docker inspect -f '{{.Config.User}}' "$("${ingress[@]}" ps -q socket-proxy-traefik)" | cut -d: -f1)" = 65534

log "edge network"
edge=$(docker network inspect edge)
check "Traefik holds its fixed IPv4 address on edge" \
  jq -e '[.[0].Containers[] | select(.Name | test("ingress-traefik")) | .IPv4Address] == ["172.30.255.2/24"]' <<< "$edge"
if [ "${SKIP_IPV6:-0}" != 1 ]; then
  check "edge network has IPv6 enabled" jq -e '.[0].EnableIPv6 == true' <<< "$edge"
  check "Traefik holds its fixed IPv6 address on edge" \
    jq -e '[.[0].Containers[] | select(.Name | test("ingress-traefik")) | .IPv6Address] == ["fd27:5cba:a08c:1::2/64"]' <<< "$edge"
fi

echo
if [ "$failures" -ne 0 ]; then
  printf '\033[31m%d check(s) failed\033[0m\n' "$failures"
  exit 1
fi
printf '\033[32mall checks passed\033[0m\n'
