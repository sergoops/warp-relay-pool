#!/bin/sh
# setup_podman.sh — deploy the relay pool with rootless podman.
#
# Usage: ./setup_podman.sh [count] [options]
#   --check                validate the host, print the plan, change nothing
#   --down                 stop and remove the stack (images and state stay)
#   --purge                --down plus compose volumes, network and runtime state
#   --systemd              install and enable systemd --user units (keep-cold,
#                          logwatch, restart-on-boot); linger stays manual
#   --node-engine=warp-lite|microwarp
#                          warp-lite (default) registers itself with Cloudflare
#                          on first start; microwarp needs a per-node MASQUE
#                          config (./register-node.sh N, docs/08)
#   --masque-proxy-mode=socks|l4-socks
#   --with-tunnels         Quick Tunnels instead of host-published ingress
#   --no-mem-limits        drop mem_limit/mem_reservation (auto without
#                          delegated cgroups)
#   --force                recreate over an existing stack / busy ports
#
# Rootless only, and deliberately so: it never calls sudo and never installs
# packages. A missing dependency is a hard error with the exact command to
# run on the host. See docs/09-podman.md.
set -eu

POOL_DIR="${POOL_DIR:-$(cd "$(dirname "$0")" && pwd)}"
cd "$POOL_DIR" || exit 1

usage() {
  # Select the comment block first: stripping '#' before matching would make
  # the '/^# Rootless only/' terminator unreachable and dump the whole script.
  sed -n '/^# Usage:/,/^# Rootless only/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d' >&2
  exit 2
}

fail() { printf 'error: %s\n' "$*" >&2; exit 2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
say() { printf '%s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# X.Y[.Z] >= X.Y, so "6.2.1" and "1.6" both work.
version_ge() {
  a_major="${1%%.*}"
  a_rest="${1#*.}"
  a_minor="${a_rest%%.*}"
  b_major="${2%%.*}"
  b_minor="${2#*.}"
  case "$a_major$a_minor" in ''|*[!0-9]*) return 1 ;; esac
  [ "$a_major" -gt "$b_major" ] && return 0
  [ "$a_major" -eq "$b_major" ] && [ "$a_minor" -ge "$b_minor" ]
}

# Load the .env keys that shape the deployment, before the defaults below:
# process environment wins, exactly like generate-compose.sh.
if [ -f .env ]; then
  cr="$(printf '\r')"
  dq='"'
  sq="'"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"
    val="${line#*=}"
    val="${val%"$cr"}"
    case "$key" in
      COUNT|BASE_PORT|NODE_ENGINE|MASQUE_MODE|WARP_BIND|INGRESS_BIND|COMPOSE_PROJECT_NAME) ;;
      *) continue ;;
    esac
    case "$val" in
      "$dq"*) val="${val#"$dq"}"; val="${val%%"$dq"*}" ;;
      "$sq"*) val="${val#"$sq"}"; val="${val%%"$sq"*}" ;;
      # Bare values follow the same env-file rule as generate-compose.sh and
      # setup.sh: a whitespace-preceded '#' starts an inline comment.
      *) val="${val%%[[:space:]]#*}" ;;
    esac
    eval "cur=\${$key:-}"
    [ -n "$cur" ] || export "$key=$val"
  done < .env
fi

COUNT="${COUNT:-5}"
BASE_PORT="${BASE_PORT:-3000}"
# Rootless-safe default: MASQUE over HTTP/3 in userspace SOCKS mode.
NODE_ENGINE="${NODE_ENGINE:-warp-lite}"
MASQUE_MODE="${MASQUE_MODE:-socks}"
WITH_TUNNELS=false
NO_MEM_LIMITS=false
FORCE=0
SYSTEMD=0
MODE=up

for arg in "$@"; do
  case "$arg" in
    --check) MODE=check ;;
    --down) MODE=down ;;
    --purge) MODE=purge ;;
    --systemd) SYSTEMD=1 ;;
    --force) FORCE=1 ;;
    --no-mem-limits) NO_MEM_LIMITS=true ;;
    --with-tunnels) WITH_TUNNELS=true ;;
    --node-engine=*) NODE_ENGINE="${arg#*=}" ;;
    --masque-proxy-mode=*) MASQUE_MODE="${arg#*=}" ;;
    -h|--help) usage ;;
    --*) echo "error: unknown option '$arg'" >&2; usage ;;
    *) COUNT="$arg" ;;
  esac
done

case "$COUNT" in
  ''|*[!0-9]*) fail "COUNT must be an integer 1..64, got '$COUNT'" ;;
esac
if [ "$COUNT" -lt 1 ] || [ "$COUNT" -gt 64 ]; then
  fail "COUNT must be an integer 1..64, got '$COUNT'"
fi
case "$NODE_ENGINE" in
  warp-lite|microwarp) ;;
  *) fail "--node-engine must be warp-lite or microwarp; got '$NODE_ENGINE'" ;;
esac
case "$MASQUE_MODE" in
  socks|l4-socks) ;;
  *) fail "--masque-proxy-mode must be socks or l4-socks, got '$MASQUE_MODE'" ;;
esac
if [ "$NODE_ENGINE" = microwarp ] && [ "$MASQUE_MODE" = l4-socks ]; then
  warn "l4-socks drives a TUN device; rootless podman grants NET_ADMIN but not the host kernel route plumbing"
fi

compose() { PODMAN_COMPOSE_IN_POD=false podman-compose -f docker-compose.yml "$@"; }

existing_containers() {
  podman ps -a --filter name=warp-relay- --format '{{.Names}}' 2>/dev/null || true
}

env_check() {
  [ "$(id -u)" -ne 0 ] || fail "run as your normal user, not root/sudo: rootless podman needs your user namespace"
  have podman || fail "podman is not installed; install it with your package manager (e.g. 'sudo pacman -S podman podman-compose' or 'sudo apt install podman podman-compose') and re-run"
  have curl || fail "curl is required for the readiness probe; install it ('sudo pacman -S curl' / 'sudo apt install curl')"
  PODMAN_VER="$(podman --version 2>/dev/null | awk '{print $3}')"
  version_ge "${PODMAN_VER:-0}" 4.4 || fail "podman >= 4.4 is required (found ${PODMAN_VER:-unknown})"
  version_ge "${PODMAN_VER:-0}" 5.0 || warn "podman ${PODMAN_VER} works, but 5.x+ is the tested line"
  ROOTLESS="$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null || true)"
  [ "$ROOTLESS" = true ] || fail "podman reports rootless=false; this script is a rootless driver (a rootful install has its own storage and network stack)"
  BACKEND="$(podman info --format '{{.Host.NetworkBackend}}' 2>/dev/null || true)"
  [ "$BACKEND" = netavark ] || fail "the netavark network backend is required (found '${BACKEND:-none}'): the pool needs a user-defined bridge with DNS and a static address"
  have newuidmap && have newgidmap || fail "newuidmap/newgidmap are missing; install the uidmap package ('sudo apt install uidmap' / 'sudo pacman -S shadow') and re-run"
  grep -q "^$(id -un):" /etc/subuid 2>/dev/null \
    || warn "no subordinate UID range for $(id -un) in /etc/subuid; rootless mappings will fail — run 'sudo usermod --add-subuids 100000-165535 --add-gid 100000-165535 $(id -un)' and re-login"
  podman unshare true >/dev/null 2>&1 || fail "'podman unshare true' failed: the user namespace cannot be created (check /etc/subuid and kernel.unprivileged_userns_clone)"
  have podman-compose || fail "podman-compose >= 1.6.0 is required: python3 -m pip install --user 'podman-compose>=1.6.0'"
  PCV="$(podman-compose --version 2>/dev/null | sed -n 's/.*version //p' | head -n 1)"
  version_ge "${PCV:-0}" 1.6 || fail "podman-compose >= 1.6.0 is required (found ${PCV:-unknown}): older releases are below the tested minimum for x-podman handling and wrap services in a pod, breaking the static relay IP"
  CG_MANAGER="$(podman info --format '{{.Host.CgroupManager}}' 2>/dev/null || true)"
  CG_VERSION="$(stat -fc %T /sys/fs/cgroup 2>/dev/null || true)"
  if [ "$CG_MANAGER" != systemd ] || [ "$CG_VERSION" != cgroup2fs ]; then
    if [ "$NO_MEM_LIMITS" != true ]; then
      warn "cgroups are not delegated through systemd (${CG_MANAGER:-none}/${CG_VERSION:-none}); dropping memory limits"
    fi
    NO_MEM_LIMITS=true
  fi
  have pasta || have slirp4netns || warn "neither pasta nor slirp4netns found; rootless outbound networking will fail"
  [ -n "${XDG_RUNTIME_DIR:-}" ] || warn "XDG_RUNTIME_DIR is unset; run from a systemd user session"
  if [ "$(loginctl show-user "$(id -un)" -p Linger 2>/dev/null | sed 's/^Linger=//')" != yes ]; then
    warn "lingering is off: the pool stops at logout and boot — run 'loginctl enable-linger $(id -un)' once (this script never changes it)"
  fi
}

plan() {
  say "host      : podman ${PODMAN_VER} (rootless, ${BACKEND}), podman-compose ${PCV}"
  if [ "$NODE_ENGINE" = warp-lite ]; then
    say "engine    : warp-lite (registers itself on first start)"
    say "state     : named volumes warp-data-1..${COUNT}"
  else
    say "engine    : microwarp (masque mode: ${MASQUE_MODE})"
    say "state     : state/warp-1..${COUNT}/masque-config.json"
  fi
  say "instances : ${COUNT}"
  if [ "$COUNT" -eq 1 ]; then
    socks_ports="$((21080 + 1))"
    ingress_ports="$((21200 + 1))"
  else
    socks_ports="$((21080 + 1))-$((21080 + COUNT))"
    ingress_ports="$((21200 + 1))-$((21200 + COUNT))"
  fi
  say "socks     : ${WARP_BIND:-127.0.0.1}:${socks_ports}"
  if [ "$WITH_TUNNELS" = true ]; then
    say "ingress   : Quick Tunnels (no host ports)"
  else
    say "ingress   : ${INGRESS_BIND:-0.0.0.0}:${ingress_ports}"
  fi
  if [ "$NO_MEM_LIMITS" = true ]; then say "mem limits: off"; else say "mem limits: on"; fi
  if [ -f docker-compose.yml ]; then
    compose config -q && say "compose   : docker-compose.yml parses"
  fi
}

prepare_image() {
  if [ "$NODE_ENGINE" = warp-lite ]; then
    say "==> building warp-lite:latest (docker image format keeps HEALTHCHECK)"
    podman build --format docker -t warp-lite:latest ./warp-lite
  else
    say "==> pulling ghcr.io/ccbkkb/microwarp:latest"
    podman pull ghcr.io/ccbkkb/microwarp:latest
  fi
}

generate() {
  flags=""
  if [ "$WITH_TUNNELS" = true ]; then flags="$flags --with-tunnels"; fi
  flags="$flags --node-engine=$NODE_ENGINE"
  if [ "$MASQUE_MODE" != socks ]; then flags="$flags --masque-proxy-mode=$MASQUE_MODE"; fi
  if [ "$NO_MEM_LIMITS" = true ]; then flags="$flags --no-mem-limits"; fi
  # shellcheck disable=SC2086 # flags is a pre-validated word list
  sh ./generate-compose.sh "$COUNT" $flags
}

check_masque_state() {
  # A missing bind-mount source is created as a directory by podman (docker does
  # the same), and usque then cannot decode it: the node falls back to the
  # automatic registration Cloudflare throttles and restarts in a loop, which
  # leaves the caller waiting for nodes that can never come up.
  missing=""
  i=1
  while [ "$i" -le "$COUNT" ]; do
    conf="state/warp-$i/masque-config.json"
    install -d "state/warp-$i"
    if [ -d "$conf" ]; then
      if rmdir "$conf" 2>/dev/null; then
        warn "removed an empty directory at $conf (podman creates one when the bind-mount source is missing)"
      else
        fail "$conf is a directory, not a file; replace it with the node registration (./register-node.sh $i) or delete it"
      fi
    fi
    [ -f "$conf" ] || missing="$missing $i"
    i=$((i + 1))
  done
  if [ -n "$missing" ]; then
    fail "no MASQUE registration for node(s):$missing
  every node mounts state/warp-N/masque-config.json read-only, and without it
  usque cannot register (Cloudflare throttles the automatic fallback), so the
  container fails and restarts forever.
  run './register-node.sh N' for the node(s) above (docs/08-masque-nodes.md),
  then re-run this script."
  fi
}

check_stack() {
  if have getenforce && [ "$(getenforce 2>/dev/null)" = Enforcing ]; then
    grep -q ':z' docker-compose.yml || fail "SELinux is enforcing and the compose file has no bind-mount :z label; regenerate it with this script"
  fi
  compose config -q || fail "podman-compose rejected docker-compose.yml"
}

wait_stack() {
  timeout="${READY_TIMEOUT:-120}"
  say "==> waiting for nodes (up to ${timeout}s)"
  start="$(date +%s)"
  pending=""
  i=1
  while [ "$i" -le "$COUNT" ]; do
    pending="$pending $i"
    i=$((i + 1))
  done
  while [ -n "$pending" ]; do
    still=""
    for i in $pending; do
      if curl -s -m 3 -x "socks5h://${WARP_BIND:-127.0.0.1}:$((21080 + i))" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'; then
        say "    warp-$i: warp=on"
      else
        still="$still $i"
      fi
    done
    pending="$still"
    [ -z "$pending" ] && break
    if [ $(( $(date +%s) - start )) -ge "$timeout" ]; then break; fi
    sleep 3
  done
  if [ -n "$pending" ]; then
    for i in $pending; do
      say "    warp-$i: not ready (podman logs warp-relay-warp-$i)"
    done
    if [ "$NODE_ENGINE" = microwarp ]; then
      say "hint: each MASQUE node needs its device config — ./register-node.sh <N> (docs/08-masque-nodes.md)"
    else
      say "hint: warp-lite registers itself; a node that never reports warp=on is usually rate-limited by Cloudflare — check 'podman logs warp-relay-warp-N' and raise WARP_REGISTER_TRIES/READY_TIMEOUT"
    fi
    return 1
  fi
}

show_tunnels() {
  [ "$WITH_TUNNELS" = true ] || return 0
  i=1
  while [ "$i" -le "$COUNT" ]; do
    url="$(podman logs "warp-relay-tunnel-$i" 2>&1 | grep -oE 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' | tail -n 1 || true)"
    say "    tunnel-$i: ${url:-pending (podman logs warp-relay-tunnel-$i)}"
    i=$((i + 1))
  done
}

down() {
  [ -f docker-compose.yml ] || fail "docker-compose.yml is missing; run ./setup_podman.sh first"
  say "==> stopping the stack"
  compose down --remove-orphans
}

purge() {
  # Read the project label before `down` removes the container it lives on.
  proj="$(podman inspect -f '{{index .Labels "io.podman.compose.project"}}' warp-relay-warp-1 2>/dev/null || true)"
  if [ -z "$proj" ]; then
    # Mirror podman-compose: an explicit COMPOSE_PROJECT_NAME (from the
    # environment or .env) is used as-is apart from dropping characters
    # outside [a-z0-9_-]; the directory fallback is lowercased first.
    if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
      proj="$(printf '%s' "$COMPOSE_PROJECT_NAME" | sed 's/[^-_a-z0-9]//g')"
    else
      proj="$(printf '%s' "$(basename "$POOL_DIR")" | tr 'A-Z' 'a-z' | sed 's/[^-_a-z0-9]//g')"
    fi
  fi
  down || true
  vols="$(podman volume ls --filter "label=io.podman.compose.project=$proj" -q 2>/dev/null || true)"
  if [ -n "$vols" ]; then
    # shellcheck disable=SC2086 # volume ids are line-separated words
    podman volume rm $vols >/dev/null
    say "==> removed compose volumes ($proj)"
  fi
  podman network rm "${proj}_default" >/dev/null 2>&1 || true
  if [ "$FORCE" -ne 1 ]; then
    printf 'Remove state/, .keep-cold/ and logs/? [y/N] ' >&2
    read -r ans || ans=""
    case "$ans" in
      y|Y|yes|YES) ;;
      *) say "kept runtime state"; return 0 ;;
    esac
  fi
  rm -rf state .keep-cold logs
  say "==> removed state/, .keep-cold/ and logs/"
}

install_units() {
  unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  install -d "$unit_dir"
  # Escape sed replacement metacharacters: a checkout path may hold &, \ or |.
  dir_re="$(printf '%s' "$POOL_DIR" | sed -e 's/\\/\\\\/g' -e 's/&/\\&/g' -e 's/|/\\|/g')"
  for unit in warp-keep-cold.service warp-keep-cold.timer warp-logwatch.service warp-logwatch.timer \
    warp-healthcheck.service warp-healthcheck.timer; do
    sed -e "s|@POOL_DIR@|$dir_re|g" \
        -e "s|@COUNT@|$COUNT|g" \
        -e "s|@BASE_PORT@|$BASE_PORT|g" \
        "systemd/user/$unit.in" > "$unit_dir/$unit"
  done
  if systemctl --user list-unit-files --no-legend podman-restart.service 2>/dev/null | grep -q '^podman-restart\.service'; then
    # Distributions ship this pointing at the same policy; use theirs.
    systemctl --user enable podman-restart.service \
      || warn "could not enable podman-restart.service; containers will not start at boot"
  else
    sed -e "s|@POOL_DIR@|$dir_re|g" "systemd/user/warp-relay-restart.service.in" > "$unit_dir/warp-relay-restart.service"
    systemctl --user enable warp-relay-restart.service
  fi
  systemctl --user daemon-reload
  systemctl --user enable --now warp-keep-cold.timer warp-logwatch.timer warp-healthcheck.timer
  say "==> systemd --user units enabled (timers + restart-on-boot)"
  if [ "$(loginctl show-user "$(id -un)" -p Linger 2>/dev/null | sed 's/^Linger=//')" != yes ]; then
    say "    linger is off: run 'loginctl enable-linger $(id -un)' to start the pool at boot"
    say "    (login setting, left untouched by this script)"
  fi
}

env_check

if [ "$MODE" = check ]; then
  plan
  exit 0
fi
if [ "$MODE" = down ]; then
  down
  exit 0
fi
if [ "$MODE" = purge ]; then
  purge
  exit 0
fi

if [ -n "$(existing_containers)" ]; then
  [ "$FORCE" -eq 1 ] || fail "warp-relay containers already exist; re-run with --force to recreate them"
  say "==> removing the existing stack"
  compose down --remove-orphans || warn "--force: 'compose down' reported an error; continuing"
fi

prepare_image
generate
if [ "$NODE_ENGINE" = microwarp ]; then
  check_masque_state
fi
install -d -m 0777 .keep-cold
check_stack
say "==> starting the stack"
compose up -d --remove-orphans
if [ "$SYSTEMD" -eq 1 ]; then
  install_units
fi
if wait_stack; then
  show_tunnels
else
  show_tunnels
  say "the stack runs; not-ready nodes are listed above"
  exit 1
fi
say ""
say "Status: DOCKER_BIN=podman COMPOSE_BIN=podman-compose sh ./get-status.sh $COUNT"
