#!/usr/bin/env bash
# scripts/upgrade.sh: upgrade Woow EMQX to the versions pinned in this checkout, with automatic
# rollback of the units when the upgrade fails.
#
#   git pull && scripts/upgrade.sh [--cold] [--no-backup]
#
# Steps: backup (hot, or --cold) -> save the installed units -> scripts/install.sh (pulls the new
# pinned images before any unit changes, restarts what changed) -> tests/smoke.sh. When install or
# smoke fails, the saved units are put back, the broker is restarted on the previous image, and the
# script exits non-zero. Data written by a newer EMQX is not rolled back automatically: restore the
# pre-upgrade backup with scripts/restore.sh if a major-version upgrade has to be undone.
# With --cold the new images are pulled first and the broker stays stopped from the cold copy until
# install.sh starts it under the new units (no start under the old ones in between).
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=common.sh
. "$REPO/scripts/common.sh"

backup_args=() no_backup=0 cold=0
while (($#)); do
  case $1 in
    --cold) backup_args+=(--cold) cold=1 ;;
    --no-backup) no_backup=1 ;;
    -h | --help) sed -n '2,13p' "$0"; exit 0 ;;
    *) ql_die "unknown option $1 (see --help)" ;;
  esac
  shift
done
# tests/smoke.sh's A8 counts the broker's journal from here on, too (the restarts of this upgrade must not log a password).
started=$(date +%s.%6N)
ql_preflight "$PODMAN_MIN"
[[ -f $ENV_FILE ]] || ql_die "$ENV_FILE does not exist: run scripts/install.sh first"
ql_lock "$APP"
snap=$(app_new_backup_dir upgrade)
# the images that run now (before a cold backup stops their containers, which Quadlet then removes)
: >"$snap/images.txt"
for container in woow-emqx woow-emqx-entrance woow-emqx-ngrok; do
  podman inspect --format '{{.Name}} {{.ImageName}} {{.Image}}' "$container" >>"$snap/images.txt" 2>/dev/null || true
done
# start_stopped: start again the units that ran before the cold backup and do not run when this script ends (it
# ended before install.sh started them); in the background, under whichever units are installed by then
# shellcheck disable=SC2317 # run by the cleanup hook (ql_cleanup cold_start)
start_stopped() {
  local u state
  for u in "${cold_units[@]}"; do
    state=$(systemctl --user is-active "$u" 2>/dev/null) || true
    case $state in
      active | activating | reloading | refreshing) ;;
      *) if systemctl --user start --no-block "$u"; then
           ql_warn "started $u again (it was stopped for the cold backup): systemctl --user status $u"
         else
           ql_warn "could not start $u again (it was stopped for the cold backup): systemctl --user start $u"
         fi ;;
    esac
  done
}
if ((no_backup == 0)); then
  if ((cold)); then
    # The cold backup stops the broker, and install.sh below starts it under the new units; a start under the
    # installed units in between (they can predate the start gate of the MQTT listeners, which then open while the
    # broker boots, before authentication is ready) is left out: --leave-stopped. Pull the new images first, so
    # that the broker is not down for a pull; if this script ends before install.sh started the units, start_stopped
    # starts them again.
    ql_pull_images "$REPO/quadlet"
    [[ ! -f $HOME/.config/containers/systemd/emqx-ngrok.container ]] || ql_pull_images "$REPO/quadlet/optional"
    cold_units=()
    for u in emqx.service emqx-entrance.service emqx-ngrok.service; do
      if systemctl --user is-active --quiet "$u"; then cold_units+=("$u"); fi
    done
    ql_cleanup cold_start start_stopped
    backup_args+=(--leave-stopped)
  fi
  data=$("$REPO/scripts/backup.sh" "${backup_args[@]}") || ql_die "backup failed; nothing was changed"
  ql_info "pre-upgrade data backup: $data"
fi
app_snapshot "$snap/units"

if "$REPO/scripts/install.sh" --no-smoke && "$REPO/tests/smoke.sh" --since "$started"; then
  ql_info "upgrade complete (unit snapshot: $snap)"
  exit 0
fi

ql_warn "upgrade failed; rolling back to the units saved in $snap/units"
app_snapshot_restore "$snap/units" || ql_die "rollback failed: no usable snapshot. Inspect $snap and journalctl --user -u emqx.service"
units=(emqx.service emqx-entrance.service)
[[ -f $HOME/.config/containers/systemd/emqx-ngrok.container ]] && units+=(emqx-ngrok.service)
# The saved units can predate the listener stop in emqx.service's stop path: stop the listeners here first.
broker=$(app_broker_id)
app_stop_listeners
systemctl --user restart "${units[@]}" || true
# A restart that did not replace the broker left it running with its listeners stopped: open them again, so that it
# keeps serving its clients as before, and stop here (the rollback did not take effect on the running broker).
if [[ -n $broker && $(app_broker_id) == "$broker" ]]; then
  if app_listeners_back "$broker"; then
    ql_die "upgrade failed, and the rollback could not restart the broker: the broker that ran when the upgrade failed still runs and serves its clients. The saved units are back in place: systemctl --user restart ${units[*]} starts the previous version (journalctl --user -u emqx.service)"
  fi
  ql_die "upgrade failed, the rollback could not restart the broker, and its MQTT listeners are stopped: run systemctl --user restart ${units[*]} (journalctl --user -u emqx.service)"
fi
if ql_wait_container_healthy woow-emqx 180 && "$REPO/tests/smoke.sh" --quick; then
  ql_die "upgrade failed and was rolled back; the previous version is running again"
fi
ql_die "upgrade failed and the rollback is unhealthy too. Restore data with scripts/restore.sh (backup: ${data:-none})"
