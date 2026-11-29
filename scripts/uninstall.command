#!/bin/zsh
set -euo pipefail
HERE="${0:A:h}"
echo "完整卸载线路保护：停止服务、恢复原 Clash 配置、清除自有 PF/Santa 规则并删除安装目录。"
echo "不会卸载 Clash 或 Santa 本体。"
if [[ -f "$HERE/uninstall.py" ]]; then
  sudo /usr/bin/python3 -I "$HERE/uninstall.py"
else
  sudo /usr/bin/python3 -I "$HERE/../scripts/uninstall.py"
fi
echo "卸载完成。"
read 'reply?按回车关闭。'
