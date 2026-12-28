#!/usr/bin/env python3
"""tests/stop_path_e2e.py: helpers of tests/stop-path-e2e.sh, which runs emqx.service's stop path under MQTT load on a
throwaway GitHub-hosted runner (.github/workflows/stop-path-e2e.yml). Standard library only.

  secrets --dir D               generate the package's three secrets and a wrong password for a probe, print
                                ::add-mask:: for each of them (line by line) before anything uses them, create the
                                podman secrets (install.sh keeps existing ones) and keep copies in 0600 files of D
  mask NAME...                  ::add-mask:: every line of these podman secrets (install.sh derives or creates them)
  clients --dir D --user U ...  MQTT 3.1.1 clients that keep reconnecting the way devices do, until a stop file appears:
                                6 that log in and disconnect at once, 2 that stay connected and log in again when the
                                broker drops them (all as the package's MQTT user), and two probes, one with a wrong
                                password and one without credentials; their counters go to a status file
  status --file F --key K       print one counter of the status file
  gap --file F --from T --to T  the longest pause between two logins of the package clients that overlaps that time
  count --label L --dir D ...   count, in-process, the emqx.service journal entries since --since (all without it) and
                                the lines of the current container log (or of --container-log, a capture of a container
                                that is gone) that hold a generated value, the crash lines of the authentication hook,
                                the listener stops of the unit and of the gate's SIGTERM hook, the stop durations, the
                                accepted probe logins by window (stopping, starting, elsewhere) and how long after the
                                gate's open systemd marked the unit active; counts only
  window --counts F --timing F --variant V [--check C]   the stops right after the gate's open of one variant
                                (phase stop-after-open): one line per stop and the totals; a check over them
  expect --file F --label L --key K --op OP --value N   compare a recorded count (eq, le, ge, gt)
  clients-back --file F --after T   every package client (6 that churn, 2 that hold) logged in after T
  dashboard --dir D --url U     log in to the dashboard API as admin with the generated password (HTTP 200, a token)
  retain-set / retain-check     publish a retained QoS 1 message as the package user / read it back with a new client
  session-create / session-publish / session-check   a persistent session (clean session off, QoS 1 subscription),
                                a QoS 1 message queued for it while it is offline, and whether it is still there
  rec / gate                    record a check / fail when a phase has a failed check
  scrub --dir D --private P     replace every generated value (each line of a multi-line one) in the files of D
  summary --res D               summary.json and the job summary

Nothing secret is printed: values are compared in-process, only counts leave this script.
"""
import argparse
import contextlib
import json
import os
import re
import secrets
import socket
import statistics
import string
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

ALNUM = string.ascii_letters + string.digits
# private file -> the podman secret it becomes (None: only the probe uses it)
PRIVATE_FILES = {'mqtt-password': 'woow-emqx-mqtt-password', 'dashboard-password': 'woow-emqx-dashboard-password',
                 'node-cookie': 'woow-emqx-node-cookie', 'wrong-password': None}
# podman secrets install.sh derives or creates itself (masked after an install, line by line)
DERIVED_SECRETS = ('woow-emqx-mqtt-bootstrap', 'woow-emqx-ngrok-authtoken')
# systemd catalog message IDs: unit starting / stopping / stopped
MSG_STARTING = '7d4958e842da4a758f6c1cdc7b36dcc5'
MSG_STOPPING = 'de5b426a63be47a7b6ac3eaac82e2f6f'
MSG_STOPPED = '9d1aaa27d60140bd96365438aad20286'
UNIT_DESCRIPTION = 'Woow EMQX MQTT broker'
PROBES = ('wrong-password', 'anonymous')
# what EMQX prints when it starts an MQTT listener (the dashboard's http:dashboard listener is not one)
MQTT_LISTENER_STARTED = re.compile(r'^Listener (tcp|ssl|ws|wss|quic):\S+ on .* started\.$')
# what config/listener-gate.sh prints (emqx.service's ExecStartPost=)
GATE_OPENED = 'listener-gate: authentication and authorization are ready: opened the MQTT listeners'
GATE_ERROR = 'listener-gate: ERROR:'
# what the gate's SIGTERM hook prints inside the broker (the container log) when it stopped running listeners
HOOK_STOPPED = 'listener-gate: SIGTERM while the MQTT listeners ran: stopped them'
# what EMQX 5.8.9's own SIGTERM handler prints before it starts the shutdown (emqx_machine_signal_handler)
EMQX_TERMINATE = 'received_terminate_signal'
# systemd catalog message ID: unit started (the start job is done: the unit is active)
MSG_STARTED = '39f53479d3a045ac8e11786248231fbf'
ACCEPTED_AT_CAP = 5000


def write_private(path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f:
        f.write(value)


def read_private(path):
    return Path(path).read_text().strip('\n')


def mask_lines(value):
    """::add-mask:: commands for a value, one per line (the runner masks one line per command)."""
    out = []
    for line in value.splitlines():
        for variant in (line.rstrip('\r'), line.strip()):
            cmd = f'::add-mask::{variant}'
            if variant and cmd not in out:
                out.append(cmd)
    return out


def gen(n=32):
    return ''.join(secrets.choice(ALNUM) for _ in range(n))


# ---- secrets / mask ----------------------------------------------------------------------------------------------
def cmd_secrets(a):
    d = Path(a.dir)
    d.mkdir(mode=0o700, parents=True, exist_ok=True)
    values = {name: gen() for name in PRIVATE_FILES}
    for v in values.values():
        for line in mask_lines(v):
            print(line, flush=True)
    created = 0
    for fname, secret in PRIVATE_FILES.items():
        write_private(d / fname, values[fname])
        if secret and not a.no_podman:
            subprocess.run(['podman', 'secret', 'create', '--label', 'io.woowtech.app=emqx', secret, '-'],
                           input=values[fname].encode(), check=True, stdout=subprocess.DEVNULL)
            created += 1
    print(f'generated and masked {len(values)} values; created {created} podman secrets')


def podman_secret(name):
    r = subprocess.run(['podman', 'secret', 'inspect', '--showsecret', '--format', '{{.SecretData}}', name],
                       capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None


def cmd_mask(a):
    for name in a.names:
        value = podman_secret(name)
        if value is None:
            print(f'{name}: no such secret')
            continue
        lines = mask_lines(value)
        for line in lines:
            print(line, flush=True)
        print(f'{name}: {len(lines)} mask command(s)')


# ---- MQTT clients ------------------------------------------------------------------------------------------------
def remaining_length(n):
    out = bytearray()
    while True:
        b, n = n % 128, n // 128
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def connect_packet(client_id, user=None, password=None, keepalive=30, clean=True):
    def s(b):
        return len(b).to_bytes(2, 'big') + b
    flags = 0x02 if clean else 0x00  # clean session
    payload = s(client_id.encode())
    if user is not None:
        flags |= 0x80
        payload += s(user.encode())
        if password is not None:
            flags |= 0x40
            payload += s(password.encode())
    body = s(b'MQTT') + bytes([4, flags]) + keepalive.to_bytes(2, 'big') + payload
    return bytes([0x10]) + remaining_length(len(body)) + body


DISCONNECT = bytes([0xE0, 0x00])
PINGREQ = bytes([0xC0, 0x00])


def recv_exact(sock, n):
    buf = b''
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError('closed by the broker')
        buf += chunk
    return buf


def read_connack(sock):
    pkt = recv_exact(sock, 4)
    if pkt[0] != 0x20 or pkt[1] != 0x02:
        raise ConnectionError('not a CONNACK')
    return pkt[3]


def mqtt_str(text):
    b = text.encode()
    return len(b).to_bytes(2, 'big') + b


def publish_packet(topic, payload, pid, retain=False):
    """PUBLISH at QoS 1."""
    body = mqtt_str(topic) + pid.to_bytes(2, 'big') + payload.encode()
    return bytes([0x32 | (0x01 if retain else 0x00)]) + remaining_length(len(body)) + body


def subscribe_packet(topic, pid):
    """SUBSCRIBE to one topic at QoS 1."""
    body = pid.to_bytes(2, 'big') + mqtt_str(topic) + bytes([1])
    return bytes([0x82]) + remaining_length(len(body)) + body


def read_packet(sock):
    """One MQTT packet: (first byte, body)."""
    head = recv_exact(sock, 1)[0]
    mult, length = 1, 0
    while True:
        b = recv_exact(sock, 1)[0]
        length += (b & 0x7F) * mult
        mult *= 128
        if not b & 0x80:
            break
    return head, (recv_exact(sock, length) if length else b'')


def parse_publish(head, body):
    qos = (head >> 1) & 0x03
    n = int.from_bytes(body[:2], 'big')
    i, pid = 2 + n, None
    if qos:
        pid = int.from_bytes(body[i:i + 2], 'big')
        i += 2
    return {'topic': body[2:2 + n].decode('utf-8', 'replace'), 'qos': qos, 'retain': bool(head & 0x01), 'pid': pid,
            'payload': body[i:].decode('utf-8', 'replace')}


class MqttSession:
    """One MQTT 3.1.1 connection of the package user (QoS 1): connect, subscribe, publish, wait for a message."""

    def __init__(self, host, port, client_id, user, password, clean=True, timeout=10):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        self.sock.sendall(connect_packet(client_id, user, password, clean=clean))
        pkt = recv_exact(self.sock, 4)
        if pkt[0] != 0x20 or pkt[1] != 0x02:
            raise ConnectionError('not a CONNACK')
        if pkt[3] != 0:
            self.sock.close()
            raise ConnectionError(f'CONNACK return code {pkt[3]}')
        self.session_present = bool(pkt[2] & 0x01)
        self.pid, self.messages = 0, []

    def _next(self):
        self.pid = self.pid % 65535 + 1
        return self.pid

    def _until(self, want, deadline):
        """Read packets until want(head, body) is true or the deadline passes; keep (and acknowledge) every PUBLISH."""
        while time.time() < deadline:
            self.sock.settimeout(max(0.05, deadline - time.time()))
            try:
                head, body = read_packet(self.sock)
            except socket.timeout:
                return None
            if head & 0xF0 == 0x30:
                msg = parse_publish(head, body)
                self.messages.append(msg)
                if msg['qos'] == 1:
                    self.sock.sendall(bytes([0x40, 0x02]) + msg['pid'].to_bytes(2, 'big'))
            if want(head, body):
                return head, body
        return None

    def subscribe(self, topic, wait=10):
        pid = self._next()
        self.sock.sendall(subscribe_packet(topic, pid))
        got = self._until(lambda h, b: h == 0x90 and int.from_bytes(b[:2], 'big') == pid, time.time() + wait)
        if got is None:
            raise ConnectionError('no SUBACK')
        if got[1][2] == 0x80:
            raise ConnectionError('subscription refused')

    def publish(self, topic, payload, retain=False, wait=10):
        pid = self._next()
        self.sock.sendall(publish_packet(topic, payload, pid, retain))
        if self._until(lambda h, b: h == 0x40 and int.from_bytes(b[:2], 'big') == pid, time.time() + wait) is None:
            raise ConnectionError('no PUBACK')

    def wait_message(self, topic, wait, payload=None):
        """The first message on the topic (with that payload, when given; one already received counts), or None."""
        def found():
            return next((m for m in self.messages if m['topic'] == topic and payload in (None, m['payload'])), None)
        if found() is None:
            self._until(lambda h, b: found() is not None, time.time() + wait)
        return found()

    def close(self):
        with contextlib.suppress(OSError):
            self.sock.sendall(DISCONNECT)
        self.sock.close()


class Fleet:
    """The package user's clients (churn and hold) and two probes; counters behind a lock, a status file."""

    def __init__(self, host, port, user, password, wrong, status, stop, churn=6, hold=2, gap=0.5, probe_pause=0.05):
        self.host, self.port = host, port
        self.status, self.stop, self.gap, self.probe_pause = Path(status), Path(stop), gap, probe_pause
        self.lock = threading.Lock()
        self.clients = [self._client('churn', i, user, password) for i in range(churn)]
        self.clients += [self._client('hold', i, user, password) for i in range(hold)]
        self.clients += [self._client('wrong-password', 0, user, wrong), self._client('anonymous', 0, None, None)]
        self.last_ok = None
        self.gaps = []

    @staticmethod
    def _client(kind, i, user, password):
        return {'kind': kind, 'id': f'e2e-{kind}-{i}', 'packet': connect_packet(f'e2e-{kind}-{i}', user, password),
                'attempts': 0, 'ok': 0, 'refused': {}, 'errors': 0, 'drops': 0, 'last_ok': None, 'accepted_at': []}

    def stopped(self):
        return self.stop.exists()

    def _ok(self, c):
        now = time.time()
        with self.lock:
            c['ok'] += 1
            c['last_ok'] = now
            if c['kind'] in PROBES and len(c['accepted_at']) < ACCEPTED_AT_CAP:
                c['accepted_at'].append(round(now, 3))  # when a login that must fail was accepted
            if c['kind'] in ('churn', 'hold'):
                if self.last_ok is not None and now - self.last_ok > self.gap:
                    self.gaps.append([round(self.last_ok, 3), round(now, 3)])
                self.last_ok = now

    def _count(self, c, key, rc=None):
        with self.lock:
            if key == 'refused':
                c['refused'][str(rc)] = c['refused'].get(str(rc), 0) + 1
            else:
                c[key] += 1

    def run_client(self, c):
        pause = 0.01 if c['kind'] == 'churn' else 0.05 if c['kind'] == 'hold' else self.probe_pause
        while not self.stopped():
            with self.lock:
                c['attempts'] += 1
            try:
                with socket.create_connection((self.host, self.port), timeout=2) as sock:
                    sock.settimeout(2)
                    sock.sendall(c['packet'])
                    rc = read_connack(sock)
                    if rc != 0:
                        self._count(c, 'refused', rc)
                    else:
                        self._ok(c)
                        if c['kind'] == 'hold':
                            self._hold(sock, c)
                        try:
                            sock.sendall(DISCONNECT)
                        except OSError:
                            pass
            except (OSError, ConnectionError, ValueError):
                self._count(c, 'errors')
            time.sleep(pause)

    def _hold(self, sock, c):
        """Stay connected (PINGREQ every 0.5 s) until the broker drops the connection or the run stops."""
        while not self.stopped():
            time.sleep(0.5)
            try:
                sock.sendall(PINGREQ)
                if recv_exact(sock, 2)[0] != 0xD0:
                    raise ConnectionError('not a PINGRESP')
            except (OSError, ConnectionError):
                self._count(c, 'drops')
                return

    def snapshot(self):
        with self.lock:
            clients = [{k: v for k, v in c.items() if k != 'packet'} for c in self.clients]
            clients = json.loads(json.dumps(clients))
            gaps, last_ok = list(self.gaps), self.last_ok
        pkg = [c for c in clients if c['kind'] in ('churn', 'hold')]
        probe = {c['kind']: c for c in clients if c['kind'] in ('wrong-password', 'anonymous')}
        totals = {
            'package_attempts': sum(c['attempts'] for c in pkg), 'package_ok': sum(c['ok'] for c in pkg),
            'package_refused': sum(sum(c['refused'].values()) for c in pkg),
            'package_errors': sum(c['errors'] for c in pkg), 'package_drops': sum(c['drops'] for c in pkg),
            'package_last_ok': last_ok or 0,
            'wrong_password_attempts': probe['wrong-password']['attempts'],
            'wrong_password_accepted': probe['wrong-password']['ok'],
            'wrong_password_refused': sum(probe['wrong-password']['refused'].values()),
            'anonymous_attempts': probe['anonymous']['attempts'], 'anonymous_accepted': probe['anonymous']['ok'],
            'anonymous_refused': sum(probe['anonymous']['refused'].values()),
        }
        return {'t': round(time.time(), 3), 'totals': totals, 'gaps': gaps, 'clients': clients}

    def write_status(self):
        tmp = self.status.with_name(self.status.name + '.tmp')
        tmp.write_text(json.dumps(self.snapshot(), indent=1))
        tmp.replace(self.status)

    def run(self, seconds=None):
        threads = [threading.Thread(target=self.run_client, args=(c,), daemon=True) for c in self.clients]
        for t in threads:
            t.start()
        t0 = time.time()
        while not self.stopped():
            self.write_status()
            if seconds is not None and time.time() - t0 > seconds:
                self.stop.touch()
            time.sleep(0.5)
        for t in threads:
            t.join(timeout=5)
        self.write_status()


def cmd_clients(a):
    d = Path(a.dir)
    Fleet(a.host, a.port, a.user, read_private(d / 'mqtt-password'), read_private(d / 'wrong-password'), a.status,
          a.stop).run()


def load_status(path):
    return json.loads(Path(path).read_text())


def cmd_status(a):
    print(load_status(a.file)['totals'][a.key])


def cmd_gap(a):
    """The longest gap between two logins of the package clients that overlaps [from, to]: its length, or with
    --start the moment it began (the last login before it; nothing when there is no such gap)."""
    best, began = 0.0, None
    for start, end in load_status(a.file).get('gaps', []):
        if start <= a.to and end >= a.frm and end - start > best:
            best, began = end - start, start
    if a.start:
        print('' if began is None else f'{began:.3f}')
    else:
        print(f'{best:.2f}')


def cmd_clients_back(a):
    pkg = [c for c in load_status(a.file)['clients'] if c['kind'] in ('churn', 'hold')]
    back = [c for c in pkg if c['last_ok'] is not None and c['last_ok'] > a.after]
    late = ', '.join(c['id'] for c in pkg if c not in back)
    print(f'{len(back)} of {len(pkg)} package clients logged in after {a.after}' + (f' (not yet: {late})' if late else ''))
    sys.exit(0 if pkg and len(back) == len(pkg) else 1)


# ---- dashboard, retained messages, persistent sessions -----------------------------------------------------------
def cmd_dashboard(a):
    """Log in to the dashboard API as admin with the generated password; prints the HTTP status, never the token."""
    data = json.dumps({'username': 'admin', 'password': read_private(Path(a.dir) / 'dashboard-password')}).encode()
    req = urllib.request.Request(a.url.rstrip('/') + '/api/v5/login', data=data, method='POST',
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            status, token = r.status, bool(json.loads(r.read() or b'{}').get('token'))
    except urllib.error.HTTPError as err:
        status, token = err.code, False
    except (OSError, ValueError) as err:
        print(f'dashboard login as admin failed: {type(err).__name__}')
        sys.exit(1)
    print(f'dashboard login as admin: HTTP {status}, token {"received" if token else "missing"}')
    sys.exit(0 if status == 200 and token else 1)


def mqtt_session(a, client_id, clean=True):
    return MqttSession(a.host, a.port, client_id, a.user, read_private(Path(a.dir) / 'mqtt-password'), clean=clean)


def cmd_retain_set(a):
    s = mqtt_session(a, 'e2e-retain-set')
    try:
        s.publish(a.topic, a.payload, retain=True)
    finally:
        s.close()
    print(f'retained message published on {a.topic}')


def cmd_retain_check(a):
    s = mqtt_session(a, 'e2e-retain-check')
    try:
        s.subscribe(a.topic)
        msg = s.wait_message(a.topic, a.wait)
    finally:
        s.close()
    if msg is None:
        print(f'no retained message on {a.topic} within {a.wait} s')
        sys.exit(1)
    ok = msg['retain'] and msg['payload'] == a.payload
    print(f'retained message on {a.topic}: {"intact" if ok else "changed"} (retain flag {msg["retain"]})')
    sys.exit(0 if ok else 1)


def cmd_session_create(a):
    s = mqtt_session(a, a.client_id, clean=False)
    try:
        s.subscribe(a.topic)
    finally:
        s.close()
    print(f'persistent session {a.client_id} subscribed to {a.topic} (QoS 1), now offline')


def cmd_session_publish(a):
    s = mqtt_session(a, 'e2e-session-publish')
    try:
        s.publish(a.topic, a.payload)
    finally:
        s.close()
    print(f'QoS 1 message published on {a.topic} for the offline session')


def cmd_session_check(a):
    s = mqtt_session(a, a.client_id, clean=False)
    try:
        present = s.session_present
        msg = s.wait_message(a.topic, a.wait, a.payload)
    finally:
        s.close()
    delivered = msg is not None and msg['payload'] == a.payload
    print(f'persistent session {a.client_id}: session present {"yes" if present else "no"}, the queued message '
          f'{"delivered" if delivered else "not delivered"}')
    sys.exit(0 if present and delivered else 1)


# ---- counting ----------------------------------------------------------------------------------------------------
def private_values(d):
    out = {}
    for fname in PRIVATE_FILES:
        p = Path(d) / fname
        if p.exists():
            out[fname] = read_private(p)
    return out


def parse_journal(text):
    entries = []
    for line in text.splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        msg = e.get('MESSAGE', '')
        if isinstance(msg, list):  # journald hands out a message that is not UTF-8 as a byte array
            msg = bytes(msg).decode('utf-8', 'replace')
        entries.append({'t': int(e.get('__REALTIME_TIMESTAMP', 0)), 'msg': msg or '', 'id': e.get('MESSAGE_ID', '')})
    return entries


def journal_entries():
    r = subprocess.run(['journalctl', '--user', '-u', 'emqx.service', '-o', 'json', '--no-pager'],
                       capture_output=True, text=True)
    return parse_journal(r.stdout)


def is_listener_stop_result(msg):
    """The first line of what the unit's listener stop prints, e.g. [{'tcp:default',ok},{'ssl:default',ok},...]."""
    m = msg.strip()
    return m.startswith("[{'") and "',ok}" in m


def stop_timings(entries):
    """Per stop of emqx.service: seconds until the listener stop printed its result, and until the unit stopped."""
    out, cur = [], None
    for e in entries:
        msg = e['msg']
        if e['id'] == MSG_STOPPING or (msg.startswith('Stopping ') and UNIT_DESCRIPTION in msg):
            cur = {'stopping': e['t'], 'listeners': None}
        elif cur and cur['listeners'] is None and is_listener_stop_result(msg):
            cur['listeners'] = e['t']
        elif cur and (e['id'] == MSG_STOPPED or (msg.startswith('Stopped ') and UNIT_DESCRIPTION in msg)):
            out.append({'listener_stop_s': None if cur['listeners'] is None else
                        round((cur['listeners'] - cur['stopping']) / 1e6, 2),
                        'stop_s': round((e['t'] - cur['stopping']) / 1e6, 2)})
            cur = None
    return out


def windows(entries):
    """Stop windows (systemd's Stopping .. Stopped of emqx.service) and start windows (the first 'Listener ... started.'
    of an MQTT listener in a broker run .. its 'is running now!', printed once every application is up) as
    [start_us, end_us] lists. A listener started again while the broker is up (after its 'is running now!' and before
    the unit stops or starts again, as when scripts/common.sh app_listeners_back reopens them, or the start gate opens
    them) is no boot and opens no start window; neither does the dashboard's listener (http:dashboard)."""
    stops, starts, stop_at, start_at, up = [], [], None, None, False
    for e in entries:
        msg = e['msg']
        if e['id'] == MSG_STOPPING or (msg.startswith('Stopping ') and UNIT_DESCRIPTION in msg):
            stop_at, up = e['t'], False
        elif stop_at is not None and (e['id'] == MSG_STOPPED or (msg.startswith('Stopped ') and UNIT_DESCRIPTION in msg)):
            stops.append([stop_at, e['t']])
            stop_at = None
        elif e['id'] == MSG_STARTING or (msg.startswith('Starting ') and UNIT_DESCRIPTION in msg):
            up = False
        elif start_at is None and not up and MQTT_LISTENER_STARTED.match(msg.rstrip()):
            start_at = e['t']
        elif 'is running now!' in msg:
            if start_at is not None:
                starts.append([start_at, e['t']])
            start_at, up = None, True
    return stops, starts


def classify(times_s, stops, starts, since_us=0):
    """Split moments (seconds) into those inside a stop window, inside a start window and elsewhere."""
    out = {'in_stops': 0, 'in_starts': 0, 'elsewhere': 0}
    for t in times_s:
        us = int(t * 1e6)
        if us < since_us:
            continue
        if any(a <= us <= b for a, b in stops):
            out['in_stops'] += 1
        elif any(a <= us <= b for a, b in starts):
            out['in_starts'] += 1
        else:
            out['elsewhere'] += 1
    return out


def is_unit_msg(e, msg_id, verb):
    """A message of systemd about emqx.service: by its catalog ID, or by its text when it has none."""
    return e['id'] == msg_id or (e['msg'].startswith(verb + ' ') and UNIT_DESCRIPTION in e['msg'])


def gate_windows(entries):
    """The moment between the start gate's open and systemd marking emqx.service active, per open: from the first
    'Listener ... started.' of an MQTT listener after 'is running now!' (a start through the gate opens them only
    then) to systemd's 'Started ...' of the unit, in seconds. An open that a stop of the unit follows before that
    (a stop while it was still activating; systemd logs no 'Stopping' for it, so the unit's 'Stopped', its 'Failed with
    result' or the next 'Starting' ends it too) is counted apart. Returns (windows, opens then stopped)."""
    out, stopped, up, open_at = [], 0, False, None
    for e in entries:
        msg = e['msg']
        if is_unit_msg(e, MSG_STARTING, 'Starting'):
            stopped += open_at is not None
            up, open_at = False, None
        elif 'is running now!' in msg:
            up, open_at = True, None
        elif up and open_at is None and MQTT_LISTENER_STARTED.match(msg.rstrip()):
            open_at = e['t']
        elif is_unit_msg(e, MSG_STARTED, 'Started'):
            if open_at is not None:
                out.append(round((e['t'] - open_at) / 1e6, 3))
            # from here on the unit is active: a listener that starts now is no open of the gate
            up, open_at = False, None
        elif (is_unit_msg(e, MSG_STOPPING, 'Stopping') or is_unit_msg(e, MSG_STOPPED, 'Stopped')
              or msg.startswith('emqx.service: Failed with result')):
            stopped += open_at is not None
            up, open_at = False, None
    return out, stopped


def hook_first(lines):
    """1 when the gate's hook spoke before EMQX's own SIGTERM handler in these lines, 0 when after, None when either is
    missing."""
    hook = next((i for i, m in enumerate(lines) if m.startswith(HOOK_STOPPED)), None)
    term = next((i for i, m in enumerate(lines) if EMQX_TERMINATE in m), None)
    return None if hook is None or term is None else int(hook < term)


def count(entries, log_lines, values, since_us=0, accepted_at=()):
    window = [e for e in entries if e['t'] >= since_us]
    res = {'journal_entries': len(window)}
    for label, value in values.items():
        res[f'journal_{label}'] = sum(1 for e in window if value and value in e['msg'])
        res[f'container_log_{label}'] = sum(1 for line in log_lines if value and value in line)
    res['authn_crash_lines'] = sum(1 for e in window if 'failed_to_execute' in e['msg'] and 'emqx_authn' in e['msg'])
    res['listener_stops_by_the_unit'] = sum(1 for e in window if is_listener_stop_result(e['msg']))
    timings = stop_timings(window)
    res['stops'] = len(timings)
    res['stops_with_listener_stop'] = sum(1 for t in timings if t['listener_stop_s'] is not None)
    ls = [t['listener_stop_s'] for t in timings if t['listener_stop_s'] is not None]
    st = [t['stop_s'] for t in timings]
    res['listener_stop_s_median'] = round(statistics.median(ls), 2) if ls else None
    res['listener_stop_s_max'] = max(ls) if ls else None
    res['stop_s_median'] = round(statistics.median(st), 2) if st else None
    res['stop_s_max'] = max(st) if st else None
    stops, starts = windows(window)
    sw = [round((b - a) / 1e6, 2) for a, b in starts]
    res['starts'] = len(starts)
    res['start_window_s_median'] = round(statistics.median(sw), 2) if sw else None
    res['start_window_s_max'] = max(sw) if sw else None
    for key, n in classify(accepted_at, stops, starts, since_us).items():
        res[f'probe_accepted_{key}'] = n
    res['probe_accepted_total'] = sum(1 for t in accepted_at if int(t * 1e6) >= since_us)
    # the start gate: how often it opened the listeners or failed, and how long after 'is running now!' it opened them
    res['mqtt_listener_starts'] = sum(1 for e in window if MQTT_LISTENER_STARTED.match(e['msg'].rstrip()))
    res['gate_opens'] = sum(1 for e in window if e['msg'].startswith(GATE_OPENED))
    res['gate_errors'] = sum(1 for e in window if e['msg'].startswith(GATE_ERROR))
    after, up_at = [], None
    for e in window:
        if 'is running now!' in e['msg']:
            up_at = e['t']
        elif e['msg'].startswith(GATE_OPENED) and up_at is not None:
            after.append(round((e['t'] - up_at) / 1e6, 2))
            up_at = None
    res['gate_open_after_s_median'] = round(statistics.median(after), 2) if after else None
    res['gate_open_after_s_max'] = max(after) if after else None
    # from the gate's open to the unit's 'Started' (the moment in which a stop skips ExecStop= with the listeners open)
    gw, gw_stopped = gate_windows(window)
    res['gate_windows'] = len(gw)
    res['gate_window_s_median'] = round(statistics.median(gw), 3) if gw else None
    res['gate_window_s_max'] = max(gw) if gw else None
    res['gate_opens_then_stopped'] = gw_stopped
    # the gate's SIGTERM hook: in the journal (the broker's output reaches it) and in the container log
    res['hook_stops'] = sum(1 for e in window if e['msg'].startswith(HOOK_STOPPED))
    # when the hook spoke first (phase stop-after-open compares it with the moment the stop was asked for: systemd logs
    # no 'Stopping' for a stop of a unit that is still activating)
    hooks = [e['t'] for e in window if e['msg'].startswith(HOOK_STOPPED)]
    res['first_hook_us'] = hooks[0] if hooks else None
    # EMQX's own SIGTERM handler ('received_terminate_signal'): that the SIGTERM reached the broker, and whether the
    # hook spoke before it, in the order of the journal and of the container log
    res['terminate_lines'] = sum(1 for e in window if EMQX_TERMINATE in e['msg'])
    res['hook_before_terminate'] = hook_first([e['msg'] for e in window])
    res['container_log_hook_before_terminate'] = hook_first(log_lines)
    res['container_log_hook_stops'] = sum(1 for line in log_lines if line.startswith(HOOK_STOPPED))
    res['container_log_lines'] = len(log_lines)
    res['container_log_running_now'] = sum(1 for line in log_lines if 'is running now!' in line)
    # when the MQTT listeners opened first in the window (the gate's open, or a boot of a unit without it)
    first_open = next((e['t'] for e in window if MQTT_LISTENER_STARTED.match(e['msg'].rstrip())), None)
    res['first_mqtt_listener_us'] = first_open
    return res


def accepted_times(status_file):
    """When the broker accepted a login of the wrong-password probe or the anonymous probe (seconds)."""
    if not status_file or not Path(status_file).exists():
        return []
    return [t for c in load_status(status_file)['clients'] if c['kind'] in PROBES for t in c.get('accepted_at', [])]


def cmd_count(a):
    values = private_values(a.dir)
    if a.container_log:
        # a capture of a container that a stop removed (podman logs -f while it ran)
        log_text = Path(a.container_log).read_text(errors='replace') if Path(a.container_log).exists() else ''
    else:
        logs = subprocess.run(['podman', 'logs', 'woow-emqx'], capture_output=True, text=True)
        log_text = logs.stdout + logs.stderr
    res = {'label': a.label, 't': round(time.time(), 3), 'since': a.since}
    res.update(count(journal_entries(), log_text.splitlines(), values, int(a.since * 1e6), accepted_times(a.status)))
    res['journald_suppressed'] = a.suppressed
    with open(a.out, 'a') as f:
        f.write(json.dumps(res) + '\n')
    found = ', '.join(f'{k[len("journal_"):]} {res[k]}' for k in res if k.startswith('journal_') and k != 'journal_entries')
    in_log = ', '.join(f'{k[len("container_log_"):]} {res[k]}' for k in res if k.startswith('container_log_'))
    print(f'{a.label}: emqx.service journal entries since {a.since or "the start"} ({res["journal_entries"]}) that hold '
          f'a generated value: {found}; current container log: {in_log}; crash lines of the authentication hook '
          f'{res["authn_crash_lines"]}; listener stops by the unit {res["listener_stops_by_the_unit"]}; stops '
          f'{res["stops"]} (listener stop median {res["listener_stop_s_median"]} s, max {res["listener_stop_s_max"]} s; '
          f'whole stop median {res["stop_s_median"]} s, max {res["stop_s_max"]} s); starts {res["starts"]} (listeners '
          f'open before every application is up: median {res["start_window_s_median"]} s, max '
          f'{res["start_window_s_max"]} s); logins that must fail but were accepted: {res["probe_accepted_in_stops"]} '
          f'while the broker stopped, {res["probe_accepted_in_starts"]} while it started, '
          f'{res["probe_accepted_elsewhere"]} elsewhere ({res["probe_accepted_total"]} in all); start gate: opened '
          f'{res["gate_opens"]} time(s) (median {res["gate_open_after_s_median"]} s, max {res["gate_open_after_s_max"]} s '
          f'after \'is running now!\'), failed {res["gate_errors"]} time(s); journald suppressed {a.suppressed} message(s)')


def cmd_expect(a):
    rows = [r for r in load_jsonl(a.file) if r['label'] == a.label]
    if not rows:
        print(f'no count labelled {a.label}')
        sys.exit(1)
    got = rows[-1][a.key]
    ok = got is not None and {'eq': got == a.value, 'le': got <= a.value, 'ge': got >= a.value,
                              'gt': got > a.value}[a.op]
    print(f'{a.label}: {a.key} = {got} (want {a.op} {a.value})')
    sys.exit(0 if ok else 1)


def cmd_balance(a):
    """Every stop of the unit in the count was followed by a start that either opened the MQTT listeners while the
    broker booted (a unit without the start gate: a start window) or through the start gate; the gate never failed."""
    rows = [r for r in load_jsonl(a.file) if r['label'] == a.label]
    if not rows:
        print(f'no count labelled {a.label}')
        sys.exit(1)
    c = rows[-1]
    print(f'{a.label}: {c["stops"]} stops = {c["starts"]} starts with the listeners open while booting + '
          f'{c["gate_opens"]} opened by the start gate; the start gate failed {c["gate_errors"]} time(s)')
    sys.exit(0 if c['stops'] == c['starts'] + c['gate_opens'] and c['gate_errors'] == 0 else 1)


# ---- stops right after the gate's open (phase stop-after-open) ---------------------------------------------------
WINDOW_LEAKS = ('journal_mqtt-password', 'journal_wrong-password', 'journal_dashboard-password', 'journal_node-cookie',
                'container_log_mqtt-password', 'container_log_wrong-password', 'container_log_dashboard-password',
                'container_log_node-cookie', 'authn_crash_lines', 'probe_accepted_total')


def window_rows(counts, timing, variant):
    """The stops of one variant: each timing row (written by tests/stop-path-e2e.sh) with the count of the same label,
    and what follows from both: when the stop came after the open, how long it took, whether it came inside the
    moment (the unit still activating in start-post, the listeners open)."""
    by_label = {r['label']: r for r in counts}
    rows = []
    for t in timing:
        if t.get('variant') != variant:
            continue
        c = by_label.get('stop-after-open-' + t['label'], {})
        r = {**c, **t}
        opened = c.get('first_mqtt_listener_us')
        r['stop_after_open_s'] = None if opened is None else round(t['t_stop'] - opened / 1e6, 2)
        r['stop_s'] = round(t['t_end'] - t['t_stop'], 2)
        hook = c.get('first_hook_us')
        r['hook_after_stop_s'] = None if hook is None else round(hook / 1e6 - t['t_stop'], 3)
        r['in_window'] = int(t.get('state_at_stop') == 'activating/start-post' and opened is not None
                             and c.get('gate_opens', 0) >= 1 and (r['stop_after_open_s'] or 0) >= 0)
        rows.append(r)
    return rows


def window_check(rows, check):
    """(passed, why) of one check over the stops of a variant."""
    if not rows:
        return False, 'no stop recorded'
    if check == 'in-window':
        bad = [r['label'] for r in rows if not r['in_window']]
        return not bad, f'{len(rows) - len(bad)} of {len(rows)} stops came while the unit was activating with the listeners open' + (f' (not: {", ".join(bad)})' if bad else '')
    if check == 'stopped':
        bad = [r['label'] for r in rows if r.get('rc') != 0 or not r.get('container_gone') or r['stop_s'] >= 60]
        return not bad, f'{len(rows) - len(bad)} of {len(rows)} stops returned 0 within TimeoutStopSec=60 and removed the container' + (f' (not: {", ".join(bad)})' if bad else '')
    if check == 'reproduced':
        n = sum(r.get('journal_mqtt-password') or 0 for r in rows)
        c = sum(r.get('container_log_mqtt-password') or 0 for r in rows)
        hit = sum(1 for r in rows if (r.get('journal_mqtt-password') or 0) > 0)
        return n > 0 and c > 0, (f'{n} journal entries and {c} container log lines with the MQTT password; the journal '
                                 f'had them in {hit} of {len(rows)} stops')
    if check == 'clean':
        sums = {k: sum(r.get(k) or 0 for r in rows) for k in WINDOW_LEAKS}
        return not any(sums.values()), ', '.join(f'{k} {v}' for k, v in sums.items())
    if check == 'container-log':
        bad = [r['label'] for r in rows if not r.get('container_log_running_now')]
        return not bad, f'{len(rows) - len(bad)} of {len(rows)} captured container logs hold EMQX\'s own output (is running now!)' + (f' (not: {", ".join(bad)})' if bad else '')
    if check == 'hook-each':
        bad = [r['label'] for r in rows if r.get('hook_stops') != 1]
        return not bad, f'the SIGTERM hook stopped the listeners in {len(rows) - len(bad)} of {len(rows)} stops' + (f' (not: {", ".join(bad)})' if bad else '')
    if check == 'sigterm-reached':
        bad = [r['label'] for r in rows if not r.get('terminate_lines')]
        return not bad, f'EMQX\'s own SIGTERM handler spoke in {len(rows) - len(bad)} of {len(rows)} stops' + (f' (not: {", ".join(bad)})' if bad else '')
    if check == 'hook-first':
        bad = [r['label'] for r in rows if r.get('hook_before_terminate') != 1 or r.get('container_log_hook_before_terminate') != 1]
        return not bad, f'the hook spoke before EMQX\'s own SIGTERM handler, in the journal and in the container log, in {len(rows) - len(bad)} of {len(rows)} stops' + (f' (not: {", ".join(bad)})' if bad else '')
    if check == 'hook-none':
        n = sum(r.get('hook_stops') or 0 for r in rows)
        return n == 0, f'{n} lines of the SIGTERM hook'
    raise ValueError(check)


def cmd_window(a):
    rows = window_rows(load_jsonl(a.counts), load_jsonl(a.timing), a.variant)
    for r in rows:
        print(f'{r["label"]}: stop {r["offset_s"]} s after the open was seen ({r["stop_after_open_s"]} s after the '
              f'first listener line), unit {r.get("state_at_stop")} then, the stop took {r["stop_s"]} s (rc '
              f'{r.get("rc")}, then {r.get("state_after")}); MQTT password in the journal {r.get("journal_mqtt-password")}, '
              f'in the container log {r.get("container_log_mqtt-password")}; wrong password '
              f'{r.get("journal_wrong-password")}; hook crash lines {r.get("authn_crash_lines")}; logins that must fail '
              f'accepted {r.get("probe_accepted_total")}; SIGTERM hook {r.get("hook_stops")} (its line '
              f'{r["hook_after_stop_s"]} s after the stop was asked for; before EMQX\'s own SIGTERM handler: '
              f'{r.get("hook_before_terminate")} in the journal, {r.get("container_log_hook_before_terminate")} in the '
              f'container log)')
    if a.check:
        ok, why = window_check(rows, a.check)
        print(f'{a.variant} {a.check}: {why}')
        sys.exit(0 if ok else 1)


# ---- checks ------------------------------------------------------------------------------------------------------
def load_jsonl(path):
    p = Path(path)
    return [json.loads(line) for line in p.read_text().splitlines() if line.strip()] if p.exists() else []


def cmd_rec(a):
    detail = a.detail
    if a.private:
        for v in private_values(a.private).values():
            if v:
                detail = detail.replace(v, '***')
    ok = a.rc == 0
    with open(Path(a.res) / 'checks.jsonl', 'a') as f:
        f.write(json.dumps({'phase': a.phase, 'name': a.name, 'ok': ok, 'rc': a.rc, 'detail': detail[-1500:]}) + '\n')
    print(f'{"PASS" if ok else "FAIL"} [{a.phase}] {a.name}')
    if detail.strip():
        print('     ' + detail.strip()[-1500:].replace('\n', '\n     '))


def cmd_gate(a):
    failed = [c for c in load_jsonl(Path(a.res) / 'checks.jsonl') if c['phase'] == a.phase and not c['ok']]
    if failed:
        print(f'phase {a.phase}: {len(failed)} check(s) failed: ' + '; '.join(c['name'] for c in failed))
        sys.exit(1)


# ---- scrub / summary ---------------------------------------------------------------------------------------------
def scrub_values(private_dir, derived=True):
    vals = set(v for v in private_values(private_dir).values() if v)
    for name in DERIVED_SECRETS if derived else ():
        for line in (podman_secret(name) or '').splitlines():
            if len(line.strip()) >= 8:
                vals.add(line.strip())
    return sorted(vals, key=len, reverse=True)


def scrub_dir(directory, vals):
    files = changed = left = 0
    for p in sorted(Path(directory).rglob('*')):
        if not p.is_file():
            continue
        files += 1
        text = p.read_text(errors='replace')
        new = text
        for v in vals:
            new = new.replace(v, '***')
        if new != text:
            changed += 1
            p.write_text(new)
        left += sum(new.count(v) for v in vals)
    return files, changed, left


def cmd_scrub(a):
    vals = scrub_values(a.private, derived=not a.no_podman)
    files, changed, left = scrub_dir(a.dir, vals)
    print(f'scrubbed {files} file(s) for {len(vals)} value(s): {changed} changed, {left} occurrence(s) left')
    if left:
        sys.exit(1)


def cmd_summary(a):
    res = Path(a.res)
    records = load_jsonl(res / 'checks.jsonl')
    # records of the phase 'info' are recorded facts (they always pass), not checks
    checks = [c for c in records if c['phase'] != 'info']
    infos = [c for c in records if c['phase'] == 'info']
    counts = load_jsonl(res / 'counts.jsonl')
    restarts = load_jsonl(res / 'restarts.jsonl')
    status = load_status(res / 'clients-status.json') if (res / 'clients-status.json').exists() else {}
    summary = {'job': a.job, 'run_url': a.run_url, 'checks': len(checks), 'passed': sum(c['ok'] for c in checks),
               'failed': sum(not c['ok'] for c in checks), 'failed_checks': [c['name'] for c in checks if not c['ok']],
               'info_records': len(infos), 'counts': counts, 'restarts': restarts, 'clients': status.get('totals', {}),
               'gaps': status.get('gaps', [])}
    (res / 'summary.json').write_text(json.dumps(summary, indent=1))
    md = [f'## Stop path under load: {a.job}', '', f'{summary["passed"]} of {summary["checks"]} checks passed, '
          f'{summary["failed"]} failed ({summary["info_records"]} info record(s) besides, not counted as checks).', '',
          '| count | since | MQTT password | wrong password (probe) | dashboard password | node cookie | hook crash lines '
          '| listener stops by the unit | stops | listener stop median s | stop median s | probe logins accepted: '
          'stopping / starting / elsewhere | boots with listeners before ready | gate opens / errors | journald '
          'suppressed |',
          '|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|']
    for c in counts:
        md.append(f'| {c["label"]} | {c["since"] or "start"} | {c.get("journal_mqtt-password")} | '
                  f'{c.get("journal_wrong-password")} | {c.get("journal_dashboard-password")} | '
                  f'{c.get("journal_node-cookie")} | {c["authn_crash_lines"]} | {c["listener_stops_by_the_unit"]} | '
                  f'{c["stops"]} | {c["listener_stop_s_median"]} | {c["stop_s_median"]} | '
                  f'{c.get("probe_accepted_in_stops")} / {c.get("probe_accepted_in_starts")} / '
                  f'{c.get("probe_accepted_elsewhere")} | {c.get("starts")} | {c.get("gate_opens")} / '
                  f'{c.get("gate_errors")} | {c["journald_suppressed"]} |')
    md += ['', 'Journal entries of emqx.service that hold the generated value, counted in-process. Probe logins '
           'accepted: logins with a wrong password or without credentials that the broker accepted, by when.']
    if restarts:
        md += ['', '| restart | systemctl s | healthy after s | clients back after s | longest login gap s |',
               '|---|---|---|---|---|']
        md += [f'| {r["label"]} | {r["restart_s"]} | {r["healthy_s"]} | {r["back_s"]} | {r["gap_s"]} |' for r in restarts]
    if summary['clients']:
        md += ['', 'Clients: ' + ', '.join(f'{k} {v}' for k, v in summary['clients'].items() if k != 'package_last_ok')]
    md += ['', 'Failed checks: ' + ('; '.join(summary['failed_checks']) or 'none')]
    text = '\n'.join(md) + '\n'
    print(text)
    if a.step_summary:
        with open(a.step_summary, 'a') as f:
            f.write(text)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('secrets')
    p.add_argument('--dir', required=True)
    p.add_argument('--no-podman', action='store_true', help='files only (tests)')
    p.set_defaults(f=cmd_secrets)
    p = sub.add_parser('mask')
    p.add_argument('names', nargs='+')
    p.set_defaults(f=cmd_mask)
    p = sub.add_parser('clients')
    p.add_argument('--dir', required=True)
    p.add_argument('--host', default='127.0.0.1')
    p.add_argument('--port', type=int, default=1883)
    p.add_argument('--user', required=True)
    p.add_argument('--status', required=True)
    p.add_argument('--stop', required=True)
    p.set_defaults(f=cmd_clients)
    p = sub.add_parser('status')
    p.add_argument('--file', required=True)
    p.add_argument('--key', required=True)
    p.set_defaults(f=cmd_status)
    p = sub.add_parser('gap')
    p.add_argument('--file', required=True)
    p.add_argument('--from', dest='frm', type=float, required=True)
    p.add_argument('--to', type=float, required=True)
    p.add_argument('--start', action='store_true')
    p.set_defaults(f=cmd_gap)
    p = sub.add_parser('balance')
    p.add_argument('--file', required=True)
    p.add_argument('--label', required=True)
    p.set_defaults(f=cmd_balance)
    p = sub.add_parser('clients-back')
    p.add_argument('--file', required=True)
    p.add_argument('--after', type=float, required=True)
    p.set_defaults(f=cmd_clients_back)
    p = sub.add_parser('dashboard')
    p.add_argument('--dir', required=True)
    p.add_argument('--url', required=True)
    p.set_defaults(f=cmd_dashboard)
    for name, f, extra in (('retain-set', cmd_retain_set, ('topic', 'payload')),
                           ('retain-check', cmd_retain_check, ('topic', 'payload')),
                           ('session-create', cmd_session_create, ('client-id', 'topic')),
                           ('session-publish', cmd_session_publish, ('topic', 'payload')),
                           ('session-check', cmd_session_check, ('client-id', 'topic', 'payload'))):
        p = sub.add_parser(name)
        p.add_argument('--dir', required=True)
        p.add_argument('--user', required=True)
        p.add_argument('--host', default='127.0.0.1')
        p.add_argument('--port', type=int, default=1883)
        p.add_argument('--wait', type=float, default=5.0)
        for arg in extra:
            p.add_argument(f'--{arg}', required=True)
        p.set_defaults(f=f)
    p = sub.add_parser('count')
    p.add_argument('--label', required=True)
    p.add_argument('--dir', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--since', type=float, default=0.0)
    p.add_argument('--suppressed', type=int, default=0)
    p.add_argument('--status', default='', help='the clients\' status file (accepted probe logins)')
    p.add_argument('--container-log', default='', help='a capture of the container log (the container is gone)')
    p.set_defaults(f=cmd_count)
    p = sub.add_parser('window')
    p.add_argument('--counts', required=True)
    p.add_argument('--timing', required=True)
    p.add_argument('--variant', required=True)
    p.add_argument('--check', choices=('in-window', 'stopped', 'reproduced', 'clean', 'container-log', 'hook-each',
                                       'hook-none', 'sigterm-reached', 'hook-first'))
    p.set_defaults(f=cmd_window)
    p = sub.add_parser('expect')
    p.add_argument('--file', required=True)
    p.add_argument('--label', required=True)
    p.add_argument('--key', required=True)
    p.add_argument('--op', choices=('eq', 'le', 'ge', 'gt'), required=True)
    p.add_argument('--value', type=float, required=True)
    p.set_defaults(f=cmd_expect)
    p = sub.add_parser('rec')
    p.add_argument('--res', required=True)
    p.add_argument('--phase', required=True)
    p.add_argument('--name', required=True)
    p.add_argument('--rc', type=int, required=True)
    p.add_argument('--detail', default='')
    p.add_argument('--private', default='')
    p.set_defaults(f=cmd_rec)
    p = sub.add_parser('gate')
    p.add_argument('--res', required=True)
    p.add_argument('--phase', required=True)
    p.set_defaults(f=cmd_gate)
    p = sub.add_parser('scrub')
    p.add_argument('--dir', required=True)
    p.add_argument('--private', required=True)
    p.add_argument('--no-podman', action='store_true', help='generated values only (tests)')
    p.set_defaults(f=cmd_scrub)
    p = sub.add_parser('summary')
    p.add_argument('--res', required=True)
    p.add_argument('--job', required=True)
    p.add_argument('--run-url', default='')
    p.add_argument('--step-summary', default='')
    p.set_defaults(f=cmd_summary)
    a = ap.parse_args(argv)
    a.f(a)


if __name__ == '__main__':
    main()
