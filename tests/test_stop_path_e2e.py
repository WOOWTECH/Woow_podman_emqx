#!/usr/bin/env python3
"""tests/test_stop_path_e2e.py: unit tests of tests/stop_path_e2e.py (the helpers of the stop-path run under load).

The MQTT clients are tested against a stand-in broker in this process (threads, a loopback port); nothing else is
started and nothing outside a temporary directory is written. The guard of tests/stop-path-e2e.sh is tested with an
unknown phase, so that even past the guard the script only creates its scratch directories in a temporary directory.

  python3 tests/test_stop_path_e2e.py
"""
import contextlib
import http.server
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


class SessionBroker(StandInBroker):
    """The stand-in broker with what the session helpers need, on exact topics only: SUBSCRIBE (SUBACK), PUBLISH at
    QoS 1 (PUBACK), retained messages (kept across a restart, like EMQX's disc retainer), sessions of clients that
    connect with clean session off (subscriptions kept and QoS 1 messages queued while they are offline; a restart
    drops them, like EMQX 5.8.9's in-memory sessions)."""

    def __init__(self, user, password):
        self.retained, self.sessions, self.online = {}, {}, {}
        super().__init__(user, password)

    def restart(self, down_s):
        with self.lock:
            self.sessions.clear()
        with contextlib.suppress(OSError):
            self.sock.shutdown(socket.SHUT_RDWR)  # wakes the accept loop (no client connects here), freeing the port
        super().restart(down_s)

    @staticmethod
    def parse_connect_full(pkt):
        def s(buf, i):
            n = int.from_bytes(buf[i:i + 2], 'big')
            return buf[i + 2:i + 2 + n].decode(), i + 2 + n
        _, i = s(pkt, 0)
        flags = pkt[i + 1]
        client_id, i = s(pkt, i + 4)
        user = password = None
        if flags & 0x80:
            user, i = s(pkt, i)
        if flags & 0x40:
            password, i = s(pkt, i)
        return client_id, bool(flags & 0x02), user, password

    @staticmethod
    def publish(conn, topic, payload, retain):
        body = e2e.mqtt_str(topic) + (7).to_bytes(2, 'big') + payload
        conn.sendall(bytes([0x32 | (0x01 if retain else 0x00)]) + e2e.remaining_length(len(body)) + body)

    def serve(self, conn):
        client_id = clean = None
        try:
            while True:
                head, body = e2e.read_packet(conn)
                kind = head & 0xF0
                if kind == 0x10:
                    client_id, clean, user, password = self.parse_connect_full(body)
                    if (user, password) != (self.user, self.password):
                        conn.sendall(bytes([0x20, 0x02, 0x00, 4 if user else 5]))
                        return
                    with self.lock:
                        session = self.sessions.pop(client_id, None) if clean else self.sessions.get(client_id)
                        present = session is not None
                        if session is None:
                            session = {'subs': set(), 'queue': []}
                            if not clean:
                                self.sessions[client_id] = session
                        self.online[client_id] = (conn, session)
                        queued, session['queue'] = session['queue'], []
                    conn.sendall(bytes([0x20, 0x02, 0x01 if present else 0x00, 0x00]))
                    for topic, payload in queued:
                        self.publish(conn, topic, payload, False)
                elif kind == 0x80:
                    pid, topic_len = body[:2], int.from_bytes(body[2:4], 'big')
                    topic = body[4:4 + topic_len].decode()
                    with self.lock:
                        self.online[client_id][1]['subs'].add(topic)
                        retained = self.retained.get(topic)
                    conn.sendall(bytes([0x90, 0x03]) + pid + bytes([1]))
                    if retained is not None:
                        self.publish(conn, topic, retained, True)
                elif kind == 0x30:
                    msg = e2e.parse_publish(head, body)
                    payload = msg['payload'].encode()
                    with self.lock:
                        if msg['retain']:
                            self.retained[msg['topic']] = payload
                        online = [c for cid, (c, sess) in self.online.items()
                                  if cid != client_id and msg['topic'] in sess['subs']]
                        for cid, sess in self.sessions.items():
                            if cid not in self.online and msg['topic'] in sess['subs']:
                                sess['queue'].append((msg['topic'], payload))
                    conn.sendall(bytes([0x40, 0x02]) + msg['pid'].to_bytes(2, 'big'))
                    for c in online:
                        self.publish(c, msg['topic'], payload, False)
                elif kind == 0xC0:
                    conn.sendall(bytes([0xD0, 0x00]))
                elif kind == 0xE0:
                    return
        except (OSError, ConnectionError):
            return
        finally:
            with self.lock:
                if client_id is not None and self.online.get(client_id, (None,))[0] is conn:
                    del self.online[client_id]
            conn.close()


class SessionTest(unittest.TestCase):
    """retain-set / retain-check and session-create / session-publish / session-check against SessionBroker."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        e2e.write_private(self.dir / 'mqtt-password', 'Pkg0User0Password0For0The0Tests1')
        self.broker = SessionBroker('woow', 'Pkg0User0Password0For0The0Tests1')

    def tearDown(self):
        self.broker.close()
        self.tmp.cleanup()

    def run_cmd(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            try:
                e2e.main([args[0], '--dir', str(self.dir), '--user', 'woow', '--port', str(self.broker.port),
                          '--wait', '1', *args[1:]])
                code = 0
            except SystemExit as err:
                code = err.code
        self.assertNotIn('Pkg0User0Password', out.getvalue())
        return code, out.getvalue()

    def test_retained_message(self):
        self.assertEqual(self.run_cmd('retain-set', '--topic', 'woow/e2e/retained', '--payload', 'kept-1')[0], 0)
        code, out = self.run_cmd('retain-check', '--topic', 'woow/e2e/retained', '--payload', 'kept-1')
        self.assertEqual(code, 0, out)
        self.assertIn('intact', out)
        code, out = self.run_cmd('retain-check', '--topic', 'woow/e2e/retained', '--payload', 'other')
        self.assertEqual(code, 1, out)
        self.assertIn('changed', out)
        code, out = self.run_cmd('retain-check', '--topic', 'woow/e2e/nothing', '--payload', 'kept-1')
        self.assertEqual(code, 1, out)
        self.assertIn('no retained message', out)
        self.broker.restart(0.2)
        self.assertEqual(self.run_cmd('retain-check', '--topic', 'woow/e2e/retained', '--payload', 'kept-1')[0], 0)

    def test_persistent_session(self):
        sess = ('--client-id', 'e2e-session-0', '--topic', 'woow/e2e/session')
        code, out = self.run_cmd('session-create', *sess)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.run_cmd('session-publish', '--topic', 'woow/e2e/session', '--payload', 'queued-1')[0], 0)
        code, out = self.run_cmd('session-check', *sess, '--payload', 'queued-1')
        self.assertEqual(code, 0, out)
        self.assertIn('session present yes, the queued message delivered', out)
        # the message was delivered once: a second look finds the session, not the message
        code, out = self.run_cmd('session-check', *sess, '--payload', 'queued-1')
        self.assertEqual(code, 1, out)
        self.assertIn('session present yes, the queued message not delivered', out)
        # an older message queued on the same topic does not hide the one looked for
        for payload in ('older', 'queued-3'):
            self.assertEqual(self.run_cmd('session-publish', '--topic', 'woow/e2e/session', '--payload', payload)[0], 0)
        code, out = self.run_cmd('session-check', *sess, '--payload', 'queued-3')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.run_cmd('session-publish', '--topic', 'woow/e2e/session', '--payload', 'queued-2')[0], 0)
        self.broker.restart(0.2)
        code, out = self.run_cmd('session-check', *sess, '--payload', 'queued-2')
        self.assertEqual(code, 1, out)
        self.assertIn('session present no', out)

    def test_wrong_password_is_an_error(self):
        e2e.write_private(self.dir / 'mqtt-password', 'not-the-password')
        with self.assertRaises(ConnectionError):
            e2e.main(['retain-set', '--dir', str(self.dir), '--user', 'woow', '--port', str(self.broker.port),
                      '--topic', 'woow/e2e/retained', '--payload', 'x'])


class ClientsBackTest(unittest.TestCase):
    def test_every_package_client_logged_in_after(self):
        with tempfile.TemporaryDirectory() as d:
            status = Path(d) / 'status.json'

            def write(last):
                clients = [{'kind': 'churn', 'id': f'e2e-churn-{i}', 'last_ok': last[i]} for i in range(2)]
                clients += [{'kind': 'hold', 'id': 'e2e-hold-0', 'last_ok': last[2]},
                            {'kind': 'anonymous', 'id': 'e2e-anonymous-0', 'last_ok': None}]
                status.write_text(json.dumps({'clients': clients}))

            for last, code, text in (([12.0, 13.0, 14.0], 0, '3 of 3 package clients logged in after 10.0'),
                                     ([12.0, 9.0, 14.0], 1, '(not yet: e2e-churn-1)'),
                                     ([12.0, 13.0, None], 1, '2 of 3')):
                write(last)
                out = io.StringIO()
                with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(out):
                    e2e.main(['clients-back', '--file', str(status), '--after', '10'])
                self.assertEqual(cm.exception.code, code, last)
                self.assertIn(text, out.getvalue())


class DashboardTest(unittest.TestCase):
    def test_login(self):
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                good = self.path == '/api/v5/login' and body == {'username': 'admin', 'password': 'Dash0Pw0For0Test'}
                reply = json.dumps({'token': 'tok-0123456789'} if good else {'code': 'BAD_USERNAME_OR_PWD'}).encode()
                self.send_response(200 if good else 401)
                self.send_header('Content-Length', str(len(reply)))
                self.end_headers()
                self.wfile.write(reply)

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as d:
                for password, code, text in (('Dash0Pw0For0Test', 0, 'HTTP 200, token received'),
                                             ('wrong', 1, 'HTTP 401, token missing')):
                    e2e.write_private(Path(d) / 'dashboard-password', password)
                    out = io.StringIO()
                    with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(out):
                        e2e.main(['dashboard', '--dir', d, '--url', f'http://127.0.0.1:{server.server_port}/'])
                    self.assertEqual(cm.exception.code, code)
                    self.assertIn(text, out.getvalue())
                    self.assertNotIn('tok-0123456789', out.getvalue())
                out = io.StringIO()
                with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(out):
                    e2e.main(['dashboard', '--dir', d, '--url', 'http://127.0.0.1:9/'])
                self.assertEqual(cm.exception.code, 1)
                self.assertIn('failed', out.getvalue())
        finally:
            server.shutdown()
            server.server_close()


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
            # accepted_at is kept to the millisecond (rounded): a login accepted within half a millisecond of the door's
            # opening can round to just before it
            self.assertTrue(all(door - 0.001 <= x <= door_closed + 0.1 for x in accepted), (door, door_closed, accepted))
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
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                e2e.main(['gap', '--file', str(status), '--from', str(before), '--to', str(before + 3), '--start'])
            began = float(out.getvalue())
            self.assertTrue(before - 0.5 <= began <= before + 0.5, (before, began))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                e2e.main(['gap', '--file', str(status), '--from', '1', '--to', '2', '--start'])
            self.assertEqual(out.getvalue(), '\n')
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

    def test_gated_starts(self):
        gate = e2e.GATE_OPENED + ' of woow-emqx 3 s after the start: tcp:default ssl:default'
        lines = [
            entry(100, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING),
            # the dashboard's listener starts while the broker boots, the MQTT listeners do not (the gate)
            entry(101, 'Listener http:dashboard on :18083 started.'),
            entry(102, 'EMQX 5.8.9 is running now!'),
            entry(102.5, 'listener-gate: waiting until authentication and authorization of woow-emqx are ready'),
            entry(103.0, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(103.1, 'Listener ssl:default on 0.0.0.0:8883 started.'),
            entry(103.2, gate),
            entry(200, 'Stopping emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STOPPING),
            entry(204, 'Stopped emqx.service - Woow EMQX MQTT broker.', e2e.MSG_STOPPED),
            entry(205, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING),
            entry(206, 'Listener http:dashboard on :18083 started.'),
            entry(207, 'EMQX 5.8.9 is running now!'),
            entry(208, 'listener-gate: ERROR: the MQTT listeners of woow-emqx were not opened within 1 s'),
            # a start of the old unit: the listeners start while the broker boots
            entry(300, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING),
            entry(301, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(301.3, 'EMQX 5.8.9 is running now!'),
        ]
        entries = e2e.parse_journal('\n'.join(lines))
        stops, starts = e2e.windows(entries)
        self.assertEqual(starts, [[301000000, 301300000]])
        res = e2e.count(entries, [], {}, accepted_at=[103.5, 150.0, 301.1])
        self.assertEqual((res['starts'], res['gate_opens'], res['gate_errors']), (1, 1, 1))
        self.assertEqual(res['mqtt_listener_starts'], 3)  # the dashboard's listener is none of them
        self.assertEqual((res['gate_open_after_s_median'], res['gate_open_after_s_max']), (1.2, 1.2))
        self.assertEqual((res['probe_accepted_in_starts'], res['probe_accepted_elsewhere'],
                          res['probe_accepted_total']), (1, 2, 3))
        later = e2e.count(entries, [], {}, accepted_at=[103.5, 150.0, 301.1], since_us=int(199 * 1e6))
        self.assertEqual((later['gate_opens'], later['gate_errors'], later['probe_accepted_total']), (0, 1, 1))

    def test_balance(self):
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / 'counts.jsonl'
            for row, code in (({'stops': 3, 'starts': 1, 'gate_opens': 2, 'gate_errors': 0}, 0),
                              ({'stops': 3, 'starts': 1, 'gate_opens': 1, 'gate_errors': 0}, 1),
                              ({'stops': 2, 'starts': 0, 'gate_opens': 2, 'gate_errors': 1}, 1)):
                f.write_text(json.dumps({'label': 'L', **row}) + '\n')
                with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(io.StringIO()):
                    e2e.main(['balance', '--file', str(f), '--label', 'L'])
                self.assertEqual(cm.exception.code, code, row)

    def test_listener_stop_line(self):
        self.assertTrue(e2e.is_listener_stop_result("[{'tcp:default',ok}]"))
        self.assertTrue(e2e.is_listener_stop_result("[{'tcp:default',ok},"))
        self.assertFalse(e2e.is_listener_stop_result('[]'))
        self.assertFalse(e2e.is_listener_stop_result("[{'tcp:default',{error,timeout}}]"))


class GateWindowTest(unittest.TestCase):
    """The moment between the start gate's open and the unit's 'Started', the SIGTERM hook's lines, the capture of a
    container log, and the stops right after the open (phase stop-after-open)."""
    PW = 'Z1xC2vB3nM4aS5dF6gH7jK8lQ9wE0rT1'

    def journal(self):
        started = e2e.MSG_STARTED
        lines = [
            entry(100, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING),
            entry(101, 'Listener http:dashboard on :18083 started.'),
            entry(102, 'EMQX 5.8.9 is running now!'),
            entry(103.0, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(103.1, 'Listener ssl:default on 0.0.0.0:8883 started.'),
            entry(103.4, e2e.GATE_OPENED + ' of woow-emqx 3 s after the start: tcp:default ssl:default'),
            entry(103.65, 'Started emqx.service - Woow EMQX MQTT broker.', started),
            # a start that a stop ends while the unit still activates, after the open (the SIGTERM hook speaks)
            entry(200, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING),
            entry(202, 'EMQX 5.8.9 is running now!'),
            entry(203, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(203.2, e2e.GATE_OPENED + ' of woow-emqx 3 s after the start: tcp:default'),
            entry(205, 'Stopping emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STOPPING),
            entry(205.01, e2e.HOOK_STOPPED + " before the broker's own shutdown: {stopped,[{'tcp:default',ok}]}"),
            entry(205.02, '2026-12-28T00:00:05.020000+00:00 received_terminate_signal, shutting down now.'),
            entry(207, 'Stopped emqx.service - Woow EMQX MQTT broker.', e2e.MSG_STOPPED),
            # a start of a unit without the gate: listeners before 'is running now!', no gate window
            entry(300, 'Starting emqx.service - Woow EMQX MQTT broker...'),
            entry(301, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(301.3, 'EMQX 5.8.9 is running now!'),
            entry(301.5, 'Started emqx.service - Woow EMQX MQTT broker.'),
            # a reopen while the broker is up and the unit active (app_listeners_back), then a stop: no window either
            entry(400, 'Listener tcp:default on 0.0.0.0:1883 started.'),
            entry(410, 'Stopping emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STOPPING),
        ]
        return e2e.parse_journal('\n'.join(lines))

    def test_gate_windows(self):
        windows, stopped = e2e.gate_windows(self.journal())
        self.assertEqual(windows, [0.65])
        self.assertEqual(stopped, 1)
        res = e2e.count(self.journal(), [], {})
        self.assertEqual((res['gate_windows'], res['gate_window_s_median'], res['gate_window_s_max'],
                          res['gate_opens_then_stopped']), (1, 0.65, 0.65, 1))
        self.assertEqual(res['hook_stops'], 1)
        self.assertEqual(res['first_hook_us'], 205010000)
        self.assertEqual((res['terminate_lines'], res['hook_before_terminate']), (1, 1))
        self.assertIsNone(res['container_log_hook_before_terminate'])  # no container log given
        self.assertEqual(e2e.hook_first(['received_terminate_signal, shutting down now.',
                                         e2e.HOOK_STOPPED + ': {stopped,[]}']), 0)
        self.assertIsNone(e2e.hook_first([e2e.HOOK_STOPPED + ': {stopped,[]}']))
        self.assertEqual(res['first_mqtt_listener_us'], 103000000)
        later = e2e.count(self.journal(), [], {}, since_us=int(150 * 1e6))
        self.assertEqual((later['gate_windows'], later['gate_opens_then_stopped'], later['first_mqtt_listener_us']),
                         (0, 1, 203000000))

    def test_a_stop_while_activating_without_a_stopping_message(self):
        # systemd logs no 'Stopping' for a stop of a unit that is still activating: the open counts as stopped at the
        # unit's 'Failed with result', its 'Stopped', or the next 'Starting'
        for end in (entry(205.5, "emqx.service: Failed with result 'signal'."),
                    entry(205.6, 'Stopped emqx.service - Woow EMQX MQTT broker.', e2e.MSG_STOPPED),
                    entry(300, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING)):
            lines = [
                entry(200, 'Starting emqx.service - Woow EMQX MQTT broker...', e2e.MSG_STARTING),
                entry(202, 'EMQX 5.8.9 is running now!'),
                entry(203, 'Listener tcp:default on 0.0.0.0:1883 started.'),
                entry(204.996, e2e.HOOK_STOPPED + " before the broker's own shutdown: {stopped,[{'tcp:default',ok}]}"),
                end,
            ]
            res = e2e.count(e2e.parse_journal('\n'.join(lines)), [], {})
            self.assertEqual((res['hook_stops'], res['first_hook_us'], res['gate_windows'],
                              res['gate_opens_then_stopped']), (1, 204996000, 0, 1), end)

    def test_count_reads_a_container_log_capture(self):
        with tempfile.TemporaryDirectory() as d:
            priv = Path(d) / 'private'
            priv.mkdir()
            e2e.write_private(priv / 'mqtt-password', self.PW)
            cap = Path(d) / 'cap.log'
            cap.write_text('EMQX 5.8.9 is running now!\n'
                           f'[error] failed_call: {{emqx_authn_chains,authenticate,[#{{password => <<"{self.PW}">>}}]}}\n'
                           + e2e.HOOK_STOPPED + ' before the broker\'s own shutdown: {stopped,[]}\n')
            out = Path(d) / 'counts.jsonl'
            calls = []
            real_run = e2e.subprocess.run

            def fake_run(cmd, **kw):
                calls.append(cmd[:2])
                if cmd[:2] == ['journalctl', '--user']:
                    return subprocess.CompletedProcess(cmd, 0, stdout='', stderr='')
                raise AssertionError(f'unexpected command {cmd}')
            e2e.subprocess.run = fake_run
            try:
                with contextlib.redirect_stdout(io.StringIO()) as printed:
                    e2e.main(['count', '--label', 'L', '--dir', str(priv), '--out', str(out), '--container-log', str(cap)])
            finally:
                e2e.subprocess.run = real_run
            row = json.loads(out.read_text())
            self.assertEqual((row['container_log_mqtt-password'], row['container_log_running_now'],
                              row['container_log_hook_stops'], row['container_log_lines']), (1, 1, 1, 3))
            self.assertNotIn(['podman', 'logs'], calls)  # the capture, not the current container
            self.assertNotIn(self.PW, printed.getvalue())

    def rows(self, d, fixed_leak=0, hook=1, state='activating/start-post', opened=True, rc=0, gone=1):
        counts, timing = Path(d) / 'counts.jsonl', Path(d) / 'timing.jsonl'
        c, t = [], []
        for i, (variant, leak, hooks) in enumerate((('before', 3, 0), ('before', 0, 0), ('fixed', fixed_leak, hook))):
            label = f'{variant}-{i}'
            c.append({'label': 'stop-after-open-' + label, 'journal_mqtt-password': leak,
                      'container_log_mqtt-password': leak, 'authn_crash_lines': leak, 'probe_accepted_total': 0,
                      'hook_stops': hooks, 'gate_opens': 1, 'container_log_running_now': 1,
                      'first_hook_us': int((1001.012 + i * 100) * 1e6) if hooks else None, 'terminate_lines': 1,
                      'hook_before_terminate': 1 if hooks else None,
                      'container_log_hook_before_terminate': 1 if hooks else None,
                      'first_mqtt_listener_us': int((1000 + i * 100) * 1e6) if opened else None})
            t.append({'label': label, 'variant': variant, 'offset_s': 0.5, 't0': 995 + i * 100,
                      't_seen': 1000.4 + i * 100, 't_stop': 1001 + i * 100, 't_end': 1002.75 + i * 100,
                      'state_at_stop': state, 'rc': rc, 'state_after': 'failed/failed, result signal',
                      'container_gone': gone})
        counts.write_text(''.join(json.dumps(r) + '\n' for r in c))
        timing.write_text(''.join(json.dumps(r) + '\n' for r in t))
        return str(counts), str(timing)

    def window(self, counts, timing, variant, check):
        with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(io.StringIO()) as out:
            e2e.main(['window', '--counts', counts, '--timing', timing, '--variant', variant, '--check', check])
        return cm.exception.code, out.getvalue()

    def test_window_rows(self):
        with tempfile.TemporaryDirectory() as d:
            counts, timing = self.rows(d)
            rows = e2e.window_rows(e2e.load_jsonl(counts), e2e.load_jsonl(timing), 'before')
            self.assertEqual([r['label'] for r in rows], ['before-0', 'before-1'])
            self.assertEqual((rows[0]['stop_after_open_s'], rows[0]['stop_s'], rows[0]['in_window']), (1.0, 1.75, 1))
            self.assertIsNone(rows[0]['hook_after_stop_s'])  # no hook line in the before variant
            rows = e2e.window_rows(e2e.load_jsonl(counts), e2e.load_jsonl(timing), 'fixed')
            self.assertEqual(rows[0]['hook_after_stop_s'], 0.012)

    def test_window_checks(self):
        with tempfile.TemporaryDirectory() as d:
            counts, timing = self.rows(d)
            for variant, check, code in (('before', 'reproduced', 0), ('before', 'hook-none', 0),
                                         ('before', 'in-window', 0), ('before', 'stopped', 0),
                                         ('before', 'container-log', 0), ('fixed', 'clean', 0),
                                         ('fixed', 'hook-each', 0), ('fixed', 'reproduced', 1),
                                         ('before', 'clean', 1), ('before', 'hook-each', 1), ('nothing', 'clean', 1),
                                         ('before', 'sigterm-reached', 0), ('fixed', 'sigterm-reached', 0),
                                         ('fixed', 'hook-first', 0), ('before', 'hook-first', 1)):
                self.assertEqual(self.window(counts, timing, variant, check)[0], code, (variant, check))
            code, out = self.window(counts, timing, 'before', 'reproduced')
            self.assertIn('3 journal entries and 3 container log lines with the MQTT password; the journal had them in 1 of 2 stops', out)

    def test_window_checks_fail_on_what_they_guard(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.window(*self.rows(d, fixed_leak=1), 'fixed', 'clean')[0], 1)
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.window(*self.rows(d, hook=0), 'fixed', 'hook-each')[0], 1)
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.window(*self.rows(d, state='active/running'), 'fixed', 'in-window')[0], 1)
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.window(*self.rows(d, opened=False), 'fixed', 'in-window')[0], 1)
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.window(*self.rows(d, rc=1), 'fixed', 'stopped')[0], 1)
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.window(*self.rows(d, gone=0), 'fixed', 'stopped')[0], 1)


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
