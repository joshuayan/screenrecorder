const { invoke } = window.__TAURI__.core;

const canvas = document.getElementById("overlay");
const ctx = canvas.getContext("2d");

let modeLabel = "录制";
let dragStart = null;
let dragMoved = false;
let selection = null; // { x, y, w, h } in CSS pixels

function resize() {
  const dpr = window.devicePixelRatio || 1;
  canvas.width = Math.floor(window.innerWidth * dpr);
  canvas.height = Math.floor(window.innerHeight * dpr);
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  draw();
}

function draw() {
  const W = window.innerWidth;
  const H = window.innerHeight;
  ctx.clearRect(0, 0, W, H);
  ctx.fillStyle = "rgba(0, 0, 0, 0.32)";
  ctx.fillRect(0, 0, W, H);

  if (selection && selection.w > 1 && selection.h > 1) {
    ctx.clearRect(selection.x, selection.y, selection.w, selection.h);
    ctx.strokeStyle = "#e04843";
    ctx.lineWidth = 2;
    ctx.strokeRect(selection.x, selection.y, selection.w, selection.h);

    const label = `${Math.round(selection.w)} × ${Math.round(selection.h)} px`;
    ctx.font = "500 12px ui-monospace, SFMono-Regular, Menlo, monospace";
    const tw = ctx.measureText(label).width;
    const lx = selection.x;
    const ly = selection.y > 28 ? selection.y - 24 : selection.y + selection.h + 6;
    ctx.fillStyle = "rgba(20, 22, 28, 0.82)";
    ctx.fillRect(lx, ly, tw + 12, 20);
    ctx.fillStyle = "#ffffff";
    ctx.fillText(label, lx + 6, ly + 14);
  }

  const hint = `拖拽框选${modeLabel}区域 · 双击或 Enter 确认 · Esc / 右键取消 · Backspace 重选`;
  ctx.font = "500 13px -apple-system, BlinkMacSystemFont, Segoe UI, sans-serif";
  const hw = ctx.measureText(hint).width;
  const hx = (W - hw) / 2;
  const hy = 28;
  ctx.fillStyle = "rgba(20, 22, 28, 0.78)";
  ctx.fillRect(hx - 14, hy - 8, hw + 28, 28);
  ctx.fillStyle = "#ffffff";
  ctx.fillText(hint, hx, hy + 11);
}

async function cancel() {
  await invoke("confirm_region_selection", { region: null });
}

async function confirm() {
  if (!selection || selection.w < 8 || selection.h < 8) return;
  const dpr = window.devicePixelRatio || 1;
  await invoke("confirm_region_selection", {
    region: {
      x: Math.round((window.screenX + selection.x) * dpr),
      y: Math.round((window.screenY + selection.y) * dpr),
      width: Math.round(selection.w * dpr),
      height: Math.round(selection.h * dpr),
    },
  });
}

function insideHit(x, y) {
  if (!selection) return false;
  return (
    x >= selection.x - 10 &&
    x <= selection.x + selection.w + 10 &&
    y >= selection.y - 10 &&
    y <= selection.y + selection.h + 10
  );
}

canvas.addEventListener("mousedown", (e) => {
  if (e.button === 2) {
    cancel();
    return;
  }
  dragStart = { x: e.clientX, y: e.clientY };
  dragMoved = false;
});

canvas.addEventListener("mousemove", (e) => {
  if (!dragStart) return;
  if (!dragMoved && Math.abs(e.clientX - dragStart.x) < 3 && Math.abs(e.clientY - dragStart.y) < 3) {
    return;
  }
  dragMoved = true;
  selection = {
    x: Math.min(dragStart.x, e.clientX),
    y: Math.min(dragStart.y, e.clientY),
    w: Math.abs(e.clientX - dragStart.x),
    h: Math.abs(e.clientY - dragStart.y),
  };
  draw();
});

canvas.addEventListener("mouseup", (e) => {
  if (!dragStart) return;
  if (!dragMoved && !insideHit(e.clientX, e.clientY)) {
    selection = null;
    draw();
  }
  dragStart = null;
});

canvas.addEventListener("dblclick", (e) => {
  if (insideHit(e.clientX, e.clientY)) {
    confirm();
  }
});

canvas.addEventListener("contextmenu", (e) => {
  e.preventDefault();
  cancel();
});

window.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    cancel();
  } else if (e.key === "Enter") {
    confirm();
  } else if (e.key === "Backspace") {
    selection = null;
    draw();
  }
});

window.addEventListener("resize", resize);

(async () => {
  try {
    const mode = await invoke("get_overlay_mode");
    modeLabel = mode === "screenshot" ? "截图" : "录制";
  } catch (_) {}
  resize();
})();
