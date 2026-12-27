# shellcheck shell=bash
# scripts/render-args.sh: values computed from ~/.config/emqx/emqx.env. Sourced by scripts/install.sh
# and tests/dryrun.sh, so CI renders exactly what a host gets.
#
# render_args <envfile>: QL_ENV is already loaded from <envfile>; sets RENDER_ARGS=(KEY=VALUE...).
# Dies on an invalid knob, so a typo never reaches a unit file.
render_args() {
  local bind prefix name port addr
  local -A seen=()
  bind=$(ql_env_get WOOW_EMQX_BIND)
  ql_assert_match WOOW_EMQX_BIND "$bind" 'all|[0-9]{1,3}(\.[0-9]{1,3}){3}'
  # "all" publishes on every address family (IPv4 and IPv6): omit the host IP.
  if [[ $bind == all ]]; then prefix=''; else prefix="$bind:"; fi
  # shellcheck disable=SC2034 # RENDER_ARGS is read by the caller
  RENDER_ARGS=()
  for name in MQTT MQTTS WS WSS DASHBOARD; do
    port=$(ql_env_get "WOOW_EMQX_PORT_$name")
    ql_assert_match "WOOW_EMQX_PORT_$name" "$port" '[1-9][0-9]{0,4}'
    ((port <= 65535)) || ql_die "WOOW_EMQX_PORT_$name: $port is not a TCP port"
    [[ -z ${seen[$port]+x} ]] || ql_die "WOOW_EMQX_PORT_$name: port $port is already used by WOOW_EMQX_PORT_${seen[$port]}"
    seen[$port]=$name
    RENDER_ARGS+=("EMQX_PUBLISH_$name=$prefix$port")
  done
  # The ngrok container gets the authtoken only when a real one is set. scripts/install.sh sets
  # EMQX_NGROK_AUTH=absent while the woow-emqx-ngrok-authtoken secret is missing or is the placeholder the
  # settings page shows as "not set": the unit then has no Secret= line and ngrok.sh waits with "ngrok
  # authtoken is not set". Unset (tests/dryrun.sh) renders the Secret= line.
  if [[ ${EMQX_NGROK_AUTH:-real} == absent ]]; then
    RENDER_ARGS+=("EMQX_NGROK_SECRET_LINE=# no authtoken set: ngrok.sh waits")
  else
    RENDER_ARGS+=("EMQX_NGROK_SECRET_LINE=Secret=woow-emqx-ngrok-authtoken,type=env,target=NGROK_AUTHTOKEN")
  fi
  addr=$(ql_env_get WOOW_EMQX_NGROK_REMOTE_ADDR '')
  if [[ -n $addr ]]; then
    ql_assert_match WOOW_EMQX_NGROK_REMOTE_ADDR "$addr" '[A-Za-z0-9.-]+:[0-9]{1,5}'
    if _ra_remote_addr_ok "$addr"; then
      RENDER_ARGS+=("EMQX_NGROK_REMOTE_ADDR=$addr")
    else
      # Stored before the settings page checked the PaaS rule: config/ngrok.sh would not use it as a reserved
      # address either. Render none (ngrok assigns a random address) rather than fail the install or upgrade.
      ql_warn "WOOW_EMQX_NGROK_REMOTE_ADDR '$addr' is not host:port (a host of at least two DNS labels, a port 1-65535), ignored: ngrok assigns a random address. Fix it on the settings page"
      RENDER_ARGS+=("EMQX_NGROK_REMOTE_ADDR=")
    fi
  else
    RENDER_ARGS+=("EMQX_NGROK_REMOTE_ADDR=")
  fi
}

# _ra_remote_addr_ok HOST:PORT: the reserved TCP address rule of the PaaS service settings (host_port) and of
# config/settings.json: a host of at least two DNS labels (1-63 letters, digits or '-', not starting or ending with
# '-'; an IPv4 address has this shape too) of at most 253 characters, then a port 1-65535. Upper case is accepted.
_ra_remote_addr_ok() {
  # The letters are listed: a range like A-Z also matches other letters (full-width ones) in a UTF-8 locale.
  local host=${1%:*} port=${1##*:} an='abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789' label
  label="[$an]([$an-]{0,61}[$an])?"
  [[ $1 == *:* && ${#host} -le 253 && $host =~ ^$label(\.$label)+$ && $port =~ ^[0123456789]{1,5}$ ]] || return 1
  ((10#$port >= 1 && 10#$port <= 65535))
}
