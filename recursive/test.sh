#!/bin/bash
# Tests for the recursive image's stub zones (stub-zones.sh, nuit-cloud/nuit-cloud#245). Needs Docker and dig.
#
#   recursive/test.sh [image]
#
# Without an image it builds ./recursive as unbound-recursive:test first. Runs in CI before the image is pushed
# (.github/workflows/recursive-image.yml). It creates its own containers and network and removes them on exit.
#   1. render cases: one zone, several zones, invalid entries skipped (and logged), empty and absent variable;
#   2. unbound-checkconf on the config the image's real start writes, with stub zones in it;
#   3. end to end: a second container of this image serving a small zone from local-data as an authoritative server
#      would, and this image with UNBOUND_STUB_ZONES pointing at it; dig through it must return the zone's 10.x address.

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
image=${1:-}
if [ -z "$image" ]; then
    image=unbound-recursive:test
    docker build -q -t "$image" "$here" >/dev/null
fi
command -v dig >/dev/null || { echo "dig is required" >&2; exit 1; }

run_id="stubtest-$$"
net="$run_id-net"
target="$run_id-target"
stub="$run_id-stub"
cleanup() {
    docker rm -f "$target" "$stub" >/dev/null 2>&1 || true
    docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

failures=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; failures=$((failures + 1)); }

header="# Rendered by /stub-zones.sh from UNBOUND_STUB_ZONES at container start; changes here are overwritten."

# render NAME EXPECTED_STDOUT [VALUE] — renders VALUE (no VALUE: the variable is absent) and compares stdout exactly.
# The log lines go to $log for the caller to check.
log=$(mktemp)
render() {
    local name=$1 expected=$2 out
    if [ $# -ge 3 ]; then
        out=$(docker run --rm -e "UNBOUND_STUB_ZONES=$3" "$image" /stub-zones.sh --render 2>"$log")
    else
        out=$(docker run --rm "$image" /stub-zones.sh --render 2>"$log")
    fi
    if [ "$out" = "$expected" ]; then
        pass "render: $name"
    else
        fail "render: $name"
        diff <(echo "$expected") <(echo "$out") >&2 || true
    fi
}
logged() {
    if grep -qF -- "$2" "$log"; then pass "log: $1"; else fail "log: $1 (no \"$2\" in: $(cat "$log"))"; fi
}

echo "# 1. render"

render "one zone, two addresses" "$header
server:
    private-domain: \"ops.nuitcloud.com\"
    domain-insecure: \"ops.nuitcloud.com\"

stub-zone:
    name: \"ops.nuitcloud.com\"
    stub-addr: 10.20.0.3
    stub-addr: 10.20.0.35
    stub-prime: no
    stub-first: no" "ops.nuitcloud.com=10.20.0.3,10.20.0.35"

render "several zones, IPv6, ports, spaces, case and trailing dot" "$header
server:
    private-domain: \"ops.nuitcloud.com\"
    domain-insecure: \"ops.nuitcloud.com\"
    private-domain: \"internal.example.test\"
    domain-insecure: \"internal.example.test\"

stub-zone:
    name: \"ops.nuitcloud.com\"
    stub-addr: 10.20.0.3
    stub-prime: no
    stub-first: no

stub-zone:
    name: \"internal.example.test\"
    stub-addr: 2001:db8::53
    stub-addr: 10.0.0.1@5353
    stub-addr: fd00::1@53
    stub-prime: no
    stub-first: no" " ops.nuitcloud.com=10.20.0.3 ; Internal.Example.TEST.= 2001:db8::53 , 10.0.0.1@5353,fd00::1@053;"

render "invalid entries skipped, valid ones kept" "$header
server:
    private-domain: \"good.test\"
    domain-insecure: \"good.test\"

stub-zone:
    name: \"good.test\"
    stub-addr: 10.0.0.6
    stub-prime: no
    stub-first: no" \
    "noequals;.=10.0.0.1;bad..zone=10.0.0.2;-bad.test=10.0.0.2;bad\"quote.test=10.0.0.2;noaddr.test=;allbad.test=999.1.1.1,10.0.0.1#tls.name,fe80::1%eth0,host.example;good.test=010.0.0.5,10.0.0.5@0,10.0.0.5@70000,10.0.0.6,10.0.0.6;GOOD.test=10.0.0.7"
logged "entry without =" 'skipped "noequals": not zone=address'
logged "root zone" 'skipped zone ".": the root zone is not allowed'
logged "empty label" 'skipped zone "bad..zone": not a valid domain name'
logged "leading hyphen" 'skipped zone "-bad.test": not a valid domain name'
logged "quote in name" 'skipped zone "bad"quote.test": not a valid domain name'
logged "zone with no addresses" 'skipped zone "noaddr.test": no valid address'
logged "octet over 255" 'skipped address "999.1.1.1" of zone "allbad.test"'
logged "TLS name" 'skipped address "10.0.0.1#tls.name" of zone "allbad.test"'
logged "IPv6 scope" 'skipped address "fe80::1%eth0" of zone "allbad.test"'
logged "host name" 'skipped address "host.example" of zone "allbad.test"'
logged "zone whose addresses are all invalid" 'skipped zone "allbad.test": no valid address'
logged "leading zero octet" 'skipped address "010.0.0.5" of zone "good.test"'
logged "port 0" 'skipped address "10.0.0.5@0" of zone "good.test"'
logged "port over 65535" 'skipped address "10.0.0.5@70000" of zone "good.test"'
logged "duplicate zone" 'skipped zone "good.test": given more than once'

render "empty variable" "$header" ""
render "absent variable" "$header"

echo "# 2. unbound-checkconf"

# The image's real start (stub-zones.sh, then unbound.sh writing unbound.conf), with unbound-checkconf in place of
# unbound at the very end; -o reads options back from the parsed config, so it also proves the include is read.
checkconf_zones="ops.nuitcloud.com=10.20.0.3,10.20.0.35;internal.example.test=2001:db8::53,10.0.0.1@5353"
if out=$(docker run --rm -e "UNBOUND_STUB_ZONES=$checkconf_zones" --entrypoint bash "$image" -c '
        set -e
        c=/opt/unbound/etc/unbound/unbound.conf
        sed -i "s#^exec /opt/unbound/sbin/unbound -d .*#/opt/unbound/sbin/unbound-checkconf $c \\&\\& /opt/unbound/sbin/unbound-checkconf -o private-domain $c \\&\\& /opt/unbound/sbin/unbound-checkconf -o domain-insecure $c#" /unbound.sh
        grep -q "^/opt/unbound/sbin/unbound-checkconf" /unbound.sh
        /stub-zones.sh' 2>&1); then
    if grep -q "no errors in /opt/unbound/etc/unbound/unbound.conf" <<<"$out"; then pass "checkconf: no errors"; else fail "checkconf: $out"; fi
    # private-domain keeps the base's services.nuitcloud.com and adds both zones; domain-insecure has only the zones.
    for want in services.nuitcloud.com ops.nuitcloud.com internal.example.test; do
        if grep -q "^$want\.\?$" <<<"$out"; then pass "checkconf: $want read back"; else fail "checkconf: $want not read back: $out"; fi
    done
else
    fail "checkconf failed: $out"
fi

echo "# 3. end to end"

docker network create "$net" >/dev/null
# The stub's target: this image again, serving ops.nuitcloud.com from local-data. A static local zone answers its own
# names with the data given and NXDOMAIN for the rest, as an authoritative server would, without recursion. The zone is
# the real one so the check is the production case: probe.ops.nuitcloud.com is not in public DNS, so 10.20.0.99 can
# only come through the stub; it also needs private-domain (10/8 is a private-address) and domain-insecure (no DNSSEC
# chain into the zone). A zone under test. or another of Unbound's default local zones would not do: the stub
# resolver answers those itself.
docker run -d --name "$target" --network "$net" --entrypoint bash "$image" -c '
    cat > /opt/unbound/etc/unbound/a-records.conf <<EOF
local-zone: "ops.nuitcloud.com." static
local-data: "ops.nuitcloud.com. 300 IN SOA ns.ops.nuitcloud.com. hostmaster.ops.nuitcloud.com. 1 3600 600 86400 300"
local-data: "ops.nuitcloud.com. 300 IN NS ns.ops.nuitcloud.com."
local-data: "ns.ops.nuitcloud.com. 300 IN A 10.20.0.3"
local-data: "probe.ops.nuitcloud.com. 300 IN A 10.20.0.99"
EOF
    exec /unbound.sh' >/dev/null
target_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$target")
docker run -d --name "$stub" --network "$net" -e "UNBOUND_STUB_ZONES=ops.nuitcloud.com=$target_ip" \
    -p 127.0.0.1::53/udp -p 127.0.0.1::53/tcp "$image" >/dev/null
port=$(docker port "$stub" 53/udp | head -1 | sed 's/.*://')
tcp_port=$(docker port "$stub" 53/tcp | head -1 | sed 's/.*://')

answer=""
for _ in $(seq 1 60); do
    answer=$(dig @127.0.0.1 -p "$port" +time=2 +tries=1 +short probe.ops.nuitcloud.com A 2>/dev/null || true)
    [ -n "$answer" ] && [[ $answer != *";;"* ]] && break
    sleep 1
done
if [ "$answer" = "10.20.0.99" ]; then
    pass "dig probe.ops.nuitcloud.com through the stub resolver: $answer"
else
    fail "dig probe.ops.nuitcloud.com through the stub resolver: \"$answer\" (want 10.20.0.99)"
    docker logs "$stub" >&2 || true
fi
answer=$(dig @127.0.0.1 -p "$tcp_port" +time=2 +tries=1 +tcp +short probe.ops.nuitcloud.com A 2>/dev/null || true)
if [ "$answer" = "10.20.0.99" ]; then pass "same over TCP"; else fail "same over TCP: \"$answer\""; fi
status=$(dig @127.0.0.1 -p "$port" +time=2 +tries=1 missing.ops.nuitcloud.com A 2>/dev/null | sed -n 's/.*status: \([A-Z]*\).*/\1/p')
if [ "$status" = "NXDOMAIN" ]; then pass "a name not in the zone is NXDOMAIN from the stub"; else fail "missing name: status \"$status\""; fi
if docker logs "$stub" 2>&1 | grep -qF "stub zone \"ops.nuitcloud.com\" -> $target_ip"; then
    pass "the start logged the stub zone"
else
    fail "the start did not log the stub zone: $(docker logs "$stub" 2>&1)"
fi
if out=$(docker exec "$stub" unbound-checkconf /opt/unbound/etc/unbound/unbound.conf 2>&1); then
    pass "checkconf in the running container"
else
    fail "checkconf in the running container: $out"
fi

rm -f "$log"
if [ "$failures" -gt 0 ]; then
    echo "$failures failed" >&2
    exit 1
fi
echo "all passed"
