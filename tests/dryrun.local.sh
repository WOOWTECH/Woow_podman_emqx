# shellcheck shell=bash
# tests/dryrun.local.sh: EMQX-specific variants and assertions. Sourced at the end of tests/dryrun.sh
# (vendored), which provides run_variant, render_variant, $WORK, $REPO, $base, $optional, $failures.
# shellcheck disable=SC2154 # the variables above are defined by tests/dryrun.sh

# The optional ngrok unit with a reserved address and every port on all interfaces.
run_variant lan+ngrok "$REPO/tests/fixtures/lan.env" "${base[@]}" "${optional[@]}"

# A host whose ngrok authtoken is not set (no secret, or the settings page's placeholder): install.sh sets
# EMQX_NGROK_AUTH=absent and the unit gets no Secret= line, so ngrok.sh waits for a token.
EMQX_NGROK_AUTH=absent run_variant ngrok-without-token "$EXAMPLE_ENV" "${base[@]}" "${optional[@]}"

check() { # check <description> <command...>
  if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi
}
has_line() { grep -qxF -- "$3" "$WORK/$1/out/$2"; }
no_secret_line() { ! grep -q '^Secret=' "$WORK/$1/out/$2"; }

check "example publishes MQTT on 127.0.0.1" has_line example emqx.container 'PublishPort=127.0.0.1:1883:1883'
check "example publishes the dashboard on 127.0.0.1" has_line example emqx.container 'PublishPort=127.0.0.1:18083:18083'
check "BIND=all omits the host address" has_line fixture-lan emqx.container 'PublishPort=21883:1883'
check "moved ports are rendered" has_line fixture-ports-moved emqx.container 'PublishPort=127.0.0.1:28183:18083'
check "ngrok uses the broker network namespace" has_line example+optional emqx-ngrok.container 'Network=container:woow-emqx'
check "ngrok runs behind the credential guard" has_line example+optional emqx-ngrok.container 'Exec=/opt/woow/ngrok-guard.sh'
check "ngrok with a reserved address" has_line lan+ngrok emqx-ngrok.container \
  'Environment=NGROK_REMOTE_ADDR=1.tcp.ngrok.io:12345'
check "ngrok reads a set authtoken from its secret" has_line example+optional emqx-ngrok.container \
  'Secret=woow-emqx-ngrok-authtoken,type=env,target=NGROK_AUTHTOKEN'
check "ngrok without an authtoken gets no Secret= line" no_secret_line ngrok-without-token emqx-ngrok.container
check "base.hocon declares the built-in-db authenticator (anonymous off)" \
  grep -qE '^[[:space:]]*backend = built_in_database' "$REPO/config/base.hocon"
check "no unit or config sets the EMQX 4 allow-anonymous variable" \
  bash -c "! grep -rqE 'EMQX_ALLOW_ANONYMOUS' '$REPO/quadlet' '$REPO/config'"

# Invalid knobs must stop the render before any file is written.
reject() { # reject <description> <KEY> <bad value>
  local env=$WORK/bad-$2.env
  sed "s|^$2=.*|$2=$3|" "$REPO/config/emqx.env.example" >"$env"
  mkdir -p "$WORK/bad-$2/src" "$WORK/bad-$2/out"
  cp -p -- "${base[@]}" "$WORK/bad-$2/src/"
  if (render_variant "$WORK/bad-$2/src" "$env" "$WORK/bad-$2/out") >/dev/null 2>&1; then
    echo "FAIL $1 was accepted"
    failures=$((failures + 1))
  else
    echo "ok   $1 is refused"
  fi
}
reject "a bind address with shell metacharacters" WOOW_EMQX_BIND '127.0.0.1;touch /tmp/x'
reject "a port out of range" WOOW_EMQX_PORT_MQTT 70000
reject "a port used by two knobs" WOOW_EMQX_PORT_WS 1883

# The tunnel listener: loopback, PROXY protocol, no client without a username, set by the unit (beats the env file).
for line in 'Environment=EMQX_LISTENERS__TCP__NGROK__ENABLE_AUTHN=quick_deny_anonymous' \
  'Environment=EMQX_LISTENERS__TCP__NGROK__PROXY_PROTOCOL=true' \
  'Environment="EMQX_LISTENERS__TCP__NGROK__BIND=\"127.0.0.1:1884\""'; do
  check "the tunnel listener: ${line#Environment=}" has_line example emqx.container "$line"
done
check "the guard and the shared supervisor are both mounted" has_line example+optional emqx-ngrok.container \
  'Volume=%h/.config/emqx/ngrok-guard.sh:/opt/woow/ngrok-guard.sh:ro,Z'

# Leftover namespace joiners: podman refuses to remove a container that others depend on, so a joiner left
# behind by a stop that never finished made every "podman run --replace" of the broker exit 125. emqx.service
# removes them first, and every container that joins the broker's network must be on that line.
prestart_line='ExecStartPre=/usr/bin/podman rm --ignore --force woow-emqx-entrance woow-emqx-ngrok'
check "emqx.service removes leftover joiners before it replaces the broker" has_line example emqx.container \
  "$prestart_line"
joiners=0
for joiner_unit in "$REPO"/quadlet/*.container "$REPO"/quadlet/optional/*.container; do
  grep -qxF 'Network=container:woow-emqx' "$joiner_unit" || continue
  joiners=$((joiners + 1))
  joiner_name=$(sed -n 's/^ContainerName=//p' "$joiner_unit")
  check "the pre-start cleanup names the joiner ${joiner_name:-without ContainerName=} (${joiner_unit#"$REPO"/})" \
    grep -qE -- "^ExecStartPre=/usr/bin/podman rm --ignore --force( [a-z0-9-]+)* ${joiner_name:-NO_CONTAINER_NAME}( |\$)" \
    "$WORK/example/out/emqx.container"
done
check "both joiners were found (entrance and ngrok)" test "$joiners" -eq 2

# The listener stop: EMQX 5.8.9 logs the password of a client that authenticates while the broker shuts down, so the
# unit stops the MQTT listeners first. It is the only ExecStop= of the source unit, "-" (its failure never fails the
# stop), and bounded: its worst case (timeout plus kill-after) plus podman's stop timeout fits into TimeoutStopSec, so
# it can never be the command that runs out of time and makes systemd skip the podman rm after it.
stop_prefix='ExecStop=-/usr/bin/timeout --kill-after='
stop_order_ok() { # stop_order_ok <generated emqx.service>: exactly two ExecStop= lines, the listener stop first
  local -a s
  mapfile -t s < <(grep '^ExecStop=' "$1")
  ((${#s[@]} == 2)) && [[ ${s[0]} == "$stop_prefix"* && ${s[1]} == 'ExecStop=/usr/bin/podman rm -v -f -i --cidfile=%t/%N.cid' ]]
}
stop_bound_ok() { # stop_bound_ok <emqx.container>
  local f=$1 kill_after limit stop_timeout unit_timeout
  read -r kill_after limit < <(sed -nE 's|^ExecStop=-/usr/bin/timeout --kill-after=([0-9]+) ([0-9]+) /usr/bin/podman exec woow-emqx .*|\1 \2|p' "$f")
  stop_timeout=$(sed -nE 's/^PodmanArgs=.*--stop-timeout=([0-9]+).*/\1/p' "$f")
  unit_timeout=$(sed -nE 's/^TimeoutStopSec=([0-9]+)$/\1/p' "$f")
  echo "listener stop at most ${limit:-?} + ${kill_after:-?} s, podman stop timeout ${stop_timeout:-?} s, TimeoutStopSec=${unit_timeout:-?}"
  [[ -n $kill_after && -n $limit && -n $stop_timeout && -n $unit_timeout ]] \
    && ((limit + kill_after + stop_timeout <= unit_timeout && unit_timeout <= 180))
}
one_stop_line() { [[ $(grep -c '^ExecStop=' "$1") == 1 ]] && grep -q "^$stop_prefix" "$1"; }
check "emqx.container has exactly one ExecStop=: the listener stop, ignored when it fails" \
  one_stop_line "$WORK/example/out/emqx.container"
check "the listener stop calls emqx_listeners:stop_listener/1 for every running listener" \
  grep -qF 'emqx eval "[{Id, emqx_listeners:stop_listener(Id)} || {Id, #{running := true}} <- emqx_listeners:list()]."' \
  "$WORK/example/out/emqx.container"
check "the listener stop and podman's stop timeout fit into TimeoutStopSec (and the 180 s shutdown budget)" \
  stop_bound_ok "$WORK/example/out/emqx.container"

# The start gate: EMQX 5.8.9 opens its MQTT listeners while it boots, before authentication and authorization are up.
# The broker boots without them (ERL_AFLAGS, which the env file cannot override) and ExecStartPost= opens them once
# both are ready (config/listener-gate.sh, installed by install.sh).
gate_env='Environment="ERL_AFLAGS=-emqx boot_modules [broker]"'
gate_line='ExecStartPost=/usr/bin/bash %h/.config/emqx/listener-gate.sh'
check "the broker boots without its MQTT listeners (boot_modules without listeners)" has_line example emqx.container \
  "$gate_env"
check "emqx.service opens the MQTT listeners through the start gate" has_line example emqx.container "$gate_line"
one_start_post() { [[ $(grep -c '^ExecStartPost=' "$1") == 1 ]]; }
check "emqx.container has exactly one ExecStartPost=" one_start_post "$WORK/example/out/emqx.container"
# shellcheck disable=SC2016 # a literal line of install.sh
check "install.sh installs the start gate" grep -qxF 'cp -p "$REPO/config/listener-gate.sh" "$WORK/out/config/listener-gate.sh"' \
  "$REPO/scripts/install.sh"

# The podman 4.9.3 generator keeps the line in the unit it writes, next to the --replace it protects.
if ql_dryrun "$WORK/example/out" --verify --keep "$WORK/example/gen" >/dev/null 2>&1; then
  check "the generated emqx.service runs the cleanup" grep -qxF -- "$prestart_line" "$WORK/example/gen/emqx.service"
  check "the generated emqx.service still starts the broker with --replace" \
    grep -qE '^ExecStart=/usr/bin/podman run .*--replace' "$WORK/example/gen/emqx.service"
  # The listener stop (see above) must run before the generator's own stop: systemd runs ExecStop= lines in
  # order, and the podman 4.9.3 generator appends its podman rm after the lines of the unit's [Service] section.
  check "the generated emqx.service stops the listeners first, then removes the container (ExecStop= order)" \
    stop_order_ok "$WORK/example/gen/emqx.service"
  check "the generated emqx.service runs the start gate after the start" \
    grep -qxF -- "$gate_line" "$WORK/example/gen/emqx.service"
  check "the generated emqx.service hands the boot setting to the broker container (podman --env)" \
    grep -qE -- '^ExecStart=/usr/bin/podman run .*ERL_AFLAGS=-emqx boot_modules \[broker\]' "$WORK/example/gen/emqx.service"
else
  echo "FAIL the example variant could not be generated again for the unit checks"
  failures=$((failures + 1))
fi
