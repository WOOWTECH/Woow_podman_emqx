# EMQX MQTT broker on rootless Podman (Quadlet + systemd)

[繁體中文](README_zh-TW.md)

This repo runs the **EMQX 5.8.9** MQTT broker as rootless Podman
[Quadlet](https://docs.podman.io/en/v4.9.3/markdown/podman-systemd.unit.5.html) units under
`systemd --user`. The broker starts at boot through linger, restarts when it crashes, and gets its
per-host settings from one env file.

Other platforms:
[Woow_k3s_emqx](https://github.com/WOOWTECH/Woow_k3s_emqx) (Kubernetes / Helm) ·
[Woow_ha_emqx](https://github.com/WOOWTECH/Woow_ha_emqx) (Home Assistant add-on)

> **Docker or podman-compose users:** release 6.0.0 removed the compose files. The last compose
> version is kept at the tag
> [`compose-final`](https://github.com/WOOWTECH/Woow_podman_emqx/tree/compose-final)
> (`git clone -b compose-final https://github.com/WOOWTECH/Woow_podman_emqx.git`). That tag is not
> maintained and keeps the old defaults: anonymous MQTT is accepted and the dashboard login is
> `admin` / `public`. Change both before you use it.

## What gets installed

| Item | Name | Notes |
|---|---|---|
| Broker container | `woow-emqx` (unit `emqx.service`) | `docker.io/emqx/emqx:5.8.9`, pinned by digest |
| Dashboard entrance | `woow-emqx-entrance` (unit `emqx-entrance.service`) | Pinned nginx; dashboard and `/mqtt` WebSocket on port 18083 |
| Network | `woow_emqx_network` (unit `emqx-network.service`) | private bridge |
| Volumes | `woow_emqx_data`, `woow_emqx_log` | the same names the compose stack used, so existing data is adopted |
| Optional tunnel | `woow-emqx-ngrok` (unit `emqx-ngrok.service`) | only with `--with-ngrok` |
| Settings | `~/.config/emqx/emqx.env` (0600), `~/.config/emqx/base.hocon` | created by `scripts/install.sh` |
| Credentials | podman secrets `woow-emqx-*` | generated at install time; private copies in backups |

Security defaults:

- **Anonymous MQTT is off.** `config/base.hocon` declares a built-in-database authenticator, and the
  first MQTT user is seeded from a podman secret.
- **The dashboard password is generated.** There is no `admin` / `public` login.
- **Topic access defaults to each MQTT user's own `<username>/#`.** Unmatched topics are denied.
- **The public entrance hides status, API docs and Prometheus scrape routes.** Dashboard login is rate limited.
- **Retained messages are stored on disk.** They survive a broker restart.
- **Every port binds 127.0.0.1.** Set `WOOW_EMQX_BIND` for a LAN broker.

> **Why anonymous access is off.** EMQX 5 has no allow-anonymous switch for MQTT. A client is treated
> as anonymous whenever the authentication chain is empty, and the `EMQX_ALLOW_ANONYMOUS` variable
> from the EMQX 4 era is silently ignored. So every earlier install of this repo accepted anonymous
> clients, even with that variable set to `false`. Declaring one authenticator is what turns anonymous
> access off.

## Requirements

- Linux with systemd and cgroup v2. Tested on Ubuntu 24.04.
- Podman 4.9 or newer, rootless. Tested with 4.9.3, which is the version in Ubuntu 24.04.
- A normal login session for the user who owns the containers (ssh or console, not `su` or `sudo -u`).
- Linger for that user. `install.sh` enables it; when polkit refuses, it prints the one `sudo` command
  to run.
- Free ports: 1883, 8883, 8083, 8084, 18083. Each one can be moved.
- About 250 MB of disk for the image and about 50 MB of RAM when idle.

## Install

```bash
git clone https://github.com/WOOWTECH/Woow_podman_emqx.git
cd Woow_podman_emqx
scripts/install.sh               # first run: creates ~/.config/emqx/emqx.env and stops so you can review it
nano ~/.config/emqx/emqx.env     # optional: bind address, ports, MQTT user name
scripts/install.sh               # render, validate, pull, create secrets, start, run tests/smoke.sh
```

`install.sh` runs these steps in order. Nothing is installed until rendering and the Quadlet dry-run
pass.

1. Preflight checks, then linger.
2. The env file.
3. The legacy-container guard.
4. Render the units, then run the Quadlet dry-run and `systemd-analyze verify`.
5. Pull the images.
6. Create the podman secrets.
7. Install the units, and restart only the units that changed.
8. Wait for the health check, then run `tests/smoke.sh`.

Useful options:

| Option | Effect |
|---|---|
| `--accept-defaults` | On the first run, keep going with the example settings instead of stopping. |
| `--set KEY=VALUE` | Store a setting in the env file first. You can repeat it. Only keys from `config/emqx.env.example` are accepted, and credentials never are. |
| `--with-ngrok` / `--without-ngrok` | Add or remove the ngrok tunnel. See [ngrok](#ngrok-tcp-tunnel-optional). |
| `--dry-run` | Render and validate, and show what would change, without touching anything. |
| `--no-start`, `--no-smoke` | Install without starting; skip the smoke test. |

A non-interactive install on moved ports, for example on a host where the standard ports are taken:

```bash
scripts/install.sh --set WOOW_EMQX_PORT_MQTT=21883 --set WOOW_EMQX_PORT_DASHBOARD=28083
```

Running `install.sh` again is safe. With nothing changed, it restarts nothing.

## Configure

Edit `~/.config/emqx/emqx.env`, then run `scripts/install.sh` again. It re-renders the units and
restarts the broker only when something it reads has changed.

| Key | Default | Meaning |
|---|---|---|
| `WOOW_EMQX_BIND` | `127.0.0.1` | Address the ports are published on: `127.0.0.1`, an IPv4 address of this host, or `all` (IPv4 and IPv6). |
| `WOOW_EMQX_PORT_MQTT` | `1883` | MQTT over TCP |
| `WOOW_EMQX_PORT_MQTTS` | `8883` | MQTT over TLS (EMQX's bundled self-signed certificate) |
| `WOOW_EMQX_PORT_WS` / `_WSS` | `8083` / `8084` | MQTT over WebSocket / secure WebSocket |
| `WOOW_EMQX_PORT_DASHBOARD` | `18083` | Dashboard and REST API |
| `WOOW_EMQX_MQTT_USER` | `woow` | MQTT user seeded on first start |
| `WOOW_EMQX_NGROK` | `0` | `1` runs the ngrok tunnel (set by `--with-ngrok` or the settings page) |
| `WOOW_EMQX_NGROK_REMOTE_ADDR` | empty | Reserved ngrok TCP address, for example `1.tcp.ngrok.io:12345` |
| `EMQX_*` | | Any EMQX setting, passed to the broker unchanged (`EMQX_LOG__CONSOLE__LEVEL=info`, ...) |

The env file must not hold credentials. `install.sh` refuses keys ending in `PASSWORD`, `SECRET`,
`TOKEN` or `_KEY` that have a value.

### Cockpit settings page

Cockpit's Tools > Applications > EMQX > Settings edits the same env file and podman secret: the page runs this
package's `scripts/settings.py` (fields in `config/settings.json`; the engine `scripts/lib/woow_app_settings.py` is
byte-identical to the canonical copy in Woow_cockpit). Every `install.sh` run writes this checkout's path to
`~/.config/emqx/package-dir`, which is how Cockpit finds the package. The settings match the Home Assistant add-on
and PaaS:

| Setting | Env key / secret | Applied by |
|---|---|---|
| Public MQTT (ngrok) | `WOOW_EMQX_NGROK` | re-running `install.sh` (installs or removes the tunnel) |
| ngrok authtoken | secret `woow-emqx-ngrok-authtoken` | re-running `install.sh`, which restarts the tunnel |
| ngrok reserved address (optional) | `WOOW_EMQX_NGROK_REMOTE_ADDR` | re-running `install.sh` |
| Log level | `EMQX_LOG__CONSOLE__LEVEL` | restarting `emqx.service` |
| Advanced: custom environment variables | a managed block at the end of the env file (`EMQX_*`) | restarting `emqx.service` |
| Advanced: publish address, the five ports | `WOOW_EMQX_BIND`, `WOOW_EMQX_PORT_*` | re-running `install.sh` |

Changes are applied in the background (`systemd-run --user`) and restart only running services; a stopped broker
stays stopped and reads the new values when it starts. Because the page changes `EMQX_*` values the broker reads,
the next `install.sh` run restarts the broker once more (it compares a hash of the env file). Custom variables cannot
set what the package manages (`WOOW_*`, the unit's own `EMQX_NODE__*` and `EMQX_DASHBOARD__*`, the entrance and the
ngrok listener `EMQX_LISTENERS__TCP__NGROK__*`), authentication and authorization (`EMQX_AUTHENTICATION*`,
`EMQX_AUTHORIZATION*`: use the Dashboard), or names ending in `PASSWORD`, `PASSWD`, `SECRET`, `TOKEN` or `_KEY`; a
value cannot start with a quote. The parent names that would set those as a whole object (`EMQX_NODE`,
`EMQX_DASHBOARD`, `EMQX_LISTENERS`, `EMQX_LISTENERS__TCP`, `EMQX_LISTENERS__TCP__NGROK`, `EMQX_LISTENERS__WS` and the
entrance and default WebSocket listener names below it) are refused too. Names are compared the way EMQX reads them
(settings engine 2.0.5 with `"hocon_prefix": "EMQX_"` in `config/settings.json`): a refused name written in another
case or with other runs of `__` is the same setting and is refused as well, and so is every parent path of a setting
the package manages (for example `EMQX_LOG` and `EMQX_LOG__CONSOLE` above the log level). The names the image's start
scripts read for the node name, the Erlang cookie and the boot settings (`EMQX_NODE_NAME`, `EMQX_NODE_COOKIE`,
`EMQX_NAME`, `EMQX_HOST`, `EMQX_BOOT_CONFIGS`) are refused too, and so are the Erlang runtime variables the image's
start script, `erlexec` and `escript` read (`ERL_*`, `EPMD_ARGS`, `ESCRIPT_*`, `ROOTDIR`, `RELDIR`, `BINDIR`, `EMU`,
`PROGNAME`, `CODE_LOADING_MODE`, `DEBUG`, `IS_ELIXIR`, `EMQX_CONSOLE_FLAVOR`, `BASE_RUNNER_ROOT_DIR`,
`EMQX_SSL_DIST_OPTFILE`): none of them is an EMQX setting. Names below the listeners the package does not own, such as
`EMQX_LISTENERS__TCP__DEFAULT__MAX_CONNECTIONS`, can still be set.

### Secrets

| Podman secret | Used for | How it reaches EMQX |
|---|---|---|
| `woow-emqx-dashboard-password` | Dashboard user `admin` | env `EMQX_DASHBOARD__DEFAULT_PASSWORD`. EMQX reads it only on the first boot of an empty data volume. |
| `woow-emqx-node-cookie` | Erlang node identity | env `EMQX_NODE__COOKIE`; keep it with the data volume for restore. |
| `woow-emqx-mqtt-password` | MQTT user `WOOW_EMQX_MQTT_USER` | Not mounted. It is the source of the bootstrap file below. |
| `woow-emqx-mqtt-bootstrap` | Seeds the MQTT user | A 0400 file for the `emqx` user. EMQX imports it when the authenticator starts and never overwrites an existing user. |
| `woow-emqx-ngrok-authtoken` | ngrok | env `NGROK_AUTHTOKEN` for the tunnel container, only once a real authtoken is set. Until then it holds a random placeholder (label `io.woowtech.placeholder=true`): the settings page shows "not set", backups leave it out and the tunnel waits. |

Read a value in a private terminal:

```bash
podman secret inspect --showsecret --format '{{.SecretData}}' woow-emqx-dashboard-password
```

To rotate the dashboard password, change it in the Dashboard first (user menu > Change password),
then update the recorded copy. `read -s` and `printf` keep the value out of your shell history and
out of any process's arguments:

```bash
read -rs -p 'new dashboard password: ' p; printf '%s' "$p" | podman secret create --replace woow-emqx-dashboard-password -; unset p
```

To rotate the MQTT password, change it in the Dashboard (Authentication > Built-in Database > Users),
then replace `woow-emqx-mqtt-password` the same way and run `scripts/install.sh`. The bootstrap file
is updated too. The import never overwrites an existing user, so the Dashboard change is what counts.

## Connect

- **Dashboard:** `http://127.0.0.1:18083/`, user `admin`, password from the secret above. From
  another machine, use `ssh -L 18083:127.0.0.1:18083 <host>`, the Cloudflare tunnel, or NPM.
- **MQTT test** with the seeded user. The password goes through a 0600 options file, not the
  command line:

  ```bash
  mkdir -p -m 700 ~/.config/woow-mqtt
  (umask 077; printf -- '-u woow\n-P %s\n' \
    "$(podman secret inspect --showsecret --format '{{.SecretData}}' woow-emqx-mqtt-password)" >~/.config/woow-mqtt/mosquitto_pub)
  XDG_CONFIG_HOME=~/.config/woow-mqtt mosquitto_pub -h 127.0.0.1 -p 1883 -t woow/test/topic -m hello
  ```

- **MQTT over WebSocket through the entrance:** `ws://127.0.0.1:18083/mqtt` with subprotocol `mqtt`.
  The direct `:8083` WebSocket listener remains available for existing clients.
- **Topic rules:** the seeded `woow` user may use `woow/#`. Add a dashboard superuser or an ACL rule
  for a hub that must see multiple users' topics. Edits in the dashboard persist across restarts.
- **Anonymous clients are refused** with `Connection Refused: not authorised`. That is expected. To
  deliberately allow anonymous access on a closed network, disable the authenticator in the Dashboard.
  The change is stored in `cluster.hocon`, which outranks `base.hocon`. The ngrok tunnel then stays closed.
- **Check everything:** `tests/smoke.sh` (use `--quick` to skip the MQTT client checks).

## ngrok TCP tunnel (optional)

This tunnel publishes raw MQTT on the internet. It forwards through a private PROXY protocol v2
listener, so EMQX can see the client's real address. Clients that come in through it must authenticate:

- The tunnel listener (`tcp:ngrok`) refuses clients without a username (`enable_authn = quick_deny_anonymous`,
  set in the unit, so the env file cannot relax it).
- Before the tunnel opens, and every 30 seconds while it runs, the tunnel container (`config/ngrok-guard.sh`)
  connects to that listener once without a username and once with made-up credentials. The tunnel runs only
  while EMQX refuses both as a credential check (MQTT return code 4 or 5); any other answer, no answer or a late
  one counts as not checked. Then the tunnel is stopped at that check (so at most about 30 seconds after, for
  example, the authenticator was disabled in the Dashboard or an imported Home Assistant configuration has none),
  its address is retracted, and the log says why. It opens by itself within about a minute once authentication
  is set up again; no restart is needed.
- The LAN listeners and the topic rules are unchanged, and `install.sh` still stops the tunnel whenever the
  smoke test fails.

```bash
NGROK_AUTHTOKEN=<your-token> scripts/install.sh --with-ngrok   # or omit the variable and type it at the hidden prompt
scripts/ngrok-url.sh                                           # tcp://N.tcp.ngrok.io:PORT
scripts/install.sh --without-ngrok                             # remove the tunnel again
```

For a stable address, reserve one in the ngrok dashboard and set `WOOW_EMQX_NGROK_REMOTE_ADDR`.
WebSocket (8083) is not tunneled; use the Cloudflare tunnel for that.

The Cockpit settings page can switch the tunnel on and take the ngrok authtoken as well. It only installs, removes
or restarts the tunnel container, so the credential check above still decides when the tunnel opens. While the
tunnel is on but has no authtoken (for example `--with-ngrok` run non-interactively without `NGROK_AUTHTOKEN`), its
container waits and logs `ngrok authtoken is not set`; once the authtoken is entered on the settings page (or
`install.sh` runs again with `NGROK_AUTHTOKEN`) the tunnel container restarts and the tunnel opens when that check
passes.

## Upgrade

The image versions are pinned in this repo. To upgrade, pull the repo and run the upgrade script:

```bash
git pull
scripts/upgrade.sh            # add --cold before an EMQX major-version upgrade
```

`upgrade.sh` does the following:

1. Takes a backup. With `--cold` it pulls the new images first, and the broker stays stopped from the
   cold copy until step 3 starts it under the new units (no start under the old units in between).
2. Saves the installed units.
3. Runs `install.sh`, which pulls the new images before touching any unit.
4. Runs the smoke test.

If step 3 or 4 fails, it puts the previous units back and restarts the broker on the previous image.
Data that a newer EMQX has already migrated is not rolled back automatically. Restore the pre-upgrade
backup with `restore.sh` if you have to go back across a major version.

Every stop of the broker first stops its MQTT listeners, so that no client can log in while EMQX shuts
down. EMQX 5.8.9 otherwise writes the password of a client that logs in during the shutdown to the
journal. The unit does it in its stop path (`ExecStop=` in `quadlet/emqx.container`): a restart by
`install.sh` or `upgrade.sh`, `systemctl --user stop` or `restart`, a shutdown. The scripts that can
stop the broker while an older unit is still installed do it themselves first (`app_stop_listeners`):
the cold backup that `upgrade.sh --cold` takes before it installs the new units, `restore.sh` of a
data volume, `uninstall.sh`, the rollback above, and the cutover of `migrate-legacy.sh`, which stops
the legacy container with `podman stop`. When such a stop or restart fails and the broker still runs,
they open its listeners again, so that it keeps serving. Stop or restart the broker only through
`systemctl --user` or these scripts: `podman stop` or `podman restart woow-emqx`, for example from a
container UI, bypasses the listener stop. The smoke test's A8 counts the broker's journal from the
start of the current broker run, or from the start of `install.sh` or `upgrade.sh` when that is
earlier: a password logged by their restart still fails the upgrade, while one that an earlier run
left behind is a WARN until the journal rotates.

Every start of the broker opens its MQTT listeners only once its authentication and authorization are
ready. EMQX 5.8.9 opens them while it boots, a fraction of a second before its authentication is up,
and accepts any login in between: a wrong password and no credentials at all. The unit boots the broker
without them (`ERL_AFLAGS=-emqx boot_modules [broker]` in `quadlet/emqx.container`, which neither the
env file nor the settings page can change) and opens them in `ExecStartPost=` with
`config/listener-gate.sh`, installed as `~/.config/emqx/listener-gate.sh`: it waits until every EMQX
application has started and authentication and authorization are in place, checks in the running broker
that it booted without its listeners, then opens every enabled listener and checks that they run.
Without any MQTT authenticator (EMQX would let every client in) it keeps them closed, says so once in
the journal, and opens them as soon as one is added, for example on the dashboard. A start or restart
through `systemctl --user`, `install.sh`, `upgrade.sh` or the settings page returns once the listeners
are open; the dashboard and the healthcheck do not wait for them. That makes a restart slower: in e2e run
[52188654934](https://github.com/WOOWTECH/Woow_podman_emqx/actions/runs/52188654934) `systemctl --user
restart` returned after 5.5 to 7.9 s instead of 1.7 to 3.0 s, and the longest pause in the test clients'
logins per restart grew at the median from 4.77 to 6.76 s (job from main 25a2352; 4.76 to 5.43 s and 3.58
to 4.85 s in the other two jobs). When the listeners cannot be opened
(not within 300 s, or a listener does not start), the gate closes the ones that run, stops the broker
container (or says that podman killed it when it did not stop within 30 s) and fails the start:
`systemctl --user status emqx.service` shows the failed start, the journal has
`listener-gate: ERROR: ...`, and systemd starts the broker again (`Restart=always`). A stop or restart
that arrives while the unit is still "activating" (the gate waits, or it has opened the listeners and
systemd has not marked the unit active yet) skips `ExecStop=`: systemd runs it only for a service that
finished starting. systemd sends SIGTERM to conmon, which passes it on to EMQX; EMQX shuts down,
Quadlet's `ExecStopPost=` removes the container, and the unit shows as failed (result `signal`) until it
starts again. Such a stop of a booted broker took 1.5, 1.8 and 1.9 s in e2e run 52188654934. While the
gate waits, the listeners are still closed, so no client logs in during that shutdown. Before it opens
them, the gate installs a SIGTERM hook in the broker: on SIGTERM it stops the listeners first, inside the
broker, and only then lets EMQX shut down (`listener-gate: SIGTERM ...` in the journal), so that a stop in
the moment between the open and the unit becoming active no longer shuts EMQX down with them open.
On its own that moment is short: from the first listener line of the open to systemd's `Started`,
0.033 to 0.084 s at the median of a job and at most 0.164 s, over the 10 starts through the gate of each
of the three jobs in e2e runs
[52208535519](https://github.com/WOOWTECH/Woow_podman_emqx/actions/runs/52208535519) and
[52211774325](https://github.com/WOOWTECH/Woow_podman_emqx/actions/runs/52211774325). Their phase
`stop-after-open` held it open with a drop-in (`ExecStartPost=/usr/bin/sleep 10` after the gate) and
stopped the unit in it 10 times per job, 0.07 to 4.3 s after the open: with the gate before the hook
(c00b752) every stop left the MQTT password in the journal and in the container's own log (161, 435 and
182 copies in the three jobs of the first run, 362, 315 and 161 in the second, the same in both places),
with this gate none did (no crash line, no login that must fail accepted), and the hook stopped the
listeners in every stop. The gate goes once the image refuses connections until the node is ready
([emqx/emqx#18356](https://github.com/emqx/emqx/pull/18356),
[emqx/emqx#18357](https://github.com/emqx/emqx/pull/18357)).

## Backup and restore

```bash
scripts/backup.sh             # hot: emqx ctl data export (config, users, rules, retained messages)
scripts/backup.sh --cold      # plus a full export of the woow_emqx_data volume (brief downtime)
scripts/restore.sh --archive ~/.local/share/woow-backups/emqx/backup-<ts>/emqx-export-<...>.tar.gz --confirm-restore emqx
scripts/restore.sh --archive ~/.local/share/woow-backups/emqx/backup-<ts>/woow_emqx_data-<ts>.tar --confirm-restore emqx
```

Backups go to `~/.local/share/woow-backups/emqx/`: files are 0600, directories 0700, with a
`SHA256SUMS` file. The `secrets/` directory contains the node cookie and credentials; protect it as
you would the broker data. A logical export is imported into the running broker. A cold volume
restore first saves the current data and secrets, then restores the saved data and matching secrets.
Old archives without `secrets/` cannot recover a lost node cookie or first-boot credentials.

See [HA and PaaS alignment evidence](docs/ha-paas-parity-2026-11-11.md) for source versions,
feature mapping, live checks and differences.

## Uninstall

```bash
scripts/uninstall.sh                 # remove the units; keep volumes, network, secrets, settings and backups
scripts/uninstall.sh --purge         # also delete volumes, network, secrets and ~/.config/emqx (asks you to type "emqx")
```

`--purge` is the only command that deletes data, and it takes a final backup of the data volume and
the env file first. Images and backups are never deleted.

`uninstall.sh` stops the MQTT listeners first only when its unit stop stops this package's broker:
the units were installed by this package, `emqx.service` is active and runs the `woow-emqx`
container. Another container named `woow-emqx`, for example a compose-era broker on a host without
these units, keeps its listeners. When this package's broker still runs after the unit stop, it gets
its listeners back, and `--purge` stops before it deletes anything.

## Migrating an existing compose deployment

`scripts/migrate-legacy.sh` does this end to end, with a rollback. The Quadlet units already carry
the compose-era names (container `woow-emqx`, volumes `woow_emqx_data` and `woow_emqx_log`, network
`woow_emqx_network`, node name `emqx@127.0.0.1`), so **both volumes are adopted exactly where they
are — nothing is copied** and the cutover is about a minute.

```bash
scripts/migrate-legacy.sh --dry-run        # every check, plus which rollback shape this host needs
scripts/migrate-legacy.sh --prepare-only   # hot backup and the rollback copy; no downtime
scripts/migrate-legacy.sh --yes            # the cutover
scripts/migrate-legacy.sh --status         # what it recorded
```

What it refuses rather than guesses: a missing or already-Quadlet-managed container, a stopped one,
a data volume mounted somewhere other than `/opt/emqx/data`, a second running container writing to
either volume, a **node name** other than `emqx@127.0.0.1` (mnesia lives under the node name inside
the data volume, so the wrong one would start the broker on an empty database), an image that is not
the digest this checkout pins, a missing network, ports published on more than one address, a port
held by something that is not the legacy broker, and units already installed.

It then takes a hot export of both volumes plus `podman inspect`, the legacy `.env` and the compose
files (mode 0600 — the inspect carries the dashboard password), stops the broker, takes a cold
export, retires the container, installs, and **proves the adoption**: each volume's mountpoint,
`CreatedAt` and inode are compared with the values read before the cutover. A `.volume` that had
lost `VolumeName=` would have produced a brand new `systemd-emqx-data` here, and that comparison is
what catches it. The measured downtime is printed and recorded in the state file.

Two things change on purpose, and the script says so:

* **The dashboard password does not.** EMQX seeds `EMQX_DASHBOARD__DEFAULT_PASSWORD` only into an
  *empty* data volume, so the generated `woow-emqx-dashboard-password` secret is inert on an adopted
  one and the old password still works. It does that for you unless you pass `--keep-dashboard-password`; you can also run
  `podman exec woow-emqx emqx ctl admins passwd admin <new>` later.
* **`config/base.hocon` declares a built-in-database authenticator.** A compose broker whose
  authentication chain was empty accepted anonymous clients (`EMQX_ALLOW_ANONYMOUS` does nothing in
  EMQX 5); after the migration those clients are rejected. The script reports the connection count
  before the cutover and warns when it is not zero. A Dashboard-created authenticator already in the
  volume's `cluster.hocon` outranks `base.hocon` and is kept.

### Rollback shape: why this stack is the one that has to be captured

Keeping a rollback by renaming the legacy container and leaving it stopped only works while nothing
starts it again. The user unit `podman-restart.service` runs
`podman start --all --filter restart-policy=always` at boot, and **`woow-emqx` is the one container
in the WOOWTECH fleet whose restart policy is exactly `always`** (the compose overlay
`docker-compose.autostart.yml` sets it, because nothing else brought the broker back after a
reboot). On a host where that unit is enabled, a renamed-and-stopped `woow-emqx` would revive at the
next boot and fight the Quadlet container for its name, its five ports and both volumes — and podman
4.9.3 cannot clear a restart policy afterwards (`podman update` is cgroup-only).

So `ql_rollback_strategy` asks the host two questions — is `podman-restart.service` enabled for this
user, and is any legacy container's policy exactly `always` — and answers:

| answer | what the cutover does | what `--rollback` does |
|---|---|---|
| `rename` | `podman rename woow-emqx woow-emqx-legacy-<suffix>`, left stopped | renames it back and starts it |
| `capture` | `ql_capture_container` into the backup directory, then a plain `podman rm` (never `rm -v`: that would delete the anonymous volumes the capture expects to find again) | `ql_recreate_container` rebuilds it **with restart-policy `always` re-added**, then starts it |

The capture is taken in the prepare phase, before any downtime, so a container the library cannot
replay is discovered while the broker is still serving. EMQX writes into its two volumes and not
into its own container — the live container measures ~11 KB of writable layer — so the capture does
not need `--commit`; the script measures it and says so.

### Rollback

```bash
scripts/migrate-legacy.sh --rollback
```

It stops and removes the Quadlet units (**both volumes, the network and the secrets are kept**),
brings the legacy container back in whichever shape the cutover used, starts it and waits for the
dashboard. No data restore is involved: the volumes were adopted in place and never rewritten. The
cold exports in the backup directory are only for the case where the data itself is damaged — put
one back with `podman volume import woow_emqx_data <file>.tar` into a stopped stack.

### After the soak

Once the Quadlet stack has run long enough: remove `woow-emqx-legacy-<suffix>` (rename path) or the
`legacy-container/` directory in the backup and the image `localhost/woow-emqx-legacy-*` if a commit
was taken (capture path), and archive the backup directory. Keep the compose checkout until then.

## Files

```
quadlet/                 Quadlet units with @@VAR@@ tokens; quadlet/render-vars lists the allowed variables
quadlet/optional/        the ngrok tunnel unit
config/emqx.env.example  template for ~/.config/emqx/emqx.env
config/base.hocon        authenticator defaults, installed to ~/.config/emqx/base.hocon
config/listener-gate.sh  emqx.service's ExecStartPost=: opens the MQTT listeners once authentication is ready
scripts/                 install, upgrade, uninstall, backup, restore, ngrok-url, migrate-legacy
scripts/legacy-common.sh the rename-vs-capture rollback helpers and the volume adoption proof
scripts/render-args.sh   values computed from the env file (shared by install.sh and tests/dryrun.sh)
scripts/lib/             vendored quadlet-lib (do not edit; CI checks its hash) and the settings engine woow_app_settings.py
scripts/settings.py      entry point of the Cockpit settings page (runs scripts/lib/woow_app_settings.py); fields in config/settings.json
tests/dryrun.sh          render + Quadlet 4.9.3 dry-run + systemd-analyze verify (CI and local)
tests/smoke.sh           post-install checks on a host
tests/smoke-a8.sh        A8's journal window (the current broker run, --since), against stand-ins (CI)
tests/stop-listeners.sh  the listener stop before the broker stops: the unit line and app_stop_listeners (CI)
tests/listener-gate.sh   the start gate against a podman stand-in: retries, bounds, failures (CI)
tests/listener-gate-erlang.sh  the start gate's Erlang call on an Erlang VM with stand-in EMQX modules (CI)
tests/stop-path-e2e.sh   the stop path under MQTT load, really run on throwaway GitHub runners (stop-path-e2e.yml)
tests/lint-repo.sh       credential scan, compose removal, README and EMQX invariants (CI)
tests/rollback-model.sh  the rollback model and the adoption proof, against tests/shims (CI)
tests/shims/             podman and systemctl doubles; no container is ever created
tests/test_app_settings.py  the settings page contract: manifest, engine pin, get/apply and install.sh's helpers (shims, CI)
docs/migration-rehearsal.md   output of the end-to-end rehearsal of the migration
```

Development checks, all static, no containers: `bash tests/dryrun.sh`,
`shellcheck -x scripts/*.sh tests/*.sh`, `tests/lint-repo.sh`, `tests/rollback-model.sh`,
`python3 -m unittest discover -s tests -p 'test_*.py'`.

## Troubleshooting

| Symptom | Check |
|---|---|
| `install.sh` says a container exists and is not managed | Stop whatever runs it (compose, a hand-written unit), then use the printed `podman rename`, or remove it (see migration). |
| `emqx.service` fails right after install | `journalctl --user -u emqx.service -n 100` and `podman logs woow-emqx`. A port in use shows up here: check `ss -tlnp`. |
| After a reboot `emqx.service` keeps failing, and its log says `has dependent containers which must be removed before it` (exit 125) | A stop that never finished left `woow-emqx-entrance` or `woow-emqx-ngrok` behind. Current units remove them before the broker starts; on an older install run `scripts/upgrade.sh` once. On Ubuntu the user manager gets only 5 s to stop at shutdown (`/usr/lib/systemd/system/user@.service.d/timeout.conf`), while EMQX takes up to 30 s to flush its database: a drop-in with `TimeoutStopSec=180` in `/etc/systemd/system/user@<uid>.service.d/` gives it time. The listener stop that runs first takes a few seconds (at most 25 s) and fits in the same budget. |
| `upgrade.sh` rolls back with `FAIL A8 the MQTT password appears in ...` | EMQX 5.8.9 wrote a client's password to the journal because the client logged in while the broker stopped. Units without the listener stop let this happen at every restart. `scripts/upgrade.sh` to this version installs the listener stop; password lines of earlier broker runs are then a WARN (they stay in the journal until it rotates: change the MQTT password if others can read the journal). A FAIL for the current run means the broker stopped without stopping its listeners first: `systemctl --user cat emqx.service` must show the `ExecStop=` line with `emqx_listeners:stop_listener`, and the broker must be stopped or restarted through `systemctl --user`, not with `podman stop` or `podman restart`. |
| Dashboard login fails on an adopted volume | The admin password lives in the data volume. The secret only matters on an empty volume. |
| MQTT clients get "not authorised" | Anonymous access is off. Use a user from the built-in database (Dashboard > Authentication). |
| Units are gone after logout or reboot | `loginctl show-user $USER -p Linger` must say `yes`. |
| `systemctl --user` fails over `su` or `sudo` | Log in as the user over ssh or the console, or `export XDG_RUNTIME_DIR=/run/user/$(id -u)`. |
