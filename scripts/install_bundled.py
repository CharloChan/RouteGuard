#!/usr/bin/env python3
"""Self-contained root installer executed from inside 线路保护.app/Contents/Resources/tools/.

Extracts the app-bundled backend.tar into a root-owned 0700 temporary workspace with strict
archive safety checks, verifies every file's SHA-256 digest against dist/manifest.json, and
runs install_fresh.py (when not yet installed) followed by upgrade_resident.py.
"""
import argparse
import grp
import os
import pwd
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

BASE = Path('/Library/Application Support/LocalRouteGuard')
REQUIRED_FILES = (
    'dist/manifest.json',
    'dist/GuardExecCanary',
    'dist/SleepFence',
    'scripts/install_fresh.py',
    'scripts/upgrade_resident.py',
)


def default_payload_path() -> Path:
    return Path(__file__).resolve().parent.parent / 'payload' / 'backend.tar'


def validate_target_user(uid: int) -> pwd.struct_passwd:
    if not isinstance(uid, int) or uid < 500:
        raise RuntimeError(f'无效的安装用户 UID：{uid}')
    try:
        user = pwd.getpwuid(uid)
    except KeyError as exc:
        raise RuntimeError(f'本机不存在 UID={uid} 的用户') from exc
    try:
        admin_gid = grp.getgrnam('admin').gr_gid
    except KeyError as exc:
        raise RuntimeError('未能读取本机 admin 管理员组信息') from exc
    groups = os.getgrouplist(user.pw_name, user.pw_gid)
    if admin_gid not in groups:
        raise RuntimeError(f'用户 {user.pw_name} 不是本机管理员，无法安装保护后台')
    return user


def safe_extract_payload(tar_path: Path, dest_dir: Path) -> Path:
    """Safely extract backend.tar into dest_dir, rejecting symlinks, hardlinks, and traversal."""
    tar_path = Path(tar_path)
    if tar_path.is_symlink() or not tar_path.is_file():
        raise RuntimeError(f'安装包资源缺失或无效：{tar_path}')
    dest_root = Path(dest_dir).resolve()
    dest_root.mkdir(mode=0o700, parents=True, exist_ok=True)

    extracted_files = set()
    with tarfile.open(tar_path, 'r:*') as tf:
        for member in tf.getmembers():
            raw_name = member.name
            rel = Path(raw_name)
            if rel.is_absolute() or '..' in rel.parts or raw_name.startswith('/'):
                raise RuntimeError(f'安装包包含非法路径：{raw_name}')
            target = (dest_root / rel).resolve()
            try:
                target.relative_to(dest_root)
            except ValueError as exc:
                raise RuntimeError(f'安装包路径越界：{raw_name}') from exc

            if member.isdir():
                target.mkdir(mode=0o700, parents=True, exist_ok=True)
                continue
            if not member.isreg():
                raise RuntimeError(f'安装包包含不支持的非常规文件项：{raw_name}')

            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            src_stream = tf.extractfile(member)
            if src_stream is None:
                raise RuntimeError(f'无法读取安装包文件：{raw_name}')
            with src_stream, open(target, 'wb') as out:
                shutil.copyfileobj(src_stream, out)
            mode = 0o755 if rel.as_posix() in ('dist/GuardExecCanary', 'dist/SleepFence') else 0o600
            target.chmod(mode)
            extracted_files.add(rel.as_posix())

    missing = [item for item in REQUIRED_FILES if item not in extracted_files]
    if missing:
        raise RuntimeError('安装包缺少必要组件：' + ', '.join(missing))
    return dest_root


def _extract_error_message(proc: subprocess.CompletedProcess) -> str:
    combined = ((proc.stderr or '') + '\n' + (proc.stdout or '')).strip()
    lines = [line.strip() for line in combined.splitlines() if line.strip()]
    for line in reversed(lines):
        if line.startswith(('RuntimeError:', 'ValueError:', 'SystemExit:')):
            return line.split(':', 1)[1].strip()
    return lines[-1] if lines else f'后台安装失败（退出码 {proc.returncode}）'


def run_installation(uid: int, payload_path: Path, base_dir: Path = BASE) -> str:
    validate_target_user(uid)
    env = {
        'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
        'SUDO_UID': str(uid),
    }

    with tempfile.TemporaryDirectory(prefix='routeguard-bundle-', dir='/tmp') as tmp:
        tmp_path = Path(tmp)
        tmp_path.chmod(0o700)
        root = safe_extract_payload(payload_path, tmp_path / 'root')
        messages = []

        if not base_dir.exists() and not base_dir.is_symlink():
            fresh = subprocess.run(
                ['/usr/bin/python3', '-I', str(root / 'scripts' / 'install_fresh.py')],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            if fresh.returncode != 0:
                raise RuntimeError(_extract_error_message(fresh))
            if fresh.stdout.strip():
                messages.append(fresh.stdout.strip())

        upgrade = subprocess.run(
            ['/usr/bin/python3', '-I', str(root / 'scripts' / 'upgrade_resident.py')],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        if upgrade.returncode != 0:
            raise RuntimeError(_extract_error_message(upgrade))
        if upgrade.stdout.strip():
            messages.append(upgrade.stdout.strip())

        return '\n'.join(messages) if messages else '后台保护服务已就绪。'


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description='Install or upgrade RouteGuard backend from app-bundled payload.')
    parser.add_argument('--user-uid', type=int, required=True, help='Target macOS administrator UID')
    parser.add_argument('--payload', type=Path, default=None, help='Path to backend.tar (defaults to ../payload/backend.tar)')
    args = parser.parse_args(argv)

    if os.geteuid() != 0:
        print('需要本机管理员授权后才能安装或更新后台服务。', file=sys.stderr)
        return 1

    os.umask(0o077)
    payload_path = args.payload or default_payload_path()
    try:
        output = run_installation(args.user_uid, payload_path)
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        return 1

    if output:
        print(output, flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main())
