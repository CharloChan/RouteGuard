#!/bin/zsh
# 安装或升级线路保护。可重复执行：已安装时只更新程序（保持暂停、不改已保存线路）。
#   ./scripts/install.command               检查前置条件，然后安装或升级
#   ./scripts/install.command --check-only  只检查，不安装任何内容
set -euo pipefail
ROOT="${0:A:h}/.."
BASE="/Library/Application Support/LocalRouteGuard"
CHECK_ONLY=0
[[ "${1:-}" == "--check-only" ]] && CHECK_ONLY=1

finish() { echo ""; read 'reply?按回车关闭。' || true; exit "$1"; }

# 检测 macOS 桌面文件夹访问权限（TCC）
if ! /bin/ls "$ROOT/scripts" >/dev/null 2>&1; then
  echo ""
  echo "无法读取桌面项目目录（macOS 拒绝了“终端”访问桌面文件夹）。"
  echo "请打开：系统设置 → 隐私与安全性 → 文件与文件夹 → 终端（Terminal）→ 开启「桌面文件夹」"
  echo "开启后重新双击本脚本即可。"
  finish 1
fi

# 后台与睡眠守护都由 /usr/bin/python3 运行，它来自 Xcode 命令行工具；没有它时 python3 只是会弹出
# 安装窗口的占位程序，所以这一项要在运行 preflight.py 之前用 shell 检查。
if ! /usr/bin/xcode-select -p >/dev/null 2>&1 || ! /usr/bin/python3 -c 'import sys; raise SystemExit(sys.version_info < (3, 9))' >/dev/null 2>&1; then
  echo ""
  echo "未检测到可用的 /usr/bin/python3（需要 Xcode 命令行工具，Python 3.9 或以上）。"
  echo "请先在终端运行：xcode-select --install"
  echo "安装完成后重新双击本脚本。命令行工具被移除或损坏时，保护后台将无法启动。"
  finish 1
fi

cd "$ROOT"
echo "前置条件（与「线路保护」应用内检查单相同）："
if ! /usr/bin/python3 -I "$PWD/daemon/preflight.py"; then
  echo ""
  echo "请先完成上面标 ✗ 的项目，然后重新运行本脚本。"
  finish 1
fi
if ! /usr/bin/id -Gn | /usr/bin/grep -qw admin; then
  echo "  ✗ 管理员帐户 — 安装后台需要本机管理员密码，当前用户不是管理员。"
  finish 1
fi
echo "  ✓ 管理员帐户"

if (( CHECK_ONLY )); then
  echo ""
  echo "只检查模式：未安装或修改任何内容。"
  finish 0
fi

FRESH=0
[[ -e "$BASE" ]] || FRESH=1

echo ""
echo "1/3  同步并校验新版「线路保护.app」至 ~/Applications ..."
# Rebuild whenever dist/ is absent, came from another folder, or any source file is newer than dist/manifest.json.
NEED_BUILD=0
if [[ ! -f "$PWD/dist/manifest.json" || ! -d "$PWD/dist/线路保护.app" \
      || ( -f "$PWD/dist/线路保护.app/Contents/Resources/tools/source-root" \
           && "$(/bin/cat "$PWD/dist/线路保护.app/Contents/Resources/tools/source-root" 2>/dev/null)" != "${PWD:A}" ) ]]; then
  NEED_BUILD=1
elif ! /usr/bin/python3 -I - "$PWD" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
manifest_mtime = (root / 'dist' / 'manifest.json').stat().st_mtime
for folder in ('daemon', 'app', 'helpers', 'scripts'):
    base = root / folder
    if not base.is_dir():
        continue
    for path in base.rglob('*'):
        if path.is_file() and '__pycache__' not in path.parts and path.stat().st_mtime > manifest_mtime:
            raise SystemExit(1)
PY
then
  NEED_BUILD=1
fi
if (( NEED_BUILD )); then
  /usr/bin/python3 -I "$PWD/scripts/build.py" --install-app
else
  /usr/bin/python3 -I - "$PWD/dist/线路保护.app" "$HOME/Applications/线路保护.app" <<'PY'
import shutil, subprocess, sys
from pathlib import Path
src, dst = Path(sys.argv[1]), Path(sys.argv[2])
dst.parent.mkdir(parents=True, exist_ok=True)
if dst.exists():
    shutil.rmtree(dst)
shutil.copytree(src, dst, copy_function=shutil.copyfile)
(dst / 'Contents/MacOS/RouteGuard').chmod(0o755)
for cmd in (dst / 'Contents/Resources/tools').glob('*.command'):
    cmd.chmod(0o755)
subprocess.run(['/usr/bin/xattr', '-cr', str(dst)], check=False)
# Keep the build's own signature: re-signing ad-hoc here would change the app's identity on
# every upgrade and void privacy grants such as Input Monitoring.
subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(dst)], check=True)
print('App 已同步并通过签名校验:', dst)
PY
fi
echo "2/3  更新并启动保护后台（UID 物理锁 + 原生 CLI 保护，保持暂停，不修改已保存线路）..."
if (( FRESH )); then
  # 首次安装：写入本机用户、Clash 控制端与原配置、当前网卡（尚未设定线路），之后与升级同一流程。
  sudo /usr/bin/python3 -I "$PWD/scripts/install_fresh.py"
fi
sudo /usr/bin/python3 -I "$PWD/scripts/upgrade_resident.py"
if (( FRESH )); then
  echo "3/3  完成。请打开 ~/Applications 中的「线路保护.app」，在暂停状态下选择线路与受保护应用并检查保存。"
else
  echo "3/3  完成。请从 ~/Applications 打开新版「线路保护.app」。"
fi
finish 0
