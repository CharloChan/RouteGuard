import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / 'scripts' / 'install.command'


class InstallCommandTests(unittest.TestCase):
    """Runs a copy of install.command beside a stand-in preflight.py; nothing is installed."""

    def run_with(self, preflight_exit, *args):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'scripts').mkdir()
            (root / 'daemon').mkdir()
            shutil.copy2(SCRIPT, root / 'scripts' / 'install.command')
            (root / 'daemon' / 'preflight.py').write_text(f"print('  stand-in checklist')\nraise SystemExit({preflight_exit})\n")
            # A sudo on PATH that records being called, in case the script ever reached it.
            (root / 'bin').mkdir()
            sudo = root / 'bin' / 'sudo'
            sudo.write_text('#!/bin/sh\necho SUDO-CALLED\nexit 99\n')
            sudo.chmod(0o755)
            p = subprocess.run([str(root / 'scripts' / 'install.command'), *args], stdin=subprocess.DEVNULL,
                               capture_output=True, text=True, timeout=30, env={'PATH': f'{root / "bin"}:/usr/bin:/bin'})
            return p.returncode, p.stdout

    def test_missing_prerequisite_stops_before_anything_is_installed(self):
        for args in ((), ('--check-only',)):
            with self.subTest(args=args):
                code, out = self.run_with(1, *args)
                self.assertEqual(code, 1)
                self.assertIn('stand-in checklist', out)
                self.assertIn('请先完成上面标 ✗ 的项目', out)
                self.assertNotIn('1/3', out)
                self.assertNotIn('SUDO-CALLED', out)

    def test_check_only_never_installs(self):
        code, out = self.run_with(0, '--check-only')
        self.assertEqual(code, 0)
        self.assertIn('只检查模式：未安装或修改任何内容。', out)
        self.assertNotIn('1/3', out)
        self.assertNotIn('SUDO-CALLED', out)


if __name__ == '__main__':
    unittest.main()
