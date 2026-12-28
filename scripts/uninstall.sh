#!/usr/bin/env bash
# scripts/uninstall.sh: remove the Woow EMQX Quadlet units. Keeps all data by default.
#
#   scripts/uninstall.sh                  stop and remove the units; keep volumes, network, secrets,
#                                         images, ~/.config/emqx and every backup
#   scripts/uninstall.sh --purge [--yes]  also delete the volumes, the network, the woow-emqx-*
#                                         secrets and ~/.config/emqx, after a final backup of the
#                                         data volume and the env file into ~/.local/share/woow-backups/emqx
#   scripts/uninstall.sh --dry-run        report what would be removed
#
# --purge is the only way this repo deletes data. Images and backups are never deleted.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=common.sh
. "$REPO/scripts/common.sh"

purge=0 yes=0
while (($#)); do
  case $1 in
    --purge) purge=1 ;;
    --yes) yes=1 ;;
    --dry-run) export QL_DRY_RUN=1 ;;
    -h | --help) sed -n '2,11p' "$0"; exit 0 ;;
    *) ql_die "unknown option $1 (see --help)" ;;
  esac
  shift
done
ql_require_rootless
ql_lock "$APP"
# The installed unit can be older than the listener stop in its stop path (an uninstall from a newer checkout): when the
# unit stop below stops this package's broker (app_unit_broker_id), its listeners are stopped first, so no client logs in
# while it stops (under --dry-run this is only reported). Any other container named woow-emqx, for example a compose-era
# broker on a host without these units, is left alone. If the broker still runs after the unit stop (the stop failed or
# did not reach it), its listeners are opened again (app_listeners_back), so it keeps serving its clients.
listeners_back() {
  app_listeners_back "$1" \
    || ql_die "woow-emqx still runs with MQTT listeners stopped: stop it, or open them with podman exec woow-emqx emqx ctl listeners start <id> (emqx ctl listeners lists them)"
}
if ((!purge)); then
  broker=$(app_unit_broker_id)
  [[ -z $broker ]] || app_stop_listeners
  ql_uninstall_units "$APP"
  listeners_back "$broker"
  exit 0
fi

app_confirm "$APP" "$yes" "--purge deletes the EMQX volumes, network, secrets and settings"
if [[ ${QL_DRY_RUN:-0} != 1 ]]; then
  final=$(app_new_backup_dir final)
  broker=$(app_unit_broker_id)
  [[ -z $broker ]] || app_stop_listeners
  systemctl --user stop emqx-ngrok.service emqx-entrance.service emqx.service >/dev/null 2>&1 || true
  if [[ -n $broker && $(app_broker_id) == "$broker" ]]; then
    # nothing is deleted while this package's broker still runs: it gets its listeners back, and the purge stops here
    rmdir -- "$final" 2>/dev/null || true
    listeners_back "$broker"
    ql_die "emqx.service did not stop woow-emqx: it still runs and serves its clients, and nothing was purged"
  fi
  if podman volume exists woow_emqx_data; then ql_backup_volume woow_emqx_data "$final" >/dev/null; fi
  app_backup_secrets "$final"
  if [[ -f $ENV_FILE ]]; then install -m 600 -- "$ENV_FILE" "$final/${ENV_FILE##*/}"; fi
  ql_info "final backup: $final"
fi
ql_uninstall_units "$APP" --purge
if [[ ${QL_DRY_RUN:-0} == 1 ]]; then
  ql_info "[dry-run] --purge would also remove $HOME/.config/$APP"
else
  rm -rf -- "$HOME/.config/$APP"
  ql_info "removed $HOME/.config/$APP (a copy of the env file is in the final backup)"
fi
