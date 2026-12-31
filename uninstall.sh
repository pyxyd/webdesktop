#!/usr/bin/env bash
# webdesktop 卸载脚本
#
# 用法：
#   sudo ./uninstall.sh              # 卸载程序与服务，并清理浏览根目录里由安装脚本复制的 static/icons
#   sudo ./uninstall.sh --keep-root  # 同上，但保留浏览根目录本身
#   sudo ./uninstall.sh --purge-root # 同上，并且浏览根目录为空时一并删除
#
# 环境变量：
#   WEBDESKTOP_ROOT     浏览根目录，默认 /srv/webdesktop-root
#   WEBDESKTOP_APP_DIR  程序目录，默认 /opt/webdesktop
#
# 只删除本程序自己产生的东西：你的浏览根目录里的其它文件一律保留。
set -euo pipefail

APP_DIR="${WEBDESKTOP_APP_DIR:-/opt/webdesktop}"
BROWSE_ROOT="${WEBDESKTOP_ROOT:-/srv/webdesktop-root}"
SERVICE_NAME="webdesktop"
PID_FILE="/run/webdesktop.pid"
KEEP_ROOT=0
PURGE_ROOT=0

for arg in "$@"; do
  case "${arg}" in
    --keep-root)  KEEP_ROOT=1 ;;
    --purge-root) PURGE_ROOT=1 ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      printf '未知参数：%s\n' "${arg}" >&2
      exit 1
      ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  printf '请用 root 执行（sudo %s）\n' "$0" >&2
  exit 1
fi

log() { printf '[uninstall] %s\n' "$1"; }

# 1. 停掉 systemd 服务
if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q "${SERVICE_NAME}"; then
  systemctl disable --now "${SERVICE_NAME}" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
  systemctl daemon-reload >/dev/null 2>&1 || true
  log "已停止并注销 systemd 服务 ${SERVICE_NAME}"
fi

# 2. 停掉没有 systemd 时用的常驻进程
if [ -f "${PID_FILE}" ]; then
  kill "$(cat "${PID_FILE}")" 2>/dev/null || true
  rm -f "${PID_FILE}"
fi
if pgrep -x webdesktop >/dev/null 2>&1; then
  pkill -x webdesktop >/dev/null 2>&1 || true
  sleep 1
fi
rm -f /usr/local/bin/webdesktop-ctl
log "已停止常驻进程并清理 webdesktop-ctl"

# 3. 清理浏览根目录里由安装脚本复制进去的 static / icons（只动自己生成的那两份）
if [ -d "${BROWSE_ROOT}" ]; then
  for item in static icons; do
    path="${BROWSE_ROOT}/${item}"
    [ -e "${path}" ] || continue
    if [ -L "${path}" ]; then
      target="$(readlink -f "${path}" 2>/dev/null || true)"
      if [ "${target}" = "${APP_DIR}/${item}" ]; then
        rm -f "${path}"
        log "已删除软链接 ${path}"
      fi
    elif [ -d "${path}" ] && [ -d "${APP_DIR}/${item}" ]; then
      if diff -rq "${APP_DIR}/${item}" "${path}" >/dev/null 2>&1; then
        rm -rf "${path}"
        log "已删除副本 ${path}"
      else
        log "跳过 ${path}（内容与程序目录不一致，按用户文件处理）"
      fi
    fi
  done
  if [ "${PURGE_ROOT}" -eq 1 ] && [ "${KEEP_ROOT}" -eq 0 ]; then
    if [ -z "$(ls -A "${BROWSE_ROOT}" 2>/dev/null || true)" ]; then
      rmdir "${BROWSE_ROOT}"
      log "已删除空的浏览根目录 ${BROWSE_ROOT}"
    else
      log "浏览根目录非空，未删除：${BROWSE_ROOT}"
    fi
  fi
fi

# 4. 清理通过 autoinstall 装系统时写进 /etc/rc.local 的痕迹
if [ -f /etc/rc.local ] && grep -q '\[seed\] enabling ssh access' /etc/rc.local 2>/dev/null; then
  cp /etc/rc.local /etc/rc.local.webdesktop.bak
  sed -i \
    -e '/\[seed\] enabling ssh access/d' \
    -e '/openssh-server/d' \
    -e '/authorized_keys/d' \
    -e '/PermitRootLogin prohibit-password/d' \
    -e '/systemctl enable ssh/d' \
    -e '/systemctl restart ssh/d' \
    /etc/rc.local
  log "已清理 /etc/rc.local 里的自动安装痕迹（原文件备份为 /etc/rc.local.webdesktop.bak）"
fi

# 5. 删除程序目录（含本脚本自身，Linux 下运行中的脚本删自身没问题）
if [ -d "${APP_DIR}" ]; then
  rm -rf "${APP_DIR}"
  log "已删除 ${APP_DIR}"
fi

log "卸载完成"
printf '  若 8080 端口仍被占用：ss -ltnp | grep 8080\n'