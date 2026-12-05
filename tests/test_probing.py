"""Probing:
1. Native TLS DoH Resolver (no curl subprocess, keep-alive reuse, single stale-EOF recovery, no fresh retry, A-only)
2. Isolated Chrome CDP probe validation & DNSWitness single-use latching
3. NetworkWatcher event-driven notifications & fallback
4. Tiered scheduling in Resident.tick() (no 0.25s check_structure storm!)
5. Lock-free cached_status fast path
6. A/B-tier fault handling (wrong IP -> immediate trip; timeout -> freeze-verify or strict)
"""
import concurrent.futures
import json
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import chrome_probe
import ipv4_gateway
import network_watch
import resident
from health import CheckFailure, Health
from support import make_resident


class FakeTLSSocket:
    def __init__(self, responses):
        self.responses = list(responses)
        self.sent = []
        self.closed = False
        self._buf = b''

    def sendall(self, data):
        self.sent.append(data)
        if not self.responses:
            raise EOFError('no more fake responses')
        nxt = self.responses.pop(0)
        if isinstance(nxt, BaseException):
            raise nxt
        self._buf = nxt

    def recv(self, n):
        if not self._buf:
            return b''
        out, self._buf = self._buf[:n], self._buf[n:]
        return out

    def settimeout(self, _):
        pass

    def close(self):
        self.closed = True


class NativeDoHResolverTests(unittest.TestCase):
    def _http_json(self, payload, keep_alive=True):
        body = json.dumps(payload).encode('utf-8')
        conn = 'keep-alive' if keep_alive else 'close'
        return (
            f'HTTP/1.1 200 OK\r\nContent-Type: application/dns-json\r\n'
            f'Content-Length: {len(body)}\r\nConnection: {conn}\r\n\r\n'
        ).encode('ascii') + body

    def test_native_doh_uses_no_subprocess_and_reuses_keepalive_tls_connection(self):
        sock = FakeTLSSocket(
            [
                self._http_json({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '1.2.3.4'}]}),
                self._http_json({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '5.6.7.8'}]}),
            ]
        )
        resolver = ipv4_gateway.Resolver(17890, auth='u:p')
        opened = []

        def fake_open():
            opened.append(1)
            return sock

        resolver._open_tls_locked = fake_open
        self.assertEqual(resolver('one.example.com'), '1.2.3.4')
        self.assertEqual(resolver('two.example.com'), '5.6.7.8')
        # Reused the exact same persistent TLS socket without reconnecting!
        self.assertEqual(len(opened), 1)
        self.assertEqual(len(sock.sent), 2)
        # Cache hit avoids any further network call
        self.assertEqual(resolver('one.example.com'), '1.2.3.4')
        self.assertEqual(resolver.hits, 1)
        self.assertEqual(resolver.queries, 2)
        resolver.close()
        self.assertTrue(sock.closed)

    def test_stale_idle_keepalive_eof_reconnects_once_but_fresh_failure_never_retries(self):
        stale_sock = FakeTLSSocket([b''])  # empty read => idle keep-alive EOF
        fresh_sock = FakeTLSSocket(
            [self._http_json({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '8.8.4.4'}]})]
        )
        failing_sock = FakeTLSSocket([OSError('upstream reset')])
        pool = [fresh_sock, failing_sock]

        resolver = ipv4_gateway.Resolver(17890, doh_endpoints=(ipv4_gateway.DOH_ENDPOINTS[0],))
        resolver._tls_sock = stale_sock
        resolver._open_tls_locked = lambda: pool.pop(0)

        # Idle keep-alive closed before response -> transparently opens fresh_sock
        self.assertEqual(resolver('recover.example.com'), '8.8.4.4')
        self.assertTrue(stale_sock.closed)

        # Fresh connection error -> MUST NOT retry
        resolver._tls_sock = None
        with self.assertRaisesRegex(OSError, 'protected DNS failed'):
            resolver('fail.example.com')
        self.assertEqual(len(pool), 0)

    def test_ipv6_only_and_private_ip_answers_are_rejected(self):
        sock = FakeTLSSocket(
            [
                self._http_json({'Status': 0, 'Answer': [{'type': 28, 'TTL': 60, 'data': '2606:4700::1111'}]}),
                self._http_json({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '192.168.1.1'}]}),
            ]
        )
        resolver = ipv4_gateway.Resolver(17890, doh_endpoints=(ipv4_gateway.DOH_ENDPOINTS[0],))
        resolver._open_tls_locked = lambda: sock
        with self.assertRaisesRegex(OSError, 'IPv6 fallback prohibited'):
            resolver('v6only.example.com')
        with self.assertRaisesRegex(ValueError, 'public IPv4 required'):
            resolver('lan.example.com')

    def test_chunked_doh_response_with_trailers_drains_cleanly_for_keepalive(self):
        body1 = json.dumps({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '1.2.3.4'}]}).encode('utf-8')
        body2 = json.dumps({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '5.6.7.8'}]}).encode('utf-8')
        chunked1 = (
            b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n'
            + f'{len(body1):x}\r\n'.encode('ascii')
            + body1
            + b'\r\n0\r\nX-Trailer-A: 1\r\nX-Trailer-B: 2\r\n\r\n'
        )
        resp2 = self._http_json({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '5.6.7.8'}]})
        sock = FakeTLSSocket([chunked1, resp2])
        resolver = ipv4_gateway.Resolver(17890, doh_endpoints=(ipv4_gateway.DOH_ENDPOINTS[0],))
        resolver._open_tls_locked = lambda: sock
        self.assertEqual(resolver('chunked1.example.com'), '1.2.3.4')
        self.assertEqual(resolver('chunked2.example.com'), '5.6.7.8')
        self.assertEqual(len(sock.sent), 2)

    def test_single_flight_deduplicates_same_host_and_pool_parallelizes_distinct_hosts(self):
        import threading
        import time

        gate = threading.Event()
        started = threading.Event()
        opened = []

        class BlockingTLSSocket(FakeTLSSocket):
            def recv(self, size):
                started.set()
                gate.wait(timeout=3)
                return super().recv(size)

        resolver = ipv4_gateway.Resolver(17890, doh_endpoints=(ipv4_gateway.DOH_ENDPOINTS[0],), max_concurrent=4)

        def open_same():
            s = BlockingTLSSocket([self._http_json({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': '1.2.3.4'}]})])
            opened.append(s)
            return s

        resolver._open_tls_locked = open_same
        out = []
        t1 = threading.Thread(target=lambda: out.append(resolver('same.example.com')))
        t2 = threading.Thread(target=lambda: out.append(resolver('same.example.com')))
        t1.start()
        self.assertTrue(started.wait(timeout=2))
        t2.start()
        time.sleep(0.05)
        gate.set()
        t1.join(timeout=3); t2.join(timeout=3)
        self.assertEqual(out, ['1.2.3.4', '1.2.3.4'])
        self.assertEqual(len(opened), 1)
        self.assertEqual(resolver.queries, 1)
        self.assertEqual(resolver.hits, 1)

        # Distinct hosts open parallel sockets simultaneously (barrier proves true concurrency).
        barrier = threading.Barrier(2, timeout=3)
        resolver2 = ipv4_gateway.Resolver(17890, doh_endpoints=(ipv4_gateway.DOH_ENDPOINTS[0],), max_concurrent=4)
        socks_opened = []

        class BarrierTLSSocket(FakeTLSSocket):
            def recv(self, size):
                barrier.wait()
                return super().recv(size)

        def open_parallel():
            idx = len(socks_opened)
            ip = '1.2.3.4' if idx == 0 else '5.6.7.8'
            s = BarrierTLSSocket([self._http_json({'Status': 0, 'Answer': [{'type': 1, 'TTL': 60, 'data': ip}]})])
            socks_opened.append(s)
            return s

        resolver2._open_tls_locked = open_parallel
        results = {}
        ta = threading.Thread(target=lambda: results.__setitem__('a', resolver2('a.example.com')))
        tb = threading.Thread(target=lambda: results.__setitem__('b', resolver2('b.example.com')))
        ta.start(); tb.start()
        ta.join(timeout=3); tb.join(timeout=3)
        self.assertEqual(len(socks_opened), 2)
        self.assertEqual(set(results.values()), {'1.2.3.4', '5.6.7.8'})
        resolver2.close()
        self.assertTrue(all(s.closed for s in socks_opened))


class IsolatedChromeProbeTests(unittest.TestCase):
    def test_dns_witness_latches_first_failure_and_blocks_replay(self):
        w = chrome_probe.DNSWitness()
        w.expect('abc123')
        name = 'abc123' + chrome_probe.SUFFIX
        self.assertTrue(w.claim(name))
        self.assertFalse(w.claim(name))
        w.fail(name, 'timeout')
        self.assertFalse(w.record(name))
        self.assertEqual(w.failure, 'timeout')

    def test_validate_probe_report_enforces_positive_control_ice_and_dns(self):
        w = chrome_probe.DNSWitness()
        nonce = 'deadbeef'
        w.expect(nonce)
        w.record(nonce + chrome_probe.SUFFIX)
        good = {
            'nonce': nonce,
            'localDataChannel': True,
            'observationComplete': True,
            'observationMs': 3000,
            'candidates': [{'type': 'host', 'address': '192.168.1.10'}, {'type': 'host', 'address': 'abc-123.local'}],
        }
        ev = chrome_probe.validate_probe_report(good, w, nonce)
        self.assertEqual(ev['candidateCount'], 2)
        self.assertEqual(ev['dnsTypes'], [1])

        # Positive control failure must be rejected even with empty candidates
        bad_pc = {**good, 'localDataChannel': False, 'candidates': []}
        with self.assertRaises(CheckFailure):
            chrome_probe.validate_probe_report(bad_pc, w, nonce)

        # Any srflx / relay / global IP must fail
        for cand in [{'type': 'srflx', 'address': '1.2.3.4'}, {'type': 'relay', 'address': '1.2.3.4'}, {'type': 'host', 'address': '8.8.8.8'}]:
            with self.assertRaises(CheckFailure):
                chrome_probe.validate_probe_report({**good, 'candidates': [cand]}, w, nonce)

        # Missing DNS witness must fail
        empty_w = chrome_probe.DNSWitness()
        empty_w.expect(nonce)
        with self.assertRaises(CheckFailure):
            chrome_probe.validate_probe_report(good, empty_w, nonce)

    def test_validate_probe_report_accepts_verified_disable_non_proxied_udp_policy(self):
        w = chrome_probe.DNSWitness()
        nonce = 'cafebabe'
        w.expect(nonce)
        w.record(nonce + chrome_probe.SUFFIX)
        policy_stats = [
            {'candidateType': 'host', 'protocol': 'tcp', 'tcpType': 'active', 'address': '0.0.0.0', 'port': 9},
            {'candidateType': 'host', 'protocol': 'tcp', 'tcpType': 'active', 'address': '::', 'port': 9},
        ]
        report = {
            'nonce': nonce,
            'localDataChannel': False,
            'controlGatheringState': 'complete',
            'controlLocalCandidates': policy_stats,
            'observationComplete': True,
            'observationMs': 3000,
            'candidates': [],
            'observedLocalCandidates': policy_stats,
        }
        # Without host-side policy confirmation, must still fail closed.
        with self.assertRaises(CheckFailure):
            chrome_probe.validate_probe_report(report, w, nonce, webrtc_policy=None)

        # With host-side policy confirmation and exact stats signature, passes honestly.
        ev = chrome_probe.validate_probe_report(report, w, nonce, webrtc_policy='disable_non_proxied_udp')
        self.assertEqual(ev['controlMode'], 'policy-disable-non-proxied-udp')
        self.assertEqual(ev['candidateCount'], 0)

        # Empty stats or UDP candidate in getStats must still fail closed.
        with self.assertRaises(CheckFailure):
            chrome_probe.validate_probe_report(
                {**report, 'controlLocalCandidates': []}, w, nonce, webrtc_policy='disable_non_proxied_udp'
            )
        with self.assertRaises(CheckFailure):
            chrome_probe.validate_probe_report(
                {**report, 'observedLocalCandidates': [{'candidateType': 'host', 'protocol': 'udp', 'address': '192.168.1.2', 'port': 50000}]},
                w,
                nonce,
                webrtc_policy='disable_non_proxied_udp',
            )


class NetworkWatcherTests(unittest.TestCase):
    def test_consume_change_is_edge_triggered(self):
        nw = network_watch.NetworkWatcher('en0')
        self.assertFalse(nw.consume_change())
        nw.changed.set()
        self.assertTrue(nw.consume_change())
        self.assertFalse(nw.consume_change())


class ResidentProbeTierTests(unittest.TestCase):
    def _resident(self):
        r = make_resident(self)
        r.m = {
            'interface': 'en0',
            'tun': 'utun4',
            'expectedIP': '24.249.30.21',
            'expectedChain': ['DMIT', 'Cox02'],
            'frontIP': '1.1.1.1',
            'frontPort': 443,
            'sidecarPort': 17890,
            'gatewayPort': 17891,
            'uid': 501,
            'gid': 20,
            'apps': [{'path': '/Applications/Business.app', 'name': 'Business', 'executable': '/Applications/Business.app/Contents/MacOS/Business'}],
        }
        r.state = {'phase': 'GUARDED', 'strictLaunchGateAvailable': True}
        r.fw = Mock()
        r.fw.maintenance = {'interface': 'en0', 'server': '192.168.1.1', 'network': '192.168.1.0/24'}
        r.gate = Mock()
        r.health = Health()
        r.health.begin()
        r.connectivity = Mock()
        r.connectivity.poll.return_value = False
        r.connectivity.value = {'status': 'unknown', 'samples': []}
        r.connectivity.history = []
        r.cooldown = Mock()
        r.cooldown.deadline = None
        r.cooldown.remaining.return_value = None
        r.frozen = {}
        r._transient_frozen = False
        r.business_gateway = Mock()
        r.gateway = Mock()
        r.gateway.resolve.needs_refresh.return_value = False
        r.network_watcher = network_watch.NetworkWatcher('en0')
        r.startup_browser_verified = True
        r.browser_last_evidence = {'checkedAt': 100.0}
        r.browser_generation = 'gen1'
        r.fault_history = []
        r.events = []
        r._status_lock = threading.Lock()
        r._cached_status = None
        r.config_job = None
        r.candidate = None
        r.config_error = None
        r.config_generation = 0
        r.last_structure = 100.0
        r.last_network_check = 100.0
        r.last_lease = 100.0
        r.last_status_refresh = 100.0
        r.last_security = 100.0
        r.last_wake_check = 100.0
        r.last_inventory = 100.0
        r.last_leak = 100.0
        r.last_proof = 100.0
        r.last_warm = 100.0
        r.last_probe = 100.0
        r.inventory_job = None
        r.leak_job = None
        r.proof_job = None
        r.ip_job = None
        r.warm_job = None
        r.pool = Mock()
        r.emit = Mock()
        r.freeze = Mock()
        r.thaw = Mock()
        r.check_structure = Mock()
        return r

    def test_tiered_tick_skips_structure_check_between_intervals_and_wakes_on_network_event(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident()
            with patch('resident.RUN', base), patch('resident.BASE', base), patch('resident.continuous', return_value=100.5), patch(
                'resident.write_lease'
            ) as lease:
                r.tick()
                r.check_structure.assert_not_called()
                lease.assert_not_called()

            # Triggering an OS network event wakes check_structure immediately!
            r.network_watcher.changed.set()
            with patch('resident.RUN', base), patch('resident.BASE', base), patch('resident.continuous', return_value=100.6), patch(
                'resident.write_lease'
            ):
                r.tick()
                r.check_structure.assert_called_once()

            # Advancing past STRUCTURE_CHECK_INTERVAL & LEASE_INTERVAL triggers both cleanly.
            r.network_watcher.changed.clear()
            r.check_structure.reset_mock()
            with patch('resident.RUN', base), patch('resident.BASE', base), patch(
                'resident.continuous', return_value=100.0 + resident.STRUCTURE_CHECK_INTERVAL + 0.5
            ), patch('resident.write_lease') as lease:
                r.tick()
                r.check_structure.assert_called_once()
                lease.assert_called_once()

    def test_tier_a_wrong_ip_never_uses_freeze_verify(self):
        r = self._resident()
        fut = concurrent.futures.Future()
        fut.set_result(
            [
                {'service': 'ipify', 'ip': '9.9.9.9', 'code': 0},
                {'service': 'cf', 'ip': '24.249.30.21', 'code': 0},
            ]
        )
        r.ip_job = (fut, 100.0)
        with self.assertRaisesRegex(CheckFailure, '与预期基准不符'):
            r.poll_exit_probe(101.0)
        r.freeze.assert_not_called()

    def test_tier_b_timeout_in_freeze_verify_freezes_and_recovers_if_probe_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident()
            fut = concurrent.futures.Future()
            fut.set_result(
                [
                    {'service': 'ipify', 'ip': None, 'code': 28},
                    {'service': 'cf', 'ip': None, 'code': 28},
                ]
            )
            r.ip_job = (fut, 100.0)
            r.probe = Mock(
                return_value=[
                    {'service': 'ipify', 'ip': '24.249.30.21', 'code': 0},
                    {'service': 'cf', 'ip': '24.249.30.21', 'code': 0},
                ]
            )
            with patch('resident.BASE', base), patch('resident.RUN', base), patch('guard_service.BASE', base), patch('guard_service.RUN', base):
                r.poll_exit_probe(101.0)
            r.business_gateway.close_tunnels.assert_called_once()
            r.freeze.assert_called_once()
            r.thaw.assert_called_once()
            self.assertFalse(r._transient_frozen)
            events = [call.args[0] for call in r.emit.call_args_list]
            self.assertEqual(events, ['TRANSIENT_PROBE_TIMEOUT_FROZEN', 'TRANSIENT_PROBE_RECOVERED'])

    def test_tier_b_timeout_escalates_if_verify_probe_still_fails(self):
        r = self._resident()
        fut = concurrent.futures.Future()
        fut.set_result([{'service': 'ipify', 'ip': None, 'code': 28}, {'service': 'cf', 'ip': None, 'code': 28}])
        r.ip_job = (fut, 100.0)
        r.probe = Mock(return_value=[{'service': 'ipify', 'ip': None, 'code': 28}, {'service': 'cf', 'ip': None, 'code': 28}])
        with self.assertRaisesRegex(CheckFailure, '冻结复核后'):
            r.poll_exit_probe(101.0)
        r.freeze.assert_called_once()
        r.thaw.assert_not_called()
        self.assertFalse(r.business_permitted())

    def test_persistent_fault_history(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            r = self._resident()
            with patch('resident.BASE', base):
                r._persist_fault({'at': 123.0, 'reason': 'tun down', 'failedChecks': ['tun']})
                loaded = r._load_fault_history()
                self.assertEqual(len(loaded), 1)
                self.assertEqual(loaded[0]['reason'], 'tun down')


if __name__ == '__main__':
    unittest.main()
