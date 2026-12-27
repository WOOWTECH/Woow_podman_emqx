#!/usr/bin/env bash
# tests/listener-gate-erlang.sh: the Erlang call that config/listener-gate.sh hands to emqx eval, on a plain Erlang VM
# with stand-ins for EMQX: the modules emqx_hooks and emqx_listeners, the applications emqx and emqx_machine. Needs erl
# and erlc (CI installs erlang-base from the Ubuntu archive). Each case starts a VM, reads the call from the script,
# parses and evaluates it the way emqx eval does (erl_scan, erl_parse, erl_eval) and checks the answer, the emqx
# application's boot_modules afterwards and how often emqx_listeners:start/0 ran:
#   open                    ready: the listeners open, boot_modules is back to EMQX's default, one start
#   open_no_authenticator   an empty authentication chain (no authenticate hook at all) is ready too
#   waiting_machine         emqx_machine not started yet (applications still booting): waiting, nothing opened
#   waiting_authn           authentication not initialized (its authenticate_deny hook): waiting, nothing opened
#   waiting_authz           authorization not initialized (authorize_deny): waiting, nothing opened
#   waiting_hooks_crash     the hooks cannot be read yet: waiting, nothing opened, no exception
#   failed_start            a listener does not start (emqx_listeners:start/0 raises): failed, with the reason
#   failed_closed           start returns, but an enabled listener still does not run: failed, naming it
#   ungated                 a VM started without the boot setting: ungated, nothing opened
# The four waiting cases take 30 s each: the call waits that long inside the broker before it answers.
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
lookup(Hook) ->
    case persistent_term:get(stub_hooks_crash, false) of
        true -> error(stub_crash);
        false -> maps:get(Hook, persistent_term:get(stub_hooks, #{}), [])
    end.
callback_action(Callback) -> Callback.
ERL
cat >"$T/emqx_listeners.erl" <<'ERL'
%% stand-in: an enabled tcp:default (runs once start/0 opened it), an enabled quic:default that never runs (QUIC
%% missing), a disabled ws:off
-module(emqx_listeners).
-export([start/0, list/0]).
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
            Verdict = case check(Case, Answer, Env, Starts) of true -> "ok  "; false -> "FAIL" end,
            io:format("~s ~s: ~p (boot_modules ~p, emqx_listeners:start/0 ran ~p time(s))~n",
                      [Verdict, Case, Answer, Env, Starts]),
            halt(case Verdict of "ok  " -> 0; _ -> 1 end)
    end.

hooks(Authn, Authz) ->
    persistent_term:put(stub_hooks, #{'client.authenticate' => Authn, 'client.authorize' => Authz}).

ready() ->
    ok = application:start(emqx_machine),
    hooks([{emqx_authn_chains, authenticate, []}], [{emqx_authz, authorize, [[]]}]).

setup("open") -> ready();
setup("open_no_authenticator") -> ready(), hooks([], [{emqx_authz, authorize, [[]]}]);
setup("waiting_machine") -> hooks([{emqx_authn_chains, authenticate, []}], [{emqx_authz, authorize, [[]]}]);
setup("waiting_authn") -> ready(), hooks([{emqx_authn_chains, authenticate_deny, []}], [{emqx_authz, authorize, [[]]}]);
setup("waiting_authz") -> ready(), hooks([{emqx_authn_chains, authenticate, []}], [{emqx_authz, authorize_deny, []}]);
setup("waiting_hooks_crash") -> ready(), persistent_term:put(stub_hooks_crash, true);
setup("failed_start") ->
    ready(), persistent_term:put(stub_start, {raise, {failed_to_start, "tcp:default(0.0.0.0:1883) : eaddrinuse"}});
setup("failed_closed") -> ready(), persistent_term:put(stub_start, stays_closed);
setup("ungated") -> ready().

check("open", {woow_gate, open, ['tcp:default']}, undefined, 1) -> true;
check("open_no_authenticator", {woow_gate, open, ['tcp:default']}, undefined, 1) -> true;
check("waiting_" ++ _, {woow_gate, waiting}, {ok, [broker]}, 0) -> true;
check("failed_start", {woow_gate, failed, {error, {failed_to_start, "tcp:default" ++ _}}, ['tcp:default']}, undefined, 1) -> true;
check("failed_closed", {woow_gate, failed, ok, ['tcp:default']}, undefined, 1) -> true;
check("ungated", {woow_gate, ungated}, undefined, 0) -> true;
check(_, _, _, _) -> false.
ERL
printf '%s\n' '{application, emqx, [{description, "stand-in"}, {vsn, "0"}, {modules, []}, {registered, []}, {applications, [kernel, stdlib]}]}.' >"$T/emqx.app"
printf '%s\n' '{application, emqx_machine, [{description, "stand-in"}, {vsn, "0"}, {modules, []}, {registered, []}, {applications, [kernel, stdlib]}]}.' >"$T/emqx_machine.app"
(cd "$T" && erlc emqx_hooks.erl emqx_listeners.erl gate_case.erl)

fails=0
# erl_case <case> <expression file> [erl arguments]: one VM, one case
erl_case() {
  local c=$1 expr=$2 out
  shift 2
  if out=$(cd "$T" && GATE_CASE=$c GATE_EXPR=$expr timeout 120 erl -noshell -pa "$T" "$@" -eval 'gate_case:main()' 2>&1); then
    printf '%s\n' "$out"
  else
    printf '%s\n' "$out"
    [[ $out == FAIL* ]] || echo "FAIL $c: the VM ended without a verdict"
    fails=$((fails + 1))
  fi
}

for c in open open_no_authenticator waiting_machine waiting_authn waiting_authz waiting_hooks_crash failed_start failed_closed; do
  erl_case "$c" "$T/gate.expr" -emqx boot_modules '[broker]'
done
erl_case ungated "$T/gate.expr"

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

((fails == 0)) && echo 'listener-gate-erlang: all cases passed' || echo "listener-gate-erlang: $fails case(s) failed"
((fails == 0))
