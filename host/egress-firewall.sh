#!/usr/bin/env bash
# Host-side egress firewall for compute_box (run as root on the host).
#
# Traffic from any bridge named "cbox*" (set in compose.yaml) may reach the internet only:
#   - new connections to private, loopback, link-local, CGNAT, multicast and reserved IPv4 ranges are dropped
#   - new connections to every IPv4 subnet the host is directly connected to are dropped
#     (the LAN may use public addresses), plus any extra CIDRs given to "apply"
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

# Prints the host's directly connected IPv4 subnets, excluding the boxes' own bridges.
connected_subnets() {
    ip -o -4 route show scope link \
        | awk -v glob="^${BRIDGE_GLOB%\*}" '{ for (i = 1; i < NF; i++) if ($i == "dev" && $(i + 1) !~ glob) print $1 }' \
        | sort -u
}

# $1: comma-separated extra elements for the blocked set (may be empty).
ruleset() {
    local local_nets="$1"
    cat <<NFT
table inet ${TABLE} {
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

    # Box -> other networks (LAN, other containers, private ranges). Runs before Docker's chains.
    chain forward {
        type filter hook forward priority filter - 10; policy accept;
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
    local nets
    nets="$(connected_subnets) $*"
    nets="$(echo $nets | tr ' ' ',')"
    log "blocking connected/extra subnets: ${nets:-none}"
    # Delete + create in one atomic transaction (idempotent).
    if table_exists; then
        { echo "delete table inet ${TABLE}"; ruleset "$nets"; } | nft -f -
    else
        ruleset "$nets" | nft -f -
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
