# 09 — Podman (rootless, user-scoped)

The docker compose path stays the default. This one deploys the same pool with
**rootless podman**: no `sudo`, no package installs, every container, network
and unit under your own user. Nodes run the locally built **warp-lite** engine
and register themselves with Cloudflare on first start — no per-node
registration step.

```bash
./setup_podman.sh --check        # host, plan, compose parse — changes nothing
./setup_podman.sh 5               # 5 self-registering warp-lite nodes + relay
./setup_podman.sh 5 --systemd    # ... plus systemd --user timers and boot start
./setup_podman.sh --down          # stop and remove the stack (state stays)
./setup_podman.sh --purge         # ... plus volumes, network, state
```

Everyday operations keep the same CLI as the docker path, pointed at podman:

```bash
DOCKER_BIN=podman COMPOSE_BIN=podman-compose sh ./get-status.sh 5
DOCKER_BIN=podman COMPOSE_BIN=podman-compose sh ./register-node.sh 3 --print-registration
```

`register-node.sh` is only for `--node-engine=microwarp`; warp-lite needs no
device config.

## Requirements

| | Minimum | Notes |
|---|---|---|
| podman | 4.4 (5.x tested, 6.2.1 measured) | rootless, netavark backend |
| podman-compose | 1.6.0 | the tested minimum for `x-podman` handling |
| kernel WireGuard | module loaded on the host (`modprobe wireguard`) | rootless containers cannot load modules |
| cgroup | v2 + systemd delegation | otherwise `--no-mem-limits` |
| user namespace | `newuidmap`/`newgidmap` + subuid/subgid | tools required; a missing subuid range warns, then `podman unshare` fails |
| slirp | `pasta` or `slirp4netns` | rootless networking |
| systemd | `systemctl --user` | only with `--systemd` |

The script never installs anything. A missing required tool — podman,
podman-compose, `newuidmap`/`newgidmap`, `curl` — is a hard error naming the
exact command to run on the host; optional host conditions (cgroup delegation,
`pasta`/`slirp4netns`, `XDG_RUNTIME_DIR`, lingering) only warn.

## What changes relative to docker

| | docker compose | podman |
|---|---|---|
| Pods | n/a | disabled (`x-podman.in_pod: false`), one netns per container |
| Relay address | static `10.244.0.100` | same, via `--ip` on the user bridge |
| Node DNS | service name `warp-N` | service name `warp-N` (container names also resolve) |
| Bind mounts | plain | `:z` (SELinux; no-op elsewhere) |
| `mem_limit` | always | only with delegated cgroups, else dropped |
| Logging | `json-file` + `max-file` | `json-file`; `max-file` is ignored by conmon |
| Restart | dockerd restart policy | policy + `podman-restart.service --user` at boot |
| Logs in logwatch | `journalctl -u` | `journalctl --user-unit` |
| Images | docker storage | podman storage: `setup_podman.sh` runs `podman build --format docker -t warp-lite:latest ./warp-lite` |
| Node engine | `warp-lite` (built) or `microwarp` | `warp-lite` (default, self-registering) or `--node-engine=microwarp` |

The generated `docker-compose.yml` is shared by both paths and stays
byte-identical for docker, so `git diff` is still the determinism check.

## Engines

### warp-lite (default)

The node image is built locally (`podman build --format docker`), starts
`wg-quick`, and on first boot registers a Cloudflare WARP device through
`https://api.cloudflareclient.com/v0a884/reg`, writing `/etc/wireguard/wg0.conf`
into the `warp-data-N` volume. Restarts reuse that profile, so registration
happens once per volume. The entrypoint reads `WARP_REGISTER_TRIES` (default
5), `WARP_REGISTER_DELAY` (default 5 s), `WARP_REGISTER_BACKOFF_MAX` (120 s),
`WARP_REGISTER_GIVEUP_SLEEP` (60 s) and `WARP_HANDSHAKE_TIMEOUT` (30 s). The
generator does not forward them, so add them to the `environment:` list of the
warp-lite service in the generated compose file (a regeneration drops them).
The relay reads `WARP_CONNECT_TIMEOUT_MS` (default 3000) the same way: append
it to the relay service `environment:` when you need a different timeout.

Measured on podman 6.2.1 (rootless, netavark, pasta): `warp=on` within seconds
and `curl -x socks5h://127.0.0.1:21081 https://www.cloudflare.com/cdn-cgi/trace`
reports `warp=on` through the WARP address.

East-west traffic needed one fix. `wg-quick` installs a `from <container-ip>`
rule into table 128 that carried only the default route via the bridge gateway;
replies to same-subnet peers therefore went to the gateway MAC and the bridge
dropped them (it never forwards a packet back out of its own port), so the
relay's SOCKS connections timed out. The entrypoint now copies the interface's
on-link routes into that table, and `warp-N:1080` is reachable from the relay
container.

### microwarp (opt-in)

`--node-engine=microwarp` keeps the MASQUE engine: no kernel-side routing, but
every node needs its own device config at `state/warp-N/masque-config.json`
(`./register-node.sh N`, docs/08). The driver refuses to start the stack while
one is missing.

## systemd --user

`--systemd` installs keep-cold, logwatch and the health sampler as user timers,
plus boot start:

- `warp-keep-cold.timer` / `warp-logwatch.timer` — same cadence as the system
  units (`OnCalendar=*:0/5` and `*:0/2`), `DOCKER_BIN=podman`,
  `JOURNAL_FLAG=--user-unit`.
- `warp-healthcheck.timer` — runs `healthcheck.sh` every minute and restarts a
  node whose container health latched `unhealthy`. Podman never acts on a bad
  health verdict, so without this timer a node whose peer vanished stays
  `running` (and blackholed) until the next keep-cold sweep.
- `warp-relay-restart.service` — `podman start --all --filter
  restart-policy=always`, enabled at `default.target`; upstream
  `podman-restart.service` is used when the distribution already ships it.
- Lingering keeps all of it alive without a login session. The script prints
  `loginctl enable-linger <user>` and never runs it: it changes no account
  settings, and neither `--systemd` nor any other flag touches `linger`.

Check them with `systemctl --user list-timers 'warp-*'` and
`journalctl --user -u warp-keep-cold.service`.

## Known limits

- **The relay does not depend on the nodes.** The generated compose file has
  no `depends_on`: podman-compose would turn it into `--requires`, and podman
  then refuses to restart `warp-relay-app` while any node crash-loops
  (`Error: some dependencies of container … are not started: <warp-1>:
  container state improper`). Start order does not matter — the relay retries
  every node on its own.
- **Nodes need their device config first (microwarp only).** With
  `--node-engine=microwarp` a fresh stack has containers up and `warp=off`
  until `./register-node.sh N` succeeds; the readiness wait says so.
  warp-lite registers itself and is not affected.
- **Orphans.** Changing `COUNT` leaves containers from the old plan behind;
  `./setup_podman.sh --force` removes them first, and
  `podman-compose up -d --remove-orphans` covers manual runs.
- **`podman compose` is not used.** It dispatches to whichever provider is
  installed (docker-compose wins if present); the script calls
  `podman-compose` directly.
- **Healthchecks.** Compose healthchecks run. `warp-lite`'s Dockerfile
  `HEALTHCHECK` survives because the driver builds with `--format docker`; a
  plain `podman build` would warn `HEALTHCHECK is not supported for OCI image
  format and will be ignored`.
- **Registration is per volume.** Deleting a `warp-data-N` volume (including
  `--purge`) makes that node register a new device on the next start; Cloudflare
  may rate-limit a burst, which shows up as a restart loop with
  `failed to register device ... after 5 attempts`.
- **An offline uplink never burns a registration.** A dead uplink looks exactly
  like a dead peer: no handshake, no fresh egress. Before deleting a profile the
  entrypoint, `hard-reset-hunter.mjs` and keep-cold's tier 2 all probe the
  registration API; when it is out of reach the profile survives and the next
  start retries. `KEEP_COLD_API_PROBE=0` disables keep-cold's probe.
- **A stale profile re-registers itself.** A peer kept in `warp-data-N` can stop
  answering (Cloudflare drops long-idle devices). The node then waits
  `WARP_HANDSHAKE_TIMEOUT` (30 s) for the first handshake, deletes the profile
  and registers once more, so a dead peer costs one registration instead of a
  silent `warp=off` until the next keep-cold rotation.
