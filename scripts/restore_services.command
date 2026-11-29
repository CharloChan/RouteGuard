#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
echo "核对紧急恢复记录与已安装文件哈希，重建保护后台与睡眠守护（保持暂停）。"
sudo /usr/bin/python3 -I scripts/restore_paused_services.py
echo "服务已恢复。需要启用时请打开「线路保护」。"
read 'reply?按回车关闭。'
