"""The settings page contract (protocol v2) of this package: config/settings.json, the vendored engine
scripts/lib/woow_app_settings.py and its stub scripts/settings.py (canonical copies: WOOWTECH/Woow_cockpit
app-settings/).

get, apply, action and doc run through scripts/settings.py the way the Cockpit helper runs them (python3 -I, as the
app's owner, HOME set), against a throw-away copy of the package: the installer and the maintenance scripts there are
fakes that only record how they were called, and systemctl, systemd-run and podman are PATH shims. Nothing here
touches the real systemd or Podman, and no container is created.

    python3 -m unittest discover -s tests -p 'test_app_settings.py' -v
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
# The engine release this package vendors: Woow_cockpit app-settings/VERSIONS. Upgrading the engine = copy
# woow_app_settings.py and settings-stub.py again and change these lines together.
ENGINE_VERSION = '2.0.8'
ENGINE_SHA256 = 'eedf65b0c7780d705c83f6e82c69f56951fe3caf6cc9ff4de63cdc309004e59f'
STUB_SHA256 = '5c7bd0a37490c10aa7caccb4b031130f44470ad69c2fc964aa977aef7e020ee7'

MANIFEST = json.loads((REPO / 'config/settings.json').read_text(encoding='utf-8'))
_SPEC = importlib.util.spec_from_file_location('woow_app_settings_vendored', REPO / 'scripts/lib/woow_app_settings.py')
engine = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(engine)

# One fake for systemctl, systemd-run, podman and git (symlinked under each name). State: $SHIM_STATE (JSON); every
# call is appended to $SHIM_LOG. systemd-run runs the unit's command at once, as the transient unit would.
SHIM = r'''
import json, os, subprocess, sys
tool, args = os.path.basename(sys.argv[0]), sys.argv[1:]
with open(os.environ['SHIM_STATE'], encoding='utf-8') as handle:
    state = json.load(handle)

def record(**extra):
    with open(os.environ['SHIM_LOG'], 'a', encoding='utf-8') as handle:
        handle.write(json.dumps({'tool': tool, 'argv': args, **extra}) + '\n')

def save():
    with open(os.environ['SHIM_STATE'], 'w', encoding='utf-8') as handle:
        json.dump(state, handle)

if tool == 'systemctl':
    words = [word for word in args if word != '--user']
    record()
    if words[0] == 'is-active':
        sys.exit(0 if words[-1] in state.get('active', []) else 3)
    if words[0] == 'show':
        if '--property=LoadState' in words and '--property=ActiveState' in words:
            if state.get('show_exit'):
                sys.exit(state['show_exit'])
            unit = words[1]
            active = unit in state.get('active', [])
            print('LoadState=' + ('loaded' if active else 'not-found'))
            print('ActiveState=' + ('active' if active else 'inactive'))
            sys.exit(0)
        prop = next(word.split('=', 1)[1] for word in words if word.startswith('--property='))
        unit = words[-1]
        if prop == 'LoadState':
            print('loaded' if unit in state.get('loaded', []) else 'not-found')
        else:
            print('inactive' if unit in state.get('inactive', []) else 'active')
        sys.exit(0)
    sys.exit(0)
if tool == 'systemd-run':
    record()
    with open(os.environ['SHIM_RUN_OUT'], 'a', encoding='utf-8') as out:
        subprocess.run(args[args.index('--') + 1:], stdin=subprocess.DEVNULL, stdout=out, stderr=out)
    sys.exit(0)
if tool == 'podman':
    secrets = state.setdefault('secrets', {})  # name -> labels
    if args[:2] == ['secret', 'create']:
        record(stdin=sys.stdin.read())
        # podman 4.9.3 (Ubuntu 24.04): --replace of a missing secret and a plain create of an existing one both fail
        if ('--replace' in args) != (args[-2] in secrets):
            print('Error: deleting secret : : no secret data with ID' if '--replace' in args
                  else f'Error: {args[-2]}: secret name in use', file=sys.stderr)
            sys.exit(125)
        secrets[args[-2]] = dict(args[i + 1].split('=', 1) for i, word in enumerate(args) if word == '--label')
        save()
        sys.exit(0)
    record()
    if args[:2] == ['secret', 'inspect']:
        if args[-1] not in secrets:
            print('Error: no secret with name or id: no such secret', file=sys.stderr)
            sys.exit(125)
        print(json.dumps([{'ID': 'f00d', 'Spec': {'Name': args[-1], 'Labels': secrets[args[-1]]}}]))
        sys.exit(0)
    sys.exit(0)
record()
if tool == 'git' and 'describe' in args:
    print('v0.0.0-1-gabcdef0')
    sys.exit(0)
sys.exit(1)
'''

FAKE_SCRIPT = '''#!/bin/bash
# A stand-in for {path}: records its arguments, working directory and WOOW_SETTINGS_CHANGES.
printf '%s|%s|%s\\n' "$*" "$PWD" "${{WOOW_SETTINGS_CHANGES-}}" >>"$HOME/fake-calls"
printf '{{"tool": "{path}", "argv": []}}\\n' >>"$SHIM_LOG"
exit 0
'''


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Package:
    """A copy of this package (stub, vendored engine, manifest, documents, version sources; fake scripts) and the
    owner's home after a first install (the env file made from the example, the quadlet-lib install manifest)."""

    def __init__(self, root, env_text=None):
        self.root = Path(root)
        self.pkg, self.home, self.bin = self.root / 'pkg', self.root / 'home', self.root / 'bin'
        keep = ['scripts/settings.py', 'scripts/lib/woow_app_settings.py', 'config/settings.json']
        keep += [MANIFEST['docs'][name] for name in ('guide', 'changelog') if name in MANIFEST.get('docs', {})]
        keep += [value for source in MANIFEST.get('version', []) for kind, value in source.items() if kind != 'git']
        for rel in keep:
            (self.pkg / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / rel, self.pkg / rel)
        scripts = [MANIFEST['install']['argv'][0]] if 'install' in MANIFEST else []
        scripts += [action['argv'][0] for action in MANIFEST.get('actions', [])]
        for rel in scripts:
            (self.pkg / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.pkg / rel).write_text(FAKE_SCRIPT.format(path=rel), encoding='utf-8')
            os.chmod(self.pkg / rel, 0o755)
        self.env_file = self.home / MANIFEST['env_file']
        self.env_file.parent.mkdir(parents=True, mode=0o700)
        self.env_file.write_text(ENV_EXAMPLE.read_text(encoding='utf-8') if env_text is None else env_text,
                                 encoding='utf-8')
        os.chmod(self.env_file, 0o600)
        quadlet = self.home / '.local/state/woow-quadlet' / MANIFEST.get('quadlet_app', MANIFEST['app'])
        quadlet.mkdir(parents=True)
        (quadlet / 'manifest').write_text('0000  /home/owner/.config/containers/systemd/x.container\n')
        self.state = self.home / '.local/state' / MANIFEST['app']
        self.bin.mkdir()
        shim = self.bin / 'shim.py'
        shim.write_text(f'#!{sys.executable} -I\n' + SHIM, encoding='utf-8')
        os.chmod(shim, 0o755)
        for tool in ('systemctl', 'systemd-run', 'podman', 'git'):
            os.symlink(shim, self.bin / tool)
        self.shim_state, self.shim_log = self.root / 'shim.json', self.root / 'shim.log'
        self.set_shim(loaded=list(MANIFEST.get('units', [])))
        self.env = {'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin:/bin', 'LANG': 'C.UTF-8',
                    'SHIM_STATE': str(self.shim_state), 'SHIM_LOG': str(self.shim_log),
                    'SHIM_RUN_OUT': str(self.root / 'run.out')}

    def set_shim(self, **state):
        self.shim_state.write_text(json.dumps(state), encoding='utf-8')

    def calls(self, tool=None):
        if not self.shim_log.exists():
            return []
        entries = [json.loads(line) for line in self.shim_log.read_text(encoding='utf-8').splitlines()]
        return [entry for entry in entries if tool is None or entry['tool'] == tool]

    def restarts(self):
        return [c['argv'] for c in self.calls('systemctl') if {'restart', 'try-restart', 'start'} & set(c['argv'])]

    def script_calls(self):
        path = self.home / 'fake-calls'
        return path.read_text(encoding='utf-8').splitlines() if path.exists() else []

    def run(self, *argv, stdin=None):
        result = subprocess.run([sys.executable, '-I', str(self.pkg / 'scripts/settings.py'), *argv],
                                input=None if stdin is None else json.dumps(stdin),
                                stdin=subprocess.DEVNULL if stdin is None else None, capture_output=True, text=True,
                                env=self.env, timeout=60, cwd=str(self.root))
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        assert len(lines) == 1, f'expected one JSON line, got {result.stdout!r} {result.stderr!r}'
        data = json.loads(lines[0])
        assert result.returncode == (0 if data['ok'] else 1), (result.returncode, data)
        return data

    def apply(self, request):
        return self.run('apply', stdin=request)

    def env_value(self, key):
        """The value podman --env-file and quadlet-lib read: the last KEY= line."""
        value = None
        for line in self.env_file.read_text(encoding='utf-8').splitlines():
            if line.startswith(key + '='):
                value = line[len(key) + 1:]
        return value

    def status(self):
        return json.loads((self.state / 'settings-apply.json').read_text(encoding='utf-8'))


class PackageCase(unittest.TestCase):
    env_text = None

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.p = Package(self.temp.name, self.env_text)


def fields():
    return {field['key']: field for field in MANIFEST['fields']}


def validated():
    return engine.validate_manifest(json.loads(json.dumps(MANIFEST)))


def unit_source(unit):
    """The file of this repo that becomes `unit` (a Quadlet .container, or a plain unit under systemd/)."""
    name = unit[:-len('.service')]
    found = [p for p in REPO.glob('quadlet/**/*.container') if p.stem == name]
    found += [p for p in REPO.glob('systemd/**/*.service') if p.name == unit]
    return found[0] if len(found) == 1 else None


class Contract(PackageCase):
    """The same checks in every package that adopts the engine."""

    def test_engine_and_stub_are_the_pinned_canonical_copies(self):
        self.assertEqual(sha256(REPO / 'scripts/lib/woow_app_settings.py'), ENGINE_SHA256)
        self.assertEqual(engine.ENGINE_VERSION, ENGINE_VERSION)
        self.assertEqual(sha256(REPO / 'scripts/settings.py'), STUB_SHA256)
        self.assertTrue(os.access(REPO / 'scripts/settings.py', os.X_OK))

    def test_manifest_passes_the_engine_and_names_this_repo(self):
        manifest = validated()
        self.assertEqual(manifest['app'], APP)
        self.assertEqual(manifest['env_file'], f'.config/{CONFIG_DIR}/{ENV_EXAMPLE.name[:-len(".example")]}')
        for unit in manifest['units']:
            self.assertIsNotNone(unit_source(unit), f'{unit}: no quadlet/*.container or systemd/*.service for it')
        for name in ('guide', 'changelog'):
            self.assertTrue((REPO / manifest['docs'][name]).is_file(), name)
        self.assertEqual(manifest['docs']['homepage'], f'https://github.com/WOOWTECH/{REPO_NAME}')
        if manifest['install']:
            self.assertTrue((REPO / manifest['install']['argv'][0]).is_file())
        for action in manifest['actions']:
            self.assertTrue((REPO / action['argv'][0]).is_file(), action['id'])
            self.assertTrue(os.access(REPO / action['argv'][0], os.X_OK), action['id'])
        # Every field is exercised by the apply test below.
        self.assertEqual(sorted(SAMPLES), sorted(fields()))

    def test_runtime_fields_restart_only_units_that_read_their_value(self):
        for field in validated()['fields']:
            if field['apply'] != 'runtime':
                continue
            for unit in field['restart']:
                text = unit_source(unit).read_text(encoding='utf-8')
                with self.subTest(field=field['key'], unit=unit):
                    if field['storage']['kind'] == 'podman_secret':
                        self.assertRegex(text, rf'(?m)^Secret={re.escape(field["storage"]["name"])},')
                    else:
                        self.assertIn(f'\nEnvironmentFile=%h/{field["storage"]["file"]}\n', text)

    def test_get_on_a_fresh_install(self):
        data = self.p.run('get')
        self.assertEqual((data['ok'], data['schema'], data['engine'], data['app'], data['installed']),
                         (True, 2, ENGINE_VERSION, APP, True))
        self.assertNotIn('problems', data)  # the example env file holds only values the page accepts
        self.assertRegex(data['package_version'], r'^[0-9A-Za-z][0-9A-Za-z.+_~:-]*$')
        self.assertEqual(sorted(data['docs']), ['changelog', 'guide', 'homepage'])
        self.assertEqual([f['key'] for f in data['fields']], [f['key'] for f in MANIFEST['fields']])
        for field in validated()['fields']:
            value = data['values'][field['key']]
            if field['type'] == 'password':
                self.assertEqual(value, {'set': False}, field['key'])
            elif field['type'] != 'env_list':
                raw = engine.EnvFile.load(self.p.env_file, 'env').get(field['env'][0])
                self.assertEqual(value, engine.decode(field, raw)[0], field['key'])
        self.assertEqual(data['apply'], {'state': 'idle'})
        self.assertEqual(self.p.calls('systemd-run'), [])

    def test_documents(self):
        for name in ('guide', 'changelog'):
            data = self.p.run('doc', name)
            self.assertEqual((data['doc'], data['path'], data['truncated']), (name, MANIFEST['docs'][name], False))
            self.assertTrue(data['markdown'].strip())

    def test_each_field_applies_the_way_it_declares(self):
        for key, value in SAMPLES.items():
            with self.subTest(key):
                p = Package(tempfile.mkdtemp(dir=self.temp.name), self.env_text)
                field = next(f for f in validated()['fields'] if f['key'] == key)
                request = {'set': {key: value}}
                if 'confirm_change' in field:
                    self.assertEqual(p.apply(request)['code'], 'confirm-required')
                    request['confirm'] = [key]
                data = p.apply(request)
                self.assertTrue(data['ok'], data)
                self.assertEqual((data['changes'], data['started']), ([key], True))
                self.assertEqual(data['install'], field['apply'] == 'install')
                self.assertEqual(data['restart'], [u for u in MANIFEST['units'] if u in field['restart']])
                run = p.calls('systemd-run')[0]['argv']
                self.assertEqual(run[:4], ['--user', '--quiet', '--collect', f'--unit={APP}-settings-apply.service'])
                self.assertEqual(run[-3:], ['-I', str((p.pkg / 'scripts/lib/woow_app_settings.py').resolve()), 'run'])
                if field['apply'] == 'install':
                    self.assertEqual(p.script_calls(), [f'|{p.pkg.resolve()}|{key}'])
                else:
                    self.assertEqual(p.script_calls(), [])
                self.assertEqual(p.restarts(), [['--user', 'try-restart', *data['restart']]] if data['restart'] else [])
                if field['storage']['kind'] == 'podman_secret':
                    create = [c for c in p.calls('podman') if c['argv'][:2] == ['secret', 'create']]
                    # no secret yet: engine 2.0.7 leaves out --replace, which podman 4.9.3 refuses for a missing one
                    self.assertEqual([(c['argv'], c['stdin']) for c in create],
                                     [(['secret', 'create', '--label', f'io.woowtech.app={APP}',
                                        field['storage']['name'], '-'], value)])
                    self.assertEqual(p.run('get')['values'][key], {'set': True})
                    for path in p.state.iterdir():
                        self.assertNotIn(value.encode(), path.read_bytes(), path.name)
                elif field['type'] == 'env_list':
                    text = p.env_file.read_text(encoding='utf-8')
                    block = text[text.index(f'# BEGIN woow-app-settings {key}\n'):]
                    for entry in value:
                        self.assertIn(f'\n{entry["name"]}={entry["value"]}\n', block)
                else:
                    text = engine.encode(field, engine.normalize(field, value, reserved=frozenset(),
                                                                 outside=frozenset()))
                    for env in field['env']:
                        self.assertEqual(p.env_value(env), text, env)
                self.assertEqual(stat.S_IMODE(p.env_file.stat().st_mode), 0o600)
                self.assertEqual(p.status()['state'], 'succeeded')
                self.assertEqual(p.run('get')['values'][key], {'set': True} if field['type'] == 'password' else
                                 (value if field['type'] != 'number' else int(value)))


# ======================================================================================================== the package
# Everything above this line is the same in every package; below are this package's names and checks.
ENV_EXAMPLE = REPO / 'config/emqx.env.example'
APP, CONFIG_DIR, REPO_NAME = 'emqx', 'emqx', 'Woow_podman_emqx'
NGROK_SECRET = 'woow-emqx-ngrok-authtoken'
# A made-up value of the ngrok authtoken's shape (letters, digits, '_'); real ones come from the ngrok dashboard.
FAKE_AUTHTOKEN = '2example_ngrok_authtoken_000000000000000'
SAMPLES = {
    'ngrok_enabled': True,
    'ngrok_authtoken': FAKE_AUTHTOKEN,
    'ngrok_remote_addr': '1.tcp.ngrok.io:12345',
    'log_level': 'info',
    'env_vars': [{'name': 'EMQX_MQTT__MAX_PACKET_SIZE', 'value': '2MB'}],
    'bind': 'all',
    'port_mqtt': 21883,
    'port_mqtts': 28883,
    'port_ws': 28083,
    'port_wss': 28084,
    'port_dashboard': 28183,
}

# podman for the shell helpers below: secrets with their labels, the two --format templates scripts/common.sh asks for,
# --showsecret, and an ID and update time that change on every create --replace, as in containers/common.
PODMAN = r'''
import json, os, sys
args = sys.argv[1:]
path = os.environ['PODMAN_STATE']
state = json.load(open(path, encoding='utf-8')) if os.path.exists(path) else {'secrets': {}, 'serial': 0}
with open(os.environ['PODMAN_LOG'], 'a', encoding='utf-8') as log:
    log.write(json.dumps(args) + '\n')
if args[:2] == ['secret', 'exists']:
    sys.exit(0 if args[2] in state['secrets'] else 1)
if args[:2] == ['secret', 'create']:
    name = args[-2]
    if name in state['secrets'] and '--replace' not in args:
        sys.exit(125)
    state['serial'] += 1
    labels = dict(args[i + 1].split('=', 1) for i, word in enumerate(args) if word == '--label')
    state['secrets'][name] = {'data': sys.stdin.read(), 'labels': labels, 'id': 'id%d' % state['serial'],
                              'updated': '2026-12-09 10:00:%02d +0800 CST' % state['serial']}
    json.dump(state, open(path, 'w', encoding='utf-8'))
    sys.exit(0)
if args[:2] == ['secret', 'inspect']:
    secret = state['secrets'].get(args[-1])
    if secret is None:
        print('Error: no secret with name or id: no such secret', file=sys.stderr)
        sys.exit(125)
    template = args[args.index('--format') + 1] if '--format' in args else ''
    if template == '{{.SecretData}}' and '--showsecret' in args:
        print(secret['data'])
    elif template == '{{index .Spec.Labels "io.woowtech.placeholder"}}':
        print(secret['labels'].get('io.woowtech.placeholder', ''))
    elif template == '{{.ID}} {{.UpdatedAt}}':
        print(secret['id'], secret['updated'])
    else:
        sys.exit(2)
    sys.exit(0)
sys.exit(3)
'''


class Shell:
    """scripts/common.sh and scripts/render-args.sh sourced by bash the way scripts/install.sh sources them, with the
    podman above; HOME is a throw-away home."""

    def __init__(self, root, home=None):
        self.root = Path(root)
        self.home = Path(home) if home else self.root / 'home'
        self.home.mkdir(parents=True, exist_ok=True)
        self.bin = self.root / 'shell-bin'
        self.bin.mkdir()
        (self.bin / 'podman').write_text(f'#!{sys.executable} -I\n' + PODMAN, encoding='utf-8')
        os.chmod(self.bin / 'podman', 0o755)
        self.state, self.log = self.root / 'podman.json', self.root / 'podman.log'

    def run(self, body, *, env=None):
        script = self.root / 'drive.sh'
        script.write_text('set -euo pipefail\nREPO=$1\n. "$REPO/scripts/lib/quadlet-lib.sh"\n. "$REPO/scripts/common.sh"\n'
                          '. "$REPO/scripts/render-args.sh"\n' + body + '\n', encoding='utf-8')
        result = subprocess.run(['bash', str(script), str(REPO)], capture_output=True, text=True, timeout=60,
                                env={'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin:/bin', 'LANG': 'C.UTF-8',
                                     'PODMAN_STATE': str(self.state), 'PODMAN_LOG': str(self.log), **(env or {})})
        return result

    def ok(self, body, **kw):
        result = self.run(body, **kw)
        assert result.returncode == 0, result.stderr
        return result.stdout

    def secrets(self):
        return json.loads(self.state.read_text(encoding='utf-8'))['secrets'] if self.state.exists() else {}

    def creates(self):
        if not self.log.exists():
            return []
        return [args for args in map(json.loads, self.log.read_text(encoding='utf-8').splitlines())
                if args[:2] == ['secret', 'create']]

    def engine_stores(self, name, value):
        """What the settings engine does with a password: create --replace, the value on stdin, no placeholder label."""
        subprocess.run([str(self.bin / 'podman'), 'secret', 'create', '--replace', '--label', f'io.woowtech.app={APP}',
                        name, '-'], input=value, text=True, check=True,
                       env={'PODMAN_STATE': str(self.state), 'PODMAN_LOG': str(self.log)})


def unit_environment_keys():
    """The variables quadlet/emqx.container sets itself (Environment=, Secret= targets): they beat the env file."""
    text = (REPO / 'quadlet/emqx.container').read_text(encoding='utf-8')
    keys = set(re.findall(r'(?m)^Environment="?([A-Za-z_][A-Za-z0-9_]*)=', text))
    return keys | set(re.findall(r'(?m)^Secret=[^,\n]+,type=env,target=([A-Za-z_][A-Za-z0-9_]*)', text))


# EMQX reads every EMQX_ variable as a HOCON config path (HOCON_ENV_OVERRIDE_PREFIX of the image's bin/emqx).
HOCON_PREFIX = 'EMQX_'
# Names the image's start scripts (bin/emqx and the entrypoint of EMQX 5.8.9) read for the node name, the Erlang cookie
# and the boot settings, which the unit sets itself: custom variables refuse them as exact names.
LAUNCHER_ALIASES = ('EMQX_NODE_NAME', 'EMQX_NODE_COOKIE', 'EMQX_NAME', 'EMQX_HOST', 'EMQX_BOOT_CONFIGS')
# Variables the image's bin/emqx (EMQX 5.8.9), erlexec and escript read for the Erlang VM (its command line, emulator,
# root, code and boot files, working directory) and the start script's own switches. None of them is an EMQX setting:
# custom variables refuse them (ERL_* and ESCRIPT_* as patterns, the others as exact names).
ERLANG_RUNTIME_NAMES = ('ERL_FLAGS', 'ERL_AFLAGS', 'ERL_ZFLAGS', 'ERL_OTP26_FLAGS', 'ERL_LIBS', 'ERL_EPMD_PORT',
                        'ERL_CRASH_DUMP', 'ERL_INETRC', 'EPMD_ARGS', 'ESCRIPT_EMULATOR', 'ESCRIPT_NAME', 'ROOTDIR',
                        'RELDIR', 'BINDIR', 'EMU', 'PROGNAME', 'CODE_LOADING_MODE', 'DEBUG', 'IS_ELIXIR',
                        'EMQX_CONSOLE_FLAVOR', 'BASE_RUNNER_ROOT_DIR', 'EMQX_SSL_DIST_OPTFILE')
# Names under each EMQX_ deny pattern with a wildcard (whose paths and parents are protected) ...
SUBTREE_MEMBERS = ('EMQX_NODE__DATA_DIR', 'EMQX_NODE__ROLE', 'EMQX_DASHBOARD__LISTENERS__HTTPS__BIND',
                   'EMQX_LISTENERS__TCP__NGROK__MAX_CONNECTIONS', 'EMQX_LISTENERS__WS__ENTRANCE__MAX_CONNECTIONS',
                   'EMQX_LISTENERS__WS__DEFAULT__WEBSOCKET__PROXY_ADDRESS_HEADER', 'EMQX_AUTHENTICATION',
                   'EMQX_AUTHENTICATION__1__ENABLE', 'EMQX_AUTHORIZATION__NO_MATCH', 'EMQX_AUTHORIZATION__SOURCES')
# ... and names matching the other wildcard patterns (credential words, WOOW_*, NGROK_*, ERL_*, ESCRIPT_*).
WORD_MEMBERS = ('NGROK_AUTHTOKEN', 'NGROK_REGION', 'WOOW_ANYTHING', 'EMQX_BRIDGE_PASSWORD', 'EMQX_X_PASSWD',
                'EMQX_X_SECRET', 'EMQX_API_TOKEN', 'EMQX_API_KEY', 'EMQX_LICENSE__KEY', 'ERL_FLAGS', 'ESCRIPT_EMULATOR')


def spellings(name):
    """`name` as typed, then six other spellings of the same setting: lower case, mixed case, every "__" doubled, an
    empty part right after the EMQX_ prefix (or a leading "__" without it), a trailing "__", and all of them at once.
    EMQX reads an EMQX_ name after the prefix in any case, split at "__" with the empty parts dropped."""
    if name.startswith(HOCON_PREFIX):
        rest = name[len(HOCON_PREFIX):]
        gap, every = HOCON_PREFIX + '__' + rest, HOCON_PREFIX.lower() + '__' + rest.lower().replace('__', '____') + '__'
    else:
        gap, every = '__' + name, '__' + name.lower().replace('__', '____') + '__'
    mixed = ''.join(char.lower() if index % 2 else char for index, char in enumerate(name))
    return [name, name.lower(), mixed, name.replace('__', '____'), gap, name + '__', every]


def parents(name):
    """The HOCON parents of an EMQX_ name: EMQX_A__B__C -> EMQX_A, EMQX_A__B."""
    parts = name.split('__')
    return {'__'.join(parts[:size]) for size in range(1, len(parts))}


def protected_names():
    """(names, parents): every name the package protects from custom variables (the unit's Environment= and Secret=
    targets, the page's own env keys, the keys outside the managed block of a fresh env file, the exact deny entries
    and members of the wildcard ones, the Erlang runtime variables), and the parent paths of the protected EMQX_
    ones."""
    manifest = validated()
    deny = next(f for f in manifest['fields'] if f['key'] == 'env_vars')['deny']
    exact = {pattern for pattern in deny if not set(pattern) & set('*?')}
    outside = engine.EnvFile.load(ENV_EXAMPLE, 'env').keys_outside_blocks()
    paths = unit_environment_keys() | {env for f in manifest['fields'] for env in f['env']}
    paths |= exact | set(SUBTREE_MEMBERS)
    # The path of each EMQX_ wildcard pattern before its first part with a wildcard: EMQX_NODE__* -> EMQX_NODE.
    roots = set()
    for pattern in deny:
        if pattern.startswith(HOCON_PREFIX) and set(pattern) & set('*?'):
            literal = []
            for part in pattern.split('__'):
                if set(part) & set('*?'):
                    break
                literal.append(part)
            if literal:
                roots.add('__'.join(literal))
    above = roots.union(*(parents(name) for name in paths | roots if name.startswith(HOCON_PREFIX)))
    return paths | set(outside) | set(WORD_MEMBERS) | set(LAUNCHER_ALIASES) | set(ERLANG_RUNTIME_NAMES), above


class Emqx(PackageCase):
    def test_runtime_keys_reach_the_broker_through_the_env_file_and_install_keys_are_installer_knobs(self):
        self.assertEqual(MANIFEST['units'], ['emqx.service'])
        example = ENV_EXAMPLE.read_text(encoding='utf-8')
        installer = (REPO / 'scripts/install.sh').read_text(encoding='utf-8') + \
            (REPO / 'scripts/render-args.sh').read_text(encoding='utf-8')
        for field in validated()['fields']:
            for env in field['env']:
                with self.subTest(field['key'], env=env):
                    self.assertRegex(example, rf'(?m)^{env}=')  # install.sh --set and ql_env_ensure know it
                    if field['apply'] == 'runtime':
                        self.assertTrue(env.startswith('EMQX_'))
                        self.assertNotIn(env, unit_environment_keys())  # --env would beat --env-file
                    else:
                        self.assertTrue(env.startswith('WOOW_EMQX_'))
                        name = env[len('WOOW_EMQX_PORT_'):] if env.startswith('WOOW_EMQX_PORT_') else None
                        self.assertTrue(env in installer or (name and re.search(rf'for name in [A-Z ]*\b{name}\b',
                                                                                  installer)), env)

    def test_custom_variables_refuse_what_the_unit_the_installer_and_the_dashboard_own(self):
        refused = unit_environment_keys() | {
            'EMQX_LISTENERS__TCP__NGROK__ENABLE_AUTHN', 'EMQX_LISTENERS__TCP__NGROK__BIND', 'EMQX_AUTHENTICATION',
            'EMQX_AUTHENTICATION__1__ENABLE', 'EMQX_AUTHORIZATION__NO_MATCH', 'EMQX_AUTHORIZATION__SOURCES',
            'EMQX_LOG__CONSOLE__LEVEL', 'EMQX_BRIDGE_PASSWORD', 'EMQX_X_PASSWD', 'EMQX_X_SECRET',
            'NGROK_AUTHTOKEN', 'EMQX_API_KEY', 'WOOW_EMQX_MQTT_USER', 'WOOW_EMQX_HA_DISCOVERY_USER', 'WOOW_ANYTHING',
            'PATH', 'HOME', 'LD_PRELOAD'}
        for key in sorted(refused):
            with self.subTest(key):
                data = self.p.apply({'set': {'env_vars': [{'name': key, 'value': 'x'}]}})
                self.assertEqual((data['ok'], data['code']), (False, 'env-reserved'), data)
        self.assertEqual(self.p.calls('systemd-run'), [])
        # Exactly the names scripts/install.sh refuses as credentials (app_is_credential_key) are denied.
        common = (REPO / 'scripts/common.sh').read_text(encoding='utf-8')
        suffixes = re.search(r'app_is_credential_key\(\) \{ \[\[ \$1 =~ \(([A-Z_|]+)\)\$ \]\]', common).group(1)
        deny = fields()['env_vars']['deny']
        for suffix in suffixes.split('|'):
            self.assertIn('*' + suffix, deny)
        # Ordinary EMQX settings pass.
        data = self.p.apply({'set': {'env_vars': [{'name': 'EMQX_MQTT__MAX_PACKET_SIZE', 'value': '2MB'},
                                                  {'name': 'EMQX_LISTENERS__SSL__DEFAULT__ENABLE', 'value': 'false'},
                                                  {'name': 'EMQX_MQTT__SERVER_KEEPALIVE', 'value': '120s'}]}})
        self.assertTrue(data['ok'], data)

    def test_custom_variables_refuse_the_exact_parents_of_what_they_refuse(self):
        # EMQX reads EMQX_A__B=<HOCON value> as the whole a.b object, so EMQX_LISTENERS__TCP__NGROK={...} would set
        # the tunnel listener without any EMQX_LISTENERS__TCP__NGROK__* name: every parent of a refused subtree (a
        # deny pattern, or a variable quadlet/emqx.container sets) is refused as an exact name too. Other spellings of
        # these names: test_custom_variables_refuse_every_spelling_of_a_protected_name_and_of_its_parents.
        deny = fields()['env_vars']['deny']
        sources = [p for p in deny if p.startswith('EMQX_') and '__' in p]
        sources += [k for k in unit_environment_keys() if k.startswith('EMQX_')]
        parents = set()
        for name in sources:
            parts = name.split('__')
            parents.update('__'.join(parts[:i]) for i in range(1, len(parts)))
        self.assertLessEqual({'EMQX_LISTENERS', 'EMQX_LISTENERS__TCP', 'EMQX_LISTENERS__TCP__NGROK',
                              'EMQX_NODE', 'EMQX_DASHBOARD'}, parents)
        for name in sorted(parents):
            with self.subTest(name):
                data = self.p.apply({'set': {'env_vars': [{'name': name, 'value': '{enable_authn = false}'}]}})
                self.assertEqual((data['ok'], data.get('code')), (False, 'env-reserved'), data)
        self.assertEqual(self.p.calls('systemd-run'), [])
        # Deeper names of listeners the package does not own still pass.
        data = self.p.apply({'set': {'env_vars': [
            {'name': 'EMQX_LISTENERS__TCP__DEFAULT__MAX_CONNECTIONS', 'value': '1024'},
            {'name': 'EMQX_LISTENERS__WS__DEFAULT__MAX_CONNECTIONS', 'value': '1024'},
            {'name': 'EMQX_LISTENERS__WS__DEFAULT__WEBSOCKET__MQTT_PATH', 'value': '/mqtt'}]}})
        self.assertTrue(data['ok'], data)

    def assert_nothing_written_or_restarted(self, env_before):
        self.assertEqual(self.p.env_file.read_bytes(), env_before[0])
        self.assertEqual((self.p.env_file.stat().st_ino, self.p.env_file.stat().st_mtime_ns), env_before[1:])
        self.assertEqual(self.p.calls('systemd-run'), [])
        self.assertEqual(self.p.restarts(), [])
        self.assertEqual(self.p.script_calls(), [])
        self.assertEqual([c for c in self.p.calls('podman') if c['argv'][:2] == ['secret', 'create']], [])
        for name in ('settings-apply.json', 'settings-request.json'):
            self.assertFalse((self.p.state / name).exists(), name)

    def env_snapshot(self):
        return self.p.env_file.read_bytes(), self.p.env_file.stat().st_ino, self.p.env_file.stat().st_mtime_ns

    def test_custom_variables_refuse_every_spelling_of_a_protected_name_and_of_its_parents(self):
        # The engine reads custom variables with the manifest's hocon_prefix the way EMQX does: a name with another
        # case or other "__" runs is the same setting, and so is a parent path (it can carry a whole HOCON object).
        field = fields()['env_vars']
        self.assertEqual(field['hocon_prefix'], HOCON_PREFIX)
        for f in validated()['fields']:
            if f['apply'] == 'runtime':
                self.assertTrue(all(env.startswith(HOCON_PREFIX) for env in f['env']), f['key'])
        deny = field['deny']
        for pattern in deny:  # the samples above cover every wildcard pattern of the deny list
            if set(pattern) & set('*?'):
                glob = ''.join('.*' if c == '*' else '.' if c == '?' else re.escape(c) for c in pattern)
                self.assertTrue([m for m in SUBTREE_MEMBERS + WORD_MEMBERS if re.fullmatch(glob, m)], pattern)
        names, above = protected_names()
        self.assertLessEqual({'EMQX_NODE__NAME', 'EMQX_NODE__COOKIE', 'EMQX_LOG__CONSOLE__LEVEL',
                              'EMQX_LISTENERS__TCP__NGROK__ENABLE_AUTHN', 'EMQX_DASHBOARD__DEFAULT_PASSWORD',
                              'WOOW_EMQX_BIND', *LAUNCHER_ALIASES}, names)
        self.assertLessEqual({'EMQX_NODE', 'EMQX_DASHBOARD', 'EMQX_DASHBOARD__LISTENERS', 'EMQX_LISTENERS',
                              'EMQX_LISTENERS__TCP', 'EMQX_LISTENERS__TCP__NGROK', 'EMQX_LISTENERS__WS',
                              'EMQX_LISTENERS__WS__ENTRANCE', 'EMQX_LISTENERS__WS__DEFAULT',
                              'EMQX_LISTENERS__WS__DEFAULT__WEBSOCKET', 'EMQX_LOG', 'EMQX_LOG__CONSOLE'}, above)
        # Every spelling of every one of them, through the engine with the keys apply passes it.
        manifest = validated()
        env_list = next(f for f in manifest['fields'] if f['key'] == 'env_vars')
        outside = engine.EnvFile.load(ENV_EXAMPLE, 'env').keys_outside_blocks()
        for name in sorted(names | above):
            for spelling in dict.fromkeys(spellings(name)):
                with self.subTest(name=name, spelling=spelling):
                    with self.assertRaises(engine.Refusal) as refused:
                        engine.normalize(env_list, [{'name': spelling, 'value': '{enable = false}'}],
                                         reserved=manifest['reserved'], outside=outside)
                    self.assertEqual((refused.exception.code, refused.exception.field), ('env-reserved', 'env_vars'))
        # Each one once more through scripts/settings.py apply, in one of its other spellings: refused, and the env
        # file, the units, the installer and the secrets are left as they were.
        before = self.env_snapshot()
        for index, name in enumerate(sorted(names | above)):
            spelling = spellings(name)[1 + index % 6]
            with self.subTest(apply=spelling):
                data = self.p.apply({'set': {'env_vars': [{'name': spelling, 'value': '{enable = false}'}]}})
                self.assertEqual((data['ok'], data.get('code'), data.get('field')), (False, 'env-reserved', 'env_vars'))
        self.assert_nothing_written_or_restarted(before)

    def test_custom_variables_refuse_the_start_script_names_of_node_settings(self):
        deny = fields()['env_vars']['deny']
        self.assertLessEqual(set(LAUNCHER_ALIASES), set(deny))  # listed as exact names, not refused by chance
        self.assertLessEqual({'EMQX_NODE__NAME', 'EMQX_NODE__COOKIE'}, unit_environment_keys())
        before = self.env_snapshot()
        for name in LAUNCHER_ALIASES:
            with self.subTest(name):
                data = self.p.apply({'set': {'env_vars': [{'name': name, 'value': 'emqx@example.invalid'}]}})
                self.assertEqual((data['ok'], data.get('code')), (False, 'env-reserved'), data)
                self.assertIn(name, data['error'])
        self.assert_nothing_written_or_restarted(before)

    def test_custom_variables_refuse_the_erlang_runtime_variables(self):
        # The deny list names them (ERL_* and ESCRIPT_* as patterns, the others as exact names), so the engine refuses
        # each one as typed, and apply writes nothing. Their other spellings:
        # test_custom_variables_refuse_every_spelling_of_a_protected_name_and_of_its_parents.
        deny = fields()['env_vars']['deny']
        self.assertLessEqual({'ERL_*', 'ESCRIPT_*'}, set(deny))
        self.assertLessEqual({name for name in ERLANG_RUNTIME_NAMES if not name.startswith(('ERL_', 'ESCRIPT_'))},
                             set(deny))
        manifest = validated()
        env_list = next(f for f in manifest['fields'] if f['key'] == 'env_vars')
        outside = engine.EnvFile.load(ENV_EXAMPLE, 'env').keys_outside_blocks()
        names = engine.EnvNames(env_list, manifest['reserved'], outside)
        before = self.env_snapshot()
        for name in ERLANG_RUNTIME_NAMES:
            with self.subTest(name):
                self.assertEqual(names.refusal(name), 'listed')
                data = self.p.apply({'set': {'env_vars': [{'name': name, 'value': 'x'}]}})
                self.assertEqual((data['ok'], data.get('code'), data.get('field')), (False, 'env-reserved', 'env_vars'),
                                 data)
                self.assertIn(name, data['error'])
        # Next to a name that may be set, the whole list is refused.
        data = self.p.apply({'set': {'env_vars': [{'name': 'EMQX_MQTT__MAX_PACKET_SIZE', 'value': '2MB'},
                                                  {'name': 'ERL_FLAGS', 'value': 'x'}]}})
        self.assertEqual((data['ok'], data.get('code'), data.get('field')), (False, 'env-reserved', 'env_vars'), data)
        self.assert_nothing_written_or_restarted(before)

    def test_names_next_to_the_refused_ones_still_apply(self):
        # The tests above check what is refused; this one checks where the refusals stop. Each name looks like a
        # refused one but is neither a setting the package owns nor an Erlang runtime variable: other words that start
        # with ERL, EPMD or DEBUG; Elixir's options (only the Elixir scripts read them, the image runs the Erlang
        # release); heart's command (heart starts only with -heart, which neither the image's vm.args nor foreground
        # mode passes); ordinary process variables; the log directory bin/emqx lets users choose; and a setting of a
        # default listener next to the refused PROXY_* ones. A broader deny pattern (ERL* for ERL_*, *DEBUG* for
        # DEBUG, ...) would refuse one of them.
        entries = [{'name': 'ERLANG_X', 'value': '1'},
                   {'name': 'EPMD_PORT', 'value': '4369'},
                   {'name': 'MY_DEBUG', 'value': '1'},
                   {'name': 'DEBUGGING', 'value': '1'},
                   {'name': 'ELIXIR_ERL_OPTIONS', 'value': '+fnu'},
                   {'name': 'HEART_COMMAND', 'value': 'true'},
                   {'name': 'TZ', 'value': 'Asia/Taipei'},
                   {'name': 'HTTPS_PROXY', 'value': 'http://proxy.example.invalid:3128'},
                   {'name': 'EMQX_LOG_DIR', 'value': '/opt/emqx/log'},
                   {'name': 'EMQX_LISTENERS__WS__DEFAULT__WEBSOCKET__MAX_FRAME_SIZE', 'value': '1048576'}]
        manifest = validated()
        env_list = next(f for f in manifest['fields'] if f['key'] == 'env_vars')
        outside = engine.EnvFile.load(ENV_EXAMPLE, 'env').keys_outside_blocks()
        names = engine.EnvNames(env_list, manifest['reserved'], outside)
        for entry in entries:
            with self.subTest(entry['name']):
                self.assertIsNone(names.refusal(entry['name']))
        data = self.p.apply({'set': {'env_vars': entries}})
        self.assertTrue(data['ok'], data)
        self.assertEqual((data['changes'], data['started'], data['restart']), (['env_vars'], True, ['emqx.service']))
        text = self.p.env_file.read_text(encoding='utf-8')
        begin, end = '# BEGIN woow-app-settings env_vars\n', '# END woow-app-settings env_vars\n'
        block = text[text.index(begin):text.index(end)]
        self.assertEqual([line for line in block.splitlines() if not line.startswith('#')],
                         [f'{e["name"]}={e["value"]}' for e in entries])
        for entry in entries:
            self.assertEqual(self.p.env_value(entry['name']), entry['value'], entry['name'])
        self.assertEqual(self.p.status()['state'], 'succeeded')
        self.assertEqual(self.p.run('get')['values']['env_vars'], entries)

    def test_settable_names_below_the_listeners_the_package_does_not_own_still_apply(self):
        entries = [{'name': 'EMQX_LISTENERS__TCP__DEFAULT__MAX_CONNECTIONS', 'value': '1024'},
                   {'name': 'EMQX_LISTENERS__TCP__DEFAULT__BIND', 'value': '1883'},
                   {'name': 'EMQX_LISTENERS__SSL__DEFAULT__BIND', 'value': '8883'},
                   {'name': 'EMQX_LISTENERS__WS__DEFAULT__BIND', 'value': '8083'},
                   {'name': 'EMQX_LISTENERS__WS__DEFAULT__MAX_CONNECTIONS', 'value': '1024'},
                   {'name': 'EMQX_LISTENERS__WS__DEFAULT__WEBSOCKET__MQTT_PATH', 'value': '/mqtt'},
                   {'name': 'EMQX_LISTENERS__WSS__DEFAULT__ENABLE', 'value': 'false'},
                   {'name': 'EMQX_LISTENERS__QUIC__DEFAULT__ENABLE', 'value': 'false'},
                   {'name': 'EMQX_MQTT__MAX_PACKET_SIZE', 'value': '2MB'},
                   {'name': 'EMQX_LOG__CONSOLE__FORMATTER', 'value': 'json'},
                   {'name': 'EMQX_LOG__FILE__ENABLE', 'value': 'false'},
                   {'name': 'HTTPS_PROXY', 'value': 'http://proxy.example.invalid:3128'}]
        data = self.p.apply({'set': {'env_vars': entries}})
        self.assertTrue(data['ok'], data)
        self.assertEqual((data['changes'], data['started'], data['restart']), (['env_vars'], True, ['emqx.service']))
        text = self.p.env_file.read_text(encoding='utf-8')
        begin, end = '# BEGIN woow-app-settings env_vars\n', '# END woow-app-settings env_vars\n'
        block = text[text.index(begin):text.index(end)]
        self.assertEqual([line for line in block.splitlines() if not line.startswith('#')],
                         [f'{e["name"]}={e["value"]}' for e in entries])
        self.assertEqual(len(self.p.calls('systemd-run')), 1)
        self.assertEqual(self.p.restarts(), [['--user', 'try-restart', 'emqx.service']])
        self.assertEqual(self.p.status()['state'], 'succeeded')
        self.assertEqual(self.p.run('get')['values']['env_vars'], entries)

    def test_the_installer_accepts_what_the_page_writes(self):
        data = self.p.apply({'set': {key: SAMPLES[key] for key in ('ngrok_enabled', 'ngrok_remote_addr', 'bind',
                                                                  'port_mqtt', 'port_mqtts', 'port_ws', 'port_wss',
                                                                  'port_dashboard')}})
        self.assertTrue(data['ok'], data)
        self.assertTrue(self.p.apply({'set': {'env_vars': [{'name': 'EMQX_MQTT__SERVER_KEEPALIVE', 'value': '120s'}],
                                              'log_level': 'debug'}})['ok'])
        shell = Shell(self.temp.name, self.p.home)
        out = shell.ok('ql_env_load "$ENV_FILE"\napp_refuse_env_secrets\nRENDER_ARGS=()\nrender_args "$ENV_FILE"\n'
                       'printf "%s\\n" "${RENDER_ARGS[@]}"\nql_env_get WOOW_EMQX_NGROK')
        lines = out.splitlines()
        for want in ('EMQX_PUBLISH_MQTT=21883', 'EMQX_PUBLISH_MQTTS=28883', 'EMQX_PUBLISH_WS=28083',
                     'EMQX_PUBLISH_WSS=28084', 'EMQX_PUBLISH_DASHBOARD=28183',
                     'EMQX_NGROK_REMOTE_ADDR=1.tcp.ngrok.io:12345'):
            self.assertIn(want, lines)
        self.assertEqual(lines[-1], '1')
        # A port the installer refuses (used twice) is refused by it, after the page stored it.
        self.p.apply({'set': {'port_ws': 21883}})
        result = shell.run('ql_env_load "$ENV_FILE"\nRENDER_ARGS=()\nrender_args "$ENV_FILE"')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('already used by WOOW_EMQX_PORT_MQTT', result.stderr)

    # The reserved address follows the PaaS service settings (host_port, cloud_app_template.parse_host_port): a host of
    # at least two DNS labels of at most 253 characters, then a port 1-65535; no scheme, path or blanks.
    REMOTE_ADDR_OK = ('1.tcp.ngrok.io:12345', '5.TCP.JP.NGROK.IO:1', 'a.b:65535', '1.2.3.4:80', 'a.b:00080',
                      'x-1.tcp.ngrok.io:443', ('a' * 63 + '.') * 3 + 'a' * 61 + ':1')
    REMOTE_ADDR_BAD = ('localhost:1883', 'a.b:0', 'a.b:65536', 'a.b:123456', 'a..b:1', '.a.b:1', 'a.b.:1', '-a.b:1',
                       'a.-b:1', 'a-.b:1', 'a_b.c:1', 'tcp://1.tcp.ngrok.io:12345', '1.tcp.ngrok.io:12345/',
                       '1.tcp.ngrok.io', '1.tcp.ngrok.io:', ':12345', 'a.b:1:2', 'a' * 64 + '.b:1',
                       ('a' * 63 + '.') * 3 + 'a' * 62 + ':1', 'a.b :1', 'ａ.b:1')

    def test_the_reserved_address_follows_the_paas_rule(self):
        field = next(f for f in validated()['fields'] if f['key'] == 'ngrok_remote_addr')
        self.assertEqual(field['default'], '')
        for value in self.REMOTE_ADDR_OK + ('', '  ', ' 1.tcp.ngrok.io:12345 '):
            with self.subTest(value=value):
                self.assertEqual(engine.normalize(field, value, reserved=frozenset(), outside=frozenset()),
                                 value.strip())
        for value in self.REMOTE_ADDR_BAD:
            with self.subTest(value=value):
                with self.assertRaises(engine.Refusal):
                    engine.normalize(field, value, reserved=frozenset(), outside=frozenset())
        data = self.p.apply({'set': {'ngrok_remote_addr': 'a.b:0'}})
        self.assertEqual((data['ok'], data['code'], data['field']), (False, 'pattern', 'ngrok_remote_addr'), data)

    def test_the_installer_ignores_a_stored_address_the_page_now_refuses(self):
        # An address stored before the page checked the PaaS rule never fails the install or upgrade: one the old
        # installer accepted ([A-Za-z0-9.-]+:[0-9]{1,5}) renders no reserved address, with a warning; anything else is
        # still refused.
        shell = Shell(self.temp.name)
        env_file = Path(self.temp.name) / 'legacy.env'
        render = ('ql_env_load "$LEGACY_ENV"\nRENDER_ARGS=()\nrender_args "$LEGACY_ENV"\n'
                  'printf "%s\\n" "${RENDER_ARGS[@]}"')
        example = ENV_EXAMPLE.read_text(encoding='utf-8')
        for value, rendered in [(v, v) for v in self.REMOTE_ADDR_OK] + \
                [(v, '') for v in ('localhost:1883', 'a.b:0', 'a.b:65536', 'a..b:1', '-a.b:1', 'a.-b:1',
                                   'a' * 64 + '.b:1', '1.tcp.ngrok.io:00000')]:
            with self.subTest(value=value):
                env_file.write_text(re.sub(r'(?m)^WOOW_EMQX_NGROK_REMOTE_ADDR=.*$',
                                           f'WOOW_EMQX_NGROK_REMOTE_ADDR={value}', example), encoding='utf-8')
                result = shell.run(render, env={'LEGACY_ENV': str(env_file)})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f'EMQX_NGROK_REMOTE_ADDR={rendered}', result.stdout.splitlines())
                self.assertEqual('ignored: ngrok assigns a random address' in result.stderr, rendered == '')
        for value in ('a.b:123456', 'tcp://a.b:1', 'a_b.c:1'):
            with self.subTest(value=value):
                env_file.write_text(re.sub(r'(?m)^WOOW_EMQX_NGROK_REMOTE_ADDR=.*$',
                                           f'WOOW_EMQX_NGROK_REMOTE_ADDR={value}', example), encoding='utf-8')
                result = shell.run(render, env={'LEGACY_ENV': str(env_file)})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('WOOW_EMQX_NGROK_REMOTE_ADDR: invalid value', result.stderr)

    def test_the_ngrok_unit_gets_the_authtoken_only_when_one_is_set(self):
        shell = Shell(self.temp.name)
        render = ('ql_env_load "$REPO/config/emqx.env.example"\nRENDER_ARGS=()\nrender_args x\n'
                  'ql_render "$REPO/quadlet/optional/emqx-ngrok.container" - "$REPO/quadlet/render-vars" - '
                  '"${RENDER_ARGS[@]}"')
        with_token = shell.ok(render).splitlines()  # tests/dryrun.sh renders this one
        self.assertIn('Secret=woow-emqx-ngrok-authtoken,type=env,target=NGROK_AUTHTOKEN', with_token)
        without = shell.ok(render, env={'EMQX_NGROK_AUTH': 'absent'}).splitlines()
        self.assertFalse([line for line in without if line.startswith('Secret=')])
        self.assertIn('# no authtoken set: ngrok.sh waits', without)
        self.assertEqual(len(with_token), len(without))

    def test_what_the_page_switches_on_runs_behind_the_ngrok_guard(self):
        # The ngrok fields only install, remove or restart the tunnel container; config/ngrok-guard.sh (tested by
        # tests/test_ngrok_guard.py) decides when the tunnel opens. Both renders the page can cause (authtoken set or
        # not) run the guard against the tcp:ngrok listener of quadlet/emqx.container, and install.sh installs it.
        shell = Shell(self.temp.name)
        render = ('ql_env_load "$REPO/config/emqx.env.example"\nRENDER_ARGS=()\nrender_args x\n'
                  'ql_render "$REPO/quadlet/optional/emqx-ngrok.container" - "$REPO/quadlet/render-vars" - '
                  '"${RENDER_ARGS[@]}"')
        broker = (REPO / 'quadlet/emqx.container').read_text(encoding='utf-8')
        self.assertIn('\nEnvironment="EMQX_LISTENERS__TCP__NGROK__BIND=\\"127.0.0.1:1884\\""\n', broker)
        for name, env in (('authtoken set', None), ('no authtoken', {'EMQX_NGROK_AUTH': 'absent'})):
            with self.subTest(name):
                lines = shell.ok(render, env=env).splitlines()
                self.assertIn('Exec=/opt/woow/ngrok-guard.sh', lines)
                self.assertIn('Volume=%h/.config/emqx/ngrok-guard.sh:/opt/woow/ngrok-guard.sh:ro,Z', lines)
                self.assertIn('Environment=WOOW_NGROK_UPSTREAM=127.0.0.1:1884', lines)
                unguarded = ('EnvironmentFile=', 'Exec=/opt/woow/ngrok.sh')
                self.assertFalse([line for line in lines if line.startswith(unguarded)])
        install = (REPO / 'scripts/install.sh').read_text(encoding='utf-8')
        self.assertIn('cp -p "$REPO/config/ngrok-guard.sh" ', install)
        # The settings page cannot relax the tunnel listener through custom variables: every key the broker unit sets
        # for it is refused (the unit's Environment= lines would also beat the env file).
        listener = sorted(k for k in unit_environment_keys() if k.startswith('EMQX_LISTENERS__TCP__NGROK__'))
        self.assertIn('EMQX_LISTENERS__TCP__NGROK__ENABLE_AUTHN', listener)
        for key in listener:
            with self.subTest(key):
                data = self.p.apply({'set': {'env_vars': [{'name': key, 'value': 'false'}]}})
                self.assertEqual((data['ok'], data.get('code')), (False, 'env-reserved'), data)

    def test_install_sh_records_the_package_and_keeps_the_token_secret_consistent(self):
        text = (REPO / 'scripts/install.sh').read_text(encoding='utf-8')
        order = [text.index(word) for word in ('\napp_record_package_dir\n', '\nEMQX_NGROK_AUTH=absent\n',
                                               '\nrender_args "$RENDER_ENV"\n',
                                               '\napp_secret_placeholder woow-emqx-ngrok-authtoken\n',
                                               'app_secret_changed woow-emqx-ngrok-authtoken',
                                               '\nchanged=$(ql_install_files')]
        self.assertEqual(order, sorted(order))
        self.assertNotIn('--with-ngrok needs NGROK_AUTHTOKEN', text)  # no token: the tunnel waits instead

    def test_package_dir_is_this_checkout(self):
        shell = Shell(self.temp.name)
        shell.ok('app_record_package_dir', env={'QL_DRY_RUN': '1'})
        record = shell.home / '.config/emqx/package-dir'
        self.assertFalse(record.exists())
        shell.ok('app_record_package_dir')
        self.assertEqual(record.read_text(encoding='utf-8'), f'{REPO}\n')
        self.assertEqual(stat.S_IMODE(record.stat().st_mode), 0o600)

    def test_placeholder_secret(self):
        shell = Shell(self.temp.name)
        shell.ok(f'app_secret_placeholder {NGROK_SECRET}', env={'QL_DRY_RUN': '1'})
        self.assertEqual(shell.secrets(), {})
        shell.ok(f'app_secret_placeholder {NGROK_SECRET}')
        secret = shell.secrets()[NGROK_SECRET]
        self.assertEqual(secret['labels'], {'io.woowtech.app': APP, 'io.woowtech.placeholder': 'true'})
        self.assertRegex(secret['data'], r'^[A-Za-z0-9+/]{43}=$')  # no newline: nothing reads it as a value
        self.assertEqual(shell.ok(f'app_secret_is_set {NGROK_SECRET} || echo not-set').strip(), 'not-set')
        purge = shell.home / '.local/state/woow-quadlet/emqx/secrets'
        self.assertIn(NGROK_SECRET, purge.read_text(encoding='utf-8').split())  # uninstall.sh --purge removes it
        shell.ok(f'app_secret_placeholder {NGROK_SECRET}')
        self.assertEqual(len(shell.creates()), 1)  # an existing secret is kept
        shell.engine_stores(NGROK_SECRET, FAKE_AUTHTOKEN)  # the settings page sets a value
        self.assertEqual(shell.ok(f'app_secret_is_set {NGROK_SECRET} && echo set').strip(), 'set')
        shell.ok(f'app_secret_placeholder {NGROK_SECRET}')
        self.assertEqual(len(shell.creates()), 2)
        self.assertEqual(shell.secrets()[NGROK_SECRET]['data'], FAKE_AUTHTOKEN)

    def test_a_replaced_token_restarts_the_tunnel_once(self):
        shell = Shell(self.temp.name)
        changed = f'if app_secret_changed {NGROK_SECRET}; then echo changed; else echo same; fi'
        shell.ok(f'app_secret_placeholder {NGROK_SECRET}')
        self.assertEqual(shell.ok(changed).strip(), 'same')  # first run: only recorded
        self.assertEqual(shell.ok(changed).strip(), 'same')
        shell.engine_stores(NGROK_SECRET, FAKE_AUTHTOKEN)
        self.assertEqual(shell.ok(changed, env={'QL_DRY_RUN': '1'}).strip(), 'changed')  # a dry-run only compares
        self.assertEqual(shell.ok(changed).strip(), 'changed')
        self.assertEqual(shell.ok(changed).strip(), 'same')

    def test_backups_leave_the_placeholder_out(self):
        shell = Shell(self.temp.name)
        shell.engine_stores('woow-emqx-dashboard-password', 'dashboard-example-value')
        shell.ok(f'app_secret_placeholder {NGROK_SECRET}')
        shell.ok('app_backup_secrets "$HOME/backup"')
        self.assertEqual(sorted(p.name for p in (shell.home / 'backup/secrets').iterdir()),
                         ['woow-emqx-dashboard-password'])
        shell.engine_stores(NGROK_SECRET, FAKE_AUTHTOKEN)
        shell.ok('app_backup_secrets "$HOME/backup2"')
        self.assertEqual((shell.home / f'backup2/secrets/{NGROK_SECRET}').read_text(encoding='utf-8'), FAKE_AUTHTOKEN)


if __name__ == '__main__':
    unittest.main()
