mod audio_capture;
mod audio_mixer;
mod catalog;
mod config;
mod recorder;
mod screenshot;

use catalog::TargetCatalog;
use config::{load_settings, output_dir, AppSettings, OutputKind};
use recorder::{CaptureTarget, RecorderManager, RecordingSnapshot};
use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tauri::menu::{CheckMenuItemBuilder, MenuBuilder, MenuItemBuilder, PredefinedMenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{
    AppHandle, Emitter, LogicalPosition, LogicalSize, Manager, WebviewUrl, WebviewWindowBuilder,
    WindowEvent,
};
use tauri_plugin_dialog::DialogExt;
use tauri_plugin_global_shortcut::{Code, GlobalShortcutExt, Modifiers, Shortcut, ShortcutState};
use tauri_plugin_opener::OpenerExt;

struct AppState {
    manager: Arc<Mutex<RecorderManager>>,
    overlay_mode: Arc<Mutex<String>>, // "record" or "screenshot"
    toolbar_collapsed: Arc<AtomicBool>,
    programmatic_move: Arc<AtomicBool>,
    move_seq: Arc<AtomicU64>,
    last_expanded_anchor: Arc<Mutex<Option<(f64, f64)>>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RegionPayload {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
}

fn current_snapshot(app: &AppHandle) -> Option<RecordingSnapshot> {
    let state = app.state::<AppState>();
    let mut snapshot = state.manager.lock().ok()?.snapshot();
    snapshot.toolbar_collapsed = state.toolbar_collapsed.load(Ordering::Relaxed);
    Some(snapshot)
}

fn emit_state(app: &AppHandle) {
    if let Some(snapshot) = current_snapshot(app) {
        let _ = app.emit("sr://state", snapshot);
    }
}

fn start_capture_with_target(app: &AppHandle, target: CaptureTarget) -> Result<(), String> {
    let state = app.state::<AppState>();
    let app_for_stop = app.clone();
    let on_auto_stop = Arc::new(move || {
        trigger_stop_async(&app_for_stop);
    });
    let res = {
        let Ok(mut guard) = state.manager.lock() else {
            return Err("状态锁不可用".to_string());
        };
        guard.start(target, on_auto_stop)
    };
    if res.is_ok() {
        apply_window_mode(app);
    }
    emit_state(app);
    res.map(|_| ())
}

fn trigger_stop_async(app: &AppHandle) {
    let state = app.state::<AppState>();
    let handle = {
        let Ok(mut guard) = state.manager.lock() else {
            return;
        };
        guard.begin_stop()
    };
    let Some(stop_handle) = handle else {
        return;
    };
    emit_state(app);

    let app_done = app.clone();
    let manager = Arc::clone(&state.manager);
    std::thread::spawn(move || {
        let event = stop_handle.finish();
        if let Ok(mut guard) = manager.lock() {
            guard.complete_stop(&event);
        }
        if event.error.is_none() {
            if let Some(path) = &event.path {
                let _ = app_done
                    .opener()
                    .reveal_item_in_dir(path.to_string_lossy().as_ref());
            }
        }
        apply_window_mode(&app_done);
        emit_state(&app_done);
    });
}

fn perform_screenshot(app: &AppHandle) -> Result<String, String> {
    let state = app.state::<AppState>();
    let (active_target, frame, shot_dir) = {
        let Ok(guard) = state.manager.lock() else {
            return Err("状态锁不可用".to_string());
        };
        (
            guard.active_target(),
            guard.snapshot_current_frame(),
            guard.resolved_output_dir(OutputKind::Screenshot),
        )
    };

    let path = if let Some(img) = frame {
        screenshot::save_rgba_png(&img, &shot_dir)?
    } else if let Some(target) = active_target {
        match target {
            CaptureTarget::Fullscreen { monitor_id } => {
                screenshot::capture_fullscreen(monitor_id, &shot_dir)?
            }
            CaptureTarget::Region {
                x,
                y,
                width,
                height,
            } => screenshot::capture_region(x, y, width, height, &shot_dir)?,
            CaptureTarget::Window { window_id, .. }
            | CaptureTarget::Application {
                primary_window_id: window_id,
                ..
            } => screenshot::capture_window(window_id, &shot_dir)?,
            CaptureTarget::AudioOnly { .. } => screenshot::capture_fullscreen(None, &shot_dir)?,
        }
    } else {
        screenshot::capture_fullscreen(None, &shot_dir)?
    };

    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| path.display().to_string());
    if let Ok(mut guard) = state.manager.lock() {
        guard.set_last_result(format!("✅ 已保存截图 {file_name}"));
    }
    emit_state(app);
    Ok(file_name)
}

fn open_or_focus_picker(app: &AppHandle) {
    if let Some(win) = app.get_webview_window("picker") {
        let _ = win.show();
        let _ = win.set_focus();
        return;
    }
    if let Ok(win) =
        WebviewWindowBuilder::new(app, "picker", WebviewUrl::App("picker.html".into()))
            .title("选择要录制的应用或窗口")
            .inner_size(560.0, 460.0)
            .min_inner_size(460.0, 360.0)
            .resizable(true)
            .always_on_top(true)
            .center()
            .build()
    {
        let _ = win.set_focus();
    }
}

fn open_overlay(app: &AppHandle, mode: &str) {
    let state = app.state::<AppState>();
    if let Ok(mut g) = state.overlay_mode.lock() {
        *g = mode.to_string();
    }
    if let Some(existing) = app.get_webview_window("overlay") {
        let _ = existing.close();
    }
    let (x, y, w, h) = app
        .primary_monitor()
        .ok()
        .flatten()
        .map(|m| {
            let scale = m.scale_factor();
            let pos = m.position().to_logical::<f64>(scale);
            let size = m.size().to_logical::<f64>(scale);
            (pos.x, pos.y, size.width, size.height)
        })
        .unwrap_or((0.0, 0.0, 1920.0, 1080.0));

    if let Ok(win) =
        WebviewWindowBuilder::new(app, "overlay", WebviewUrl::App("overlay.html".into()))
            .title("框选区域")
            .decorations(false)
            .transparent(true)
            .always_on_top(true)
            .skip_taskbar(true)
            .resizable(false)
            .position(x, y)
            .inner_size(w, h)
            .build()
    {
        let _ = win.set_focus();
    }
}

fn open_or_toggle_prompter(app: &AppHandle, force_show: bool) {
    if let Some(win) = app.get_webview_window("prompter") {
        let visible = win.is_visible().unwrap_or(false);
        if force_show || !visible {
            let _ = win.show();
            let _ = win.set_focus();
        } else {
            let _ = win.hide();
        }
        return;
    }

    let (x, y) = app
        .primary_monitor()
        .ok()
        .flatten()
        .map(|m| {
            let scale = m.scale_factor();
            let pos = m.position().to_logical::<f64>(scale);
            let size = m.size().to_logical::<f64>(scale);
            (pos.x + (size.width - 540.0) / 2.0, pos.y + 36.0)
        })
        .unwrap_or((240.0, 48.0));

    if let Ok(win) =
        WebviewWindowBuilder::new(app, "prompter", WebviewUrl::App("prompter.html".into()))
            .title("提示稿 · ScreenRecorder")
            .inner_size(540.0, 400.0)
            .min_inner_size(400.0, 260.0)
            .resizable(true)
            .always_on_top(true)
            .position(x, y)
            .build()
    {
        let _ = win.set_focus();
    }
}

fn open_or_focus_folder_settings(app: &AppHandle) {
    if let Some(win) = app.get_webview_window("folders") {
        let _ = win.show();
        let _ = win.set_focus();
        return;
    }
    if let Ok(win) =
        WebviewWindowBuilder::new(app, "folders", WebviewUrl::App("folders.html".into()))
            .title("保存文件夹设置")
            .inner_size(540.0, 316.0)
            .resizable(false)
            .always_on_top(true)
            .center()
            .build()
    {
        let _ = win.set_focus();
    }
}

fn apply_window_mode(app: &AppHandle) {
    let Some(win) = app.get_webview_window("main") else {
        return;
    };
    let state = app.state::<AppState>();
    let (settings, is_recording) = {
        let Ok(guard) = state.manager.lock() else {
            return;
        };
        (guard.settings(), guard.is_recording())
    };
    let collapsed = state.toolbar_collapsed.load(Ordering::Relaxed);

    state.programmatic_move.store(true, Ordering::Relaxed);

    if settings.display_mode == "toolbar" {
        let _ = win.set_decorations(false);
        let _ = win.set_always_on_top(true);

        let dock_edge = settings.toolbar_dock_edge.as_str();
        let is_vertical = settings.toolbar_orientation == "vertical";
        let should_collapse = collapsed && dock_edge != "none" && settings.toolbar_auto_hide;
        let (w, h) = if should_collapse {
            if dock_edge == "top" {
                (88.0, 12.0)
            } else {
                (12.0, 88.0)
            }
        } else if is_vertical {
            if is_recording {
                (50.0, 156.0)
            } else {
                (50.0, 300.0)
            }
        } else if is_recording {
            (210.0, 44.0)
        } else {
            (436.0, 46.0)
        };

        let _ = win.set_size(LogicalSize::new(w, h));

        let monitor_opt = win
            .current_monitor()
            .ok()
            .flatten()
            .or_else(|| app.primary_monitor().ok().flatten());
        if let Some(monitor) = monitor_opt {
            let scale = monitor.scale_factor();
            let mpos = monitor.position().to_logical::<f64>(scale);
            let msize = monitor.size().to_logical::<f64>(scale);

            let (cur_mid_x, cur_mid_y) = {
                let saved = state.last_expanded_anchor.lock().ok().and_then(|g| *g);
                if dock_edge != "none" {
                    if let Some(anchor) = saved {
                        anchor
                    } else {
                        match (win.outer_position(), win.outer_size()) {
                            (Ok(pos), Ok(size)) => {
                                let lp = pos.to_logical::<f64>(scale);
                                let ls = size.to_logical::<f64>(scale);
                                (lp.x + ls.width / 2.0, lp.y + ls.height / 2.0)
                            }
                            _ => (mpos.x + msize.width / 2.0, mpos.y + 48.0),
                        }
                    }
                } else {
                    match (win.outer_position(), win.outer_size()) {
                        (Ok(pos), Ok(size)) => {
                            let lp = pos.to_logical::<f64>(scale);
                            let ls = size.to_logical::<f64>(scale);
                            (lp.x + ls.width / 2.0, lp.y + ls.height / 2.0)
                        }
                        _ => (mpos.x + msize.width / 2.0, mpos.y + 48.0),
                    }
                }
            };

            let mut x = cur_mid_x - w / 2.0;
            let mut y = cur_mid_y - h / 2.0;
            match dock_edge {
                "left" => x = mpos.x,
                "right" => x = mpos.x + msize.width - w,
                "top" => y = mpos.y,
                _ => {}
            }
            x = x.clamp(mpos.x, (mpos.x + msize.width - w).max(mpos.x));
            y = y.clamp(mpos.y, (mpos.y + msize.height - h).max(mpos.y));
            if !should_collapse {
                if let Ok(mut g) = state.last_expanded_anchor.lock() {
                    *g = Some((x + w / 2.0, y + h / 2.0));
                }
            }
            let _ = win.set_position(LogicalPosition::new(x, y));
        }
    } else {
        state.toolbar_collapsed.store(false, Ordering::Relaxed);
        let _ = win.set_decorations(true);
        let _ = win.set_always_on_top(true);
        let _ = win.set_size(LogicalSize::new(440.0, 668.0));
        let _ = win.center();
    }

    let flag = Arc::clone(&state.programmatic_move);
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(180));
        flag.store(false, Ordering::Relaxed);
    });
}

fn snap_toolbar_if_near_edge(app: &AppHandle) {
    let Some(win) = app.get_webview_window("main") else {
        return;
    };
    let state = app.state::<AppState>();
    if state.programmatic_move.load(Ordering::Relaxed)
        || state.toolbar_collapsed.load(Ordering::Relaxed)
    {
        return;
    }
    let settings = match state.manager.lock() {
        Ok(g) => g.settings(),
        Err(_) => return,
    };
    if settings.display_mode != "toolbar" {
        return;
    }
    let Ok(Some(monitor)) = win.current_monitor() else {
        return;
    };
    let (Ok(pos), Ok(size)) = (win.outer_position(), win.outer_size()) else {
        return;
    };
    let scale = monitor.scale_factor();
    let mpos = monitor.position().to_logical::<f64>(scale);
    let msize = monitor.size().to_logical::<f64>(scale);
    let lp = pos.to_logical::<f64>(scale);
    let ls = size.to_logical::<f64>(scale);

    if let Ok(mut g) = state.last_expanded_anchor.lock() {
        *g = Some((lp.x + ls.width / 2.0, lp.y + ls.height / 2.0));
    }

    let snap_threshold = 28.0;
    let new_dock = if lp.x <= mpos.x + snap_threshold {
        Some(("left", "vertical"))
    } else if lp.x + ls.width >= mpos.x + msize.width - snap_threshold {
        Some(("right", "vertical"))
    } else if lp.y <= mpos.y + 24.0 {
        Some(("top", "horizontal"))
    } else {
        None
    };

    if let Some((edge, ori)) = new_dock {
        if let Ok(mut g) = state.manager.lock() {
            g.set_toolbar_layout(Some(ori), Some(edge), None);
        }
        apply_window_mode(app);
        emit_state(app);
    } else if settings.toolbar_dock_edge != "none" {
        let far_left = settings.toolbar_dock_edge == "left" && lp.x > mpos.x + 48.0;
        let far_right = settings.toolbar_dock_edge == "right"
            && lp.x + ls.width < mpos.x + msize.width - 48.0;
        let far_top = settings.toolbar_dock_edge == "top" && lp.y > mpos.y + 48.0;
        if far_left || far_right || far_top {
            if let Ok(mut g) = state.manager.lock() {
                g.set_toolbar_layout(None, Some("none"), None);
            }
            emit_state(app);
        }
    }
}

// MARK: - Tauri Commands

#[tauri::command]
fn get_state(app: AppHandle) -> RecordingSnapshot {
    current_snapshot(&app).expect("state snapshot")
}

#[tauri::command]
fn update_settings(app: AppHandle, settings: AppSettings) -> RecordingSnapshot {
    let state = app.state::<AppState>();
    if let Ok(mut guard) = state.manager.lock() {
        guard.update_settings(settings);
    }
    emit_state(&app);
    get_state(app)
}

#[tauri::command]
fn set_volumes(app: AppHandle, mic: f32, system: f32) {
    let state = app.state::<AppState>();
    if let Ok(mut guard) = state.manager.lock() {
        guard.set_volumes(mic, system);
    }
    emit_state(&app);
}

#[tauri::command]
fn set_display_mode(app: AppHandle, mode: String) -> RecordingSnapshot {
    let state = app.state::<AppState>();
    if let Ok(mut guard) = state.manager.lock() {
        guard.set_display_mode(&mode);
    }
    state.toolbar_collapsed.store(false, Ordering::Relaxed);
    apply_window_mode(&app);
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.show();
        let _ = win.set_focus();
    }
    emit_state(&app);
    get_state(app)
}

#[tauri::command]
fn set_toolbar_collapsed(app: AppHandle, collapsed: bool) {
    let state = app.state::<AppState>();
    if let Ok(guard) = state.manager.lock() {
        let s = guard.settings();
        if s.display_mode != "toolbar" {
            return;
        }
        if collapsed && (s.toolbar_dock_edge == "none" || !s.toolbar_auto_hide) {
            return;
        }
    }
    let currently_collapsed = state.toolbar_collapsed.load(Ordering::Relaxed);
    if currently_collapsed == collapsed {
        return;
    }
    if collapsed {
        if let Some(win) = app.get_webview_window("main") {
            if let (Ok(Some(monitor)), Ok(pos), Ok(size)) =
                (win.current_monitor(), win.outer_position(), win.outer_size())
            {
                let scale = monitor.scale_factor();
                let lp = pos.to_logical::<f64>(scale);
                let ls = size.to_logical::<f64>(scale);
                if let Ok(mut g) = state.last_expanded_anchor.lock() {
                    *g = Some((lp.x + ls.width / 2.0, lp.y + ls.height / 2.0));
                }
            }
        }
    }
    state.toolbar_collapsed.store(collapsed, Ordering::Relaxed);
    apply_window_mode(&app);
    emit_state(&app);
}

#[tauri::command]
fn set_toolbar_layout(
    app: AppHandle,
    orientation: Option<String>,
    dock_edge: Option<String>,
    auto_hide: Option<bool>,
) -> RecordingSnapshot {
    let state = app.state::<AppState>();
    state.toolbar_collapsed.store(false, Ordering::Relaxed);
    if let Ok(mut guard) = state.manager.lock() {
        guard.set_toolbar_layout(
            orientation.as_deref(),
            dock_edge.as_deref(),
            auto_hide,
        );
    }
    apply_window_mode(&app);
    emit_state(&app);
    get_state(app)
}

#[tauri::command]
fn popup_record_menu(app: AppHandle) -> Result<(), String> {
    let Some(win) = app.get_webview_window("main") else {
        return Ok(());
    };
    let menu = MenuBuilder::new(&app)
        .item(
            &MenuItemBuilder::with_id("full", "全屏录制 (Ctrl/Cmd+Shift+R)")
                .build(&app)
                .map_err(|e| e.to_string())?,
        )
        .item(
            &MenuItemBuilder::with_id("region", "区域录制… (Ctrl/Cmd+Shift+A)")
                .build(&app)
                .map_err(|e| e.to_string())?,
        )
        .item(
            &MenuItemBuilder::with_id("app", "应用录制… (Ctrl/Cmd+Shift+W)")
                .build(&app)
                .map_err(|e| e.to_string())?,
        )
        .build()
        .map_err(|e| e.to_string())?;
    let _ = win.popup_menu(&menu);
    Ok(())
}

#[tauri::command]
fn popup_toolbar_settings_menu(app: AppHandle) -> Result<(), String> {
    let Some(win) = app.get_webview_window("main") else {
        return Ok(());
    };
    let snap = current_snapshot(&app).ok_or_else(|| "状态不可用".to_string())?;
    let s = snap.settings;
    let busy = snap.is_recording || snap.is_stopping;

    let mic_item = CheckMenuItemBuilder::with_id("tb_mic", "麦克风录音 (Ctrl/Cmd+Shift+M)")
        .checked(s.mic_wanted)
        .enabled(!busy && snap.mic_available)
        .build(&app)
        .map_err(|e| e.to_string())?;
    let sys_item = CheckMenuItemBuilder::with_id("tb_sys", "系统声音")
        .checked(s.system_audio_wanted)
        .enabled(!busy && snap.system_audio_supported)
        .build(&app)
        .map_err(|e| e.to_string())?;
    let cur_item = CheckMenuItemBuilder::with_id("tb_cursor", "鼠标轨迹")
        .checked(s.show_cursor)
        .enabled(!busy)
        .build(&app)
        .map_err(|e| e.to_string())?;
    let ori_item = CheckMenuItemBuilder::with_id("tb_toggle_ori", "竖排显示工具栏")
        .checked(s.toolbar_orientation == "vertical")
        .build(&app)
        .map_err(|e| e.to_string())?;
    let ah_item = CheckMenuItemBuilder::with_id("tb_toggle_autohide", "靠边自动缩小")
        .checked(s.toolbar_auto_hide)
        .build(&app)
        .map_err(|e| e.to_string())?;
    let dock_left = CheckMenuItemBuilder::with_id("tb_dock_left", "停靠左侧（竖排）")
        .checked(s.toolbar_dock_edge == "left")
        .build(&app)
        .map_err(|e| e.to_string())?;
    let dock_right = CheckMenuItemBuilder::with_id("tb_dock_right", "停靠右侧（竖排）")
        .checked(s.toolbar_dock_edge == "right")
        .build(&app)
        .map_err(|e| e.to_string())?;
    let dock_top = CheckMenuItemBuilder::with_id("tb_dock_top", "停靠顶部（横排）")
        .checked(s.toolbar_dock_edge == "top")
        .build(&app)
        .map_err(|e| e.to_string())?;
    let dock_none = CheckMenuItemBuilder::with_id("tb_dock_none", "取消停靠")
        .checked(s.toolbar_dock_edge == "none")
        .build(&app)
        .map_err(|e| e.to_string())?;

    let menu = MenuBuilder::new(&app)
        .item(&mic_item)
        .item(&sys_item)
        .item(&cur_item)
        .item(&PredefinedMenuItem::separator(&app).map_err(|e| e.to_string())?)
        .item(&ori_item)
        .item(&ah_item)
        .item(&dock_left)
        .item(&dock_right)
        .item(&dock_top)
        .item(&dock_none)
        .item(&PredefinedMenuItem::separator(&app).map_err(|e| e.to_string())?)
        .item(
            &MenuItemBuilder::with_id("folder_settings", "保存文件夹设置…")
                .build(&app)
                .map_err(|e| e.to_string())?,
        )
        .item(
            &MenuItemBuilder::with_id("minimize", "最小化到托盘")
                .build(&app)
                .map_err(|e| e.to_string())?,
        )
        .item(
            &MenuItemBuilder::with_id("quit", "退出录屏工具")
                .build(&app)
                .map_err(|e| e.to_string())?,
        )
        .build()
        .map_err(|e| e.to_string())?;
    let _ = win.popup_menu(&menu);
    Ok(())
}

#[tauri::command]
fn minimize_to_tray(app: AppHandle) {
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.hide();
    }
}

#[tauri::command]
fn show_main_window(app: AppHandle) {
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.show();
        let _ = win.set_focus();
    }
}

#[tauri::command]
fn quit_app(app: AppHandle) {
    let state = app.state::<AppState>();
    let stop_handle = state
        .manager
        .lock()
        .ok()
        .and_then(|mut g| g.begin_stop());
    if let Some(handle) = stop_handle {
        std::thread::spawn(move || {
            let _ = handle.finish();
            app.exit(0);
        });
    } else {
        app.exit(0);
    }
}

fn parse_output_kind(kind: &str) -> OutputKind {
    match kind {
        "screenshot" => OutputKind::Screenshot,
        "audio" => OutputKind::Audio,
        _ => OutputKind::Video,
    }
}

#[tauri::command]
fn open_output_folder(app: AppHandle) -> Result<(), String> {
    let state = app.state::<AppState>();
    let dir = state
        .manager
        .lock()
        .map(|g| g.resolved_output_dir(OutputKind::Video))
        .unwrap_or_else(|_| output_dir());
    app.opener()
        .open_path(dir.to_string_lossy().as_ref(), None::<&str>)
        .map_err(|e| format!("打开目录失败：{e}"))
}

#[tauri::command]
fn open_folder_settings(app: AppHandle) {
    open_or_focus_folder_settings(&app);
}

#[tauri::command]
fn open_output_folder_kind(app: AppHandle, kind: String) -> Result<(), String> {
    let state = app.state::<AppState>();
    let parsed = parse_output_kind(&kind);
    let dir = state
        .manager
        .lock()
        .map(|g| g.resolved_output_dir(parsed))
        .unwrap_or_else(|_| output_dir());
    app.opener()
        .open_path(dir.to_string_lossy().as_ref(), None::<&str>)
        .map_err(|e| format!("打开目录失败：{e}"))
}

#[tauri::command]
fn set_output_dirs(
    app: AppHandle,
    screenshot_dir: String,
    video_dir: String,
    audio_dir: String,
) -> RecordingSnapshot {
    let state = app.state::<AppState>();
    let snapshot = {
        let mut guard = state.manager.lock().expect("state lock");
        guard.set_output_dirs(screenshot_dir, video_dir, audio_dir);
        guard.snapshot()
    };
    emit_state(&app);
    snapshot
}

#[tauri::command]
async fn pick_output_folder(
    app: AppHandle,
    kind: String,
) -> Result<Option<RecordingSnapshot>, String> {
    let parsed = parse_output_kind(&kind);
    let current_dir = {
        let state = app.state::<AppState>();
        state
            .manager
            .lock()
            .map(|g| g.resolved_output_dir(parsed))
            .unwrap_or_else(|_| output_dir())
    };
    let title = match parsed {
        OutputKind::Screenshot => "选择截图保存文件夹",
        OutputKind::Video => "选择视频保存文件夹",
        OutputKind::Audio => "选择音频保存文件夹",
    };

    let picked = app
        .dialog()
        .file()
        .set_title(title)
        .set_directory(current_dir)
        .blocking_pick_folder();

    let Some(file_path) = picked else {
        return Ok(None);
    };
    let path = file_path
        .into_path()
        .map_err(|e| format!("无法解析所选目录：{e}"))?;
    let path_str = path.to_string_lossy().to_string();

    let snapshot = {
        let state = app.state::<AppState>();
        let mut guard = state.manager.lock().expect("state lock");
        let cur = guard.settings();
        let (shot, vid, aud) = match parsed {
            OutputKind::Screenshot => (path_str, cur.video_dir, cur.audio_dir),
            OutputKind::Video => (cur.screenshot_dir, path_str, cur.audio_dir),
            OutputKind::Audio => (cur.screenshot_dir, cur.video_dir, path_str),
        };
        guard.set_output_dirs(shot, vid, aud);
        guard.snapshot()
    };
    emit_state(&app);
    Ok(Some(snapshot))
}

#[tauri::command]
fn list_targets() -> Result<TargetCatalog, String> {
    catalog::list_targets()
}

#[tauri::command]
fn open_app_picker(app: AppHandle) {
    open_or_focus_picker(&app);
}

#[tauri::command]
fn open_region_overlay(app: AppHandle, mode: String) {
    open_overlay(&app, &mode);
}

#[tauri::command]
fn get_overlay_mode(app: AppHandle) -> String {
    let state = app.state::<AppState>();
    state
        .overlay_mode
        .lock()
        .map(|g| g.clone())
        .unwrap_or_else(|_| "record".to_string())
}

#[tauri::command]
fn confirm_region_selection(app: AppHandle, region: Option<RegionPayload>) -> Result<(), String> {
    if let Some(win) = app.get_webview_window("overlay") {
        let _ = win.close();
    }
    let Some(r) = region else {
        return Ok(());
    };
    if r.width < 8 || r.height < 8 {
        return Ok(());
    }
    let mode = {
        let state = app.state::<AppState>();
        state
            .overlay_mode
            .lock()
            .map(|g| g.clone())
            .unwrap_or_else(|_| "record".to_string())
    };
    // Brief delay so the translucent overlay is fully dismissed before capture
    let app_clone = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(220));
        if mode == "screenshot" {
            let shot_dir = {
                let state = app_clone.state::<AppState>();
                state
                    .manager
                    .lock()
                    .map(|g| g.resolved_output_dir(OutputKind::Screenshot))
                    .unwrap_or_else(|_| output_dir())
            };
            match screenshot::capture_region(r.x, r.y, r.width, r.height, &shot_dir) {
                Ok(path) => {
                    let name = path
                        .file_name()
                        .map(|n| n.to_string_lossy().to_string())
                        .unwrap_or_default();
                    let state = app_clone.state::<AppState>();
                    if let Ok(mut g) = state.manager.lock() {
                        g.set_last_result(format!("✅ 已保存截图 {name}"));
                    };
                }
                Err(err) => {
                    let state = app_clone.state::<AppState>();
                    if let Ok(mut g) = state.manager.lock() {
                        g.set_last_result(format!("❌ {err}"));
                    };
                }
            }
            emit_state(&app_clone);
        } else {
            let _ = start_capture_with_target(
                &app_clone,
                CaptureTarget::Region {
                    x: r.x,
                    y: r.y,
                    width: r.width,
                    height: r.height,
                },
            );
        }
    });
    Ok(())
}

#[tauri::command]
fn start_fullscreen(app: AppHandle) -> Result<(), String> {
    start_capture_with_target(&app, CaptureTarget::Fullscreen { monitor_id: None })
}

#[tauri::command]
fn start_window(
    app: AppHandle,
    window_id: u32,
    app_name: String,
    title: String,
) -> Result<(), String> {
    if let Some(picker) = app.get_webview_window("picker") {
        let _ = picker.close();
    }
    start_capture_with_target(
        &app,
        CaptureTarget::Window {
            window_id,
            app_name,
            title,
        },
    )
}

#[tauri::command]
fn start_application(
    app: AppHandle,
    pid: u32,
    primary_window_id: u32,
    app_name: String,
) -> Result<(), String> {
    if let Some(picker) = app.get_webview_window("picker") {
        let _ = picker.close();
    }
    start_capture_with_target(
        &app,
        CaptureTarget::Application {
            pid,
            primary_window_id,
            app_name,
        },
    )
}

#[tauri::command]
fn start_audio_only(app: AppHandle) -> Result<(), String> {
    let (device_name, has_prompter) = {
        let state = app.state::<AppState>();
        let guard = state.manager.lock().expect("state lock");
        let snap = guard.snapshot();
        let dev = if snap.settings.mic_wanted && snap.mic_available {
            snap.mic_name
        } else {
            String::new()
        };
        let has_text = !snap.settings.prompter_text.trim().is_empty();
        (dev, has_text)
    };
    let res = start_capture_with_target(&app, CaptureTarget::AudioOnly { device_name });
    if res.is_ok() && has_prompter {
        open_or_toggle_prompter(&app, true);
    }
    res
}

#[tauri::command]
fn set_mic_device(app: AppHandle, device: String) -> RecordingSnapshot {
    let state = app.state::<AppState>();
    let snapshot = {
        let mut guard = state.manager.lock().expect("state lock");
        guard.set_mic_device(device);
        guard.snapshot()
    };
    emit_state(&app);
    snapshot
}

#[tauri::command]
fn refresh_audio_devices(app: AppHandle) -> RecordingSnapshot {
    emit_state(&app);
    get_state(app)
}

#[tauri::command]
fn toggle_prompter(app: AppHandle) {
    open_or_toggle_prompter(&app, false);
}

#[tauri::command]
fn show_prompter(app: AppHandle) {
    open_or_toggle_prompter(&app, true);
}

#[tauri::command]
fn update_prompter(
    app: AppHandle,
    text: String,
    font_size: u32,
    scroll_speed: u32,
    opacity: f32,
    auto_scroll: bool,
) -> RecordingSnapshot {
    let state = app.state::<AppState>();
    let snapshot = {
        let mut guard = state.manager.lock().expect("state lock");
        guard.update_prompter(text, font_size, scroll_speed, opacity, auto_scroll);
        guard.snapshot()
    };
    emit_state(&app);
    snapshot
}

#[tauri::command]
fn stop_recording(app: AppHandle) {
    trigger_stop_async(&app);
}

#[tauri::command]
fn take_screenshot(app: AppHandle) -> Result<String, String> {
    perform_screenshot(&app)
}

#[tauri::command]
fn toggle_mic(app: AppHandle) -> bool {
    let state = app.state::<AppState>();
    let val = state
        .manager
        .lock()
        .map(|mut g| g.toggle_mic())
        .unwrap_or(true);
    emit_state(&app);
    val
}

#[tauri::command]
fn toggle_system_audio(app: AppHandle) -> bool {
    let state = app.state::<AppState>();
    let val = state
        .manager
        .lock()
        .map(|mut g| g.toggle_system_audio())
        .unwrap_or(true);
    emit_state(&app);
    val
}

#[tauri::command]
fn toggle_cursor(app: AppHandle) -> bool {
    let state = app.state::<AppState>();
    let val = state
        .manager
        .lock()
        .map(|mut g| g.toggle_cursor())
        .unwrap_or(true);
    emit_state(&app);
    val
}

fn handle_menu_action(app: &AppHandle, id: &str) {
    match id {
        "full" => {
            let is_rec = app
                .state::<AppState>()
                .manager
                .lock()
                .map(|g| g.is_recording())
                .unwrap_or(false);
            if is_rec {
                trigger_stop_async(app);
            } else {
                let _ = start_capture_with_target(
                    app,
                    CaptureTarget::Fullscreen { monitor_id: None },
                );
            }
        }
        "region" => open_overlay(app, "record"),
        "app" => open_or_focus_picker(app),
        "audio" => {
            let is_rec = app
                .state::<AppState>()
                .manager
                .lock()
                .map(|g| g.is_recording())
                .unwrap_or(false);
            if is_rec {
                trigger_stop_async(app);
            } else {
                let _ = start_audio_only(app.clone());
            }
        }
        "prompter" => open_or_toggle_prompter(app, false),
        "stop" => trigger_stop_async(app),
        "shot" => {
            let _ = perform_screenshot(app);
        }
        "shot_region" => open_overlay(app, "screenshot"),
        "tb_mic" => {
            let _ = toggle_mic(app.clone());
        }
        "tb_sys" => {
            let _ = toggle_system_audio(app.clone());
        }
        "tb_cursor" => {
            let _ = toggle_cursor(app.clone());
        }
        "tb_toggle_ori" => {
            let state = app.state::<AppState>();
            let next_ori = state
                .manager
                .lock()
                .map(|g| {
                    if g.settings().toolbar_orientation == "vertical" {
                        "horizontal"
                    } else {
                        "vertical"
                    }
                })
                .unwrap_or("horizontal");
            state.toolbar_collapsed.store(false, Ordering::Relaxed);
            if let Ok(mut g) = state.manager.lock() {
                g.set_toolbar_layout(Some(next_ori), None, None);
            }
            apply_window_mode(app);
            emit_state(app);
        }
        "tb_toggle_autohide" => {
            let state = app.state::<AppState>();
            let next_ah = state
                .manager
                .lock()
                .map(|g| !g.settings().toolbar_auto_hide)
                .unwrap_or(true);
            if !next_ah {
                state.toolbar_collapsed.store(false, Ordering::Relaxed);
            }
            if let Ok(mut g) = state.manager.lock() {
                g.set_toolbar_layout(None, None, Some(next_ah));
            }
            apply_window_mode(app);
            emit_state(app);
        }
        "tb_dock_left" => {
            let _ = set_toolbar_layout(
                app.clone(),
                Some("vertical".to_string()),
                Some("left".to_string()),
                None,
            );
        }
        "tb_dock_right" => {
            let _ = set_toolbar_layout(
                app.clone(),
                Some("vertical".to_string()),
                Some("right".to_string()),
                None,
            );
        }
        "tb_dock_top" => {
            let _ = set_toolbar_layout(
                app.clone(),
                Some("horizontal".to_string()),
                Some("top".to_string()),
                None,
            );
        }
        "tb_dock_none" => {
            let _ = set_toolbar_layout(app.clone(), None, Some("none".to_string()), None);
        }
        "toggle_mode" => {
            let state = app.state::<AppState>();
            let next = state
                .manager
                .lock()
                .map(|g| {
                    if g.settings().display_mode == "toolbar" {
                        "panel"
                    } else {
                        "toolbar"
                    }
                })
                .unwrap_or("panel");
            let _ = set_display_mode(app.clone(), next.to_string());
        }
        "show" => {
            if let Some(win) = app.get_webview_window("main") {
                let _ = win.show();
                let _ = win.set_focus();
            }
        }
        "minimize" => minimize_to_tray(app.clone()),
        "folder_settings" => open_or_focus_folder_settings(app),
        "folder_shot" => {
            let _ = open_output_folder_kind(app.clone(), "screenshot".to_string());
        }
        "folder_video" => {
            let _ = open_output_folder_kind(app.clone(), "video".to_string());
        }
        "folder_audio" => {
            let _ = open_output_folder_kind(app.clone(), "audio".to_string());
        }
        "quit" => quit_app(app.clone()),
        _ => {}
    }
}

fn setup_tray(app: &AppHandle) -> tauri::Result<()> {
    let start_full = MenuItemBuilder::with_id("full", "全屏录制 (Ctrl/Cmd+Shift+R)").build(app)?;
    let start_region = MenuItemBuilder::with_id("region", "区域录制… (Ctrl/Cmd+Shift+A)").build(app)?;
    let start_app = MenuItemBuilder::with_id("app", "应用录制… (Ctrl/Cmd+Shift+W)").build(app)?;
    let start_audio = MenuItemBuilder::with_id("audio", "只录音 (Ctrl/Cmd+Shift+U)").build(app)?;
    let stop = MenuItemBuilder::with_id("stop", "停止录制").build(app)?;
    let shot = MenuItemBuilder::with_id("shot", "截图 (Ctrl/Cmd+Shift+S)").build(app)?;
    let shot_region = MenuItemBuilder::with_id("shot_region", "区域截图… (Ctrl/Cmd+Shift+X)").build(app)?;
    let prompter = MenuItemBuilder::with_id("prompter", "提示稿 (Ctrl/Cmd+Shift+P)").build(app)?;
    let toggle_mode = MenuItemBuilder::with_id("toggle_mode", "切换完整面板 / 精简工具栏").build(app)?;
    let show = MenuItemBuilder::with_id("show", "显示主界面").build(app)?;
    let folder_settings = MenuItemBuilder::with_id("folder_settings", "保存文件夹设置…").build(app)?;
    let folder_shot = MenuItemBuilder::with_id("folder_shot", "打开截图文件夹").build(app)?;
    let folder_video = MenuItemBuilder::with_id("folder_video", "打开视频文件夹").build(app)?;
    let folder_audio = MenuItemBuilder::with_id("folder_audio", "打开音频文件夹").build(app)?;
    let quit = MenuItemBuilder::with_id("quit", "退出录屏工具").build(app)?;

    let menu = MenuBuilder::new(app)
        .item(&start_full)
        .item(&start_region)
        .item(&start_app)
        .item(&start_audio)
        .item(&stop)
        .item(&PredefinedMenuItem::separator(app)?)
        .item(&shot)
        .item(&shot_region)
        .item(&PredefinedMenuItem::separator(app)?)
        .item(&show)
        .item(&prompter)
        .item(&toggle_mode)
        .item(&folder_settings)
        .item(&folder_shot)
        .item(&folder_video)
        .item(&folder_audio)
        .item(&PredefinedMenuItem::separator(app)?)
        .item(&quit)
        .build()?;

    let icon = tauri::image::Image::from_bytes(include_bytes!("../icons/tray.png"))?;
    TrayIconBuilder::with_id("sr-tray")
        .icon(icon)
        .tooltip("ScreenRecorder 录屏工具")
        .menu(&menu)
        .on_menu_event(|app, event| handle_menu_action(app, event.id.as_ref()))
        .build(app)?;
    Ok(())
}

fn setup_shortcuts(app: &AppHandle) {
    #[cfg(target_os = "macos")]
    let mods = Modifiers::SUPER | Modifiers::SHIFT;
    #[cfg(not(target_os = "macos"))]
    let mods = Modifiers::CONTROL | Modifiers::SHIFT;

    let shortcuts = [
        (Shortcut::new(Some(mods), Code::KeyR), "full"),
        (Shortcut::new(Some(mods), Code::KeyA), "region"),
        (Shortcut::new(Some(mods), Code::KeyW), "app"),
        (Shortcut::new(Some(mods), Code::KeyU), "audio"),
        (Shortcut::new(Some(mods), Code::KeyP), "prompter"),
        (Shortcut::new(Some(mods), Code::KeyS), "shot"),
        (Shortcut::new(Some(mods), Code::KeyX), "shot_region"),
        (Shortcut::new(Some(mods), Code::KeyM), "mic"),
    ];

    for (shortcut, action) in shortcuts {
        let _ = app
            .global_shortcut()
            .on_shortcut(shortcut, move |app, _shortcut, event| {
                if event.state() != ShortcutState::Pressed {
                    return;
                }
                let is_rec = app
                    .state::<AppState>()
                    .manager
                    .lock()
                    .map(|g| g.is_recording())
                    .unwrap_or(false);
                match action {
                    "full" => {
                        if is_rec {
                            trigger_stop_async(app);
                        } else {
                            let _ = start_capture_with_target(
                                app,
                                CaptureTarget::Fullscreen { monitor_id: None },
                            );
                        }
                    }
                    "region" => {
                        if is_rec {
                            trigger_stop_async(app);
                        } else {
                            open_overlay(app, "record");
                        }
                    }
                    "app" => {
                        if is_rec {
                            trigger_stop_async(app);
                        } else {
                            open_or_focus_picker(app);
                        }
                    }
                    "audio" => {
                        if is_rec {
                            trigger_stop_async(app);
                        } else {
                            let _ = start_audio_only(app.clone());
                        }
                    }
                    "prompter" => {
                        open_or_toggle_prompter(app, false);
                    }
                    "shot" => {
                        let _ = perform_screenshot(app);
                    }
                    "shot_region" => {
                        if !is_rec {
                            open_overlay(app, "screenshot");
                        }
                    }
                    "mic" => {
                        let _ = toggle_mic(app.clone());
                    }
                    _ => {}
                }
            });
    }
}

pub fn run() {
    let settings = load_settings();
    let state = AppState {
        manager: Arc::new(Mutex::new(RecorderManager::new(settings))),
        overlay_mode: Arc::new(Mutex::new("record".to_string())),
        toolbar_collapsed: Arc::new(AtomicBool::new(false)),
        programmatic_move: Arc::new(AtomicBool::new(false)),
        move_seq: Arc::new(AtomicU64::new(0)),
        last_expanded_anchor: Arc::new(Mutex::new(None)),
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .on_menu_event(|app, event| handle_menu_action(app, event.id.as_ref()))
        .manage(state)
        .invoke_handler(tauri::generate_handler![
            get_state,
            update_settings,
            set_volumes,
            set_display_mode,
            set_toolbar_collapsed,
            set_toolbar_layout,
            popup_record_menu,
            popup_toolbar_settings_menu,
            minimize_to_tray,
            show_main_window,
            quit_app,
            open_output_folder,
            open_folder_settings,
            open_output_folder_kind,
            set_output_dirs,
            pick_output_folder,
            list_targets,
            open_app_picker,
            open_region_overlay,
            get_overlay_mode,
            confirm_region_selection,
            start_fullscreen,
            start_window,
            start_application,
            start_audio_only,
            set_mic_device,
            refresh_audio_devices,
            toggle_prompter,
            show_prompter,
            update_prompter,
            stop_recording,
            take_screenshot,
            toggle_mic,
            toggle_system_audio,
            toggle_cursor
        ])
        .setup(move |app| {
            apply_window_mode(app.handle());
            let _ = setup_tray(app.handle());
            setup_shortcuts(app.handle());
            Ok(())
        })
        .on_window_event(|window, event| {
            if window.label() == "main" {
                match event {
                    WindowEvent::CloseRequested { api, .. } => {
                        api.prevent_close();
                        let _ = window.hide();
                    }
                    WindowEvent::Moved(_) => {
                        let app = window.app_handle().clone();
                        let state = app.state::<AppState>();
                        if state.programmatic_move.load(Ordering::Relaxed)
                            || state.toolbar_collapsed.load(Ordering::Relaxed)
                        {
                            return;
                        }
                        let seq = state.move_seq.fetch_add(1, Ordering::Relaxed) + 1;
                        let move_seq = Arc::clone(&state.move_seq);
                        std::thread::spawn(move || {
                            std::thread::sleep(std::time::Duration::from_millis(320));
                            if move_seq.load(Ordering::Relaxed) == seq {
                                snap_toolbar_if_near_edge(&app);
                            }
                        });
                    }
                    _ => {}
                }
            }
        })
        .run(tauri::generate_context!())
        .expect("error while running ScreenRecorder desktop app");
}
