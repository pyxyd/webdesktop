#!/usr/bin/env bash
# sync-yaru.sh —— 把 Yaru 图标同步到本地 ./icons 目录，供后端 /api/icon 读取。
#
# 图标来源（Ubuntu 官方 Yaru 上游仓库）：
#   1. mimetypes/*.svg 取自 ubuntu/yaru 的 icons/src/fullcolor/default/mimetypes，
#      文件名与后端 iconForFile 的映射一一对应；
#   2. places/folder.svg 取自 gnome/adwaita-icon-theme，Yaru 未提供彩色 folder 图标，
#      而 Yaru 本身是基于 Adwaita 渲染的。
#
# 下载通道按顺序尝试：raw.githubusercontent.com → jsDelivr（含 fastly/gcore 节点）
# → ghproxy 代理 → api.github.com 的 contents 接口。
# 某个通道失败一次后就不再尝试，避免每个图标都卡在超时上。
#
# 用法：./sync-yaru.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${SCRIPT_DIR}/icons"
SIZES=("48x48" "scalable")

# 图标清单：<仓库>|<分支>|<路径>
TARGETS=(
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/text-x-generic.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/application-pdf.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/x-office-document.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/x-office-spreadsheet.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/x-office-presentation.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/image-x-generic.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/audio-x-generic.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/video-x-generic.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/package-x-generic.svg"
  "ubuntu/yaru|master|icons/src/fullcolor/default/mimetypes/text-x-script.svg"
  "gnome/adwaita-icon-theme|master|Adwaita/scalable/places/folder.svg"
)

# 记录已失效的通道序号，避免重复超时。
DISABLED=""

log() {
  printf '[sync-yaru] %s\n' "$1"
}

# 判断通道是否已经失效。
channel_disabled() {
  case " ${DISABLED} " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

# 用普通 HTTP 通道下载文件。
fetch_http() {
  local url="$1"
  local target="$2"
  curl -fsSL --connect-timeout 8 --max-time 25 "${url}" -o "${target}"
}

# 用 api.github.com 的 contents 接口下载文件（base64 解码）。
fetch_api() {
  local url="$1"
  local target="$2"
  local json encoded
  json="$(curl -fsSL --connect-timeout 8 --max-time 45 "${url}")" || return 1
  encoded="$(printf '%s' "${json}" | grep -o '"content": *"[^"]*"' | head -n 1 | sed 's/^"content": *"//; s/"$//')"
  if [ -z "${encoded}" ]; then
    return 1
  fi
  # JSON 里的 base64 以 "\n" 转义换行，先去掉这两个字符再解码。
  if ! printf '%s' "${encoded}" | sed 's/\\n//g' | base64 -d > "${target}" 2>/dev/null; then
    rm -f "${target}"
    return 1
  fi
  # 校验解码结果确实是 SVG，避免把错误响应当成图标保存下来。
  if ! head -c 5 "${target}" | grep -q '<?xml\|<svg'; then
    rm -f "${target}"
    return 1
  fi
  return 0
}

# 按顺序尝试各条通道，下载单个图标。
download_icon() {
  local repo="$1"
  local ref="$2"
  local path="$3"
  local target="$4"
  if [ -s "${target}" ]; then
    return 0
  fi

  local urls=(
    "1|https://raw.githubusercontent.com/${repo}/${ref}/${path}"
    "2|https://cdn.jsdelivr.net/gh/${repo}@${ref}/${path}"
    "3|https://fastly.jsdelivr.net/gh/${repo}@${ref}/${path}"
    "4|https://gcore.jsdelivr.net/gh/${repo}@${ref}/${path}"
    "5|https://ghproxy.net/https://raw.githubusercontent.com/${repo}/${ref}/${path}"
    "6|https://api.github.com/repos/${repo}/contents/${path}?ref=${ref}"
  )
  local entry index url
  for entry in "${urls[@]}"; do
    index="${entry%%|*}"
    url="${entry#*|}"
    if channel_disabled "${index}"; then
      continue
    fi
    if [ "${index}" = "6" ]; then
      if fetch_api "${url}" "${target}"; then
        return 0
      fi
    else
      if fetch_http "${url}" "${target}" && [ -s "${target}" ]; then
        return 0
      fi
    fi
    rm -f "${target}"
    DISABLED="${DISABLED} ${index}"
  done
  return 1
}

# 把 scalable 目录里的矢量图复制一份到其它尺寸目录，浏览器可自由缩放。
spread_sizes() {
  local kind
  for kind in mimetypes places; do
    [ -d "${DEST}/scalable/${kind}" ] || continue
    local size
    for size in "${SIZES[@]}"; do
      [ "${size}" = "scalable" ] && continue
      mkdir -p "${DEST}/${size}/${kind}"
      cp -f "${DEST}/scalable/${kind}"/*.svg "${DEST}/${size}/${kind}/" 2>/dev/null || true
    done
  done
}

main() {
  if ! command -v curl >/dev/null 2>&1; then
    log "缺少 curl，无法下载图标"
    return 1
  fi

  local ok=0
  local item repo ref path name target
  mkdir -p "${DEST}/scalable/mimetypes" "${DEST}/scalable/places"
  for item in "${TARGETS[@]}"; do
    repo="${item%%|*}"
    ref="${item#*|}"
    ref="${ref%%|*}"
    path="${item##*|}"
    name="${path##*/}"
    case "${path}" in
      */mimetypes/*) target="${DEST}/scalable/mimetypes/${name}" ;;
      *) target="${DEST}/scalable/places/${name}" ;;
    esac
    if download_icon "${repo}" "${ref}" "${path}" "${target}"; then
      ok=1
    else
      log "获取失败：${repo}/${path}"
    fi
  done

  spread_sizes

  if [ "${ok}" -eq 1 ]; then
    log "同步完成，图标目录：${DEST}"
    return 0
  fi
  log "全部图标获取失败，后端会回退到 /usr/share/icons/Yaru，前端会使用内置占位图标"
  return 1
}

main "$@"
