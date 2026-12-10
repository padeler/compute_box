#!/usr/bin/env bash
# Host-side egress firewall for compute_box (run as root on the host).
#
# Traffic from any bridge named "cbox*" (set in compose.yaml) may reach the internet and the host's LAN:
#   - the LAN = the IPv4 subnets directly connected on the host's default-route interface(s);
#     new connections to it are allowed, except to the host itself and to extra CIDRs given to "apply"
#   - new connections to private, loopback, link-local, CGNAT, multicast and reserved IPv4 ranges are dropped
#   - new connections to every other IPv4 subnet the host is directly connected to are dropped
#     (other bridges, VPNs)
#   - all IPv6 forwarding from the box is dropped
#   - new connections from the box to the host itself (any host IP, any port) are dropped
# Replies to inbound connections (SSH from agents, tunnels) are unaffected.
#
# Uses its own nftables table, so it is independent of Docker's firewall backend and restarts.
#
# Connected subnets are read at apply time: re-run "apply" if the host's networks change.
#
# Usage: egress-firewall.sh apply [EXTRA_CIDR...] | remove | status
set -euo pipefail

TABLE="compute_box"
BRIDGE_GLOB="cbox*"

die() { echo "egress-firewall: ERROR: $*" >&2; exit 1; }
log() { echo "egress-firewall: $*" >&2; }

# Prints the host's interfaces that carry a default route (the LAN side).
lan_ifaces() {
    ip -4 route show default \
        | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1) }' \
        | sort -u
}

# Prints the host's directly connected IPv4 subnets as "SUBNET DEV", excluding the boxes' own bridges.
connected_subnets() {
    ip -o -4 route show scope link \
        | awk -v glob="^${BRIDGE_GLOB%\*}" '{ for (i = 1; i < NF; i++) if ($i == "dev" && $(i + 1) !~ glob) print $1, $(i + 1) }' \
        | sort -u
}

# $1: comma-separated LAN subnets (allowed). $2: comma-separated other connected subnets (blocked).
# $3: comma-separated extra CIDRs (blocked, even inside the LAN). Each may be empty.
ruleset() {
    local lan_nets="$1" local_nets="$2" extra_nets="$3"
    cat <<NFT
table inet ${TABLE} {
    set extra_v4 {
        type ipv4_addr
        flags interval
        ${extra_nets:+elements = { ${extra_nets} \}}
        auto-merge
    }

    set lan_v4 {
        type ipv4_addr
        flags interval
        ${lan_nets:+elements = { ${lan_nets} \}}
        auto-merge
    }

    set blocked_v4 {
        type ipv4_addr
        flags interval
        elements = {
            0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
            172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.168.0.0/16, 198.18.0.0/15,
            198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4${local_nets:+,
            ${local_nets}}
        }
        auto-merge
    }

    # Box -> other networks: extra CIDRs dropped, LAN allowed, then other containers and
    # private ranges dropped. Runs before Docker's chains.
    chain forward {
        type filter hook forward priority filter - 10; policy accept;
        iifname "${BRIDGE_GLOB}" ct state new ip daddr @extra_v4 counter drop
        iifname "${BRIDGE_GLOB}" ct state new ip daddr @lan_v4 counter accept
        iifname "${BRIDGE_GLOB}" ct state new ip daddr @blocked_v4 counter drop
        iifname "${BRIDGE_GLOB}" meta nfproto ipv6 counter drop
    }

    # Box -> the host itself (gateway IP, host LAN/public IPs, any service).
    chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "${BRIDGE_GLOB}" ct state new counter drop
        iifname "${BRIDGE_GLOB}" meta nfproto ipv6 counter drop
    }
}
NFT
}

require_root_and_nft() {
    [ "$(id -u)" -eq 0 ] || die "must run as root"
    command -v nft >/dev/null || die "nft (nftables) not found; install the 'nftables' package"
}

table_exists() { nft list table inet "$TABLE" >/dev/null 2>&1; }

apply() {
    command -v ip >/dev/null || die "ip (iproute2) not found"
    local ifaces subnets lan_nets local_nets extra_nets
    ifaces="$(lan_ifaces)"
    [ -n "$ifaces" ] || die "no default route; can't tell which network is the LAN"
    subnets="$(connected_subnets)"
    lan_nets="$(echo "$subnets" | awk -v ifs="$ifaces" 'BEGIN { split(ifs, a, "\n"); for (k in a) lan[a[k]] = 1 } lan[$2] { print $1 }' | paste -sd,)"
    local_nets="$(echo "$subnets" | awk -v ifs="$ifaces" 'BEGIN { split(ifs, a, "\n"); for (k in a) lan[a[k]] = 1 } NF && !lan[$2] { print $1 }' | paste -sd,)"
    extra_nets="$(echo "$@" | tr ' ' ',')"
    log "allowing LAN subnets: ${lan_nets:-none} (on: $(echo $ifaces))"
    log "blocking other connected subnets: ${local_nets:-none}; extra CIDRs: ${extra_nets:-none}"
    # Delete + create in one atomic transaction (idempotent).
    if table_exists; then
        { echo "delete table inet ${TABLE}"; ruleset "$lan_nets" "$local_nets" "$extra_nets"; } | nft -f -
    else
        ruleset "$lan_nets" "$local_nets" "$extra_nets" | nft -f -
    fi
    log "applied table inet ${TABLE} (bridges: ${BRIDGE_GLOB})"
}

remove() {
    if table_exists; then
        nft delete table inet "$TABLE"
        log "removed table inet ${TABLE}"
    else
        log "table inet ${TABLE} not present"
    fi
}

status() {
    table_exists || die "table inet ${TABLE} not present (firewall NOT active)"
    nft list table inet "$TABLE"
}

main() {
    local usage="usage: $0 apply [EXTRA_CIDR...] | remove | status"
    [ $# -ge 1 ] || die "$usage"
    local cmd="$1"; shift
    [ "$cmd" = apply ] || [ $# -eq 0 ] || die "$usage"
    require_root_and_nft
    case "$cmd" in
        apply) apply "$@" ;;
        remove) remove ;;
        status) status ;;
        *) die "unknown command '$cmd'; $usage" ;;
    esac
}

main "$@"
