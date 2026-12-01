#!/bin/sh
# setup-podman.test.sh — hermetic edge-case suite for setup_podman.sh.
#
# Harness choice mirrors logwatch.test.sh: hand-rolled POSIX sh with TAP-ish
# output and zero dependencies. podman, podman-compose, ss, systemctl and
# loginctl are PATH shims that log their arguments; nothing touches a real
# container runtime or the real user systemd instance.
#
# Usage:  sh setup-podman.test.sh
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
SETUP="${SETUP:-$REPO/setup_podman.sh}"

pass=0; fail=0; n=0
ok()  { n=$((n+1)); pass=$((pass+1)); printf 'ok %d - %s\n' "$n" "$1"; }
ng()  { n=$((n+1)); fail=$((fail+1)); printf 'not ok %d - %s\n' "$n" "$1";
        [ "${2:-}" != "" ] && printf '  # %s\n' "$2"; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/setup-podman.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT INT TERM

BIN="$TMP/bin"
mkdir -p "$BIN/pool"
cp "$SETUP" "$BIN/pool/setup_podman.sh"
cp "$REPO/docker-compose.yml" "$BIN/pool/docker-compose.yml"
cp "$REPO/generate-compose.sh" "$BIN/pool/generate-compose.sh"
mkdir -p "$BIN/pool/systemd"
cp -R "$REPO/systemd/user" "$BIN/pool/systemd/user"
mkdir -p "$BIN/pool/state/warp-1"
: > "$BIN/pool/state/warp-1/masque-config.json"

CALLS="$TMP/calls"
: > "$CALLS"
export CALLS
REAL_STAT="$(command -v stat 2>/dev/null || true)"
case "$REAL_STAT" in /*) ;; *) REAL_STAT=/usr/bin/stat ;; esac
export REAL_STAT

cat > "$BIN/podman" <<'EOF'
printf 'podman %s\n' "$*" >> "$CALLS"
case "$1" in
  --version) echo "podman version ${PODMAN_VERSION:-6.2.1}" ;;
  unshare) exit 0 ;;
  ps) [ "${PODMAN_EXISTING:-}" = 1 ] && echo warp-relay-warp-1 ;;
  inspect) [ -n "${PODMAN_PROJECT:-}" ] && printf '%s\n' "$PODMAN_PROJECT" ;;
  volume) case "$*" in
            *"volume ls"*) [ -n "${PODMAN_VOLUMES:-}" ] && printf '%s\n' $PODMAN_VOLUMES ;;
          esac ;;
  info) case "$*" in
          *Security.Rootless*) echo "${PODMAN_ROOTLESS:-true}" ;;
          *NetworkBackend*) echo "${PODMAN_BACKEND:-netavark}" ;;
          *CgroupManager*) echo systemd ;;
          *) echo "" ;;
        esac ;;
  *) exit 0 ;;
esac
EOF
cat > "$BIN/podman-compose" <<'EOF'
printf 'podman-compose in-pod=%s %s\n' "${PODMAN_COMPOSE_IN_POD:-unset}" "$*" >> "$CALLS"
case "$1" in
  --version) echo "podman-compose version 1.6.0"; echo "podman version 6.2.1" ;;
  *) exit 0 ;;
esac
EOF
cat > "$BIN/loginctl" <<'EOF'
printf 'loginctl %s\n' "$*" >> "$CALLS"
echo Linger=no
EOF
cat > "$BIN/systemctl" <<'EOF'
printf 'systemctl %s\n' "$*" >> "$CALLS"
case "$*" in
  *list-unit-files*)
    [ "${UPSTREAM_PODMAN_RESTART:-1}" = 1 ] && echo "podman-restart.service enabled"
    ;;
esac
exit 0
EOF
cat > "$BIN/stat" <<'EOF'
case "$*" in
  *%T*) echo cgroup2fs ;;
  *) exec "$REAL_STAT" "$@" ;;
esac
EOF
cat > "$BIN/id" <<'EOF'
case "$1" in
  -u) echo "${FAKE_UID:-1000}" ;;
  -un) echo tester ;;
  *) echo "uid=1000(tester) gid=1000(tester) groups=1000(tester)"; exit 0 ;;
esac
EOF
cat > "$BIN/newuidmap" <<'EOF'
exit 0
EOF
cat > "$BIN/newgidmap" <<'EOF'
exit 0
EOF
cat > "$BIN/pasta" <<'EOF'
exit 0
EOF
cat > "$BIN/curl" <<'EOF'
printf 'curl %s\n' "$*" >> "$CALLS"
[ "${FAKE_READY:-}" = 1 ] && printf 'warp=on\n'
exit 0
EOF
chmod +x "$BIN"/*

# CORE keeps the suite hermetic: the script only sees the shims plus the
# handful of coreutils a --check run touches, so a real podman-compose on the
# host cannot satisfy a "missing dependency" case.
CORE="$TMP/core"
mkdir -p "$CORE"
for b in sh id grep stat sed awk cut head tail tr install date sleep basename \
         mkdir cat rm dirname rmdir; do
  p="$(command -v "$b" 2>/dev/null)"
  case "$p" in /*) ;; *) p="/usr/bin/$b" ;; esac
  ln -s "$p" "$CORE/$b"
done

# run <args...> — executes the script with the shim PATH, captures output/code.
run() {
  out="$(env -u NODE_ENGINE -u MASQUE_MODE -u BASE_PORT -u WARP_BIND -u INGRESS_BIND \
    -u COMPOSE_PROJECT_NAME -u COUNT -u RELAY_COUNT \
    PATH="$BIN:$CORE" POOL_DIR="${POOL_DIR:-$BIN/pool}" CALLS="$CALLS" \
    XDG_CONFIG_HOME="$TMP/xdg" HOME="$TMP/home" READY_TIMEOUT="${READY_TIMEOUT:-1}" \
    UPSTREAM_PODMAN_RESTART="${UPSTREAM_PODMAN_RESTART:-1}" \
    PODMAN_EXISTING="${PODMAN_EXISTING:-}" PODMAN_PROJECT="${PODMAN_PROJECT:-}" \
    PODMAN_VOLUMES="${PODMAN_VOLUMES:-}" FAKE_READY="${FAKE_READY:-}" \
    PODMAN_VERSION="${PODMAN_VERSION:-}" PODMAN_ROOTLESS="${PODMAN_ROOTLESS:-}" \
    PODMAN_BACKEND="${PODMAN_BACKEND:-}" FAKE_UID="${FAKE_UID:-}" \
    /bin/sh "$BIN/pool/setup_podman.sh" "$@" 2>&1)"
  rc=$?
}
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# registered <n> — a node the caller has already provisioned a config for.
registered() {
  mkdir -p "$BIN/pool/state/warp-$1"
  : > "$BIN/pool/state/warp-$1/masque-config.json"
}

# --- host validation -------------------------------------------------------
run --check 1
if [ "$rc" -eq 0 ] && has "engine    : warp-lite (registers itself on first start)" \
   && has "state     : named volumes warp-data-1..1" \
   && has "host      : podman 6.2.1 (rootless, netavark), podman-compose 1.6.0" \
   && has "mem limits: on"; then
  ok "--check validates the host and prints the plan"
else
  ng "--check validates the host and prints the plan" "rc=$rc out=$out"
fi

run --check 1 --node-engine=microwarp
if [ "$rc" -eq 0 ] && has "engine    : microwarp (masque mode: socks)" \
   && has "state     : state/warp-1..1/masque-config.json"; then
  ok "--node-engine=microwarp stays available"
else
  ng "--node-engine=microwarp stays available" "rc=$rc out=$out"
fi

run --check 1 --node-engine=legacy
if [ "$rc" -ne 0 ] && has "must be warp-lite or microwarp"; then
  ok "unknown engines are rejected"
else
  ng "unknown engines are rejected" "rc=$rc out=$out"
fi

run --check 0
if [ "$rc" -ne 0 ] && has "COUNT must be an integer 1..64"; then
  ok "COUNT below 1 is rejected"
else
  ng "COUNT below 1 is rejected" "rc=$rc out=$out"
fi

run --check 1 --no-probe
if [ "$rc" -ne 0 ] && has "unknown option '--no-probe'"; then
  ok "the removed --no-probe flag is not silently ignored"
else
  ng "the removed --no-probe flag is not silently ignored" "rc=$rc out=$out"
fi

# --- plan rendering --------------------------------------------------------
run --check 1
if has "socks     : 127.0.0.1:21081" && has "ingress   : 0.0.0.0:21201" && ! has "21081-21081"; then
  ok "COUNT=1 prints scalar ports, not a 1-1 range"
else
  ng "COUNT=1 prints scalar ports, not a 1-1 range" "out=$out"
fi

run --check 3
if has "socks     : 127.0.0.1:21081-21083" && has "ingress   : 0.0.0.0:21201-21203"; then
  ok "COUNT=3 prints the port ranges"
else
  ng "COUNT=3 prints the port ranges" "out=$out"
fi

run --check 2 --with-tunnels
if has "ingress   : Quick Tunnels (no host ports)"; then
  ok "--with-tunnels replaces the ingress line"
else
  ng "--with-tunnels replaces the ingress line" "out=$out"
fi

# --- missing dependencies --------------------------------------------------
rm "$BIN/podman-compose"
run --check 1
if [ "$rc" -ne 0 ] && has "podman-compose >= 1.6.0 is required"; then
  ok "a missing podman-compose fails with the install command"
else
  ng "a missing podman-compose fails with the install command" "rc=$rc out=$out"
fi
cat > "$BIN/podman-compose" <<'EOF'
printf 'podman-compose in-pod=%s %s\n' "${PODMAN_COMPOSE_IN_POD:-unset}" "$*" >> "$CALLS"
case "$1" in
  --version) echo "podman-compose version 1.0.6" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$BIN/podman-compose"
run --check 1
if [ "$rc" -ne 0 ] && has "podman-compose >= 1.6.0 is required (found 1.0.6)"; then
  ok "podman-compose older than 1.6.0 is rejected with the found version"
else
  ng "podman-compose older than 1.6.0 is rejected with the found version" "rc=$rc out=$out"
fi

# --- options ---------------------------------------------------------------
cat > "$BIN/podman-compose" <<'EOF'
printf 'podman-compose in-pod=%s %s\n' "${PODMAN_COMPOSE_IN_POD:-unset}" "$*" >> "$CALLS"
case "$1" in
  --version) echo "podman-compose version 1.6.0"; echo "podman version 6.2.1" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$BIN/podman-compose"

run --check 1 --no-mem-limits
if has "mem limits: off"; then
  ok "--no-mem-limits drops the memory limits line"
else
  ng "--no-mem-limits drops the memory limits line" "out=$out"
fi

# --- --systemd stays inside the user's own configuration -------------------
: > "$CALLS"
registered 1
run --systemd --force 1
if grep -q '^systemctl --user enable --now warp-keep-cold.timer warp-logwatch.timer warp-healthcheck.timer' "$CALLS" \
   && [ -f "$TMP/xdg/systemd/user/warp-keep-cold.timer" ] \
   && [ -f "$TMP/xdg/systemd/user/warp-logwatch.service" ] \
   && [ -f "$TMP/xdg/systemd/user/warp-healthcheck.timer" ]; then
  ok "--systemd installs and enables the user units"
else
  ng "--systemd installs and enables the user units" "calls=$(cat "$CALLS")"
fi

if ! grep -q 'enable-linger' "$CALLS" && has "run 'loginctl enable-linger"; then
  ok "--systemd recommends linger but never enables it"
else
  ng "--systemd recommends linger but never enables it" "calls=$(cat "$CALLS") out=$out"
fi

if ! grep '^loginctl ' "$CALLS" | grep -qv '^loginctl show-user'; then
  ok "loginctl is only ever queried, never set"
else
  ng "loginctl is only ever queried, never set" "calls=$(cat "$CALLS")"
fi

if ! grep -q 'enable-linger' "$CALLS" && has "run 'loginctl enable-linger"; then
  ok "--systemd recommends linger but never enables it"
else
  ng "--systemd recommends linger but never enables it" "calls=$(cat "$CALLS") out=$out"
fi

if ! grep '^loginctl ' "$CALLS" | grep -qv '^loginctl show-user'; then
  ok "loginctl is only ever queried, never set"
else
  ng "loginctl is only ever queried, never set" "calls=$(cat "$CALLS")"
fi

if [ ! -e "$TMP/home/.config/systemd" ]; then
  ok "units land under XDG_CONFIG_HOME only, never in \$HOME/.config directly"
else
  ng "units land under XDG_CONFIG_HOME only, never in \$HOME/.config directly" \
     "$(ls -R "$TMP/home/.config")"
fi

if grep -q '^podman-compose in-pod=false -f docker-compose.yml up -d --remove-orphans' "$CALLS" \
   && grep -q '^podman-compose in-pod=false -f docker-compose.yml config -q' "$CALLS"; then
  ok "the driver parses the compose file and starts with --remove-orphans, pods off"
else
  ng "the driver parses the compose file and starts with --remove-orphans, pods off" \
     "calls=$(cat "$CALLS")"
fi

# --- usage -----------------------------------------------------------------
run --help
if [ "$rc" -eq 2 ] && has "Usage: ./setup_podman.sh" \
   && [ "$(printf '%s\n' "$out" | wc -l)" -lt 40 ]; then
  ok "--help prints only the usage block"
else
  ng "--help prints only the usage block" "rc=$rc lines=$(printf '%s\n' "$out" | wc -l)"
fi

# --- existing stack --------------------------------------------------------
: > "$CALLS"
PODMAN_EXISTING=1 run 1
if [ "$rc" -ne 0 ] && has "warp-relay containers already exist; re-run with --force"; then
  ok "an existing stack is refused without --force"
else
  ng "an existing stack is refused without --force" "rc=$rc out=$out"
fi

: > "$CALLS"
registered 1
PODMAN_EXISTING=1 run --force 1
if has "removing the existing stack" \
   && grep -q '^podman-compose in-pod=false -f docker-compose.yml down --remove-orphans' "$CALLS" \
   && grep -q '^podman-compose in-pod=false -f docker-compose.yml up -d --remove-orphans' "$CALLS"; then
  ok "--force tears the existing stack down before recreating it"
else
  ng "--force tears the existing stack down before recreating it" "calls=$(cat "$CALLS")"
fi

# --- readiness -------------------------------------------------------------
: > "$CALLS"
registered 1
READY_TIMEOUT=0 run 1
probes="$(grep -c '^curl .*socks5h://127.0.0.1:21081' "$CALLS")"
if has "warp-1: not ready" && [ "$probes" -eq 1 ]; then
  ok "wait_stack probes each node once and reports the timeout"
else
  ng "wait_stack probes each node once and reports the timeout" "probes=$probes out=$out"
fi

# --- MASQUE registration is a prerequisite ---------------------------------
rm -f "$BIN/pool/state/warp-1/masque-config.json"
: > "$CALLS"
run 1 --node-engine=microwarp
if [ "$rc" -ne 0 ] && has "no MASQUE registration for node(s): 1" \
   && ! grep -q ' up -d' "$CALLS"; then
  ok "a node without a MASQUE config is refused before the stack starts"
else
  ng "a node without a MASQUE config is refused before the stack starts" \
     "rc=$rc calls=$(cat "$CALLS")"
fi

mkdir -p "$BIN/pool/state/warp-1/masque-config.json"
: > "$CALLS"
run 1 --node-engine=microwarp
if [ "$rc" -ne 0 ] && has "removed an empty directory" \
   && has "no MASQUE registration for node(s): 1" \
   && [ ! -d "$BIN/pool/state/warp-1/masque-config.json" ]; then
  ok "an empty directory left by a missing bind-mount source is cleaned up"
else
  ng "an empty directory left by a missing bind-mount source is cleaned up" \
     "rc=$rc out=$out"
fi
: > "$BIN/pool/state/warp-1/masque-config.json"

# --- warp-lite needs no registration state ---------------------------------
rm -rf "$BIN/pool/state/warp-1"
: > "$CALLS"
run 1
if grep -q 'podman build --format docker -t warp-lite:latest ./warp-lite' "$CALLS" \
   && grep -q ' up -d --remove-orphans' "$CALLS" \
   && ! has "no MASQUE registration"; then
  ok "warp-lite starts without any registration state"
else
  ng "warp-lite starts without any registration state" "rc=$rc out=$out"
fi

# --- lifecycle -------------------------------------------------------------
: > "$CALLS"
run --down
if grep -q '^podman-compose in-pod=false -f docker-compose.yml down --remove-orphans' "$CALLS"; then
  ok "--down removes the stack with --remove-orphans"
else
  ng "--down removes the stack with --remove-orphans" "calls=$(cat "$CALLS")"
fi

# --- purge -----------------------------------------------------------------
: > "$CALLS"
mkdir -p "$BIN/pool/state" "$BIN/pool/.keep-cold" "$BIN/pool/logs"
PODMAN_VOLUMES="vol1 vol2" run --purge --force 1
if grep -q '^podman volume rm vol1 vol2' "$CALLS" \
   && grep -q '^podman network rm pool_default' "$CALLS" \
   && [ ! -e "$BIN/pool/state" ] && [ ! -e "$BIN/pool/.keep-cold" ] && [ ! -e "$BIN/pool/logs" ]; then
  ok "--purge --force drops compose volumes, network and runtime state"
else
  ng "--purge --force drops compose volumes, network and runtime state" "calls=$(cat "$CALLS") out=$out"
fi

mkdir -p "$BIN/pool/state"
run --purge 1 < /dev/null
if has "kept runtime state" && [ -d "$BIN/pool/state" ]; then
  ok "--purge without --force keeps runtime state"
else
  ng "--purge without --force keeps runtime state" "out=$out"
fi

# A .env project name must reach purge: podman-compose reads .env itself, so a
# key the driver ignored would make it delete the wrong network.
printf 'COMPOSE_PROJECT_NAME=my.proj # env-file name\n' > "$BIN/pool/.env"
: > "$CALLS"
run --purge --force 1
if grep -q '^podman network rm myproj_default' "$CALLS"; then
  ok "--purge honours COMPOSE_PROJECT_NAME from .env, normalized like podman-compose"
else
  ng "--purge honours COMPOSE_PROJECT_NAME from .env, normalized like podman-compose" "calls=$(cat "$CALLS")"
fi
rm -f "$BIN/pool/.env"

# --- unit rendering --------------------------------------------------------
WEIRD="$TMP/p&o\\o|l"
mkdir -p "$WEIRD"
cp -R "$BIN/pool/." "$WEIRD/"
mkdir -p "$WEIRD/state/warp-1"
: > "$WEIRD/state/warp-1/masque-config.json"
: > "$CALLS"
POOL_DIR="$WEIRD" run --systemd --force 1
unit="$TMP/xdg/systemd/user"
if [ -f "$unit/warp-keep-cold.timer" ] && [ -f "$unit/warp-logwatch.timer" ] \
   && grep -Fxq "WorkingDirectory=$WEIRD" "$unit/warp-keep-cold.service" \
   && grep -Fxq "Environment=KEEP_COLD_LOG=$WEIRD/logs/keep-cold.log" "$unit/warp-keep-cold.service" \
   && grep -Fxq "Environment=COUNT=1" "$unit/warp-keep-cold.service" \
   && grep -Fxq "Environment=BASE_PORT=3000" "$unit/warp-keep-cold.service" \
   && grep -Fxq "WorkingDirectory=$WEIRD" "$unit/warp-logwatch.service" \
   && grep -Fxq "WorkingDirectory=$WEIRD" "$unit/warp-healthcheck.service"; then
  ok "units render POOL_DIR verbatim, even with sed metacharacters"
else
  ng "units render POOL_DIR verbatim, even with sed metacharacters" "$(sed -n 1,12p "$unit/warp-keep-cold.service")"
fi

# --- restart unit fallback -------------------------------------------------
: > "$CALLS"
registered 1
UPSTREAM_PODMAN_RESTART=0 run --systemd --force 1
if [ -f "$TMP/xdg/systemd/user/warp-relay-restart.service" ] \
   && grep -q 'podman start --all --filter restart-policy=always' "$TMP/xdg/systemd/user/warp-relay-restart.service" \
   && grep -q '^systemctl --user enable warp-relay-restart.service' "$CALLS"; then
  ok "without the distribution unit the driver installs and enables its own"
else
  ng "without the distribution unit the driver installs and enables its own" \
     "calls=$(cat "$CALLS")"
fi

# --- healthcheck restarts only latched-unhealthy nodes ----------------------
cat > "$BIN/hc-podman" <<'EOF'
printf 'podman %s\n' "$*" >> "$CALLS"
case "$1" in
  inspect) case "$*" in
             *warp-relay-warp-1*) echo "running unhealthy" ;;
             *warp-relay-warp-2*) echo "running healthy" ;;
             *warp-relay-warp-3*) echo "exited none" ;;
           esac ;;
  restart) printf 'restarted %s\n' "$2" >> "$CALLS" ;;
esac
EOF
chmod +x "$BIN/hc-podman"
: > "$CALLS"
COUNT=3 DOCKER_BIN="$BIN/hc-podman" STATE_DIR="$TMP/hc" POOL_DIR="$TMP/hc" sh "$REPO/healthcheck.sh" >/dev/null
if grep -q '^restarted warp-relay-warp-1$' "$CALLS" \
   && ! grep -q '^restarted warp-relay-warp-2$' "$CALLS" \
   && ! grep -q '^restarted warp-relay-warp-3$' "$CALLS"; then
  ok "healthcheck restarts the unhealthy node only"
else
  ng "healthcheck restarts the unhealthy node only" "calls=$(cat "$CALLS")"
fi

# --- up mode success path ---------------------------------------------------
: > "$CALLS"
FAKE_READY=1 run --force 1
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '^    warp-1: warp=on$' \
   && printf '%s' "$out" | grep -q 'Status: DOCKER_BIN=podman'; then
  ok "an up run whose nodes answer warp=on exits 0 and prints the status hint"
else
  ng "an up run whose nodes answer warp=on exits 0 and prints the status hint" \
     "rc=$rc out=$out"
fi

# --- flags reach the generator ---------------------------------------------
: > "$CALLS"
FAKE_READY=1 run 1 --with-tunnels --no-mem-limits
gen="$BIN/pool/docker-compose.yml"
if grep -q 'cloudflared' "$gen" && ! grep -q 'mem_limit' "$gen"; then
  ok "--with-tunnels and --no-mem-limits reach the generated compose"
else
  ng "--with-tunnels and --no-mem-limits reach the generated compose" \
     "compose=$(cat "$gen" 2>/dev/null | head -40)"
fi

# --- preflight failures ------------------------------------------------------
check_fail() {
  label="$1"
  : > "$CALLS"
  run --check 1
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi "$label"; then
    ok "preflight rejects: $label"
  else
    ng "preflight rejects: $label" "rc=$rc out=$out"
  fi
}
FAKE_UID=0 check_fail "not root"
PODMAN_VERSION="4.0.0" check_fail "podman >= 4.4"
PODMAN_ROOTLESS="false" check_fail "rootless=false"
PODMAN_BACKEND="btrfs" check_fail "netavark"

# --- purge uses the compose project label ------------------------------------
: > "$CALLS"
PODMAN_PROJECT="myproj" PODMAN_VOLUMES="vol1" run --purge --force 1
if grep -q '^podman network rm myproj_default' "$CALLS" \
   && ! grep -q 'warp-relay-pool_default' "$CALLS"; then
  ok "--purge removes the network named by the compose project label"
else
  ng "--purge removes the network named by the compose project label" \
     "calls=$(cat "$CALLS")"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
