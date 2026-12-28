# shellcheck shell=bash disable=SC2034 # the settings are read by the scripts that source this file
# scripts/common.sh: settings and helpers shared by this repo's scripts. Sourced after
# scripts/lib/quadlet-lib.sh (which is vendored and must not be edited). This file is repo-owned;
# the helpers below the settings block are the same in Woow_podman_emqx, Woow_podman_hermes,
# Woow_podman_odoo and Woow_podman_opendesign.

# ---- per-repo settings ------------------------------------------------------------------------
APP=emqx
PODMAN_MIN=4.9
ENV_EXAMPLE=$REPO/config/$APP.env.example
ENV_FILE=$HOME/.config/$APP/$APP.env
BACKUP_ROOT=$HOME/.local/share/woow-backups/$APP
# container:unit pairs the units create (legacy-collision guard)
CONTAINERS=("woow-emqx:emqx.service" "woow-emqx-entrance:emqx-entrance.service" "woow-emqx-ngrok:emqx-ngrok.service")
# env keys allowed to carry user-supplied credentials (ERE on the whole key; empty = none)
ENV_CREDENTIAL_ALLOW=''
# scripts/migrate-legacy.sh, capture path (STANDARD 7a): containers whose own deploy or upgrade
# script writes into the running container, so a capture must commit the writable layer first.
# EMQX writes only into its two volumes; the reference machine's live container measures 11 336 bytes.
LEGACY_COMMIT_ALWAYS=''
# ...and the measured writable-layer size above which any container is committed anyway.
LEGACY_COMMIT_RW_BYTES=1048576
# ------------------------------------------------------------------------------------------------
export QL_APP=$APP

app_state_dir() { printf '%s/%s' "${QL_STATE_ROOT:-$HOME/.local/state/woow-quadlet}" "$APP"; }

# app_env_keys <file>: the KEY names a KEY=VALUE file defines
app_env_keys() { sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*)=.*/\1/p' "$1"; }

# app_is_credential_key <KEY>: names whose values are credentials
app_is_credential_key() { [[ $1 =~ (PASSWORD|PASSWD|SECRET|TOKEN|_KEY)$ ]]; }

# app_apply_sets KEY=VALUE...: store per-host settings (install.sh --set) in the env file. Only keys
# the example defines are accepted, and never credentials (they would end up in argv and history).
app_apply_sets() {
  local kv k
  for kv in "$@"; do
    [[ $kv == *=* ]] || ql_die "--set $kv: expected KEY=VALUE"
    k=${kv%%=*}
    [[ $k =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || ql_die "--set $kv: invalid key"
    app_env_keys "$ENV_EXAMPLE" | grep -qxF -- "$k" || ql_die "--set $k: not a setting in ${ENV_EXAMPLE##*/}"
    if app_is_credential_key "$k"; then
      ql_die "--set $k: put credentials into $ENV_FILE with an editor, not on the command line"
    fi
    if [[ ! -f $ENV_FILE && ${QL_DRY_RUN:-0} == 1 ]]; then
      ql_info "[dry-run] would set $k in $ENV_FILE"
      continue
    fi
    ql_env_set "$ENV_FILE" "$k" "${kv#*=}"
    ql_info "set $k in $ENV_FILE"
  done
}

# app_env_load: load the env file (the example when --dry-run runs before the file exists) into
# QL_ENV. Sets RENDER_ENV to the file that was loaded.
app_env_load() {
  if [[ -f $ENV_FILE ]]; then
    ql_env_load "$ENV_FILE"
    RENDER_ENV=$ENV_FILE
  else
    QL_ENV_MODE_CHECK=0 ql_env_load "$ENV_EXAMPLE"
    RENDER_ENV=$ENV_EXAMPLE
  fi
}

# app_env_overlay KEY=VALUE...: apply --set values to QL_ENV as well, so a --dry-run (which does not
# write the env file) renders what a real run would.
app_env_overlay() {
  local kv
  for kv in "$@"; do QL_ENV[${kv%%=*}]=${kv#*=}; done
}

# app_refuse_env_secrets: generated credentials live in podman secrets, never in the env file.
app_refuse_env_secrets() {
  local k
  for k in "${QL_ENV_KEYS[@]}"; do
    app_is_credential_key "$k" || continue
    [[ -n ${QL_ENV[$k]} ]] || continue
    if [[ -n $ENV_CREDENTIAL_ALLOW && $k =~ ^($ENV_CREDENTIAL_ALLOW)$ ]]; then continue; fi
    ql_die "$ENV_FILE sets $k. Generated credentials live in podman secrets (see README, Secrets); remove the line and run again"
  done
}

# The env file is not a unit, so Quadlet cannot see that it changed. Remember a hash of the lines
# the container reads (comments and the WOOW_* installer knobs are left out: their effect already
# shows up in the rendered units) and restart the container when it differs.
_app_env_sha_file() { printf '%s/applied-env.sha256' "$(app_state_dir)"; }
_app_env_sha() {
  local s
  s=$({ grep -vE '^(WOOW_|#|[[:space:]]*$)' "$ENV_FILE" || true; } | sha256sum) && printf '%s' "${s%% *}"
}
app_env_changed() {
  local want
  [[ -f $ENV_FILE ]] || return 1
  want=$(cat "$(_app_env_sha_file)" 2>/dev/null || true)
  [[ $(_app_env_sha) != "$want" ]]
}
app_env_record() {
  [[ ${QL_DRY_RUN:-0} == 1 || ! -f $ENV_FILE ]] && return 0
  mkdir -p "$(app_state_dir)" && printf '%s\n' "$(_app_env_sha)" >"$(_app_env_sha_file)"
}

# app_secret_read <name>: print a podman secret's value on stdout. Capture it; never echo it.
app_secret_read() { podman secret inspect --showsecret --format '{{.SecretData}}' "$1" 2>/dev/null; }

app_secret_names() {
  printf '%s\n' woow-emqx-dashboard-password woow-emqx-node-cookie \
    woow-emqx-mqtt-password woow-emqx-mqtt-bootstrap woow-emqx-ngrok-authtoken
}

# Keep a private copy alongside the data export. A Podman reset removes its
# secret store independently of the EMQX data volume.
app_backup_secrets() {
  local dest=$1 name value
  (umask 077 && mkdir -p -- "$dest/secrets") || ql_die "cannot create $dest/secrets"
  while IFS= read -r name; do
    podman secret exists "$name" >/dev/null 2>&1 || continue
    # A placeholder holds no value anybody set: restored, it would turn into a "set" random token.
    if app_secret_is_placeholder "$name"; then continue; fi
    # Podman's inspect formatter appends one display newline. Command
    # substitution removes it while preserving the CSV's internal newline.
    value=$(app_secret_read "$name") || ql_die "cannot read secret $name"
    (umask 077 && printf '%s' "$value" >"$dest/secrets/$name") \
      || ql_die "cannot back up secret $name"
    value=''
    [[ -s $dest/secrets/$name ]] || ql_die "empty backup of secret $name"
  done < <(app_secret_names)
}

# Called only while the broker is stopped for a confirmed cold-volume restore.
app_restore_secrets() {
  local source=$1 name
  [[ -d $source/secrets ]] || { ql_warn "$source has no saved Podman secrets"; return 0; }
  while IFS= read -r name; do
    [[ -s $source/secrets/$name ]] || continue
    ql_secret_ensure "$name" "file:$source/secrets/$name" --replace
  done < <(app_secret_names)
}

# ---- the settings page (scripts/settings.py + config/settings.json, the Cockpit's 應用軟體 page) -------
# app_record_package_dir: ~/.config/emqx/package-dir names this checkout (one absolute path, mode 0600) so
# the Cockpit finds scripts/settings.py. Every install run rewrites it; a dry-run writes nothing.
app_record_package_dir() {
  local dir=${ENV_FILE%/*}
  [[ ${QL_DRY_RUN:-0} == 1 ]] && return 0
  mkdir -p -- "$dir" || ql_die "cannot create $dir"
  if ! (umask 077 && printf '%s\n' "$REPO" >"$dir/package-dir.tmp") || ! mv -f -- "$dir/package-dir.tmp" "$dir/package-dir"; then
    ql_die "cannot write $dir/package-dir"
  fi
}

# app_secret_is_placeholder <name>: the secret only exists so that a Quadlet Secret= line can resolve (podman
# secrets cannot be empty); nobody set its value. Label io.woowtech.placeholder=true: the settings page shows
# such a secret as "not set" and replaces it in place (podman secret create --replace) when a value is entered.
app_secret_is_placeholder() {
  [[ $(podman secret inspect --format '{{index .Spec.Labels "io.woowtech.placeholder"}}' "$1" 2>/dev/null) == true ]]
}

# app_secret_is_set <name>: the secret exists and holds a value somebody set
app_secret_is_set() {
  podman secret exists "$1" >/dev/null 2>&1 || return 1
  ! app_secret_is_placeholder "$1"
}

# app_secret_placeholder <name>: create a random placeholder when the secret does not exist yet; an existing
# secret is kept. Either way it is recorded for uninstall.sh --purge.
app_secret_placeholder() {
  local name=$1
  if ! podman secret exists "$name" >/dev/null 2>&1; then
    if [[ ${QL_DRY_RUN:-0} == 1 ]]; then
      ql_info "[dry-run] would create the placeholder secret $name"
      return 0
    fi
    head -c 32 /dev/urandom | base64 -w0 | podman secret create --label "io.woowtech.app=$APP" \
      --label io.woowtech.placeholder=true "$name" - >/dev/null || ql_die "cannot create the placeholder secret $name"
    ql_info "created the placeholder secret $name (not set: enter a value on the settings page)"
  fi
  ql_secret_ensure "$name" random:32
}

# app_secret_changed <name>: true when the secret was created or replaced since the last install run (its ID and
# update time differ from the ones recorded then). The first run only records them; a dry-run only compares.
app_secret_changed() {
  local stamp now was
  stamp="$(app_state_dir)/secret-$1.stamp"
  now=$(podman secret inspect --format '{{.ID}} {{.UpdatedAt}}' "$1" 2>/dev/null) || now=''
  was=$(cat -- "$stamp" 2>/dev/null) || was=''
  if [[ ${QL_DRY_RUN:-0} != 1 ]]; then
    mkdir -p -- "${stamp%/*}" || ql_die "cannot create ${stamp%/*}"
    printf '%s\n' "$now" >"$stamp" || ql_die "cannot write $stamp"
  fi
  [[ -n $was && $now != "$was" ]]
}

# app_guard_containers: a same-named container that Quadlet does not manage would be deleted by
# `podman run --replace`; refuse, and print the rename command.
app_guard_containers() {
  local c
  for c in "${CONTAINERS[@]}"; do ql_check_container_collision "${c%%:*}" "${c#*:}"; done
}

# app_wait_healthy <container> <timeout_s> <unit>: health gate that points at the logs on failure
app_wait_healthy() {
  ql_wait_container_healthy "$1" "$2" || ql_die "$1 did not become healthy; see: journalctl --user -u $3 -n 100"
}

# The broker's MQTT listeners are stopped right before something stops or replaces the broker, so that no client can
# log in while it shuts down: EMQX 5.8.9 logs the password of a client that authenticates during its shutdown.
# quadlet/emqx.container makes the stop call first in its stop path (ExecStop=). The helpers below are for the stops
# that do not pass that line: a package script that stops or restarts the broker while the installed unit can be older
# than this checkout (scripts/upgrade.sh takes its cold backup before it installs the new units, and its rollback
# restarts the saved ones; a restore or an uninstall run from a newer checkout), and the legacy container that
# scripts/migrate-legacy.sh stops with podman stop. They make the calls of `emqx ctl listeners stop <id>` and
# `emqx ctl listeners start <id>` for every listener, in one Erlang call each. Runtime only: the configuration keeps
# every listener enabled, and the next start of the broker opens them again. Each call is bounded like the unit's line
# (20 s, then SIGKILL after 5 s more), and none is fatal.
EMQX_STOP_LISTENERS_EVAL='[{Id, emqx_listeners:stop_listener(Id)} || {Id, #{running := true}} <- emqx_listeners:list()].'
EMQX_START_LISTENERS_EVAL='[{Id, emqx_listeners:start_listener(Id)} || {Id, #{enable := true, running := false}} <- emqx_listeners:list()].'

# _app_emqx_eval <container> <expression>: one bounded `emqx eval` in the container; prints its result, its status
_app_emqx_eval() { timeout --kill-after=5 20 podman exec "$1" /opt/emqx/bin/emqx eval "$2" 2>&1; }

# app_broker_id [container]: the ID of the broker container (default woow-emqx) while it runs; nothing otherwise
app_broker_id() {
  local state='' id=''
  read -r state id < <(podman container inspect --format '{{.State.Running}} {{.Id}}' "${1:-woow-emqx}" 2>/dev/null) || true
  if [[ $state == true ]]; then printf '%s' "$id"; fi
}

# app_unit_broker_id: the ID of the running woow-emqx when this package's emqx.service runs it, so that a stop of that
# unit stops it: this package installed the unit (its manifest records emqx.container), the unit is active, and the
# container carries the unit's PODMAN_SYSTEMD_UNIT label (Quadlet sets it). Nothing otherwise, for example for a
# compose-era broker of the same name on a host without these units, or a container that outlived its unit.
app_unit_broker_id() {
  local id label
  id=$(app_broker_id)
  [[ -n $id ]] || return 0
  grep -qE '/emqx\.container$' "$(app_state_dir)/manifest" 2>/dev/null || return 0
  label=$(podman container inspect --format '{{index .Config.Labels "PODMAN_SYSTEMD_UNIT"}}' "$id" 2>/dev/null) || return 0
  [[ $label == emqx.service ]] || return 0
  systemctl --user is-active --quiet emqx.service || return 0
  printf '%s' "$id"
}

# app_stop_listeners [container]: stop the broker's MQTT listeners now. Silent when the broker does not run; under
# QL_DRY_RUN=1 it only says what it would do. A broker that does not answer only gets a warning: the stop goes on.
# shellcheck disable=SC2120 # the container is optional (default woow-emqx)
app_stop_listeners() {
  local c=${1:-woow-emqx}
  [[ -n $(app_broker_id "$c") ]] || return 0
  if [[ ${QL_DRY_RUN:-0} == 1 ]]; then
    ql_info "[dry-run] would stop the MQTT listeners of $c first"
  elif _app_emqx_eval "$c" "$EMQX_STOP_LISTENERS_EVAL" >/dev/null; then
    ql_info "stopped the MQTT listeners of $c first: no client can log in while it stops"
  else
    ql_warn "could not stop the MQTT listeners of $c first (the stop goes on)"
  fi
  return 0
}

# app_listeners_back <id> [container]: after app_stop_listeners, when the stop or restart that followed it failed or did
# not reach the broker: if the broker container with that ID still runs, open its listeners again (every enabled
# listener that does not run), so that it keeps serving its clients, as it did before. Returns 0 when that broker no
# longer runs or serves again, 1 when it still runs with a listener stopped. Under QL_DRY_RUN=1 app_stop_listeners
# stopped nothing, so there is nothing to give back.
app_listeners_back() {
  local id=${1:-} c=${2:-woow-emqx} out
  [[ ${QL_DRY_RUN:-0} != 1 ]] || return 0
  [[ -n $id && $(app_broker_id "$c") == "$id" ]] || return 0
  if out=$(_app_emqx_eval "$c" "$EMQX_START_LISTENERS_EVAL") && [[ $out != *error* ]]; then
    ql_warn "$c was not stopped: it still runs, and its MQTT listeners are open again"
    return 0
  fi
  ql_warn "$c was not stopped: it still runs, and its MQTT listeners could not all be opened again"
  return 1
}

# After `podman system reset`, the generated one-shot units can still be
# active although Podman has lost their resources. Recreate only those missing.
app_reconcile_resources() {
  local kind name unit spec
  for spec in \
    network:woow_emqx_network:emqx-network.service \
    volume:woow_emqx_data:emqx-data-volume.service \
    volume:woow_emqx_log:emqx-log-volume.service; do
    IFS=: read -r kind name unit <<<"$spec"
    podman "$kind" exists "$name" >/dev/null 2>&1 && continue
    if systemctl --user is-active --quiet "$unit"; then
      ql_info "$name is missing while $unit is active; recreating it"
      systemctl --user restart "$unit" || ql_die "cannot restart $unit"
      podman "$kind" exists "$name" >/dev/null 2>&1 || ql_die "$unit did not recreate $name"
    fi
  done
}

# app_local_host <bind>: the address this host uses to reach a port published on <bind>
app_local_host() {
  case $1 in all | 0.0.0.0 | '') printf '127.0.0.1' ;; *) printf '%s' "$1" ;; esac
}

# app_confirm <word> <yes 0|1> <what>: require typing <word> unless --yes (or --dry-run)
app_confirm() {
  local word=$1 yes=$2 what=$3 answer
  ((yes)) && return 0
  [[ ${QL_DRY_RUN:-0} == 1 ]] && return 0
  [[ -t 0 ]] || ql_die "$what; add --yes to confirm non-interactively"
  read -r -p "Type '$word' to confirm ($what): " answer
  [[ $answer == "$word" ]] || ql_die "aborted; nothing was changed"
}

# app_new_backup_dir <label>: create a private directory under $BACKUP_ROOT and print its path
app_new_backup_dir() {
  local d i=2
  (umask 077 && mkdir -p -- "$BACKUP_ROOT") || ql_die "cannot create $BACKUP_ROOT"
  chmod 700 "$BACKUP_ROOT"
  d=$BACKUP_ROOT/$1-$(date +%Y%m%d-%H%M%S)
  while [[ -e $d ]]; do d=$BACKUP_ROOT/$1-$(date +%Y%m%d-%H%M%S)-$i; i=$((i + 1)); done
  (umask 077 && mkdir -- "$d") || ql_die "cannot create $d"
  printf '%s' "$d"
}

# app_checksums <dir>: SHA256SUMS for every file in <dir> (relative paths)
app_checksums() {
  (cd -- "$1" && umask 077 && find . -type f ! -name 'SHA256SUMS*' -printf '%P\0' | LC_ALL=C sort -z \
    | xargs -0 -r sha256sum -- >SHA256SUMS.partial && mv -f SHA256SUMS.partial SHA256SUMS) \
    || ql_die "cannot write checksums in $1"
}

# app_snapshot <dir>: save every installed file of the app plus its manifest (upgrade rollback)
app_snapshot() {
  local dir=$1 mf
  mf="$(app_state_dir)/manifest"
  (umask 077 && mkdir -p -- "$dir") || ql_die "cannot create $dir"
  if [[ ! -f $mf ]]; then
    ql_warn "$APP has no installed files recorded; nothing to snapshot"
    return 0
  fi
  cp -p -- "$mf" "$dir/manifest"
  awk '{ sub(/^[^ ]+  /, ""); print }' "$mf" >"$dir/files.list"
  (umask 077 && tar -cPf "$dir/files.tar" -T "$dir/files.list") || ql_die "cannot snapshot the installed files"
  ql_info "saved the installed units in $dir"
}

# app_snapshot_restore <dir>: put the snapshot back (files and manifest), remove files that a failed
# run added, daemon-reload. Returns 1 when there is nothing to restore.
app_snapshot_restore() {
  local dir=$1 mf p
  mf="$(app_state_dir)/manifest"
  [[ -f $dir/manifest && -f $dir/files.tar ]] || { ql_warn "no snapshot in $dir"; return 1; }
  if [[ -f $mf ]]; then
    while read -r _ p; do
      [[ -n $p ]] || continue
      grep -qxF -- "$p" "$dir/files.list" || rm -f -- "$p"
    done <"$mf"
  fi
  tar -xPf "$dir/files.tar" || return 1
  cp -p -- "$dir/manifest" "$mf" || return 1
  rm -f -- "$(app_state_dir)/pending-restart"
  systemctl --user daemon-reload
}
