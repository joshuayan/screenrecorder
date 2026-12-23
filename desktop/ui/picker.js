const { invoke } = window.__TAURI__.core;
const { getCurrentWindow } = window.__TAURI__.window;

const listEl = document.getElementById("list");
const searchEl = document.getElementById("search");
const tabApps = document.getElementById("tab-apps");
const tabWindows = document.getElementById("tab-windows");
const btnStart = document.getElementById("btn-start");
const btnCancel = document.getElementById("btn-cancel");
const btnRefresh = document.getElementById("btn-refresh");

let mode = "apps";
let catalog = { apps: [], windows: [] };
let filtered = [];
let selectedIndex = -1;

function applyFilter() {
  const q = searchEl.value.trim().toLowerCase();
  const source = mode === "apps" ? catalog.apps : catalog.windows;
  filtered = q
    ? source.filter((item) => {
        const name = (item.app_name || "").toLowerCase();
        const title = (item.title || item.primary_title || "").toLowerCase();
        return name.includes(q) || title.includes(q);
      })
    : source.slice();

  selectedIndex = filtered.length > 0 ? 0 : -1;
  renderList();
}

function renderList() {
  listEl.innerHTML = "";
  if (filtered.length === 0) {
    const empty = document.createElement("div");
    empty.className = "picker-empty";
    empty.textContent = searchEl.value.trim()
      ? `未找到匹配「${searchEl.value.trim()}」的目标`
      : "未找到可录制的应用或窗口";
    listEl.appendChild(empty);
    btnStart.disabled = true;
    return;
  }

  btnStart.disabled = selectedIndex < 0;
  filtered.forEach((item, idx) => {
    const row = document.createElement("div");
    row.className = "picker-item" + (idx === selectedIndex ? " selected" : "");

    const meta = document.createElement("div");
    meta.className = "picker-meta";
    const name = document.createElement("div");
    name.className = "picker-name";
    name.textContent = item.app_name || "未知应用";
    const sub = document.createElement("div");
    sub.className = "picker-sub";
    if (mode === "apps") {
      sub.textContent = item.primary_title || `${item.width} × ${item.height}`;
    } else {
      sub.textContent = item.title || `${item.app_name}（主窗口）`;
    }
    meta.appendChild(name);
    meta.appendChild(sub);

    const badge = document.createElement("div");
    badge.className = "picker-badge";
    if (mode === "apps") {
      badge.textContent = `${item.window_count} 个窗口 · ${item.width}×${item.height}`;
    } else {
      badge.textContent = item.is_minimized ? "已最小化" : `${item.width}×${item.height}`;
    }

    row.appendChild(meta);
    row.appendChild(badge);
    row.addEventListener("click", () => {
      selectedIndex = idx;
      renderList();
    });
    row.addEventListener("dblclick", () => {
      selectedIndex = idx;
      confirm();
    });
    listEl.appendChild(row);
  });
}

async function reload() {
  listEl.innerHTML = `<div class="picker-empty">正在获取运行中的应用与窗口…</div>`;
  btnStart.disabled = true;
  try {
    catalog = await invoke("list_targets");
    applyFilter();
  } catch (err) {
    listEl.innerHTML = `<div class="picker-empty">获取失败：${err}</div>`;
  }
}

async function confirm() {
  if (selectedIndex < 0 || selectedIndex >= filtered.length) return;
  const item = filtered[selectedIndex];
  try {
    if (mode === "apps") {
      await invoke("start_application", {
        pid: item.pid,
        primaryWindowId: item.primary_window_id,
        appName: item.app_name,
      });
    } else {
      await invoke("start_window", {
        windowId: item.id,
        appName: item.app_name,
        title: item.title || "",
      });
    }
  } catch (err) {
    listEl.innerHTML = `<div class="picker-empty">启动失败：${err}</div>`;
  }
}

async function cancel() {
  await getCurrentWindow().close();
}

tabApps.addEventListener("click", () => {
  mode = "apps";
  tabApps.classList.add("active");
  tabWindows.classList.remove("active");
  applyFilter();
});

tabWindows.addEventListener("click", () => {
  mode = "windows";
  tabWindows.classList.add("active");
  tabApps.classList.remove("active");
  applyFilter();
});

searchEl.addEventListener("input", applyFilter);
btnRefresh.addEventListener("click", reload);
btnStart.addEventListener("click", confirm);
btnCancel.addEventListener("click", cancel);

window.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    cancel();
  } else if (e.key === "Enter") {
    confirm();
  } else if (e.key === "ArrowDown" && filtered.length > 0) {
    e.preventDefault();
    selectedIndex = Math.min(filtered.length - 1, selectedIndex + 1);
    renderList();
  } else if (e.key === "ArrowUp" && filtered.length > 0) {
    e.preventDefault();
    selectedIndex = Math.max(0, selectedIndex - 1);
    renderList();
  }
});

reload();
