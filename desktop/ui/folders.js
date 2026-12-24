const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const { getCurrentWindow } = window.__TAURI__.window;

const el = (id) => document.getElementById(id);

let dirty = false;

function render(state) {
  const s = state.settings;
  const defDir = state.default_output_dir || "";

  el("dir-screenshot").placeholder = defDir ? `${defDir}（默认）` : "使用默认目录";
  el("dir-video").placeholder = defDir ? `${defDir}（默认）` : "使用默认目录";
  el("dir-audio").placeholder = defDir ? `${defDir}（默认）` : "使用默认目录";

  if (!dirty) {
    el("dir-screenshot").value = s.screenshot_dir || "";
    el("dir-video").value = s.video_dir || "";
    el("dir-audio").value = s.audio_dir || "";
  }

  el("dir-screenshot").title = state.resolved_screenshot_dir || defDir;
  el("dir-video").title = state.resolved_video_dir || defDir;
  el("dir-audio").title = state.resolved_audio_dir || defDir;
  el("default-dir-hint").textContent = defDir ? `默认目录：${defDir}` : "";
}

function showMsg(text) {
  el("folders-msg").textContent = text;
}

async function saveDirs() {
  try {
    const snap = await invoke("set_output_dirs", {
      screenshotDir: el("dir-screenshot").value.trim(),
      videoDir: el("dir-video").value.trim(),
      audioDir: el("dir-audio").value.trim(),
    });
    dirty = false;
    render(snap);
    showMsg("✅ 保存成功");
  } catch (err) {
    showMsg(`❌ ${err}`);
  }
}

function bindEvents() {
  for (const id of ["dir-screenshot", "dir-video", "dir-audio"]) {
    el(id).addEventListener("input", () => {
      dirty = true;
      showMsg("有未保存的修改");
    });
  }

  document.querySelectorAll("[data-pick]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const kind = btn.getAttribute("data-pick");
      try {
        const snap = await invoke("pick_output_folder", { kind });
        if (snap) {
          dirty = false;
          render(snap);
          showMsg("✅ 已更新目录");
        }
      } catch (err) {
        showMsg(`❌ ${err}`);
      }
    });
  });

  document.querySelectorAll("[data-open]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const kind = btn.getAttribute("data-open");
      try {
        await invoke("open_output_folder_kind", { kind });
      } catch (err) {
        showMsg(`❌ ${err}`);
      }
    });
  });

  document.querySelectorAll("[data-reset]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const kind = btn.getAttribute("data-reset");
      if (kind === "screenshot") el("dir-screenshot").value = "";
      if (kind === "video") el("dir-video").value = "";
      if (kind === "audio") el("dir-audio").value = "";
      await saveDirs();
    });
  });

  el("btn-reset-all").addEventListener("click", async () => {
    el("dir-screenshot").value = "";
    el("dir-video").value = "";
    el("dir-audio").value = "";
    await saveDirs();
  });

  el("btn-save-dirs").addEventListener("click", saveDirs);
  el("btn-close-dirs").addEventListener("click", () => getCurrentWindow().close());
}

async function init() {
  bindEvents();
  await listen("sr://state", (event) => render(event.payload));
  const state = await invoke("get_state");
  render(state);
}

init();
