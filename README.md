# webdesktop —— Web 桌面文件浏览器

后端只使用 Go 标准库，前端只使用原生 HTML/CSS/JS，没有任何第三方依赖、CDN 或构建步骤。
图标通过文件路径从本地 Yaru 图标目录读取，Go 源码里不含任何内嵌图标数据。

## 目录结构

```
webdesktop/
├── go.mod
├── main.go
├── sync-yaru.sh
├── download.sh
├── uninstall.sh
├── install.sh            # 兼容入口，等价于 download.sh
├── static/
│   ├── index.html
│   └── app.js
└── README.md
```

## 运行步骤

1. 准备 Go 1.21 或更高版本（`go version` 确认）。
2. 可选：同步 Yaru 图标到本地图标目录

   ```bash
   ./sync-yaru.sh
   ```

   图标会写入 `./icons/{48x48,scalable}/{mimetypes,places}`。脚本依次尝试
   raw.githubusercontent.com、jsDelivr、ghproxy、api.github.com 四条通道，任一条可用即可完成同步。

3. 启动服务

   ```bash
   go run .
   ```

4. 浏览器访问 <http://127.0.0.1:8080>

### 一键安装（Linux）

```bash
bash -c "$(curl -sSL https://raw.githubusercontent.com/pyxyd/webdesktop/main/download.sh)"
```

`download.sh`（下载并安装）与 `uninstall.sh`（卸载）两个脚本，站点直链或本地文件两种方式任选其一直接运行：

| 脚本 | GitHub 直链（raw） | GitHub 镜像（jsDelivr） | 本地直接跑 |
| --- | --- | --- | --- |
| 下载并安装 | `bash -c "$(curl -sSL https://raw.githubusercontent.com/pyxyd/webdesktop/main/download.sh)"` | `bash -c "$(curl -sSL https://cdn.jsdelivr.net/gh/pyxyd/webdesktop@main/download.sh)"` | `sudo bash download.sh` |
| 卸载 | `bash -c "$(curl -sSL https://raw.githubusercontent.com/pyxyd/webdesktop/main/uninstall.sh)"` | `bash -c "$(curl -sSL https://cdn.jsdelivr.net/gh/pyxyd/webdesktop@main/uninstall.sh)"` | `sudo bash uninstall.sh` |

脚本托管在 GitHub 仓库 <https://github.com/pyxyd/webdesktop>，两条直链指向同一份文件；raw 不通时用 jsDelivr 镜像。

拿到仓库文件后也可以不经过任何站点，直接在本目录运行：

```bash
sudo bash download.sh     # 下载依赖并安装
sudo bash uninstall.sh    # 卸载
```

安装脚本会完成：检查 root 权限 → 缺失时下载 Go 1.22.5 → 写入 `/opt/webdesktop` →
同步图标 → 编译 → 注册 systemd 服务 `webdesktop` → 健康检查 → 打印访问地址。

- 项目目录：`/opt/webdesktop`
- 浏览根目录：`/`（整个文件系统，桌面上就是这台机器的全部目录）；安装时用 `WEBDESKTOP_ROOT=/your/path bash -c "..."` 可改成只看某个子目录
- 没有 systemd 的环境会退化为 nohup 常驻，并用 `webdesktop-ctl {start|stop|restart|log}` 控制
- 卸载：`sudo /opt/webdesktop/uninstall.sh`（加 `--purge-root` 可连空的浏览根目录一起清）

### 卸载

```bash
sudo /opt/webdesktop/uninstall.sh              # 卸载服务与程序，清理浏览根目录里复制进去的 static/icons
sudo /opt/webdesktop/uninstall.sh --keep-root  # 同上，但保留浏览根目录本身
sudo /opt/webdesktop/uninstall.sh --purge-root # 同上，且浏览根目录为空时一并删除
```

卸载脚本只删本程序自己产生的东西：浏览根目录里你自己放的文件一律保留（程序目录里的 static/icons 副本内容一旦被改动过，就会当作用户数据跳过）。走 autoinstall 装系统时写进 `/etc/rc.local` 的痕迹也会被清掉，原文件备份为 `/etc/rc.local.webdesktop.bak`。
## 行为清单

### 脚本

| 脚本 | 作用 |
| --- | --- |
| `download.sh` | 下载依赖（Go 1.22 工具链 + Yaru 图标）→ 写入项目文件 → 编译 → 注册 systemd 服务（无 systemd 时退化为 nohup 常驻）→ 健康检查 → 打印访问地址 |
| `uninstall.sh` | 停服务、删 `webdesktop-ctl`、删 `/opt/webdesktop`、清理浏览根目录里由安装脚本复制的 `static`/`icons`；你自己放在浏览根目录里的文件一律保留 |
| `sync-yaru.sh` | 只同步 Yaru 图标到 `./icons`，可单独运行 |

### HTTP 接口

| 接口 | 说明 | 成功响应 | 错误响应 |
| --- | --- | --- | --- |
| `GET /api/list?path=<相对路径>` | 列出目录内容，目录优先、名称升序（服务端排序） | `200` + JSON 数组（空目录为 `[]`） | `400 invalid path` / `404 not found` / `400 not a directory` |
| `GET /api/icon?name=<图标名>&size=<尺寸>` | 按名称与尺寸返回本地 Yaru 图标 | `200` + `image/svg+xml`，`Cache-Control: public, max-age=86400` | `400 invalid icon name` / `404 icon not found` |
| `GET /api/download?path=<相对路径>` | 以附件下载文件 | `200` + `Content-Disposition: attachment` | `400 invalid path` / `404 not found` / `400 not a file` |
| `GET /api/health` | 健康检查 | `200` + `{"status":"ok"}` | - |

### 路径与安全

- 所有列表与下载请求都经过 `safeJoin`：拒绝绝对路径、拒绝 `..` 穿越，并对结果做二次前缀校验。
- 非法路径一律返回 `400` 与纯文本 `invalid path`。
- 图标名只允许 `[a-zA-Z0-9._+-]`，长度不超过 128，且不含 `..`、`/`、`\`。
- 路径字段由服务端拼好（相对 rootDir 的完整相对路径），前端不做路径拼接。

### 页面行为

- 界面是桌面形态：壁纸背景 + 顶部面板 + 铺在壁纸上的图标网格，不放任何应用图标或品牌图形。
- 目录排序、图标名、MIME 类型全部来自后端，前端只负责渲染。
- 单击图标选中，双击进入文件夹，双击文件直接下载；选中文件后顶部面板出现“下载”按钮。
- 路径用 hash 记录（`#/a/b`），顶部面板的面包屑可跳到任意上级；后退 / 上级 / 刷新按钮与 Backspace 键都可用。
- 文件大小与 MIME 类型放在图标的悬停提示里，不占用桌面空间。
- 图标请求失败时回退到内置矢量占位图，页面不会出现破图。
- 动画只作用于 `transform` 与 `opacity`，时长不超过 400ms，并尊重 `prefers-reduced-motion`。
- 移动端图标更大、按钮触控区不小于 44px，不依赖 hover。

## 已知限制

- 根目录固定为程序的工作目录（`main.go` 中的 `rootDir = "."`），端口固定 `:8080`；要浏览其它目录需要改这两个常量后重新编译。
- 只读：支持浏览与下载，不提供上传、删除、重命名。
- 浏览根目录默认是 `/`，页面能读到整台机器的文件（`/etc`、`/home` 都在内）；没有鉴权与 HTTPS，**只适合放在内网或加反向代理之后**，别直接暴露到公网。
- 因为后端按相对路径 `./static`、`./icons` 取页面与图标，浏览根目录下会出现 `static`、`icons` 两个条目（指向程序目录的软链）。
- 图标依赖 GitHub 上的 Ubuntu 官方 Yaru 上游仓库（`ubuntu/yaru`）；网络受限时 `sync-yaru.sh` 会失败，页面改用内置占位图标。
- Yaru 上游没有彩色的 `folder.svg`，该图标取自 Yaru 的上游基座 Adwaita（`gnome/adwaita-icon-theme`）。
- MIME 类型取自 Go 内置表，可能与系统 `mime` 命令不一致（例如 `.mod` 会被识别为 `video/mpeg`）。
- 安装脚本把 `static` 与 `icons` 复制到浏览根目录（后端按相对路径读取），因此文件列表里会看到这两个目录。
- 一键安装链接托管在 GitHub 仓库 `pyxyd/webdesktop`（raw + jsDelivr 两条直链），脚本改动后重新 push 即可更新；也可直接用仓库里的脚本文件运行，不依赖任何站点。
