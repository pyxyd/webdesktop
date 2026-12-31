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