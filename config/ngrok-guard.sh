#!/bin/sh
# shellcheck shell=sh
# ngrok-guard.sh — the command of the optional tunnel container (woow-emqx-ngrok): it runs the tunnel
# (config/ngrok.sh, shared with the PaaS chart) only while EMQX checks the credentials of every client that
# comes in through it.
#
# ngrok forwards its public TCP address to EMQX's tcp:ngrok listener ($WOOW_NGROK_UPSTREAM, 127.0.0.1:1884 in
# the broker's network namespace) with a PROXY protocol header, so EMQX sees each client's real address. The
# listener has enable_authn = quick_deny_anonymous (quadlet/emqx.container): a client without a username is
# refused before authentication runs, every other client goes through EMQX's authentication chain. That chain
# is the Dashboard's to change (a Home Assistant import brings Home Assistant's), and EMQX 5.8 lets any client
# in while it has no enabled authenticator. So before the tunnel starts, and every $WOOW_NGROK_RECHECK seconds
# (30) while it runs, this script connects to the listener the way ngrok delivers a client and sends two MQTT
# 3.1.1 CONNECTs: one without a username, one with a random username and password. The tunnel runs only while
# EMQX refuses both with an authentication verdict, CONNACK 4 (bad username or password) or 5 (not authorized);
# any other answer (accepted, 1-3 or another code, none, or too late) stops it, its address is retracted (an
# empty WOOW_MQTT_PUBLIC_URL= line, read by scripts/ngrok-url.sh) and the reason logged, and the check repeats
# every $WOOW_NGROK_WAIT seconds (60). The LAN listeners and the topic authorization are not involved.
# The re-check interval bounds how long the tunnel stays open after authentication is turned off; a check is two
# small local connections and EMQX logs at most one authentication_failure warning a minute (log throttling),
# so every 30 s costs next to nothing.
#
# POSIX sh + busybox (the ngrok alpine image: nc, timeout, od, head, setsid); tests/test_ngrok_guard.py runs it
# under dash and busybox against a fake broker. Deliberately no `set -e`: a failing probe must not end the guard.
set -u

say() { echo "ngrok guard: $*"; }
# seconds <value> <default>: a positive whole number of seconds, else the default
seconds() { case $1 in '' | *[!0-9]* | 0) echo "$2" ;; *) echo "$1" ;; esac; }

supervisor=${WOOW_NGROK_SUPERVISOR:-/opt/woow/ngrok.sh}
recheck=$(seconds "${WOOW_NGROK_RECHECK:-}" 30)
wait_s=$(seconds "${WOOW_NGROK_WAIT:-}" 60)
retry=$(seconds "${WOOW_NGROK_RETRY:-}" 5)
hold=$(seconds "${WOOW_NGROK_PROBE_HOLD:-}" 2)
probe_timeout=$(seconds "${WOOW_NGROK_PROBE_TIMEOUT:-}" 8)
rounds=$(seconds "${WOOW_NGROK_GUARD_ROUNDS:-}" 0) # tests only: stop after this many checks
upstream=${WOOW_NGROK_UPSTREAM:-127.0.0.1:1884}
case $upstream in
  *[!0-9a-z.:]* | *:*:* | :* | *:) upstream=127.0.0.1:1884 ;;
  *:*) ;;
  *) upstream=127.0.0.1:1884 ;;
esac
host=${upstream%:*}
port=${upstream##*:}

if [ -z "${NGROK_AUTHTOKEN:-}" ]; then
  # No token, no tunnel to guard: ngrok.sh says the token is missing and waits.
  exec sh "$supervisor"
fi

# mqtt_string TEXT: printf format text for one MQTT string, a 2-byte length then TEXT ([0-9a-z-] only, so the
# text holds no % or backslash).
mqtt_string() { printf '\\%03o\\%03o%s' $((${#1} / 256)) $((${#1} % 256)) "$1"; }

# connect_format CLIENT-ID [USERNAME PASSWORD]: printf format text of an MQTT 3.1.1 CONNECT (clean session,
# keep-alive 60 s). The strings are short, so the remaining length fits in one byte.
connect_format() {
  _payload=$(mqtt_string "$1")
  _length=$((10 + 2 + ${#1}))
  _flags=2
  if [ $# -ge 3 ]; then
    _flags=194 # username and password
    _payload=$_payload$(mqtt_string "$2")$(mqtt_string "$3")
    _length=$((_length + 4 + ${#2} + ${#3}))
  fi
  printf '\\020\\%03o\\000\\004MQTT\\004\\%03o\\000\\074%s' "$_length" "$_flags" "$_payload"
}

# connack CLIENT-ID [USERNAME PASSWORD]: send one CONNECT to the listener behind a PROXY protocol header (a
# documentation address as the client, as ngrok would send a real one) and print the CONNACK return code (0
# accepted, 1 protocol version, 2 client id, 3 server unavailable, 4 bad username or password, 5 not authorized);
# "none" when no well-formed CONNACK came back within $probe_timeout seconds.
connack() {
  _format=$(connect_format "$@")
  # The output is held open for $hold seconds so the answer is read before nc closes its side.
  # shellcheck disable=SC2059 # the format is built above from fixed escapes and [0-9a-z-] text
  _reply=$({
    printf 'PROXY TCP4 192.0.2.1 %s 40000 %s\r\n' "$host" "$port"
    printf "$_format"
    sleep "$hold"
  } | timeout "$probe_timeout" nc "$host" "$port" 2>/dev/null | head -c 4 | od -An -tx1 | tr -d ' \n')
  case $_reply in
    200200[0-9a-f][0-9a-f]) echo $((0x${_reply#200200})) ;;
    *) echo none ;;
  esac
}

# verdict CODE REASON: true only for an authentication verdict, CONNACK 4 (bad username or password) or 5 (not
# authorized). Anything else fails closed and prints why: REASON for 0 (accepted), refused-CODE for a refusal that
# does not come from checking credentials (protocol version, client id, server state).
verdict() {
  case $1 in
    4 | 5) return 0 ;;
    0) echo "$2" ;;
    *) echo "refused-$1" ;;
  esac
  return 1
}

# listener_check: true when the listener refuses a client without a username AND a client with a made-up
# username and password, both with an authentication verdict, i.e. EMQX checks the credentials of everyone who
# comes in through ngrok. Otherwise prints why: unreachable (nothing answered yet), anonymous, no-auth (any
# credentials accepted), refused-CODE, no-reply.
listener_check() {
  _id=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  _code=$(connack "woow-guard-a-$_id")
  [ "$_code" != none ] || { echo unreachable; return 1; }
  verdict "$_code" anonymous || return 1
  _code=$(connack "woow-guard-b-$_id" "woow-guard-$_id" "p-$_id$_id")
  [ "$_code" != none ] || { echo no-reply; return 1; }
  verdict "$_code" no-auth || return 1
  return 0
}

reported=''
report() {
  [ "$reported" = "$1" ] && return 0
  reported=$1
  case $1 in
    unreachable)
      say "the tunnel listener $upstream does not answer yet (EMQX starting?); checking again in ${retry}s" ;;
    no-reply)
      say "no tunnel: the tunnel listener $upstream did not answer an MQTT CONNECT; checking again in ${wait_s}s" ;;
    refused-*)
      say "no tunnel: the tunnel listener $upstream refused the check with MQTT code ${1#refused-}, which does not" \
        "come from checking credentials (protocol version, client id or server state), so it does not show that" \
        "EMQX checks them; checking again in ${wait_s}s" ;;
    anonymous | no-auth)
      say "no tunnel: EMQX lets MQTT clients in without valid credentials ($1), so the internet could read and" \
        "write its topics. Enable authentication with MQTT users in the Dashboard (Access Control > Authentication);" \
        "the tunnel opens by itself at the next check (every ${wait_s}s)." ;;
  esac
}

child='' sleeper='' last_bg=''
# tunnel_group: wait (at most about 5 s) until the supervisor is its own process group, i.e. setsid has run. Before
# that a signal can only reach the shell forked for it, which can lose the signal while it turns into setsid: a stop
# right after a start then waited for a supervisor that never got the TERM.
tunnel_group() {
  _tries=0
  while [ "$_tries" -lt 50 ] && ! kill -0 "-$child" 2>/dev/null && kill -0 "$child" 2>/dev/null; do
    _tries=$((_tries + 1))
    sleep 0.1
  done
}
start_tunnel() {
  # Its own session and process group: stopping it stops the agent and the log filter with it.
  last_bg=${!:-}
  child=forking
  setsid sh "$supervisor" &
  child=$!
  tunnel_group
}
stop_tunnel() {
  # A stop (TERM) between the fork above and child=$!: the supervisor is the newest background job if it was forked.
  if [ "$child" = forking ]; then
    child=''
    [ "${!:-}" = "$last_bg" ] || child=$!
  fi
  [ -n "$child" ] || return 0
  tunnel_group # a stop can come (as TERM) while start_tunnel is still waiting
  kill -TERM "-$child" 2>/dev/null || kill -TERM "$child" 2>/dev/null
  wait "$child" 2>/dev/null
  child=''
  echo "WOOW_MQTT_PUBLIC_URL="
}
trap '[ -z "$sleeper" ] || kill "$sleeper" 2>/dev/null; stop_tunnel; exit 0' TERM INT

echo "WOOW_MQTT_PUBLIC_URL=" # no address until the listener is checked
round=0
while :; do
  if reason=$(listener_check); then
    if [ -z "$child" ] || ! kill -0 "$child" 2>/dev/null; then
      [ -z "$child" ] || wait "$child" 2>/dev/null
      say "the tunnel listener $upstream refuses clients without valid MQTT credentials; starting the tunnel"
      start_tunnel
    fi
    reported=''
    pause=$recheck
  else
    if [ -n "$child" ]; then
      say "stopping the tunnel: cannot confirm that the tunnel listener $upstream still refuses clients without" \
        "valid MQTT credentials ($reason)"
      stop_tunnel
    fi
    report "$reason"
    pause=$wait_s
    [ "$reason" != unreachable ] || pause=$retry
  fi
  round=$((round + 1))
  if [ "$rounds" -gt 0 ] && [ "$round" -ge "$rounds" ]; then break; fi
  sleep "$pause" &
  sleeper=$!
  wait "$sleeper"
  sleeper=''
done
stop_tunnel
