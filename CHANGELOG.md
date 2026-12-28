# Changelog

## Unreleased

- The broker's MQTT listeners are stopped before the broker stops: an `ExecStop=` line in `quadlet/emqx.container`
  (every restart, `systemctl --user stop`, a shutdown), and `app_stop_listeners` in `scripts/common.sh` for the
  scripts that can stop the broker while an older unit is still installed: the cold backup that
  `scripts/upgrade.sh --cold` takes before it installs the new units, a cold `scripts/restore.sh`,
  `scripts/uninstall.sh`, the rollback of `scripts/upgrade.sh` (it restarts the saved units), and the cutover and
  the rollback of `scripts/migrate-legacy.sh` (the cutover stops the legacy container with `podman stop`). When the
  stop or restart that follows fails and the same broker still runs, `app_listeners_back` opens its listeners again,
  so that it keeps serving; the rollback of `scripts/upgrade.sh` then stops with its own message instead of
  reporting a rollback. `scripts/uninstall.sh` stops the listeners only when its unit stop stops this package's
  broker (`app_unit_broker_id`: this package installed `emqx.container`, `emqx.service` is active and its
  `PODMAN_SYSTEMD_UNIT` label is on the running `woow-emqx`), so another container of that name, such as a
  compose-era broker on a host without these units, keeps its listeners; when the broker still runs after the unit
  stop, it gets them back, and `--purge` then stops before it deletes anything. The rollback of
  `scripts/migrate-legacy.sh` uses the same guard before it removes the units: a `woow-emqx` that no unit of this
  package runs keeps its listeners when the rollback stops on it; this package's broker, when its unit stop leaves it
  running, is removed as a Quadlet leftover with its listeners still stopped, or gets them back when the rollback
  stops while it still runs. EMQX 5.8.9 closes its listeners last, after the applications behind them: a client that
  logged in during that window crashed the authentication hook, and EMQX logged the failed call with its arguments,
  the client's password included; the smoke test's A8 then failed and `upgrade.sh` rolled back. The calls
  (`emqx_listeners:stop_listener/1` for each running listener, what `emqx ctl listeners stop` does, and
  `emqx_listeners:start_listener/1` for each enabled listener that does not run) are runtime only: the configuration
  keeps every listener enabled. They are bounded (20 s, then SIGKILL after 5 s more) and never fatal (the unit's line
  has `-`): Quadlet's own stop runs after it in every case, within `TimeoutStopSec=60` and within the 180 s shutdown
  budget of the README's drop-in. Stop or restart the broker only through `systemctl --user` or these scripts:
  `podman stop` or `podman restart` bypasses the listener stop.
  Upstream: EMQX 6.0.4, 6.1.5, 6.2.4 and 6.3.0 stop the listeners before the applications
  ([emqx/emqx#18523](https://github.com/emqx/emqx/pull/18523)), and so does EMQX Enterprise 5.8.12
  ([emqx/emqx#18623](https://github.com/emqx/emqx/pull/18623)); EMQX 5.9.0 and later also redact the arguments of a
  failed hook call (commit [c6f8e23](https://github.com/emqx/emqx/commit/c6f8e2369c7d981e409977a9a1309d87e94dcd67),
  which reached master with the merge of emqx/emqx#14261). The open-source 5.8 line ends at 5.8.9, and 5.9.0 and
  later are under the Business Source License 1.1: the image stays at 5.8.9.
- The broker's MQTT listeners open only once its authentication and authorization are ready. EMQX 5.8.9 opens them
  while it boots, 0.2 to 0.5 s before emqx_auth has registered its hooks, and accepts every login in between: in the
  e2e runs of the listener stop, 110 to 165 logins with a wrong password or without credentials were accepted per job
  while the broker started (runs 52168325241 and 52170046900). `quadlet/emqx.container` now boots the broker without
  them (`Environment="ERL_AFLAGS=-emqx boot_modules [broker]"`: emqx_app then skips `emqx_listeners:start/0`; an
  `Environment=` line beats the env file, and the settings page refuses `ERL_*`), and `ExecStartPost=` runs
  `config/listener-gate.sh`, which `install.sh` installs as `~/.config/emqx/listener-gate.sh`. It waits until every
  application of the broker has started (`emqx_machine` runs), authentication is in place (emqx_authn_chains holds
  its `authenticate` hook and no longer its `authenticate_deny` hook: 5.8.9 removes the deny hook before it adds the
  real one, and in between neither is there) and authorization is in place (emqx_authz holds its `authorize` hook, no
  longer `authorize_deny`). It checks in the running broker that it booted without its listeners (its effective
  `boot_modules` is `[broker]`, whatever the command line holds, and no listener runs yet), puts `boot_modules` back
  to EMQX's default (so that a shutdown stops the listeners again), opens them with `emqx_listeners:start/0` and
  checks that every enabled listener runs. Without any MQTT authenticator (EMQX then lets every client in) it keeps
  them closed, says so once in the journal, and opens them as soon as one is added, for example on the dashboard. It
  reads the broker's answer from `emqx eval`'s standard output only, from the line where the answer starts (warnings
  printed before it are skipped; podman's standard error is shown in its messages, never parsed). A start or restart
  through `systemctl --user`, `install.sh`, `upgrade.sh` or the settings page returns once the listeners are open;
  the dashboard and the healthcheck (`/status` on the dashboard listener) do not wait for them. That makes a restart
  slower: in e2e run 52188654934 `systemctl --user restart` returned after 5.5 to 7.9 s instead of 1.7 to 3.0 s, and
  the longest pause in the test clients' logins per restart grew at the median from 4.77 to 6.76 s in the job from main
  25a2352 (from 4.76 to 5.43 s and from 3.58 to 4.85 s in the other two jobs). When the listeners
  cannot be opened (not within `WOOW_EMQX_GATE_SECONDS`, 300 s by default; a listener that does not start; a broker
  that booted with its listeners on), the gate stops the listeners that run, then the broker container (`podman stop
  -t 30`: after a failed start systemd skips `ExecStop=`, Quadlet's `podman rm` among them, and would kill the broker
  only after `TimeoutStopSec`; when EMQX does not stop within the 30 s, podman kills it, and the gate says so, with
  podman's own message), and exits 1: the start of `emqx.service` fails visibly (`listener-gate: ERROR: ...` in its
  journal) and `Restart=always` starts the broker again; it never runs with its listeners closed behind a successful
  start. A stop or restart that arrives while the gate still runs (`emqx.service` is "activating") skips `ExecStop=`
  as well: systemd runs it only for a service that finished starting. It sends SIGTERM to the gate and to conmon,
  which passes it on to EMQX; EMQX shuts down, Quadlet's `ExecStopPost=` (`podman rm -f`) removes the container, and
  the unit ends failed (result `signal`). The e2e phase `stop-while-activating` measured such a stop of a booted
  broker at 1.5, 1.8 and 1.9 s (run 52188654934), with no listener stop of the unit, no listener started, no password
  in the journal and no login that must fail accepted. The listeners are still closed then, as the gate opens them as
  its last step. A stop after that open and before systemd marks the unit active shut EMQX down with them open; the
  next entry closes that. The gate ends at once on that SIGTERM. `scripts/upgrade.sh --cold` no longer starts
  the broker under the installed units between its cold backup and its install (such a unit opened the listeners
  while the broker booted): it pulls the new images first, `scripts/backup.sh --cold --leave-stopped` leaves the
  broker stopped once the copy is made (a failed copy starts it again), `install.sh` starts it under the new units,
  and if `upgrade.sh` ends before that, a cleanup hook starts the units it stopped. The rollback of `upgrade.sh` to an
  older version removes the gate with the units of the failed upgrade, and that rollback start opens the listeners
  while the broker boots, as the older version did. A restart does to a persistent session what it did before: EMQX
  5.8.9 keeps sessions in memory, so a session does not survive a restart of the broker; keeping them (durable
  sessions of a later EMQX) is later work, not part of this change. Upstream: EMQX refuses connections until the node is ready with
  [emqx/emqx#18356](https://github.com/emqx/emqx/pull/18356) (5.8.12, 5.9.4, 5.10.5) and
  [emqx/emqx#18357](https://github.com/emqx/emqx/pull/18357); the gate and the `ERL_AFLAGS` line can go once the
  image has them.
- The start gate also covers a stop in the moment between its open of the MQTT listeners and systemd marking
  `emqx.service` active. systemd skips `ExecStop=` in that moment (the unit is still activating), so EMQX got SIGTERM
  with its listeners open and, as before the listener stop, logged the password of a client that logged in during its
  shutdown. Before it opens the listeners, `config/listener-gate.sh` now installs a debug function (`sys:install/3`)
  in `erl_signal_server`, the broker process that receives the SIGTERM. It runs before EMQX's own SIGTERM handler
  starts the shutdown, waits for an open of the gate that is under way (the call holds the registered name
  `woow_listener_gate_opening`; at most 10 s), stops every running listener with the call of the unit's `ExecStop=`
  (in a process of its own, at most 10 s), prints `listener-gate: SIGTERM while the MQTT listeners ran: stopped them
  before the broker's own shutdown: ...` on the broker's output and removes itself; after the unit's listener stop it
  finds nothing to stop and prints nothing. `erl_signal_server` takes no install while it runs EMQX's own SIGTERM
  handler, which returns only after EMQX's application stop (`emqx_machine_boot:stop_apps/0`, which stops the `emqx`
  application and with it the hooks that the readiness check reads) has run. So after a SIGTERM that came first the
  install waits until then (at most 5 s; then it fails and nothing is opened), and the gate checks readiness once more
  after the install, so a broker whose applications were stopped is not opened. A listener stop in `ExecStopPost=`
  would come too late: systemd runs it only
  after conmon, which passes the SIGTERM on to EMQX, has ended. A second call of the gate that finds the name taken
  waits (`opening`). New e2e phase `stop-after-open`: a drop-in adds `ExecStartPost=/usr/bin/sleep 10` after the gate,
  so that the unit stays activating with the listeners open, and the unit is stopped 0, 0.5, 1, 2 and 4 s after the
  gate's open, twice each, while the clients connect, first with the gate of c00b752 (before the hook), then with this
  one; per stop it counts the password copies in the journal and in the stopped container's own log (captured with
  `podman logs -f` while it ran), and it checks that EMQX's own SIGTERM handler spoke (`received_terminate_signal`)
  and, with this gate, that the hook spoke before it, in both. In runs 52208535519 and 52211774325 all 10 stops per job came in that moment (0.07 to
  4.3 s after the first listener line of the open, the unit activating): with the gate of c00b752 every stop left the
  MQTT password in the journal and in the container log (in the jobs from 8cda02b, main 25a2352 and 937ab4b: 161, 435
  and 182 copies in the first run, 362, 315 and 161 in the second, the same count in both places; 170, 473 and 196 crash
  lines and 9, 38 and 14 logins that must fail accepted in the first); with this gate 0 copies, 0 crash lines and 0 such
  logins, and the hook stopped the listeners in 10 of 10 stops per job; the stops took 1.44 to 2.21 s. Without a
  drop-in the moment from the first listener line of the open to systemd's `Started` was 0.033 to 0.084 s at the
  median of a job, at most 0.164 s, over 10 starts through the gate per job and run. New stand-in cases in
  `tests/listener-gate.sh` and `tests/listener-gate-erlang.sh`.
  `stop-path-e2e.yml` now runs for pull requests to main and pushes to main that change the units, the scripts, the
  configuration, the smoke test, the workflow or its harness, and by hand; its fixed jobs run two at a time.
- `tests/smoke.sh` A8 counts the emqx.service journal of the current broker run: from the start of the current
  invocation, or from the new `--since T` when that is earlier (`install.sh` and `upgrade.sh` pass the moment they
  started, so a password logged by their own restart still fails). A password that an earlier run left in the journal
  is a WARN; before, it failed every later smoke test and rolled back every upgrade until the journal rotated. When
  systemd cannot say when the current run started, the whole journal counts, as before.

- Settings engine 2.0.8 (byte-identical to Woow_cockpit `app-settings/`, SHA-256 pinned by the tests): after a settings
  change's `try-restart` reports success, the units are watched for 15 seconds; a unit that stops, fails or is
  restarted again and again by systemd in that time (new settings that make the app exit right after it starts)
  now counts as a failed run and is rolled back (2.0.7 could not see it). A run that restarts units therefore takes
  about 15 seconds longer. The settings page no longer lists units this host does not have, or oneshot jobs a
  timer runs, as "waiting for a restart". Requires a Cockpit that binds replays for engine 2.0.8
  (`BOUND_REPLAY_ENGINES`): update Cockpit first.

- Settings engine 2.0.7 (byte-identical to Woow_cockpit `app-settings/`, SHA-256 pinned by the tests): `podman secret
  create` passes `--replace` only for an existing secret (podman 4.9.3 on Ubuntu 24.04 refuses it for a missing one;
  EMQX was not affected because `install.sh` creates the authtoken placeholder, but the engine is shared). When the
  background run of a settings change fails (installer exit code, or a unit that does not come back after its
  try-restart), the engine puts the changed env keys back to their earlier values and runs the installer, or restarts
  the units, again with them; the page says 已回退 and offers no 重新套用. A password changed in the same save (the ngrok
  authtoken) keeps its new value and is named in the message. If the rollback cannot finish, the new values stay and
  重新套用 applies them. Requires a Cockpit release that binds replays for engine 2.0.7: update Cockpit first.

- Cockpit settings page (protocol v2, aligned with the Home Assistant add-on and PaaS): `config/settings.json`, the
  shared engine `scripts/lib/woow_app_settings.py` 2.0.5 (byte-identical to Woow_cockpit `app-settings/`; version and
  SHA-256 pinned by the tests) and its stub `scripts/settings.py`. Fields: public MQTT through ngrok, the ngrok authtoken
  (podman secret), the reserved ngrok address and log level, plus advanced custom `EMQX_*` variables, publish address
  and ports. `install.sh` records the checkout in `~/.config/emqx/package-dir`. The ngrok fields only install, remove
  or restart the tunnel container, which runs behind `config/ngrok-guard.sh` (entry below): the page cannot open the
  tunnel while EMQX lets clients in without valid MQTT credentials, and custom variables cannot set the tunnel
  listener (`EMQX_LISTENERS__TCP__NGROK__*`) or authentication (`EMQX_AUTHENTICATION*`).
- Custom variables also refuse the exact parent names of the subtrees they refuse: `EMQX_LISTENERS`,
  `EMQX_LISTENERS__TCP`, `EMQX_LISTENERS__TCP__NGROK`, `EMQX_LISTENERS__WS`, `EMQX_LISTENERS__WS__ENTRANCE`,
  `EMQX_LISTENERS__WS__DEFAULT`, `EMQX_LISTENERS__WS__DEFAULT__WEBSOCKET`, `EMQX_NODE` and `EMQX_DASHBOARD`. EMQX reads
  such a variable as a whole HOCON object, so `EMQX_LISTENERS__TCP__NGROK={...}` could otherwise set the tunnel
  listener. Deeper names of the listeners the package does not own still pass.
- Settings engine 2.0.5, and custom variables declare `"hocon_prefix": "EMQX_"`: names are compared the way EMQX reads
  them. A refused name in another case or with other runs of `__` is the same setting and is refused too, and so is
  every parent path of what the unit, the page and the deny list protect (for example `EMQX_LOG` and
  `EMQX_LOG__CONSOLE` above the log level); the answer is `env-reserved`, before the env file is written or anything
  restarts. The names the image's start scripts read for the node name, the Erlang cookie and the boot settings
  (`EMQX_NODE_NAME`, `EMQX_NODE_COOKIE`, `EMQX_NAME`, `EMQX_HOST`, `EMQX_BOOT_CONFIGS`) are refused as well. Names below
  the listeners the package does not own still apply (`EMQX_LISTENERS__TCP__DEFAULT__MAX_CONNECTIONS`,
  `EMQX_LISTENERS__SSL__DEFAULT__BIND`, `EMQX_LISTENERS__WS__DEFAULT__WEBSOCKET__MQTT_PATH`, ...). A Cockpit release
  that does not accept engine 2.0.5 still reads and saves the page but answers 重新套用 of a run with
  `replay-unsupported`.
- Custom variables refuse the Erlang runtime variables that the image's start script (`bin/emqx` of EMQX 5.8.9),
  `erlexec` and `escript` read: `ERL_*`, `EPMD_ARGS`, `ESCRIPT_*`, `ROOTDIR`, `RELDIR`, `BINDIR`, `EMU`, `PROGNAME`,
  `CODE_LOADING_MODE`, `DEBUG`, `IS_ELIXIR`, `EMQX_CONSOLE_FLAVOR`, `BASE_RUNNER_ROOT_DIR` and `EMQX_SSL_DIST_OPTFILE`
  (`env-reserved`, before the env file is written or anything restarts). None of them is an EMQX setting; EMQX settings
  stay `EMQX_*` names. A list saved earlier is not checked again: remove such names from the managed block of
  `~/.config/emqx/emqx.env` if it has any, or delete their rows on the settings page and save.
- Settings engine 2.0.2 to 2.0.4 behaviour (all in the vendored engine): numbers beyond 2^53 are refused instead of
  failing the settings page; a podman failure shows a secret as unknown (`secret-unknown`) instead of not set, and
  clearing it is refused; apply checks the whole request and every env file it rewrites before the first secret is
  written, and a later failure says exactly what was stored (`partial`), which 重新套用 then applies; 重新套用 asks the
  run's confirmations again (`{"confirm": true}`). A retry bound to a run ID is checked against that run under the
  settings lock and new run IDs include random entropy (a legacy unbound retry remains available to old clients).
  Settings, actions and retries are refused when the systemd state cannot be confirmed, before settings are written
  or a job starts. The tests' fake podman answers a missing secret with podman's own "no such secret" message.
- The ngrok authtoken secret is a labelled placeholder (`io.woowtech.placeholder=true`) until a real one is set, and
  only a real one reaches the tunnel container (it waits with `ngrok authtoken is not set` otherwise). A non-interactive
  `--with-ngrok` without `NGROK_AUTHTOKEN` now installs the waiting tunnel instead of stopping; a replaced authtoken
  restarts the tunnel at the next `install.sh` run; backups leave the placeholder out.
- Hardening of the optional ngrok tunnel: it now opens only while EMQX requires valid MQTT credentials. The tunnel
  listener refuses clients without a username (`enable_authn = quick_deny_anonymous`, set in `quadlet/emqx.container`
  so the env file cannot relax it), and the tunnel container's new `config/ngrok-guard.sh` connects to that listener
  once without a username and once with made-up credentials before the tunnel starts and every 30 seconds; the tunnel
  runs only while EMQX refuses both as a credential check (MQTT return code 4 or 5; any other answer, none or a late
  one counts as not checked), otherwise it is stopped at that check, its address is retracted and the log says why. It
  opens again by itself once authentication is set up in the Dashboard. `config/ngrok.sh` (shared with PaaS), the LAN
  listeners and the topic rules are unchanged. `tests/test_ngrok_guard.py` runs the guard under dash and busybox.
- `tests/smoke.sh` no longer fails A4 (Dashboard login with the generated password) and A5/A6/A10 (anonymous login refused,
  this package's MQTT user, other users' topics denied) after a Home Assistant import. The Cockpit's import restores Home
  Assistant's Dashboard accounts, authentication and ACL on purpose (as restoring a backup on Home Assistant OS does) and
  leaves the marker `woow-ha-import.json` in the data volume; with the marker those checks print WARN, everything else
  (units, health, ports, entrance, A7-A9) still counts. Without it every `scripts/upgrade.sh` after an import failed the
  smoke test and rolled the upgrade back. `tests/smoke-a4.sh` covers it.
- `emqx.service` removes leftover `woow-emqx-entrance` and `woow-emqx-ngrok` containers before it starts
  (`ExecStartPre=/usr/bin/podman rm --ignore --force ...`). Both join the broker's network namespace, and podman refuses
  to remove a container that others depend on. When a stop never finished (on Ubuntu the user manager gets 5 s at
  shutdown, while EMQX takes up to 30 s to flush its database), the joiners stayed behind and every later
  `podman run --replace` of `woow-emqx` exited 125: after the reboot the broker stayed down until someone removed them by
  hand. A normal stop or restart already stops the joiners first (`PartOf=`/`After=`), so only leftovers are removed;
  no volume and no other container is touched. Installing the changed unit (`scripts/install.sh` or `scripts/upgrade.sh`)
  restarts the broker once. `tests/dryrun.local.sh` checks the line, that every container with
  `Network=container:woow-emqx` is on it, and that the podman 4.9.3 generator keeps it in `emqx.service`.

## 7.0.0 — 2026-11-11 (BREAKING: MQTT topic authorization)

- Aligned the broker image with the HA add-on 5.9.1 and PaaS chart 0.1.11: EMQX 5.8.9.
- Added the PaaS per-user topic ACL (`<username>/#`, default deny), disk-backed retained messages,
  Prometheus basic authentication, and a generated Erlang node cookie.
- Added a pinned nginx entrance on port 18083. It serves the dashboard and `/mqtt` WebSocket,
  hides status, API docs and scrape routes, and rate-limits dashboard logins.
- Updated optional ngrok to the PaaS 3.39.11 Alpine agent. It forwards to a private PROXY protocol
  v2 listener and redacts credentials from error logs. No token is needed when ngrok is disabled.
- Cold backups now include private copies of Podman secrets with checksums; cold restores recover
  matching secrets and take a pre-restore backup. Reconciles Podman network and volume units after
  a Podman storage reset.
- Extended the installed-host smoke test to cover the entrance, WebSocket upgrade and denied
  cross-user MQTT subscription. See `docs/ha-paas-parity-2026-11-11.md` for the source comparison.

Existing ordinary MQTT users who published outside their own `<username>/#` must be granted a
dashboard ACL or superuser role before their old topic patterns will work. The default seeded
`woow` user uses `woow/#`.

## 6.0.0 — 2026-09-12 (BREAKING)

Quadlet + systemd is now the only deployment in this repo.

- **Quadlet units** (`quadlet/`) for rootless podman 4.9+, installed by `scripts/install.sh`. They
  start at boot through linger and restart when the broker crashes. The old compose stack had no boot
  recovery on rootless podman: `restart: unless-stopped` is not restarted by `podman-restart.service`.
- **Anonymous MQTT is off by default** (BREAKING for clients without credentials). EMQX 5 has no
  allow-anonymous switch: a client is anonymous whenever the authentication chain is empty, and
  `EMQX_ALLOW_ANONYMOUS` never worked in 5.x. `config/base.hocon` now declares a built-in-database
  authenticator. The first MQTT user (`WOOW_EMQX_MQTT_USER`, default `woow`) is seeded from a podman
  secret. To allow anonymous clients on a closed network, disable the authenticator in the Dashboard.
- **Generated credentials in podman secrets:** `woow-emqx-dashboard-password`,
  `woow-emqx-mqtt-password` (+ `woow-emqx-mqtt-bootstrap`), `woow-emqx-ngrok-authtoken`. No
  `admin` / `public` default any more.
- **Ports bind 127.0.0.1** by default. `WOOW_EMQX_BIND` and `WOOW_EMQX_PORT_*` in
  `~/.config/emqx/emqx.env` are rendered into the units at install time.
- **Images pinned by digest:** emqx 5.8.9, ngrok 3.39.11-debian (was the floating `:3`).
- **Scripts:** `install.sh`, `upgrade.sh` (unit rollback on failure), `uninstall.sh` (`--purge` is the
  only way to delete data), `backup.sh`, `restore.sh`, `ngrok-url.sh`.
- **Tests and CI:** `tests/dryrun.sh` (Quadlet 4.9.3 dry-run and `systemd-analyze verify`),
  `tests/smoke.sh` (installed-host checks), `tests/lint-repo.sh`, and two GitHub workflows.
- **Removed:** `docker-compose.yml`, `docker-compose.ngrok.yml`, `.env.example`, `podman-quadlet/`
  (its units could not start: `EnvironmentFile=-…` and a hard-coded `public` password), the Portainer
  instructions, and the host-specific "Option A/B". Docker users stay on the `compose-final` tag.

Container, volume and network names are unchanged (`woow-emqx`, `woow_emqx_data`, `woow_emqx_log`,
`woow_emqx_network`), so an existing compose host adopts its data in place. See the README section
"Migrating an existing compose deployment".

## v5.9.0 — 2026-08-26

Parity release with `Woow_ha_emqx` v5.9.0 (HA add-on).

- **Pin EMQX to `5.8.9`** (was floating `latest`). Matches the version bundled in the HA add-on Dockerfile.
- **Built-in ngrok TCP tunnel (opt-in)** — mirrors the HA add-on's ngrok integration.
  - New sidecar service `ngrok` (image `ngrok/ngrok:3`) tunnels raw MQTT (1883).
  - New one-shot `ngrok-announce` polls `http://ngrok:4040/api/tunnels` and logs the public URL (60 × 2s), matching the HA `ngrok-announce` s6 service.
  - Delivered as an overlay file `docker-compose.ngrok.yml` (opt-in via `-f docker-compose.yml -f docker-compose.ngrok.yml`). Compose profiles were rejected because `podman-compose 1.0.6` starts profile services unconditionally, causing crash-loops when `NGROK_AUTHTOKEN` is empty.
  - New env var: `NGROK_AUTHTOKEN`. Reserved TCP address is set by editing the overlay file's `command:` line (not via env — podman-compose 1.0.6 does not honor `${VAR:+...}` conditional expansion).
  - 8083 (MQTT-over-WebSocket) remains out of scope — use Cloudflare Tunnel.
- **Deploy target: a rootless Podman host** — added README section and Quadlet units under `podman-quadlet/` for systemd `--user` auto-start with `loginctl enable-linger`.
- `container_name`, volume names and network name now respect `COMPOSE_PROJECT_NAME` (default `woow`) — avoids collisions when running multiple stacks on the same host.
- Removed the deprecated `version: '3.8'` top-level key from `docker-compose.yml`.
- Fixed EMQX version reference in `README.md` (was `6.0.0`, now `5.8.9`).

## v0.1.0 — 2026-08-05

- Initial split from `Woow_eqmx_docker_compose_all` (branch `podman`, note typo `eqmx` in old repo).
- `emqx/emqx:latest`, ports 1883 / 8883 / 8083 / 8084 / 18083, named volumes `emqx_data` / `emqx_log`.
