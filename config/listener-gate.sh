#!/usr/bin/env bash
# config/listener-gate.sh: opens the broker's MQTT listeners once its authentication and authorization are ready.
# emqx.service runs it as ExecStartPost= (quadlet/emqx.container); scripts/install.sh installs it as
# ~/.config/emqx/listener-gate.sh.
#
# EMQX 5.8.9 opens its MQTT listeners while it boots, about 0.2 to 0.5 s before emqx_auth registers its hooks: in that
# window it accepted logins with a wrong password and logins without credentials. The unit boots the broker without
# its listeners (ERL_AFLAGS="-emqx boot_modules [broker]": emqx_app then skips emqx_listeners:start/0 and, at
# shutdown, emqx_listeners:stop/0). This script waits until
#   - every application of the broker is started (emqx_machine runs: its boot starts them all, emqx_auth included),
#   - authentication is in place: emqx_authn_chains holds its authenticate hook and no longer its authenticate_deny
#     hook. Both are needed: 5.8.9 removes the deny hook first and adds the authenticate hook only after that, so for a
#     moment neither is there, and a broker without either lets every client in,
#   - authorization is in place: emqx_authz holds its authorize hook and no longer authorize_deny,
# checks that the broker really booted without its listeners (its effective boot_modules is [broker], whatever the
# command line says, and no listener runs yet), gives boot_modules back to EMQX's default (so that a shutdown stops
# the listeners again), opens them with emqx_listeners:start/0 (the call of EMQX's own boot; it starts every enabled
# listener and installs their config handlers) and checks that every enabled listener runs (QUIC excepted, as EMQX's
# boot does when QUIC is missing). A broker without any MQTT authenticator would let every client in: the gate keeps
# its listeners closed, says so once, and opens them as soon as one is added (for example on the dashboard).
#
# Exit 0 once the listeners are open. Exit 1 when they cannot be opened: not within WOOW_EMQX_GATE_SECONDS (default
# 300 s; the unit's TimeoutStartSec=600 covers it), a listener fails to start, the broker booted with its listeners
# on (the boot setting did not reach it, or a listener ran before the gate opened them), or the container stopped.
# Before it exits 1 it stops every listener that runs, then the broker container (podman stop -t 30: EMQX's own
# shutdown, or SIGKILL when it does not end within 30 s, which the gate then reports): after a failed start systemd
# skips ExecStop=, Quadlet's podman rm among them, and would kill the broker only after TimeoutStopSec. The start of
# emqx.service then fails visibly, and Restart=always starts the broker again: it never runs with its listeners closed
# behind a successful start, and never opens them before authentication and authorization.
#
# A stop or restart that arrives while emqx.service is still "activating" (this gate runs, or it has opened the
# listeners and systemd has not marked the unit active yet) skips ExecStop= as well, the unit's listener stop and
# Quadlet's podman rm (systemd runs ExecStop= only for a service that finished starting). systemd sends SIGTERM to this
# script and to conmon (KillMode=mixed), conmon passes it on to EMQX, which shuts down, and Quadlet's ExecStopPost=
# (podman rm -f) removes the container once conmon has ended; the unit then ends "failed" (result signal). Before the
# open the MQTT listeners are closed, so no client can log in while that shutdown runs. After the open they are not:
# EMQX 5.8.9 stops its applications first and its listeners last, and a client that logs in between gets its password
# logged (the e2e phase stop-after-open reproduces it with this gate's previous version). So before the call opens the
# listeners it installs a debug function (sys:install/3) in erl_signal_server, the broker process that receives the
# SIGTERM. It runs before EMQX's own handler starts the shutdown, waits until an open of this gate that is under way has
# ended, stops every listener that runs (the unit's ExecStop= call, made inside the broker, at most 10 s), says so in
# the journal ("listener-gate: SIGTERM ...") and removes itself; it changes nothing at a stop that comes after the
# unit's listener stop. A listener stop in ExecStopPost= would come too late: systemd runs it only after conmon has
# ended, that is after EMQX has shut down. erl_signal_server takes no install while it runs EMQX's own SIGTERM handler,
# and that handler returns only after EMQX's application stop (emqx_machine_boot:stop_apps/0) has run, which stops the
# emqx application and with it the hooks table that the readiness check reads. So after a SIGTERM that came first the
# install waits until then (at most 5 s: then it fails and the call opens nothing), and the call checks readiness once
# more after the install: a broker whose applications were stopped is not opened. This script ends at once on the
# SIGTERM (no trap: a trap would wait for the call under way, which the debug function covers).
#
# The broker's answer is read from emqx eval's standard output only, from the line where the answer starts: lines
# printed before it (warnings) are skipped, and podman's and nodetool's standard error never reaches the parser (it is
# shown in the messages instead). Prints a few lines to the unit's journal (listener names, times, reasons, podman's
# messages); nothing secret.
# Upstream: emqx/emqx#18356 (EMQX 5.8.12, 5.9.4, 5.10.5) and #18357 refuse connections until the node is ready.
# Drop this gate, and the ERL_AFLAGS line of the unit, once the image has them.
set -uo pipefail
c=woow-emqx
bound=${WOOW_EMQX_GATE_SECONDS:-300}
attempt=${WOOW_EMQX_GATE_ATTEMPT_SECONDS:-60}
# podman's and nodetool's standard error of the last call (kept apart from the answer); in the user's runtime
# directory, which a logout or reboot empties (systemd's SIGTERM ends the script before its EXIT trap)
ERR=$(mktemp "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/listener-gate.XXXXXX" 2>/dev/null) || ERR=''
trap '[[ -z $ERR ]] || rm -f -- "$ERR"' EXIT

# The listener stop of the unit's ExecStop= (scripts/common.sh EMQX_STOP_LISTENERS_EVAL).
STOP_EVAL='[{Id, emqx_listeners:stop_listener(Id)} || {Id, #{running := true}} <- emqx_listeners:list()].'
# One attempt: waits up to 30 s inside the broker for readiness (by the clock: one look can block up to 5 s), then
# opens, well within the attempt's own limit. Never raises; the answer is one of
#   {woow_gate,open,Ids}  {woow_gate,waiting,Why}  {woow_gate,ungated,What}  {woow_gate,failed,Started,Closed}
#   {woow_gate,error,Class,Reason}
# Why: booting | authn | no_authenticator | authz | opening | {unreadable,Class,Reason} (opening: another call of the
# gate is opening them right now). What: the broker's effective boot_modules, or the listeners that ran before the gate
# opened them. A call that repeats an earlier one of the same broker run (its answer was lost) finds the gate's mark and
# reports the listeners open again. Before the open: the registered name woow_listener_gate_opening marks the call that
# opens, the SIGTERM hook (StopFirst, see above) goes into erl_signal_server once per broker run, and readiness is
# checked again.
read -r -d '' GATE_EVAL <<'ERL'
try
  Opened = persistent_term:get(woow_listener_gate, false) =:= opened,
  BootModules = application:get_env(emqx, boot_modules),
  Actions = fun(Hook) -> [emqx_hooks:callback_action(Cb) || Cb <- emqx_hooks:lookup(Hook)] end,
  Has = fun(Mod, Fun, Acts) -> lists:any(fun({M0, F0, _}) -> M0 =:= Mod andalso F0 =:= Fun; (_) -> false end, Acts) end,
  Authenticators = fun() -> lists:any(fun(Chain) -> element(3, Chain) =/= [] end, ets:tab2list(emqx_authn_chains)) end,
  NotReady = fun() ->
               Apps = [App || {App, _, _} <- application:which_applications(5000)],
               Authn = Actions('client.authenticate'),
               Authz = Actions('client.authorize'),
               AuthnDeny = Has(emqx_authn_chains, authenticate_deny, Authn),
               AuthnHook = Has(emqx_authn_chains, authenticate, Authn),
               case lists:member(emqx_machine, Apps) of
                 false -> booting;
                 true when AuthnDeny -> authn;
                 true when not AuthnHook ->
                   case Authenticators() of
                     true -> authn;
                     false -> no_authenticator
                   end;
                 true ->
                   case Has(emqx_authz, authorize, Authz) andalso not Has(emqx_authz, authorize_deny, Authz) of
                     true -> ready;
                     false -> authz
                   end
               end
             end,
  Until = erlang:monotonic_time(millisecond) + 30000,
  Wait = fun Loop() ->
           Why = try NotReady() catch WhyClass:WhyReason -> {unreadable, WhyClass, WhyReason} end,
           case Why =:= ready orelse erlang:monotonic_time(millisecond) >= Until of
             true -> Why;
             false -> timer:sleep(500), Loop()
           end
         end,
  StopFirst = fun(armed, {in, {notify, sigterm}}, _) ->
                    try
                      Deadline = erlang:monotonic_time(millisecond) + 10000,
                      Opening = fun OpeningLoop() ->
                                  case whereis(woow_listener_gate_opening) =/= undefined andalso
                                       erlang:monotonic_time(millisecond) < Deadline of
                                    true -> timer:sleep(10), OpeningLoop();
                                    false -> ok
                                  end
                                end,
                      ok = Opening(),
                      {Stopper, Ref} = spawn_monitor(fun() -> exit({stopped, [{Id, emqx_listeners:stop_listener(Id)} || {Id, #{running := true}} <- emqx_listeners:list()]}) end),
                      Stopped = receive
                                  {'DOWN', Ref, process, Stopper, Down} -> Down
                                after 10000 -> exit(Stopper, kill), demonitor(Ref, [flush]), timeout
                                end,
                      case Stopped of
                        {stopped, []} -> ok;
                        _ -> io:format(user, "listener-gate: SIGTERM while the MQTT listeners ran: stopped them before the broker's own shutdown: ~W~n", [Stopped, 30])
                      end
                    catch _:_ -> ok
                    end,
                    done;
                 (FunState, _, _) -> FunState
              end,
  case Opened orelse BootModules =:= {ok, [broker]} of
    false -> {woow_gate, ungated, BootModules};
    true ->
      case Wait() of
        ready ->
          Running = [Id || {Id, #{running := true}} <- emqx_listeners:list()],
          case Opened orelse Running =:= [] of
            false -> {woow_gate, ungated, Running};
            true ->
              case catch register(woow_listener_gate_opening, self()) of
                true ->
                  try
                    ok = sys:install(erl_signal_server, {woow_listener_gate, StopFirst, armed}, 5000),
                    Again = try NotReady() catch AgainClass:AgainReason -> {unreadable, AgainClass, AgainReason} end,
                    case Again of
                      ready ->
                        ok = persistent_term:put(woow_listener_gate, opened),
                        ok = application:unset_env(emqx, boot_modules),
                        Started = try emqx_listeners:start() catch StartClass:StartReason -> {StartClass, StartReason} end,
                        Closed = [Id || {Id, #{enable := true, running := false}} <- emqx_listeners:list(),
                                        not lists:prefix("quic:", atom_to_list(Id))],
                        case {Started, Closed} of
                          {ok, []} -> {woow_gate, open, [Id || {Id, #{running := true}} <- emqx_listeners:list()]};
                          _ -> {woow_gate, failed, Started, Closed}
                        end;
                      _ -> {woow_gate, waiting, Again}
                    end
                  after
                    catch unregister(woow_listener_gate_opening)
                  end;
                _ -> {woow_gate, waiting, opening}
              end
          end;
        Why -> {woow_gate, waiting, Why}
      end
  end
catch Class:Reason -> {woow_gate, error, Class, Reason}
end.
ERL

say() { printf 'listener-gate: %s\n' "$*"; }
# emqx_eval <seconds> <expression>: one bounded emqx eval in the broker container. Its standard output (the answer)
# goes to $out, its standard error (podman's and nodetool's) to $ERR; returns its status.
emqx_eval() { out=$(timeout --kill-after=5 "$1" podman exec "$c" /opt/emqx/bin/emqx eval "$2" 2>"${ERR:-/dev/null}"); }
# errors: the standard error of the last call on one line (empty when there was none)
errors() { [[ -n $ERR ]] || return 0; tr -s '[:space:]' ' ' <"$ERR" | sed 's/^ //; s/ $//' | cut -c1-400; }
# answer: the gate's answer in $out without whitespace, from the line where it starts (emqx eval prints it with ~p, so
# it begins a line) to the end: lines printed before it are skipped. Empty when there is none.
answer() { sed -n '/^[[:space:]]*{woow_gate,/,$p' <<<"$out" | tr -d '[:space:]'; }
# answer_text: the same, with its spaces kept (one line), for the messages
answer_text() { sed -n '/^[[:space:]]*{woow_gate,/,$p' <<<"$out" | tr -s '[:space:]' ' ' | sed 's/ $//'; }
# no_answer: why a call gave no answer, for the messages: its last line of output, else its standard error
no_answer() {
  local line
  line=$(grep -v '^[[:space:]]*$' <<<"$out" | tail -n 1)
  [[ -n $line ]] || line=$(errors)
  printf '%s' "${line:-no output}"
}
running() { [[ $(podman container inspect --format '{{.State.Running}}' "$c" 2>/dev/null) == true ]]; }
now_ns() { date +%s%N; }
t0=$(now_ns)
# secs <from_ns>: seconds since then, one decimal
secs() { local d=$((($(now_ns) - $1) / 100000000)); printf '%d.%d' $((d / 10)) $((d % 10)); }
elapsed() { secs "$t0"; }

# stop_container: podman stop -t 30 (EMQX's own shutdown, SIGKILL after 30 s), bounded; says what happened, with
# podman's own messages
stop_container() {
  local t1 rc=0 err took
  t1=$(now_ns)
  timeout --kill-after=5 45 podman stop -t 30 "$c" >/dev/null 2>"${ERR:-/dev/null}" || rc=$?
  took=$(secs "$t1") err=$(errors)
  if ((rc == 124 || rc == 137)); then
    say "could not stop $c: podman stop gave no answer within 45 s; systemd stops it after TimeoutStopSec${err:+ (podman: $err)}"
  elif ((rc != 0)); then
    say "could not stop $c with podman stop (exit $rc); systemd stops it after TimeoutStopSec${err:+ (podman: $err)}"
  elif [[ $err == *SIGKILL* ]] || { [[ -z $ERR ]] && ((${took%.*} >= 30)); }; then
    say "killed $c: it did not stop within podman stop's 30 s, so podman sent SIGKILL after $took s (no clean shutdown of EMQX); systemd can start it again${err:+ (podman: $err)}"
  else
    say "stopped $c (podman stop, $took s), so that systemd can start it again${err:+ (podman: $err)}"
  fi
}

fail() {
  say "ERROR: $*"
  local out
  if running; then
    if emqx_eval 20 "$STOP_EVAL"; then
      say "stopped the MQTT listeners that ran: $(tr -d '[:space:]' <<<"$out")"
    fi
    stop_container
  fi
  say "the MQTT listeners of $c stay closed and this start of the broker fails"
  exit 1
}

say "waiting until authentication and authorization of $c are ready, then opening its MQTT listeners (at most $bound s)"
deadline=$((SECONDS + bound))
last='no answer yet' told=''
while :; do
  running || fail "$c stopped before its MQTT listeners were opened ($last)"
  rc=0
  emqx_eval "$attempt" "$GATE_EVAL" || rc=$?
  a=$(answer)
  case $rc:$a in
    "0:{woow_gate,open,"*)
      ids=$(grep -oE "'[a-z]+:[^']+'" <<<"$a" | tr -d "'" | tr '\n' ' ')
      say "authentication and authorization are ready: opened the MQTT listeners of $c $(elapsed) s after the start: ${ids% }"
      exit 0 ;;
    "0:{woow_gate,waiting,booting}"*) last='the broker'"'"'s applications are still starting' ;;
    "0:{woow_gate,waiting,authn}"*) last='authentication is not in place yet' ;;
    "0:{woow_gate,waiting,authz}"*) last='authorization is not in place yet' ;;
    "0:{woow_gate,waiting,opening}"*) last='an earlier call of the gate is still opening the listeners' ;;
    "0:{woow_gate,waiting,no_authenticator}"*)
      last='no MQTT authenticator is configured: EMQX would let every client in, so the listeners stay closed until one is added'
      [[ $told == no_authenticator ]] || say "$last (for example on the dashboard: Access Control, Authentication)"
      told=no_authenticator ;;
    "0:{woow_gate,waiting,"*) last="the gate cannot read the broker's state yet: $(answer_text)" ;;
    "0:{woow_gate,ungated,"*) fail "$c booted with its MQTT listeners on: the boot setting (ERL_AFLAGS) did not take effect or a listener ran before the gate opened them: $(answer_text)" ;;
    "0:{woow_gate,failed,"* | "0:{woow_gate,error,"*) fail "could not open the MQTT listeners of $c: $(answer_text)" ;;
    124:* | 137:*) last="emqx eval gave no answer within $attempt s" ;;
    *) last="the broker does not answer yet: $(no_answer)" ;;
  esac
  ((SECONDS < deadline)) || fail "the MQTT listeners of $c were not opened within $bound s ($last)"
  sleep 1
done
