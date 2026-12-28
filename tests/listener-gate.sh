#!/usr/bin/env bash
# tests/listener-gate.sh: config/listener-gate.sh, emqx.service's ExecStartPost=, against a podman stand-in. EMQX 5.8.9
# opens its MQTT listeners while it boots, before authentication and authorization are up; the unit boots it without
# them and the gate opens them once both are ready.
#
#   - it retries while the broker does not answer or is not ready yet, and exits 0 once the listeners are open (the
#     broker's answer may span lines, as emqx eval prints it with ~p); lines printed before the answer are skipped,
#     and podman's standard error is never parsed;
#   - without an MQTT authenticator it keeps the listeners closed and says so once;
#   - it fails, after a stop of every listener that runs and then of the container (podman stop), when a listener
#     does not start, when the broker booted with its listeners on, when the call raised, when they are not open
#     within the time bound; at once when the container stops; a call that hangs is given up after the attempt bound;
#     a podman stop that ends in SIGKILL is reported as a kill, and podman's own messages are kept;
#   - the call it makes: readiness (emqx_machine, the authenticate hook without its deny hook, the authorize hook
#     without its deny hook) first, then the broker's effective boot setting and no running listener, the gate's mark,
#     boot_modules back to EMQX's default, then emqx_listeners:start/0; its stop is the unit's ExecStop= call;
#   - the unit boots the broker without its listeners and runs the gate; install.sh installs it.
# The Erlang side of the call (its syntax and its decisions against stand-in modules) is in tests/listener-gate-erlang.sh.
#
# podman is a stand-in on PATH: no container is created and no unit is touched. Three tests wait for a time bound
# (3 to 8 s).
#
#   tests/listener-gate.sh [name-filter]
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/.." && pwd -P)
GATE=$REPO/config/listener-gate.sh
FILTER=${1:-}
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/emqx-listener-gate.XXXXXX")
trap 'rm -rf -- "$ROOT"' EXIT
npass=0 nfail=0
FAILED=()

die_t() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
has() { [[ $1 == *"$2"* ]] || die_t "${3:-output} lacks [$2] in:"$'\n'"$1"; }
hasnt() { [[ $1 != *"$2"* ]] || die_t "${3:-output} must not contain [$2] in:"$'\n'"$1"; }

# The listener stop of the unit (quadlet/emqx.container ExecStop=), which the gate also makes before it fails.
unit_stop_eval() { sed -nE 's|^ExecStop=-/usr/bin/timeout --kill-after=5 20 /usr/bin/podman exec woow-emqx /opt/emqx/bin/emqx eval "(.*)"$|\1|p' "$REPO/quadlet/emqx.container"; }
# The gate's own call (the quoted heredoc of config/listener-gate.sh).
gate_eval() { sed -n "/<<'ERL'\$/,/^ERL\$/p" "$GATE" | sed '1d;$d'; }

# write_podman_stub <dir>: `podman container inspect` answers STUB_RUNNING (true | false) until a gate call made the
# container stop (outcome "stops"). `podman exec woow-emqx /opt/emqx/bin/emqx eval <call>` writes STUB_STDERR (if set)
# to its standard error, as podman's warnings go there; the listener stop answers STUB_STOP_OUT; every other call takes
# the next outcome of STUB_SEQ (the last one repeats):
#   down       the broker does not answer yet (nodetool's message on standard error, exit 1)
#   booting    {woow_gate,waiting,booting}  waiting  {woow_gate,waiting,authn}
#   noauth     {woow_gate,waiting,no_authenticator}
#   unreadable {woow_gate,waiting,{unreadable,error,badarg}}
#   opening    {woow_gate,waiting,opening} (another call of the gate is opening the listeners)
#   open       {woow_gate,open,[...]} on three lines, as ~p prints it
#   warn-open  a warning line, then the same answer
#   failed     a listener did not start     error    the call raised
#   ungated    the broker's effective boot setting opens the listeners at boot
#   ungated-running  a listener ran before the gate opened them
#   hang       no answer (sleeps)           stops    the container stops (then the broker does not answer)
# `podman stop` stops the container; STUB_PODMAN_STOP=kill: it ends in SIGKILL (podman's warning on standard error,
# exit 0); fail: it fails (exit 125, podman's error on standard error) and the container runs on.
# Every call is appended to $STUB_CALLS: "gate <outcome>", "stop" (the listener stop), "podman-stop <args>", or the
# podman command line.
write_podman_stub() {
  mkdir -p "$1"
  cat >"$1/podman" <<'PODMAN'
#!/usr/bin/env bash
set -u
case ${1:-} in
  container)
    printf '%s\n' "$*" >>"$STUB_CALLS"
    if [[ -e $STUB_CALLS.stopped ]]; then echo false; else echo "${STUB_RUNNING:-true}"; fi ;;
  exec)
    [[ -z ${STUB_STDERR:-} ]] || printf '%s\n' "$STUB_STDERR" >&2
    if [[ ${5:-} == "$STUB_STOP_EVAL" ]]; then
      echo stop >>"$STUB_CALLS"
      out=${STUB_STOP_OUT:-}
      [[ -n $out ]] || out="[{'tcp:default',ok},{'ws:default',ok}]"
      printf '%s\n' "$out"
      exit 0
    fi
    n=$(cat "$STUB_CALLS.n" 2>/dev/null || echo 0)
    read -r -a seq <<<"${STUB_SEQ:-open}"
    i=$((n < ${#seq[@]} ? n : ${#seq[@]} - 1))
    echo $((n + 1)) >"$STUB_CALLS.n"
    out=${seq[$i]}
    echo "gate $out" >>"$STUB_CALLS"
    open_answer() {
      printf '%s\n' "{woow_gate,open,"  "           ['ssl:default','tcp:default','tcp:ngrok','ws:default'," \
        "            'ws:entrance','wss:default']}"
    }
    case $out in
      down) echo "Node 'emqx@127.0.0.1' not responding to pings." >&2; exit 1 ;;
      booting) echo '{woow_gate,waiting,booting}' ;;
      waiting) echo '{woow_gate,waiting,authn}' ;;
      noauth) echo '{woow_gate,waiting,no_authenticator}' ;;
      unreadable) echo '{woow_gate,waiting,{unreadable,error,badarg}}' ;;
      opening) echo '{woow_gate,waiting,opening}' ;;
      open) open_answer ;;
      warn-open) echo 'warning: the stand-in prints a line before the answer'; open_answer ;;
      failed) printf '%s\n' '{woow_gate,failed,' \
                '    {error,{failed_to_start,"ws:default(0.0.0.0:8083) : eaddrinuse"}},' "    ['ws:default']}" ;;
      ungated) echo '{woow_gate,ungated,{ok,[broker,listeners]}}' ;;
      ungated-running) echo "{woow_gate,ungated,['tcp:default']}" ;;
      error) echo '{woow_gate,error,error,badarg}' ;;
      hang) exec sleep 300 ;;
      stops) : >"$STUB_CALLS.stopped"; echo "Node 'emqx@127.0.0.1' not responding to pings." >&2; exit 1 ;;
    esac ;;
  stop)
    printf 'podman-stop %s\n' "${*:2}" >>"$STUB_CALLS"
    case ${STUB_PODMAN_STOP:-ok} in
      kill) echo 'time="2026-12-28T00:00:30Z" level=warning msg="StopSignal SIGTERM failed to stop container woow-emqx in 30 seconds, resorting to SIGKILL"' >&2 ;;
      fail) echo 'Error: stand-in: the container could not be stopped' >&2; exit 125 ;;
    esac
    : >"$STUB_CALLS.stopped" ;;
  *) printf '%s\n' "$*" >>"$STUB_CALLS" ;;
esac
PODMAN
  chmod +x "$1/podman"
}

# gate: run config/listener-gate.sh as ExecStartPost= runs it; prints its output, then "rc=<n> s=<seconds>"
gate() {
  local rc=0 t0=$SECONDS
  bash "$GATE" 2>&1 || rc=$?
  echo "rc=$rc s=$((SECONDS - t0))"
}
gate_calls() { grep -c '^gate ' "$STUB_CALLS" || true; }
stop_calls() { grep -c '^stop$' "$STUB_CALLS" || true; }
container_stops() { grep -c '^podman-stop -t 30 woow-emqx$' "$STUB_CALLS" || true; }
# listeners_then_container: the listener stop came first, then one podman stop of the container, nothing after it
listeners_then_container() {
  local l p n
  l=$(grep -n '^stop$' "$STUB_CALLS" | head -n 1 | cut -d: -f1)
  p=$(grep -n '^podman-stop ' "$STUB_CALLS" | head -n 1 | cut -d: -f1)
  n=$(wc -l <"$STUB_CALLS")
  if [[ -z $l || -z $p ]] || ((l >= p || p != n)) || [[ $(container_stops) != 1 ]]; then
    die_t "want the listener stop, then one podman stop, last:"$'\n'"$(cat "$STUB_CALLS")"
  fi
}

# ---- the gate ---------------------------------------------------------------------------------------------------

# The broker answers only after a while and is not ready at first: the gate keeps asking, then reports the listeners
# it opened (the answer spans three lines) and exits 0, without a listener stop.
t_it_opens_the_listeners_once_the_broker_answers_and_auth_is_ready() {
  export STUB_SEQ='down down waiting open'
  OUT=$(gate)
  has "$OUT" 'rc=0'
  has "$OUT" 'listener-gate: waiting until authentication and authorization of woow-emqx are ready, then opening its MQTT listeners (at most 300 s)'
  has "$OUT" 'listener-gate: authentication and authorization are ready: opened the MQTT listeners of woow-emqx '
  has "$OUT" ' s after the start: ssl:default tcp:default tcp:ngrok ws:default ws:entrance wss:default'
  [[ $(gate_calls) == 4 && $(stop_calls) == 0 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
  hasnt "$OUT" 'ERROR'
}

# A listener that does not start fails the start: the gate stops every listener that runs, says why, exits 1.
t_a_listener_that_does_not_start_fails_the_start_and_closes_the_others() {
  export STUB_SEQ='waiting failed'
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" 'listener-gate: ERROR: could not open the MQTT listeners of woow-emqx: {woow_gate,failed, {error,{failed_to_start,"ws:default(0.0.0.0:8083) : eaddrinuse"}}'
  has "$OUT" "listener-gate: stopped the MQTT listeners that ran: [{'tcp:default',ok},{'ws:default',ok}]"
  has "$OUT" 'listener-gate: stopped woow-emqx (podman stop, '
  has "$OUT" ' s), so that systemd can start it again'
  has "$OUT" 'listener-gate: the MQTT listeners of woow-emqx stay closed and this start of the broker fails'
  [[ $(gate_calls) == 2 && $(stop_calls) == 1 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
  listeners_then_container
}

# A podman stop that fails does not hide the failure: the gate says so, with podman's own message, and still exits 1.
t_a_container_that_cannot_be_stopped_still_fails_the_start() {
  export STUB_SEQ=failed STUB_PODMAN_STOP=fail
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" 'listener-gate: could not stop woow-emqx with podman stop (exit 125); systemd stops it after TimeoutStopSec (podman: Error: stand-in: the container could not be stopped)'
  has "$OUT" 'stay closed and this start of the broker fails'
  [[ $(stop_calls) == 1 && $(container_stops) == 1 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
}

# A podman stop that runs out of its 30 s ends in SIGKILL: the gate says that the broker was killed, keeps podman's
# warning, and exits 1.
t_a_podman_stop_that_ends_in_sigkill_says_the_broker_was_killed() {
  export STUB_SEQ=failed STUB_PODMAN_STOP=kill
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" "listener-gate: killed woow-emqx: it did not stop within podman stop's 30 s, so podman sent SIGKILL after "
  has "$OUT" '(no clean shutdown of EMQX); systemd can start it again (podman: time="2026-12-28T00:00:30Z" level=warning msg="StopSignal SIGTERM failed to stop container woow-emqx in 30 seconds, resorting to SIGKILL")'
  hasnt "$OUT" 'listener-gate: stopped woow-emqx'
  has "$OUT" 'stay closed and this start of the broker fails'
  listeners_then_container
}

# A broker that booted with its listeners on (its effective boot setting opens them, or a listener ran before the gate
# opened them) fails the start, its listeners stopped; so does a call that raised.
t_a_broker_that_booted_with_its_listeners_on_or_a_raising_call_fails_the_start() {
  local o
  for o in ungated ungated-running error; do
    : >"$STUB_CALLS"
    rm -f "$STUB_CALLS.n" "$STUB_CALLS.stopped"
    export STUB_SEQ=$o
    OUT=$(gate)
    has "$OUT" 'rc=1' "$o"
    [[ $(gate_calls) == 1 && $(stop_calls) == 1 ]] || die_t "$o: calls:"$'\n'"$(cat "$STUB_CALLS")"
    listeners_then_container
    has "$OUT" 'stay closed and this start of the broker fails' "$o"
  done
  has "$OUT" 'listener-gate: ERROR: could not open the MQTT listeners of woow-emqx: {woow_gate,error,error,badarg}'
  : >"$STUB_CALLS"
  rm -f "$STUB_CALLS.n" "$STUB_CALLS.stopped"
  export STUB_SEQ=ungated
  OUT=$(gate)
  has "$OUT" 'listener-gate: ERROR: woow-emqx booted with its MQTT listeners on: the boot setting (ERL_AFLAGS) did not take effect or a listener ran before the gate opened them: {woow_gate,ungated,{ok,[broker,listeners]}}'
  : >"$STUB_CALLS"
  rm -f "$STUB_CALLS.n" "$STUB_CALLS.stopped"
  export STUB_SEQ=ungated-running
  OUT=$(gate)
  has "$OUT" "a listener ran before the gate opened them: {woow_gate,ungated,['tcp:default']}"
}

# Not ready within the bound (WOOW_EMQX_GATE_SECONDS): it fails with the last reason, after a listener stop.
t_not_ready_within_the_bound_fails_the_start() {
  export STUB_SEQ=waiting WOOW_EMQX_GATE_SECONDS=3
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" 'listener-gate: ERROR: the MQTT listeners of woow-emqx were not opened within 3 s (authentication is not in place yet)'
  [[ $(stop_calls) == 1 ]] || die_t "no listener stop before the failure:"$'\n'"$(cat "$STUB_CALLS")"
  listeners_then_container
  local s=${OUT##*s=}
  ((s >= 3 && s <= 8)) || die_t "it took $s s for a bound of 3 s"
}

# A broker that never answers: the bound holds, and the reason is nodetool's message.
t_a_broker_that_never_answers_fails_within_the_bound() {
  export STUB_SEQ=down WOOW_EMQX_GATE_SECONDS=3
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" "were not opened within 3 s (the broker does not answer yet: Node 'emqx@127.0.0.1' not responding to pings.)"
  local s=${OUT##*s=}
  ((s >= 3 && s <= 8)) || die_t "it took $s s for a bound of 3 s"
}

# Lines printed before the answer (a warning) and podman's standard error do not hide it.
t_warnings_before_the_answer_and_podman_stderr_do_not_hide_it() {
  export STUB_SEQ='booting warn-open' STUB_STDERR='WARN[0000] stand-in: a warning of podman on standard error'
  OUT=$(gate)
  has "$OUT" 'rc=0'
  has "$OUT" ' s after the start: ssl:default tcp:default tcp:ngrok ws:default ws:entrance wss:default'
  [[ $(gate_calls) == 2 && $(stop_calls) == 0 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
  [[ -z $(ls -A "$XDG_RUNTIME_DIR") ]] || die_t "the gate left files behind: $(ls -A "$XDG_RUNTIME_DIR")"
}

# podman's standard error never reaches the parser: an answer-shaped line there does not open anything.
t_standard_error_is_never_taken_for_the_answer() {
  export STUB_SEQ=waiting STUB_STDERR="{woow_gate,open,['tcp:default']}" WOOW_EMQX_GATE_SECONDS=3
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" 'were not opened within 3 s (authentication is not in place yet)'
  hasnt "$OUT" 'opened the MQTT listeners'
}

# No MQTT authenticator (EMQX would let every client in): the listeners stay closed, the gate says why once and fails
# at the bound with that reason; when one is added while it waits, it opens.
t_without_an_authenticator_the_listeners_stay_closed_until_one_is_added() {
  export STUB_SEQ='booting noauth' WOOW_EMQX_GATE_SECONDS=3
  OUT=$(gate)
  has "$OUT" 'rc=1'
  [[ $(grep -c '^listener-gate: no MQTT authenticator is configured: EMQX would let every client in, so the listeners stay closed until one is added (for example on the dashboard: Access Control, Authentication)$' <<<"$OUT") == 1 ]] \
    || die_t "want the reason said exactly once:"$'\n'"$OUT"
  has "$OUT" 'listener-gate: ERROR: the MQTT listeners of woow-emqx were not opened within 3 s (no MQTT authenticator is configured: EMQX would let every client in, so the listeners stay closed until one is added)'
  : >"$STUB_CALLS"
  rm -f "$STUB_CALLS.n" "$STUB_CALLS.stopped"
  export STUB_SEQ='noauth noauth open' WOOW_EMQX_GATE_SECONDS=300
  OUT=$(gate)
  has "$OUT" 'rc=0'
  has "$OUT" 'opened the MQTT listeners of woow-emqx'
  [[ $(grep -c 'no MQTT authenticator is configured' <<<"$OUT") == 1 ]] || die_t "want the reason said once:"$'\n'"$OUT"
}

# A state the gate cannot read is a reason to wait, named in the failure.
t_a_state_that_cannot_be_read_is_waited_for_and_named() {
  export STUB_SEQ=unreadable WOOW_EMQX_GATE_SECONDS=3
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" "were not opened within 3 s (the gate cannot read the broker's state yet: {woow_gate,waiting,{unreadable,error,badarg}})"
}

# An earlier call of the gate that is still opening the listeners (its answer was lost, it still runs inside the
# broker) is waited for: the next call opens, and at the bound the reason says so.
t_an_open_under_way_is_waited_for_and_named() {
  export STUB_SEQ='opening open'
  OUT=$(gate)
  has "$OUT" 'rc=0'
  has "$OUT" 'opened the MQTT listeners of woow-emqx'
  [[ $(gate_calls) == 2 && $(stop_calls) == 0 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
  : >"$STUB_CALLS"
  rm -f "$STUB_CALLS.n" "$STUB_CALLS.stopped"
  export STUB_SEQ=opening WOOW_EMQX_GATE_SECONDS=3
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" 'were not opened within 3 s (an earlier call of the gate is still opening the listeners)'
}

# A call that hangs is given up after the attempt bound (WOOW_EMQX_GATE_ATTEMPT_SECONDS), and the next one opens.
t_a_hanging_call_is_given_up_and_the_next_one_opens() {
  export STUB_SEQ='hang open' WOOW_EMQX_GATE_ATTEMPT_SECONDS=2
  OUT=$(gate)
  has "$OUT" 'rc=0'
  has "$OUT" 'opened the MQTT listeners of woow-emqx'
  [[ $(gate_calls) == 2 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
  local s=${OUT##*s=}
  ((s <= 8)) || die_t "it took $s s"
}

# The container stops while the gate waits, or does not run at all: it fails at once, without a call to a broker
# that is gone.
t_a_container_that_stops_fails_the_start_at_once() {
  export STUB_SEQ='waiting stops'
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" "listener-gate: ERROR: woow-emqx stopped before its MQTT listeners were opened (the broker does not answer yet: Node 'emqx@127.0.0.1' not responding to pings.)"
  [[ $(gate_calls) == 2 && $(stop_calls) == 0 && $(container_stops) == 0 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
  : >"$STUB_CALLS"
  rm -f "$STUB_CALLS.n" "$STUB_CALLS.stopped"
  export STUB_RUNNING=false STUB_SEQ=open
  OUT=$(gate)
  has "$OUT" 'rc=1'
  has "$OUT" 'woow-emqx stopped before its MQTT listeners were opened (no answer yet)'
  [[ $(gate_calls) == 0 && $(stop_calls) == 0 && $(container_stops) == 0 ]] || die_t "calls:"$'\n'"$(cat "$STUB_CALLS")"
}

# ---- the call ---------------------------------------------------------------------------------------------------

# The call: readiness first (every application started, emqx_machine last; authentication with its authenticate hook
# and without its deny hook, as 5.8.9 removes the deny hook before it adds the authenticate hook; authorization with
# its authorize hook and without its deny hook), then the broker's effective boot setting (not the command line) and no
# listener running yet, the name that marks the call that opens, the SIGTERM hook in erl_signal_server, readiness once
# more, the gate's mark, boot_modules back to EMQX's default, emqx_listeners:start/0 (EMQX's own boot call), then the
# check that no enabled listener stays closed, and the name given back in every case. It never raises (one try around
# everything). Its listener stop is the unit's.
t_the_call_waits_for_auth_then_opens_with_emqx_listeners_start() {
  local g n_boot n_ready n_running n_name n_hook n_again n_mark n_unset n_start n_closed n_back s
  g=$(gate_eval)
  [[ -n $g ]] || die_t "config/listener-gate.sh has no quoted ERL heredoc"
  for s in 'BootModules = application:get_env(emqx, boot_modules)' 'Opened orelse BootModules =:= {ok, [broker]}' \
    'lists:member(emqx_machine, Apps)' 'AuthnDeny = Has(emqx_authn_chains, authenticate_deny, Authn)' \
    'AuthnHook = Has(emqx_authn_chains, authenticate, Authn)' 'true when AuthnDeny -> authn;' \
    'true when not AuthnHook ->' 'false -> no_authenticator' \
    'Has(emqx_authz, authorize, Authz) andalso not Has(emqx_authz, authorize_deny, Authz)' \
    'Running = [Id || {Id, #{running := true}} <- emqx_listeners:list()]' 'Opened orelse Running =:= []' \
    'case catch register(woow_listener_gate_opening, self()) of' \
    'ok = sys:install(erl_signal_server, {woow_listener_gate, StopFirst, armed}, 5000)' \
    'Again = try NotReady() catch AgainClass:AgainReason -> {unreadable, AgainClass, AgainReason} end' \
    'catch unregister(woow_listener_gate_opening)' '_ -> {woow_gate, waiting, opening}' \
    'ok = persistent_term:put(woow_listener_gate, opened)' \
    'ok = application:unset_env(emqx, boot_modules)' 'emqx_listeners:start()' \
    '#{enable := true, running := false}' 'catch Class:Reason -> {woow_gate, error, Class, Reason}'; do
    has "$g" "$s" 'the call'
  done
  hasnt "$g" 'init:get_argument' 'the call (the command line is not where the boot setting is read)'
  [[ ${g%%$'\n'*} == 'try' ]] || die_t "the call does not start with try"
  has "$g" 'Until = erlang:monotonic_time(millisecond) + 30000' 'the call (its wait inside the broker is bounded by the clock)'
  n_boot=$(grep -nF 'Opened orelse BootModules =:= {ok, [broker]}' <<<"$g" | cut -d: -f1)
  n_ready=$(grep -nF 'case Wait() of' <<<"$g" | cut -d: -f1)
  n_running=$(grep -nF 'Opened orelse Running =:= []' <<<"$g" | cut -d: -f1)
  n_name=$(grep -nF 'register(woow_listener_gate_opening, self())' <<<"$g" | cut -d: -f1)
  n_hook=$(grep -nF 'sys:install(erl_signal_server,' <<<"$g" | cut -d: -f1)
  n_again=$(grep -nF 'Again = try NotReady()' <<<"$g" | cut -d: -f1)
  n_mark=$(grep -nF 'persistent_term:put(woow_listener_gate, opened)' <<<"$g" | cut -d: -f1)
  n_unset=$(grep -nF 'application:unset_env(emqx, boot_modules)' <<<"$g" | cut -d: -f1)
  n_start=$(grep -nF 'emqx_listeners:start()' <<<"$g" | cut -d: -f1)
  n_closed=$(grep -nF 'running := false' <<<"$g" | cut -d: -f1)
  n_back=$(grep -nF 'catch unregister(woow_listener_gate_opening)' <<<"$g" | cut -d: -f1)
  [[ $(grep -cF 'register(woow_listener_gate_opening, self())' <<<"$g") == 1 && $(grep -cF 'sys:install(' <<<"$g") == 1 ]] ||
    die_t "the call must take the name and install the hook exactly once each"
  ((n_boot < n_ready && n_ready < n_running && n_running < n_name && n_name < n_hook && n_hook < n_again &&
    n_again < n_mark && n_mark < n_unset && n_unset < n_start && n_start < n_closed && n_closed < n_back)) ||
    die_t "order: boot setting $n_boot, wait $n_ready, running $n_running, name $n_name, hook $n_hook, readiness again $n_again, mark $n_mark, boot_modules $n_unset, start $n_start, closed check $n_closed, name back $n_back"
  # the name is given back in an after clause, which runs whatever the open did
  [[ $(sed -n "$((n_back - 1))p" <<<"$g") == *after ]] || die_t "the name is not given back in an after clause"
  # shellcheck disable=SC2016 # literal code
  [[ $(sed -n "s/^STOP_EVAL='\(.*\)'\$/\1/p" "$GATE") == "$(unit_stop_eval)" ]] \
    || die_t "the gate's listener stop is not the unit's ExecStop= call"
}

# The SIGTERM hook (StopFirst) that the call installs before it opens: it acts only on the SIGTERM notification that
# erl_signal_server gets (erts sends it {notify, sigterm}), waits for a call that is opening (by its name, bounded),
# makes the unit's listener stop inside the broker (bounded, in a process of its own), says so on the broker's own
# output only when a listener ran, never raises (a catch-all; in the broker's OTP 26.2.5, sys drops a debug function
# that raises an error or exit and erl_signal_server goes on) and removes itself (done); every other event leaves it
# as it was.
t_the_sigterm_hook_stops_the_listeners_before_the_broker_shuts_down() {
  local g stop_call hook
  g=$(gate_eval)
  stop_call=$(sed -n "s/^STOP_EVAL='\(.*\)\.'\$/\1/p" "$GATE")
  [[ -n $stop_call ]] || die_t "no STOP_EVAL in the gate"
  hook=$(sed -n '/^  StopFirst = fun(armed, {in, {notify, sigterm}}, _) ->$/,/^              end,$/p' <<<"$g")
  [[ -n $hook ]] || die_t "the call has no StopFirst = fun(armed, {in, {notify, sigterm}}, _) -> ... end"
  has "$hook" "exit({stopped, $stop_call})" 'the hook (its listener stop is the unit'"'"'s ExecStop= call)'
  has "$hook" 'spawn_monitor(fun() ->' 'the hook'
  has "$hook" 'after 10000 -> exit(Stopper, kill), demonitor(Ref, [flush]), timeout' 'the hook (its listener stop is bounded)'
  has "$hook" 'whereis(woow_listener_gate_opening) =/= undefined andalso' 'the hook (it waits for a call that is opening)'
  has "$hook" 'Deadline = erlang:monotonic_time(millisecond) + 10000' 'the hook (that wait is bounded)'
  has "$hook" '{stopped, []} -> ok;' 'the hook (silent when no listener ran)'
  has "$hook" 'io:format(user, "listener-gate: SIGTERM while the MQTT listeners ran: stopped them before the broker'"'"'s own shutdown: ~W~n", [Stopped, 30])' 'the hook'
  has "$hook" 'catch _:_ -> ok' 'the hook (it never raises)'
  has "$hook" '                    done;' 'the hook (it removes itself)'
  has "$hook" '(FunState, _, _) -> FunState' 'the hook (other events leave it as it was)'
  # one try around the whole action, done after it
  [[ $(sed -n '2p' <<<"$hook") == '                    try' ]] || die_t "the hook's action does not start with try:"$'\n'"$hook"
}

# The unit boots the broker without its listeners and runs the gate after the start, bounded within
# TimeoutStartSec; install.sh installs the gate.
# shellcheck disable=SC2016 # literal lines
t_the_unit_boots_without_listeners_and_runs_the_gate() {
  local u=$REPO/quadlet/emqx.container bound attempt timeout
  grep -qxF 'Environment="ERL_AFLAGS=-emqx boot_modules [broker]"' "$u" || die_t "emqx.container lacks the ERL_AFLAGS line"
  [[ $(grep -c '^ExecStartPost=' "$u") == 1 ]] || die_t "emqx.container must have exactly one ExecStartPost="
  grep -qxF 'ExecStartPost=/usr/bin/bash %h/.config/emqx/listener-gate.sh' "$u" || die_t "emqx.container does not run the gate"
  grep -qxF 'cp -p "$REPO/config/listener-gate.sh" "$WORK/out/config/listener-gate.sh"' "$REPO/scripts/install.sh" \
    || die_t "scripts/install.sh does not install the gate"
  bound=$(sed -nE 's/^bound=\$\{WOOW_EMQX_GATE_SECONDS:-([0-9]+)\}$/\1/p' "$GATE")
  attempt=$(sed -nE 's/^attempt=\$\{WOOW_EMQX_GATE_ATTEMPT_SECONDS:-([0-9]+)\}$/\1/p' "$GATE")
  timeout=$(sed -nE 's/^TimeoutStartSec=([0-9]+)$/\1/p' "$u")
  # the bound, one attempt that starts just before it (plus its kill-after), then before a failure the listener stop
  # (20 s + 5 s) and the podman stop of the container (45 s + 5 s)
  [[ -n $bound && -n $attempt && -n $timeout ]] || die_t "bound [$bound], attempt [$attempt] or TimeoutStartSec [$timeout] not found"
  grep -qF 'timeout --kill-after=5 45 podman stop -t 30 "$c"' "$GATE" || die_t "the gate's podman stop is not bounded as assumed"
  ((bound + attempt + 5 + 25 + 50 < timeout)) \
    || die_t "gate bound $bound s + attempt $attempt s + 5 s + listener stop 25 s + podman stop 50 s must stay under TimeoutStartSec=$timeout"
}

run() {
  local t=$1 log rc
  [[ -z $FILTER || $t == *"$FILTER"* ]] || return 0
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    mkdir -p "$T/home" "$T/bin" "$T/run"
    write_podman_stub "$T/bin"
    STUB_STOP_EVAL=$(unit_stop_eval)
    # the gate keeps podman's standard error in a file in the user's runtime directory
    export HOME=$T/home STUB_CALLS=$T/calls STUB_STOP_EVAL XDG_RUNTIME_DIR=$T/run
    : >"$STUB_CALLS"
    export PATH="$T/bin:$PATH"
    unset STUB_RUNNING STUB_SEQ STUB_STOP_OUT STUB_PODMAN_STOP STUB_STDERR WOOW_EMQX_GATE_SECONDS \
      WOOW_EMQX_GATE_ATTEMPT_SECONDS
    "$t"
  ) >"$log" 2>&1
  rc=$?
  if ((rc == 0)); then
    npass=$((npass + 1))
    printf 'ok    %s\n' "$t"
  else
    nfail=$((nfail + 1))
    FAILED+=("$t")
    printf 'FAIL  %s\n' "$t"
    tail -n 40 "$log" | sed 's/^/      | /'
  fi
}

for t in $(declare -F | sed -n 's/^declare -f \(t_.*\)$/\1/p'); do run "$t"; done
printf '\n%d passed, %d failed\n' "$npass" "$nfail"
((nfail == 0)) || { printf 'failed: %s\n' "${FAILED[*]}"; exit 1; }
