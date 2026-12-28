#!/usr/bin/env python3
"""tests/test_stop_path_e2e.py: unit tests of tests/stop_path_e2e.py (the helpers of the stop-path run under load).

The MQTT clients are tested against a stand-in broker in this process (threads, a loopback port); nothing else is
started and nothing outside a temporary directory is written. The guard of tests/stop-path-e2e.sh is tested with an
unknown phase, so that even past the guard the script only creates its scratch directories in a temporary directory.

  python3 tests/test_stop_path_e2e.py
"""
import contextlib
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import stop_path_e2e as e2e  # noqa: E402


class StandInBroker:
    """Answers CONNECT with CONNACK 0 for the right user and password, 4 for a wrong password, 5 without
    credentials (0 for everyone while open_door is set, like a broker whose authentication is not up yet); answers
    PINGREQ; can drop every connection and stop listening for a while (a restart)."""

    def __init__(self, user, password):
        self.user, self.password = user, password
        self.open_door = False
        self.conns, self.lock, self.up = [], threading.Lock(), threading.Event()
        self.port = None
        self.closing = False
        self.listen()

    def listen(self, port=0):
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(('127.0.0.1', port))
        self.sock.listen(64)
        self.port = self.sock.getsockname()[1]
        self.up.set()
        threading.Thread(target=self.accept_loop, args=(self.sock,), daemon=True).start()

    def accept_loop(self, lsock):
        while True:
            try:
                conn, _ = lsock.accept()
            except OSError:
                return
            with self.lock:
                self.conns.append(conn)
            threading.Thread(target=self.serve, args=(conn,), daemon=True).start()

    @staticmethod
    def parse_connect(pkt):
        def s(buf, i):
            n = int.from_bytes(buf[i:i + 2], 'big')
            return buf[i + 2:i + 2 + n].decode(), i + 2 + n
        i = 0
        _, i = s(pkt, i)  # protocol name
        flags = pkt[i + 1]
        i += 4
        _, i = s(pkt, i)  # client id
        user = password = None
        if flags & 0x80:
            user, i = s(pkt, i)
        if flags & 0x40:
            password, i = s(pkt, i)
        return user, password

    def serve(self, conn):
        try:
            while True:
                head = e2e.recv_exact(conn, 1)
                mult, length = 1, 0
                while True:
                    b = e2e.recv_exact(conn, 1)[0]
                    length += (b & 0x7F) * mult
                    mult *= 128
                    if not b & 0x80:
                        break
                body = e2e.recv_exact(conn, length) if length else b''
                kind = head[0] & 0xF0
                if kind == 0x10:
                    user, password = self.parse_connect(body)
                    rc = 0 if (user, password) == (self.user, self.password) else 5 if user is None else 4
                    rc = 0 if self.open_door else rc
                    conn.sendall(bytes([0x20, 0x02, 0x00, rc]))
                elif kind == 0xC0:
                    conn.sendall(bytes([0xD0, 0x00]))
                elif kind == 0xE0:
                    return
        except (OSError, ConnectionError):
            return
        finally:
            conn.close()

    def restart(self, down_s):
        """Stop listening, drop every connection, listen again on the same port after down_s seconds."""
        self.up.clear()
        self.sock.close()
        with self.lock:
            conns, self.conns = self.conns, []
        for c in conns:
            with contextlib.suppress(OSError):
                c.shutdown(socket.SHUT_RDWR)
            c.close()
        time.sleep(down_s)
        self.listen(self.port)

    def close(self):
        self.sock.close()


class MaskTest(unittest.TestCase):
    def test_one_command_per_line(self):
        self.assertEqual(e2e.mask_lines('user_id,password\nwoow,abc,false\n'),
                         ['::add-mask::user_id,password', '::add-mask::woow,abc,false'])

    def test_carriage_returns_and_blank_lines(self):
        self.assertEqual(e2e.mask_lines('a1b2\r\n\n  c3d4  \n'),
                         ['::add-mask::a1b2', '::add-mask::  c3d4  ', '::add-mask::c3d4'])

    def test_secrets_files_and_output(self):
        with tempfile.TemporaryDirectory() as d:
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                e2e.main(['secrets', '--dir', d, '--no-podman'])
            values = e2e.private_values(d)
            self.assertEqual(sorted(values), sorted(e2e.PRIVATE_FILES))
            lines = out.getvalue().splitlines()
            self.assertEqual(lines[:-1], [f'::add-mask::{v}' for v in values.values()])
            for v in values.values():
                self.assertEqual(len(v), 32)
                self.assertNotIn(v, lines[-1])
            for name in values:
                self.assertEqual(os.stat(Path(d) / name).st_mode & 0o777, 0o600)


class PacketTest(unittest.TestCase):
    def test_connect_with_credentials(self):
        pkt = e2e.connect_packet('c1', 'u', 'p')
        self.assertEqual(pkt[0], 0x10)
        self.assertEqual(pkt[1], len(pkt) - 2)
        self.assertEqual(StandInBroker.parse_connect(pkt[2:]), ('u', 'p'))

    def test_anonymous_connect(self):
        self.assertEqual(StandInBroker.parse_connect(e2e.connect_packet('c1')[2:]), (None, None))

    def test_remaining_length(self):
        self.assertEqual(e2e.remaining_length(127), b'\x7f')
        self.assertEqual(e2e.remaining_length(128), b'\x80\x01')
        pkt = e2e.connect_packet('c' * 200, 'u', 'p')
        self.assertEqual(pkt[1:3], e2e.remaining_length(len(pkt) - 3))


class FleetTest(unittest.TestCase):
    def test_clients_against_a_restarting_broker(self):
        broker = StandInBroker('woow', 'right-one')
        with tempfile.TemporaryDirectory() as d:
            status, stop = Path(d) / 'status.json', Path(d) / 'stop'
            fleet = e2e.Fleet('127.0.0.1', broker.port, 'woow', 'right-one', 'wrong-one', status, stop)
            runner = threading.Thread(target=fleet.run, daemon=True)
            runner.start()
            time.sleep(1.5)
            before = time.time()
            broker.restart(1.2)
            time.sleep(1.0)
            door = time.time()
            broker.open_door = True
            time.sleep(0.5)
            broker.open_door = False
            door_closed = time.time()
            time.sleep(1.0)
            stop.touch()
            runner.join(timeout=15)
            self.assertFalse(runner.is_alive())
            data = json.loads(status.read_text())
            t = data['totals']
            self.assertGreater(t['package_ok'], 20)
            self.assertEqual(t['package_refused'], 0)
            self.assertGreater(t['package_drops'], 0)  # the hold clients saw the restart
            self.assertGreater(t['package_errors'], 0)  # refused connections while the broker was down
            self.assertGreater(t['wrong_password_accepted'], 0)  # while the door was open
            self.assertGreater(t['wrong_password_refused'], 0)
            self.assertGreater(t['anonymous_accepted'], 0)
            self.assertGreater(t['anonymous_refused'], 0)
            accepted = e2e.accepted_times(status)
            self.assertEqual(len(accepted), t['wrong_password_accepted'] + t['anonymous_accepted'])
            self.assertTrue(all(door <= x <= door_closed + 0.1 for x in accepted), (door, door_closed, accepted))
            for c in data['clients']:
                if c['kind'] in ('churn', 'hold'):
                    self.assertEqual(c['accepted_at'], [])
            self.assertGreater(t['package_last_ok'], before)
            self.assertTrue(any(end - start >= 1.0 for start, end in data['gaps']), data['gaps'])
            for c in data['clients']:
                self.assertNotIn('packet', c)
            self.assertNotIn('right-one', status.read_text())
            self.assertNotIn('wrong-one', status.read_text())
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                e2e.main(['gap', '--file', str(status), '--from', str(before), '--to', str(before + 3)])
            self.assertGreaterEqual(float(out.getvalue()), 1.0)
        broker.close()


def entry(t, msg, mid=''):
    return json.dumps({'__REALTIME_TIMESTAMP': str(int(t * 1e6)), 'MESSAGE': msg, 'MESSAGE_ID': mid})


class CountTest(unittest.TestCase):
    PW = 'Q7mZp2rT9vXc4LwK8nB3hD6sF1gJ5yA0'

    def journal(self):
        stopping, stopped = e2e.MSG_STOPPING, e2e.MSG_STOPPED
        lines = [
            entry(100, 'Stopping emqx.service - Woow EMQX MQTT broker...', stopping),
            entry(101, '2026-12-28T00:00:01 [error] msg: failed_to_execute, failed_call: {emqx_authn_chains,authenticate,'
                       f'[#{{password => <<"{self.PW}">>}}]}}'),
            entry(105, 'Stopped emqx.service - Woow EMQX MQTT broker.', stopped),
            entry(200, 'Stopping emqx.service - Woow EMQX MQTT broker...', stopping),
            entry(202.5, "[{'tcp:default',ok},{'ssl:default',ok},{'ws:default',ok},{'wss:default',ok}]"),
            entry(209, 'Stopped emqx.service - Woow EMQX MQTT broker.', stopped),
            '{not json',
            json.dumps({'__REALTIME_TIMESTAMP': '300000000', 'MESSAGE': list(f'bytes {self.PW}'.encode())}),
        ]
        return e2e.parse_journal('\n'.join(lines))

    def test_counts_and_windows(self):
        entries = self.journal()
        values = {'mqtt-password': self.PW, 'wrong-password': 'never-seen-value-1234'}
        everything = e2e.count(entries, [], values)
        self.assertEqual(everything['journal_entries'], 7)
        self.assertEqual(everything['journal_mqtt-password'], 2)
        self.assertEqual(everything['journal_wrong-password'], 0)
        self.assertEqual(everything['authn_crash_lines'], 1)
        self.assertEqual(everything['listener_stops_by_the_unit'], 1)
        self.assertEqual(everything['stops'], 2)
        self.assertEqual(everything['stops_with_listener_stop'], 1)
        self.assertEqual(everything['listener_stop_s_median'], 2.5)
        self.assertEqual(everything['stop_s_max'], 9.0)
        later = e2e.count(entries, [f'x {self.PW}'], values, since_us=int(150 * 1e6))
        self.assertEqual(later['journal_mqtt-password'], 1)  # only the byte-array entry at 300
        self.assertEqual(later['authn_crash_lines'], 0)
        self.assertEqual(later['container_log_mqtt-password'], 1)
        self.assertEqual(later['stops'], 1)

    def test_windows_and_accepted_logins(self):
        lines = [
            entry(100, 'Stopping emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STOPPING),
            entry(104, 'Stopped emqx.service - Woow EMQX MQTT broker.', e2e.MSG_STOPPED),
            entry(108, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(108.1, 'Listener ssl:default on 0.0.0.0:8883 started.'),
            entry(109.5, 'EMQX 5.8.9 is running now!'),
            entry(150, 'Listener tcp:default on 0.0.0.0:1883 stopped.'),
        ]
        entries = e2e.parse_journal('\n'.join(lines))
        stops, starts = e2e.windows(entries)
        self.assertEqual(stops, [[100000000, 104000000]])
        self.assertEqual(starts, [[108000000, 109500000]])
        times = [99.0, 101.5, 103.9, 108.0, 109.0, 120.0]
        self.assertEqual(e2e.classify(times, stops, starts), {'in_stops': 2, 'in_starts': 2, 'elsewhere': 2})
        self.assertEqual(e2e.classify(times, stops, starts, since_us=int(105 * 1e6)),
                         {'in_stops': 0, 'in_starts': 2, 'elsewhere': 1})
        res = e2e.count(entries, [], {}, accepted_at=times)
        self.assertEqual((res['starts'], res['start_window_s_max']), (1, 1.5))
        self.assertEqual((res['probe_accepted_in_stops'], res['probe_accepted_in_starts'],
                          res['probe_accepted_elsewhere']), (2, 2, 2))

    def test_a_listener_started_while_the_broker_is_up_opens_no_start_window(self):
        lines = [
            entry(100, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(101, 'EMQX 5.8.9 is running now!'),
            # app_stop_listeners, then app_listeners_back: the listeners stop and start while the broker is up
            entry(150, 'Listener tcp:default on 0.0.0.0:1883 stopped.'),
            entry(160, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(200, 'Stopping emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STOPPING),
            entry(204, 'Stopped emqx.service - Woow EMQX MQTT broker.', e2e.MSG_STOPPED),
            entry(205, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING),
            entry(208, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(208.4, 'EMQX 5.8.9 is running now!'),
            # the same after a unit start that systemd logs without a catalog ID
            entry(300, 'Starting emqx.service - Woow EMQX MQTT broker...'),
            entry(301, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(301.25, 'EMQX 5.8.9 is running now!'),
        ]
        stops, starts = e2e.windows(e2e.parse_journal('\n'.join(lines)))
        self.assertEqual(stops, [[200000000, 204000000]])
        self.assertEqual(starts, [[100000000, 101000000], [208000000, 208400000], [301000000, 301250000]])

    def test_listener_stop_line(self):
        self.assertTrue(e2e.is_listener_stop_result("[{'tcp:default',ok}]"))
        self.assertTrue(e2e.is_listener_stop_result("[{'tcp:default',ok},"))
        self.assertFalse(e2e.is_listener_stop_result('[]'))
        self.assertFalse(e2e.is_listener_stop_result("[{'tcp:default',{error,timeout}}]"))


class RecordTest(unittest.TestCase):
    def test_rec_scrubs_and_gate_fails(self):
        with tempfile.TemporaryDirectory() as d:
            priv = Path(d) / 'private'
            priv.mkdir()
            e2e.write_private(priv / 'mqtt-password', 'Secret0Value0For0The0Test0123456')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                e2e.main(['rec', '--res', d, '--phase', 'p', '--name', 'n', '--rc', '1',
                          '--detail=-x Secret0Value0For0The0Test0123456', '--private', str(priv)])
            self.assertIn('FAIL [p] n', out.getvalue())
            self.assertNotIn('Secret0Value0', out.getvalue())
            self.assertNotIn('Secret0Value0', (Path(d) / 'checks.jsonl').read_text())
            with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(io.StringIO()):
                e2e.main(['gate', '--res', d, '--phase', 'p'])
            self.assertEqual(cm.exception.code, 1)
            with contextlib.redirect_stdout(io.StringIO()):
                e2e.main(['gate', '--res', d, '--phase', 'other'])

    def test_scrub_and_expect(self):
        with tempfile.TemporaryDirectory() as d:
            priv, res = Path(d) / 'private', Path(d) / 'res'
            priv.mkdir()
            res.mkdir()
            e2e.write_private(priv / 'mqtt-password', 'Another0Secret0Value0Here0987654')
            (res / 'a.log').write_text('line Another0Secret0Value0Here0987654 end\n')
            (res / 'counts.jsonl').write_text(json.dumps({'label': 'L', 'journal_mqtt-password': 0, 'stops': 3}) + '\n')
            with contextlib.redirect_stdout(io.StringIO()):
                e2e.main(['scrub', '--dir', str(res), '--private', str(priv), '--no-podman'])
            self.assertEqual((res / 'a.log').read_text(), 'line *** end\n')
            for key, op, value, code in (('journal_mqtt-password', 'eq', '0', 0), ('stops', 'ge', '4', 1),
                                         ('stops', 'gt', '2', 0)):
                with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(io.StringIO()):
                    e2e.main(['expect', '--file', str(res / 'counts.jsonl'), '--label', 'L', '--key', key, '--op', op,
                              '--value', value])
                self.assertEqual(cm.exception.code, code, key)

    def test_summary_does_not_count_info_records_as_checks(self):
        with tempfile.TemporaryDirectory() as d:
            res = Path(d)
            rows = [{'phase': 'p', 'name': 'a', 'ok': True}, {'phase': 'p', 'name': 'b', 'ok': False},
                    {'phase': 'info', 'name': 'facts', 'ok': True}]
            (res / 'checks.jsonl').write_text(''.join(json.dumps(r) + '\n' for r in rows))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                e2e.main(['summary', '--res', d, '--job', 'j'])
            s = json.loads((res / 'summary.json').read_text())
            self.assertEqual((s['checks'], s['passed'], s['failed'], s['info_records']), (2, 1, 1, 1))
            self.assertEqual(s['failed_checks'], ['b'])
            self.assertIn('1 of 2 checks passed, 1 failed (1 info record(s) besides, not counted as checks).',
                          out.getvalue())


class GuardTest(unittest.TestCase):
    """tests/stop-path-e2e.sh refuses to run anywhere but on a GitHub-hosted runner. An unknown phase is asked for, so
    that even past the guard the script only creates its scratch directories in a temporary directory."""
    SCRIPT = Path(__file__).resolve().parent / 'stop-path-e2e.sh'

    def run_script(self, **runner_env):
        with tempfile.TemporaryDirectory() as d:
            env = {k: v for k, v in os.environ.items() if k not in ('GITHUB_ACTIONS', 'RUNNER_ENVIRONMENT')}
            env.update(E2E_WORK=d, **runner_env)
            r = subprocess.run(['bash', str(self.SCRIPT), 'no-such-phase'], env=env, capture_output=True, text=True,
                               timeout=60)
            return r, sorted(p.name for p in Path(d).iterdir())

    def test_refuses_outside_a_github_hosted_runner(self):
        for runner_env in ({}, {'GITHUB_ACTIONS': 'true'}, {'RUNNER_ENVIRONMENT': 'github-hosted'},
                           {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'self-hosted'}):
            r, created = self.run_script(**runner_env)
            self.assertEqual(r.returncode, 2, runner_env)
            self.assertIn('for a throwaway GitHub-hosted runner only', r.stderr, runner_env)
            self.assertIn('nothing was done', r.stderr, runner_env)
            self.assertEqual(created, [], runner_env)

    def test_goes_on_on_a_github_hosted_runner(self):
        r, created = self.run_script(GITHUB_ACTIONS='true', RUNNER_ENVIRONMENT='github-hosted')
        self.assertEqual(r.returncode, 2)
        self.assertIn('unknown phase no-such-phase', r.stderr)
        self.assertNotIn('GitHub-hosted runner only', r.stderr)
        self.assertEqual(created, ['private', 'results'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
