# The 1.24.2 image from this repository with five changes, so it resolves recursively the way Unbound behind a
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
#   4. incoming-num-tcp: 150 — the base allows 10 incoming TCP connections per thread, and the platform runs this image
#      on one vCPU, so one thread: 10 connections shared by every Pi-hole forwarding to it over TCP. Past that Unbound
#      refused them and the Pi-holes logged floods of "TCP connection failed while receiving payload length from
#      upstream" (nuit-cloud/nuit-cloud#226). 150 adds ~140 file descriptors to the ~8,200 the base already needs per
#      thread (outgoing-range: 8192), which Unbound raises its own limit to cover, and ~65 KB of buffer each. The
#      idle timeout (tcp-idle-timeout, 30 s) is left as it is.
#   5. stub zones from UNBOUND_STUB_ZONES (nuit-cloud/nuit-cloud#245) — the start is /stub-zones.sh, which renders
#      stub-zones.conf from the variable at every start and then runs /unbound.sh, and the generated unbound.conf
#      includes that file. "zone=addr[,addr...][;zone=...]", e.g. "ops.nuitcloud.com=10.20.0.3,10.20.0.35", gives each
#      zone a stub-zone (its servers are authoritative-only, so Unbound recurses itself) with private-domain and
#      domain-insecure; see stub-zones.sh. Without the variable the file has no zones and the image behaves as before.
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
# Same for the incoming TCP connections, and fail the build if the line is not found.
RUN sed -i 's/^    incoming-num-tcp: 10$/    incoming-num-tcp: 150/' /unbound.sh && grep -q '^    incoming-num-tcp: 150$' /unbound.sh
# Stub zones: the wrapper, the file it renders (shipped empty so the include always resolves), and the include, right
# after forward-records.conf's at the end of the server clause, so only remote-control: follows it. Fail the build if
# the include line is not added.
COPY --chmod=0755 stub-zones.sh /stub-zones.sh
COPY stub-zones.conf /opt/unbound/etc/unbound/stub-zones.conf
RUN sed -i '\#^    include: /opt/unbound/etc/unbound/forward-records.conf$#a\    include: /opt/unbound/etc/unbound/stub-zones.conf' /unbound.sh \
    && grep -q '^    include: /opt/unbound/etc/unbound/stub-zones.conf$' /unbound.sh
CMD ["/stub-zones.sh"]
