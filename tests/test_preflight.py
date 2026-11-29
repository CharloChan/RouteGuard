import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

import preflight

CONTRACT_FIELDS = {'id', 'title', 'reason', 'passed', 'detail', 'actionKind', 'actionLabel', 'actionValue',
                   'secondaryLabel', 'secondaryValue', 'commandPreview', 'showsToggleDiagram', 'helpSteps'}
SANTA_LINE = '*\t*\tZMCG7MLDV9\tcom.northpolesec.santa.daemon (2026.9)\tSanta Endpoint Security Extension\t[activated enabled]\n'


class FakeMac:
    """A temporary machine: every prerequisite present unless a test removes it."""

    def __init__(self, root):
        self.root = Path(root)
        self.xcode = True
        self.extensions = SANTA_LINE
        self.santa_answers = True
        self.tun = {'enable': True, 'device': 'utun1024'}
        self.daemon = {'phase': 'PAUSED'}
        self.apps = self.root / 'Applications'
        for app, rel in (('Clash Verge.app', ''), ('Santa.app', 'Contents/MacOS/santactl'), ('Google Chrome.app', 'Contents/MacOS/Google Chrome')):
            self.make(self.apps / app / rel if rel else self.apps / app, executable=bool(rel))
        self.plist = self.root / 'LaunchDaemons' / 'local.routeguard.plist'
        self.make(self.plist)

    @staticmethod
    def make(path, executable=False):
        if not executable and not path.suffix == '.plist':
            path.mkdir(parents=True, exist_ok=True)
            return
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('')
        path.chmod(0o755 if executable else 0o644)

    def run(self, args):
        if args[0] == '/usr/bin/xcode-select':
            return (0 if self.xcode else 2), ''
        if args[0] == '/usr/bin/systemextensionsctl':
            return 0, self.extensions
        if args[1:] == ['status', '--json']:
            return (0 if self.santa_answers else 1), ''
        raise AssertionError(args)

    def unix_get(self, path, url):
        if self.tun is None:
            raise ConnectionRefusedError()
        return {'tun': self.tun}

    def control(self, path):
        if self.daemon is None:
            raise ConnectionRefusedError()
        return self.daemon

    def report(self):
        with patch.multiple(preflight, SANTACTL=self.apps / 'Santa.app/Contents/MacOS/santactl',
                            CLASH_APP=self.apps / 'Clash Verge.app', APPLICATIONS=self.apps, HOME=self.root / 'home',
                            SERVICE_PLIST=self.plist, SOURCE_ROOT_FILE=self.root / 'absent', _run=self.run,
                            _unix_get=self.unix_get, _control_status=self.control):
            return preflight.report()


class PreflightTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.mac = FakeMac(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def items(self):
        r = self.mac.report()
        return r, {x['id']: x for x in r['items']}

    def test_complete_machine_is_ready_and_follows_the_contract(self):
        r, items = self.items()
        self.assertTrue(r['ready'])
        self.assertEqual([x['id'] for x in r['items']], ['xcode_clt', 'clash_tun', 'santa_ext', 'santa_fda', 'chrome', 'daemon'])
        for x in r['items']:
            self.assertLessEqual(set(x), CONTRACT_FIELDS)
            self.assertIn(x.get('actionKind', 'none'), ('open_settings', 'copy_command', 'open_url', 'none'))
        json.dumps(r, ensure_ascii=False)

    def test_each_missing_prerequisite_fails_only_its_own_item(self):
        cases = {
            'xcode_clt': lambda m: setattr(m, 'xcode', False),
            'clash_tun': lambda m: setattr(m, 'tun', {'enable': False, 'device': 'utun1024'}),
            'santa_ext': lambda m: setattr(m, 'extensions', SANTA_LINE.replace('[activated enabled]', '[activated waiting for user]')),
            'santa_fda': lambda m: setattr(m, 'santa_answers', False),
            'chrome': lambda m: (m.apps / 'Google Chrome.app/Contents/MacOS/Google Chrome').unlink(),
            'daemon': lambda m: m.plist.unlink(),
        }
        for failing, breaks in cases.items():
            with self.subTest(failing=failing):
                with tempfile.TemporaryDirectory() as folder:
                    self.mac = FakeMac(folder)
                    breaks(self.mac)
                    r, items = self.items()
                    self.assertFalse(r['ready'])
                    # Full Disk Access can only be confirmed once the extension runs.
                    expected = [failing, 'santa_fda'] if failing == 'santa_ext' else [failing]
                    self.assertEqual([k for k, v in items.items() if not v['passed']], expected)
                    self.assertTrue(items[failing]['actionValue'])

    def test_clash_states_are_told_apart(self):
        self.mac.tun = None
        self.assertEqual(self.items()[1]['clash_tun']['detail'], '服务模式未开启或 Clash 未运行')
        self.mac.tun = {'enable': True, 'device': 'en0'}
        self.assertEqual(self.items()[1]['clash_tun']['detail'], 'TUN 模式未开启')
        (self.mac.apps / 'Clash Verge.app').rmdir()
        item = self.items()[1]['clash_tun']
        self.assertEqual((item['detail'], item['actionKind']), ('未检测到应用', 'open_url'))

    def test_santa_access_waits_for_the_extension_and_never_asks_a_missing_santa(self):
        self.mac.extensions = ''
        items = self.items()[1]
        self.assertEqual((items['santa_ext']['passed'], items['santa_fda']['detail']), (False, '等待系统扩展'))
        (self.mac.apps / 'Santa.app/Contents/MacOS/santactl').unlink()
        self.assertEqual(self.items()[1]['santa_ext']['detail'], '未检测到应用')

    def test_installed_but_silent_daemon_is_not_ready(self):
        self.mac.daemon = None
        item = self.items()[1]['daemon']
        self.assertEqual((item['passed'], item['detail']), (False, '已安装但未响应'))
        self.mac.daemon = {'error': 'control request failed'}
        self.assertFalse(self.items()[1]['daemon']['passed'])

    def test_install_command_points_at_the_source_tree_quoted(self):
        with tempfile.TemporaryDirectory() as folder:
            marker = Path(folder) / 'source-root'
            marker.write_text('/Users/a b/线路保护\n')
            with patch.multiple(preflight, SOURCE_ROOT_FILE=marker, SERVICE_PLIST=Path(folder) / 'absent.plist'):
                self.assertEqual(preflight.install_command(), "'/Users/a b/线路保护/scripts/install.command'")
                # The checklist opens the installer itself (Terminal runs it) and offers the command as a copy.
                item = preflight.check_daemon()
                self.assertEqual((item['actionKind'], item['secondaryValue']), ('open_url', preflight.install_command()))
                self.assertEqual(item['actionValue'], 'file:///Users/a%20b/%E7%BA%BF%E8%B7%AF%E4%BF%9D%E6%8A%A4/scripts/install.command')
        with patch.object(preflight, 'SOURCE_ROOT_FILE', Path('/nonexistent/source-root')):
            self.assertEqual(preflight.install_command(), str(Path(preflight.__file__).resolve().parent.parent / 'scripts' / 'install.command'))

    def test_browser_check_finds_the_same_browsers_as_the_daemon(self):
        (self.mac.apps / 'Google Chrome.app/Contents/MacOS/Google Chrome').unlink()
        exe = self.mac.root / 'home/Applications/Brave Browser.app/Contents/MacOS/Brave Browser'
        self.mac.make(exe, executable=True)
        item = self.items()[1]['chrome']
        self.assertEqual((item['passed'], item['detail']), (True, '使用 Brave Browser'))
        exe.chmod(0o644)
        self.assertFalse(self.items()[1]['chrome']['passed'])

    def test_exit_status_says_whether_installation_can_proceed(self):
        def run(report):
            with patch.object(preflight, 'report', return_value=report), redirect_stdout(io.StringIO()) as out:
                return preflight.main([]), out.getvalue()
        ok = {'passed': True, 'detail': 'd', 'title': 't'}
        self.assertEqual(run({'ready': False, 'items': [{**ok, 'id': 'chrome'}, {**ok, 'id': 'daemon', 'passed': False}]})[0], 0)
        code, text = run({'ready': False, 'items': [{**ok, 'id': 'chrome', 'passed': False, 'actionKind': 'copy_command', 'actionValue': 'brew x'}]})
        self.assertEqual(code, 1)
        self.assertIn('终端运行：brew x', text)

    def test_constants_match_the_daemon(self):
        import chrome_probe
        import guardlib
        import launch_gate
        self.assertEqual(preflight.SANTACTL, launch_gate.CTL)
        self.assertEqual((preflight.SANTA_TEAM, preflight.SANTA_EXTENSION), (launch_gate.TEAM, launch_gate.EXT))
        self.assertEqual(preflight.DIAGNOSTIC_BROWSERS, chrome_probe.DIAGNOSTIC_BROWSERS)
        self.assertEqual(preflight.SERVICE_LABEL, guardlib.LABEL)
        self.assertEqual(preflight.CONTROL_SOCKET, guardlib.RUN / 'control.sock')

    def test_app_expects_the_daemon_revision(self):
        import re
        import resident
        swift = (Path(__file__).resolve().parent.parent / 'app' / 'LiveGuard.swift').read_text()
        expected = re.search(r'static let backendRevision = (\d+)', swift)
        self.assertEqual(int(expected.group(1)), resident.BACKEND_REVISION)


if __name__ == '__main__':
    unittest.main()
