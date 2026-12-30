"""Tests for self-contained backend payload bundling, safe archive extraction, portable preflight, and DMG metadata."""
import io
import json
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import build
import install_bundled
import preflight
import upgrade_resident


def _make_tar(path: Path, members):
    with tarfile.open(path, 'w') as tf:
        for spec in members:
            info = tarfile.TarInfo(name=spec['name'])
            kind = spec.get('type', 'file')
            if kind == 'file':
                data = spec.get('data', b'ok')
                info.size = len(data)
                tf.addfile(info, io.BytesIO(data))
            elif kind == 'symlink':
                info.type = tarfile.SYMTYPE
                info.linkname = spec.get('linkname', '/etc/passwd')
                tf.addfile(info)
            elif kind == 'hardlink':
                info.type = tarfile.LNKTYPE
                info.linkname = spec.get('linkname', 'dist/manifest.json')
                tf.addfile(info)


class BundledDistributionTests(unittest.TestCase):
    def test_safe_extract_rejects_traversal_symlinks_and_missing_required(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            cases = [
                ('traversal', [{'name': '../escape.py', 'data': b'x'}]),
                ('absolute', [{'name': '/tmp/escape.py', 'data': b'x'}]),
                ('symlink', [{'name': 'daemon/evil.py', 'type': 'symlink', 'linkname': '/etc/passwd'}]),
                ('hardlink', [{'name': 'daemon/evil.py', 'type': 'hardlink', 'linkname': 'dist/manifest.json'}]),
                ('incomplete', [{'name': 'dist/manifest.json', 'data': b'{}'}]),
            ]
            for label, members in cases:
                with self.subTest(label=label):
                    archive = root / f'{label}.tar'
                    _make_tar(archive, members)
                    with self.assertRaises(RuntimeError):
                        install_bundled.safe_extract_payload(archive, root / f'out_{label}')

    def test_validate_target_user_checks_uid_bounds_and_admin_group(self):
        with self.assertRaises(RuntimeError):
            install_bundled.validate_target_user(0)
        with self.assertRaises(RuntimeError):
            install_bundled.validate_target_user(200)

        fake_user = Mock(pw_name='alice', pw_gid=20)
        fake_admin = Mock(gr_gid=80)
        with patch('install_bundled.pwd.getpwuid', return_value=fake_user), \
             patch('install_bundled.grp.getgrnam', return_value=fake_admin), \
             patch('install_bundled.os.getgrouplist', return_value=[20, 80]):
            self.assertIs(install_bundled.validate_target_user(501), fake_user)

        with patch('install_bundled.pwd.getpwuid', return_value=fake_user), \
             patch('install_bundled.grp.getgrnam', return_value=fake_admin), \
             patch('install_bundled.os.getgrouplist', return_value=[20]):
            with self.assertRaises(RuntimeError):
                install_bundled.validate_target_user(501)

    def test_backend_payload_archive_roundtrips_and_passes_sha256_verification(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            fake_dist = root / 'dist'
            fake_dist.mkdir()
            canary = fake_dist / 'GuardExecCanary'
            sleep_bin = fake_dist / 'SleepFence'
            canary.write_bytes(b'canary-bin-bytes')
            sleep_bin.write_bytes(b'sleep-bin-bytes')
            build.write_manifest(fake_dist, canary, sleep_bin)

            archive = root / 'payload' / 'backend.tar'
            build.write_backend_payload_archive(fake_dist, archive)
            self.assertTrue(archive.is_file())

            extracted = install_bundled.safe_extract_payload(archive, root / 'extracted')
            manifest, payload = upgrade_resident.load_verified_payload(
                manifest_path=extracted / 'dist' / 'manifest.json',
                daemon_dir=extracted / 'daemon',
                dist_dir=extracted / 'dist',
            )
            self.assertEqual(manifest['backendRevision'], build.load_backend_revision())
            self.assertEqual(payload['GuardExecCanary'], b'canary-bin-bytes')
            self.assertEqual(payload['SleepFence'], b'sleep-bin-bytes')
            self.assertTrue((extracted / 'scripts' / 'install_fresh.py').is_file())
            self.assertTrue((extracted / 'scripts' / 'upgrade_resident.py').is_file())
            for module in build.PRODUCTION_MODULES:
                self.assertIn(module, payload)

    def test_preflight_portable_bundle_uses_bundled_installer_without_dev_path(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            payload = root / 'payload' / 'backend.tar'
            installer = root / 'tools' / 'install_bundled.py'
            payload.parent.mkdir(parents=True)
            installer.parent.mkdir(parents=True)
            payload.write_bytes(b'tar')
            installer.write_text('#!/usr/bin/env python3\n')
            with patch.multiple(
                preflight,
                SOURCE_ROOT_FILE=root / 'tools' / 'source-root',
                BUNDLED_PAYLOAD=payload,
                BUNDLED_INSTALLER=installer,
                SERVICE_PLIST=root / 'absent.plist',
            ):
                item = preflight.check_daemon()
                self.assertFalse(item['passed'])
                self.assertEqual(item['actionKind'], 'open_url')
                self.assertEqual(item['actionLabel'], '安装后台保护服务')
                self.assertEqual(item['actionValue'], installer.as_uri())
                self.assertNotIn('secondaryValue', item)
                self.assertNotIn('secondaryLabel', item)

    def test_dmg_first_open_guide_and_deployment_target(self):
        self.assertEqual(build.MACOS_DEPLOYMENT_TARGET, '14.0')
        self.assertEqual(build.APPLE_SILICON_TARGET, 'arm64-apple-macos14.0')
        self.assertEqual(build.INTEL_TARGET, 'x86_64-apple-macos14.0')
        self.assertEqual(build.resolve_arches(None, dmg=True), ('arm64', 'x86_64'))
        self.assertEqual(build.resolve_arches('universal', dmg=False), ('arm64', 'x86_64'))
        self.assertEqual(build.resolve_arches('x86_64', dmg=True), ('x86_64',))
        self.assertEqual(build.dmg_filename('1.0.10', ('arm64', 'x86_64')), 'RouteGuard-1.0.10-universal.dmg')
        self.assertEqual(build.dmg_filename('1.0.10', ('arm64',)), 'RouteGuard-1.0.10-arm64.dmg')
        self.assertEqual(build.dmg_filename('1.0.10', ('x86_64',)), 'RouteGuard-1.0.10-x86_64.dmg')
        self.assertIn('Intel', build.FIRST_OPEN_GUIDE_TEXT)
        self.assertIn('Applications', build.FIRST_OPEN_GUIDE_TEXT)
        self.assertIn('仍要打开', build.FIRST_OPEN_GUIDE_TEXT)
        self.assertIn('安装后台保护服务', build.FIRST_OPEN_GUIDE_TEXT)


if __name__ == '__main__':
    unittest.main()
