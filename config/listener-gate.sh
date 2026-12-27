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
#   - authentication is initialized (emqx_authn_chains no longer holds its authenticate_deny hook),
#   - authorization is initialized (emqx_authz holds its authorize hook, no longer authorize_deny),
# gives boot_modules back to EMQX's default (so that a shutdown stops the listeners again), opens them with
# emqx_listeners:start/0 (the call of EMQX's own boot; it starts every enabled listener and installs their config
# handlers) and checks that every enabled listener runs (QUIC excepted, as EMQX's boot does when QUIC is missing).
#
# Exit 0 once the listeners are open. Exit 1 when they cannot be opened: not within WOOW_EMQX_GATE_SECONDS (default
# 300 s; the unit's TimeoutStartSec=600 covers it), a listener fails to start, the broker booted with its listeners
# on (the boot setting did not reach it), or the container stopped. Before it exits 1 it stops every listener that
# runs, then the broker container (podman stop, EMQX's own shutdown): after a failed start systemd skips ExecStop=,
# Quadlet's podman rm among them, and would kill the broker only after TimeoutStopSec. The start of emqx.service then
# fails visibly, and Restart=always starts the broker again: it never runs with its listeners closed behind a
# successful start, and never opens them before authentication and authorization.
#
# Prints a few lines to the unit's journal (listener names, times, errors); nothing secret.
# Upstream: emqx/emqx#18356 (EMQX 5.8.12, 5.9.4, 5.10.5) and #18357 refuse connections until the node is ready.
# Drop this gate, and the ERL_AFLAGS line of the unit, once the image has them.
set -uo pipefail
c=woow-emqx
bound=${WOOW_EMQX_GATE_SECONDS:-300}
attempt=${WOOW_EMQX_GATE_ATTEMPT_SECONDS:-60}

# The listener stop of the unit's ExecStop= (scripts/common.sh EMQX_STOP_LISTENERS_EVAL).
STOP_EVAL='[{Id, emqx_listeners:stop_listener(Id)} || {Id, #{running := true}} <- emqx_listeners:list()].'
# One attempt: waits up to 30 s inside the broker for readiness (by the clock: one look can block up to 5 s), then
# opens, well within the attempt's own limit. Never raises; the result is one of
#   {woow_gate,open,Ids}  {woow_gate,waiting}  {woow_gate,ungated}  {woow_gate,failed,Started,Closed}
#   {woow_gate,error,Class,Reason}
read -r -d '' GATE_EVAL <<'ERL'
try
  Gated = case init:get_argument(emqx) of
            {ok, EmqxArgs} -> lists:member(["boot_modules", "[broker]"], EmqxArgs);
            _ -> false
          end,
  Actions = fun(Hook) -> [emqx_hooks:callback_action(Cb) || Cb <- emqx_hooks:lookup(Hook)] end,
  Has = fun(Mod, Fun, Acts) -> lists:any(fun({M0, F0, _}) -> M0 =:= Mod andalso F0 =:= Fun; (_) -> false end, Acts) end,
  Ready = fun() ->
            Apps = [App || {App, _, _} <- application:which_applications(5000)],
            Authn = Actions('client.authenticate'),
            Authz = Actions('client.authorize'),
            lists:member(emqx_machine, Apps)
              andalso not Has(emqx_authn_chains, authenticate_deny, Authn)
              andalso Has(emqx_authz, authorize, Authz)
              andalso not Has(emqx_authz, authorize_deny, Authz)
          end,
  Until = erlang:monotonic_time(millisecond) + 30000,
  Wait = fun Loop() ->
           case catch Ready() of
             true -> true;
             _ ->
               case erlang:monotonic_time(millisecond) < Until of
                 true -> timer:sleep(500), Loop();
                 false -> false
               end
           end
         end,
  case Gated of
    false -> {woow_gate, ungated};
    true ->
      case Wait() of
        false -> {woow_gate, waiting};
        true ->
          ok = application:unset_env(emqx, boot_modules),
          Started = try emqx_listeners:start() catch StartClass:StartReason -> {StartClass, StartReason} end,
          Closed = [Id || {Id, #{enable := true, running := false}} <- emqx_listeners:list(),
                          not lists:prefix("quic:", atom_to_list(Id))],
          case {Started, Closed} of
            {ok, []} -> {woow_gate, open, [Id || {Id, #{running := true}} <- emqx_listeners:list()]};
            _ -> {woow_gate, failed, Started, Closed}
          end
      end
  end
catch Class:Reason -> {woow_gate, error, Class, Reason}
end.
ERL

say() { printf 'listener-gate: %s\n' "$*"; }
emqx_eval() { timeout --kill-after=5 "$1" podman exec "$c" /opt/emqx/bin/emqx eval "$2" 2>&1; }
running() { [[ $(podman container inspect --format '{{.State.Running}}' "$c" 2>/dev/null) == true ]]; }
t0=$(date +%s%N)
elapsed() { local d=$((($(date +%s%N) - t0) / 100000000)); printf '%d.%d' $((d / 10)) $((d % 10)); }
fail() {
  say "ERROR: $*"
  local out
  if running; then
    if out=$(emqx_eval 20 "$STOP_EVAL"); then
      say "stopped the MQTT listeners that ran: $(tr -d '[:space:]' <<<"$out")"
    fi
    if timeout --kill-after=5 45 podman stop -t 30 "$c" >/dev/null 2>&1; then
      say "stopped $c (podman stop), so that systemd can start it again"
    else
      say "could not stop $c with podman stop; systemd stops it after TimeoutStopSec"
    fi
  fi
  say "the MQTT listeners of $c stay closed and this start of the broker fails"
  exit 1
}

say "waiting until authentication and authorization of $c are ready, then opening its MQTT listeners (at most $bound s)"
deadline=$((SECONDS + bound))
last='no answer yet'
while :; do
  running || fail "$c stopped before its MQTT listeners were opened ($last)"
  rc=0
  out=$(emqx_eval "$attempt" "$GATE_EVAL") || rc=$?
  flat=$(tr -d '[:space:]' <<<"$out")
  case $rc:$flat in
    "0:{woow_gate,open,"*)
      ids=$(grep -oE "'[a-z]+:[^']+'" <<<"$flat" | tr -d "'" | tr '\n' ' ')
      say "authentication and authorization are ready: opened the MQTT listeners of $c $(elapsed) s after the start: ${ids% }"
      exit 0 ;;
    "0:{woow_gate,waiting}") last='authentication or authorization not ready yet' ;;
    "0:{woow_gate,ungated}") fail "$c booted with its MQTT listeners on: the boot setting (ERL_AFLAGS) did not reach it" ;;
    "0:{woow_gate,failed,"* | "0:{woow_gate,error,"*) fail "could not open the MQTT listeners of $c: $(tr -s '[:space:]' ' ' <<<"$out")" ;;
    124:* | 137:*) last="emqx eval gave no answer within $attempt s" ;;
    *) last="the broker does not answer yet: $(tail -n 1 <<<"$out")" ;;
  esac
  ((SECONDS < deadline)) || fail "the MQTT listeners of $c were not opened within $bound s ($last)"
  sleep 1
done
