#!/usr/bin/env bash
# Smoke + isolation tests for compute_box: SSH, hardening, stacks, optional GPU.
# Usage: tests/smoke.sh                 (CPU only)
#        GPU_DEVICES=0 tests/smoke.sh   (also tests the GPU via compose.gpu.yaml)
#        GPU_DEVICES=0 HEADLESS_X=1 tests/smoke.sh   (also tests the headless X server;
#                                        add XORG_CONNECTOR=none if the host drives a display on GPU 0)
#        FIREWALL=1 tests/smoke.sh      (also checks host blocked, LAN reachable; needs
#                                        `sudo host/egress-firewall.sh apply` first)
# Builds the image, starts a throwaway box, tears it down.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
PROJECT="compute_box_test_$$"
PORT="${SSH_PORT:-22222}"
FAILED=0
# --env-file /dev/null: ignore an operator .env in the project folder; settings come only from here.
COMPOSE=(docker compose --progress quiet --env-file /dev/null -p "$PROJECT" -f "$ROOT/compose.yaml")
[ -z "${GPU_DEVICES:-}" ] || COMPOSE+=(-f "$ROOT/compose.gpu.yaml")

HOST_LISTENER_PID=""
cleanup() {
    [ -z "$HOST_LISTENER_PID" ] || kill "$HOST_LISTENER_PID" 2>/dev/null || true
    "${COMPOSE[@]}" down -v >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILED=1; }

mkdir -p "$WORK/keys"
ssh-keygen -q -t ed25519 -N '' -f "$WORK/id_test"
cp "$WORK/id_test.pub" "$WORK/keys/test.pub"
ssh-keygen -q -t ed25519 -N '' -f "$WORK/id_other"   # not authorized

export KEYS_DIR="$WORK/keys" SSH_PORT="$PORT" BRIDGE_NAME="cbox-t$$"
"${COMPOSE[@]}" up -d --build --quiet-pull >/dev/null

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
box 'grep -q "^# compute_box: notes for agents" ~/README.md && test -d ~/work' && pass "agent README + ~/work" || fail "agent README + ~/work"

# --- isolation ---
[ "$(box 'ls /proc | grep -c "^[0-9]"')" -lt 50 ] && pass "own PID namespace" || fail "own PID namespace"

# --- network ---
box 'getent hosts pypi.org' >/dev/null && pass "DNS resolves" || fail "DNS resolves"
box 'curl -fsS -o /dev/null --max-time 10 https://pypi.org/simple/six/' && pass "internet reachable" || fail "internet reachable"

# Exit code 124 = connect timed out = silently dropped by the firewall.
is_blocked() {
    local rc=0
    box "timeout 3 bash -c 'exec 3<>/dev/tcp/$1/$2'" 2>/dev/null || rc=$?
    [ "$rc" -eq 124 ]
}
# Reachable = at least one of the given ports answers or refuses (not silently dropped).
is_reachable() {
    local ip="$1" port; shift
    for port in "$@"; do
        is_blocked "$ip" "$port" || return 0
    done
    return 1
}
if [ "${FIREWALL:-0}" = 1 ]; then
    # A known-open port on the host, so "blocked" can't come from an unrelated host firewall.
    HOST_PORT=$((PORT + 2))
    python3 -m http.server --bind 0.0.0.0 "$HOST_PORT" >/dev/null 2>&1 &
    HOST_LISTENER_PID=$!
    sleep 0.5
    timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$HOST_PORT" || fail "host test listener on :$HOST_PORT"
    BOX_GW="$(docker network inspect "${PROJECT}_compute_box_net" -f '{{(index .IPAM.Config 0).Gateway}}')"
    HOST_IP="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}')"
    LAN_GW="$(ip -4 route show default | awk '{print $3; exit}')"
    is_blocked "$BOX_GW" "$HOST_PORT" && pass "host via bridge gateway ($BOX_GW) blocked" || fail "host via bridge gateway ($BOX_GW) blocked"
    is_blocked "$HOST_IP" "$HOST_PORT" && pass "host LAN IP ($HOST_IP) blocked" || fail "host LAN IP ($HOST_IP) blocked"
    is_blocked 172.17.0.1 "$HOST_PORT" && pass "host via docker0 (172.17.0.1) blocked" || fail "host via docker0 (172.17.0.1) blocked"
    is_reachable "$LAN_GW" 53 80 443 22 && pass "LAN gateway ($LAN_GW) reachable" || fail "LAN gateway ($LAN_GW) reachable"
    is_blocked 10.255.255.1 80 && pass "private range (10.255.255.1) blocked" || fail "private range (10.255.255.1) blocked"
else
    echo "SKIP  firewall checks (apply host/egress-firewall.sh, then run with FIREWALL=1)"
fi

# --- tunnels ---
LPORT=$((PORT + 1))
ssh "${SSH_OPTS[@]}" -i "$WORK/id_test" -f -N -L "$LPORT:127.0.0.1:2222" agent@127.0.0.1
sleep 0.5
timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$LPORT; head -c 7 <&3" | grep -q '^SSH-2.0' \
    && pass "local TCP forwarding" || fail "local TCP forwarding"
pkill -f -- "-L $LPORT:127.0.0.1:2222" || true

# --- stacks (as seen by an SSH session) ---
for tool in gcc g++ clang cmake make git python3 uv node npm rustc cargo nvcc ollama; do
    box "command -v $tool" >/dev/null && pass "tool: $tool" || fail "tool: $tool"
done
box 'set -e; cd /tmp; printf "#include <stdio.h>\nint main(){puts(\"ok\");}" > t.c; gcc -o t t.c; ./t' | grep -qx ok \
    && pass "C compile+run" || fail "C compile+run"
box 'set -e; cd ~; uv venv -q /tmp/venv; uv pip install -q -p /tmp/venv six; /tmp/venv/bin/python -c "import six"' \
    && pass "uv venv + package install" || fail "uv venv + package install"
box 'set -e; npm install -g --silent is-number >/dev/null; test -d ~/.npm-global/lib/node_modules/is-number' \
    && pass "npm -g installs to home" || fail "npm -g installs to home"
box 'set -e; cd /tmp; rm -rf hello; cargo new -q hello; cd hello; cargo run -q' | grep -qx 'Hello, world!' \
    && pass "cargo build+run" || fail "cargo build+run"

# --- services ---
box 'curl -fsS --max-time 5 http://127.0.0.1:11434/api/version' | grep -q '"version"' \
    && pass "ollama API on 127.0.0.1:11434" || fail "ollama API on 127.0.0.1:11434"
box 'ollama list' >/dev/null && pass "ollama CLI talks to server" || fail "ollama CLI talks to server"

# --- GPU ---
if [ -n "${GPU_DEVICES:-}" ]; then
    box 'nvidia-smi -L' | grep -q '^GPU 0:' && pass "nvidia-smi sees GPU" || fail "nvidia-smi sees GPU"
    box 'set -e; cd /tmp
        printf "__global__ void k(int*x){x[threadIdx.x]=threadIdx.x*2;}\nint main(){int*d,h[4];cudaMalloc(&d,16);k<<<1,4>>>(d);cudaMemcpy(h,d,16,cudaMemcpyDeviceToHost);return !(h[3]==6);}\n" > v.cu
        nvcc -o v v.cu; ./v' && pass "CUDA kernel compile+run" || fail "CUDA kernel compile+run"
    if [ "${HEADLESS_X:-0}" = 1 ]; then
        for _ in $(seq 1 20); do box 'DISPLAY=:0 xdpyinfo' >/dev/null 2>&1 && break; sleep 0.5; done
        box 'DISPLAY=:0 xdpyinfo' | grep -q 'dimensions:' && pass "headless X on :0" || fail "headless X on :0"
        box 'DISPLAY=:0 glxinfo -B' | grep -q 'OpenGL vendor string: NVIDIA' \
            && pass "X renders on NVIDIA (GLX)" || fail "X renders on NVIDIA (GLX)"
    else
        box 'test -e /tmp/.X11-unix/X0' && fail "no X without opt-in" || pass "no X without opt-in"
    fi
else
    box 'command -v nvidia-smi' >/dev/null && fail "no GPU without opt-in" || pass "no GPU without opt-in"
fi

exit "$FAILED"
