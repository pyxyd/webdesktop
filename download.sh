#!/usr/bin/env bash
# webdesktop 下载并安装脚本
#
# 用法：
#   bash -c "$(curl -sSL __PASTE_URL__)"
#
# 脚本会依次完成：
#   1. 校验 root 权限与基础工具
#   2. 把项目文件写入 /opt/webdesktop
#   3. 下载依赖（Go 工具链 + Yaru 图标）
#   4. 编译成 /opt/webdesktop/webdesktop
#   5. 注册 systemd 服务 webdesktop（没有 systemd 时退化为 nohup 常驻）
#   6. 健康检查
#   7. 打印访问地址与卸载命令
#
# 环境变量：
#   WEBDESKTOP_ROOT  浏览根目录，默认 /srv/webdesktop-root
set -euo pipefail

APP_DIR="/opt/webdesktop"
BROWSE_ROOT="${WEBDESKTOP_ROOT:-/}"
SERVICE_NAME="webdesktop"
PID_FILE="/run/webdesktop.pid"

log() {
  printf '\033[1;34m[webdesktop]\033[0m %s\n' "$1"
}

fail() {
  printf '\033[1;31m[webdesktop] %s\033[0m\n' "$1" >&2
  exit 1
}

# 1. 基础检查
[ "$(id -u)" -eq 0 ] || fail "请用 root 执行（或加 sudo）"
command -v curl >/dev/null 2>&1 || fail "缺少 curl，请先安装 curl"
command -v tar >/dev/null 2>&1 || fail "缺少 tar，请先安装 tar"

# 2. 写入项目文件
log "写入项目文件到 ${APP_DIR}"
mkdir -p "${APP_DIR}/static"
cat > "${APP_DIR}/main.go" <<'WEBDS_EOF'
// webdesktop 是一个零依赖的 Web 文件浏览器：后端只使用 Go 标准库，
// 前端只使用原生 HTML/CSS/JS，图标通过文件路径从本地 Yaru 图标主题读取。
package main

import (
	"encoding/json"
	"io"
	"log"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

const (
	addr     = ":8080"   // HTTP 监听地址
	iconsDir = "./icons" // 本地图标目录
	rootDir  = "."       // 文件浏览根目录
)

// Entry 描述一个目录条目，Path 已经是相对 rootDir 拼好的完整相对路径，
// 前端直接使用该字段，不再自行拼接路径。
type Entry struct {
	Name     string `json:"name"`
	Path     string `json:"path"`
	IsDir    bool   `json:"isDir"`
	Size     int64  `json:"size"`
	MimeType string `json:"mimeType"`
	Icon     string `json:"icon"`
}

// safeJoin 将用户传入的相对路径安全地解析为绝对路径。
// 返回错误时表示路径非法（目录穿越）。
func safeJoin(base, userPath string) (string, error) {
	if filepath.IsAbs(userPath) {
		return "", os.ErrInvalid
	}
	cleanPath := filepath.Clean(userPath)
	if cleanPath == ".." || strings.HasPrefix(cleanPath, ".."+string(filepath.Separator)) {
		return "", os.ErrInvalid
	}
	if cleanPath == "" {
		cleanPath = "."
	}
	// 二次校验：把 base 与目标都换算成绝对路径后再比较前缀，
	// 否则 base 为 "." 时前缀比较会失效。
	absBase, err := filepath.Abs(base)
	if err != nil {
		return "", err
	}
	absTarget, err := filepath.Abs(filepath.Join(absBase, cleanPath))
	if err != nil {
		return "", err
	}
	if absTarget != absBase && !strings.HasPrefix(absTarget, absBase+string(filepath.Separator)) {
		return "", os.ErrInvalid
	}
	return absTarget, nil
}

// iconForFile 依据扩展名与 MIME 类型返回 Yaru 图标名，匹配时忽略大小写。
func iconForFile(name, mimeType string) string {
	ext := strings.ToLower(filepath.Ext(name))
	switch ext {
	case ".txt", ".md", ".log", ".html", ".htm", ".css", ".json", ".xml", ".yaml", ".yml":
		return "text-x-generic"
	case ".pdf":
		return "application-pdf"
	case ".doc", ".docx", ".odt":
		return "x-office-document"
	case ".xls", ".xlsx", ".ods", ".csv":
		return "x-office-spreadsheet"
	case ".ppt", ".pptx", ".odp":
		return "x-office-presentation"
	case ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".svg":
		return "image-x-generic"
	case ".mp3", ".wav", ".flac", ".ogg", ".m4a":
		return "audio-x-generic"
	case ".mp4", ".mkv", ".avi", ".mov", ".webm":
		return "video-x-generic"
	case ".zip", ".tar", ".gz", ".bz2", ".xz", ".7z", ".rar":
		return "package-x-generic"
	case ".go", ".js", ".ts", ".py", ".rs", ".c", ".cpp", ".java", ".sh":
		return "text-x-script"
	}
	switch {
	case strings.HasPrefix(mimeType, "image/"):
		return "image-x-generic"
	case strings.HasPrefix(mimeType, "video/"):
		return "video-x-generic"
	case strings.HasPrefix(mimeType, "audio/"):
		return "audio-x-generic"
	case strings.HasPrefix(mimeType, "text/"):
		return "text-x-generic"
	}
	return "text-x-generic"
}

// validIconName 校验图标名是否安全：非空、长度受限、只允许安全字符集。
func validIconName(name string) bool {
	if name == "" || len(name) > 128 {
		return false
	}
	if strings.Contains(name, "..") {
		return false
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9':
		case r == '.', r == '_', r == '+', r == '-':
		default:
			return false
		}
	}
	return true
}

// validIconSize 校验图标尺寸参数：只允许 "scalable" 或 <数字>x<数字>。
func validIconSize(size string) bool {
	if size == "scalable" {
		return true
	}
	parts := strings.Split(size, "x")
	if len(parts) != 2 {
		return false
	}
	for _, part := range parts {
		if part == "" {
			return false
		}
		for _, r := range part {
			if r < '0' || r > '9' {
				return false
			}
		}
	}
	return true
}

// writePlain 统一输出纯文本错误响应。
func writePlain(w http.ResponseWriter, status int, body string) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.WriteHeader(status)
	io.WriteString(w, body)
}

// handleList 返回指定目录下的条目列表，目录优先并按名称升序排列。
func handleList(w http.ResponseWriter, r *http.Request) {
	relPath := r.URL.Query().Get("path")
	if relPath == "" {
		relPath = "."
	}
	cleanPath := filepath.Clean(relPath)

	absPath, err := safeJoin(rootDir, relPath)
	if err != nil {
		writePlain(w, http.StatusBadRequest, "invalid path")
		return
	}
	info, err := os.Stat(absPath)
	if err != nil {
		writePlain(w, http.StatusNotFound, "not found")
		return
	}
	if !info.IsDir() {
		writePlain(w, http.StatusBadRequest, "not a directory")
		return
	}
	dirEntries, err := os.ReadDir(absPath)
	if err != nil {
		writePlain(w, http.StatusInternalServerError, "cannot read directory")
		return
	}

	entries := make([]Entry, 0, len(dirEntries))
	for _, item := range dirEntries {
		entry := Entry{
			Name:  item.Name(),
			Path:  filepath.ToSlash(filepath.Join(cleanPath, item.Name())),
			IsDir: item.IsDir(),
		}
		if entry.IsDir {
			entry.MimeType = "inode/directory"
			entry.Icon = "folder"
		} else {
			// Info() 失败（例如文件在读取期间被删除）时忽略该错误并按 0 字节处理，
			// 保证单个坏条目不会中断整个列表请求。
			fileInfo, infoErr := item.Info()
			if infoErr == nil {
				entry.Size = fileInfo.Size()
			}
			mimeType := mime.TypeByExtension(filepath.Ext(item.Name()))
			if mimeType == "" {
				mimeType = "application/octet-stream"
			}
			if idx := strings.Index(mimeType, ";"); idx >= 0 {
				mimeType = mimeType[:idx]
			}
			entry.MimeType = mimeType
			entry.Icon = iconForFile(item.Name(), mimeType)
		}
		entries = append(entries, entry)
	}

	sort.Slice(entries, func(i, j int) bool {
		if entries[i].IsDir != entries[j].IsDir {
			return entries[i].IsDir
		}
		return strings.ToLower(entries[i].Name) < strings.ToLower(entries[j].Name)
	})

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	json.NewEncoder(w).Encode(entries)
}

// handleIcon 按名称与尺寸返回本地 Yaru 图标文件。
func handleIcon(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Query().Get("name")
	size := r.URL.Query().Get("size")
	if !validIconSize(size) {
		size = "48x48"
	}
	if !validIconName(name) {
		writePlain(w, http.StatusBadRequest, "invalid icon name")
		return
	}

	candidates := []string{
		filepath.Join(iconsDir, size, "mimetypes", name+".svg"),
		filepath.Join(iconsDir, size, "places", name+".svg"),
		filepath.Join(iconsDir, size, "apps", name+".svg"),
		filepath.Join(iconsDir, "scalable", "mimetypes", name+".svg"),
		filepath.Join(iconsDir, "scalable", "places", name+".svg"),
		filepath.Join("/usr/share/icons/Yaru", size, "mimetypes", name+".svg"),
		filepath.Join("/usr/share/icons/Yaru", size, "places", name+".svg"),
		filepath.Join("/usr/share/icons/Yaru", "scalable", "mimetypes", name+".svg"),
		filepath.Join("/usr/share/icons/Yaru", "scalable", "places", name+".svg"),
	}
	for _, candidate := range candidates {
		// 单个候选路径不可读时继续尝试下一个，不中断查找流程。
		stat, err := os.Stat(candidate)
		if err != nil || stat.IsDir() {
			continue
		}
		w.Header().Set("Content-Type", "image/svg+xml")
		w.Header().Set("Cache-Control", "public, max-age=86400")
		http.ServeFile(w, r, candidate)
		return
	}
	writePlain(w, http.StatusNotFound, "icon not found")
}

// handleDownload 以附件形式下载指定文件。
func handleDownload(w http.ResponseWriter, r *http.Request) {
	absPath, err := safeJoin(rootDir, r.URL.Query().Get("path"))
	if err != nil {
		writePlain(w, http.StatusBadRequest, "invalid path")
		return
	}
	info, err := os.Stat(absPath)
	if err != nil {
		writePlain(w, http.StatusNotFound, "not found")
		return
	}
	if info.IsDir() {
		writePlain(w, http.StatusBadRequest, "not a file")
		return
	}
	mimeType := mime.TypeByExtension(filepath.Ext(absPath))
	if mimeType == "" {
		mimeType = "application/octet-stream"
	}
	w.Header().Set("Content-Disposition", "attachment; filename=\""+filepath.Base(absPath)+"\"")
	w.Header().Set("Content-Type", mimeType)
	http.ServeFile(w, r, absPath)
}

// handleHealth 返回服务健康状态，供部署脚本探测。
func handleHealth(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

// main 注册路由并启动 HTTP 服务，监听 addr 指定的地址。
func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("/api/list", handleList)
	mux.HandleFunc("/api/icon", handleIcon)
	mux.HandleFunc("/api/download", handleDownload)
	mux.HandleFunc("/api/health", handleHealth)
	mux.Handle("/", http.FileServer(http.Dir("./static")))
	log.Printf("listening on %s", addr)
	log.Fatal(http.ListenAndServe(addr, mux))
}
WEBDS_EOF
cat > "${APP_DIR}/go.mod" <<'WEBDS_EOF'
module webdesktop

go 1.21
WEBDS_EOF
cat > "${APP_DIR}/sync-yaru.sh" <<'WEBDS_EOF'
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
WEBDS_EOF
cat > "${APP_DIR}/uninstall.sh" <<'WEBDS_EOF'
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
BROWSE_ROOT="${WEBDESKTOP_ROOT:-/}"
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
WEBDS_EOF
cat > "${APP_DIR}/static/index.html" <<'WEBDS_EOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Web 桌面文件浏览器</title>
<style>
:root {
  --fg: #14181f;
  --fg-soft: #5b6472;
  --fg-faint: #8b94a3;
  --accent: #0b57d0;
  --accent-soft: rgba(11, 87, 208, 0.12);
  --panel: rgba(255, 255, 255, 0.86);
  --line: rgba(20, 24, 31, 0.10);
  --tile: rgba(255, 255, 255, 0.52);
  --radius: 14px;
}
* { box-sizing: border-box; }
html, body { margin: 0; padding: 0; height: 100%; }
body {
  color: var(--fg);
  font-family: "Noto Sans CJK SC", "PingFang SC", "Microsoft YaHei", system-ui, -apple-system, "Segoe UI", sans-serif;
  font-size: 15px;
  line-height: 1.5;
  /* 壁纸：两层柔和渐变，不使用任何品牌图形或外部图片 */
  background:
    radial-gradient(1200px 700px at 12% 8%, rgba(96, 132, 214, 0.18), transparent 60%),
    radial-gradient(1000px 620px at 88% 92%, rgba(140, 112, 214, 0.16), transparent 62%),
    linear-gradient(168deg, #f6f8fc 0%, #eaf0f9 52%, #e7ecf7 100%);
  background-attachment: fixed;
  -webkit-font-smoothing: antialiased;
}
button { font: inherit; color: inherit; }

/* 顶部面板 */
.topbar {
  position: sticky;
  top: 0;
  z-index: 20;
  background: var(--panel);
  border-bottom: 1px solid var(--line);
  box-shadow: 0 1px 12px rgba(20, 24, 31, 0.05);
}
.topbar-inner {
  display: flex;
  align-items: center;
  gap: 10px;
  max-width: 1240px;
  margin: 0 auto;
  padding: 10px 18px;
}
.crumbs { display: flex; align-items: center; gap: 2px; min-width: 0; flex-wrap: wrap; }
.crumbs button {
  border: 0;
  background: transparent;
  padding: 6px 10px;
  min-height: 32px;
  border-radius: 9px;
  color: var(--accent);
  cursor: pointer;
  transition: background-color 0.18s ease, transform 0.18s ease;
}
.crumbs button:hover { background: var(--accent-soft); }
.crumbs button:active { transform: scale(0.95); }
.crumbs button:focus-visible { outline: 2px solid var(--accent); outline-offset: 1px; }
.crumbs .sep { color: var(--fg-faint); font-size: 12px; }
.crumbs .current { color: var(--fg); font-weight: 600; padding: 6px 4px; }
.spacer { flex: 1 1 auto; }
.tools { display: flex; align-items: center; gap: 4px; }
.clock {
  font-variant-numeric: tabular-nums;
  font-size: 13px;
  color: var(--fg-soft);
  padding: 0 8px;
  white-space: nowrap;
}
.icon-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 38px;
  height: 38px;
  border: 1px solid transparent;
  border-radius: 10px;
  background: transparent;
  cursor: pointer;
  transition: background-color 0.18s ease, transform 0.18s ease, border-color 0.18s ease;
}
.icon-btn:hover { background: rgba(20, 24, 31, 0.06); }
.icon-btn:active { transform: scale(0.9); }
.icon-btn:focus-visible { outline: 2px solid var(--accent); outline-offset: 1px; }
.icon-btn[disabled] { opacity: 0.32; cursor: default; }
.icon-btn svg { width: 19px; height: 19px; }
.btn-text {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  height: 38px;
  padding: 0 14px;
  border: 1px solid var(--accent);
  border-radius: 10px;
  background: var(--accent);
  color: #fff;
  font-size: 13px;
  cursor: pointer;
  transition: transform 0.18s ease, background-color 0.18s ease, opacity 0.18s ease;
}
.btn-text svg { width: 15px; height: 15px; }
.btn-text:hover { background: #0a4bb8; }
.btn-text:active { transform: scale(0.95); }
.btn-text[disabled] { opacity: 0; pointer-events: none; }

/* 桌面图标区 */
.desktop {
  max-width: 1240px;
  margin: 0 auto;
  padding: 26px 18px 56px;
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(108px, 1fr));
  gap: 10px;
  align-content: start;
}
.tile {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 8px;
  padding: 12px 6px 10px;
  border-radius: var(--radius);
  border: 1px solid transparent;
  cursor: default;
  user-select: none;
  opacity: 0;
  transform: translateY(8px) scale(0.97);
  animation: tile-in 0.28s cubic-bezier(0.22, 1, 0.36, 1) forwards;
  transition: background-color 0.16s ease, border-color 0.16s ease, transform 0.16s ease;
}
@keyframes tile-in {
  to { opacity: 1; transform: translateY(0) scale(1); }
}
.tile:hover { background: var(--tile); }
.tile.selected { background: var(--accent-soft); border-color: rgba(11, 87, 208, 0.35); }
.tile:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px; }
.tile-icon {
  width: 60px;
  height: 60px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
}
.tile-icon img { width: 56px; height: 56px; object-fit: contain; }
.tile-icon svg { width: 48px; height: 48px; color: var(--fg-faint); }
.tile-name {
  max-width: 100%;
  font-size: 13px;
  text-align: center;
  overflow: hidden;
  text-overflow: ellipsis;
  display: -webkit-box;
  -webkit-line-clamp: 2;
  -webkit-box-orient: vertical;
  line-height: 1.35;
}
.empty {
  grid-column: 1 / -1;
  padding: 60px 12px;
  text-align: center;
  color: var(--fg-soft);
  opacity: 0;
  animation: tile-in 0.28s ease forwards;
}
.status {
  max-width: 1240px;
  margin: 0 auto;
  padding: 0 18px 28px;
  font-size: 12px;
  color: var(--fg-faint);
}
.status.error { color: #c62828; }

@media (max-width: 720px) {
  .topbar-inner { flex-wrap: wrap; row-gap: 6px; padding: 8px 12px; }
  .crumbs { flex: 1 1 100%; order: 1; }
  .tools { order: 2; margin-left: auto; }
  .icon-btn { width: 44px; height: 44px; }
  .btn-text { height: 44px; padding: 0 16px; }
  .clock { display: none; }
  .desktop { grid-template-columns: repeat(auto-fill, minmax(96px, 1fr)); gap: 6px; padding: 16px 10px 40px; }
  .tile-icon { width: 66px; height: 66px; }
  .tile-icon img { width: 60px; height: 60px; }
}
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after {
    animation-duration: 0.001ms !important;
    animation-iteration-count: 1 !important;
    transition-duration: 0.001ms !important;
  }
}
</style>
</head>
<body>
<svg width="0" height="0" style="position:absolute" aria-hidden="true">
  <symbol id="i-back" viewBox="0 0 24 24">
    <path d="M14 6l-6 6 6 6" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>
  </symbol>
  <symbol id="i-up" viewBox="0 0 24 24">
    <path d="M12 19V5M6 11l6-6 6 6" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>
  </symbol>
  <symbol id="i-refresh" viewBox="0 0 24 24">
    <path d="M20 12a8 8 0 1 1-2.4-5.7" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>
    <path d="M20 4v4h-4" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>
  </symbol>
  <symbol id="i-download" viewBox="0 0 24 24">
    <path d="M12 4v10m0 0l-4-4m4 4l4-4" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>
    <path d="M5 19h14" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>
  </symbol>
  <symbol id="i-folder" viewBox="0 0 24 24">
    <path d="M3 7a1 1 0 0 1 1-1h5l2 2h8a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/>
  </symbol>
  <symbol id="i-file" viewBox="0 0 24 24">
    <path d="M14 3H7a1 1 0 0 0-1 1v16a1 1 0 0 0 1 1h10a1 1 0 0 0 1-1V7z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/>
    <path d="M14 3v4h4" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/>
  </symbol>
</svg>

<header class="topbar">
  <div class="topbar-inner">
    <nav class="crumbs" id="crumbs" aria-label="路径"></nav>
    <span class="spacer"></span>
    <div class="tools">
      <button class="icon-btn" id="btn-back" title="后退" aria-label="后退"><svg><use href="#i-back"></use></svg></button>
      <button class="icon-btn" id="btn-up" title="上级目录" aria-label="上级目录"><svg><use href="#i-up"></use></svg></button>
      <button class="icon-btn" id="btn-refresh" title="刷新" aria-label="刷新"><svg><use href="#i-refresh"></use></svg></button>
      <button class="btn-text" id="btn-download" title="下载选中文件" disabled><svg><use href="#i-download"></use></svg><span>下载</span></button>
      <span class="clock" id="clock"></span>
    </div>
  </div>
</header>

<main class="desktop" id="desktop"></main>
<div class="status" id="status"></div>

<script src="app.js"></script>
</body>
</html>
WEBDS_EOF
cat > "${APP_DIR}/static/app.js" <<'WEBDS_EOF'
/* 桌面式文件浏览：图标铺在壁纸上，单击选中、双击打开，路径用 hash 记录。 */
(function () {
  'use strict';

  var desktopEl = document.getElementById('desktop');
  var crumbsEl = document.getElementById('crumbs');
  var statusEl = document.getElementById('status');
  var clockEl = document.getElementById('clock');
  var btnUp = document.getElementById('btn-up');
  var btnBack = document.getElementById('btn-back');
  var btnRefresh = document.getElementById('btn-refresh');
  var btnDownload = document.getElementById('btn-download');

  /* 当前浏览的相对路径，根目录用 "." 表示。 */
  var current = '.';
  /* 选中的条目路径，用于决定“下载”按钮的指向。 */
  var selected = null;

  /* 从 hash 中解析相对路径：#/a/b -> a/b，空 hash 或 #/ 视为根目录。 */
  function pathFromHash() {
    var raw = decodeURIComponent(location.hash.replace(/^#\/?/, '')).replace(/^\/+/, '');
    raw = raw.replace(/\/+$/, '');
    return raw === '' ? '.' : raw;
  }

  /* 写入 hash 以触发路由变化；根目录使用 "#/"。 */
  function navigate(path) {
    var target = path === '.' ? '#/' : '#/' + path;
    if (location.hash === target) {
      load(path);
    } else {
      location.hash = target;
    }
  }

  /* 父目录路径，根目录返回 null。 */
  function parentOf(path) {
    if (path === '.') {
      return null;
    }
    var parts = path.split('/');
    parts.pop();
    return parts.length === 0 ? '.' : parts.join('/');
  }

  /* 把字节数格式化为易读文本。 */
  function formatSize(bytes) {
    if (!bytes || bytes <= 0) {
      return '-';
    }
    var units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var index = 0;
    var value = bytes;
    while (value >= 1024 && index < units.length - 1) {
      value = value / 1024;
      index += 1;
    }
    var text = index === 0 ? String(value) : value.toFixed(1);
    return text + ' ' + units[index];
  }

  /* 生成图标地址，图标缺失时回退到内置矢量占位图。 */
  function iconUrl(name) {
    return '/api/icon?name=' + encodeURIComponent(name) + '&size=48x48';
  }

  /* 构造一个桌面图标。 */
  function buildTile(entry, index) {
    var tile = document.createElement('div');
    tile.className = 'tile';
    tile.tabIndex = 0;
    tile.setAttribute('role', 'button');
    tile.setAttribute('data-path', entry.path);
    tile.setAttribute('data-dir', entry.isDir ? '1' : '0');
    tile.style.animationDelay = Math.min(index, 18) * 14 + 'ms';

    var iconBox = document.createElement('span');
    iconBox.className = 'tile-icon';
    var img = document.createElement('img');
    img.src = iconUrl(entry.icon);
    img.alt = '';
    img.addEventListener('error', function () {
      var fallback = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      var use = document.createElementNS('http://www.w3.org/2000/svg', 'use');
      use.setAttribute('href', entry.isDir ? '#i-folder' : '#i-file');
      fallback.appendChild(use);
      img.replaceWith(fallback);
    });
    iconBox.appendChild(img);

    var name = document.createElement('span');
    name.className = 'tile-name';
    name.textContent = entry.name;
    if (!entry.isDir) {
      name.title = entry.name + ' · ' + formatSize(entry.size) + ' · ' + entry.mimeType;
    } else {
      name.title = entry.name;
    }

    tile.appendChild(iconBox);
    tile.appendChild(name);
    return tile;
  }

  /* 渲染面包屑导航。 */
  function renderCrumbs(path) {
    crumbsEl.textContent = '';
    var root = document.createElement('button');
    root.type = 'button';
    root.textContent = '桌面';
    root.addEventListener('click', function () {
      navigate('.');
    });
    crumbsEl.appendChild(root);
    if (path === '.') {
      return;
    }
    var parts = path.split('/');
    var accumulated = '';
    parts.forEach(function (part, index) {
      var sep = document.createElement('span');
      sep.className = 'sep';
      sep.textContent = '/';
      crumbsEl.appendChild(sep);
      accumulated = accumulated === '' ? part : accumulated + '/' + part;
      var target = accumulated;
      var crumb = document.createElement('button');
      crumb.type = 'button';
      crumb.textContent = part;
      if (index === parts.length - 1) {
        crumb.className = 'current';
      } else {
        crumb.addEventListener('click', function () {
          navigate(target);
        });
      }
      crumbsEl.appendChild(crumb);
    });
  }

  /* 选中某个图标。 */
  function selectTile(tile) {
    var tiles = desktopEl.querySelectorAll('.tile');
    tiles.forEach(function (item) {
      item.classList.remove('selected');
    });
    if (!tile) {
      selected = null;
      btnDownload.disabled = true;
      return;
    }
    tile.classList.add('selected');
    selected = tile.getAttribute('data-path');
    btnDownload.disabled = tile.getAttribute('data-dir') === '1';
  }

  /* 渲染桌面图标。 */
  function render(entries) {
    desktopEl.textContent = '';
    entries.forEach(function (entry, index) {
      desktopEl.appendChild(buildTile(entry, index));
    });
    if (entries.length === 0) {
      var empty = document.createElement('div');
      empty.className = 'empty';
      empty.textContent = '这个目录是空的';
      desktopEl.appendChild(empty);
    }
    selectTile(null);
    var dirs = entries.filter(function (entry) { return entry.isDir; }).length;
    var files = entries.length - dirs;
    statusEl.className = 'status';
    statusEl.textContent = dirs + ' 个文件夹 · ' + files + ' 个文件';
  }

  /* 显示错误提示。 */
  function showError(message) {
    desktopEl.textContent = '';
    statusEl.className = 'status error';
    statusEl.textContent = '读取失败：' + message;
  }

  /* 加载并渲染指定目录。 */
  function load(path) {
    current = path;
    renderCrumbs(path);
    btnUp.disabled = parentOf(path) === null;
    statusEl.className = 'status';
    statusEl.textContent = '加载中…';
    return fetch('/api/list?path=' + encodeURIComponent(path))
      .then(function (response) {
        if (!response.ok) {
          return response.text().then(function (text) {
            throw new Error(text || ('HTTP ' + response.status));
          });
        }
        return response.json();
      })
      .then(function (entries) {
        render(entries || []);
      })
      .catch(function (error) {
        showError(error.message);
      });
  }

  /* 顶部面板时钟。 */
  function tickClock() {
    var now = new Date();
    var week = ['日', '一', '二', '三', '四', '五', '六'][now.getDay()];
    clockEl.textContent = now.getMonth() + 1 + '月' + now.getDate() + '日 周' + week + ' ' +
      String(now.getHours()).padStart(2, '0') + ':' + String(now.getMinutes()).padStart(2, '0');
  }

  /* 下载选中的文件。 */
  function downloadSelected() {
    if (!selected) {
      return;
    }
    var tile = desktopEl.querySelector('.tile[data-path="' + selected.replace(/"/g, '\\"') + '"]');
    if (!tile || tile.getAttribute('data-dir') === '1') {
      return;
    }
    window.location.href = '/api/download?path=' + encodeURIComponent(selected);
  }

  /* 单击选中，双击打开目录或下载文件。 */
  desktopEl.addEventListener('click', function (event) {
    var tile = event.target.closest('.tile');
    selectTile(tile);
  });
  desktopEl.addEventListener('dblclick', function (event) {
    var tile = event.target.closest('.tile');
    if (!tile) {
      return;
    }
    if (tile.getAttribute('data-dir') === '1') {
      navigate(tile.getAttribute('data-path'));
    } else {
      downloadSelected();
    }
  });

  /* 键盘操作：回车打开，Backspace 回到上级。 */
  desktopEl.addEventListener('keydown', function (event) {
    if (event.key === 'Enter' || event.key === ' ') {
      var tile = event.target.closest('.tile');
      if (!tile) {
        return;
      }
      event.preventDefault();
      if (tile.getAttribute('data-dir') === '1') {
        navigate(tile.getAttribute('data-path'));
      } else {
        downloadSelected();
      }
    }
  });
  document.addEventListener('keydown', function (event) {
    if (event.key === 'Backspace') {
      var parent = parentOf(current);
      if (parent !== null) {
        event.preventDefault();
        navigate(parent);
      }
    }
  });

  btnUp.addEventListener('click', function () {
    var parent = parentOf(current);
    if (parent !== null) {
      navigate(parent);
    }
  });
  btnBack.addEventListener('click', function () {
    history.back();
  });
  btnRefresh.addEventListener('click', function () {
    load(current);
  });
  btnDownload.addEventListener('click', downloadSelected);

  window.addEventListener('hashchange', function () {
    load(pathFromHash());
  });

  tickClock();
  setInterval(tickClock, 30000);
  load(pathFromHash());
})();
WEBDS_EOF

chmod +x "${APP_DIR}/sync-yaru.sh" "${APP_DIR}/uninstall.sh"

# 下载依赖：Go 工具链
if command -v go >/dev/null 2>&1; then
  CURRENT_GO="$(go env GOVERSION 2>/dev/null | sed 's/^go//' | cut -d. -f1,2)"
  if [ -z "${CURRENT_GO}" ] || [ "${CURRENT_GO}" -lt 121 ] 2>/dev/null; then
    GO_NEEDED=1
  else
    GO_NEEDED=0
  fi
else
  GO_NEEDED=1
fi
if [ "${GO_NEEDED}" -eq 1 ]; then
  case "$(uname -m)" in
    x86_64) GO_ARCH="amd64" ;;
    aarch64|arm64) GO_ARCH="arm64" ;;
    *) fail "暂不支持的架构：$(uname -m)" ;;
  esac
  GO_TARBALL="go1.22.5.linux-${GO_ARCH}.tar.gz"
  GO_MIRRORS=(
    "https://dl.google.com/go/${GO_TARBALL}"
    "https://golang.google.cn/dl/${GO_TARBALL}"
    "https://mirrors.aliyun.com/golang/${GO_TARBALL}"
    "https://mirrors.ustc.edu.cn/golang/${GO_TARBALL}"
    "https://mirrors.tuna.tsinghua.edu.cn/golang/${GO_TARBALL}"
  )
  GO_OK=0
  for GO_MIRROR in "${GO_MIRRORS[@]}"; do
    log "下载 Go 工具链：${GO_MIRROR}"
    if curl -fsSL --connect-timeout 15 --max-time 900 "${GO_MIRROR}" -o "/tmp/${GO_TARBALL}"; then
      rm -rf /usr/local/go
      tar -C /usr/local -xzf "/tmp/${GO_TARBALL}"
      rm -f "/tmp/${GO_TARBALL}"
      ln -sf /usr/local/go/bin/go /usr/local/bin/go
      ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt
      GO_OK=1
      break
    fi
  done
  [ "${GO_OK}" -eq 1 ] || fail "Go 工具链下载失败，请手动安装 Go 1.21 以上版本"
fi
export PATH="/usr/local/go/bin:${PATH}"

log "同步 Yaru 图标"
bash "${APP_DIR}/sync-yaru.sh" || log "图标同步未完全成功，页面会使用内置占位图标"
export PATH="/usr/local/go/bin:${PATH}"

# 4. 编译
log "编译可执行文件"
cd "${APP_DIR}"
go build -o "${APP_DIR}/webdesktop" .

# 5. 准备浏览根目录
log "准备浏览根目录：${BROWSE_ROOT}"
mkdir -p "${BROWSE_ROOT}"
chmod 755 "${BROWSE_ROOT}"
# 后端按相对路径 ./static 与 ./icons 读取页面与图标，所以浏览根目录下必须备好这两项。
# 根目录是 / 时用软链，避免把文件复制到文件系统根上。
rm -rf "${BROWSE_ROOT}/static" "${BROWSE_ROOT}/icons"
if [ "${BROWSE_ROOT}" = "/" ]; then
  ln -sfn "${APP_DIR}/static" "${BROWSE_ROOT}/static"
  ln -sfn "${APP_DIR}/icons" "${BROWSE_ROOT}/icons"
else
  cp -r "${APP_DIR}/static" "${BROWSE_ROOT}/static"
  [ -d "${APP_DIR}/icons" ] && cp -r "${APP_DIR}/icons" "${BROWSE_ROOT}/icons"
fi

# 6. 启动服务
if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files >/dev/null 2>&1; then
  log "注册 systemd 服务"
  cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<UNIT
[Unit]
Description=Web 桌面文件浏览器
After=network.target

[Service]
Type=simple
WorkingDirectory=${BROWSE_ROOT}
ExecStart=${APP_DIR}/webdesktop
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || true
  systemctl restart "${SERVICE_NAME}"
  sleep 1
  systemctl --no-pager --lines=3 status "${SERVICE_NAME}" || true
else
  log "未检测到 systemd，改用 nohup 常驻方式"
  if [ -f "${PID_FILE}" ]; then
    kill "$(cat "${PID_FILE}")" 2>/dev/null || true
    sleep 1
  fi
  cd "${BROWSE_ROOT}"
  nohup "${APP_DIR}/webdesktop" > "${APP_DIR}/webdesktop.log" 2>&1 &
  echo $! > "${PID_FILE}"
  cat > /usr/local/bin/webdesktop-ctl <<CTL
#!/usr/bin/env bash
PID_FILE="${PID_FILE}"
APP_DIR="${APP_DIR}"
BROWSE_ROOT="${BROWSE_ROOT}"
stop_service() {
  if [ -f "\${PID_FILE}" ]; then
    kill "\$(cat "\${PID_FILE}")" 2>/dev/null || true
    rm -f "\${PID_FILE}"
  fi
}
start_service() {
  cd "\${BROWSE_ROOT}"
  nohup "\${APP_DIR}/webdesktop" >> "\${APP_DIR}/webdesktop.log" 2>&1 &
  echo \$! > "\${PID_FILE}"
}
case "\$1" in
  start) start_service ;;
  stop) stop_service ;;
  restart) stop_service; sleep 1; start_service ;;
  log) tail -n 50 "\${APP_DIR}/webdesktop.log" ;;
  *) echo "用法：webdesktop-ctl {start|stop|restart|log}"; exit 1 ;;
esac
CTL
  chmod +x /usr/local/bin/webdesktop-ctl
  sleep 1
fi

# 7. 健康检查
for i in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS --connect-timeout 3 --max-time 5 "http://127.0.0.1:8080/api/health" >/dev/null 2>&1; then
    log "健康检查通过"
    break
  fi
  sleep 1
done

# 8. 输出结果
IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -n "${IP}" ] || IP="127.0.0.1"
printf '\n'
log "安装完成"
printf '  本机访问：http://127.0.0.1:8080\n'
printf '  局域网访问：http://%s:8080\n' "${IP}"
printf '  项目目录：%s\n' "${APP_DIR}"
printf '  浏览根目录：%s\n' "${BROWSE_ROOT}"
printf '  图标目录：%s/icons\n' "${APP_DIR}"
printf '\n'
printf '  如需放行端口（ufw）：ufw allow 8080/tcp\n'
printf '  卸载：sudo %s/uninstall.sh（加 --purge-root 可连浏览根目录一起清）\n\n' "${APP_DIR}"
