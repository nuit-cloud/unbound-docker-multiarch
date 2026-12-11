#!/bin/bash
# Start wrapper for the recursive image: renders the stub zones in UNBOUND_STUB_ZONES into
# /opt/unbound/etc/unbound/stub-zones.conf at every start, then runs the base image's own start, /unbound.sh.
# The main config includes that file (the Dockerfile adds the include to unbound.sh's config).
#
#   UNBOUND_STUB_ZONES="zone=addr[,addr...][;zone=addr[,addr...]...]"
#   e.g. UNBOUND_STUB_ZONES="ops.nuitcloud.com=10.20.0.3,10.20.0.35"
#
# An address is IPv4 or IPv6, with an optional @port (2001:db8::53@5353). For each zone it writes
#   - a stub-zone: the servers are authoritative-only (recursion denied), so Unbound must do the recursion itself
#     (a forward-zone would send them recursive queries); stub-prime: no, so the listed addresses are used as given;
#     stub-first: no, so a failure is a SERVFAIL rather than a lookup of the same name in public DNS;
#   - private-domain: the base strips 10/8 and the other private ranges from answers (private-address), which would
#     otherwise leave the zone's names with no address;
#   - domain-insecure: no DNSSEC chain of trust is required into the zone, so a public DS for it (or its parent being
#     signed) cannot make its answers bogus.
# Invalid zones and addresses are skipped with a log line, never fatal; an empty or absent variable renders a file with
# no zones, which leaves the image exactly as it is without the setting.
#
#   stub-zones.sh            render the file, then exec /unbound.sh
#   stub-zones.sh --render   print what would be rendered to stdout and exit (log lines go to stderr); for the tests

set -u

conf=/opt/unbound/etc/unbound/stub-zones.conf
main_conf=/opt/unbound/etc/unbound/unbound.conf

log() { echo "stub-zones: $*" >&2; }

trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# A domain name of letters, digits, hyphens and underscores, labels of 1-63 characters, at most 253 characters.
# Prints it lower-cased without a trailing dot.
zone_name() {
    local z=${1%.}
    z=$(printf '%s' "$z" | tr '[:upper:]' '[:lower:]')
    [ -n "$z" ] && [ ${#z} -le 253 ] || return 1
    [[ $z =~ ^([a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?\.)*[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?$ ]] || return 1
    printf '%s' "$z"
}

# An IPv4 or IPv6 address as inet_pton(3) parses it (as Unbound itself does), with an optional @port of 1-65535.
# Prints it as written, the port without leading zeros.
stub_addr() {
    local a=$1 ip port=""
    ip=$a
    if [[ $a == *@* ]]; then
        ip=${a%@*}
        port=${a##*@}
        [[ $port =~ ^[0-9]{1,5}$ ]] && [ $((10#$port)) -ge 1 ] && [ $((10#$port)) -le 65535 ] || return 1
        port=$((10#$port))
    fi
    [[ $ip =~ ^[0-9A-Fa-f.:]+$ ]] || return 1
    perl -MSocket=inet_pton,AF_INET,AF_INET6 \
        -e 'exit(defined(inet_pton($ARGV[0] =~ /:/ ? AF_INET6 : AF_INET, $ARGV[0])) ? 0 : 1)' "$ip" || return 1
    printf '%s' "$ip${port:+@$port}"
}

render() {
    local spec=${UNBOUND_STUB_ZONES:-} entry raw_zone raw_addrs zone addr a seen_zones=" " seen_addrs
    local -a zones=() addrs=() entries=() parts=()
    local stubs=""

    spec=${spec//$'\n'/;}
    echo "# Rendered by /stub-zones.sh from UNBOUND_STUB_ZONES at container start; changes here are overwritten."

    IFS=';' read -r -a entries <<< "$spec"
    for entry in "${entries[@]}"; do
        entry=$(trim "$entry")
        [ -n "$entry" ] || continue
        if [[ $entry != *=* ]]; then
            log "skipped \"$entry\": not zone=address[,address...]"
            continue
        fi
        raw_zone=$(trim "${entry%%=*}")
        raw_addrs=${entry#*=}
        if [ -z "${raw_zone%.}" ]; then
            log "skipped zone \"$raw_zone\": the root zone is not allowed"
            continue
        fi
        if ! zone=$(zone_name "$raw_zone"); then
            log "skipped zone \"$raw_zone\": not a valid domain name"
            continue
        fi
        if [[ $seen_zones == *" $zone "* ]]; then
            log "skipped zone \"$zone\": given more than once; the first is used"
            continue
        fi
        addrs=()
        seen_addrs=" "
        IFS=',' read -r -a parts <<< "$raw_addrs"
        for a in "${parts[@]}"; do
            a=$(trim "$a")
            [ -n "$a" ] || continue
            if ! addr=$(stub_addr "$a"); then
                log "skipped address \"$a\" of zone \"$zone\": not an IPv4 or IPv6 address with an optional @port"
                continue
            fi
            [[ $seen_addrs == *" $addr "* ]] && continue
            seen_addrs+="$addr "
            addrs+=("$addr")
        done
        if [ ${#addrs[@]} -eq 0 ]; then
            log "skipped zone \"$zone\": no valid address"
            continue
        fi
        seen_zones+="$zone "
        zones+=("$zone")
        stubs+=$'\n'"stub-zone:"$'\n'"    name: \"$zone\""$'\n'
        for addr in "${addrs[@]}"; do
            stubs+="    stub-addr: $addr"$'\n'
        done
        stubs+="    stub-prime: no"$'\n'"    stub-first: no"$'\n'
        log "stub zone \"$zone\" -> ${addrs[*]}"
    done

    [ ${#zones[@]} -gt 0 ] || return 0
    echo "server:"
    for zone in "${zones[@]}"; do
        echo "    private-domain: \"$zone\""
        echo "    domain-insecure: \"$zone\""
    done
    printf '%s' "$stubs"
}

if [ "${1:-}" = "--render" ]; then
    render
    exit 0
fi

if [ -z "${UNBOUND_STUB_ZONES:-}" ]; then
    log "UNBOUND_STUB_ZONES is not set; no stub zones"
fi
if ! { render > "$conf.tmp" && mv -f "$conf.tmp" "$conf"; }; then
    rm -f "$conf.tmp" 2>/dev/null
    log "could not write $conf; starting without the stub zones"
fi
if [ -n "${UNBOUND_STUB_ZONES:-}" ] && [ -f "$main_conf" ] && ! grep -q "include: *$conf" "$main_conf"; then
    log "warning: $main_conf does not include $conf, so the stub zones have no effect"
fi

exec /unbound.sh "$@"
