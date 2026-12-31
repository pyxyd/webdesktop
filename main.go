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
