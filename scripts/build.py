#!/usr/bin/env python3
"""Unified RouteGuard builder: compiles native helpers, builds the macOS app,
generates dist/manifest.json with SHA-256 digests, and optionally runs tests.
Zero dependency on temporary work/ directories.
"""
import argparse
import hashlib
import json
import os
import platform
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

MACOS_DEPLOYMENT_TARGET = '14.0'
APPLE_SILICON_TARGET = f'arm64-apple-macos{MACOS_DEPLOYMENT_TARGET}'
INTEL_TARGET = f'x86_64-apple-macos{MACOS_DEPLOYMENT_TARGET}'
SUPPORTED_ARCHES = ('arm64', 'x86_64')


def native_arch() -> str:
    return 'x86_64' if platform.machine().lower() in ('x86_64', 'amd64') else 'arm64'


def target_triple(arch: str) -> str:
    if arch not in SUPPORTED_ARCHES:
        raise ValueError(f'unsupported macOS architecture: {arch}')
    return f'{arch}-apple-macos{MACOS_DEPLOYMENT_TARGET}'


def resolve_arches(arch_arg: str = None, dmg: bool = False):
    """Return tuple of target architectures: --dmg defaults to Universal 2 (arm64 + x86_64);
    local dev builds default to the host machine's native architecture for speed."""
    if arch_arg == 'universal' or (arch_arg is None and dmg):
        return SUPPORTED_ARCHES
    if arch_arg in SUPPORTED_ARCHES:
        return (arch_arg,)
    if arch_arg in (None, 'native'):
        return (native_arch(),)
    raise ValueError(f'unsupported --arch value: {arch_arg}')


def dmg_filename(version: str, arches) -> str:
    arch_label = 'universal' if set(arches) == set(SUPPORTED_ARCHES) else arches[0]
    return f'RouteGuard-{version}-{arch_label}.dmg'


def compile_swift_binary(sources, output: Path, arches, env, cache_flags, extra_flags=()):
    """Compile Swift sources for one arch or lipo-combine arm64 + x86_64 into Universal 2."""
    if len(arches) == 1:
        subprocess.run(
            [
                'swiftc',
                '-O',
                '-target',
                target_triple(arches[0]),
                *cache_flags,
                *extra_flags,
                *[str(s) for s in sources],
                '-o',
                str(output),
            ],
            env=env,
            check=True,
        )
        return
    slices = []
    try:
        for arch in arches:
            slice_out = output.with_name(f'{output.name}.{arch}')
            subprocess.run(
                [
                    'swiftc',
                    '-O',
                    '-target',
                    target_triple(arch),
                    *cache_flags,
                    *extra_flags,
                    *[str(s) for s in sources],
                    '-o',
                    str(slice_out),
                ],
                env=env,
                check=True,
            )
            slices.append(slice_out)
        subprocess.run(['lipo', '-create', *[str(s) for s in slices], '-output', str(output)], check=True)
    finally:
        for s in slices:
            s.unlink(missing_ok=True)

ROOT = Path(__file__).resolve().parent.parent
DAEMON_DIR = ROOT / 'daemon'
HELPERS_DIR = ROOT / 'helpers'
APP_DIR = ROOT / 'app'
DOCS_DIR = ROOT / 'docs'
TESTS_DIR = ROOT / 'tests'
DIST_DIR = ROOT / 'dist'

PRODUCTION_MODULES = [
    'boot_runtime.py',
    'chrome_probe.py',
    'configuration.py',
    'connectivity.py',
    'delegates.py',
    'domain_learning.py',
    'guard_service.py',
    'guardlib.py',
    'health.py',
    'ipv4_gateway.py',
    'launch_gate.py',
    'leak_checks.py',
    'lifecycle.py',
    'network_watch.py',
    'protected_apps.py',
    'proxy_clients.py',
    'recovery.py',
    'redact.py',
    'resident.py',
    'self_profile.py',
]

APP_SWIFT_SOURCES = [
    'LiveGuard.swift',
    'LiquidGlassEngine.swift',
    'GuardDesignSystem.swift',
    'OnboardingViews.swift',
    'UnifiedGuard.swift',
    'DailyViews.swift',
    'WiFiIncident.swift',
    'GuardApp.swift',
]


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_backend_revision() -> int:
    sys.path.insert(0, str(DAEMON_DIR))
    import resident
    return int(resident.BACKEND_REVISION)


def list_vendor_files():
    vendor = DAEMON_DIR / 'vendor'
    if not vendor.exists():
        return []
    return [
        str(p.relative_to(DAEMON_DIR))
        for p in sorted(vendor.rglob('*'))
        if p.is_file() and (p.suffix == '.py' or p.name.endswith('LICENSE.txt'))
    ]


def swift_env_and_cache(tmp_root: Path):
    cache_dir = tmp_root / 'module-cache'
    cache_dir.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env['TMPDIR'] = str(tmp_root)
    return env, ['-module-cache-path', str(cache_dir)]


def build_helpers(dist: Path, arches=None):
    arches = tuple(arches) if arches else (native_arch(),)
    dist.mkdir(parents=True, exist_ok=True)
    canary_bin = dist / 'GuardExecCanary'
    clang_arch_flags = []
    for arch in arches:
        clang_arch_flags.extend(['-arch', arch])
    subprocess.run(
        [
            'clang',
            '-O2',
            *clang_arch_flags,
            f'-mmacosx-version-min={MACOS_DEPLOYMENT_TARGET}',
            str(HELPERS_DIR / 'GuardExecCanary.c'),
            '-o',
            str(canary_bin),
        ],
        check=True,
    )
    canary_bin.chmod(0o755)

    sleep_bin = dist / 'SleepFence'
    with tempfile.TemporaryDirectory(prefix='routeguard-swift-', dir='/tmp') as tmp:
        env, cache_flags = swift_env_and_cache(Path(tmp))
        compile_swift_binary(
            [HELPERS_DIR / 'SleepFence.swift'],
            sleep_bin,
            arches,
            env,
            cache_flags,
            extra_flags=['-import-objc-header', str(HELPERS_DIR / 'PowerMessages.h')],
        )
    sleep_bin.chmod(0o700)
    return canary_bin, sleep_bin


def write_backend_payload_archive(dist: Path, archive_path: Path) -> Path:
    """Pack the verified backend modules, compiled helpers, manifest, and root installers
    into a deterministic tar archive bundled inside 线路保护.app/Contents/Resources/payload/.
    """
    manifest_path = dist / 'manifest.json'
    if not manifest_path.is_file():
        raise RuntimeError('dist/manifest.json missing; run write_manifest() before packing payload')
    manifest = json.loads(manifest_path.read_text())

    entries = [
        (manifest_path, 'dist/manifest.json', 0o644),
        (dist / 'GuardExecCanary', 'dist/GuardExecCanary', 0o755),
        (dist / 'SleepFence', 'dist/SleepFence', 0o755),
        (ROOT / 'scripts' / 'install_fresh.py', 'scripts/install_fresh.py', 0o644),
        (ROOT / 'scripts' / 'upgrade_resident.py', 'scripts/upgrade_resident.py', 0o644),
    ]
    for rel in sorted(manifest['sha256']):
        if rel in ('GuardExecCanary', 'SleepFence'):
            continue
        entries.append((DAEMON_DIR / rel, f'daemon/{rel}', 0o644))

    archive_path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive_path, 'w') as tf:
        for src, arcname, mode in entries:
            if not src.is_file():
                raise RuntimeError(f'missing payload source file: {src}')
            info = tf.gettarinfo(str(src), arcname=arcname)
            info.uid = 0
            info.gid = 0
            info.uname = ''
            info.gname = ''
            info.mtime = 0
            info.mode = mode
            with open(src, 'rb') as fh:
                tf.addfile(info, fh)
    return archive_path


def read_app_version() -> str:
    plist = plistlib.loads((APP_DIR / 'Info.plist').read_bytes())
    return str(plist.get('CFBundleShortVersionString') or '1.0.10')


# A self-signed code signing certificate with this name, created once in the login keychain,
# keeps the app's identity stable across rebuilds. Ad-hoc signatures change every build, and
# macOS then drops privacy grants such as Input Monitoring after each upgrade.
STABLE_SIGNING_IDENTITY = 'RouteGuard Local Signing'


def default_sign_identity() -> str:
    # Not '-v': a self-signed certificate is listed as untrusted (CSSMERR_TP_NOT_TRUSTED), yet it
    # signs fine and gives a stable designated requirement; trust only matters to Gatekeeper.
    found = subprocess.run(['security', 'find-identity', '-p', 'codesigning'], capture_output=True, text=True).stdout
    if f'"{STABLE_SIGNING_IDENTITY}"' in found:
        return STABLE_SIGNING_IDENTITY
    print(f'注意：未找到签名证书「{STABLE_SIGNING_IDENTITY}」，本次使用临时签名；'
          '安装后需在「系统设置 → 隐私与安全性 → 输入监控」重新授权线路保护。', flush=True)
    return '-'


def build_app(dist: Path, sign_identity: str = '-', install: bool = False, portable: bool = False, arches=None) -> Path:
    arches = tuple(arches) if arches else (native_arch(),)
    dist.mkdir(parents=True, exist_ok=True)
    app_name = '线路保护.app'
    final_app = dist / app_name

    with tempfile.TemporaryDirectory(prefix='routeguard-app-', dir='/tmp') as tmp:
        tmp_path = Path(tmp)
        env, cache_flags = swift_env_and_cache(tmp_path)
        staged = tmp_path / app_name
        contents = staged / 'Contents'
        macos_dir = contents / 'MacOS'
        resources_dir = contents / 'Resources'
        macos_dir.mkdir(parents=True)
        resources_dir.mkdir(parents=True)

        shutil.copyfile(APP_DIR / 'Info.plist', contents / 'Info.plist')
        icon_src = APP_DIR / 'AppIcon.icns'
        if icon_src.exists():
            shutil.copyfile(icon_src, resources_dir / 'AppIcon.icns')
        tools_dir = resources_dir / 'tools'
        tools_dir.mkdir(parents=True, exist_ok=True)
        for script_name in ('emergency_recover.command', 'uninstall.command', 'uninstall.py', 'install_bundled.py'):
            src_script = ROOT / 'scripts' / script_name
            if src_script.exists():
                dst_script = tools_dir / script_name
                shutil.copyfile(src_script, dst_script)
                if script_name.endswith('.command') or script_name == 'install_bundled.py':
                    dst_script.chmod(0o755)
        # Bundle minimal recovery/uninstall dependencies so in-app maintenance buttons work
        # self-contained even if the source repo was moved or /Library/.../LocalRouteGuard is absent.
        tools_daemon = tools_dir / 'daemon'
        tools_daemon.mkdir(parents=True, exist_ok=True)
        for mod_name in ('guardlib.py', 'recovery.py', 'launch_gate.py', 'protected_apps.py'):
            src_mod = DAEMON_DIR / mod_name
            if src_mod.is_file():
                shutil.copyfile(src_mod, tools_daemon / mod_name)
        # Bundle the full SHA-256 verified backend payload so the app can install/upgrade its
        # daemon directly from inside 线路保护.app without needing the source tree.
        write_backend_payload_archive(dist, resources_dir / 'payload' / 'backend.tar')
        shutil.copyfile(DAEMON_DIR / 'preflight.py', tools_dir / 'preflight.py')
        if not portable:
            (tools_dir / 'source-root').write_text(str(ROOT) + '\n')

        binary = macos_dir / 'RouteGuard'
        compile_swift_binary(
            [APP_DIR / f for f in APP_SWIFT_SOURCES],
            binary,
            arches,
            env,
            cache_flags,
            extra_flags=['-parse-as-library'],
        )
        binary.chmod(0o755)
        def strip_detritus(target: Path):
            # On iCloud-synced Desktop/Documents, `xattr -cr` can abort early on protected
            # fileprovider/provenance xattrs, leaving com.apple.FinderInfo behind for codesign to reject.
            subprocess.run(['/usr/bin/xattr', '-cr', str(target)], check=False, stderr=subprocess.DEVNULL)
            for attr in ('com.apple.FinderInfo', 'com.apple.ResourceFork', 'com.apple.quarantine'):
                subprocess.run(['/usr/bin/xattr', '-dr', attr, str(target)], check=False, stderr=subprocess.DEVNULL)

        strip_detritus(staged)
        subprocess.run(['codesign', '--force', '--deep', '--sign', sign_identity, str(staged)], check=True)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(staged)], check=True)

        def finalize_bundle(target: Path):
            if target.exists():
                shutil.rmtree(target)
            shutil.copytree(staged, target, copy_function=shutil.copyfile)
            strip_detritus(target)
            (target / 'Contents/MacOS/RouteGuard').chmod(0o755)
            for cmd in (target / 'Contents/Resources/tools').glob('*.command'):
                cmd.chmod(0o755)
            bundled_installer = target / 'Contents/Resources/tools/install_bundled.py'
            if bundled_installer.is_file():
                bundled_installer.chmod(0o755)
            subprocess.run(['codesign', '--verify', '--deep', '--strict', str(target)], check=True)

        finalize_bundle(final_app)

        if install:
            installed = Path.home() / 'Applications' / app_name
            installed.parent.mkdir(parents=True, exist_ok=True)
            finalize_bundle(installed)

    return final_app


FIRST_OPEN_GUIDE_TEXT = """线路保护（RouteGuard）安装与首次打开说明
========================================

适用环境：Apple Silicon（M 系列）与 Intel（x86_64）· macOS 14 及以上

一、安装应用
1. 将「线路保护.app」拖入右侧的「Applications（应用程序）」文件夹。
2. 请从「应用程序」中打开，不要直接从磁盘映像内运行。

二、首次打开授权（仅首次需要）
本应用使用本地自签名证书构建，未经过 Apple 商业开发者公证。
首次打开时若 macOS 提示“无法验证开发者”或“无法打开”：
1. 先点击弹窗中的「完成」（不要点“移到废纸篓”）。
2. 打开「系统设置 → 隐私与安全性」，滑到页面底部找到「线路保护」。
3. 点击「仍要打开」并输入开机密码确认；此后每次打开均不再提示。

（如果更习惯终端，也可运行：
  xattr -dr com.apple.quarantine "/Applications/线路保护.app"）

三、应用内环境准备与后台安装
打开「线路保护」后，界面内的「环境准备」清单会自动检测并引导完成：
- Xcode 命令行工具、Clash/Mihomo（服务模式 + TUN）、Santa（系统扩展 + 完全磁盘访问）、Chrome。
- 准备就绪后，直接在应用内点击「安装后台保护服务」并输入管理员密码即可完成部署，无需手动运行脚本。
"""


def build_dmg(app_path: Path, dist: Path, arches=SUPPORTED_ARCHES) -> Path:
    version = read_app_version()
    dmg_path = dist / dmg_filename(version, arches)
    with tempfile.TemporaryDirectory(prefix='routeguard-dmg-', dir='/tmp') as tmp:
        stage = Path(tmp) / 'stage'
        stage.mkdir(parents=True)
        staged_app = stage / app_path.name
        shutil.copytree(app_path, staged_app, copy_function=shutil.copyfile)
        subprocess.run(['/usr/bin/xattr', '-cr', str(staged_app)], check=False, stderr=subprocess.DEVNULL)
        (staged_app / 'Contents/MacOS/RouteGuard').chmod(0o755)
        for cmd in (staged_app / 'Contents/Resources/tools').glob('*.command'):
            cmd.chmod(0o755)
        bundled_installer = staged_app / 'Contents/Resources/tools/install_bundled.py'
        if bundled_installer.is_file():
            bundled_installer.chmod(0o755)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(staged_app)], check=True)

        os.symlink('/Applications', stage / 'Applications')
        (stage / '首次打开说明.txt').write_text(FIRST_OPEN_GUIDE_TEXT, encoding='utf-8')

        if dmg_path.exists():
            dmg_path.unlink()
        subprocess.run(
            [
                '/usr/bin/hdiutil',
                'create',
                '-volname',
                '线路保护',
                '-srcfolder',
                str(stage),
                '-ov',
                '-format',
                'UDZO',
                str(dmg_path),
            ],
            check=True,
        )
    return dmg_path


def write_manifest(dist: Path, canary_bin: Path, sleep_bin: Path) -> Path:
    revision = load_backend_revision()
    digests = {}
    for rel in PRODUCTION_MODULES + list_vendor_files():
        digests[rel] = sha256_file(DAEMON_DIR / rel)
    digests['GuardExecCanary'] = sha256_file(canary_bin)
    digests['SleepFence'] = sha256_file(sleep_bin)

    manifest = {
        'version': 2,
        'backendRevision': revision,
        'sha256': digests,
    }
    target = dist / 'manifest.json'
    target.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
    return target


def run_swift_tests():
    with tempfile.TemporaryDirectory(prefix='routeguard-swift-test-', dir='/tmp') as tmp:
        tmp_path = Path(tmp)
        env, cache_flags = swift_env_and_cache(tmp_path)
        test_bin = tmp_path / 'LiveTests'
        subprocess.run(
            [
                'swiftc', '-target', target_triple(native_arch()), '-parse-as-library', *cache_flags,
                str(APP_DIR / 'LiveGuard.swift'),
                str(APP_DIR / 'LiquidGlassEngine.swift'),
                str(APP_DIR / 'GuardDesignSystem.swift'),
                str(APP_DIR / 'OnboardingViews.swift'),
                str(APP_DIR / 'WiFiIncident.swift'),
                str(APP_DIR / 'UnifiedGuard.swift'),
                str(APP_DIR / 'DailyViews.swift'),
                str(APP_DIR / 'LiveTests.swift'),
                '-o', str(test_bin),
            ],
            env=env,
            check=True,
        )
        subprocess.run([str(test_bin)], check=True, env={**os.environ, 'ROUTEGUARD_PREFLIGHT': str(DAEMON_DIR / 'preflight.py')})


def run_python_tests():
    # tests/__init__.py puts daemon/ and scripts/ on sys.path, so this is the same
    # command a developer runs by hand from the repository root.
    subprocess.run(
        [sys.executable, '-m', 'unittest', 'discover', '-s', str(TESTS_DIR), '-t', str(ROOT), '-p', 'test_*.py'],
        cwd=ROOT,
        check=True,
    )


def main():
    parser = argparse.ArgumentParser(description='Build RouteGuard helpers, app, and verified manifest.')
    parser.add_argument('--arch', choices=['native', 'universal', 'arm64', 'x86_64'], default=None, help='Target architecture(s): default is "universal" when --dmg is set, otherwise host native')
    parser.add_argument('--sign', default=None, help=f'Codesign identity for 线路保护.app (default: "{STABLE_SIGNING_IDENTITY}" if present, else ad-hoc "-")')
    parser.add_argument('--install-app', action='store_true', help='Install built 线路保护.app to ~/Applications')
    parser.add_argument('--portable', action='store_true', help='Omit local source-root metadata for standalone distribution')
    parser.add_argument('--dmg', action='store_true', help='Package a self-contained Universal 2 .dmg in dist/ (implies --portable)')
    parser.add_argument('--skip-app', action='store_true', help='Skip building the SwiftUI app')
    parser.add_argument('--test', action='store_true', help='Run Swift and Python test suites after building')
    args = parser.parse_args()

    arches = resolve_arches(args.arch, dmg=args.dmg)
    canary_bin, sleep_bin = build_helpers(DIST_DIR, arches=arches)
    manifest_path = write_manifest(DIST_DIR, canary_bin, sleep_bin)
    print(f'Built helpers & manifest ({", ".join(arches)}): {manifest_path}')

    if not args.skip_app:
        portable = args.portable or args.dmg
        app_path = build_app(
            DIST_DIR,
            sign_identity=args.sign or default_sign_identity(),
            install=args.install_app,
            portable=portable,
            arches=arches,
        )
        print(f'Built & verified app ({", ".join(arches)}): {app_path}')
        if args.dmg:
            dmg_path = build_dmg(app_path, DIST_DIR, arches=arches)
            print(f'Built distributable DMG: {dmg_path}')

    if args.test:
        print('Running Swift LiveTests...')
        run_swift_tests()
        print('Running Python unit tests...')
        run_python_tests()


if __name__ == '__main__':
    main()
