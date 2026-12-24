#!/usr/bin/env python3
"""Isolated, ephemeral Chrome (CDP) WebRTC + DNS self-check engine.

Design invariants:
- Launches a fresh headless Chrome instance with an ephemeral --user-data-dir as the
  configured local user (never root), leaving daily Chrome profiles, tabs, extensions,
  and proxy settings completely untouched.
- Uses a single-use loopback DiagnosticProxy that ONLY accepts the active DNS nonce
  and forwards it over native TLS DoH through the fixed sidecar chain (zero curl forks,
  zero general-purpose HTTP forwarding).
- Enforces both a positive WebRTC DataChannel control and a 3-second STUN ICE observation;
  any non-host candidate, global IP, or wrong DNS answer raises CheckFailure. A run that only
  did not finish (startup, script, control, DNS without an answer) raises BrowserInconclusive.
"""
import base64
import hashlib
import http.client
import ipaddress
import json
import os
import pwd
import re
import secrets
import shutil
import signal
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
import time

from health import CheckFailure
from ipv4_gateway import Resolver
from leak_checks import policy_snapshot

CHROME_BIN = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
DIAGNOSTIC_BROWSERS = (
    ('com.google.Chrome', 'Google Chrome', 'Google Chrome.app', 'Contents/MacOS/Google Chrome'),
    ('org.chromium.Chromium', 'Chromium', 'Chromium.app', 'Contents/MacOS/Chromium'),
    ('com.brave.Browser', 'Brave Browser', 'Brave Browser.app', 'Contents/MacOS/Brave Browser'),
    ('com.microsoft.edgemac', 'Microsoft Edge', 'Microsoft Edge.app', 'Contents/MacOS/Microsoft Edge'),
)
SUFFIX = '.routeguard.invalid'
OBSERVATION_MS = 3000
# Allow cold-starting headless Chrome even under sustained CPU/disk contention (e.g. builds/renders).
STARTUP_BUDGET = 30.0
# The script runs its three parts in parallel: local control <= 5.3 s, observation 3 s plus
# getStats, DNS fetch aborted at 6 s (6.3 s measured over a stalled chain). Margin on top.
SCRIPT_BUDGET = 10.0


class BrowserInconclusive(CheckFailure):
    """The self-check did not finish, so it shows nothing either way. Not evidence of a leak."""

PROBE_JS_TEMPLATE = """(async () => {
  const nonce = %s;
  const dnsName = %s;
  const pause = ms => new Promise(resolve => setTimeout(resolve, ms));

  async function collectLocalCandidateStats(pc) {
    const out = [];
    for (const s of (await pc.getStats()).values()) {
      if (s.type === 'local-candidate') {
        out.push({
          candidateType: s.candidateType || '',
          protocol: s.protocol || '',
          tcpType: s.tcpType || '',
          address: s.address || s.ip || '',
          port: typeof s.port === 'number' ? s.port : -1,
        });
      }
    }
    return out;
  }

  async function localControl() {
    const a = new RTCPeerConnection({iceServers: []});
    const b = new RTCPeerConnection({iceServers: []});
    const pendingA = [], pendingB = [];
    let emitted = 0;
    let finishEarly = null;
    const maybeCheckEarly = () => {
      if (finishEarly && a.iceGatheringState === 'complete' && b.iceGatheringState === 'complete' && emitted === 0) {
        finishEarly();
      }
    };
    a.onicecandidate = e => {
      if (e.candidate) {
        emitted++;
        if (b.remoteDescription) b.addIceCandidate(e.candidate).catch(() => {});
        else pendingB.push(e.candidate);
      }
    };
    b.onicecandidate = e => {
      if (e.candidate) {
        emitted++;
        if (a.remoteDescription) a.addIceCandidate(e.candidate).catch(() => {});
        else pendingA.push(e.candidate);
      }
    };
    a.onicegatheringstatechange = maybeCheckEarly;
    b.onicegatheringstatechange = maybeCheckEarly;
    try {
      let timer, earlyTimer;
      const outcome = new Promise(resolve => {
        timer = setTimeout(() => resolve({ok: false, error: 'ICE 本机正向对照超时'}), 5000);
        finishEarly = () => {
          if (!earlyTimer) {
            earlyTimer = setTimeout(() => {
              if (emitted === 0) {
                clearTimeout(timer);
                resolve({ok: false, error: null});
              }
            }, 300);
          }
        };
        b.ondatachannel = ev => {
          ev.channel.onmessage = m => {
            if (m.data === nonce) {
              clearTimeout(timer);
              if (earlyTimer) clearTimeout(earlyTimer);
              resolve({ok: true, error: null});
            }
          };
        };
      });
      const ch = a.createDataChannel('routeguard');
      ch.onopen = () => ch.send(nonce);
      await a.setLocalDescription(await a.createOffer());
      await b.setRemoteDescription(a.localDescription);
      for (const c of pendingB) await b.addIceCandidate(c);
      await b.setLocalDescription(await b.createAnswer());
      await a.setRemoteDescription(b.localDescription);
      for (const c of pendingA) await a.addIceCandidate(c);
      maybeCheckEarly();
      const res = await outcome;
      clearTimeout(timer);
      if (earlyTimer) clearTimeout(earlyTimer);
      const controlLocalCandidates = await collectLocalCandidateStats(a);
      return {
        localDataChannel: res.ok,
        controlError: res.error,
        controlGatheringState: a.iceGatheringState,
        controlLocalCandidates,
      };
    } finally {
      a.close();
      b.close();
    }
  }

  async function observe() {
    const pc = new RTCPeerConnection({iceServers: [{urls: 'stun:stun.l.google.com:19302'}]});
    const candidates = [];
    pc.onicecandidate = e => {
      if (e.candidate) {
        candidates.push({
          type: e.candidate.type,
          address: e.candidate.address,
          protocol: e.candidate.protocol,
        });
      }
    };
    try {
      pc.createDataChannel('probe');
      await pc.setLocalDescription(await pc.createOffer());
      await pause(3000);
      const observedLocalCandidates = await collectLocalCandidateStats(pc);
      return {observationComplete: true, observationMs: 3000, candidates, observedLocalCandidates};
    } finally {
      pc.close();
    }
  }

  async function dnsProbe() {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 6000);
    try {
      await fetch('https://' + dnsName + '/', {
        mode: 'no-cors',
        cache: 'no-store',
        signal: controller.signal,
      });
    } catch (_) {
      // NXDOMAIN / 502 is expected; the root DNSWitness verifies actual fixed-chain resolution.
    } finally {
      clearTimeout(timer);
    }
  }

  try {
    const [ctrl, ice] = await Promise.all([localControl(), observe(), dnsProbe()]);
    return {nonce, ...ctrl, ...ice};
  } catch (err) {
    return {nonce, error: String(err)};
  }
})()"""


class DNSWitness:
    """Tracks only the single active diagnostic nonce and its fixed-chain DoH outcome."""

    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.lock = threading.Lock()
        self.current = None
        self.seen = {}
        self.attempted = False
        self.failure = None
        self.answered = False

    def expect(self, nonce):
        with self.lock:
            self.current = nonce + SUFFIX
            self.seen = {}
            self.attempted = False
            self.failure = None
            self.answered = False

    def claim(self, name):
        with self.lock:
            if name != self.current or self.attempted:
                return False
            self.attempted = True
            return True

    def fail(self, name, error, answered=False):
        with self.lock:
            if name == self.current:
                self.failure = str(error)[:160]
                self.answered = answered

    def record(self, name):
        with self.lock:
            if name != self.current or self.failure is not None:
                return False
            self.seen[1] = self.clock()
            return True

    def observed(self):
        with self.lock:
            return dict(self.seen)


class DiagnosticProxy(socketserver.ThreadingTCPServer):
    """Single-purpose loopback proxy for isolated Chrome self-checks.

    Never forwards general traffic; ONLY answers the active DNS nonce via fixed-chain DoH.
    """

    allow_reuse_address = True
    daemon_threads = True
    block_on_close = False

    def __init__(self, witness, sidecar_port, core_auth=None, resolver=None):
        self.witness = witness
        self.resolver = resolver or Resolver(sidecar_port, auth=core_auth)
        super().__init__(('127.0.0.1', 0), _DiagnosticProxyHandler)

    def diagnose_dns(self, host):
        # One query per run, so the handler closes its own DoH connection. Closing the proxy
        # therefore never waits for a lookup still stalled in the chain.
        if not self.witness.claim(host):
            return
        try:
            try:
                data = self.resolver._doh_request(host)
            except Exception as error:
                self.witness.fail(host, error)
                raise
            if data.get('Status') != 3 or not any(
                q.get('name', '').rstrip('.').lower() == host and q.get('type') == 1
                for q in data.get('Question', [])
            ):
                error = OSError('诊断域名没有返回匹配的 NXDOMAIN')
                self.witness.fail(host, error, answered=True)
                raise error
            self.witness.record(host)
        finally:
            if hasattr(self.resolver, 'close'):
                self.resolver.close()


class _DiagnosticProxyHandler(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        client.settimeout(5)
        try:
            raw = b''
            while b'\r\n\r\n' not in raw:
                part = client.recv(4096)
                if not part:
                    return
                raw += part
                if len(raw) > 16384:
                    return
            first_line = raw.split(b'\r\n', 1)[0].decode('ascii', 'replace')
            parts = first_line.split(' ')
            if len(parts) < 2 or parts[0] != 'CONNECT':
                client.sendall(b'HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
                return
            target = parts[1]
            if ':' not in target:
                client.sendall(b'HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
                return
            host, port_str = target.rsplit(':', 1)
            host = host.lower()
            port = int(port_str)
            if host == self.server.witness.current and port == 443:
                try:
                    self.server.diagnose_dns(host)
                except Exception:
                    pass
                client.sendall(b'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
                return
            client.sendall(b'HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
        except (OSError, ValueError):
            return


def _ws_read_exact(sock, length):
    buf = b''
    while len(buf) < length:
        chunk = sock.recv(length - len(buf))
        if not chunk:
            raise EOFError('CDP WebSocket closed prematurely')
        buf += chunk
    return buf


def _ws_send_text(sock, text):
    payload = text.encode('utf-8')
    mask = os.urandom(4)
    header = bytearray([0x81])
    size = len(payload)
    if size < 126:
        header.append(0x80 | size)
    elif size < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack('!H', size))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack('!Q', size))
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    sock.sendall(bytes(header) + mask + masked)


def _ws_recv_text(sock):
    chunks = []
    while True:
        b1, b2 = _ws_read_exact(sock, 2)
        fin = (b1 & 0x80) != 0
        opcode = b1 & 0x0F
        masked = (b2 & 0x80) != 0
        length = b2 & 0x7F
        if length == 126:
            length = struct.unpack('!H', _ws_read_exact(sock, 2))[0]
        elif length == 127:
            length = struct.unpack('!Q', _ws_read_exact(sock, 8))[0]
        mask_key = _ws_read_exact(sock, 4) if masked else None
        data = _ws_read_exact(sock, length)
        if mask_key:
            data = bytes(b ^ mask_key[i & 3] for i, b in enumerate(data))
        if opcode == 0x8:
            raise EOFError('CDP WebSocket closed')
        if opcode == 0x9:
            # Reply to ping with pong
            pong_mask = os.urandom(4)
            pong_payload = bytes(b ^ pong_mask[i & 3] for i, b in enumerate(data))
            sock.sendall(bytes([0x8A, 0x80 | len(data)]) + pong_mask + pong_payload)
            continue
        if opcode in (0x0, 0x1):
            chunks.append(data)
            if fin:
                return b''.join(chunks).decode('utf-8')


def _cdp_evaluate(port, expression, timeout=12):
    """Connect to the isolated Chrome's loopback CDP endpoint and evaluate an async expression."""
    conn = http.client.HTTPConnection('127.0.0.1', port, timeout=4)
    try:
        conn.request('GET', '/json/list')
        resp = conn.getresponse()
        targets = json.loads(resp.read(1024 * 1024))
    finally:
        conn.close()

    ws_url = next((t.get('webSocketDebuggerUrl') for t in targets if t.get('type') == 'page' and t.get('webSocketDebuggerUrl')), None)
    if not ws_url:
        raise BrowserInconclusive('browser', '独立 Chrome 诊断页面未就绪')
    path = '/' + ws_url.split('://', 1)[1].split('/', 1)[1]

    sock = socket.create_connection(('127.0.0.1', port), timeout=timeout)
    try:
        sock.settimeout(timeout)
        key = base64.b64encode(os.urandom(16)).decode('ascii')
        handshake = (
            f'GET {path} HTTP/1.1\r\n'
            f'Host: 127.0.0.1:{port}\r\n'
            'Upgrade: websocket\r\n'
            'Connection: Upgrade\r\n'
            f'Sec-WebSocket-Key: {key}\r\n'
            'Sec-WebSocket-Version: 13\r\n\r\n'
        ).encode('ascii')
        sock.sendall(handshake)
        raw = b''
        while b'\r\n\r\n' not in raw:
            chunk = sock.recv(4096)
            if not chunk:
                raise EOFError('CDP handshake failed')
            raw += chunk
        if b' 101 ' not in raw.split(b'\r\n', 1)[0]:
            raise RuntimeError('CDP WebSocket upgrade rejected')

        expected_accept = base64.b64encode(
            hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode('ascii')).digest()
        ).decode('ascii')
        if expected_accept.encode('ascii') not in raw:
            raise RuntimeError('CDP WebSocket accept mismatch')

        _ws_send_text(
            sock,
            json.dumps(
                {
                    'id': 1,
                    'method': 'Runtime.evaluate',
                    'params': {
                        'expression': expression,
                        'awaitPromise': True,
                        'returnByValue': True,
                    },
                }
            ),
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            msg = json.loads(_ws_recv_text(sock))
            if msg.get('id') == 1:
                if 'error' in msg:
                    raise BrowserInconclusive('browser', 'CDP 执行失败：' + str(msg['error'])[:160])
                result = msg.get('result', {})
                if 'exceptionDetails' in result:
                    raise BrowserInconclusive('browser', '诊断脚本异常：' + str(result['exceptionDetails'])[:160])
                return result.get('result', {}).get('value')
        raise socket.timeout('timed out')
    finally:
        sock.close()


def effective_chrome_webrtc_policy(home, domain='com.google.Chrome'):
    if not home:
        return None
    try:
        snap = policy_snapshot(home, domain=domain)
    except OSError:
        return None
    for vals in snap.values():
        policy = vals.get('WebRtcIPHandling')
        if policy:
            return str(policy)
    return None


def _is_valid_disabled_udp_stats(stats):
    """Verify Chromium's exact disable_non_proxied_udp local-candidate stats signature."""
    if not isinstance(stats, list) or not stats or len(stats) > 16:
        return False
    for item in stats:
        if not isinstance(item, dict):
            return False
        if item.get('candidateType') != 'host':
            return False
        if item.get('protocol') != 'tcp' or item.get('tcpType') != 'active':
            return False
        if item.get('port') != 9 or item.get('address') not in ('0.0.0.0', '::'):
            return False
    return True


def _validate_observed_stats(stats, webrtc_policy):
    if stats is None:
        return
    if not isinstance(stats, list) or len(stats) > 64:
        raise CheckFailure('webrtc', 'ICE getStats 结果格式无效')
    for item in stats:
        if not isinstance(item, dict):
            raise CheckFailure('webrtc', 'ICE getStats 条目格式无效')
        ctype = item.get('candidateType', '')
        if ctype not in ('host', 'srflx', 'prflx', 'relay'):
            raise CheckFailure('webrtc', '未知 ICE getStats 候选类型')
        if ctype != 'host':
            raise CheckFailure('webrtc', 'getStats 发现外部 ICE 候选')
        if webrtc_policy == 'disable_non_proxied_udp' and item.get('protocol') == 'udp':
            raise CheckFailure('webrtc', 'disable_non_proxied_udp 策略下出现 UDP ICE 候选')
        addr = item.get('address', '')
        if addr:
            try:
                ip = ipaddress.ip_address(addr)
            except ValueError:
                if not re.fullmatch(r'[A-Za-z0-9-]+\.local', addr):
                    raise CheckFailure('webrtc', 'ICE getStats 地址格式无效')
            else:
                if ip.is_global:
                    raise CheckFailure('webrtc', 'ICE getStats 暴露公网接口地址')


def validate_probe_report(report, witness, expected_nonce, webrtc_policy=None):
    """Strictly validate the WebRTC/ICE and fixed-chain DNS witness evidence."""
    if not isinstance(report, dict) or report.get('nonce') != expected_nonce:
        raise CheckFailure('browser', '独立 Chrome 返回结果无效或会话不匹配')
    if report.get('error'):
        raise BrowserInconclusive('browser', '浏览器自检失败：' + str(report['error'])[:180])

    if report.get('localDataChannel') is True:
        control_mode = 'datachannel'
    elif (
        webrtc_policy == 'disable_non_proxied_udp'
        and report.get('controlGatheringState') == 'complete'
        and _is_valid_disabled_udp_stats(report.get('controlLocalCandidates'))
    ):
        control_mode = 'policy-disable-non-proxied-udp'
    else:
        reason = report.get('controlError') or 'ICE 正向对照未完成，不能用空地址列表判定通过'
        raise BrowserInconclusive('webrtc', str(reason)[:180])

    if report.get('observationComplete') is not True or report.get('observationMs') != OBSERVATION_MS:
        raise BrowserInconclusive('webrtc', '本轮 3 秒 ICE 观察未完成')

    candidates = report.get('candidates')
    if not isinstance(candidates, list) or len(candidates) > 64:
        raise CheckFailure('webrtc', 'ICE 结果格式无效')
    for item in candidates:
        if not isinstance(item, dict) or item.get('type') not in ('host', 'srflx', 'prflx', 'relay'):
            raise CheckFailure('webrtc', '未知 ICE 候选类型')
        if item['type'] != 'host':
            raise CheckFailure('webrtc', 'UDP 禁止策略下出现外部 ICE 候选')
        addr = item.get('address', '')
        try:
            ip = ipaddress.ip_address(addr)
        except ValueError:
            if not re.fullmatch(r'[A-Za-z0-9-]+\.local', addr):
                raise CheckFailure('webrtc', 'ICE 地址格式无效')
        else:
            if ip.is_global:
                raise CheckFailure('webrtc', 'ICE 暴露公网接口地址')

    _validate_observed_stats(report.get('observedLocalCandidates'), webrtc_policy)

    if witness.failure is not None:
        if witness.answered:
            raise CheckFailure('browser-dns', '本轮诊断 DNS 返回不符：' + witness.failure)
        raise BrowserInconclusive('browser-dns', '本轮诊断 DNS 未取得回应：' + witness.failure)
    seen = witness.observed()
    if 1 not in seen and witness.attempted:
        raise BrowserInconclusive('browser-dns', '本轮诊断 DNS 未在时限内取得回应；未判定为已泄漏')
    if 1 not in seen:
        raise BrowserInconclusive('browser-dns', '本轮浏览器 A 查询未到达本机受控解析路径；未判定为已泄漏')

    return {
        'checkedAt': time.time(),
        'candidateCount': len(candidates),
        'dnsTypes': sorted(seen),
        'nonce': expected_nonce,
        'controlMode': control_mode,
    }


def discover_diagnostic_browser(home=None, chrome_bin=None):
    """Auto-discover an installed Chromium-family browser for isolated CDP self-checks."""
    if chrome_bin is not None:
        if os.path.isfile(chrome_bin) and os.access(chrome_bin, os.X_OK):
            return {'bundleID': 'com.google.Chrome', 'name': 'Google Chrome', 'executable': str(chrome_bin)}
        return None
    roots = ['/Applications']
    if home:
        roots.append(os.path.join(str(home), 'Applications'))
    for bundle_id, name, app_name, rel_exec in DIAGNOSTIC_BROWSERS:
        for root in roots:
            candidate = os.path.join(root, app_name, rel_exec)
            if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return {'bundleID': bundle_id, 'name': name, 'executable': candidate}
    return None


def chrome_available(chrome_bin=None, home=None):
    return discover_diagnostic_browser(home=home, chrome_bin=chrome_bin) is not None


def run_isolated_chrome_probe(
    uid,
    gid,
    sidecar_port,
    core_auth=None,
    budget=STARTUP_BUDGET,
    heartbeat=None,
    chrome_bin=None,
    home=None,
    resolver=None,
    cancel_check=None,
):
    """Run one complete, zero-interference isolated Chromium WebRTC + DNS self-check."""
    if cancel_check:
        cancel_check()
    if home is None:
        try:
            home = pwd.getpwuid(uid).pw_dir
        except KeyError:
            home = None
    browser = discover_diagnostic_browser(home=home, chrome_bin=chrome_bin)
    if browser is None:
        raise CheckFailure('browser', '未找到可用的 Chromium 内核浏览器（Chrome / Chromium / Brave / Edge），无法执行独立 WebRTC / DNS 自检')
    resolved_bin = browser['executable']
    webrtc_policy = effective_chrome_webrtc_policy(home, domain=browser['bundleID'])

    nonce = secrets.token_hex(16)
    dns_name = nonce + SUFFIX
    witness = DNSWitness()
    witness.expect(nonce)

    proxy = DiagnosticProxy(witness, sidecar_port, core_auth=core_auth, resolver=resolver)
    proxy_thread = threading.Thread(target=proxy.serve_forever, daemon=True)
    proxy_thread.start()

    temp_dir = tempfile.mkdtemp(prefix='rg-chrome-', dir='/tmp')
    os.chmod(temp_dir, 0o700)
    if os.geteuid() == 0:
        os.chown(temp_dir, uid, gid)

    proc = None
    try:
        proxy_port = proxy.server_address[1]
        cmd_args = [
            resolved_bin,
            '--headless=new',
            f'--user-data-dir={temp_dir}',
            '--remote-debugging-port=0',
            f'--proxy-server=http://127.0.0.1:{proxy_port}',
            '--no-first-run',
            '--no-default-browser-check',
            '--disable-background-networking',
            '--disable-sync',
            '--disable-extensions',
            '--metrics-recording-only',
            'about:blank',
        ]
        popen_kwargs = {
            'stdout': subprocess.DEVNULL,
            'stderr': subprocess.DEVNULL,
            'start_new_session': True,
        }
        if os.geteuid() == 0:
            popen_kwargs['user'] = uid
            popen_kwargs['group'] = gid
        proc = subprocess.Popen(cmd_args, **popen_kwargs)

        port_file = os.path.join(temp_dir, 'DevToolsActivePort')
        deadline = time.monotonic() + budget
        devtools_port = None
        while time.monotonic() < deadline:
            if cancel_check:
                cancel_check()
            if proc.poll() is not None:
                raise BrowserInconclusive('browser', f'独立 Chrome 诊断进程提前退出（code={proc.returncode}）')
            if os.path.isfile(port_file):
                with open(port_file, 'r', encoding='utf-8') as f:
                    lines = f.read().splitlines()
                if lines and lines[0].strip().isdigit():
                    devtools_port = int(lines[0].strip())
                    break
            if heartbeat:
                heartbeat()
            time.sleep(0.1)
        if devtools_port is None:
            raise BrowserInconclusive('browser', f'独立 Chrome 未在 {budget:.0f} 秒内启动完成')

        # The script has its own budget: a slow start never shortens it.
        expression = PROBE_JS_TEMPLATE % (json.dumps(nonce), json.dumps(dns_name))
        try:
            report = _cdp_evaluate(devtools_port, expression, timeout=SCRIPT_BUDGET)
        except CheckFailure:
            raise
        except socket.timeout as error:
            raise BrowserInconclusive('browser', f'独立 Chrome 自检脚本未在 {SCRIPT_BUDGET:.0f} 秒内完成') from error
        except (OSError, EOFError, ValueError, RuntimeError, http.client.HTTPException) as error:
            raise BrowserInconclusive('browser', '与独立 Chrome 的调试连接中断：' + str(error)[:120]) from error
        return validate_probe_report(report, witness, nonce, webrtc_policy=webrtc_policy)
    finally:
        if proc is not None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
        proxy.shutdown()
        proxy.server_close()
        shutil.rmtree(temp_dir, ignore_errors=True)
