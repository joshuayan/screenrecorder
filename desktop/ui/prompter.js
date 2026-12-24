const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const el = (id) => document.getElementById(id);

let currentState = null;
let timerHandle = null;
let saveHandle = null;
let rafHandle = null;
let lastFrameTime = 0;
let isAutoScrolling = false;
let wasRecording = false;

function formatElapsed(startedAtMs) {
  if (!startedAtMs) return "00:00";
  const total = Math.max(0, Math.floor((Date.now() - startedAtMs) / 1000));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const pad = (n) => String(n).padStart(2, "0");
  return h > 0 ? `${h}:${pad(m)}:${pad(s)}` : `${pad(m)}:${pad(s)}`;
}

function updateTimer() {
  const timerEl = el("pr-timer");
  if (currentState && currentState.is_recording && currentState.started_at_ms) {
    timerEl.textContent = `● ${formatElapsed(currentState.started_at_ms)}`;
    timerEl.classList.add("recording");
  } else if (currentState && currentState.is_stopping) {
    timerEl.textContent = "保存中";
    timerEl.classList.remove("recording");
  } else {
    timerEl.textContent = "00:00";
    timerEl.classList.remove("recording");
  }
}

function applyVisualSettings() {
  const fontSize = Number(el("pr-font").value);
  const speed = Number(el("pr-speed").value);
  const opacity = Number(el("pr-opacity").value) / 100;
  el("pr-text").style.fontSize = `${fontSize}px`;
  el("pr-font-label").textContent = `${fontSize}px`;
  el("pr-speed-label").textContent = `${speed}`;
  el("pr-opacity-label").textContent = `${Math.round(opacity * 100)}%`;
  el("prompter-root").style.opacity = String(opacity);
}

function scheduleSave() {
  clearTimeout(saveHandle);
  saveHandle = setTimeout(() => {
    invoke("update_prompter", {
      text: el("pr-text").value,
      fontSize: Number(el("pr-font").value),
      scrollSpeed: Number(el("pr-speed").value),
      opacity: Number(el("pr-opacity").value) / 100,
      autoScroll: el("pr-auto-scroll").checked,
    }).catch(() => {});
  }, 180);
}

function stepScroll(now) {
  if (!isAutoScrolling) return;
  const dt = lastFrameTime ? Math.min(0.1, (now - lastFrameTime) / 1000) : 0;
  lastFrameTime = now;
  const textarea = el("pr-text");
  const maxScroll = Math.max(0, textarea.scrollHeight - textarea.clientHeight);
  if (maxScroll <= 1) {
    stopAutoScroll();
    return;
  }
  const speed = Number(el("pr-speed").value);
  textarea.scrollTop = Math.min(maxScroll, textarea.scrollTop + speed * dt);
  if (textarea.scrollTop >= maxScroll - 0.5) {
    stopAutoScroll();
    return;
  }
  rafHandle = requestAnimationFrame(stepScroll);
}

function startAutoScroll() {
  if (isAutoScrolling) return;
  isAutoScrolling = true;
  lastFrameTime = 0;
  el("pr-scroll").textContent = "⏸ 暂停滚动";
  rafHandle = requestAnimationFrame(stepScroll);
}

function stopAutoScroll() {
  isAutoScrolling = false;
  if (rafHandle) {
    cancelAnimationFrame(rafHandle);
    rafHandle = null;
  }
  el("pr-scroll").textContent = "▶ 自动滚动";
}

function render(state, isInitial = false) {
  currentState = state;
  const s = state.settings;

  if (isInitial) {
    el("pr-text").value = s.prompter_text || "";
    el("pr-font").value = s.prompter_font_size || 22;
    el("pr-speed").value = s.prompter_scroll_speed || 36;
    el("pr-opacity").value = Math.round((s.prompter_opacity ?? 0.94) * 100);
    el("pr-auto-scroll").checked = s.prompter_auto_scroll !== false;
    applyVisualSettings();
  }

  const recBtn = el("pr-rec");
  if (state.is_recording) {
    recBtn.textContent = "⏹ 停止录音";
    recBtn.classList.add("btn-danger");
    recBtn.disabled = false;
  } else if (state.is_stopping) {
    recBtn.textContent = "保存中…";
    recBtn.classList.remove("btn-danger");
    recBtn.disabled = true;
  } else {
    recBtn.textContent = "🎙 开始录音";
    recBtn.classList.remove("btn-danger");
    recBtn.disabled = false;
  }

  const hasText = el("pr-text").value.trim().length > 0;
  if (state.is_recording && !wasRecording) {
    if (el("pr-auto-scroll").checked && hasText) {
      startAutoScroll();
    }
  } else if (!state.is_recording && wasRecording) {
    stopAutoScroll();
  }
  wasRecording = state.is_recording;

  updateTimer();
  if (state.is_recording && !timerHandle) {
    timerHandle = setInterval(updateTimer, 500);
  } else if (!state.is_recording && timerHandle) {
    clearInterval(timerHandle);
    timerHandle = null;
  }
}

function bindEvents() {
  el("pr-rec").addEventListener("click", () => {
    if (currentState && currentState.is_recording) {
      invoke("stop_recording").catch(() => {});
    } else {
      invoke("start_audio_only").catch((err) => {
        el("pr-timer").textContent = `❌ ${err}`;
      });
    }
  });

  el("pr-scroll").addEventListener("click", () => {
    if (isAutoScrolling) {
      stopAutoScroll();
    } else {
      startAutoScroll();
    }
  });

  el("pr-top").addEventListener("click", () => {
    el("pr-text").scrollTop = 0;
  });

  el("pr-import").addEventListener("click", () => el("pr-file").click());
  el("pr-file").addEventListener("change", (e) => {
    const file = e.target.files && e.target.files[0];
    if (!file) return;
    const reader = new FileReader();
    reader.onload = () => {
      el("pr-text").value = String(reader.result || "");
      el("pr-text").scrollTop = 0;
      scheduleSave();
    };
    reader.readAsText(file, "utf-8");
    e.target.value = "";
  });

  el("pr-clear").addEventListener("click", () => {
    stopAutoScroll();
    el("pr-text").value = "";
    el("pr-text").scrollTop = 0;
    scheduleSave();
  });

  el("pr-text").addEventListener("input", scheduleSave);

  for (const id of ["pr-font", "pr-speed", "pr-opacity"]) {
    el(id).addEventListener("input", () => {
      applyVisualSettings();
      scheduleSave();
    });
  }

  el("pr-auto-scroll").addEventListener("change", scheduleSave);
}

async function init() {
  bindEvents();
  await listen("sr://state", (event) => render(event.payload, false));
  const state = await invoke("get_state");
  render(state, true);
}

init();
