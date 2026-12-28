#!/usr/bin/env bash
# tests/stop-path-e2e.sh: emqx.service's stop path under MQTT load, really run (.github/workflows/stop-path-e2e.yml).
# For a throwaway GitHub-hosted runner only: it installs packages with sudo, enables linger for the runner's user and
# installs, restarts and upgrades the package there.
#
#   tests/stop-path-e2e.sh <phase> [args]
#
#   prep                      runner facts, packages (rootless podman 4.9.3), docker.io through a mirror (pinned digests)
#   userenv                   linger, the user manager and its bus, rootless podman
#   secrets                   generated throwaway values, masked line by line first; the package's three podman secrets
#   install <commit>          the package at <commit> from a clone of the public repository (the state before)
#   clients-start             8 clients of the package's MQTT user that keep reconnecting, and two probes
#   restarts <n> <label>      n restarts of emqx.service while the clients connect
#   a8-current-run            tests/smoke.sh of this checkout on the password lines that the restarts before left: with
#                             --since before them A8 must fail; without, A8 counts the current run and passes (WARN)
#   fix-arrives               remember the moment and the client counters before this checkout acts for the first time
#   upgrade-rollback          upgrade.sh of this checkout with a full smoke test that fails on purpose: the rollback path
#   upgrade-restart-refused   upgrade.sh of this checkout while systemd refuses every restart: the rollback cannot
#                             restart the broker either, so the broker that still runs must get its listeners back
#   upgrade <label> [cold]    upgrade.sh of this checkout (with --cold: the cold backup stops the broker under the unit
#                             that runs); it must succeed
#   frozen-restart            restart while the broker does not answer: the listener stop fails, the stop must not hang
#   uninstall-unit            uninstall.sh of this checkout while the package broker runs under emqx.service: it stops
#                             the listeners first, and the unit stop stops the broker
#   uninstall-foreign         a container named woow-emqx that no unit runs (a compose-era broker on a host without
#                             these units): uninstall.sh must leave its listeners open
#   baseline-upgrade          upgrade.sh of the installed commit again: before the fix, A8 fails on the old lines
#   assert-fixed | assert-baseline   the verdicts (counts only)
#   final                     stop the clients, summary, scrub every generated value from the results
#
# Environment: E2E_WORK (scratch directory of the run), E2E_REPO_URL (public repository of the commit to install).
# Nothing secret is printed: values are compared in-process by tests/stop_path_e2e.py, which prints counts only.
set -euo pipefail
# A throwaway GitHub-hosted runner only. This repository is checked out on the hosts it serves, and on such a host this
# script would install packages with sudo, change /etc and kernel settings, and restart, freeze and upgrade the broker.
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted ]]; then
  echo 'tests/stop-path-e2e.sh: for a throwaway GitHub-hosted runner only (GITHUB_ACTIONS=true and RUNNER_ENVIRONMENT=github-hosted); nothing was done' >&2
  exit 2
fi
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/.." && pwd -P)
WORK=${E2E_WORK:?set E2E_WORK to a scratch directory of the runner}
REPO_URL=${E2E_REPO_URL:-https://github.com/WOOWTECH/Woow_podman_emqx.git}
RES=$WORK/results
PRIV=$WORK/private
FROM=$WORK/from
STATUS=$WORK/clients-status.json
QDIR=$HOME/.config/containers/systemd
UNIT_FILE=$QDIR/emqx.container
LISTENER_STOP='emqx_listeners:stop_listener'

py() { python3 "$HERE/stop_path_e2e.py" "$@"; }
say() { printf '\n=== %s\n' "$*"; }
now() { date +%s.%6N; }
# check <phase> <name> <command...>: run the command, record PASS or FAIL with its output (scrubbed)
check() {
  local phase=$1 name=$2 out rc=0
  shift 2
  out=$("$@" 2>&1) || rc=$?
  py rec --res "$RES" --phase "$phase" --name "$name" --rc "$rc" --detail="$out" --private "$PRIV"
}
gate() { py gate --res "$RES" --phase "$1"; }
log_has() { grep -cF -- "$2" "$1"; } # log_has <file> <fixed string>: prints the number of lines, fails on none
log_lacks() { if grep -qF -- "$2" "$1"; then echo "found: $2"; return 1; fi; echo "absent: $2"; }
unit_has_listener_stop() { grep -F 'ExecStop=' "$UNIT_FILE" | grep -cF "$LISTENER_STOP"; }
unit_lacks_listener_stop() { if grep -qF "$LISTENER_STOP" "$UNIT_FILE"; then echo 'present'; return 1; fi; echo 'absent'; }
mqtt_user() { sed -n 's/^WOOW_EMQX_MQTT_USER=//p' "$HOME/.config/emqx/emqx.env" | tail -n 1; }
counter() { py status --file "$STATUS" --key "$1"; }
counter_is() { local v; v=$(counter "$1"); echo "$1 = $v"; test "$v" "$2" "$3"; } # counter_is <key> <test op> <n>
# container_pids: host PIDs of the broker container's processes, its PID 1 first, then every descendant
container_pids() {
  local queue p c
  queue=("$(podman container inspect --format '{{.State.Pid}}' woow-emqx 2>/dev/null)")
  while ((${#queue[@]})); do
    p=${queue[0]}
    queue=("${queue[@]:1}")
    [[ $p =~ ^[1-9][0-9]*$ ]] || continue
    echo "$p"
    while read -r c; do queue+=("$c"); done < <(pgrep -P "$p" || true)
  done
}
# freeze_broker: SIGSTOP every process of the broker container, sent from the host side through the rootless user
# namespace (inside the container the kernel drops a SIGSTOP sent to the namespace's PID 1, the Erlang VM). Prints
# pid, command and state of each process.
freeze_broker() {
  local pids p
  mapfile -t pids < <(container_pids)
  ((${#pids[@]})) || { echo 'no process of woow-emqx found'; return 1; }
  podman unshare kill -STOP "${pids[@]}" || echo "podman unshare kill failed ($?)"
  sleep 1
  for p in "${pids[@]}"; do
    printf '%s %s %s\n' "$p" "$(cat "/proc/$p/comm" 2>/dev/null)" "$(sed -n 's/^State:[[:space:]]*//p' "/proc/$p/status" 2>/dev/null)"
  done
}
# first_line_stopped <text>: print the text; its first line (the container's PID 1) is in state T (stopped)
first_line_stopped() { printf '%s\n' "$1"; head -n 1 <<<"$1" | grep -q 'T (stopped)'; }
mask_derived() { py mask woow-emqx-mqtt-bootstrap woow-emqx-ngrok-authtoken; }
container_id() { podman container inspect --format '{{.Id}}' woow-emqx 2>/dev/null || echo none; }
# broker_gone: no container named woow-emqx exists
broker_gone() {
  if podman container exists woow-emqx; then
    podman ps -a --filter 'name=^woow-emqx$' --format '{{.Names}} {{.Status}}'
    return 1
  fi
  echo 'no container woow-emqx'
}
# listeners_open: every enabled listener of woow-emqx runs, tcp:default among them; prints the running ones, then the
# enabled ones that do not run (emqx eval prints the term with ~p: whitespace is dropped before the comparison)
LISTENERS_EVAL='{[Id || {Id, #{running := true}} <- emqx_listeners:list()], [Id || {Id, #{enable := true, running := false}} <- emqx_listeners:list()]}.'
listeners_open() {
  local out flat
  out=$(timeout --kill-after=5 30 podman exec woow-emqx /opt/emqx/bin/emqx eval "$LISTENERS_EVAL" 2>&1) || { echo "$out"; return 1; }
  flat=$(tr -d '[:space:]' <<<"$out")
  echo "$flat"
  [[ $flat == "{["*"'tcp:default'"*"],[]}" ]]
}
# container_runs <id>: woow-emqx runs, and it is the container with that ID
container_runs() {
  local s
  s=$(podman container inspect --format '{{.State.Running}} {{.Id}}' woow-emqx 2>&1)
  echo "$s"
  [[ -n $1 && $s == "true $1" ]]
}
# no_unit_label: woow-emqx carries no PODMAN_SYSTEMD_UNIT label (no Quadlet unit runs it)
no_unit_label() {
  local l
  l=$(podman container inspect --format '{{index .Config.Labels "PODMAN_SYSTEMD_UNIT"}}' woow-emqx 2>&1)
  echo "PODMAN_SYSTEMD_UNIT=[$l]"
  [[ -z $l || $l == '<no value>' ]]
}
# wait_listeners_open <seconds>
wait_listeners_open() {
  local deadline=$((SECONDS + $1))
  while ((SECONDS < deadline)); do
    if listeners_open >/dev/null 2>&1; then listeners_open; return 0; fi
    sleep 2
  done
  echo "the listeners of woow-emqx are not all open after $1 s"
  listeners_open
}
# wait_healthy <seconds>: the broker's own healthcheck passes
wait_healthy() {
  local deadline=$((SECONDS + $1))
  while ((SECONDS < deadline)); do
    if podman healthcheck run woow-emqx >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  echo "woow-emqx not healthy after $1 s"
  return 1
}
# wait_logins_after <epoch> <seconds>: a package client logged in after that moment
wait_logins_after() {
  local deadline=$((SECONDS + $2)) last
  while ((SECONDS < deadline)); do
    last=$(counter package_last_ok)
    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)' "$last" "$1"; then return 0; fi
    sleep 0.5
  done
  echo "no login of the package clients after $1 within $2 s"
  return 1
}
elapsed() { python3 -c 'import sys; print(f"{float(sys.argv[2]) - float(sys.argv[1]):.1f}")' "$1" "$2"; }
# journald_suppressed: messages of emqx.service that journald dropped (rate limit); the counts are complete when 0
journald_suppressed() {
  local n
  n=$(sudo journalctl --no-pager -o cat -u systemd-journald.service 2>/dev/null | grep -cE 'Suppressed [0-9]+ messages from .*emqx' || true)
  printf '%s' "${n:-0}"
}
count() { # count <label> [since]
  py count --label "$1" --dir "$PRIV" --out "$RES/counts.jsonl" --since "${2:-0}" --suppressed "$(journald_suppressed)" \
    --status "$STATUS"
}
expect() { py expect --file "$RES/counts.jsonl" "$@"; } # expect --label L --key K --op OP --value N

# shellcheck disable=SC2016 # dpkg-query format
phase_prep() {
  mkdir -p "$RES" "$PRIV"
  chmod 700 "$PRIV"
  say 'runner facts'
  {
    printf 'os: %s\n' "$(lsb_release -ds)"
    printf 'kernel: %s\n' "$(uname -r)"
    printf 'cpus: %s\n' "$(nproc)"
    printf 'systemd: %s\n' "$(systemctl --version | head -n 1)"
    printf 'podman preinstalled: %s\n' "$(dpkg-query -W -f='${Version}' podman 2>/dev/null || echo none)"
  } | tee "$RES/runner-facts.txt"
  say 'docker.io pulls try mirror.gcr.io first (rate limits); every image of the package is pinned by digest'
  sudo mkdir -p /etc/containers/registries.conf.d
  sudo tee /etc/containers/registries.conf.d/50-e2e-docker-mirror.conf >/dev/null <<'EOF'
[[registry]]
prefix = "docker.io"
location = "docker.io"
[[registry.mirror]]
location = "mirror.gcr.io"
EOF
  say 'packages: rootless podman with netavark, the user bus'
  sudo apt-get update -q
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q podman dbus-user-session uidmap slirp4netns passt netavark \
    aardvark-dns fuse-overlayfs crun catatonit
  check prep 'podman 4.9 from the Ubuntu archive' bash -c "podman --version | tee /dev/stderr | grep -q ' 4\.9\.'"
  gate prep
}

phase_userenv() {
  local uid user i
  uid=$(id -u) user=$(id -un)
  if ! grep -q "^$user:" /etc/subuid || ! grep -q "^$user:" /etc/subgid; then
    sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$user"
  fi
  sudo loginctl enable-linger "$user"
  for i in $(seq 1 60); do
    [[ -S /run/user/$uid/systemd/private && -S /run/user/$uid/bus ]] && break
    if ((i == 30)); then
      XDG_RUNTIME_DIR=/run/user/$uid systemctl --user daemon-reload || true
      XDG_RUNTIME_DIR=/run/user/$uid systemctl --user start dbus.socket || true
    fi
    sleep 1
  done
  export XDG_RUNTIME_DIR=/run/user/$uid DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus
  if [[ -n ${GITHUB_ENV:-} ]]; then
    printf 'XDG_RUNTIME_DIR=%s\nDBUS_SESSION_BUS_ADDRESS=%s\n' "$XDG_RUNTIME_DIR" "$DBUS_SESSION_BUS_ADDRESS" >>"$GITHUB_ENV"
  fi
  check userenv 'the user manager runs with linger (private socket and user bus)' \
    test -S "/run/user/$uid/systemd/private" -a -S "/run/user/$uid/bus"
  check userenv 'systemctl --user answers' systemctl --user show -p Version --value
  podman system migrate >/dev/null 2>&1 || true
  if ! podman unshare true 2>/dev/null; then
    sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
  fi
  check userenv 'rootless podman creates a user namespace' podman unshare true
  check userenv 'podman runs rootless with netavark' bash -c \
    "podman info --format '{{.Version.Version}} rootless={{.Host.Security.Rootless}} network={{.Host.NetworkBackend}}' | tee /dev/stderr | grep -q 'rootless=true network=netavark'"
  check userenv 'the Quadlet user generator is present' test -x /usr/lib/systemd/user-generators/podman-user-generator
  gate userenv
}

package_secrets_exist() {
  local s
  for s in woow-emqx-mqtt-password woow-emqx-dashboard-password woow-emqx-node-cookie; do
    podman secret exists "$s" || return 1
    echo "$s exists"
  done
}

phase_secrets() {
  say 'generated throwaway values (masked before use); install.sh keeps existing secrets'
  py secrets --dir "$PRIV"
  check secrets 'the package secrets exist before the install' package_secrets_exist
  gate secrets
}

phase_install() {
  local commit=${1:?usage: install <commit>} rc=0
  say "the state before: the package at $commit"
  git clone --quiet "$REPO_URL" "$FROM"
  git -C "$FROM" -c advice.detachedHead=false checkout --quiet --detach "$commit"
  check install "checkout at $commit" test "$(git -C "$FROM" rev-parse HEAD)" = "$commit"
  (cd "$FROM" && scripts/install.sh --accept-defaults) >"$RES/install-before.log" 2>&1 || rc=$?
  mask_derived
  tail -n 25 "$RES/install-before.log"
  check install "install.sh at ${commit:0:12} with its smoke test" bash -c \
    "test $rc = 0 && grep -F 'is installed and healthy' '$RES/install-before.log'"
  check install 'the installed emqx.container has no listener stop (the state before)' unit_lacks_listener_stop
  gate install
}

phase_clients_start() {
  local i
  say 'MQTT clients: 6 log in and disconnect at once, 2 stay connected; a wrong-password probe and an anonymous probe'
  rm -f "$WORK/clients.stop"
  setsid nohup python3 "$HERE/stop_path_e2e.py" clients --dir "$PRIV" --user "$(mqtt_user)" --status "$STATUS" \
    --stop "$WORK/clients.stop" </dev/null >"$RES/clients.log" 2>&1 &
  for i in $(seq 1 60); do
    if [[ -s $STATUS ]] && (($(counter package_ok 2>/dev/null || echo 0) > 100)); then break; fi
    sleep 1
  done
  sleep 3
  check clients 'the package clients log in (CONNACK 0)' counter_is package_ok -gt 100
  check clients 'a wrong password is refused' counter_is wrong_password_refused -gt 0
  check clients 'a login without credentials is refused' counter_is anonymous_refused -gt 0
  check clients 'the running broker accepts no wrong password' counter_is wrong_password_accepted -eq 0
  check clients 'the running broker accepts no login without credentials' counter_is anonymous_accepted -eq 0
  gate clients
}

# one_restart <label>: systemctl --user restart emqx.service, then health and the clients' next login
one_restart() {
  local label=$1 t0 t1 t2 t3 rc=0 old new gap
  old=$(container_id)
  t0=$(now)
  systemctl --user restart emqx.service || rc=$?
  t1=$(now)
  wait_healthy 240 || true
  t2=$(now)
  wait_logins_after "$t1" 120 || true
  t3=$(now)
  new=$(container_id)
  gap=$(py gap --file "$STATUS" --from "$t0" --to "$t3")
  printf '{"label": "%s", "rc": %s, "restart_s": %s, "healthy_s": %s, "back_s": %s, "gap_s": %s}\n' "$label" "$rc" \
    "$(elapsed "$t0" "$t1")" "$(elapsed "$t0" "$t2")" "$(elapsed "$t0" "$t3")" "$gap" >>"$RES/restarts.jsonl"
  check restarts "$label: systemctl --user restart emqx.service succeeded ($(elapsed "$t0" "$t1") s)" test "$rc" = 0
  check restarts "$label: a new broker container runs" test "$old" != "$new"
  check restarts "$label: the broker is healthy again" wait_healthy 5
  check restarts "$label: the clients log in again" wait_logins_after "$t1" 5
}

phase_restarts() {
  local n=${1:?usage: restarts <n> <label>} label=${2:?usage: restarts <n> <label>} i t
  t=$(now)
  printf '%s\n' "$t" >"$WORK/restarts-$label.since"
  for i in $(seq 1 "$n"); do
    say "restart $i of $n ($label) while the clients connect"
    one_restart "$label-$i"
    sleep 5
  done
  count "restarts-$label" "$t"
  gate restarts
}

# a8-current-run: A8 of this checkout's tests/smoke.sh on the real password lines that the restarts under the unit
# before the fix left (the state before; smoke.sh only reads, apart from its MQTT client containers). With --since
# before those restarts the lines are in A8's window and must fail it: the FAIL path, on real leak lines. Without
# --since A8 counts the current broker run: it passes, and the lines of the earlier runs are a WARN.
phase_a8_current_run() {
  local since rc_since=0 rc_plain=0
  since=$(cat "$WORK/restarts-before.since")
  say "tests/smoke.sh of this checkout on the journal that the restarts before the fix left (--since $since, then without)"
  "$REPO/tests/smoke.sh" --since "$since" >"$RES/smoke-a8-since.log" 2>&1 || rc_since=$?
  "$REPO/tests/smoke.sh" >"$RES/smoke-a8-current.log" 2>&1 || rc_plain=$?
  grep -hE '^(PASS|FAIL|WARN) A8 ' "$RES/smoke-a8-since.log" "$RES/smoke-a8-current.log" || true
  check a8 'the restarts under the unit before the fix left journal entries with the MQTT password' \
    expect --label restarts-before --key journal_mqtt-password --op gt --value 0
  check a8 "smoke.sh --since (before those restarts) fails A8 on them (smoke.sh rc $rc_since)" bash -c \
    "test $rc_since != 0 && grep -F 'FAIL A8 the MQTT password appears in podman inspect, the emqx.service journal since' '$RES/smoke-a8-since.log'"
  check a8 "smoke.sh without --since passes A8 on the current broker run (smoke.sh rc $rc_plain)" \
    log_has "$RES/smoke-a8-current.log" 'PASS A8 no secret in the emqx.service journal since'
  check a8 'and reports the lines of the earlier runs as a WARN' \
    log_has "$RES/smoke-a8-current.log" 'WARN A8 a password appears in the emqx.service journal of an earlier broker run'
  check a8 'smoke.sh without --since does not fail A8' log_lacks "$RES/smoke-a8-current.log" 'FAIL A8'
  gate a8
}

phase_fix_arrives() {
  now >"$WORK/fix-arrived"
  say "this checkout acts from $(cat "$WORK/fix-arrived") on"
}

phase_upgrade_rollback() {
  local dir=$WORK/pr-forced t rc=0
  say "upgrade.sh of this checkout, whose full smoke test fails on purpose: the rollback restarts the saved units"
  rm -rf "$dir"
  cp -a "$REPO" "$dir"
  cat >"$dir/tests/smoke.sh" <<EOF
#!/usr/bin/env bash
# e2e: the full smoke test fails on purpose, so that upgrade.sh rolls back; the rollback's --quick check is the real one.
for a in "\$@"; do [[ \$a == --quick ]] && exec "$REPO/tests/smoke.sh" "\$@"; done
echo 'FAIL e2e: the full smoke test fails on purpose (rollback test)'
exit 1
EOF
  chmod +x "$dir/tests/smoke.sh"
  t=$(now)
  (cd "$dir" && scripts/upgrade.sh) >"$RES/upgrade-rollback.log" 2>&1 || rc=$?
  mask_derived
  tail -n 30 "$RES/upgrade-rollback.log"
  check rollback 'upgrade.sh failed and rolled back to the previous version' bash -c \
    "test $rc != 0 && grep -F 'upgrade failed and was rolled back; the previous version is running again' '$RES/upgrade-rollback.log'"
  check rollback 'the rollback stopped the MQTT listeners before it restarted the saved units' \
    log_has "$RES/upgrade-rollback.log" 'stopped the MQTT listeners of woow-emqx first'
  check rollback 'the saved emqx.container is back (no listener stop of its own)' unit_lacks_listener_stop
  check rollback 'the broker is healthy after the rollback' wait_healthy 120
  check rollback 'the clients log in after the rollback' wait_logins_after "$(now)" 60
  count rollback "$t"
  check rollback 'no journal entry holds the MQTT password since this upgrade started' \
    expect --label rollback --key journal_mqtt-password --op eq --value 0
  check rollback 'no journal entry holds the probe'"'"'s wrong password since this upgrade started' \
    expect --label rollback --key journal_wrong-password --op eq --value 0
  gate rollback
}

# upgrade-restart-refused: upgrade.sh of this checkout while systemd refuses every restart (a systemctl stand-in first
# on PATH, for upgrade.sh and its children only). install.sh cannot restart the broker, so the upgrade fails; the
# rollback puts the saved units back, stops the listeners and cannot restart the broker either. The broker that still
# runs must get its listeners back and serve its clients, and upgrade.sh must say what happened.
phase_upgrade_restart_refused() {
  local shim=$WORK/refuse-restart t rc=0 old new
  say 'upgrade.sh of this checkout while every systemctl restart is refused: the rollback cannot restart the broker'
  mkdir -p "$shim"
  cat >"$shim/systemctl" <<'EOF'
#!/usr/bin/env bash
# e2e stand-in: every restart is refused; everything else goes to the real systemctl
for a in "$@"; do
  if [[ $a == restart ]]; then echo 'e2e: systemctl restart refused on purpose' >&2; exit 1; fi
done
exec /usr/bin/systemctl "$@"
EOF
  chmod +x "$shim/systemctl"
  old=$(container_id)
  t=$(now)
  (cd "$REPO" && PATH="$shim:$PATH" scripts/upgrade.sh) >"$RES/upgrade-restart-refused.log" 2>&1 || rc=$?
  new=$(container_id)
  mask_derived
  tail -n 30 "$RES/upgrade-restart-refused.log"
  check refused 'upgrade.sh failed: install.sh could not restart the broker' bash -c \
    "test $rc != 0 && grep -F 'restart failed' '$RES/upgrade-restart-refused.log'"
  check refused 'the rollback stopped the MQTT listeners before its restart' \
    log_has "$RES/upgrade-restart-refused.log" 'stopped the MQTT listeners of woow-emqx first'
  check refused 'the broker that still runs got its MQTT listeners back' \
    log_has "$RES/upgrade-restart-refused.log" 'woow-emqx was not stopped: it still runs, and its MQTT listeners are open again'
  check refused 'upgrade.sh says that the rollback could not restart the broker' \
    log_has "$RES/upgrade-restart-refused.log" 'upgrade failed, and the rollback could not restart the broker'
  check refused 'upgrade.sh does not claim a rollback' \
    log_lacks "$RES/upgrade-restart-refused.log" 'the previous version is running again'
  check refused 'the same broker container still runs' test "$old" = "$new"
  check refused 'the saved emqx.container is back (no listener stop of its own)' unit_lacks_listener_stop
  check refused 'the clients log in again: the listeners serve' wait_logins_after "$(now)" 60
  check refused 'the broker is healthy' wait_healthy 60
  count refused "$t"
  check refused 'no journal entry holds the MQTT password since this upgrade started' \
    expect --label refused --key journal_mqtt-password --op eq --value 0
  gate refused
}

phase_upgrade() {
  local label=${1:?usage: upgrade <label> [cold]} mode=${2:-hot} t rc=0 earlier=0 data
  local -a args=()
  case $mode in hot) ;; cold) args=(--cold) ;; *) echo "upgrade: unknown mode $mode (hot or cold)" >&2; return 2 ;; esac
  say "upgrade.sh ${args[*]} of this checkout ($label)"
  # Password lines that earlier broker runs left in the journal (the state before wrote them under load).
  py count --label "earlier-$label" --dir "$PRIV" --out "$WORK/counts-earlier.jsonl" >/dev/null
  if py expect --file "$WORK/counts-earlier.jsonl" --label "earlier-$label" --key journal_mqtt-password --op gt --value 0; then
    earlier=1
  fi
  t=$(now)
  (cd "$REPO" && scripts/upgrade.sh "${args[@]}") >"$RES/upgrade-$label.log" 2>&1 || rc=$?
  mask_derived
  tail -n 30 "$RES/upgrade-$label.log"
  check "upgrade-$label" 'upgrade.sh succeeded (no rollback)' bash -c \
    "test $rc = 0 && grep -F 'upgrade complete' '$RES/upgrade-$label.log'"
  check "upgrade-$label" 'no rollback' log_lacks "$RES/upgrade-$label.log" 'rolling back'
  if [[ $mode == cold ]]; then
    check "upgrade-$label" 'the cold backup stopped the MQTT listeners before it stopped the broker' \
      log_has "$RES/upgrade-$label.log" 'backup.sh: stopped the MQTT listeners of woow-emqx first'
    data=$(sed -n 's/^upgrade.sh: pre-upgrade data backup: //p' "$RES/upgrade-$label.log" | tail -n 1)
    check "upgrade-$label" 'the cold backup holds a copy of the data volume' bash -c \
      "test -n '$data' && ls '$data'/woow_emqx_data-*.tar"
  fi
  check "upgrade-$label" 'A8 passed on the journal since this upgrade started' \
    log_has "$RES/upgrade-$label.log" 'PASS A8 no secret in the emqx.service journal since'
  if ((earlier)); then
    check "upgrade-$label" 'the password lines of earlier broker runs are a WARN, not a failure' \
      log_has "$RES/upgrade-$label.log" 'WARN A8 a password appears in the emqx.service journal of an earlier broker run'
  fi
  check "upgrade-$label" 'the installed emqx.container stops the listeners first' unit_has_listener_stop
  check "upgrade-$label" 'the broker is healthy' wait_healthy 120
  check "upgrade-$label" 'the clients log in' wait_logins_after "$(now)" 60
  count "upgrade-$label" "$t"
  check "upgrade-$label" 'no journal entry holds the MQTT password since this upgrade started' \
    expect --label "upgrade-$label" --key journal_mqtt-password --op eq --value 0
  gate "upgrade-$label"
}

# frozen-restart: SIGSTOP the broker's Erlang VM, then restart. The listener stop cannot reach the node and fails or
# times out; the stop must still finish (ExecStop=-, bounded) and the next broker must come up.
phase_frozen_restart() {
  local t0 t1 rc=0 frozen old new
  say 'restart while the broker does not answer (every process of its container is stopped with SIGSTOP)'
  old=$(container_id)
  frozen=$(freeze_broker 2>&1 || true)
  check frozen 'every process of the broker container is stopped (SIGSTOP), its PID 1 first' first_line_stopped "$frozen"
  gate frozen
  t0=$(now)
  timeout 300 systemctl --user restart emqx.service || rc=$?
  t1=$(now)
  new=$(container_id)
  printf '{"label": "frozen", "rc": %s, "restart_s": %s, "healthy_s": null, "back_s": null, "gap_s": null}\n' "$rc" \
    "$(elapsed "$t0" "$t1")" >>"$RES/restarts.jsonl"
  check frozen "systemctl --user restart finished ($(elapsed "$t0" "$t1") s) and succeeded" test "$rc" = 0
  check frozen 'the restart took less than 150 s (the listener stop is bounded)' python3 -c \
    'import sys; d = float(sys.argv[2]) - float(sys.argv[1]); print(f"{d:.1f} s"); sys.exit(0 if d < 150 else 1)' "$t0" "$t1"
  check frozen 'a new broker container runs' test "$old" != "$new"
  check frozen 'the new broker is healthy' wait_healthy 240
  check frozen 'the clients log in again' wait_logins_after "$t1" 120
  count frozen "$t0"
  check frozen 'the listener stop of the unit did not succeed this time (no result line)' \
    expect --label frozen --key listener_stops_by_the_unit --op eq --value 0
  check frozen 'the stop still finished within its bounds (listener stop 25 s + podman stop 30 s + slack)' \
    expect --label frozen --key stop_s_max --op le --value 70
  gate frozen
}

# uninstall-unit: uninstall.sh of this checkout while the package broker runs under emqx.service and the clients
# connect. Its unit stop stops this package's broker, so it stops the listeners first; the stop works, so nothing opens
# them again.
phase_uninstall_unit() {
  local t rc=0
  say 'uninstall.sh of this checkout while the package broker runs under emqx.service and the clients connect'
  t=$(now)
  (cd "$REPO" && scripts/uninstall.sh) >"$RES/uninstall-unit.log" 2>&1 || rc=$?
  mask_derived
  tail -n 30 "$RES/uninstall-unit.log"
  check uninstall-unit "uninstall.sh succeeded (rc $rc)" test "$rc" = 0
  check uninstall-unit 'it stopped the MQTT listeners of the package broker first' \
    log_has "$RES/uninstall-unit.log" 'uninstall.sh: stopped the MQTT listeners of woow-emqx first'
  check uninstall-unit 'it did not open them again (the unit stop stopped the broker)' \
    log_lacks "$RES/uninstall-unit.log" 'open again'
  check uninstall-unit 'the broker container is gone' broker_gone
  check uninstall-unit 'emqx.container is removed' test ! -e "$UNIT_FILE"
  count uninstall-unit "$t"
  check uninstall-unit 'the unit stopped once' expect --label uninstall-unit --key stops --op eq --value 1
  check uninstall-unit 'no journal entry holds the MQTT password since the uninstall started' \
    expect --label uninstall-unit --key journal_mqtt-password --op eq --value 0
  check uninstall-unit 'no login with a wrong password or without credentials accepted while the broker stopped' \
    expect --label uninstall-unit --key probe_accepted_in_stops --op eq --value 0
  gate uninstall-unit
}

# uninstall-foreign: a container named woow-emqx that no unit of this package runs, on a host without these units (a
# compose-era broker; the package's own image, its default configuration, no published port): uninstall.sh must leave
# its listeners open and the container running. Before this checkout, uninstall.sh stopped them and never gave them
# back.
phase_uninstall_foreign() {
  local image id rc=0
  image=$(sed -n 's/^Image=//p' "$REPO/quadlet/emqx.container")
  say "a broker container named woow-emqx outside any unit ($image), then uninstall.sh of this checkout"
  check uninstall-foreign 'no unit of this package is installed' test ! -e "$UNIT_FILE"
  id=$(podman run -d --name woow-emqx "$image" 2>"$RES/uninstall-foreign-run.log") || true
  check uninstall-foreign 'the broker container runs' container_runs "$id"
  check uninstall-foreign 'no unit runs it (no PODMAN_SYSTEMD_UNIT label)' no_unit_label
  check uninstall-foreign 'its MQTT listeners open' wait_listeners_open 180
  gate uninstall-foreign
  (cd "$REPO" && scripts/uninstall.sh) >"$RES/uninstall-foreign.log" 2>&1 || rc=$?
  tail -n 30 "$RES/uninstall-foreign.log"
  check uninstall-foreign "uninstall.sh succeeded (rc $rc)" test "$rc" = 0
  check uninstall-foreign 'it did not touch the listeners' log_lacks "$RES/uninstall-foreign.log" 'MQTT listeners'
  check uninstall-foreign 'the same container still runs' container_runs "$id"
  check uninstall-foreign 'its MQTT listeners are all still open' listeners_open
  podman rm -f -t 10 woow-emqx >/dev/null 2>&1 || true
  gate uninstall-foreign
}

phase_baseline_upgrade() {
  local rc=0
  say 'upgrade.sh of the installed commit again, after the restarts (before the fix: A8 counts the whole journal)'
  (cd "$FROM" && scripts/upgrade.sh) >"$RES/upgrade-baseline.log" 2>&1 || rc=$?
  mask_derived
  tail -n 30 "$RES/upgrade-baseline.log"
  printf '%s\n' "$rc" >"$WORK/baseline-upgrade.rc"
  check baseline-upgrade 'the broker is healthy afterwards' wait_healthy 240
  gate baseline-upgrade
}

phase_assert_baseline() {
  local rc
  say 'verdict: the commit before the fix, under the same load'
  count baseline-end
  check baseline 'the defect reproduces: journal entries with the MQTT password after the restarts' \
    expect --label restarts-baseline --key journal_mqtt-password --op gt --value 0
  check baseline 'they are crash lines of the authentication hook' \
    expect --label restarts-baseline --key authn_crash_lines --op gt --value 0
  rc=$(cat "$WORK/baseline-upgrade.rc")
  check baseline 'upgrade.sh of the same commit then fails A8 on those lines and rolls back' bash -c \
    "test $rc != 0 && grep -F 'FAIL A8 the MQTT password appears in' '$RES/upgrade-baseline.log' && grep -F 'upgrade failed and was rolled back' '$RES/upgrade-baseline.log'"
  check baseline 'journald suppressed no message of emqx.service (the counts are complete)' \
    expect --label baseline-end --key journald_suppressed --op eq --value 0
  info_accepted baseline-end
  gate baseline
}

# info_accepted <count label>: logins with a wrong password or without credentials that the broker accepted, by when
# (recorded, not judged: the start window is EMQX's own boot order, outside this change)
info_accepted() {
  local w a by
  w=$(counter wrong_password_accepted) a=$(counter anonymous_accepted)
  by=$(python3 - "$RES/counts.jsonl" "$1" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if json.loads(line)['label'] == sys.argv[2]]
c = rows[-1]
print(f"{c['probe_accepted_in_stops']} while the broker stopped, {c['probe_accepted_in_starts']} while it started "
      f"(listeners open before every application is up: {c['starts']} starts, median {c['start_window_s_median']} s, "
      f"max {c['start_window_s_max']} s), {c['probe_accepted_elsewhere']} elsewhere")
PY
)
  py rec --res "$RES" --phase info --name "logins that must fail but were accepted ($1): wrong password $w and without credentials $a in the whole run; $by" --rc 0
}

container_log_clean() {
  expect --label since-fix --key container_log_mqtt-password --op eq --value 0 &&
    expect --label since-fix --key container_log_wrong-password --op eq --value 0
}

phase_assert_fixed() {
  local t
  t=$(cat "$WORK/fix-arrived")
  say "verdict: since this checkout acted for the first time ($t)"
  count since-fix "$t"
  count whole-run
  check fixed 'no journal entry holds the MQTT password since the fix arrived' \
    expect --label since-fix --key journal_mqtt-password --op eq --value 0
  check fixed 'no journal entry holds the probe'"'"'s wrong password since the fix arrived' \
    expect --label since-fix --key journal_wrong-password --op eq --value 0
  check fixed 'no journal entry holds the dashboard password since the fix arrived' \
    expect --label since-fix --key journal_dashboard-password --op eq --value 0
  check fixed 'no crash line of the authentication hook since the fix arrived' \
    expect --label since-fix --key authn_crash_lines --op eq --value 0
  check fixed 'the current container log holds no generated password' container_log_clean
  check fixed 'the unit stopped the listeners first in at least 7 stops (upgrade, rollback test, 5 restarts)' \
    expect --label since-fix --key listener_stops_by_the_unit --op ge --value 7
  check fixed 'no login with a wrong password or without credentials accepted while the broker stopped' \
    expect --label since-fix --key probe_accepted_in_stops --op eq --value 0
  check fixed 'journald suppressed no message of emqx.service (the counts are complete)' \
    expect --label whole-run --key journald_suppressed --op eq --value 0
  info_accepted since-fix
  gate fixed
}

phase_final() {
  mkdir -p "$RES" "$PRIV"
  touch "$WORK/clients.stop"
  sleep 3
  [[ ! -f $STATUS ]] || cp "$STATUS" "$RES/clients-status.json"
  {
    podman ps -a --format '{{.Names}} {{.Image}} {{.Status}}' 2>&1
    systemctl --user show -p ActiveState -p SubState -p NRestarts -p InactiveExitTimestamp emqx.service 2>&1
  } >"$RES/state.txt" || true
  cp "$UNIT_FILE" "$RES/emqx.container.installed" 2>/dev/null || true
  say 'results are scrubbed of every generated value before upload (journals are not uploaded)'
  py scrub --dir "$RES" --private "$PRIV"
  py summary --res "$RES" --job "${E2E_JOB:-stop-path}" --run-url "${RUN_URL:-}" --step-summary "${GITHUB_STEP_SUMMARY:-}"
}

main() {
  local phase=${1:?usage: tests/stop-path-e2e.sh <phase> [args]}
  shift
  mkdir -p "$RES" "$PRIV"
  chmod 700 "$PRIV"
  case $phase in
    prep | userenv | secrets | install | restarts | upgrade | final) "phase_$phase" "$@" ;;
    clients-start) phase_clients_start ;;
    a8-current-run) phase_a8_current_run ;;
    fix-arrives) phase_fix_arrives ;;
    upgrade-rollback) phase_upgrade_rollback ;;
    upgrade-restart-refused) phase_upgrade_restart_refused ;;
    frozen-restart) phase_frozen_restart ;;
    uninstall-unit) phase_uninstall_unit ;;
    uninstall-foreign) phase_uninstall_foreign ;;
    baseline-upgrade) phase_baseline_upgrade ;;
    assert-fixed) phase_assert_fixed ;;
    assert-baseline) phase_assert_baseline ;;
    *) echo "unknown phase $phase" >&2; exit 2 ;;
  esac
}
main "$@"
