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
#   clients-start             8 clients of the package's MQTT user that keep reconnecting, and two probes; a retained
#                             message and a persistent session of the package user
#   restarts <n> <label>      n restarts of emqx.service while the clients connect. Under a unit with the start gate
#                             each restart must open the MQTT listeners through it, accept no login with a wrong
#                             password or without credentials, and bring back all 8 clients, the dashboard login, the
#                             healthcheck and the retained message; before it, the accepted logins are recorded
#   a8-current-run            tests/smoke.sh of this checkout on the password lines that the restarts before left: with
#                             --since before them A8 must fail; without, A8 counts the current run and passes (WARN)
#   fix-arrives               remember the moment and the client counters before this checkout acts for the first time
#   upgrade-rollback          upgrade.sh of this checkout with a full smoke test that fails on purpose: the rollback path
#   upgrade-restart-refused   upgrade.sh of this checkout while systemd refuses every restart: the rollback cannot
#                             restart the broker either, so the broker that still runs must get its listeners back
#   upgrade <label> [cold]    upgrade.sh of this checkout (with --cold: the cold backup stops the broker under the unit
#                             that runs and leaves it stopped, and the broker starts again only under the new unit,
#                             through the start gate); it must succeed
#   frozen-restart            restart while the broker does not answer: the listener stop fails, the stop must not hang
#   settings-apply            a runtime setting changed through scripts/settings.py (what the Cockpit page runs) and
#                             back: each run restarts the broker through the start gate and succeeds
#   gate-fails                the start gate cannot open the listeners in time (a drop-in sets its bound to 1 s): the
#                             start fails visibly, the listeners stay closed, systemd starts it again; without the
#                             drop-in the next restart opens them
#   stop-while-activating     a stop while emqx.service is still activating (a drop-in holds it in ExecStartPost=
#                             before the start gate): systemd skips ExecStop=; recorded how long the stop takes; no
#                             login that must fail accepted, no password in the journal, the container removed; then
#                             a start through the gate
#   stop-after-open <variant> stops right after the start gate opened the MQTT listeners, before emqx.service is active
#                             (a drop-in adds ExecStartPost=/usr/bin/sleep after the gate, so that the unit stays
#                             activating with the listeners open): at 0, 0.5, 1, 2 and 4 s after the open was seen, 2
#                             stops each, while the clients connect. systemd skips ExecStop= then and EMQX gets SIGTERM
#                             with its listeners open. Counted per stop: password copies in the journal and in the
#                             stopped container's own log (captured with podman logs -f while it ran), crash lines,
#                             accepted logins that must fail, lines of the gate's SIGTERM hook and of EMQX's own
#                             SIGTERM handler. variant before: the gate of GATE_BEFORE_HOOK (no SIGTERM hook): the
#                             defect must reproduce; fixed: this checkout's gate: no copy, and the hook stopped the
#                             listeners at every stop, before EMQX's own handler spoke. Then a start through this
#                             checkout's gate without the drop-in.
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
GATE_LINE='ExecStartPost=/usr/bin/bash %h/.config/emqx/listener-gate.sh'
GATE_DROPIN=$HOME/.config/systemd/user/emqx.service.d/e2e-gate-fails.conf
SLOW_DROPIN=$HOME/.config/systemd/user/emqx.service.d/e2e-stop-while-activating.conf
SESSION_ID=e2e-session-0
OPEN_DROPIN=$HOME/.config/systemd/user/emqx.service.d/e2e-stop-after-open.conf
GATE_FILE=$HOME/.config/emqx/listener-gate.sh
# the start gate without the SIGTERM hook: the accepted gate of pull request #23 (merge c00b752, tree of f7ed15c),
# read from the clone of the public repository ($FROM)
GATE_BEFORE_HOOK=c00b752343b779c72787b9efacea2608a51a8bf5
STOP_AFTER_OPEN_OFFSETS='0 0.5 1 2 4'
STOP_AFTER_OPEN_REPS=2
STOP_AFTER_OPEN_HOLD=10
GATE_OPENED_TEXT='listener-gate: authentication and authorization are ready: opened the MQTT listeners'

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
unit_has_gate() { grep -cxF -- "$GATE_LINE" "$UNIT_FILE"; }
unit_lacks_gate() { if grep -qF 'listener-gate' "$UNIT_FILE"; then echo 'present'; return 1; fi; echo 'absent'; }
# unit_is_before: the installed emqx.container is the one that the install of the state before put there
unit_is_before() {
  local s
  s=$(sha256sum "$UNIT_FILE" | cut -d' ' -f1)
  echo "emqx.container $s"
  [[ $s == "$(cat "$WORK/unit-before.sha256")" ]]
}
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
# accepted_now: logins with a wrong password or without credentials that the broker accepted so far (the probes'
# counters, not capped)
accepted_now() { echo $(($(counter wrong_password_accepted) + $(counter anonymous_accepted))); }
# accepted_since <n>: no login that must fail was accepted since accepted_now printed n
accepted_since() {
  local n
  n=$(accepted_now)
  echo "logins with a wrong password or without credentials accepted since then: $((n - $1))"
  ((n == $1))
}
# wait_clients_back <epoch> <seconds>: every package client (6 that churn, 2 that stay connected) logged in after it
wait_clients_back() {
  local deadline=$((SECONDS + $2))
  while ((SECONDS < deadline)); do
    if py clients-back --file "$STATUS" --after "$1" >/dev/null 2>&1; then break; fi
    sleep 1
  done
  py clients-back --file "$STATUS" --after "$1"
}
# outage_began <from> <to>: when the longest gap between two package logins in [from, to] began (the last login
# before the listeners closed); <from> when there is none
outage_began() {
  local b
  b=$(py gap --file "$STATUS" --from "$1" --to "$2" --start)
  printf '%s' "${b:-$1}"
}
dashboard_login() {
  local port
  port=$(sed -n 's/^WOOW_EMQX_PORT_DASHBOARD=//p' "$HOME/.config/emqx/emqx.env" | tail -n 1)
  py dashboard --dir "$PRIV" --url "http://127.0.0.1:${port:-18083}"
}
mqtt() { local cmd=$1; shift; py "$cmd" --dir "$PRIV" --user "$(mqtt_user)" "$@"; }
retained_intact() { mqtt retain-check --topic "$(mqtt_user)/e2e/retained" --payload "$(cat "$WORK/retained.payload")"; }
# session_round <tag>: a persistent session (clean session off, QoS 1 subscription) goes offline, a QoS 1 message is
# published for it, it comes back: the session is still there and gets the message (no restart in between)
session_round() {
  local topic
  topic="$(mqtt_user)/e2e/session"
  mqtt session-create --client-id "$SESSION_ID" --topic "$topic" &&
    mqtt session-publish --topic "$topic" --payload "round-$1" &&
    mqtt session-check --client-id "$SESSION_ID" --topic "$topic" --payload "round-$1"
}
# session_offline <tag>: a persistent session offline with a QoS 1 message queued for it (looked for after a restart)
session_offline() {
  local topic
  topic="$(mqtt_user)/e2e/session"
  mqtt session-create --client-id "$SESSION_ID" --topic "$topic" &&
    mqtt session-publish --topic "$topic" --payload "across-$1"
}
# session_after_restart <tag>: what a restart left of that session; recorded (EMQX 5.8.9 keeps sessions in memory)
session_after_restart() {
  local out
  out=$(mqtt session-check --client-id "$SESSION_ID" --topic "$(mqtt_user)/e2e/session" --payload "across-$1" 2>&1 |
    tail -n 1 || true)
  printf '%s\n' "${out#persistent session "$SESSION_ID": }" >"$WORK/session-across-$1"
  py rec --res "$RES" --phase info --name "persistent session across a restart ($1): $out" --rc 0
}
same_text() { printf '%s: %s\n%s: %s\n' "${1##*/}" "$(cat "$1")" "${2##*/}" "$(cat "$2")"; cmp -s "$1" "$2"; }
# journald_suppressed: messages of emqx.service that journald dropped (rate limit); the counts are complete when 0
journald_suppressed() {
  local n
  n=$(sudo journalctl --no-pager -o cat -u systemd-journald.service 2>/dev/null | grep -cE 'Suppressed [0-9]+ messages from .*emqx' || true)
  printf '%s' "${n:-0}"
}
count() { # count <label> [since] [container log capture]
  py count --label "$1" --dir "$PRIV" --out "$RES/counts.jsonl" --since "${2:-0}" --suppressed "$(journald_suppressed)" \
    --status "$STATUS" ${3:+--container-log "$3"}
}
expect() { py expect --file "$RES/counts.jsonl" "$@"; } # expect --label L --key K --op OP --value N
# gate_idle <label>: in that count the start gate neither opened the listeners nor failed
gate_idle() {
  expect --label "$1" --key gate_opens --op eq --value 0 && expect --label "$1" --key gate_errors --op eq --value 0
}
# unit_state: emqx.service's ActiveState/SubState, e.g. activating/start-post
unit_state() {
  printf '%s/%s' "$(systemctl --user show -p ActiveState --value emqx.service)" \
    "$(systemctl --user show -p SubState --value emqx.service)"
}
is_state() { local s; s=$(unit_state); echo "emqx.service: $s"; [[ $s == "$1" ]]; }
# no_bare_result_since <epoch>: no journal line of emqx.service since then is just "[]", what the unit's listener stop
# (ExecStop=) prints when no listener runs
no_bare_result_since() {
  local n
  n=$(journalctl --user -u emqx.service --since "@${1%.*}" -o cat --no-pager 2>/dev/null | grep -cxF '[]' || true)
  echo "journal lines that are just [] since then: ${n:-0}"
  [[ ${n:-0} == 0 ]]
}
# broker_running: the container woow-emqx runs
broker_running() {
  local s
  s=$(podman container inspect --format '{{.State.Running}}' woow-emqx 2>&1)
  echo "woow-emqx running: $s"
  [[ $s == true ]]
}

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
  sha256sum "$UNIT_FILE" | cut -d' ' -f1 >"$WORK/unit-before.sha256"
  if [[ ${E2E_BEFORE_STOPS_LISTENERS:-0} == 1 ]]; then
    check install 'the installed emqx.container stops the listeners first (the state before)' unit_has_listener_stop
  else
    check install 'the installed emqx.container has no listener stop (the state before)' unit_lacks_listener_stop
  fi
  check install 'the installed emqx.container has no start gate (the state before)' unit_lacks_gate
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
  say 'a retained message and a persistent session of the package user (MQTT 3.1.1, QoS 1)'
  printf 'e2e-retained-%s\n' "$(date +%s)" >"$WORK/retained.payload"
  check clients 'a retained message is published' mqtt retain-set --topic "$(mqtt_user)/e2e/retained" \
    --payload "$(cat "$WORK/retained.payload")"
  check clients 'a new client gets the retained message' retained_intact
  check clients 'a persistent session gets the message queued while it was offline' session_round before
  gate clients
}

# one_restart <label>: systemctl --user restart emqx.service, then health and the clients' next login. Under a unit
# with the start gate also: the gate opened the listeners, no login that must fail was accepted, all 8 clients, the
# dashboard login and the retained message are back. Without it the accepted logins of the restart are recorded.
one_restart() {
  local label=$1 t0 t1 t2 t3 rc=0 old new gap gated=0 acc0
  unit_has_gate >/dev/null && gated=1
  old=$(container_id)
  acc0=$(accepted_now)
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
  sleep 2
  count "$label" "$t0" >/dev/null
  if ((gated)); then
    check restarts "$label: the start gate opened the MQTT listeners" expect --label "$label" --key gate_opens --op eq --value 1
    check restarts "$label: no MQTT listener opened while the broker booted" \
      expect --label "$label" --key starts --op eq --value 0
    check restarts "$label: no login with a wrong password or without credentials accepted" accepted_since "$acc0"
    check restarts "$label: all 8 package clients log in again" wait_clients_back "$(outage_began "$t0" "$t3")" 60
    check restarts "$label: the dashboard login works" dashboard_login
    check restarts "$label: the retained message is intact" retained_intact
  else
    py rec --res "$RES" --phase info --name "$label (no start gate): $(accepted_since "$acc0" | sed 's/since then/in this restart/')" --rc 0
  fi
}

phase_restarts() {
  local n=${1:?usage: restarts <n> <label>} label=${2:?usage: restarts <n> <label>} i t
  t=$(now)
  printf '%s\n' "$t" >"$WORK/restarts-$label.since"
  session_offline "$label" >/dev/null 2>&1 || echo "could not leave a persistent session offline before the restarts"
  for i in $(seq 1 "$n"); do
    say "restart $i of $n ($label) while the clients connect"
    one_restart "$label-$i"
    ((i > 1)) || session_after_restart "$label"
    sleep 5
  done
  count "restarts-$label" "$t"
  if [[ $label == before ]]; then
    # the "before" of the start gate: the same probes, the unit of the state before (judged in assert-fixed)
    check before 'before the start gate: logins with a wrong password or without credentials were accepted while the broker started' \
      expect --label restarts-before --key probe_accepted_in_starts --op gt --value 0
  fi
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
  check rollback 'the saved emqx.container is back (the one of the state before)' unit_is_before
  check rollback 'the rollback removed the start gate that the failed upgrade installed' \
    test ! -e "$HOME/.config/emqx/listener-gate.sh"
  check rollback 'the broker is healthy after the rollback' wait_healthy 120
  check rollback 'the clients log in after the rollback' wait_logins_after "$(now)" 60
  count rollback "$t"
  check rollback 'no journal entry holds the MQTT password since this upgrade started' \
    expect --label rollback --key journal_mqtt-password --op eq --value 0
  check rollback 'no journal entry holds the probe'"'"'s wrong password since this upgrade started' \
    expect --label rollback --key journal_wrong-password --op eq --value 0
  check rollback 'the upgraded unit opened the listeners through the start gate before its smoke test failed' \
    expect --label rollback --key gate_opens --op eq --value 1
  check rollback 'the unit of the state before opened them while the broker booted (the rollback'"'"'s restart only)' \
    expect --label rollback --key starts --op eq --value 1
  check rollback 'no login that must fail was accepted outside that start of the state before' \
    expect --label rollback --key probe_accepted_elsewhere --op eq --value 0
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
  check refused 'the saved emqx.container is back (the one of the state before)' unit_is_before
  check refused 'the clients log in again: the listeners serve' wait_logins_after "$(now)" 60
  check refused 'the broker is healthy' wait_healthy 60
  count refused "$t"
  check refused 'no journal entry holds the MQTT password since this upgrade started' \
    expect --label refused --key journal_mqtt-password --op eq --value 0
  check refused 'no login with a wrong password or without credentials accepted since this upgrade started' \
    expect --label refused --key probe_accepted_total --op eq --value 0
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
    check "upgrade-$label" 'the cold backup left the broker stopped for the new unit (no start under the unit of the state before)' \
      log_has "$RES/upgrade-$label.log" 'stopped (--leave-stopped): the caller starts them again'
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
  check "upgrade-$label" 'the installed emqx.container boots the broker without its MQTT listeners and runs the start gate' \
    bash -c "grep -cxF 'Environment=\"ERL_AFLAGS=-emqx boot_modules [broker]\"' '$UNIT_FILE' && grep -cxF '$GATE_LINE' '$UNIT_FILE'"
  check "upgrade-$label" 'the start gate is installed' test -f "$HOME/.config/emqx/listener-gate.sh"
  check "upgrade-$label" 'the broker is healthy' wait_healthy 120
  check "upgrade-$label" 'the clients log in' wait_logins_after "$(now)" 60
  sleep 2
  count "upgrade-$label" "$t"
  check "upgrade-$label" 'no journal entry holds the MQTT password since this upgrade started' \
    expect --label "upgrade-$label" --key journal_mqtt-password --op eq --value 0
  if [[ $label == fix ]]; then
    check "upgrade-$label" 'the upgraded unit opened the listeners through the start gate' \
      expect --label "upgrade-$label" --key gate_opens --op eq --value 1
  fi
  check "upgrade-$label" 'no MQTT listener opened while the broker booted' \
    expect --label "upgrade-$label" --key starts --op eq --value 0
  check "upgrade-$label" 'no login with a wrong password or without credentials accepted since this upgrade started' \
    expect --label "upgrade-$label" --key probe_accepted_total --op eq --value 0
  py rec --res "$RES" --phase info --name "upgrade-$label ($mode): the longest gap between two logins of the package clients: $(py gap --file "$STATUS" --from "$t" --to "$(now)") s" --rc 0
  check "upgrade-$label" 'no login that must fail was accepted outside a start of the state before' \
    expect --label "upgrade-$label" --key probe_accepted_elsewhere --op eq --value 0
  check "upgrade-$label" 'the start gate did not fail' expect --label "upgrade-$label" --key gate_errors --op eq --value 0
  check "upgrade-$label" 'the retained message is intact' retained_intact
  check "upgrade-$label" 'the dashboard login works' dashboard_login
  check "upgrade-$label" 'a persistent session gets the message queued while it was offline' session_round "$label"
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
  check frozen 'the start gate opened the listeners of the new broker' expect --label frozen --key gate_opens --op eq --value 1
  check frozen 'no login with a wrong password or without credentials accepted' \
    expect --label frozen --key probe_accepted_total --op eq --value 0
  check frozen 'all 8 package clients log in again' wait_clients_back "$(outage_began "$t0" "$(now)")" 60
  check frozen 'the retained message is intact' retained_intact
  gate frozen
}

# settings_value <key>: the value that scripts/settings.py get reports
settings_value() {
  python3 -I "$REPO/scripts/settings.py" get | tail -n 1 |
    python3 -c 'import json, sys; print(json.loads(sys.stdin.read())["values"][sys.argv[1]])' "$1"
}
# settings_run <json>: scripts/settings.py apply (what the Cockpit page runs), then wait for its background run
settings_run() {
  local out state='' i
  out=$(printf '%s' "$1" | python3 -I "$REPO/scripts/settings.py" apply 2>&1) || { echo "$out"; return 1; }
  echo "$out" | tail -n 1
  for i in $(seq 1 300); do
    state=$(python3 -I "$REPO/scripts/settings.py" get | tail -n 1 |
      python3 -c 'import json, sys; print(json.loads(sys.stdin.read())["apply"].get("state", ""))')
    [[ $state == queued || $state == running ]] || break
    sleep 1
  done
  echo "background run: $state"
  [[ $state == succeeded ]]
}

# settings-apply: the log level (a runtime setting) changed through the settings engine and back; each run
# try-restarts emqx.service, which returns once the start gate opened the listeners, and watches it
phase_settings_apply() {
  local t level acc0 v
  say 'a runtime setting changed through scripts/settings.py (the Cockpit page), then back'
  level=$(settings_value log_level)
  v=error
  [[ $level != error ]] || v=warning
  for v in "$v" "$level"; do
    t=$(now)
    acc0=$(accepted_now)
    check settings "the settings engine applied log_level=$v and its run succeeded" settings_run "{\"set\": {\"log_level\": \"$v\"}}"
    check settings "log_level is $v" test "$(settings_value log_level)" = "$v"
    check settings 'the broker is healthy' wait_healthy 120
    check settings 'all 8 package clients log in again' wait_clients_back "$(outage_began "$t" "$(now)")" 60
    sleep 2
    count "settings-$v" "$t" >/dev/null
    check settings "the restart of that run opened the listeners through the start gate" \
      expect --label "settings-$v" --key gate_opens --op eq --value 1
    check settings 'no login with a wrong password or without credentials accepted' accepted_since "$acc0"
    check settings 'the retained message is intact' retained_intact
  done
  check settings 'the dashboard login works' dashboard_login
  gate settings
}

# gate-fails: the start gate cannot open the listeners within its bound (a drop-in sets it to 1 s, shorter than the
# broker's boot). The start must fail visibly, no MQTT listener may run and no client log in; the gate stops the
# broker container itself (systemd skips ExecStop= after a failed start and would kill it only after
# TimeoutStopSec=60), and systemd starts the broker again (Restart=always). Without the drop-in the next restart opens
# the listeners.
phase_gate_fails() {
  local t0 t1 rc=0 acc0 n0 n1 i states='' ok_before
  say 'the start gate fails (its bound set to 1 s by a drop-in): the start must fail visibly'
  mkdir -p "$(dirname "$GATE_DROPIN")"
  printf '[Service]\nEnvironment=WOOW_EMQX_GATE_SECONDS=1\n' >"$GATE_DROPIN"
  systemctl --user daemon-reload
  acc0=$(accepted_now)
  n0=$(systemctl --user show -p NRestarts --value emqx.service)
  t0=$(now)
  timeout 300 systemctl --user restart emqx.service >"$RES/gate-fails-restart.log" 2>&1 || rc=$?
  t1=$(now)
  ok_before=$(counter package_last_ok)
  for i in $(seq 1 45); do
    states+="$(systemctl --user is-active emqx.service 2>&1 || true) "
    sleep 1
  done
  n1=$(systemctl --user show -p NRestarts --value emqx.service)
  check gate-fails "systemctl --user restart failed (rc $rc after $(elapsed "$t0" "$t1") s)" test "$rc" != 0
  check gate-fails 'the failed start ended within 45 s (no wait for TimeoutStopSec=60)' python3 -c \
    'import sys; d = float(sys.argv[2]) - float(sys.argv[1]); print(f"{d:.1f} s"); sys.exit(0 if d < 45 else 1)' "$t0" "$t1"
  check gate-fails 'the unit never became active in the 45 s after it' bash -c "echo '$states'; ! grep -qw active <<<'$states'"
  # a manual restart sets NRestarts back to 0; from then on it counts the automatic restarts
  check gate-fails "systemd started the broker again on its own (Restart=always; NRestarts $n0 before, $n1 after)" \
    test "$n1" -ge 1
  count gate-fails "$t0"
  check gate-fails 'the start gate said why it failed' expect --label gate-fails --key gate_errors --op ge --value 1
  check gate-fails 'no MQTT listener started' expect --label gate-fails --key mqtt_listener_starts --op eq --value 0
  check gate-fails 'no package client logged in after the failed restart' python3 -c \
    'import sys; print(f"last package login {sys.argv[1]}, restart failed at {sys.argv[2]}"); sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' \
    "$(counter package_last_ok)" "$t1"
  check gate-fails 'no login with a wrong password or without credentials accepted' accepted_since "$acc0"
  journalctl --user -u emqx.service --since "@${t0%.*}" -o cat --no-pager 2>/dev/null | grep -E '^listener-gate: ' \
    >"$RES/gate-fails-gate.log" || true
  tail -n 5 "$RES/gate-fails-gate.log"
  check gate-fails 'the gate stopped the broker container itself (podman stop; a kill after its 30 s is said as such)' \
    grep -E '^listener-gate: (stopped woow-emqx \(podman stop, [0-9.]+ s\), so that systemd can start it again|killed woow-emqx: it did not stop within podman stop.s 30 s, so podman sent SIGKILL after [0-9.]+ s)' \
    "$RES/gate-fails-gate.log"
  say 'without the drop-in the next restart opens the listeners'
  rm -f "$GATE_DROPIN"
  systemctl --user daemon-reload
  systemctl --user reset-failed emqx.service >/dev/null 2>&1 || true
  t0=$(now)
  acc0=$(accepted_now)
  rc=0
  timeout 300 systemctl --user restart emqx.service || rc=$?
  t1=$(now)
  check gate-fails "without the drop-in: systemctl --user restart succeeded ($(elapsed "$t0" "$t1") s)" test "$rc" = 0
  check gate-fails 'the broker is healthy' wait_healthy 120
  check gate-fails 'all 8 package clients log in again' wait_clients_back "$ok_before" 60
  sleep 2
  count gate-fails-recovered "$t0" >/dev/null
  check gate-fails 'the start gate opened the listeners' expect --label gate-fails-recovered --key gate_opens --op eq --value 1
  check gate-fails 'no login with a wrong password or without credentials accepted' accepted_since "$acc0"
  check gate-fails 'the retained message is intact' retained_intact
  gate gate-fails
}

# stop-while-activating: a stop that arrives while emqx.service is still activating, its ExecStartPost= running (here a
# drop-in sleeps 40 s before the start gate, so that the stop lands there for sure; the start gate's own wait is the
# same state). systemd skips ExecStop= then (the unit's listener stop and Quadlet's podman rm) and goes straight to
# SIGTERM (KillMode=mixed: to the start-post process and to conmon, which passes it on to EMQX; SIGKILL only after
# TimeoutStopSec=60), then Quadlet's ExecStopPost= podman rm once conmon has ended. The MQTT listeners are still closed:
# no login that must fail is accepted, no password reaches the journal. Recorded: how long the stop took, the unit's
# state afterwards. (A stop after the gate's open is phase stop-after-open.)
phase_stop_while_activating() {
  local tr t0 t1 rc=0 acc0 st='' i took after
  say 'a stop while emqx.service is still activating (a drop-in holds it in ExecStartPost= before the start gate)'
  mkdir -p "$(dirname "$SLOW_DROPIN")"
  printf '[Service]\nExecStartPost=\nExecStartPost=/usr/bin/sleep 40\nExecStartPost=/usr/bin/bash %%h/.config/emqx/listener-gate.sh\n' \
    >"$SLOW_DROPIN"
  systemctl --user daemon-reload
  acc0=$(accepted_now)
  tr=$(now)
  systemctl --user restart --no-block emqx.service
  for i in $(seq 1 120); do
    st=$(unit_state)
    [[ $st != activating/start-post ]] || break
    sleep 0.5
  done
  # the broker boots while the drop-in's sleep runs: let its applications come up before the stop
  sleep 15
  check stop-while-activating 'the unit is still activating (start-post) when the stop comes' is_state activating/start-post
  check stop-while-activating 'the broker container runs (booted, its MQTT listeners closed)' broker_running
  t0=$(now)
  timeout 240 systemctl --user stop emqx.service >"$RES/stop-while-activating.log" 2>&1 || rc=$?
  t1=$(now)
  took=$(elapsed "$t0" "$t1")
  after="$(unit_state), result $(systemctl --user show -p Result --value emqx.service)"
  check stop-while-activating "systemctl --user stop returned (rc $rc after $took s; the unit then: $after)" test "$rc" = 0
  py rec --res "$RES" --phase info --name "stop while activating: the stop took $took s (TimeoutStopSec=60); the unit then: $after" --rc 0
  check stop-while-activating 'the broker container is gone (ExecStopPost=)' broker_gone
  sleep 2
  count stop-while-activating-held "$tr"
  count stop-while-activating "$t0" >/dev/null
  check stop-while-activating 'ExecStop= did not run: no listener stop of the unit in this stop' \
    expect --label stop-while-activating --key listener_stops_by_the_unit --op eq --value 0
  check stop-while-activating 'ExecStop= did not run: no bare [] line (its listener stop with no listener running)' \
    no_bare_result_since "$t0"
  check stop-while-activating 'the stop ended before TimeoutStopSec=60 (no SIGKILL wait)' python3 -c \
    'import sys; print(f"{sys.argv[1]} s"); sys.exit(0 if float(sys.argv[1]) < 60 else 1)' "$took"
  check stop-while-activating 'no MQTT listener started in the held start or the stop' \
    expect --label stop-while-activating-held --key mqtt_listener_starts --op eq --value 0
  check stop-while-activating 'the start gate neither opened nor failed (it never ran)' gate_idle stop-while-activating-held
  check stop-while-activating 'no journal entry holds the MQTT password' \
    expect --label stop-while-activating-held --key journal_mqtt-password --op eq --value 0
  check stop-while-activating 'no login with a wrong password or without credentials accepted' accepted_since "$acc0"
  say 'without the drop-in the next start opens the listeners through the gate'
  rm -f "$SLOW_DROPIN"
  systemctl --user daemon-reload
  systemctl --user reset-failed emqx.service >/dev/null 2>&1 || true
  t0=$(now)
  acc0=$(accepted_now)
  rc=0
  timeout 300 systemctl --user start emqx.service emqx-entrance.service || rc=$?
  t1=$(now)
  check stop-while-activating "without the drop-in: systemctl --user start succeeded ($(elapsed "$t0" "$t1") s)" test "$rc" = 0
  check stop-while-activating 'the broker is healthy' wait_healthy 120
  check stop-while-activating 'all 8 package clients log in again' wait_clients_back "$t0" 90
  sleep 2
  count stop-while-activating-recovered "$t0" >/dev/null
  check stop-while-activating 'the start gate opened the listeners' \
    expect --label stop-while-activating-recovered --key gate_opens --op eq --value 1
  check stop-while-activating 'no login with a wrong password or without credentials accepted' accepted_since "$acc0"
  check stop-while-activating 'the retained message is intact' retained_intact
  gate stop-while-activating
}

# gate_opens_since <epoch>: how often the start gate said since that second that it opened the MQTT listeners
gate_opens_since() {
  journalctl --user -u emqx.service --since "@${1%.*}" -o cat --no-pager 2>/dev/null | grep -cF "$GATE_OPENED_TEXT" || true
}
# use_gate <before|fixed>: the start gate of the variant where install.sh installs it (the unit runs it from there at
# its next start): before = the gate of GATE_BEFORE_HOOK (no SIGTERM hook), fixed = this checkout's
use_gate() {
  case $1 in
    before)
      git -C "$FROM" cat-file -e "$GATE_BEFORE_HOOK^{commit}" 2>/dev/null ||
        git -C "$FROM" fetch --quiet origin "$GATE_BEFORE_HOOK"
      git -C "$FROM" show "$GATE_BEFORE_HOOK:config/listener-gate.sh" >"$GATE_FILE" ;;
    fixed) cat "$REPO/config/listener-gate.sh" >"$GATE_FILE" ;;
    *) echo "use_gate: unknown variant $1" >&2; return 2 ;;
  esac
}
# gate_is <before|fixed>: the installed start gate is the one of the variant
gate_is() {
  local n
  n=$(grep -cF 'sys:install(erl_signal_server' "$GATE_FILE" || true)
  echo "lines of the installed gate that install the SIGTERM hook: $n"
  case $1 in
    before) [[ $n == 0 ]] && git -C "$FROM" show "$GATE_BEFORE_HOOK:config/listener-gate.sh" | cmp -s - "$GATE_FILE" ;;
    fixed) [[ $n == 1 ]] && cmp -s "$REPO/config/listener-gate.sh" "$GATE_FILE" ;;
    *) return 2 ;;
  esac
}
window() { py window --counts "$RES/counts.jsonl" --timing "$RES/stop-after-open.jsonl" "$@"; }

# one_stop_after_open <variant> <offset> <label>: start emqx.service (the drop-in holds it in ExecStartPost= after
# the gate), capture the new container's own log while it runs (podman logs -f), wait until the gate says that it
# opened the MQTT listeners, wait <offset> s, stop the unit (still activating), then count that stop: the journal
# since the start and the captured log (in-process, counts only; the capture is deleted)
one_stop_after_open() {
  local variant=$1 off=$2 label=$3 t0 n0 tseen='' tstop t1 st rc=0 after id pid='' gone i
  local cap=$PRIV/stop-after-open-$label.log
  systemctl --user reset-failed emqx.service >/dev/null 2>&1 || true
  t0=$(now)
  n0=$(gate_opens_since "$t0")
  : >"$cap"
  systemctl --user start --no-block emqx.service
  for i in $(seq 1 1200); do
    if [[ -z $pid ]]; then
      # the new broker container, once it runs (the stop before removed the old one)
      id=$(podman container inspect --format '{{if .State.Running}}{{.Id}}{{end}}' woow-emqx 2>/dev/null || true)
      if [[ -n $id ]]; then
        timeout 300 podman logs -f "$id" >"$cap" 2>&1 </dev/null &
        pid=$!
      fi
    fi
    if (($(gate_opens_since "$t0") > n0)); then tseen=$(now); break; fi
    sleep 0.1
  done
  [[ -n $tseen ]] || echo "$label: the gate did not say within 120 s that it opened the listeners"
  sleep "$off"
  st=$(unit_state)
  tstop=$(now)
  timeout 120 systemctl --user stop emqx.service >/dev/null 2>&1 || rc=$?
  t1=$(now)
  after="$(unit_state), result $(systemctl --user show -p Result --value emqx.service)"
  # the capture ends with the container; bounded
  if [[ -n $pid ]]; then
    for i in $(seq 1 150); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  if podman container exists woow-emqx; then gone=0; else gone=1; fi
  sleep 1
  count "stop-after-open-$label" "$t0" "$cap" >/dev/null
  rm -f "$cap"
  printf '{"label": "%s", "variant": "%s", "offset_s": %s, "t0": %s, "t_seen": %s, "t_stop": %s, "t_end": %s, "state_at_stop": "%s", "rc": %s, "state_after": "%s", "container_gone": %s}\n' \
    "$label" "$variant" "$off" "$t0" "${tseen:-null}" "$tstop" "$t1" "$st" "$rc" "$after" "$gone" >>"$RES/stop-after-open.jsonl"
  printf '%s: stop %s s after the open was seen; unit %s then; the stop took %s s (rc %s, then %s)\n' "$label" "$off" \
    "$st" "$(elapsed "$tstop" "$t1")" "$rc" "$after"
}

# stop-after-open <before|fixed>: stops in the moment between the start gate's open of the MQTT listeners and systemd
# marking emqx.service active. systemd skips ExecStop= in that moment (the unit is still activating), so EMQX gets
# SIGTERM with its listeners open, as every stop did before the unit's listener stop. A drop-in adds
# ExecStartPost=/usr/bin/sleep after the gate, so that the moment lasts long enough to stop in it at chosen points:
# 0, 0.5, 1, 2 and 4 s after the gate's line was seen, twice each, while the clients (the package user's generated
# password, a wrong password, no credentials) keep connecting. before: the gate of GATE_BEFORE_HOOK, which has no
# SIGTERM hook: password copies must appear (the defect). fixed: this checkout's gate: no copy in the journal or in
# the container's own log, no crash line, no accepted login that must fail, and its SIGTERM hook stopped the listeners
# at every stop. Then the drop-in goes, this checkout's gate is back, and a start opens through it.
phase_stop_after_open() {
  local variant=${1:?usage: stop-after-open <before|fixed>} ph off rep n=0 t0 rc=0 acc0 gw
  ph=stop-after-open-$variant
  say "stops right after the start gate opened the MQTT listeners, before emqx.service is active ($variant)"
  systemctl --user stop emqx-entrance.service emqx.service >/dev/null 2>&1 || true
  systemctl --user reset-failed emqx.service >/dev/null 2>&1 || true
  use_gate "$variant"
  check "$ph" "the installed start gate is the $variant one" gate_is "$variant"
  mkdir -p "$(dirname "$OPEN_DROPIN")"
  printf '[Service]\nExecStartPost=/usr/bin/sleep %s\n' "$STOP_AFTER_OPEN_HOLD" >"$OPEN_DROPIN"
  systemctl --user daemon-reload
  check "$ph" 'the unit runs the gate, then the drop-in'"'"'s sleep, in ExecStartPost=' bash -c \
    "systemctl --user show -p ExecStartPost --value emqx.service | tee /dev/stderr | tr ';' '\n' | grep -F 'argv[]=' | grep -n . | tr '\n' ' ' | grep -E '1:.*listener-gate\.sh.*2:.*sleep $STOP_AFTER_OPEN_HOLD'"
  py rec --res "$RES" --phase info --name "$ph: the generated unit: KillMode=$(systemctl --user show -p KillMode --value emqx.service), TimeoutStopSec=$(systemctl --user show -p TimeoutStopUSec --value emqx.service), ExecStop= runs $(systemctl --user show -p ExecStop --value emqx.service | grep -o 'path=[^ ;]*' | tr '\n' ' '), ExecStopPost= runs $(systemctl --user show -p ExecStopPost --value emqx.service | grep -o 'path=[^ ;]*' | tr '\n' ' ')" --rc 0
  for off in $STOP_AFTER_OPEN_OFFSETS; do
    for rep in $(seq 1 "$STOP_AFTER_OPEN_REPS"); do
      n=$((n + 1))
      one_stop_after_open "$variant" "$off" "$variant-$n"
      echo "  (stop $rep of $STOP_AFTER_OPEN_REPS at $off s)"
    done
  done
  rm -f "$OPEN_DROPIN"
  systemctl --user daemon-reload
  window --variant "$variant" || true
  check "$ph" "every stop came while the unit was activating (start-post) with the listeners open" \
    window --variant "$variant" --check in-window
  check "$ph" 'every stop returned 0 within TimeoutStopSec=60 and removed the container' \
    window --variant "$variant" --check stopped
  check "$ph" 'the captured container logs hold EMQX'"'"'s own output (the container log was read)' \
    window --variant "$variant" --check container-log
  check "$ph" 'EMQX'"'"'s own SIGTERM handler spoke at every stop (the SIGTERM reached the broker)' \
    window --variant "$variant" --check sigterm-reached
  if [[ $variant == before ]]; then
    check "$ph" 'without the SIGTERM hook: the MQTT password reached the journal and the container log (the defect)' \
      window --variant before --check reproduced
    check "$ph" 'without the SIGTERM hook: no hook line' window --variant before --check hook-none
  else
    check "$ph" 'with the SIGTERM hook: no password, no crash line, no login that must fail accepted, in the journal or the container log' \
      window --variant fixed --check clean
    check "$ph" 'with the SIGTERM hook: it stopped the listeners before the broker'"'"'s shutdown at every stop' \
      window --variant fixed --check hook-each
    check "$ph" 'with the SIGTERM hook: it spoke before EMQX'"'"'s own SIGTERM handler, in the journal and in the container log' \
      window --variant fixed --check hook-first
    gw=$(python3 - "$RES/counts.jsonl" <<'PY2'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if json.loads(line)['label'] == 'since-fix']
c = rows[-1] if rows else {}
print(f"{c.get('gate_windows')} starts through the gate since this branch acted: median {c.get('gate_window_s_median')} s, "
      f"max {c.get('gate_window_s_max')} s")
PY2
)
    py rec --res "$RES" --phase info --name "the moment between the gate's open and systemd's Started, without a drop-in: $gw" --rc 0
  fi
  say 'without the drop-in, with this checkout'"'"'s gate: a start opens through it'
  use_gate fixed
  systemctl --user reset-failed emqx.service >/dev/null 2>&1 || true
  t0=$(now)
  acc0=$(accepted_now)
  timeout 300 systemctl --user start emqx.service emqx-entrance.service || rc=$?
  check "$ph" "without the drop-in: systemctl --user start succeeded ($(elapsed "$t0" "$(now)") s)" test "$rc" = 0
  check "$ph" 'the broker is healthy' wait_healthy 120
  check "$ph" 'all 8 package clients log in again' wait_clients_back "$t0" 90
  sleep 2
  count "$ph-recovered" "$t0" >/dev/null
  check "$ph" 'the start gate opened the listeners' expect --label "$ph-recovered" --key gate_opens --op eq --value 1
  check "$ph" 'no login with a wrong password or without credentials accepted' accepted_since "$acc0"
  check "$ph" 'the retained message is intact' retained_intact
  gate "$ph"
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
# (recorded; the checks above judge them)
info_accepted() {
  local w a by
  w=$(counter wrong_password_accepted) a=$(counter anonymous_accepted)
  by=$(python3 - "$RES/counts.jsonl" "$1" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if json.loads(line)['label'] == sys.argv[2]]
c = rows[-1]
print(f"{c['probe_accepted_in_stops']} while the broker stopped, {c['probe_accepted_in_starts']} while it started "
      f"(listeners open before every application is up: {c['starts']} starts, median {c['start_window_s_median']} s, "
      f"max {c['start_window_s_max']} s), {c['probe_accepted_elsewhere']} elsewhere; the start gate opened the "
      f"listeners {c['gate_opens']} times (median {c['gate_open_after_s_median']} s, max {c['gate_open_after_s_max']} s "
      f"after 'is running now!') and failed {c['gate_errors']} times")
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
  check fixed 'before the start gate: the same probes were accepted while the broker started (the window it closes)' \
    expect --label restarts-before --key probe_accepted_in_starts --op gt --value 0
  check fixed 'with it: no login that must fail accepted outside a start of the unit of the state before' \
    expect --label since-fix --key probe_accepted_elsewhere --op eq --value 0
  check fixed 'every stop was followed by a start of the state before or one through the start gate, which never failed' \
    py balance --file "$RES/counts.jsonl" --label since-fix
  check fixed 'the start gate opened the listeners at least 10 times (rollback test, upgrade, 5 restarts, frozen, 2 settings runs)' \
    expect --label since-fix --key gate_opens --op ge --value 10
  check fixed 'a restart does to a persistent session what it did before the start gate (EMQX 5.8.9 keeps sessions in memory)' \
    same_text "$WORK/session-across-before" "$WORK/session-across-fixed"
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
  # what the start gate printed (its own lines only: listener IDs and timings)
  journalctl --user -u emqx.service -o short-iso --no-pager 2>/dev/null | grep -F ' listener-gate: ' |
    sed -E 's/^([^ ]+) [^ ]+ /\1 /' >"$RES/listener-gate.log" || true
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
    settings-apply) phase_settings_apply ;;
    gate-fails) phase_gate_fails ;;
    stop-while-activating) phase_stop_while_activating ;;
    stop-after-open) phase_stop_after_open "$@" ;;
    uninstall-unit) phase_uninstall_unit ;;
    uninstall-foreign) phase_uninstall_foreign ;;
    baseline-upgrade) phase_baseline_upgrade ;;
    assert-fixed) phase_assert_fixed ;;
    assert-baseline) phase_assert_baseline ;;
    *) echo "unknown phase $phase" >&2; exit 2 ;;
  esac
}
main "$@"
