#!/usr/bin/env bash
# tests/listener-gate-erlang.sh: the Erlang call that config/listener-gate.sh hands to emqx eval, on a plain Erlang VM
# with stand-ins for EMQX: the modules emqx_hooks and emqx_listeners, the table emqx_authn_chains, the applications
# emqx and emqx_machine. Needs erl and erlc (CI installs erlang-base from the Ubuntu archive). Each case starts a VM,
# reads the call from the script, parses and evaluates it the way emqx eval does (erl_scan, erl_parse, erl_eval) and
# checks the answer, the emqx application's boot_modules afterwards and how often emqx_listeners:start/0 ran:
#   open                      ready: the listeners open, boot_modules is back to EMQX's default, one start
#   waiting_machine           emqx_machine not started yet (applications still booting): waiting, nothing opened
#   waiting_authn             authentication not initialized (its authenticate_deny hook): waiting, nothing opened
#   waiting_authn_gap         the deny hook gone but the authenticate hook not there yet, with an authenticator
#                             configured (what 5.8.9 goes through between the two): waiting, nothing opened
#   waiting_no_authenticator  no authenticate hook because no authenticator is configured (EMQX would let every
#                             client in): waiting with that reason, nothing opened
#   waiting_authz             authorization not initialized (authorize_deny): waiting, nothing opened
#   waiting_hooks_crash       the hooks cannot be read yet: waiting (unreadable), nothing opened, no exception
#   failed_start              a listener does not start (emqx_listeners:start/0 raises): failed, with the reason
#   failed_closed             start returns, but an enabled listener still does not run: failed, naming it
#   ungated                   a VM started without the boot setting: ungated, nothing opened
#   ungated_env               the command line has the boot setting, but the effective boot_modules opens the
#                             listeners (what a later -emqx boot_modules flag makes of it): ungated, nothing opened
#   ungated_running           the boot setting is right, but a listener runs before the gate opened it: ungated,
#                             nothing opened, boot_modules left alone
#   open_again                a call that repeats one that already opened (its answer was lost; the gate's mark is
#                             there, boot_modules unset, the listeners run): open again
#   double_flag               the real command line with two -emqx boot_modules flags, [broker] then
#                             [broker,listeners]: the answer follows whichever the VM made effective (it says which)
#   opening                   another process holds the name that marks a call that opens: waiting (opening), nothing
#                             opened, the name left alone
#   ready_lost                readiness is gone when the call looks again after it installed the SIGTERM hook (a
#                             shutdown began): waiting, nothing opened
#   shutdown_first            erl_signal_server is busy in a handler for longer than the install's 5 s (EMQX's SIGTERM
#                             handler keeps it busy until EMQX has stopped its applications, after a SIGTERM that came
#                             first): the install of the hook times out after 5 s, nothing opened, the name free again
#   sigterm_stops_first       after the open a SIGTERM reaches the VM (erl_signal_server gets {notify, sigterm}, as from
#                             erts): the gate's hook stops the running listener with the unit's call, says so on the
#                             VM's output and removes itself
#   sigterm_waits_for_open    the same while another call is still opening (it holds the name and opens 300 ms later):
#                             the hook waits for that open, then stops the listener it opened
#   sigterm_after_stop        the same after the unit's listener stop (no listener runs): the hook stops nothing, says
#                             nothing and removes itself
# The default SIGTERM handler of these VMs (erl_signal_handler, which would stop them) is removed in the sigterm cases.
# Every case also checks where the hook is: in erl_signal_server once the call opened (or tried to), nowhere before.
# The six waiting cases take 30 s each: the call waits that long inside the broker before it answers.
# It also parses the other calls the package hands to emqx eval: the unit's listener stop, scripts/common.sh's
# listener stop and start, and the listener check of tests/stop-path-e2e.sh.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/.." && pwd -P)
if ! command -v erl >/dev/null || ! command -v erlc >/dev/null; then
  echo 'tests/listener-gate-erlang.sh: needs erl and erlc (for example the erlang-base package)' >&2
  exit 2
fi
T=$(mktemp -d "${TMPDIR:-/tmp}/emqx-listener-gate-erlang.XXXXXX")
trap 'rm -rf -- "$T"' EXIT

sed -n "/<<'ERL'\$/,/^ERL\$/p" "$REPO/config/listener-gate.sh" | sed '1d;$d' >"$T/gate.expr"
[[ -s $T/gate.expr ]] || { echo 'FAIL config/listener-gate.sh has no quoted ERL heredoc'; exit 1; }

cat >"$T/emqx_hooks.erl" <<'ERL'
%% stand-in: lookup/1 returns the actions themselves, callback_action/1 passes them through
-module(emqx_hooks).
-export([lookup/1, callback_action/1]).
%% stub_hooks_later = {N, Hooks}: from the (N+1)th lookup on, Hooks (two lookups per readiness check)
lookup(Hook) ->
    N = persistent_term:get(stub_lookups, 0),
    persistent_term:put(stub_lookups, N + 1),
    case persistent_term:get(stub_hooks_crash, false) of
        true -> error(stub_crash);
        false ->
            Hooks = case persistent_term:get(stub_hooks_later, none) of
                        {After, Later} when N >= After -> Later;
                        _ -> persistent_term:get(stub_hooks, #{})
                    end,
            maps:get(Hook, Hooks, [])
    end.
callback_action(Callback) -> Callback.
ERL
cat >"$T/emqx_listeners.erl" <<'ERL'
%% stand-in: an enabled tcp:default (runs once start/0 opened it), an enabled quic:default that never runs (QUIC
%% missing), a disabled ws:off
-module(emqx_listeners).
-export([start/0, list/0, stop_listener/1]).
%% stop_listener/1 (the unit's listener stop): counts, remembers whether the listener ran, closes it
stop_listener(Id) ->
    persistent_term:put(stub_stops, persistent_term:get(stub_stops, 0) + 1),
    persistent_term:put(stub_stopped, [Id | persistent_term:get(stub_stopped, [])]),
    persistent_term:put(stub_running, false),
    ok.
start() ->
    persistent_term:put(stub_starts, persistent_term:get(stub_starts, 0) + 1),
    case persistent_term:get(stub_start, open) of
        open -> persistent_term:put(stub_running, true), ok;
        stays_closed -> ok;
        {raise, Reason} -> error(Reason)
    end.
list() ->
    Running = persistent_term:get(stub_running, false),
    [{'tcp:default', #{enable => true, running => Running}},
     {'quic:default', #{enable => true, running => false}},
     {'ws:off', #{enable => false, running => false}}].
ERL
cat >"$T/gate_case.erl" <<'ERL'
-module(gate_case).
-export([main/0]).

main() ->
    Case = os:getenv("GATE_CASE"),
    {ok, Bin} = file:read_file(os:getenv("GATE_EXPR")),
    {ok, Tokens, _} = erl_scan:string(binary_to_list(Bin)),
    {ok, Exprs} = erl_parse:parse_exprs(Tokens),
    case Case of
        "parse" ->
            io:format("ok   ~s parses (~p expression(s))~n", [os:getenv("GATE_EXPR"), length(Exprs)]),
            halt(0);
        _ ->
            ok = application:load(emqx),
            setup(Case),
            {value, Answer, _} = erl_eval:exprs(Exprs, []),
            Env = application:get_env(emqx, boot_modules),
            Starts = persistent_term:get(stub_starts, 0),
            %% shutdown_first: erl_signal_server is still busy here (it takes the install once it is free)
            Hooked = case Case of "shutdown_first" -> not_looked_at; _ -> hook() end,
            {Post, Info} = post(Case),
            Ok = check(Case, Answer, Env, Starts) andalso Post andalso
                 (Hooked =:= not_looked_at orelse Hooked =:= hook_expected(Case)),
            Verdict = case Ok of true -> "ok  "; false -> "FAIL" end,
            io:format("~s ~s: ~p (boot_modules ~p, emqx_listeners:start/0 ran ~p time(s), SIGTERM hook ~s~s)~n",
                      [Verdict, Case, Answer, Env, Starts,
                       case Hooked of true -> "installed"; false -> "absent"; not_looked_at -> "not looked at" end,
                       Info]),
            halt(case Verdict of "ok  " -> 0; _ -> 1 end)
    end.

%% hook(): the gate's SIGTERM hook sits in erl_signal_server (sys keeps it as {FuncId, {Func, State}})
hook() ->
    {status, _, _, [_, _, _, Debug | _]} = sys:get_status(erl_signal_server),
    lists:keymember(woow_listener_gate, 1, Debug).

%% the call installs the hook right before it opens, after the name and before its second readiness check
hook_expected(Case) ->
    lists:member(Case, ["open", "open_again", "failed_start", "failed_closed", "ready_lost", "sigterm_stops_first",
                        "sigterm_waits_for_open", "sigterm_after_stop"])
        orelse (Case =:= "double_flag" andalso persistent_term:get(stub_effective) =:= {ok, [broker]}).

%% sigterm(): what erts sends erl_signal_server on SIGTERM; returns once erl_signal_server has handled it (a system
%% call queues behind it)
sigterm() ->
    erl_signal_server ! {notify, sigterm},
    _ = sys:get_state(erl_signal_server, 30000),
    ok.

no_default_sigterm_handler() ->
    _ = gen_event:delete_handler(erl_signal_server, erl_signal_handler, []),
    false = lists:member(erl_signal_handler, gen_event:which_handlers(erl_signal_server)),
    ok.

%% post(Case) -> {passed, info}: what happens after the call (the SIGTERM cases)
post("sigterm_stops_first") ->
    ok = sigterm(),
    Stopped = persistent_term:get(stub_stopped, []),
    {Stopped =:= ['tcp:default'] andalso not persistent_term:get(stub_running, false) andalso not hook(),
     io_lib:format("; after a SIGTERM: stopped ~p, hook ~s", [Stopped, case hook() of true -> "still there"; false -> "gone" end])};
post("sigterm_waits_for_open") ->
    persistent_term:put(stub_running, false),
    Self = self(),
    _ = spawn(fun() ->
                  true = register(woow_listener_gate_opening, self()),
                  Self ! holds_the_name,
                  timer:sleep(300),
                  persistent_term:put(stub_running, true)
              end),
    receive holds_the_name -> ok after 5000 -> error(no_opener) end,
    T0 = erlang:monotonic_time(millisecond),
    ok = sigterm(),
    Took = erlang:monotonic_time(millisecond) - T0,
    Stopped = persistent_term:get(stub_stopped, []),
    {Stopped =:= ['tcp:default'] andalso Took >= 300 andalso not hook(),
     io_lib:format("; a SIGTERM while another call opens: stopped ~p after ~p ms", [Stopped, Took])};
post("sigterm_after_stop") ->
    persistent_term:put(stub_running, false),
    ok = sigterm(),
    Stops = persistent_term:get(stub_stops, 0),
    {Stops =:= 0 andalso not hook(), io_lib:format("; a SIGTERM after the listener stop: ~p stop(s)", [Stops])};
post("open") ->
    {whereis(woow_listener_gate_opening) =:= undefined, "; the name is free again"};
post("opening") ->
    Holder = persistent_term:get(stub_holder),
    {whereis(woow_listener_gate_opening) =:= Holder, "; the other call keeps the name"};
post("shutdown_first") ->
    erl_signal_server ! release,
    {whereis(woow_listener_gate_opening) =:= undefined andalso persistent_term:get(woow_listener_gate, none) =:= none,
     "; no mark, the name is free again"};
post(_) ->
    {true, ""}.

hooks(Authn, Authz) ->
    persistent_term:put(stub_hooks, #{'client.authenticate' => Authn, 'client.authorize' => Authz}).

%% chains(N): the authentication table with N chains that hold an authenticator (EMQX deletes a chain that has none)
chains(N) ->
    emqx_authn_chains = ets:new(emqx_authn_chains, [named_table, public, set, {keypos, 2}]),
    lists:foreach(fun(I) ->
                      true = ets:insert(emqx_authn_chains, {chain, list_to_atom("mqtt:chain" ++ integer_to_list(I)),
                                                            [authenticator]})
                  end, lists:seq(1, N)).

ready() ->
    ok = application:start(emqx_machine),
    chains(1),
    hooks([{emqx_authn_chains, authenticate, []}], [{emqx_authz, authorize, [[]]}]).

setup("open") -> ready();
setup("waiting_machine") ->
    chains(1), hooks([{emqx_authn_chains, authenticate, []}], [{emqx_authz, authorize, [[]]}]);
setup("waiting_authn") -> ready(), hooks([{emqx_authn_chains, authenticate_deny, []}], [{emqx_authz, authorize, [[]]}]);
setup("waiting_authn_gap") -> ready(), hooks([], [{emqx_authz, authorize, [[]]}]);
setup("waiting_no_authenticator") ->
    ok = application:start(emqx_machine), chains(0), hooks([], [{emqx_authz, authorize, [[]]}]);
setup("waiting_authz") -> ready(), hooks([{emqx_authn_chains, authenticate, []}], [{emqx_authz, authorize_deny, []}]);
setup("waiting_hooks_crash") -> ready(), persistent_term:put(stub_hooks_crash, true);
setup("failed_start") ->
    ready(), persistent_term:put(stub_start, {raise, {failed_to_start, "tcp:default(0.0.0.0:1883) : eaddrinuse"}});
setup("failed_closed") -> ready(), persistent_term:put(stub_start, stays_closed);
setup("ungated") -> ready();
setup("ungated_env") -> ready(), ok = application:set_env(emqx, boot_modules, [broker, listeners]);
setup("ungated_running") -> ready(), persistent_term:put(stub_running, true);
setup("open_again") ->
    ready(), persistent_term:put(woow_listener_gate, opened), ok = application:unset_env(emqx, boot_modules),
    persistent_term:put(stub_running, true);
setup("opening") ->
    ready(),
    Self = self(),
    Holder = spawn(fun() -> true = register(woow_listener_gate_opening, self()), Self ! holds_the_name,
                            receive stop -> ok end end),
    receive holds_the_name -> ok after 5000 -> error(no_holder) end,
    persistent_term:put(stub_holder, Holder);
setup("ready_lost") ->
    ready(),
    persistent_term:put(stub_hooks_later, {2, #{'client.authenticate' => [{emqx_authn_chains, authenticate_deny, []}],
                                               'client.authorize' => [{emqx_authz, authorize, [[]]}]}});
setup("shutdown_first") ->
    ready(),
    ok = gen_event:add_handler(erl_signal_server, busy_handler, []),
    ok = gen_event:notify(erl_signal_server, block);
setup("sigterm_" ++ _) -> ready(), no_default_sigterm_handler();
setup("double_flag") ->
    ready(),
    Effective = application:get_env(emqx, boot_modules),
    io:format("info double_flag: init:get_argument(emqx) = ~p; the effective boot_modules = ~p~n",
              [init:get_argument(emqx), Effective]),
    persistent_term:put(stub_effective, Effective).

check("open", {woow_gate, open, ['tcp:default']}, undefined, 1) -> persistent_term:get(woow_listener_gate, none) =:= opened;
check("waiting_machine", {woow_gate, waiting, booting}, {ok, [broker]}, 0) -> true;
check("waiting_authn", {woow_gate, waiting, authn}, {ok, [broker]}, 0) -> true;
check("waiting_authn_gap", {woow_gate, waiting, authn}, {ok, [broker]}, 0) -> true;
check("waiting_no_authenticator", {woow_gate, waiting, no_authenticator}, {ok, [broker]}, 0) -> true;
check("waiting_authz", {woow_gate, waiting, authz}, {ok, [broker]}, 0) -> true;
check("waiting_hooks_crash", {woow_gate, waiting, {unreadable, error, stub_crash}}, {ok, [broker]}, 0) -> true;
check("failed_start", {woow_gate, failed, {error, {failed_to_start, "tcp:default" ++ _}}, ['tcp:default']}, undefined, 1) -> true;
check("failed_closed", {woow_gate, failed, ok, ['tcp:default']}, undefined, 1) -> true;
check("ungated", {woow_gate, ungated, undefined}, undefined, 0) -> true;
check("ungated_env", {woow_gate, ungated, {ok, [broker, listeners]}}, {ok, [broker, listeners]}, 0) -> true;
check("ungated_running", {woow_gate, ungated, ['tcp:default']}, {ok, [broker]}, 0) -> true;
check("open_again", {woow_gate, open, ['tcp:default']}, undefined, 1) -> true;
check("opening", {woow_gate, waiting, opening}, {ok, [broker]}, 0) -> persistent_term:get(woow_listener_gate, none) =:= none;
check("ready_lost", {woow_gate, waiting, authn}, {ok, [broker]}, 0) -> persistent_term:get(woow_listener_gate, none) =:= none;
check("shutdown_first", {woow_gate, error, exit, {timeout, _}}, {ok, [broker]}, 0) -> true;
check("sigterm_" ++ _, {woow_gate, open, ['tcp:default']}, undefined, 1) -> true;
check("double_flag", Answer, Env, Starts) ->
    case persistent_term:get(stub_effective) of
        {ok, [broker]} -> Answer =:= {woow_gate, open, ['tcp:default']} andalso Env =:= undefined andalso Starts =:= 1;
        Effective -> Answer =:= {woow_gate, ungated, Effective} andalso Env =:= Effective andalso Starts =:= 0
    end;
check(_, _, _, _) -> false.
ERL
cat >"$T/busy_handler.erl" <<'ERL'
%% an erl_signal_server handler that blocks on the event block until it gets release (bounded), as EMQX's SIGTERM
%% handler blocks while it waits for the broker's shutdown
-module(busy_handler).
-behaviour(gen_event).
-export([init/1, handle_event/2, handle_call/2, handle_info/2, terminate/2]).
init(_) -> {ok, []}.
handle_event(block, S) -> receive release -> ok after 60000 -> ok end, {ok, S};
handle_event(_, S) -> {ok, S}.
handle_call(_, S) -> {ok, ok, S}.
handle_info(_, S) -> {ok, S}.
terminate(_, _) -> ok.
ERL
printf '%s\n' '{application, emqx, [{description, "stand-in"}, {vsn, "0"}, {modules, []}, {registered, []}, {applications, [kernel, stdlib]}]}.' >"$T/emqx.app"
printf '%s\n' '{application, emqx_machine, [{description, "stand-in"}, {vsn, "0"}, {modules, []}, {registered, []}, {applications, [kernel, stdlib]}]}.' >"$T/emqx_machine.app"
(cd "$T" && erlc emqx_hooks.erl emqx_listeners.erl busy_handler.erl gate_case.erl)

fails=0
# erl_case <case> <expression file> [erl arguments]: one VM, one case
erl_case() {
  local c=$1 expr=$2 out
  shift 2
  # stdin from /dev/null: erl would otherwise read the input of the loop below and end it after its first call
  if out=$(cd "$T" && GATE_CASE=$c GATE_EXPR=$expr timeout 120 erl -noshell -pa "$T" "$@" -eval 'gate_case:main()' 2>&1 </dev/null); then
    printf '%s\n' "$out" | tee "$T/out-$c"
  else
    printf '%s\n' "$out"
    [[ $out == FAIL* ]] || echo "FAIL $c: the VM ended without a verdict"
    fails=$((fails + 1))
  fi
}

for c in open waiting_machine waiting_authn waiting_authn_gap waiting_no_authenticator waiting_authz waiting_hooks_crash \
  failed_start failed_closed ungated_env ungated_running open_again opening ready_lost shutdown_first \
  sigterm_stops_first sigterm_waits_for_open sigterm_after_stop; do
  erl_case "$c" "$T/gate.expr" -emqx boot_modules '[broker]'
done
# the hook speaks on the VM's own output (the container log) when it stopped a listener, and only then
hook_line='listener-gate: SIGTERM while the MQTT listeners ran: stopped them before the broker'"'"'s own shutdown: {stopped,['"{'tcp:default',ok}]}"
for c in sigterm_stops_first sigterm_waits_for_open; do
  if grep -qxF "$hook_line" "$T/out-$c"; then echo "ok   $c: the hook said: $hook_line"; else echo "FAIL $c: no line [$hook_line]"; fails=$((fails + 1)); fi
done
if grep -qF 'listener-gate: SIGTERM' "$T/out-sigterm_after_stop"; then
  echo 'FAIL sigterm_after_stop: the hook spoke although no listener ran'
  fails=$((fails + 1))
else
  echo 'ok   sigterm_after_stop: the hook said nothing'
fi
erl_case ungated "$T/gate.expr"
erl_case double_flag "$T/gate.expr" -emqx boot_modules '[broker]' -emqx boot_modules '[broker,listeners]'

# The other calls handed to emqx eval parse too.
unit_stop=$(sed -nE 's|^ExecStop=-/usr/bin/timeout --kill-after=5 20 /usr/bin/podman exec woow-emqx /opt/emqx/bin/emqx eval "(.*)"$|\1|p' "$REPO/quadlet/emqx.container")
gate_stop=$(sed -n "s/^STOP_EVAL='\(.*\)'\$/\1/p" "$REPO/config/listener-gate.sh")
common_calls=$(
  # shellcheck source=../scripts/common.sh
  . "$REPO/scripts/common.sh"
  printf '%s\n%s\n' "$EMQX_STOP_LISTENERS_EVAL" "$EMQX_START_LISTENERS_EVAL"
)
e2e_check=$(sed -n "s/^LISTENERS_EVAL='\(.*\)'\$/\1/p" "$REPO/tests/stop-path-e2e.sh")
i=0
while IFS= read -r call; do
  i=$((i + 1))
  if [[ -z $call ]]; then echo "FAIL call $i is empty"; fails=$((fails + 1)); continue; fi
  printf '%s\n' "$call" >"$T/call-$i.expr"
  erl_case parse "$T/call-$i.expr"
done < <(printf '%s\n' "$unit_stop" "$gate_stop" "$common_calls" "$e2e_check")
if ((i != 5)); then echo "FAIL parsed $i calls, want 5 (the unit's stop, the gate's stop, two of scripts/common.sh, the e2e check)"; fails=$((fails + 1)); fi

((fails == 0)) && echo 'listener-gate-erlang: all cases passed' || echo "listener-gate-erlang: $fails case(s) failed"
((fails == 0))
