const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const el = (id) => document.getElementById(id);

let currentState = null;
let timerHandle = null;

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
  if (currentState.is_recording && currentState.started_at_ms) {
    const text = formatElapsed(currentState.started_at_ms);
    el("panel-timer").textContent = text;
    el("tb-timer").textContent = `● ${text}`;
    el("tb-timer").classList.add("recording");
  } else if (currentState.is_stopping) {
    el("panel-timer").textContent = "00:00";
    el("tb-timer").textContent = "保存中";
    el("tb-timer").classList.remove("recording");
  } else {
    el("panel-timer").textContent = "00:00";
    el("tb-timer").textContent = "00:00";
    el("tb-timer").classList.remove("recording");
  }
}

function render(state) {
  currentState = state;
  const s = state.settings;
  const busy = state.is_recording || state.is_stopping;

  document.body.classList.toggle("mode-toolbar", s.display_mode === "toolbar");
  document.body.classList.toggle("mode-panel", s.display_mode !== "toolbar");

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

  // Buttons
  el("btn-full").disabled = busy;
  el("btn-region").disabled = busy;
  el("btn-app").disabled = busy;
  el("btn-stop").disabled = !state.is_recording;
  el("btn-shot-region").disabled = busy;
  el("btn-shot-label").textContent = state.is_recording ? "截取当前" : "全屏截图";

  // Toolbar buttons
  el("tb-full").classList.toggle("hidden", state.is_recording);
  el("tb-region").classList.toggle("hidden", state.is_recording);
  el("tb-app").classList.toggle("hidden", state.is_recording);
  el("tb-stop").classList.toggle("hidden", !state.is_recording);
  el("tb-target").classList.toggle("hidden", !state.is_recording);
  el("tb-target").textContent = state.target_short || "";

  // Audio switches
  const micActive = s.mic_wanted && state.mic_available;
  const sysActive = s.system_audio_wanted && state.system_audio_supported;
  el("sw-mic").checked = s.mic_wanted;
  el("sw-mic").disabled = busy || !state.mic_available;
  el("sw-mic").closest(".switch-item").classList.toggle("active", micActive);

  el("tb-sw-mic").checked = s.mic_wanted;
  el("tb-sw-mic").disabled = busy || !state.mic_available;
  el("tb-sw-mic").closest(".tb-switch").classList.toggle("active", micActive);

  el("sw-sys").checked = s.system_audio_wanted;
  el("sw-sys").disabled = busy || !state.system_audio_supported;
  el("sw-sys").closest(".switch-item").classList.toggle("active", sysActive);

  el("tb-sw-sys").checked = s.system_audio_wanted;
  el("tb-sw-sys").disabled = busy || !state.system_audio_supported;
  el("tb-sw-sys").closest(".tb-switch").classList.toggle("active", sysActive);

  // Volume sliders (live mid-recording)
  const micPct = Math.round(s.mic_volume * 100);
  const sysPct = Math.round(s.system_audio_volume * 100);
  el("vol-mic").value = micPct;
  el("vol-mic").disabled = !s.mic_wanted || !state.mic_available;
  el("vol-mic-label").textContent = `${micPct}%`;
  el("vol-sys").value = sysPct;
  el("vol-sys").disabled = !s.system_audio_wanted || !state.system_audio_supported;
  el("vol-sys-label").textContent = `${sysPct}%`;

  // Cursor switch
  el("sw-cursor").checked = s.show_cursor;
  el("sw-cursor").disabled = busy;
  el("sw-cursor").closest(".switch-item").classList.toggle("active", s.show_cursor);
  el("tb-cursor").disabled = busy;
  el("tb-cursor").classList.toggle("active", s.show_cursor);
  el("tb-cursor-label").textContent = s.show_cursor ? "录鼠标" : "隐鼠标";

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

function bindControls() {
  el("btn-full").addEventListener("click", () => callSafe("start_fullscreen"));
  el("btn-region").addEventListener("click", () => callSafe("open_region_overlay", { mode: "record" }));
  el("btn-app").addEventListener("click", () => callSafe("open_app_picker"));
  el("btn-stop").addEventListener("click", () => callSafe("stop_recording"));
  el("btn-shot").addEventListener("click", () => callSafe("take_screenshot"));
  el("btn-shot-region").addEventListener("click", () => callSafe("open_region_overlay", { mode: "screenshot" }));
  el("btn-to-toolbar").addEventListener("click", () => callSafe("set_display_mode", { mode: "toolbar" }));
  el("btn-folder").addEventListener("click", () => callSafe("open_output_folder"));
  el("btn-minimize").addEventListener("click", () => callSafe("minimize_to_tray"));
  el("btn-quit").addEventListener("click", () => callSafe("quit_app"));

  el("tb-full").addEventListener("click", () => callSafe("start_fullscreen"));
  el("tb-region").addEventListener("click", () => callSafe("open_region_overlay", { mode: "record" }));
  el("tb-app").addEventListener("click", () => callSafe("open_app_picker"));
  el("tb-stop").addEventListener("click", () => callSafe("stop_recording"));
  el("tb-shot").addEventListener("click", () => callSafe("take_screenshot"));
  el("tb-cursor").addEventListener("click", () => callSafe("toggle_cursor"));
  el("tb-expand").addEventListener("click", () => callSafe("set_display_mode", { mode: "panel" }));
  el("tb-minimize").addEventListener("click", () => callSafe("minimize_to_tray"));
  el("tb-quit").addEventListener("click", () => callSafe("quit_app"));

  el("sw-mic").addEventListener("change", () => callSafe("toggle_mic"));
  el("tb-sw-mic").addEventListener("change", () => callSafe("toggle_mic"));
  el("sw-sys").addEventListener("change", () => callSafe("toggle_system_audio"));
  el("tb-sw-sys").addEventListener("change", () => callSafe("toggle_system_audio"));
  el("sw-cursor").addEventListener("change", () => callSafe("toggle_cursor"));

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
