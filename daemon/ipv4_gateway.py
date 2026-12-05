#!/usr/bin/env python3
"""High-concurrency local SOCKS5 CONNECT gateway with native persistent DoH (A-only).

Invariants:
- TCP CONNECT only; no UDP ASSOCIATE, no IPv6, no direct fallback, no destination logging.
- Resolves domains over the fixed upstream SOCKS5 chain via native TLS DoH (1.1.1.1),
  never forking subprocesses (curl) on the data plane.
- Always sends a public IPv4 literal (never a domain) to the exit proxy.
"""
import asyncio
import collections
import copy
import hmac
import http.client
import ipaddress
import json
import socket
import ssl
import struct
import threading
import time
import urllib.parse

from guardlib import EXIT_PROBE_HOSTS, continuous as cache_clock

DOH_HOST = '1.1.1.1'
DOH_PORT = 443
DOH_ENDPOINTS = (
    ('1.1.1.1', 443, '/dns-query', '1.1.1.1', '1.1.1.1'),
    ('8.8.8.8', 443, '/resolve', 'dns.google', '8.8.8.8'),
)
MAX_DOH_BODY = 65536
DOH_MAX_CONCURRENT = 4
DEFAULT_MAX_CONNECTIONS = 1024
DEFAULT_IDLE_TIMEOUT = 600.0


def exact(sock, count):
    """Read exactly `count` bytes from a blocking socket."""
    buf = b''
    while len(buf) < count:
        chunk = sock.recv(count - len(buf))
        if not chunk:
            raise EOFError('short SOCKS frame')
        buf += chunk
    return buf


def public4(value):
    """Validate and normalize a globally routable IPv4 address string."""
    addr = ipaddress.ip_address(value)
    if addr.version != 4 or not addr.is_global:
        raise ValueError('public IPv4 required')
    return str(addr)


def socks_connect(port, host, dstport, auth=None, observe=None, timeout=5):
    """Open a blocking SOCKS5 TCP CONNECT tunnel to an IPv4 literal over loopback."""
    mark = observe or (lambda stage: None)
    mark('upstream_tcp')
    sock = socket.create_connection(('127.0.0.1', port), timeout=timeout)
    try:
        mark('upstream_auth')
        sock.sendall(b'\x05\x01' + (b'\x02' if auth else b'\x00'))
        if exact(sock, 2) != b'\x05' + (b'\x02' if auth else b'\x00'):
            raise OSError('SOCKS authentication rejected')
        if auth:
            user, password = (part.encode() for part in auth.split(':', 1))
            sock.sendall(
                b'\x01'
                + bytes([len(user)])
                + user
                + bytes([len(password)])
                + password
            )
            if exact(sock, 2) != b'\x01\x00':
                raise OSError('SOCKS credentials rejected')
        mark('upstream_connect')
        addr_bytes = b'\x01' + socket.inet_aton(public4(host))
        sock.sendall(b'\x05\x01\x00' + addr_bytes + struct.pack('!H', dstport))
        ver, code, _, kind = exact(sock, 4)
        if ver != 5 or code or kind not in (1, 3, 4):
            raise OSError('upstream SOCKS failed')
        extra_len = {1: 4, 4: 16}.get(kind, 0) if kind != 3 else exact(sock, 1)[0]
        exact(sock, extra_len)
        exact(sock, 2)
        return sock
    except BaseException:
        sock.close()
        raise


def _read_http_json_response(sock):
    """Read one HTTP/1.1 response from a blocking TLS socket, returning (status, body, keep_alive)."""
    raw = b''
    while b'\r\n\r\n' not in raw:
        chunk = sock.recv(4096)
        if not chunk:
            if not raw:
                raise EOFError('idle keep-alive closed')
            raise EOFError('truncated HTTP headers')
        raw += chunk
        if len(raw) > 16384:
            raise OSError('DoH response headers too large')

    head, rest = raw.split(b'\r\n\r\n', 1)
    lines = head.decode('latin-1').split('\r\n')
    status_parts = lines[0].split(' ', 2)
    if len(status_parts) < 2:
        raise OSError('invalid HTTP status line')
    status = int(status_parts[1])

    headers = {}
    for line in lines[1:]:
        if ':' in line:
            k, v = line.split(':', 1)
            headers[k.strip().lower()] = v.strip()

    keep_alive = headers.get('connection', '').lower() != 'close'
    te = headers.get('transfer-encoding', '').lower()

    if 'chunked' in te:
        body_parts = []
        buf = rest
        total = 0
        while True:
            while b'\r\n' not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    raise EOFError('truncated chunked size')
                buf += chunk
            size_line, buf = buf.split(b'\r\n', 1)
            chunk_size = int(size_line.split(b';', 1)[0].strip(), 16)
            if chunk_size == 0:
                # RFC 9112: empty trailer ends immediately with CRLF; non-empty trailers end with CRLF CRLF.
                trailer_limit = 16384
                while True:
                    if buf.startswith(b'\r\n'):
                        buf = buf[2:]
                        break
                    end_idx = buf.find(b'\r\n\r\n')
                    if end_idx != -1:
                        buf = buf[end_idx + 4:]
                        break
                    if len(buf) > trailer_limit:
                        raise OSError('DoH response trailers too large')
                    more = sock.recv(4096)
                    if not more:
                        keep_alive = False
                        break
                    buf += more
                break
            total += chunk_size
            if total > MAX_DOH_BODY:
                raise OSError('DoH response body too large')
            while len(buf) < chunk_size + 2:
                more = sock.recv(min(8192, chunk_size + 2 - len(buf)))
                if not more:
                    raise EOFError('truncated chunked body')
                buf += more
            body_parts.append(buf[:chunk_size])
            buf = buf[chunk_size + 2:]
        body = b''.join(body_parts)
    elif 'content-length' in headers:
        length = int(headers['content-length'])
        if length < 0 or length > MAX_DOH_BODY:
            raise OSError('DoH response body too large')
        buf = rest
        while len(buf) < length:
            more = sock.recv(min(8192, length - len(buf)))
            if not more:
                raise EOFError('truncated Content-Length body')
            buf += more
        body = buf[:length]
    else:
        keep_alive = False
        buf = rest
        while len(buf) <= MAX_DOH_BODY:
            more = sock.recv(8192)
            if not more:
                break
            buf += more
        if len(buf) > MAX_DOH_BODY:
            raise OSError('DoH response body too large')
        body = buf

    return status, body, keep_alive


class Resolver:
    """Native TLS DoH (A-only) resolver over the fixed SOCKS5 chain with concurrent keep-alive pooling and single-flight deduplication."""

    def __init__(
        self,
        port,
        auth=None,
        ssl_context=None,
        doh_host=DOH_HOST,
        doh_port=DOH_PORT,
        doh_endpoints=None,
        max_concurrent=DOH_MAX_CONCURRENT,
    ):
        self.auth = auth
        self.port = port
        self.doh_host = doh_host
        self.doh_port = doh_port
        if doh_endpoints is not None:
            self.endpoints = tuple(doh_endpoints)
        elif doh_host == DOH_HOST and doh_port == DOH_PORT:
            self.endpoints = DOH_ENDPOINTS
        else:
            self.endpoints = ((doh_host, doh_port, '/dns-query', doh_host, doh_host),)
        self._endpoint_index = 0
        self.ssl_context = ssl_context or ssl.create_default_context()
        self.cache = {}
        self.lock = threading.Lock()
        self._conn_lock = threading.Lock()
        self._pool_lock = threading.Lock()
        self._max_concurrent = max(1, int(max_concurrent))
        self._pool_sem = threading.Semaphore(self._max_concurrent)
        self._tls_sock = None
        self._idle_socks = []
        self._pool_gen = 0
        self._inflight_lock = threading.Lock()
        self._inflight = {}
        self.hits = 0
        self.queries = 0

    @staticmethod
    def _close_socket(sock):
        if sock is None:
            return
        try:
            sock.close()
        except OSError:
            pass

    def close(self):
        with self._pool_lock:
            self._pool_gen += 1
            sockets = []
            if self._tls_sock is not None:
                sockets.append(self._tls_sock)
                self._tls_sock = None
            if self._idle_socks:
                sockets.extend(sock for _, sock in self._idle_socks)
                self._idle_socks.clear()
        for sock in sockets:
            self._close_socket(sock)

    def _close_pooled_locked(self):
        self._close_socket(self._tls_sock)
        self._tls_sock = None
        for _, sock in self._idle_socks:
            self._close_socket(sock)
        self._idle_socks.clear()

    def _open_tls_endpoint(self, endpoint):
        ip, port, _, _, tls_sni = endpoint
        raw = socks_connect(self.port, ip, port, auth=self.auth, timeout=5)
        try:
            raw.settimeout(5)
            tls_sock = self.ssl_context.wrap_socket(raw, server_hostname=tls_sni)
            tls_sock.settimeout(5)
            return tls_sock
        except BaseException:
            raw.close()
            raise

    def _open_tls_locked(self):
        return self._open_tls_endpoint(self.endpoints[self._endpoint_index])

    def _open_socket_for(self, endpoint_idx):
        # Preserve test/caller overrides of _open_tls_locked on the primary endpoint.
        if endpoint_idx == self._endpoint_index or '_open_tls_locked' in self.__dict__:
            return self._open_tls_locked()
        return self._open_tls_endpoint(self.endpoints[endpoint_idx])

    def _checkout_socket(self, endpoint_idx):
        with self._pool_lock:
            gen = self._pool_gen
            if self._tls_sock is not None and endpoint_idx == self._endpoint_index:
                sock = self._tls_sock
                self._tls_sock = None
                return sock, True, gen
            for i, (idx, sock) in enumerate(self._idle_socks):
                if idx == endpoint_idx:
                    self._idle_socks.pop(i)
                    return sock, True, gen
            return None, False, gen

    def _return_socket(self, sock, endpoint_idx, gen):
        close_now = False
        with self._pool_lock:
            if gen != self._pool_gen or endpoint_idx != self._endpoint_index:
                close_now = True
            elif self._tls_sock is None:
                self._tls_sock = sock
            elif len(self._idle_socks) < self._max_concurrent - 1:
                self._idle_socks.append((endpoint_idx, sock))
            else:
                close_now = True
        if close_now:
            self._close_socket(sock)

    def _promote_endpoint(self, endpoint_idx):
        stale = []
        with self._pool_lock:
            if self._endpoint_index == endpoint_idx:
                return
            self._endpoint_index = endpoint_idx
            if self._tls_sock is not None:
                stale.append(self._tls_sock)
                self._tls_sock = None
            kept = []
            for idx, sock in self._idle_socks:
                if idx == endpoint_idx:
                    kept.append((idx, sock))
                else:
                    stale.append(sock)
            self._idle_socks = kept
        for sock in stale:
            self._close_socket(sock)

    def _query_endpoint_locked(self, name, endpoint):
        try:
            endpoint_idx = self.endpoints.index(endpoint)
        except ValueError:
            endpoint_idx = self._endpoint_index
        _, _, path_base, http_host, _ = endpoint
        path = path_base + '?' + urllib.parse.urlencode({'name': name, 'type': 'A'})
        request = (
            f'GET {path} HTTP/1.1\r\n'
            f'Host: {http_host}\r\n'
            f'Accept: application/dns-json\r\n'
            f'Connection: keep-alive\r\n\r\n'
        ).encode('ascii')

        sock, reused, gen = self._checkout_socket(endpoint_idx)
        for attempt in range(2 if reused else 1):
            if sock is None:
                with self._pool_lock:
                    gen = self._pool_gen
                sock = self._open_socket_for(endpoint_idx)
            try:
                sock.sendall(request)
                status, body, keep_alive = _read_http_json_response(sock)
                if status != 200:
                    self._close_socket(sock)
                    sock = None
                    raise OSError(f'protected DNS HTTP status {status}')
                data = json.loads(body)
                if endpoint_idx != self._endpoint_index:
                    self._promote_endpoint(endpoint_idx)
                if keep_alive:
                    self._return_socket(sock, endpoint_idx, gen)
                else:
                    self._close_socket(sock)
                sock = None
                return data
            except (EOFError, BrokenPipeError, ConnectionResetError):
                self._close_socket(sock)
                sock = None
                # Only recover a stale idle keep-alive socket once; never retry a fresh failure.
                if attempt == 0 and reused:
                    reused = False
                    continue
                raise OSError('protected DNS failed') from None
            except (OSError, ValueError, ssl.SSLError, http.client.HTTPException) as exc:
                self._close_socket(sock)
                sock = None
                raise OSError('protected DNS failed') from exc

    def _doh_request(self, name):
        with self._pool_sem:
            last_error = None
            total = len(self.endpoints)
            with self._pool_lock:
                start_idx = self._endpoint_index
            for offset in range(total):
                endpoint_idx = (start_idx + offset) % total
                try:
                    data = self._query_endpoint_locked(name, self.endpoints[endpoint_idx])
                    if endpoint_idx != self._endpoint_index:
                        self._promote_endpoint(endpoint_idx)
                    return data
                except OSError as exc:
                    last_error = exc
            raise last_error or OSError('protected DNS failed')

    def _resolve_uncached(self, name):
        data = self._doh_request(name)
        if data.get('Status') != 0:
            raise OSError('DNS failed')
        values = [public4(x['data']) for x in data.get('Answer', []) if x.get('type') == 1]
        if not values:
            raise OSError('no public A record; IPv6 fallback prohibited')

        # CNAME and A TTLs both constrain the cache. Never use an expired answer on error.
        ttl = min(
            [300]
            + [max(0, int(x.get('TTL', 0))) for x in data.get('Answer', []) if x.get('type') in (1, 5)]
        )
        if ttl > 0:
            with self.lock:
                if len(self.cache) >= 512:
                    now = cache_clock()
                    self.cache = {k: v for k, v in self.cache.items() if v[0] > now}
                if len(self.cache) < 512:
                    self.cache[name] = (cache_clock() + ttl, values[0])
        return values[0]

    def __call__(self, host, refresh=False):
        try:
            ipaddress.ip_address(host)
        except ValueError:
            pass
        else:
            return public4(host)

        name = host.encode('idna').decode('ascii')
        if len(name) > 253 or any(
            c not in 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-'
            for c in name
        ):
            raise ValueError('invalid DNS name')

        with self.lock:
            cached = self.cache.get(name)
            if not refresh and cached and cached[0] > cache_clock():
                self.hits += 1
                return cached[1]

        # Single-flight deduplication: concurrent callers for the same host share one DoH query.
        with self._inflight_lock:
            entry = self._inflight.get(name)
            if entry is None:
                event = threading.Event()
                box = {}
                self._inflight[name] = (event, box)
                leader = True
            else:
                event, box = entry
                leader = False

        if not leader:
            event.wait()
            if 'error' in box:
                raise box['error']
            with self.lock:
                self.hits += 1
            return box['value']

        with self.lock:
            self.queries += 1
        try:
            value = self._resolve_uncached(name)
            box['value'] = value
            return value
        except BaseException as exc:
            box['error'] = exc
            raise
        finally:
            with self._inflight_lock:
                self._inflight.pop(name, None)
            event.set()

    def needs_refresh(self, names):
        with self.lock:
            now = cache_clock()
            return any(name not in self.cache or self.cache[name][0] - now < 15 for name in names)


class ProbeTrace:
    """Bounded, in-memory protocol milestones. Only enabled on the probe gateway.

    Never record authentication, HTTP payloads, URLs, or business destinations.
    """

    def __init__(self, enabled=False):
        self.enabled = enabled
        self.lock = threading.Lock()
        self.rows = collections.deque(maxlen=64)
        self.sequence = 0
        self.active = 0
        self.peak = 0
        self.rejected = 0

    def begin(self, peer):
        if not self.enabled:
            return None
        with self.lock:
            self.sequence += 1
            self.active += 1
            self.peak = max(self.peak, self.active)
            row = {
                'id': self.sequence,
                'peerPort': peer[1] if peer else 0,
                'started': time.monotonic(),
                'startedAt': time.time(),
                'stage': 'client_handshake',
                'milestones': [],
                'activeAtStart': self.active,
                'finished': False,
            }
            self.rows.append(row)
            return row

    def mark(self, row, stage, host=None):
        if row is None:
            return
        with self.lock:
            row['stage'] = stage
            row['milestones'].append(
                {'stage': stage, 'ms': round((time.monotonic() - row['started']) * 1000, 3)}
            )
            if host in EXIT_PROBE_HOSTS:
                row['host'] = host

    def end(self, row, error=None):
        if row is None:
            return
        with self.lock:
            row['finished'] = True
            row['durationMs'] = round((time.monotonic() - row['started']) * 1000, 3)
            self.active -= 1
            if error is not None:
                row['error'] = {'type': type(error).__name__, 'errno': getattr(error, 'errno', None)}

    def resolved(self, row, address):
        if row is not None:
            with self.lock:
                row['resolvedIPv4'] = public4(address)

    def transferred(self, row, direction, size):
        if row is not None:
            with self.lock:
                row[direction] = row.get(direction, 0) + size

    def reject(self):
        if self.enabled:
            with self.lock:
                self.rejected += 1

    def snapshot(self, since):
        with self.lock:
            return {
                'active': self.active,
                'peakActive': self.peak,
                'rejected': self.rejected,
                'requests': [
                    {k: copy.deepcopy(v) for k, v in r.items() if k != 'started'}
                    for r in self.rows
                    if r['started'] >= since
                ],
            }


async def _async_socks_connect(port, host, dstport, auth=None, observe=None, timeout=5):
    """Non-blocking SOCKS5 CONNECT to an IPv4 literal over loopback."""
    mark = observe or (lambda stage: None)
    mark('upstream_tcp')
    reader, writer = await asyncio.wait_for(asyncio.open_connection('127.0.0.1', port), timeout=timeout)
    try:
        mark('upstream_auth')
        method = b'\x02' if auth else b'\x00'
        writer.write(b'\x05\x01' + method)
        await writer.drain()
        reply = await asyncio.wait_for(reader.readexactly(2), timeout=timeout)
        if reply != b'\x05' + method:
            raise OSError('SOCKS authentication rejected')
        if auth:
            user, password = (part.encode() for part in auth.split(':', 1))
            writer.write(
                b'\x01' + bytes([len(user)]) + user + bytes([len(password)]) + password
            )
            await writer.drain()
            auth_reply = await asyncio.wait_for(reader.readexactly(2), timeout=timeout)
            if auth_reply != b'\x01\x00':
                raise OSError('SOCKS credentials rejected')
        mark('upstream_connect')
        addr_bytes = b'\x01' + socket.inet_aton(public4(host))
        writer.write(b'\x05\x01\x00' + addr_bytes + struct.pack('!H', dstport))
        await writer.drain()
        head = await asyncio.wait_for(reader.readexactly(4), timeout=timeout)
        ver, code, _, kind = head
        if ver != 5 or code or kind not in (1, 3, 4):
            raise OSError('upstream SOCKS failed')
        if kind == 3:
            domain_len = (await asyncio.wait_for(reader.readexactly(1), timeout=timeout))[0]
            await asyncio.wait_for(reader.readexactly(domain_len + 2), timeout=timeout)
        else:
            await asyncio.wait_for(reader.readexactly({1: 4, 4: 16}[kind] + 2), timeout=timeout)
        return reader, writer
    except BaseException:
        writer.close()
        try:
            await writer.wait_closed()
        except OSError:
            pass
        raise


class Gateway:
    """Asyncio-backed SOCKS5 CONNECT server with a ThreadingTCPServer-compatible API."""

    def __init__(
        self,
        port,
        upstream,
        resolver=None,
        auth=None,
        permitted=None,
        trace_probes=False,
        max_connections=DEFAULT_MAX_CONNECTIONS,
        idle_timeout=DEFAULT_IDLE_TIMEOUT,
    ):
        self.trace = ProbeTrace(trace_probes)
        self.permitted = permitted or (lambda: True)
        self.auth = auth
        self.upstream = upstream
        self.resolve = resolver or Resolver(upstream, auth=auth)
        self.max_connections = int(max_connections)
        self.idle_timeout = float(idle_timeout)
        self.stopping = threading.Event()

        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            self._sock.bind(('127.0.0.1', port))
            self._sock.listen(min(512, max(128, self.max_connections)))
            self._sock.setblocking(False)
        except BaseException:
            self._sock.close()
            raise
        self.server_address = self._sock.getsockname()

        self._loop = None
        self._server = None
        self._ready = threading.Event()
        self._done = threading.Event()
        self._writers = set()
        self._relay_activity = {}
        self._active_count = 0
        self._count_lock = threading.Lock()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.shutdown()
        self.server_close()

    def serve_forever(self):
        loop = asyncio.new_event_loop()
        self._loop = loop
        asyncio.set_event_loop(loop)
        try:
            loop.run_until_complete(self._run(loop))
        finally:
            pending = asyncio.all_tasks(loop)
            for task in pending:
                task.cancel()
            if pending:
                loop.run_until_complete(asyncio.gather(*pending, return_exceptions=True))
            loop.close()
            self._done.set()

    async def _run(self, loop):
        self._server = await asyncio.start_server(self._handle_client, sock=self._sock, backlog=256)
        self._ready.set()
        watcher = asyncio.create_task(self._watch_permitted())
        try:
            async with self._server:
                await self._server.serve_forever()
        except asyncio.CancelledError:
            pass
        finally:
            watcher.cancel()
            await asyncio.gather(watcher, return_exceptions=True)
            self._close_all_writers_in_loop()

    async def _watch_permitted(self):
        """Single lightweight coroutine revoking all tunnels immediately if permitted() flips False."""
        while not self.stopping.is_set():
            if self._writers and not self.permitted():
                self._close_all_writers_in_loop()
            await asyncio.sleep(0.2)

    def _close_all_writers_in_loop(self):
        for writer in list(self._writers):
            try:
                transport = writer.transport
                if transport is not None:
                    transport.abort()
                else:
                    writer.close()
            except OSError:
                pass
        self._writers.clear()

    def close_tunnels(self):
        """Immediately abort all live client & upstream tunnels."""
        loop = self._loop
        if loop is not None and not loop.is_closed():
            try:
                loop.call_soon_threadsafe(self._close_all_writers_in_loop)
            except RuntimeError:
                pass

    def shutdown(self):
        self.stopping.set()
        loop = self._loop
        if loop is not None and not loop.is_closed():
            def _stop():
                self._close_all_writers_in_loop()
                if self._server is not None:
                    self._server.close()
                for task in asyncio.all_tasks(loop):
                    task.cancel()

            try:
                loop.call_soon_threadsafe(_stop)
            except RuntimeError:
                pass
            self._done.wait(timeout=5)

    def server_close(self):
        self.stopping.set()
        self.close_tunnels()
        if hasattr(self.resolve, 'close'):
            self.resolve.close()
        try:
            self._sock.close()
        except OSError:
            pass

    async def _pipe(self, reader, writer, row, direction):
        loop = asyncio.get_running_loop()
        shared = self._relay_activity.get(writer)
        if shared is None:
            shared = [loop.time()]
        poll = min(30.0, max(0.05, self.idle_timeout))
        try:
            while not self.stopping.is_set():
                try:
                    data = await asyncio.wait_for(reader.read(65536), timeout=poll)
                except asyncio.TimeoutError:
                    if self.stopping.is_set() or not self.permitted():
                        return
                    if loop.time() - shared[0] >= self.idle_timeout:
                        return
                    continue
                if not data:
                    return
                if not self.permitted() or self.stopping.is_set():
                    return
                shared[0] = loop.time()
                writer.write(data)
                await writer.drain()
                self.trace.transferred(row, direction, len(data))
        except (OSError, asyncio.CancelledError):
            return

    async def _handle_client(self, reader, writer):
        with self._count_lock:
            if self.stopping.is_set() or self._active_count >= self.max_connections:
                self.trace.reject()
                writer.close()
                return
            self._active_count += 1

        peer = writer.get_extra_info('peername')
        row = self.trace.begin(peer)
        up_writer = None
        established = False
        error = None
        self._writers.add(writer)
        loop = asyncio.get_running_loop()

        try:
            ver, nmethods = await asyncio.wait_for(reader.readexactly(2), timeout=6)
            methods = await asyncio.wait_for(reader.readexactly(nmethods), timeout=6)
            expected_method = 2 if self.auth else 0
            if ver != 5 or expected_method not in methods:
                raise ValueError('SOCKS5 authentication required')
            writer.write(b'\x05' + bytes([expected_method]))
            await writer.drain()

            if self.auth:
                if (await asyncio.wait_for(reader.readexactly(1), timeout=6)) != b'\x01':
                    raise ValueError('invalid SOCKS auth')
                ulen = (await asyncio.wait_for(reader.readexactly(1), timeout=6))[0]
                user = (await asyncio.wait_for(reader.readexactly(ulen), timeout=6)).decode()
                plen = (await asyncio.wait_for(reader.readexactly(1), timeout=6))[0]
                password = (await asyncio.wait_for(reader.readexactly(plen), timeout=6)).decode()
                if not hmac.compare_digest(user + ':' + password, self.auth):
                    raise ValueError('SOCKS auth rejected')
                writer.write(b'\x01\x00')
                await writer.drain()

            ver, cmd_code, rsv, kind = await asyncio.wait_for(reader.readexactly(4), timeout=6)
            if ver != 5 or cmd_code != 1 or rsv != 0:
                raise ValueError('TCP CONNECT only')
            if kind == 1:
                host = socket.inet_ntoa(await asyncio.wait_for(reader.readexactly(4), timeout=6))
            elif kind == 3:
                dlen = (await asyncio.wait_for(reader.readexactly(1), timeout=6))[0]
                host = (await asyncio.wait_for(reader.readexactly(dlen), timeout=6)).decode('ascii')
            else:
                raise ValueError('IPv6 prohibited')
            dstport = struct.unpack('!H', await asyncio.wait_for(reader.readexactly(2), timeout=6))[0]
            if not dstport:
                raise ValueError('invalid port')
            if not self.permitted():
                raise ValueError('business access is restricted')

            self.trace.mark(row, 'dns', host)
            resolved_ip = await loop.run_in_executor(None, lambda: public4(self.resolve(host)))
            self.trace.resolved(row, resolved_ip)
            if self.stopping.is_set() or not self.permitted():
                return

            up_reader, up_writer = await _async_socks_connect(
                self.upstream,
                resolved_ip,
                dstport,
                auth=self.auth,
                observe=lambda stage: self.trace.mark(row, stage),
                timeout=5,
            )
            self._writers.add(up_writer)
            for w in (writer, up_writer):
                sock = w.get_extra_info('socket')
                if sock is not None:
                    try:
                        sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
                    except OSError:
                        pass
            if not self.permitted():
                return

            writer.write(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
            await writer.drain()
            established = True
            self.trace.mark(row, 'relay')

            shared_activity = [loop.time()]
            self._relay_activity[writer] = shared_activity
            self._relay_activity[up_writer] = shared_activity

            t1 = asyncio.create_task(self._pipe(reader, up_writer, row, 'clientBytes'))
            t2 = asyncio.create_task(self._pipe(up_reader, writer, row, 'upstreamBytes'))
            done, pending = await asyncio.wait({t1, t2}, return_when=asyncio.FIRST_COMPLETED)
            for task in pending:
                task.cancel()
            await asyncio.gather(*pending, *done, return_exceptions=True)
        except (OSError, ValueError, EOFError, asyncio.IncompleteReadError, asyncio.TimeoutError, asyncio.CancelledError) as exc:
            error = exc
            if not established and not self.stopping.is_set():
                try:
                    writer.write(b'\x05\x04\x00\x01' + b'\0' * 6)
                    await writer.drain()
                except OSError:
                    pass
        finally:
            self.trace.end(row, error)
            self._writers.discard(writer)
            self._relay_activity.pop(writer, None)
            if up_writer is not None:
                self._writers.discard(up_writer)
                self._relay_activity.pop(up_writer, None)
                up_writer.close()
            writer.close()
            with self._count_lock:
                self._active_count -= 1


if __name__ == '__main__':
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--upstream', type=int, required=True)
    args = parser.parse_args()
    with Gateway(args.port, args.upstream) as server:
        server.serve_forever()
