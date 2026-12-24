"""A Chrome self-check that only did not finish is run once more; evidence fails at once.
Startup and script have separate budgets, and closing the proxy never waits for a stalled lookup."""
import os
import socket
import threading
import time
import types
import unittest
from unittest.mock import Mock, patch

import chrome_probe
from chrome_probe import BrowserInconclusive, DNSWitness, validate_probe_report
from health import CheckFailure, Health
from resident import Resident
from support import make_resident

NONCE = 'n' * 32
GOOD = {
    'nonce': NONCE, 'localDataChannel': True, 'observationComplete': True,
    'observationMs': chrome_probe.OBSERVATION_MS, 'candidates': [], 'observedLocalCandidates': [],
}
EVIDENCE = {'checkedAt': 1.0, 'candidateCount': 0, 'dnsTypes': [1], 'nonce': NONCE, 'controlMode': 'datachannel'}


def witness(record=True):
    w = DNSWitness()
    w.expect(NONCE)
    if record:
        w.record(NONCE + chrome_probe.SUFFIX)
    return w


class ClassificationTests(unittest.TestCase):
    def test_runs_that_did_not_finish_are_inconclusive(self):
        no_answer = witness(record=False)
        no_answer.fail(NONCE + chrome_probe.SUFFIX, 'protected DNS failed')
        waiting = witness(record=False)
        waiting.claim(NONCE + chrome_probe.SUFFIX)
        cases = {
            'script error': (dict(GOOD, error='Error: boom'), witness()),
            'control timed out': (dict(GOOD, localDataChannel=False, controlError='ICE 本机正向对照超时'), witness()),
            'observation incomplete': (dict(GOOD, observationComplete=False), witness()),
            'DNS without answer': (GOOD, no_answer),
            'DNS never reached the proxy': (GOOD, witness(record=False)),
            'DNS still waiting on the chain': (GOOD, waiting),
        }
        for name, (report, w) in cases.items():
            with self.subTest(name), self.assertRaises(BrowserInconclusive):
                validate_probe_report(report, w, NONCE)

    def test_evidence_is_never_inconclusive(self):
        wrong = witness(record=False)
        wrong.fail(NONCE + chrome_probe.SUFFIX, '诊断域名没有返回匹配的 NXDOMAIN', answered=True)
        cases = {
            'external candidate': (dict(GOOD, candidates=[{'type': 'srflx', 'address': '8.8.8.8'}]), witness()),
            'public interface address': (dict(GOOD, candidates=[{'type': 'host', 'address': '8.8.8.8'}]), witness()),
            'wrong DNS answer': (GOOD, wrong),
            'session mismatch': (dict(GOOD, nonce='other'), witness()),
        }
        for name, (report, w) in cases.items():
            with self.subTest(name):
                with self.assertRaises(CheckFailure) as caught:
                    validate_probe_report(report, w, NONCE)
                self.assertNotIsInstance(caught.exception, BrowserInconclusive)


class FakeClock:
    """Monotonic time that only moves when the runner sleeps; Chrome writes its port at `ready`."""

    def __init__(self, ready):
        self.now = 0.0
        self.ready = ready
        self.user_data_dir = None

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds
        if self.now >= self.ready and self.user_data_dir:
            with open(os.path.join(self.user_data_dir, 'DevToolsActivePort'), 'w') as f:
                f.write('9222\n')


class RunnerBudgetTests(unittest.TestCase):
    def run_probe(self, ready, evaluate):
        clock = FakeClock(ready)

        def popen(args, **kwargs):
            clock.user_data_dir = next(a.split('=', 1)[1] for a in args if a.startswith('--user-data-dir='))
            proc = Mock(pid=4242)
            proc.poll.return_value = None
            return proc

        fake_time = types.SimpleNamespace(monotonic=clock.monotonic, sleep=clock.sleep, time=time.time)
        with patch('chrome_probe.time', fake_time), \
                patch('chrome_probe.subprocess.Popen', side_effect=popen), \
                patch('chrome_probe.os.killpg'), \
                patch('chrome_probe.discover_diagnostic_browser', return_value={'executable': '/bin/true', 'bundleID': 'com.google.Chrome'}), \
                patch('chrome_probe.effective_chrome_webrtc_policy', return_value=None), \
                patch('chrome_probe._cdp_evaluate', side_effect=evaluate) as cdp, \
                patch('chrome_probe.validate_probe_report', return_value=EVIDENCE):
            try:
                return chrome_probe.run_isolated_chrome_probe(uid=os.getuid(), gid=os.getgid(), sidecar_port=1), cdp
            except CheckFailure as error:
                return error, cdp

    def test_slow_start_never_shortens_the_script_budget(self):
        result, cdp = self.run_probe(ready=12.0, evaluate=lambda port, expr, timeout: GOOD)
        self.assertEqual(result, EVIDENCE)
        self.assertEqual(cdp.call_args.kwargs['timeout'], chrome_probe.SCRIPT_BUDGET)

    def test_script_budget_covers_the_scripts_own_worst_case(self):
        self.assertGreater(chrome_probe.SCRIPT_BUDGET, 6.3)

    def test_script_timeout_is_inconclusive_and_says_where(self):
        def stalled(port, expr, timeout):
            raise socket.timeout('timed out')
        result, _ = self.run_probe(ready=1.0, evaluate=stalled)
        self.assertIsInstance(result, BrowserInconclusive)
        self.assertIn('自检脚本未在 10 秒内完成', str(result))

    def test_lookup_still_waiting_is_named_as_such(self):
        w = witness(record=False)
        w.claim(NONCE + chrome_probe.SUFFIX)
        with self.assertRaisesRegex(BrowserInconclusive, '未在时限内取得回应'):
            validate_probe_report(GOOD, w, NONCE)

    def test_slow_start_under_load_within_startup_budget_succeeds(self):
        result, cdp = self.run_probe(ready=22.0, evaluate=lambda port, expr, timeout: GOOD)
        self.assertEqual(result, EVIDENCE)
        self.assertEqual(cdp.call_args.kwargs['timeout'], chrome_probe.SCRIPT_BUDGET)

    def test_chrome_that_never_starts_is_inconclusive(self):
        result, cdp = self.run_probe(ready=99.0, evaluate=lambda *a, **k: GOOD)
        self.assertIsInstance(result, BrowserInconclusive)
        self.assertIn(f'未在 {chrome_probe.STARTUP_BUDGET:.0f} 秒内启动完成', str(result))
        cdp.assert_not_called()

    def test_pause_cancel_aborts_chrome_wait_loop_and_cleans_up(self):
        from guardlib import PauseRequested

        clock = FakeClock(ready=99.0)
        ticks = [0]

        def cancel_after_two_polls():
            ticks[0] += 1
            if ticks[0] >= 3:
                raise PauseRequested('pause requested')

        def popen(args, **kwargs):
            clock.user_data_dir = next(a.split('=', 1)[1] for a in args if a.startswith('--user-data-dir='))
            proc = Mock(pid=4242)
            proc.poll.return_value = None
            return proc

        fake_time = types.SimpleNamespace(monotonic=clock.monotonic, sleep=clock.sleep, time=time.time)
        with patch('chrome_probe.time', fake_time), \
                patch('chrome_probe.subprocess.Popen', side_effect=popen), \
                patch('chrome_probe.os.killpg') as killpg, \
                patch('chrome_probe.discover_diagnostic_browser', return_value={'executable': '/bin/true', 'bundleID': 'com.google.Chrome'}), \
                patch('chrome_probe.effective_chrome_webrtc_policy', return_value=None):
            with self.assertRaises(PauseRequested):
                chrome_probe.run_isolated_chrome_probe(
                    uid=os.getuid(),
                    gid=os.getgid(),
                    sidecar_port=1,
                    cancel_check=cancel_after_two_polls,
                )
        killpg.assert_called()


class ProxyCloseTests(unittest.TestCase):
    def test_closing_the_proxy_does_not_wait_for_a_stalled_lookup(self):
        hole = socket.socket()
        hole.bind(('127.0.0.1', 0))
        hole.listen(4)
        held = []
        threading.Thread(target=lambda: held.append(hole.accept()), daemon=True).start()
        w = witness(record=False)
        proxy = chrome_probe.DiagnosticProxy(w, hole.getsockname()[1])
        threading.Thread(target=proxy.serve_forever, daemon=True).start()
        try:
            client = socket.create_connection(proxy.server_address, timeout=2)
            client.sendall(f'CONNECT {NONCE}{chrome_probe.SUFFIX}:443 HTTP/1.1\r\n\r\n'.encode())
            deadline = time.monotonic() + 2
            while not w.attempted and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(w.attempted)
            started = time.monotonic()
            proxy.shutdown()
            proxy.server_close()
            self.assertLess(time.monotonic() - started, 1.5)
            client.close()
        finally:
            hole.close()
            for conn, _ in held:
                conn.close()


class ResidentRecheckTests(unittest.TestCase):
    def resident(self, *outcomes):
        r = make_resident(self)
        r.m = {'uid': 501, 'gid': 20, 'sidecarPort': 17890}
        r.core_auth = 'guard:x'
        r.state = {}
        r.health = Health()
        r.health.begin()
        r.emit = Mock()
        r._enter_guarded = Mock()
        r.chrome_probe_runner = Mock(side_effect=list(outcomes))
        return r

    def test_inconclusive_run_is_run_once_more(self):
        r = self.resident(BrowserInconclusive('browser', '独立 Chrome 自检脚本未在 10 秒内完成'), EVIDENCE)
        with patch('resident.write_lease'):
            r._run_chrome_self_check(wake=False)
        self.assertEqual(r.chrome_probe_runner.call_count, 2)
        r.emit.assert_any_call('BROWSER_CHECK_REVERIFY', check='browser', error='独立 Chrome 自检脚本未在 10 秒内完成')
        r._enter_guarded.assert_called_once_with(False)

    def test_evidence_fails_without_a_second_run(self):
        r = self.resident(CheckFailure('webrtc', 'UDP 禁止策略下出现外部 ICE 候选'), EVIDENCE)
        with patch('resident.write_lease'), self.assertRaisesRegex(CheckFailure, '外部 ICE 候选'):
            r._run_chrome_self_check(wake=True)
        self.assertEqual(r.chrome_probe_runner.call_count, 1)
        r._enter_guarded.assert_not_called()

    def test_two_inconclusive_runs_fail_and_say_so(self):
        r = self.resident(BrowserInconclusive('browser-dns', '本轮诊断 DNS 未取得回应：x'),
                          BrowserInconclusive('browser-dns', '本轮诊断 DNS 未取得回应：y'))
        with patch('resident.write_lease'), self.assertRaises(CheckFailure) as caught:
            r._run_chrome_self_check(wake=False)
        self.assertEqual(caught.exception.check, 'browser-dns')
        self.assertIn('已复核一次', str(caught.exception))
        self.assertNotIsInstance(caught.exception, BrowserInconclusive)
        r._enter_guarded.assert_not_called()


if __name__ == '__main__':
    unittest.main()
