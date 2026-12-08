#!/usr/bin/env bash
# Smoke + isolation tests for compute_box (milestone 1: SSH, non-root, hardening).
# Usage: tests/smoke.sh   (builds the image, starts a throwaway box, tears it down)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
PROJECT="compute_box_test_$$"
PORT="${SSH_PORT:-22222}"
FAILED=0

cleanup() {
    docker compose -p "$PROJECT" -f "$ROOT/compose.yaml" down -v >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILED=1; }

mkdir -p "$WORK/keys"
ssh-keygen -q -t ed25519 -N '' -f "$WORK/id_test"
cp "$WORK/id_test.pub" "$WORK/keys/test.pub"
ssh-keygen -q -t ed25519 -N '' -f "$WORK/id_other"   # not authorized

export KEYS_DIR="$WORK/keys" SSH_PORT="$PORT"
docker compose -p "$PROJECT" -f "$ROOT/compose.yaml" up -d --build --wait --wait-timeout 60 >/dev/null 2>&1 \
    || docker compose -p "$PROJECT" -f "$ROOT/compose.yaml" up -d >/dev/null

SSH_OPTS=(-p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)
box() { ssh "${SSH_OPTS[@]}" -o BatchMode=yes -i "$WORK/id_test" agent@127.0.0.1 "$@"; }

for _ in $(seq 1 20); do box true 2>/dev/null && break; sleep 0.5; done

# --- access ---
[ "$(box whoami)" = agent ] && pass "key login as agent" || fail "key login as agent"
ssh "${SSH_OPTS[@]}" -o BatchMode=yes -i "$WORK/id_other" agent@127.0.0.1 true 2>/dev/null \
    && fail "unauthorized key rejected" || pass "unauthorized key rejected"
ssh "${SSH_OPTS[@]}" -o BatchMode=yes -o PubkeyAuthentication=no -o PreferredAuthentications=password \
    agent@127.0.0.1 true 2>/dev/null && fail "password auth disabled" || pass "password auth disabled"
ssh "${SSH_OPTS[@]}" -o BatchMode=yes -i "$WORK/id_test" root@127.0.0.1 true 2>/dev/null \
    && fail "root login rejected" || pass "root login rejected"

# --- privileges ---
[ "$(box id -u)" != 0 ] && pass "not root" || fail "not root"
[ -z "$(box 'find / -xdev -perm /6000 -type f 2>/dev/null')" ] && pass "no setuid/setgid binaries" || fail "no setuid/setgid binaries"
box 'grep -q "^CapEff:[[:space:]]*0*$" /proc/self/status' && pass "no effective capabilities" || fail "no effective capabilities"
box 'grep -q "^NoNewPrivs:[[:space:]]*1" /proc/self/status' && pass "no_new_privs set" || fail "no_new_privs set"
box 'command -v sudo' >/dev/null && fail "sudo absent" || pass "sudo absent"

# --- filesystem ---
box 'touch /usr/local/x' 2>/dev/null && fail "root fs read-only" || pass "root fs read-only"
box 'touch /etc/compute_box/keys/x.pub' 2>/dev/null && fail "keys folder read-only" || pass "keys folder read-only"
box 'touch ~/x && rm ~/x' && pass "home writable" || fail "home writable"
box 'touch /tmp/x && rm /tmp/x' && pass "/tmp writable" || fail "/tmp writable"

# --- isolation ---
[ "$(box 'ls /proc | grep -c "^[0-9]"')" -lt 50 ] && pass "own PID namespace" || fail "own PID namespace"

# --- tunnels ---
LPORT=$((PORT + 1))
ssh "${SSH_OPTS[@]}" -i "$WORK/id_test" -f -N -L "$LPORT:127.0.0.1:2222" agent@127.0.0.1
sleep 0.5
timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$LPORT; head -c 7 <&3" | grep -q '^SSH-2.0' \
    && pass "local TCP forwarding" || fail "local TCP forwarding"
pkill -f -- "-L $LPORT:127.0.0.1:2222" || true

exit "$FAILED"
