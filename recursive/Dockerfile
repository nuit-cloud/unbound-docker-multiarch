# The 1.24.2 image from this repository with three changes, so it resolves recursively the way Unbound behind a
# Pi-hole does and answers the platform's own service names:
#   1. no forward-zone — recursion from the root servers instead of forwarding to Cloudflare over TLS;
#   2. use-caps-for-id: no — the base image turns 0x20 case randomisation on, and a number of authoritative servers
#      (bbc.co.uk, reddit.com, stripe.com, ubuntu.com … in testing) answer such queries in a way Unbound then rejects, so
#      without forwarding ~a third of first lookups ended in SERVFAIL. Pi-hole's own Unbound recipe turns it off.
#   3. private-domain: "services.nuitcloud.com" — the base strips private addresses (10/8, 172.16/12, 192.168/16,
#      169.254/16) from public answers as DNS rebinding protection, but the platform publishes its own service names
#      under services.nuitcloud.com (a tenant's database, e.g. <id>.postgres.services.nuitcloud.com) in public DNS with
#      tenant-VLAN addresses, so without this they came back NOERROR with no answer and tenants' apps could not reach
#      their databases. Only that domain is exempt; rebinding protection stays on for every other domain.
# Everything else (access control: loopback and private ranges only, DNSSEC validation, hardening) is the base image.
#
# The base is pinned by digest so this image is reproducible; move it deliberately when a new base is published.
ARG BASE=ghcr.io/nuit-cloud/unbound-docker-multiarch@sha256:f7ba44c3321db02accb8909b2911ee5b4682877ea3229caee114f3b6acc32936
FROM ${BASE}
COPY forward-records.conf /opt/unbound/etc/unbound/forward-records.conf
# unbound.sh writes unbound.conf on first start, from a heredoc that carries this line; change it there and fail the
# build if the line is not found (a future base that renames it must not silently skip this).
RUN sed -i 's/use-caps-for-id: yes/use-caps-for-id: no/' /unbound.sh && grep -q 'use-caps-for-id: no' /unbound.sh
# Same for the private-address block: add the exemption right after its last active line, and fail the build if that
# line is not found.
RUN sed -i '/^    private-address: 169\.254\.0\.0\/16$/a\    private-domain: "services.nuitcloud.com"' /unbound.sh \
    && grep -q '^    private-domain: "services.nuitcloud.com"$' /unbound.sh
