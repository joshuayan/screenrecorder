const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const el = (id) => document.getElementById(id);

let currentState = null;
let timerHandle = null;
let collapseTimer = null;

function formatElapsed(startedAtMs) {
  if (!startedAtMs) return "00:00";
  const total = Math.max(0, Math.floor((Date.now() - startedAtMs) / 1000));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const pad = (n) => String(n).padStart(2, "0");
  return h > 0 ? `${h}:${pad(m)}:${pad(s)}` : `${pad(m)}:${pad(s)}`;
}

function updateTimers() {
  if (!currentState) return;
  const s = currentState.settings || {};
  const isVertical = s.toolbar_orientation === "vertical";
  const isTopEdge = s.toolbar_dock_edge === "top";
  const pillLabel = el("edge-pill-label");
  if (currentState.is_recording && currentState.started_at_ms) {
    const text = formatElapsed(currentState.started_at_ms);
    el("panel-timer").textContent = text;
    el("tb-timer").textContent = isVertical ? text : `● ${text}`;
    el("tb-timer").classList.add("recording");
    if (pillLabel) pillLabel.textContent = isTopEdge ? text : "录中";
  } else if (currentState.is_stopping) {
    el("panel-timer").textContent = "00:00";
    el("tb-timer").textContent = isVertical ? "保存" : "保存中";
    el("tb-timer").classList.remove("recording");
    if (pillLabel) pillLabel.textContent = isTopEdge ? "保存中" : "保存";
  } else {
    el("panel-timer").textContent = "00:00";
    el("tb-timer").textContent = "00:00";
    el("tb-timer").classList.remove("recording");
    if (pillLabel) pillLabel.textContent = "录屏";
  }
}

function render(state) {
  currentState = state;
  const s = state.settings;
  const busy = state.is_recording || state.is_stopping;
  const isToolbar = s.display_mode === "toolbar";
  const isVertical = s.toolbar_orientation === "vertical";
  const isCollapsed = isToolbar && state.toolbar_collapsed;

  document.body.classList.toggle("mode-toolbar", isToolbar);
  document.body.classList.toggle("mode-panel", !isToolbar);
  document.body.classList.toggle("tb-vertical", isVertical);
  document.body.classList.toggle("tb-collapsed", isCollapsed);

  const tbView = el("toolbar-view");
  const edgePill = el("edge-pill");
  tbView.classList.toggle("hidden", isCollapsed);
  tbView.classList.toggle("tb-vertical", isVertical);
  tbView.classList.toggle("tb-recording", state.is_recording);
  edgePill.classList.toggle("hidden", !isCollapsed);
  edgePill.classList.toggle("edge-top", s.toolbar_dock_edge === "top");
  edgePill.classList.toggle("edge-left", s.toolbar_dock_edge === "left");
  edgePill.classList.toggle("edge-right", s.toolbar_dock_edge === "right");
  edgePill.classList.toggle("recording", state.is_recording);
  const pillArrow = el("edge-pill-arrow");
  if (pillArrow) {
    pillArrow.textContent =
      s.toolbar_dock_edge === "left"
        ? "›"
        : s.toolbar_dock_edge === "right"
          ? "‹"
          : "▾";
  }

  const banner = el("ffmpeg-banner");
  if (!state.ffmpeg_available && state.ffmpeg_hint) {
    banner.textContent = state.ffmpeg_hint;
    banner.classList.remove("hidden");
  } else {
    banner.classList.add("hidden");
  }

  const statusEl = el("panel-status");
  if (state.is_recording) {
    statusEl.textContent = `● 录制中：${state.target_label}`;
    statusEl.classList.add("recording");
  } else if (state.is_stopping) {
    statusEl.textContent = "⏳ 正在保存录像…";
    statusEl.classList.remove("recording");
  } else {
    statusEl.textContent = "◎ 就绪";
    statusEl.classList.remove("recording");
  }

  // Panel buttons
  el("btn-full").disabled = busy;
  el("btn-region").disabled = busy;
  el("btn-app").disabled = busy;
  el("btn-audio").disabled = busy;
  el("btn-stop").disabled = !state.is_recording;
  el("btn-shot-region").disabled = busy;
  el("btn-shot-label").textContent = state.is_recording ? "截取当前" : "全屏截图";

  // Compact toolbar buttons (recording = minimal capsule)
  el("tb-rec-menu").classList.toggle("hidden", state.is_recording);
  el("tb-audio").classList.toggle("hidden", state.is_recording);
  el("tb-settings").classList.toggle("hidden", state.is_recording);
  el("tb-expand").classList.toggle("hidden", state.is_recording);
  el("tb-sep-2").classList.toggle("hidden", state.is_recording);
  el("tb-stop").classList.toggle("hidden", !state.is_recording);

  // Audio switches (panel)
  const micActive = s.mic_wanted && state.mic_available;
  const sysActive = s.system_audio_wanted && state.system_audio_supported;
  el("sw-mic").checked = s.mic_wanted;
  el("sw-mic").disabled = busy || !state.mic_available;
  el("sw-mic").closest(".switch-item").classList.toggle("active", micActive);

  el("sw-sys").checked = s.system_audio_wanted;
  el("sw-sys").disabled = busy || !state.system_audio_supported;
  el("sw-sys").closest(".switch-item").classList.toggle("active", sysActive);

  // Volume sliders (live mid-recording)
  const micPct = Math.round(s.mic_volume * 100);
  const sysPct = Math.round(s.system_audio_volume * 100);
  el("vol-mic").value = micPct;
  el("vol-mic").disabled = !s.mic_wanted || !state.mic_available;
  el("vol-mic-label").textContent = `${micPct}%`;
  el("vol-sys").value = sysPct;
  el("vol-sys").disabled = !s.system_audio_wanted || !state.system_audio_supported;
  el("vol-sys-label").textContent = `${sysPct}%`;

  // Cursor switch (panel)
  el("sw-cursor").checked = s.show_cursor;
  el("sw-cursor").disabled = busy;
  el("sw-cursor").closest(".switch-item").classList.toggle("active", s.show_cursor);

  // Audio input device dropdown
  const select = el("sel-mic-device");
  const devices = Array.isArray(state.input_devices) ? state.input_devices : [];
  const defaultDev = devices.find((d) => d.is_default);
  const optionsSignature = JSON.stringify(devices.map((d) => `${d.id}|${d.name}|${d.is_default}`));
  if (select.dataset.sig !== optionsSignature) {
    select.innerHTML = "";
    const defOpt = document.createElement("option");
    defOpt.value = "";
    defOpt.textContent = defaultDev
      ? `系统默认（${defaultDev.name}）`
      : "系统默认（未检测到设备）";
    select.appendChild(defOpt);
    for (const d of devices) {
      const opt = document.createElement("option");
      opt.value = d.id;
      opt.textContent = d.is_default ? `${d.name}（系统默认）` : d.name;
      select.appendChild(opt);
    }
    select.dataset.sig = optionsSignature;
  }
  const hasSelected = devices.some((d) => d.id === s.mic_device);
  select.value = s.mic_device && hasSelected ? s.mic_device : "";
  select.disabled = busy || devices.length === 0;
  el("btn-refresh-audio").disabled = busy;

  el("mix-summary").textContent = `当前：${state.audio_summary}`;
  el("panel-result").textContent = state.last_result || "就绪";

  updateTimers();
  if (state.is_recording && !timerHandle) {
    timerHandle = setInterval(updateTimers, 500);
  } else if (!state.is_recording && timerHandle) {
    clearInterval(timerHandle);
    timerHandle = null;
  }
}

async function callSafe(cmd, args = {}) {
  try {
    await invoke(cmd, args);
  } catch (err) {
    el("panel-result").textContent = `❌ ${err}`;
  }
}

function scheduleCollapseIfNeeded() {
  clearTimeout(collapseTimer);
  if (!currentState) return;
  const s = currentState.settings;
  if (
    s.display_mode !== "toolbar" ||
    s.toolbar_dock_edge === "none" ||
    !s.toolbar_auto_hide ||
    currentState.toolbar_collapsed
  ) {
    return;
  }
  collapseTimer = setTimeout(() => {
    callSafe("set_toolbar_collapsed", { collapsed: true });
  }, 850);
}

function bindControls() {
  el("btn-full").addEventListener("click", () => callSafe("start_fullscreen"));
  el("btn-region").addEventListener("click", () => callSafe("open_region_overlay", { mode: "record" }));
  el("btn-app").addEventListener("click", () => callSafe("open_app_picker"));
  el("btn-audio").addEventListener("click", () => callSafe("start_audio_only"));
  el("btn-stop").addEventListener("click", () => callSafe("stop_recording"));
  el("btn-shot").addEventListener("click", () => callSafe("take_screenshot"));
  el("btn-shot-region").addEventListener("click", () => callSafe("open_region_overlay", { mode: "screenshot" }));
  el("btn-prompter").addEventListener("click", () => callSafe("toggle_prompter"));
  el("btn-to-toolbar").addEventListener("click", () => callSafe("set_display_mode", { mode: "toolbar" }));
  el("btn-folder-settings").addEventListener("click", () => callSafe("open_folder_settings"));
  el("btn-open-shot").addEventListener("click", () => callSafe("open_output_folder_kind", { kind: "screenshot" }));
  el("btn-open-video").addEventListener("click", () => callSafe("open_output_folder_kind", { kind: "video" }));
  el("btn-open-audio").addEventListener("click", () => callSafe("open_output_folder_kind", { kind: "audio" }));
  el("btn-minimize").addEventListener("click", () => callSafe("minimize_to_tray"));
  el("btn-quit").addEventListener("click", () => callSafe("quit_app"));

  // Compact toolbar actions
  el("tb-rec-menu").addEventListener("click", () => {
    clearTimeout(collapseTimer);
    callSafe("popup_record_menu");
  });
  el("tb-audio").addEventListener("click", () => callSafe("start_audio_only"));
  el("tb-stop").addEventListener("click", () => callSafe("stop_recording"));
  el("tb-shot").addEventListener("click", () => callSafe("take_screenshot"));
  el("tb-prompter").addEventListener("click", () => callSafe("toggle_prompter"));
  el("tb-settings").addEventListener("click", () => {
    clearTimeout(collapseTimer);
    callSafe("popup_toolbar_settings_menu");
  });
  el("tb-expand").addEventListener("click", () => callSafe("set_display_mode", { mode: "panel" }));

  // Edge auto-hide hover handlers
  el("toolbar-view").addEventListener("mouseenter", () => {
    clearTimeout(collapseTimer);
  });
  el("toolbar-view").addEventListener("mouseleave", scheduleCollapseIfNeeded);

  const expandFromEdge = () => {
    clearTimeout(collapseTimer);
    callSafe("set_toolbar_collapsed", { collapsed: false });
  };
  el("edge-pill").addEventListener("mouseenter", expandFromEdge);
  el("edge-pill").addEventListener("click", expandFromEdge);

  // Panel switches
  el("sw-mic").addEventListener("change", () => callSafe("toggle_mic"));
  el("sw-sys").addEventListener("change", () => callSafe("toggle_system_audio"));
  el("sw-cursor").addEventListener("change", () => callSafe("toggle_cursor"));
  el("sel-mic-device").addEventListener("change", (e) => {
    callSafe("set_mic_device", { device: e.target.value });
  });
  el("btn-refresh-audio").addEventListener("click", () => callSafe("refresh_audio_devices"));

  const onVolumeInput = () => {
    const mic = Number(el("vol-mic").value) / 100;
    const sys = Number(el("vol-sys").value) / 100;
    el("vol-mic-label").textContent = `${Math.round(mic * 100)}%`;
    el("vol-sys-label").textContent = `${Math.round(sys * 100)}%`;
    callSafe("set_volumes", { mic, system: sys });
  };
  el("vol-mic").addEventListener("input", onVolumeInput);
  el("vol-sys").addEventListener("input", onVolumeInput);
}

async function init() {
  bindControls();
  await listen("sr://state", (event) => render(event.payload));
  const state = await invoke("get_state");
  render(state);
}

init();
