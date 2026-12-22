#!/usr/bin/env python3
"""End to end tests of the built server, run from the repository root: python3 tests/run.py [ARCH]...

Needs the binaries in dist/ (build.sh) and Linux; foreign architectures run through qemu-user.
Ping checks additionally need net.ipv4.ping_group_range to include the current group.
"""
import hashlib
import http.server
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.parse

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNNERS = {'x86_64': [], 'i686': [], 'armhf': ['qemu-arm', '-cpu', 'arm1176'], 'arm64': ['qemu-aarch64'], 'riscv64': ['qemu-riscv64']}
PASSWORD = hashlib.sha256(b'correct horse battery').hexdigest()
NEW_PASSWORD = hashlib.sha256(b'another long password').hexdigest()

PUBLIC, PRIVATE = 'a' * 32, '1' * 32
RESTRICTED, RESTRICTED_PRIVATE = 'b' * 32, '2' * 32
CHECK_UP, CHECK_DOWN, CHECK_PING = 'c' * 32, 'd' * 32, 'e' * 32


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


class Server:
    def __init__(self, arch, listen_port):
        self.dir = tempfile.mkdtemp(prefix=f'ltstats-{arch}-')
        for page in ('status', 'monitor', 'admin'):
            shutil.copy(f'{ROOT}/{page}-source.html', f'{self.dir}/{page}.html')
        hook = f'{self.dir}/hook.sh'
        with open(hook, 'w') as f:
            f.write(f'#!/bin/sh\necho "$@" >> {self.dir}/alerts.log\n')
        os.chmod(hook, 0o700)
        thresholds = [5, 90, False, False, False, False, False, False, False, False, False]
        self.write('data.json', {
            'time': 1, 'hash': PASSWORD,
            'monitors': {
                PUBLIC: [PRIVATE, 'open', True, False, thresholds, []],
                RESTRICTED: [RESTRICTED_PRIVATE, 'restricted', False, ['secret note', False], False, [], ['RAM_SIZE', 'NET'], ['SMART', 'INTERFACES']],
            },
            'checks': {
                CHECK_UP: ['port open', True, 'tcp', '127.0.0.1', listen_port, 10, 1],
                CHECK_DOWN: ['port closed', False, 'tcp', '127.0.0.1', free_port(), 10, 1],
                CHECK_PING: ['ping', True, 'ping', '127.0.0.1', 0, 10, 1],
            },
            'pages': {'main': ['Main page', True, [PUBLIC, RESTRICTED, CHECK_UP]]},
            'hide': [],
            'notifications': {'every': 1, 'sample': 5, 'exec': [hook, 'NAME', 'TYPE', 'STILL_MET', 'VALUE']},
            'copy': '',
        })
        self.port = free_port()
        self.process = subprocess.Popen(RUNNERS[arch] + [f'{ROOT}/dist/ltstats_server_{arch}', self.dir, '64', str(self.port)], start_new_session=True)
        deadline, error = time.time() + 30, 'no answer'
        while time.time() < deadline and self.process.poll() is None:
            time.sleep(0.1)
            try:
                if self.request('GET', '/', retries=1, timeout=5)[0] == 200:
                    return
            except OSError as e:
                error = f'{type(e).__name__}: {e}'
        status = self.process.poll()
        self.stop()  # a process left behind would keep the CI step from ending
        raise RuntimeError(f'the server did not start (exit status {status}, {error})')

    def write(self, name, data):
        with open(f'{self.dir}/{name}', 'w') as f:
            json.dump(data, f)

    def read(self, name):
        with open(f'{self.dir}/{name}') as f:
            return f.read()

    def stop(self):
        os.killpg(self.process.pid, 9)
        self.process.wait()
        shutil.rmtree(self.dir, ignore_errors=True)

    def request(self, method, path, body=b'', headers=None, retries=5, timeout=20):
        """Returns (status, headers, body); status is None if the server closed the connection without answering."""
        head = f'{method} {path} HTTP/1.1\r\nHost: test\r\n'
        for key, value in (headers or {}).items():
            head += f'{key}: {value}\r\n'
        if body:
            head += f'Content-Length: {len(body)}\r\n'
        response = b''
        for attempt in range(retries):  # the server only waits a millisecond for the request after accepting
            with socket.create_connection(('127.0.0.1', self.port), timeout=timeout) as s:
                try:
                    s.sendall(head.encode() + b'\r\n' + body)
                    while chunk := s.recv(65536):
                        response += chunk
                except (ConnectionResetError, BrokenPipeError):
                    pass
            if response:
                break
            time.sleep(0.05)
        if not response:
            return None, {}, b''
        head, _, content = response.partition(b'\r\n\r\n')
        lines = head.decode().split('\r\n')
        fields = dict(line.split(': ', 1) for line in lines[1:] if ': ' in line)
        return int(lines[0].split()[1]), {k.lower(): v for k, v in fields.items()}, content

    def json(self, path, cookie=None):
        status, _, content = self.request('GET', path, headers={'Cookie': cookie} if cookie else None)
        assert status == 200, (path, status)
        return json.loads(content)

    def login(self, password=PASSWORD, address='192.0.2.1'):
        status, headers, _ = self.request('POST', '/admin/login', json.dumps({'hash': password}).encode(), {'X-Forwarded-For': address})
        return status, headers.get('set-cookie', '').split(';')[0], headers

    def submit(self, token, cpu=10, count=1, start=None, model=b'Test CPU', stats_count=None):
        now = int(time.time())
        start = start or now - count + 1
        details = struct.pack('<I32s48sBBHQQQ', 1000, b'6.12-test', model, 9, len(model), 4, 8 << 30, 1 << 30, 100 << 30)
        stats = b''.join(struct.pack('<I12B', start + i, cpu, 0, 1, 0, 0, 0, 50, 0, 0, 0, 40, 0) +
                         b''.join(v.to_bytes(6, 'little') for v in (6000000, 3000000, 600, 1200)) for i in range(count))
        header = struct.pack('<33sBB', token.encode(), 0x81, count if stats_count is None else stats_count)
        return self.request('POST', '/submit', header + details + stats)[0]


def wait_for(condition, timeout=30):
    end = time.time() + timeout
    while time.time() < end:
        value = condition()
        if value:
            return value
        time.sleep(0.5)
    raise AssertionError('timed out')


def test_migration(server):
    assert server.read('auth').split()[0] == '120000'
    assert PASSWORD not in server.read('auth')
    data = json.loads(server.read('data.json'))
    assert 'hash' not in data and 'exec' not in data['notifications']
    assert json.loads(server.read('exec.json'))[1] == 'NAME'


def test_auth(server):
    assert server.request('GET', '/admin/logged_in', retries=2)[0] is None
    assert server.request('GET', '/admin/data', retries=2)[0] is None
    assert server.request('GET', '/admin/logged_in', headers={'Cookie': f'session={"0" * 64}'}, retries=2)[0] is None
    assert server.request('GET', '/admin/logged_in', headers={'Cookie': f'hash={PASSWORD}'}, retries=2)[0] is None
    assert server.login('0' * 64)[0] == 401
    status, cookie, headers = server.login()
    assert status == 200 and cookie.startswith('session=')
    for flag in ('HttpOnly', 'Secure', 'SameSite=Strict'):
        assert flag in headers['set-cookie']
    assert server.request('GET', '/admin/logged_in', headers={'Cookie': cookie})[0] == 200
    assert server.request('POST', '/admin/logout', headers={'Cookie': cookie})[0] == 200
    assert server.request('GET', '/admin/logged_in', headers={'Cookie': cookie}, retries=2)[0] is None


def test_rate_limit(server):
    for _ in range(5):
        assert server.login('0' * 64, '198.51.100.7')[0] == 401
    status, _, headers = server.login(PASSWORD, '198.51.100.7')
    assert status == 429 and int(headers['retry-after']) > 0
    assert server.login(PASSWORD, '203.0.113.9')[0] == 200  # other clients are not locked out
    assert server.login(PASSWORD, '198.51.100.7, 203.0.113.10')[0] == 200  # the address added by the proxy counts


def test_password_change(server):
    cookie = server.login()[1]
    body = json.dumps({'old': '0' * 64, 'new': NEW_PASSWORD}).encode()
    assert server.request('POST', '/admin/password', body, {'Cookie': cookie})[0] == 403
    body = json.dumps({'old': PASSWORD, 'new': NEW_PASSWORD}).encode()
    status, headers, _ = server.request('POST', '/admin/password', body, {'Cookie': cookie})
    assert status == 200
    assert server.request('GET', '/admin/logged_in', headers={'Cookie': cookie}, retries=2)[0] is None
    new_cookie = headers['set-cookie'].split(';')[0]
    assert server.request('GET', '/admin/logged_in', headers={'Cookie': new_cookie})[0] == 200
    assert server.login(PASSWORD)[0] == 401
    assert server.login(NEW_PASSWORD)[0] == 200


def test_submit_and_sanitize(server):
    assert server.submit('f' * 32) is None  # unknown token
    assert server.submit(PRIVATE, stats_count=0, count=0) is None
    assert server.submit(PRIVATE, cpu=95, count=10, model=b'<img src=x onerror=alert(1)>') == 200
    assert server.submit(RESTRICTED_PRIVATE, count=3) == 200
    data = server.json(f'/api/data/{PUBLIC}/6h/0')
    assert data['details'][2] == '?img src=x onerror=alert(1)?'
    assert data['details'][5] == 95
    assert len(data['data']) >= 1 and data['availability'] > 0 and data['uptime'][0] > 90
    assert server.json(f'/api/data/{PUBLIC}/6h/0/max')['max'][0] == 95


def test_visibility(server):
    cookie = server.login(NEW_PASSWORD)[1]
    visitor = server.json(f'/api/data/{RESTRICTED}/6h/0')
    admin = server.json(f'/api/data/{RESTRICTED}/6h/0', cookie)
    assert visitor['details'][8] == -1 and visitor['details'][14] == -1 and visitor['details'][9] == 50
    assert admin['details'][8] == 8 << 30
    assert visitor['notes'] is False and admin['notes'] == 'secret note'
    assert len(visitor['max']) == len(admin['max']) - 2  # the two network series are missing
    page = server.json('/api/page/')
    assert [m[-1] for m in page['monitors']] == [PUBLIC, RESTRICTED]
    assert page['monitors'][1][8] == -1
    assert PUBLIC in page['uptime']
    text = json.dumps([visitor, page])
    for secret in (PRIVATE, RESTRICTED_PRIVATE, PASSWORD):
        assert secret not in text
    for monitor in (PUBLIC, CHECK_UP):
        assert server.request('GET', f'/monitor/{monitor}')[0] == 200
    status, headers, _ = server.request('GET', '/')
    assert status == 200 and 'content-security-policy' in headers


def test_inventory(server):
    cookie = server.login(NEW_PASSWORD)[1]
    inventory = {
        'hostname': 'host1', 'os': 'Test OS',
        'smart': [{'model_name': 'Disk', 'serial_number': 'SERIAL123', 'smart_status': {'passed': True}}],
        'interfaces': [{'ifname': 'eth0', 'operstate': 'UP', 'mtu': 1500, 'address': '02:00:00:00:00:01', 'addr_info': [{'local': '10.0.0.5'}]}],
    }
    body = json.dumps(inventory).encode()
    assert server.request('POST', '/inventory', body, {'X-Token': 'f' * 32}, retries=2)[0] is None
    for token in (PRIVATE, RESTRICTED_PRIVATE):
        assert server.request('POST', '/inventory', body, {'X-Token': token, 'X-Forwarded-For': '192.0.2.55'})[0] == 200
    admin = server.json(f'/api/data/{RESTRICTED}/6h/0', cookie)['inventory']
    assert admin['smart'][0]['serial_number'] == 'SERIAL123' and admin['source_ip'] == '192.0.2.55'
    visitor = server.json(f'/api/data/{RESTRICTED}/6h/0')['inventory']
    assert visitor['smart'][0]['model_name'] == 'Disk' and visitor['interfaces'][0]['ifname'] == 'eth0'
    text = json.dumps(visitor)
    for secret in ('SERIAL123', '10.0.0.5', '02:00:00:00:00:01', '192.0.2.55', 'host1'):
        assert secret not in text
    assert 'inventory' not in server.json(f'/api/data/{PUBLIC}/6h/0')  # nothing is shared


def test_checks_and_alerts(server):
    up = wait_for(lambda: server.json(f'/api/data/{CHECK_UP}/6h/0').get('uptime') and server.json(f'/api/data/{CHECK_UP}/6h/0'))
    assert up['check']['up'] is True and up['check']['latency'] >= 0 and up['check']['target'].startswith('127.0.0.1')
    down = wait_for(lambda: server.json(f'/api/data/{CHECK_DOWN}/6h/0').get('uptime') and server.json(f'/api/data/{CHECK_DOWN}/6h/0'))
    assert down['check']['up'] is False and 'target' not in down['check']  # private check
    ping = wait_for(lambda: server.json(f'/api/data/{CHECK_PING}/6h/0').get('uptime') and server.json(f'/api/data/{CHECK_PING}/6h/0'))
    assert ping['check']['up'] is True, 'ping failed, is net.ipv4.ping_group_range set?'
    assert server.json('/api/page/')['checks'][0][:3] == [CHECK_UP, 'port open', True]
    log = wait_for(lambda: os.path.exists(f'{server.dir}/alerts.log') and all(
        line in server.read('alerts.log') for line in ('port closed DOWN TRUE', 'open CPU_USAGE TRUE 95')) and server.read('alerts.log'))
    assert log.count('port closed DOWN TRUE') == 1


def test_admin_save(server):
    cookie = server.login(NEW_PASSWORD)[1]
    data = server.json('/admin/data', cookie)
    assert 'hash' not in data
    data['hash'] = '0' * 64
    data['notifications']['exec'] = ['/bin/false']
    del data['monitors'][RESTRICTED]
    data['pages']['main'][2] = [PUBLIC]
    exec_before = server.read('exec.json')
    assert server.request('POST', '/admin/data', json.dumps(data).encode(), {'Cookie': cookie})[0] == 200
    saved = json.loads(server.read('data.json'))
    assert 'hash' not in saved and 'exec' not in saved['notifications']
    assert server.read('exec.json') == exec_before
    server.request('GET', '/')  # the server reloads with the next request
    wait_for(lambda: not os.path.exists(f'{server.dir}/inv_{RESTRICTED}.json'))
    assert server.request('GET', f'/monitor/{RESTRICTED}', retries=2)[0] != 200


def test_agent_starts(arch, server):
    """The agent only talks TLS to port 443, so this only checks that it runs on this architecture."""
    token = f'{server.dir}/agent_token'
    with open(token, 'w') as f:
        f.write(PRIVATE + '\n')
    agent = subprocess.Popen(RUNNERS[arch] + [f'{ROOT}/dist/ltstats_agent_{arch}', 'localhost', token], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(3)
    status = agent.poll()
    agent.kill()
    agent.wait()
    assert status is None, f'agent exited with {status}'


def test_notify_script():
    received = []

    class Telegram(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            received.append((self.path, urllib.parse.parse_qs(self.rfile.read(int(self.headers['Content-Length'])).decode())))
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'{"ok":true}')

        def log_message(self, *args):
            pass

    api = http.server.HTTPServer(('127.0.0.1', 0), Telegram)
    threading.Thread(target=api.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory() as directory:
        shutil.copy(f'{ROOT}/notify.sh', directory)
        environment = dict(os.environ, TELEGRAM_API=f'http://127.0.0.1:{api.server_port}', TELEGRAM_BOT_TOKEN='1:abc', TELEGRAM_CHAT_ID='42')
        name = 'web "1" $(touch pwned)'
        subprocess.run(['bash', f'{directory}/notify.sh', name, 'DOWN', 'TRUE', '7'], env=environment, cwd=directory, check=True)
        assert not os.path.exists(f'{directory}/pwned')
    api.shutdown()
    path, fields = received[0]
    assert path == '/bot1:abc/sendMessage' and fields['chat_id'] == ['42']
    assert name in fields['text'][0] and '7 minutes' in fields['text'][0]


def test_inventory_script():
    output = subprocess.run(['bash', f'{ROOT}/inventory.sh', '--print'], capture_output=True, check=True).stdout
    data = json.loads(output)
    assert data['v'] == 1 and data['hostname'] and data['disks'] and data['interfaces']


def report(name, message):
    print(f'FAILED  {name}: {message}', flush=True)
    if os.environ.get('GITHUB_ACTIONS'):  # shown on the run page, without having to open the log
        print(f'::error title={name}::' + message.replace('%', '%25').replace('\n', '%0A'), flush=True)


def main():
    failed = []

    def run(name, function, *args):
        try:
            function(*args)
            print(f'ok      {name}', flush=True)
        except Exception as error:
            frame = traceback.extract_tb(error.__traceback__)[-1]
            report(name, f'{type(error).__name__}: {error} (line {frame.lineno}: {frame.line})')
            failed.append(name)

    run('notify.sh', test_notify_script)
    run('inventory.sh', test_inventory_script)
    listener = socket.socket()
    listener.bind(('127.0.0.1', 0))
    listener.listen(128)

    def accept():
        while True:
            listener.accept()[0].close()

    threading.Thread(target=accept, daemon=True).start()
    for arch in sys.argv[1:] or ['x86_64']:
        try:
            server = Server(arch, listener.getsockname()[1])
        except Exception as error:
            report(f'{arch} start', str(error))
            failed.append(arch)
            continue
        # the order matters: the password is changed and a monitor deleted on the way
        for test in (test_migration, test_auth, test_rate_limit, test_password_change, test_submit_and_sanitize,
                     test_visibility, test_inventory, test_checks_and_alerts, test_admin_save):
            run(f'{arch} {test.__name__[5:]}', test, server)
        run(f'{arch} agent starts', test_agent_starts, arch, server)
        server.stop()
    print(f'{len(failed)} failed' if failed else 'all tests passed')
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
