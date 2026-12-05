#!/bin/zsh
set -euo pipefail
HERE="${0:A:h}"
echo "停止线路保护后台，恢复原 Clash 磁盘配置，并移除自有 PF 与 Santa 启动锁规则。"
echo "不关闭其他软件的防火墙，不修改原 Clash 文件。"
# /Library/Application Support/LocalRouteGuard is root-only (0700), so check existence under sudo.
if sudo /bin/test -f '/Library/Application Support/LocalRouteGuard/recovery.py'; then
  sudo /usr/bin/python3 -I '/Library/Application Support/LocalRouteGuard/recovery.py'
elif [[ -f "$HERE/daemon/recovery.py" ]]; then
  sudo /usr/bin/python3 -I "$HERE/daemon/recovery.py"
elif [[ -f "$HERE/../daemon/recovery.py" ]]; then
  sudo /usr/bin/python3 -I "$HERE/../daemon/recovery.py"
else
  echo "未发现已安装的后台恢复脚本，无需额外恢复。"
fi
read 'reply?按回车关闭。'
