/* 文件浏览器前端逻辑：使用 hash 路由保存当前路径，列表排序与图标均由后端提供。 */
(function () {
  'use strict';

  var listEl = document.getElementById('list');
  var emptyEl = document.getElementById('empty');
  var crumbsEl = document.getElementById('crumbs');
  var statusEl = document.getElementById('status');
  var btnUp = document.getElementById('btn-up');
  var btnBack = document.getElementById('btn-back');
  var btnHome = document.getElementById('btn-home');
  var btnRefresh = document.getElementById('btn-refresh');

  /* 当前浏览的相对路径，根目录用 "." 表示。 */
  var current = '.';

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
    if (bytes <= 0) {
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

  /* 生成图标地址，图标缺失时由 onerror 回退到内置矢量占位图。 */
  function iconUrl(name) {
    return '/api/icon?name=' + encodeURIComponent(name) + '&size=48x48';
  }

  /* 构造单个条目节点。 */
  function buildRow(entry, index) {
    var row = document.createElement('li');
    row.className = 'row' + (entry.isDir ? ' is-dir' : '');
    row.style.animationDelay = Math.min(index, 12) * 12 + 'ms';
    row.tabIndex = 0;
    row.setAttribute('data-path', entry.path);

    var iconBox = document.createElement('span');
    iconBox.className = 'row-icon';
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
    name.className = 'row-name';
    name.textContent = entry.name;

    var size = document.createElement('span');
    size.className = 'row-size';
    size.textContent = entry.isDir ? '-' : formatSize(entry.size);

    var type = document.createElement('span');
    type.className = 'row-type';
    type.textContent = entry.mimeType;

    var action;
    if (entry.isDir) {
      // 目录不提供下载，改为进入子目录的操作按钮。
      action = document.createElement('button');
      action.className = 'row-action';
      action.type = 'button';
      action.title = '打开';
      var enterIcon = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      var enterUse = document.createElementNS('http://www.w3.org/2000/svg', 'use');
      enterUse.setAttribute('href', '#i-enter');
      enterIcon.appendChild(enterUse);
      action.appendChild(enterIcon);
      var enterText = document.createElement('span');
      enterText.textContent = '打开';
      action.appendChild(enterText);
    } else {
      action = document.createElement('a');
      action.className = 'row-action';
      action.href = '/api/download?path=' + encodeURIComponent(entry.path);
      action.setAttribute('download', entry.name);
      action.title = '下载';
      var actionIcon = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      var actionUse = document.createElementNS('http://www.w3.org/2000/svg', 'use');
      actionUse.setAttribute('href', '#i-download');
      actionIcon.appendChild(actionUse);
      var actionText = document.createElement('span');
      actionText.textContent = '下载';
      action.appendChild(actionIcon);
      action.appendChild(actionText);
    }

    row.appendChild(iconBox);
    row.appendChild(name);
    row.appendChild(size);
    row.appendChild(type);
    row.appendChild(action);
    return row;
  }

  /* 渲染面包屑导航。 */
  function renderCrumbs(path) {
    crumbsEl.textContent = '';
    var root = document.createElement('button');
    root.type = 'button';
    root.textContent = '根目录';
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

  /* 渲染列表内容。 */
  function render(entries) {
    listEl.textContent = '';
    entries.forEach(function (entry, index) {
      listEl.appendChild(buildRow(entry, index));
    });
    emptyEl.hidden = entries.length !== 0;
    var dirs = entries.filter(function (entry) { return entry.isDir; }).length;
    var files = entries.length - dirs;
    statusEl.className = 'status';
    statusEl.textContent = '共 ' + dirs + ' 个目录，' + files + ' 个文件';
  }

  /* 显示错误提示。 */
  function showError(message) {
    listEl.textContent = '';
    emptyEl.hidden = true;
    statusEl.className = 'status error';
    statusEl.textContent = '读取失败：' + message;
  }

  /* 加载并渲染指定目录。 */
  function load(path) {
    current = path;
    renderCrumbs(path);
    var parent = parentOf(path);
    btnUp.disabled = parent === null;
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

  /* 点击目录进入子目录，点击下载链接则由浏览器直接下载。 */
  listEl.addEventListener('click', function (event) {
    if (event.target.closest('a')) {
      return;
    }
    var row = event.target.closest('.row');
    if (!row) {
      return;
    }
    if (row.classList.contains('is-dir')) {
      navigate(row.getAttribute('data-path'));
    }
  });

  /* 键盘操作：回车或空格打开目录。 */
  listEl.addEventListener('keydown', function (event) {
    if (event.key !== 'Enter' && event.key !== ' ') {
      return;
    }
    var row = event.target.closest('.row');
    if (row && row.classList.contains('is-dir')) {
      event.preventDefault();
      navigate(row.getAttribute('data-path'));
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
  btnHome.addEventListener('click', function () {
    navigate('.');
  });
  btnRefresh.addEventListener('click', function () {
    load(current);
  });

  window.addEventListener('hashchange', function () {
    load(pathFromHash());
  });

  load(pathFromHash());
})();
