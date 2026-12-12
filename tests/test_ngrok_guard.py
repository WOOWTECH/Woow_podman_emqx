"""config/ngrok-guard.sh: the ngrok tunnel runs only while EMQX's tcp:ngrok listener refuses MQTT clients without
valid credentials, checked before the tunnel starts and again while it runs.

The guard runs under dash and under busybox (the shell and tools of the ngrok alpine image: nc, timeout, od, head,
setsid) against a fake listener on 127.0.0.1 that reads the PROXY protocol header and one MQTT CONNECT and answers
like EMQX in each state. config/ngrok.sh is replaced by a stand-in that only records that it ran: nothing reaches
ngrok and no container is started. Only CONNACK 4 and 5 count as EMQX checking credentials; any other code, a broken
answer, none or a late one keeps the tunnel closed.

    python3 -m unittest discover -s tests -p 'test_ngrok_guard.py' -v
"""
import os
from pathlib import Path
import shutil
import signal
import socketserver
import subprocess
import tempfile
import threading
import time
import unittest

REPO = Path(__file__).resolve().parents[1]
GUARD = REPO / 'config/ngrok-guard.sh'
APPLETS = ('sh', 'nc', 'timeout', 'od', 'head', 'setsid', 'tr', 'sleep', 'kill', 'cat')

STAND_IN = '''#!/bin/sh
# Stands in for config/ngrok.sh: records that it ran, announces an address and keeps a child (the "agent") running.
echo "started $$" >>"$GUARD_TEST_DIR/supervisor.log"
echo "WOOW_MQTT_PUBLIC_URL=tcp://0.tcp.example.invalid:10000"
sleep 1000 &
echo "agent $!" >>"$GUARD_TEST_DIR/supervisor.log"
wait
'''


class Listener:
    """A fake tcp:ngrok listener. mode: auth (EMQX with authentication: no username -> CONNACK 5, made-up credentials
    -> 4), anonymous (everybody in), any-user (no username refused, any credentials accepted: an enabled
    quick_deny_anonymous without an enabled authenticator), silent (no answer). An accepted connection stays open."""

    def __init__(self):
        self.mode, self.connects, self.lock = 'auth', [], threading.Lock()
        listener = self

        class Handler(socketserver.BaseRequestHandler):
            def handle(self):
                listener.serve(self.request)

        self.server = socketserver.ThreadingTCPServer(('127.0.0.1', 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    @staticmethod
    def drain(sock):
        try:
            while sock.recv(4096):
                pass
        except OSError:
            pass

    def serve(self, sock):
        sock.settimeout(15)
        data = b''
        while b'\r\n' not in data:
            chunk = sock.recv(4096)
            if not chunk:
                return
            data += chunk
        proxy, _, rest = data.partition(b'\r\n')
        while len(rest) < 2 or len(rest) < 2 + rest[1]:
            chunk = sock.recv(4096)
            if not chunk:
                return
            rest += chunk
        body = rest[2:2 + rest[1]]

        def string(at):
            size = int.from_bytes(body[at:at + 2], 'big')
            return body[at + 2:at + 2 + size].decode(), at + 2 + size

        protocol, at = string(0)
        level, flags = body[at], body[at + 1]
        client_id, at = string(at + 4)
        username = password = None
        if flags & 0x80:
            username, at = string(at)
        if flags & 0x40:
            password, at = string(at)
        with self.lock:
            self.connects.append({'proxy': proxy.decode(), 'type': rest[0], 'protocol': protocol, 'level': level,
                                  'flags': flags, 'client_id': client_id, 'username': username, 'password': password,
                                  'trailing': len(rest) - 2 - rest[1]})
            mode = self.mode
        if mode == 'silent':
            self.drain(sock)
            return
        if callable(mode):  # a policy: username -> CONNACK code, raw bytes, or ('late', seconds, code)
            code = mode(username)
        else:
            code = {'auth': 5 if username is None else 4, 'anonymous': 0,
                    'any-user': 5 if username is None else 0}[mode]
        if isinstance(code, bytes):  # a broken answer, then the connection closes
            sock.sendall(code)
            return
        if isinstance(code, tuple):  # the CONNACK comes after the probe has given up
            time.sleep(code[1])
            code = code[2]
        try:
            sock.sendall(bytes([0x20, 0x02, 0x00, code]))
        except OSError:
            return
        if code == 0:
            self.drain(sock)  # EMQX keeps an accepted client connected


def alive(pid):
    """The process exists and is not a zombie."""
    try:
        state = Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[0]
    except (OSError, IndexError):
        return False
    return state != 'Z'


class Guard:
    """One run of the guard under a shell ('dash' with the system tools, or 'busybox' with only busybox applets)."""

    def __init__(self, root, shell, listener, *, token=True, **settings):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        stand_in = self.root / 'ngrok.sh'
        stand_in.write_text(STAND_IN, encoding='utf-8')
        if shell == 'busybox':
            tools = self.root / 'busybox-bin'
            tools.mkdir()
            for applet in APPLETS:
                os.symlink(shutil.which('busybox'), tools / applet)
            path, argv = str(tools), [str(tools / 'sh'), str(GUARD)]
        else:
            path, argv = '/usr/bin:/bin', ['dash', str(GUARD)]
        env = {'PATH': path, 'HOME': str(self.root), 'GUARD_TEST_DIR': str(self.root),
               'WOOW_NGROK_SUPERVISOR': str(stand_in), 'WOOW_NGROK_UPSTREAM': f'127.0.0.1:{listener.port}',
               'WOOW_NGROK_RECHECK': '1', 'WOOW_NGROK_WAIT': '1', 'WOOW_NGROK_RETRY': '1',
               'WOOW_NGROK_PROBE_HOLD': '1', 'WOOW_NGROK_PROBE_TIMEOUT': '3'}
        env.update({key: str(value) for key, value in settings.items()})
        if token:
            env['NGROK_AUTHTOKEN'] = 'example-authtoken-for-tests'
        self.out = self.root / 'guard.out'
        with open(self.out, 'w', encoding='utf-8') as out:
            self.process = subprocess.Popen(argv, env=env, stdin=subprocess.DEVNULL, stdout=out,
                                            stderr=subprocess.STDOUT, start_new_session=True)

    def wait(self, timeout=120):
        return self.process.wait(timeout=timeout)

    def output(self):
        return self.out.read_text(encoding='utf-8').splitlines()

    def supervisor(self):
        log = self.root / 'supervisor.log'
        return log.read_text(encoding='utf-8').split() if log.exists() else []

    def started(self):
        words = self.supervisor()
        return [int(words[i + 1]) for i, word in enumerate(words) if word == 'started']

    def agents(self):
        words = self.supervisor()
        return [int(words[i + 1]) for i, word in enumerate(words) if word == 'agent']

    def wait_for(self, condition, timeout=60):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if condition():
                return True
            time.sleep(0.2)
        return False

    def kill(self):
        try:
            os.killpg(self.process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.process.wait(timeout=10)


def shells():
    found = ['dash'] if shutil.which('dash') and shutil.which('nc') and shutil.which('setsid') else []
    busybox = shutil.which('busybox')
    if busybox:
        listed = subprocess.run([busybox, '--list'], capture_output=True, text=True).stdout.split()
        if all(applet in listed for applet in APPLETS):
            found.append('busybox')
    return found


class NgrokGuard(unittest.TestCase):
    def setUp(self):
        self.shells = shells()
        if not self.shells:
            self.skipTest('needs dash with nc and setsid, or busybox')
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.guards = []

    def tearDown(self):
        for guard in self.guards:
            if guard.process.poll() is None:
                guard.kill()
            for pid in guard.agents():
                if alive(pid):
                    os.kill(pid, signal.SIGKILL)

    def start(self, shell, name, listener, **kw):
        guard = Guard(Path(self.temp.name) / f'{shell}-{name}', shell, listener, **kw)
        self.guards.append(guard)
        return guard

    def listener(self):
        listener = Listener()
        self.addCleanup(listener.close)
        return listener

    def test_the_tunnel_runs_while_emqx_refuses_clients_without_valid_credentials(self):
        for shell in self.shells:
            with self.subTest(shell):
                listener = self.listener()
                guard = self.start(shell, 'auth', listener, WOOW_NGROK_GUARD_ROUNDS=3)
                self.assertEqual(guard.wait(), 0, guard.output())
                out = guard.output()
                self.assertEqual(out[0], 'WOOW_MQTT_PUBLIC_URL=')  # no stale address while it checks
                self.assertEqual(len(guard.started()), 1, out)  # started once, kept through the re-checks
                self.assertEqual(sum('starting the tunnel' in line for line in out), 1, out)
                self.assertEqual(out[-1], 'WOOW_MQTT_PUBLIC_URL=')  # stopped at the end of the test rounds
                self.assertFalse([pid for pid in guard.agents() if alive(pid)])
                connects = listener.connects
                self.assertEqual(len(connects), 6)  # two CONNECTs per check
                for index, connect in enumerate(connects):
                    self.assertEqual(connect['proxy'], f'PROXY TCP4 192.0.2.1 127.0.0.1 40000 {listener.port}')
                    self.assertEqual((connect['type'], connect['protocol'], connect['level'], connect['trailing']),
                                     (0x10, 'MQTT', 4, 0))
                    if index % 2 == 0:
                        self.assertEqual((connect['flags'], connect['username'], connect['password']), (0x02, None, None))
                        self.assertRegex(connect['client_id'], r'^woow-guard-a-[0-9a-f]{16}$')
                    else:
                        self.assertEqual(connect['flags'], 0xC2)
                        self.assertRegex(connect['username'], r'^woow-guard-[0-9a-f]{16}$')
                        self.assertRegex(connect['password'], r'^p-[0-9a-f]{32}$')
                self.assertEqual(len({c['username'] for c in connects[1::2]}), 3)  # new credentials every check

    def test_no_tunnel_while_emqx_lets_clients_in_without_valid_credentials(self):
        for shell in self.shells:
            for mode, probes in (('anonymous', 2), ('any-user', 4)):
                with self.subTest(shell=shell, mode=mode):
                    listener = self.listener()
                    listener.mode = mode
                    guard = self.start(shell, mode, listener, WOOW_NGROK_GUARD_ROUNDS=2)
                    self.assertEqual(guard.wait(), 0, guard.output())
                    out = guard.output()
                    self.assertEqual(guard.started(), [], out)
                    reason = 'anonymous' if mode == 'anonymous' else 'no-auth'
                    self.assertEqual(sum(f'no tunnel: EMQX lets MQTT clients in without valid credentials ({reason})'
                                         in line for line in out), 1, out)  # said once, not every check
                    self.assertEqual(len(listener.connects), probes)

    def test_no_tunnel_while_the_listener_does_not_answer(self):
        closed = socketserver.TCPServer(('127.0.0.1', 0), socketserver.BaseRequestHandler)
        port = closed.server_address[1]
        closed.server_close()
        for shell in self.shells:
            with self.subTest(shell=shell, listener='silent'):
                listener = self.listener()
                listener.mode = 'silent'
                guard = self.start(shell, 'silent', listener, WOOW_NGROK_GUARD_ROUNDS=2)
                self.assertEqual(guard.wait(), 0, guard.output())
                self.assertEqual(guard.started(), [])
                self.assertEqual(sum('does not answer yet' in line for line in guard.output()), 1)
            with self.subTest(shell=shell, listener='none'):
                listener = self.listener()
                listener.port = port
                guard = self.start(shell, 'none', listener, WOOW_NGROK_GUARD_ROUNDS=2)
                self.assertEqual(guard.wait(), 0, guard.output())
                self.assertEqual(guard.started(), [])
                self.assertTrue(any('does not answer yet' in line for line in guard.output()))

    def test_the_tunnel_stops_when_emqx_stops_checking_credentials(self):
        for shell in self.shells:
            with self.subTest(shell):
                listener = self.listener()
                guard = self.start(shell, 'switch', listener, WOOW_NGROK_GUARD_ROUNDS=6)
                self.assertTrue(guard.wait_for(lambda: guard.started() and guard.agents()), guard.output())
                agent = guard.agents()[0]
                self.assertTrue(alive(agent))
                listener.mode = 'any-user'  # someone disabled the authenticator in the Dashboard
                self.assertEqual(guard.wait(), 0, guard.output())
                out = guard.output()
                stop = next(i for i, line in enumerate(out) if 'stopping the tunnel' in line)
                self.assertEqual(out[stop + 1], 'WOOW_MQTT_PUBLIC_URL=')  # the address is retracted
                self.assertEqual(len(guard.started()), 1)  # and not started again
                self.assertTrue(guard.wait_for(lambda: not alive(agent), 10))  # the agent went with it

    def test_a_stopped_container_stops_the_tunnel(self):
        for shell in self.shells:
            with self.subTest(shell):
                listener = self.listener()
                guard = self.start(shell, 'term', listener)
                self.assertTrue(guard.wait_for(lambda: guard.started() and guard.agents()), guard.output())
                agent = guard.agents()[0]
                guard.process.send_signal(signal.SIGTERM)  # podman stop
                self.assertEqual(guard.wait(30), 0, guard.output())
                self.assertEqual(guard.output()[-1], 'WOOW_MQTT_PUBLIC_URL=')
                self.assertTrue(guard.wait_for(lambda: not alive(agent), 10))

    def run_all(self, shell, cases, **settings):
        """One guard per case (name -> listener policy), all at once, each with its own listener."""
        runs = {}
        for name, policy in cases.items():
            listener = self.listener()
            listener.mode = policy
            runs[name] = (self.start(shell, name, listener, **settings), listener)
        for name, (guard, _) in runs.items():
            self.assertEqual(guard.wait(), 0, (name, guard.output()))
        return runs

    def test_only_codes_4_and_5_count_as_a_credential_check(self):
        # 4 (bad username or password) and 5 (not authorized) are authentication verdicts. 0 lets the client in;
        # 1 (protocol version), 2 (client id) and 3 (server unavailable) come from checks that do not run
        # authentication, so they cannot show that EMQX checks credentials: the tunnel stays closed.
        for shell in self.shells:
            with self.subTest(shell):
                cases = {}
                for code in range(6):
                    cases[f'anonymous-probe-{code}'] = lambda username, code=code: code if username is None else 4
                    cases[f'credentials-probe-{code}'] = lambda username, code=code: 5 if username is None else code
                runs = self.run_all(shell, cases, WOOW_NGROK_GUARD_ROUNDS=1)
                for name, (guard, listener) in runs.items():
                    code = int(name.rsplit('-', 1)[1])
                    out = guard.output()
                    # One round: the tunnel is stopped right after it starts, maybe before the stand-in logs, so
                    # the guard's own line tells whether it started.
                    opened = any('starting the tunnel' in line for line in out)
                    self.assertEqual(opened, code in (4, 5), (name, out))
                    if not opened:
                        self.assertEqual(guard.started(), [], (name, out))
                    probes = 1 if name.startswith('anonymous') and code not in (4, 5) else 2
                    self.assertEqual(len(listener.connects), probes, name)
                    if code == 0:
                        reason = 'anonymous' if name.startswith('anonymous') else 'no-auth'
                        self.assertTrue(any(f'without valid credentials ({reason})' in line for line in out), out)
                    elif code not in (4, 5):
                        self.assertTrue(any(f'refused the check with MQTT code {code},' in line for line in out), out)

    def test_broken_or_late_answers_keep_the_tunnel_closed(self):
        answers = {'closed': b'', 'half': b'\x20\x02', 'not-connack': b'\x30\x02\x00\x05',
                   'wrong-length': b'\x20\x03\x00\x05', 'session-present': b'\x20\x02\x01\x05',
                   'code-135': 135, 'late': ('late', 5, 5)}  # WOOW_NGROK_PROBE_TIMEOUT is 3 s here
        for shell in self.shells:
            with self.subTest(shell):
                cases = {}
                for label, answer in answers.items():
                    cases[f'anonymous-{label}'] = lambda username, answer=answer: answer if username is None else 4
                    cases[f'credentials-{label}'] = lambda username, answer=answer: 5 if username is None else answer
                runs = self.run_all(shell, cases, WOOW_NGROK_GUARD_ROUNDS=1)
                for name, (guard, _) in runs.items():
                    out = guard.output()
                    self.assertEqual(guard.started(), [], (name, out))
                    self.assertFalse([line for line in out if 'starting the tunnel' in line], (name, out))
                    self.assertTrue(any(line.startswith('ngrok guard: ') for line in out), (name, out))

    def test_the_tunnel_stops_when_the_answer_is_no_longer_a_credential_check(self):
        for shell in self.shells:
            for index, later in enumerate((3, ('late', 5, 4))):
                with self.subTest(shell=shell, later=later):
                    listener = self.listener()
                    guard = self.start(shell, f'switch-{index}', listener, WOOW_NGROK_GUARD_ROUNDS=4)
                    self.assertTrue(guard.wait_for(lambda: guard.started() and guard.agents()), guard.output())
                    agent = guard.agents()[0]
                    listener.mode = lambda username, later=later: later
                    self.assertEqual(guard.wait(), 0, guard.output())
                    out = guard.output()
                    stop = next(i for i, line in enumerate(out) if 'stopping the tunnel' in line)
                    self.assertIn('(refused-3)' if later == 3 else '(unreachable)', out[stop])
                    self.assertEqual(out[stop + 1], 'WOOW_MQTT_PUBLIC_URL=')  # the address is retracted
                    self.assertEqual(len(guard.started()), 1)  # and not started again
                    self.assertTrue(guard.wait_for(lambda: not alive(agent), 10))

    def test_a_stop_right_after_the_start_ends(self):
        # The last round of a test run stops the tunnel right after starting it. Until setsid has made the supervisor
        # its own process group, a TERM can only reach the shell forked for it, which can lose it; the guard waits for
        # that group first. Without that, about half of these guards waited for the stand-in agent (1000 s).
        for shell in self.shells:
            with self.subTest(shell):
                guards = [self.start(shell, f'quick-stop-{i}', self.listener(), WOOW_NGROK_GUARD_ROUNDS=1)
                          for i in range(16)]
                for guard in guards:
                    try:
                        code = guard.wait(timeout=60)
                    except subprocess.TimeoutExpired:
                        self.fail(f'the guard did not end after stopping the tunnel: {guard.output()}')
                    self.assertEqual(code, 0, guard.output())
                    out = guard.output()
                    self.assertEqual(sum('starting the tunnel' in line for line in out), 1, out)
                    self.assertEqual(out[-1], 'WOOW_MQTT_PUBLIC_URL=')

    def test_default_intervals(self):
        # Every 30 s while the tunnel runs (how long it can stay open after authentication is turned off), every
        # 60 s while it waits. `sleep` is replaced by a stand-in that records its argument and returns at once
        # (dash only: busybox runs its own sleep).
        if 'dash' not in self.shells:
            self.skipTest('needs dash')
        for mode, pause in (('auth', '30'), ('anonymous', '60')):
            with self.subTest(mode=mode):
                stub = Path(self.temp.name) / f'sleep-{mode}'
                stub.mkdir()
                (stub / 'sleep').write_text('#!/bin/sh\necho "$1" >>"$GUARD_TEST_DIR/sleeps"\n', encoding='utf-8')
                (stub / 'sleep').chmod(0o755)
                listener = self.listener()
                listener.mode = mode
                guard = self.start('dash', f'intervals-{mode}', listener, WOOW_NGROK_GUARD_ROUNDS=2,
                                   WOOW_NGROK_RECHECK='', WOOW_NGROK_WAIT='', PATH=f'{stub}:/usr/bin:/bin')
                self.assertEqual(guard.wait(), 0, guard.output())
                recorded = (guard.root / 'sleeps').read_text(encoding='utf-8').split()
                # Besides the pause between the two checks: 1, the probe's hold; 1000, the stand-in agent; 0.1, waiting
                # for the tunnel's process group (only when it is not there yet).
                self.assertEqual([s for s in recorded if s in ('30', '60', '300')], [pause], recorded)

    def test_without_an_authtoken_the_supervisor_says_so_unguarded(self):
        for shell in self.shells:
            with self.subTest(shell):
                listener = self.listener()
                guard = self.start(shell, 'no-token', listener, token=False)
                self.assertTrue(guard.wait_for(lambda: guard.started()), guard.output())
                self.assertEqual(guard.started(), [guard.process.pid])  # exec: config/ngrok.sh itself idles
                self.assertEqual(listener.connects, [])
                guard.kill()


class Wiring(unittest.TestCase):
    def test_the_unit_runs_the_guard_and_the_listener_refuses_anonymous_clients(self):
        unit = (REPO / 'quadlet/optional/emqx-ngrok.container').read_text(encoding='utf-8')
        self.assertIn('\nExec=/opt/woow/ngrok-guard.sh\n', unit)
        self.assertIn('\nVolume=%h/.config/emqx/ngrok-guard.sh:/opt/woow/ngrok-guard.sh:ro,Z\n', unit)
        self.assertIn('\nEnvironment=WOOW_NGROK_UPSTREAM=127.0.0.1:1884\n', unit)
        broker = (REPO / 'quadlet/emqx.container').read_text(encoding='utf-8')
        self.assertIn('\nEnvironment=EMQX_LISTENERS__TCP__NGROK__ENABLE_AUTHN=quick_deny_anonymous\n', broker)
        self.assertIn('\nEnvironment=EMQX_LISTENERS__TCP__NGROK__PROXY_PROTOCOL=true\n', broker)
        install = (REPO / 'scripts/install.sh').read_text(encoding='utf-8')
        self.assertIn('cp -p "$REPO/config/ngrok-guard.sh" ', install)
        self.assertIn('ngrok(-redact\\.awk|-guard\\.sh|\\.sh)', install)  # a changed guard restarts the tunnel
        self.assertTrue(os.access(GUARD, os.X_OK))

    def test_the_lan_listeners_and_the_topic_rules_are_unchanged(self):
        broker = (REPO / 'quadlet/emqx.container').read_text(encoding='utf-8')
        self.assertNotIn('EMQX_LISTENERS__TCP__DEFAULT__', broker)
        acl = (REPO / 'config/acl.conf').read_text(encoding='utf-8')
        self.assertNotIn('ipaddr', acl)


if __name__ == '__main__':
    unittest.main()
