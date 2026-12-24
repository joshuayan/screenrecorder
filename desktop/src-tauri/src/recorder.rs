use crate::audio_capture::{probe_audio, AudioCaptureSession, AudioInputDevice};
use crate::audio_mixer::{AudioMixer, MixerGains, CHANNEL_COUNT, SAMPLE_RATE};
use crate::config::{
    compute_even_dimensions, default_output_dir, resolve_output_dir, sanitized_file_prefix,
    unique_output_path_for, AppSettings, OutputKind,
};
use image::imageops::FilterType;
use image::{Rgba, RgbaImage};
use serde::Serialize;
use std::io::Write;
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use xcap::{Monitor, Window};

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone)]
pub enum CaptureTarget {
    Fullscreen {
        monitor_id: Option<u32>,
    },
    Region {
        x: i32,
        y: i32,
        width: u32,
        height: u32,
    },
    Window {
        window_id: u32,
        app_name: String,
        title: String,
    },
    Application {
        #[allow(dead_code)]
        pid: u32,
        primary_window_id: u32,
        app_name: String,
    },
    AudioOnly {
        device_name: String,
    },
}

impl CaptureTarget {
    pub fn display_label(&self) -> String {
        match self {
            CaptureTarget::Fullscreen { .. } => "全屏".to_string(),
            CaptureTarget::Region { width, height, .. } => format!("区域 {width}×{height}"),
            CaptureTarget::Window {
                app_name, title, ..
            } => {
                if title.is_empty() {
                    app_name.clone()
                } else {
                    format!("{app_name} — {title}")
                }
            }
            CaptureTarget::Application { app_name, .. } => format!("{app_name}（主窗口）"),
            CaptureTarget::AudioOnly { device_name } => {
                if device_name.is_empty() {
                    "仅录音（系统声音）".to_string()
                } else {
                    format!("仅录音（{device_name}）")
                }
            }
        }
    }

    pub fn short_label(&self) -> String {
        match self {
            CaptureTarget::Fullscreen { .. } => "全屏".to_string(),
            CaptureTarget::Region { .. } => "区域".to_string(),
            CaptureTarget::Window { app_name, .. } => app_name.clone(),
            CaptureTarget::Application { app_name, .. } => app_name.clone(),
            CaptureTarget::AudioOnly { .. } => "录音".to_string(),
        }
    }

    pub fn file_prefix(&self) -> String {
        match self {
            CaptureTarget::Fullscreen { .. } | CaptureTarget::Region { .. } => "Screen".to_string(),
            CaptureTarget::Window { app_name, .. }
            | CaptureTarget::Application { app_name, .. } => sanitized_file_prefix(app_name),
            CaptureTarget::AudioOnly { .. } => "Audio".to_string(),
        }
    }

    pub fn window_id(&self) -> Option<u32> {
        match self {
            CaptureTarget::Window { window_id, .. } => Some(*window_id),
            CaptureTarget::Application {
                primary_window_id, ..
            } => Some(*primary_window_id),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct RecordingSnapshot {
    pub is_recording: bool,
    pub is_stopping: bool,
    pub started_at_ms: Option<u64>,
    pub target_label: String,
    pub target_short: String,
    pub audio_summary: String,
    pub last_result: String,
    pub ffmpeg_available: bool,
    pub ffmpeg_hint: String,
    pub mic_available: bool,
    pub mic_name: String,
    pub system_audio_supported: bool,
    pub input_devices: Vec<AudioInputDevice>,
    pub default_output_dir: String,
    pub resolved_screenshot_dir: String,
    pub resolved_video_dir: String,
    pub resolved_audio_dir: String,
    pub toolbar_collapsed: bool,
    pub settings: AppSettings,
}

#[derive(Debug, Clone)]
pub struct FinishEvent {
    pub path: Option<PathBuf>,
    pub error: Option<String>,
    pub audio_summary: String,
    pub note: Option<String>,
}

struct ActiveSession {
    target: CaptureTarget,
    output_path: PathBuf,
    started_at_ms: u64,
    stop_flag: Arc<AtomicBool>,
    gains: MixerGains,
    audio_summary: String,
    uses_grab_stdin_quit: bool,
    last_frame: Arc<Mutex<Option<RgbaImage>>>,
    stop_note: Arc<Mutex<Option<String>>>,
    ffmpeg_child: Arc<Mutex<Option<Child>>>,
    video_thread: Option<JoinHandle<()>>,
    audio_thread: Option<JoinHandle<()>>,
}

pub struct RecorderManager {
    settings: AppSettings,
    active: Option<ActiveSession>,
    is_stopping: bool,
    last_result: String,
    ffmpeg_path: Option<PathBuf>,
}

impl RecorderManager {
    pub fn new(settings: AppSettings) -> Self {
        let ffmpeg_path = find_ffmpeg();
        let last_result = if ffmpeg_path.is_some() {
            "就绪".to_string()
        } else {
            ffmpeg_install_hint()
        };
        Self {
            settings: settings.normalized(),
            active: None,
            is_stopping: false,
            last_result,
            ffmpeg_path,
        }
    }

    pub fn settings(&self) -> AppSettings {
        self.settings.clone()
    }

    pub fn is_recording(&self) -> bool {
        self.active.is_some()
    }

    pub fn active_target(&self) -> Option<CaptureTarget> {
        self.active.as_ref().map(|a| a.target.clone())
    }

    pub fn set_last_result(&mut self, msg: impl Into<String>) {
        self.last_result = msg.into();
    }

    pub fn update_settings(&mut self, next: AppSettings) -> AppSettings {
        let normalized = next.normalized();
        if let Some(active) = &self.active {
            // Gains always update live mid-recording
            active.gains.set_mic(normalized.mic_volume);
            active.gains.set_system(normalized.system_audio_volume);
            self.settings.mic_volume = normalized.mic_volume;
            self.settings.system_audio_volume = normalized.system_audio_volume;
            self.settings.display_mode = normalized.display_mode;
        } else {
            self.settings = normalized;
        }
        crate::config::save_settings(&self.settings);
        self.settings.clone()
    }

    pub fn set_volumes(&mut self, mic: f32, system: f32) {
        let mic = mic.clamp(0.0, 1.0);
        let system = system.clamp(0.0, 1.0);
        self.settings.mic_volume = mic;
        self.settings.system_audio_volume = system;
        if let Some(active) = &self.active {
            active.gains.set_mic(mic);
            active.gains.set_system(system);
        }
        crate::config::save_settings(&self.settings);
    }

    pub fn toggle_mic(&mut self) -> bool {
        if self.active.is_none() && !self.is_stopping {
            self.settings.mic_wanted = !self.settings.mic_wanted;
            crate::config::save_settings(&self.settings);
        }
        self.settings.mic_wanted
    }

    pub fn toggle_system_audio(&mut self) -> bool {
        if self.active.is_none() && !self.is_stopping {
            self.settings.system_audio_wanted = !self.settings.system_audio_wanted;
            crate::config::save_settings(&self.settings);
        }
        self.settings.system_audio_wanted
    }

    pub fn toggle_cursor(&mut self) -> bool {
        if self.active.is_none() && !self.is_stopping {
            self.settings.show_cursor = !self.settings.show_cursor;
            crate::config::save_settings(&self.settings);
        }
        self.settings.show_cursor
    }

    pub fn set_display_mode(&mut self, mode: &str) -> String {
        self.settings.display_mode = if mode == "toolbar" {
            "toolbar".to_string()
        } else {
            "panel".to_string()
        };
        crate::config::save_settings(&self.settings);
        self.settings.display_mode.clone()
    }

    pub fn set_mic_device(&mut self, device: String) -> String {
        if self.active.is_none() && !self.is_stopping {
            self.settings.mic_device = device.trim().to_string();
            crate::config::save_settings(&self.settings);
        }
        self.settings.mic_device.clone()
    }

    pub fn update_prompter(
        &mut self,
        text: String,
        font_size: u32,
        scroll_speed: u32,
        opacity: f32,
        auto_scroll: bool,
    ) {
        self.settings.prompter_text = text;
        self.settings.prompter_font_size = font_size.clamp(14, 40);
        self.settings.prompter_scroll_speed = scroll_speed.clamp(10, 120);
        self.settings.prompter_opacity = opacity.clamp(0.45, 1.0);
        self.settings.prompter_auto_scroll = auto_scroll;
        crate::config::save_settings(&self.settings);
    }

    pub fn set_output_dirs(&mut self, screenshot_dir: String, video_dir: String, audio_dir: String) {
        self.settings.screenshot_dir = screenshot_dir.trim().to_string();
        self.settings.video_dir = video_dir.trim().to_string();
        self.settings.audio_dir = audio_dir.trim().to_string();
        crate::config::save_settings(&self.settings);
    }

    pub fn resolved_output_dir(&self, kind: OutputKind) -> PathBuf {
        resolve_output_dir(&self.settings, kind)
    }

    pub fn set_toolbar_layout(
        &mut self,
        orientation: Option<&str>,
        dock_edge: Option<&str>,
        auto_hide: Option<bool>,
    ) {
        if let Some(ori) = orientation {
            self.settings.toolbar_orientation = if ori == "vertical" {
                "vertical".to_string()
            } else {
                "horizontal".to_string()
            };
        }
        if let Some(edge) = dock_edge {
            self.settings.toolbar_dock_edge = match edge {
                "left" | "right" | "top" => edge.to_string(),
                _ => "none".to_string(),
            };
        }
        if let Some(ah) = auto_hide {
            self.settings.toolbar_auto_hide = ah;
        }
        crate::config::save_settings(&self.settings);
    }

    pub fn snapshot(&self) -> RecordingSnapshot {
        let audio = probe_audio(&self.settings.mic_device);
        let ffmpeg_available = self.ffmpeg_path.is_some();
        let audio_summary = match &self.active {
            Some(a) => a.audio_summary.clone(),
            None => self.settings.planned_audio_summary(audio.mic_available),
        };
        RecordingSnapshot {
            is_recording: self.active.is_some(),
            is_stopping: self.is_stopping,
            started_at_ms: self.active.as_ref().map(|a| a.started_at_ms),
            target_label: self
                .active
                .as_ref()
                .map(|a| a.target.display_label())
                .unwrap_or_default(),
            target_short: self
                .active
                .as_ref()
                .map(|a| a.target.short_label())
                .unwrap_or_default(),
            audio_summary,
            last_result: self.last_result.clone(),
            ffmpeg_available,
            ffmpeg_hint: if ffmpeg_available {
                String::new()
            } else {
                ffmpeg_install_hint()
            },
            mic_available: audio.mic_available,
            mic_name: audio.mic_name,
            system_audio_supported: audio.system_audio_supported,
            input_devices: audio.input_devices,
            default_output_dir: default_output_dir().to_string_lossy().to_string(),
            resolved_screenshot_dir: resolve_output_dir(&self.settings, OutputKind::Screenshot)
                .to_string_lossy()
                .to_string(),
            resolved_video_dir: resolve_output_dir(&self.settings, OutputKind::Video)
                .to_string_lossy()
                .to_string(),
            resolved_audio_dir: resolve_output_dir(&self.settings, OutputKind::Audio)
                .to_string_lossy()
                .to_string(),
            toolbar_collapsed: false,
            settings: self.settings.clone(),
        }
    }

    pub fn snapshot_current_frame(&self) -> Option<RgbaImage> {
        let active = self.active.as_ref()?;
        active.last_frame.lock().ok().and_then(|g| g.clone())
    }

    pub fn start(
        &mut self,
        target: CaptureTarget,
        on_auto_stop: Arc<dyn Fn() + Send + Sync + 'static>,
    ) -> Result<String, String> {
        if self.active.is_some() || self.is_stopping {
            return Err("已在录制中或正在保存".to_string());
        }
        let ffmpeg = self
            .ffmpeg_path
            .clone()
            .or_else(find_ffmpeg)
            .ok_or_else(ffmpeg_install_hint)?;
        self.ffmpeg_path = Some(ffmpeg.clone());

        let audio_probe = probe_audio(&self.settings.mic_device);
        let is_audio_only = matches!(target, CaptureTarget::AudioOnly { .. });
        let want_mic = self.settings.mic_wanted && audio_probe.mic_available;
        let want_sys = self.settings.system_audio_wanted && audio_probe.system_audio_supported;
        let use_audio = want_mic || want_sys;
        if is_audio_only && !use_audio {
            let msg = if !self.settings.mic_wanted && !self.settings.system_audio_wanted {
                "请先开启「麦克风」或「系统声音」开关后再开始录音".to_string()
            } else {
                "未检测到可用录音设备，请连接麦克风或开启系统声音".to_string()
            };
            self.last_result = format!("❌ {msg}");
            return Err(msg);
        }
        let audio_summary = match (want_mic, want_sys) {
            (true, true) => "混音（麦克风+系统声）".to_string(),
            (true, false) => "仅麦克风".to_string(),
            (false, true) => "仅系统声".to_string(),
            (false, false) => "仅画面".to_string(),
        };

        let output_path = unique_output_path_for(
            &self.settings,
            if is_audio_only {
                OutputKind::Audio
            } else {
                OutputKind::Video
            },
            &target.file_prefix(),
            if is_audio_only { "m4a" } else { "mp4" },
        );
        let gains = MixerGains::new(self.settings.mic_volume, self.settings.system_audio_volume);
        let stop_flag = Arc::new(AtomicBool::new(false));
        let last_frame = Arc::new(Mutex::new(None));
        let stop_note = Arc::new(Mutex::new(None));
        let ffmpeg_child = Arc::new(Mutex::new(None));

        // Optional local TCP listener carrying mixed 48kHz stereo f32le PCM into FFmpeg
        let (audio_port, audio_thread) = if use_audio {
            let listener = TcpListener::bind("127.0.0.1:0")
                .map_err(|e| format!("无法创建本地音频通道：{e}"))?;
            listener
                .set_nonblocking(true)
                .map_err(|e| format!("配置音频通道失败：{e}"))?;
            let port = listener
                .local_addr()
                .map_err(|e| format!("读取音频通道端口失败：{e}"))?
                .port();
            let stop_audio = Arc::clone(&stop_flag);
            let gains_audio = gains.clone();
            let mic_device_for_audio = if self.settings.mic_device.is_empty() {
                None
            } else {
                Some(self.settings.mic_device.clone())
            };
            let handle = std::thread::spawn(move || {
                run_audio_pump(
                    listener,
                    gains_audio,
                    stop_audio,
                    want_mic,
                    want_sys,
                    mic_device_for_audio,
                );
            });
            (Some(port), Some(handle))
        } else {
            (None, None)
        };

        let start_result = if is_audio_only {
            start_audio_only_pipeline(
                &ffmpeg,
                &output_path,
                audio_port.expect("audio port exists for audio-only"),
                Arc::clone(&ffmpeg_child),
            )
        } else {
            start_video_pipeline(
                &ffmpeg,
                &target,
                &output_path,
                self.settings.show_cursor,
                audio_port,
                Arc::clone(&stop_flag),
                Arc::clone(&last_frame),
                Arc::clone(&stop_note),
                Arc::clone(&ffmpeg_child),
                on_auto_stop,
            )
        };

        let (uses_grab_stdin_quit, video_thread) = match start_result {
            Ok(pair) => pair,
            Err(err) => {
                stop_flag.store(true, Ordering::Relaxed);
                if let Some(h) = audio_thread {
                    let _ = h.join();
                }
                let _ = std::fs::remove_file(&output_path);
                self.last_result = format!("❌ {err}");
                return Err(err);
            }
        };

        let started_at_ms = now_ms();
        self.last_result = format!("● 录制中：{}（{audio_summary}）", target.display_label());
        self.active = Some(ActiveSession {
            target,
            output_path,
            started_at_ms,
            stop_flag,
            gains,
            audio_summary: audio_summary.clone(),
            uses_grab_stdin_quit,
            last_frame,
            stop_note,
            ffmpeg_child,
            video_thread,
            audio_thread,
        });
        Ok(audio_summary)
    }

    /// Take ownership of the active session so callers can finish encoding off the main lock.
    pub fn begin_stop(&mut self) -> Option<StopHandle> {
        let session = self.active.take()?;
        self.is_stopping = true;
        self.last_result = if matches!(session.target, CaptureTarget::AudioOnly { .. }) {
            "⏳ 正在保存录音…".to_string()
        } else {
            "⏳ 正在保存录像…".to_string()
        };
        session.stop_flag.store(true, Ordering::Relaxed);
        Some(StopHandle { session })
    }

    pub fn complete_stop(&mut self, event: &FinishEvent) {
        self.is_stopping = false;
        if let Some(err) = &event.error {
            self.last_result = format!("❌ 保存失败：{err}");
        } else if let Some(path) = &event.path {
            let name = path
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_default();
            let extra = event
                .note
                .as_ref()
                .map(|n| format!("，{n}"))
                .unwrap_or_default();
            self.last_result = format!("✅ 已保存 {name}（{}）{extra}", event.audio_summary);
        }
    }
}

pub struct StopHandle {
    session: ActiveSession,
}

impl StopHandle {
    pub fn finish(mut self) -> FinishEvent {
        // For native screen grabbers (gdigrab / x11grab), send 'q\n' to close stdin cleanly
        if self.session.uses_grab_stdin_quit {
            if let Ok(mut guard) = self.session.ffmpeg_child.lock() {
                if let Some(child) = guard.as_mut() {
                    if let Some(mut stdin) = child.stdin.take() {
                        let _ = stdin.write_all(b"q\n");
                        let _ = stdin.flush();
                    }
                }
            }
        }

        if let Some(vt) = self.session.video_thread.take() {
            let _ = vt.join();
        }
        if let Some(at) = self.session.audio_thread.take() {
            let _ = at.join();
        }

        // Wait for ffmpeg to finalize MP4 moov atom
        let mut exit_ok = false;
        let mut wait_err = None;
        if let Ok(mut guard) = self.session.ffmpeg_child.lock() {
            if let Some(mut child) = guard.take() {
                let deadline = Instant::now() + Duration::from_secs(8);
                loop {
                    match child.try_wait() {
                        Ok(Some(status)) => {
                            exit_ok = status.success();
                            if !exit_ok {
                                wait_err = Some(format!("FFmpeg 退出码：{status}"));
                            }
                            break;
                        }
                        Ok(None) if Instant::now() < deadline => {
                            std::thread::sleep(Duration::from_millis(50));
                        }
                        _ => {
                            let _ = child.kill();
                            let _ = child.wait();
                            wait_err = Some("FFmpeg 收尾超时".to_string());
                            break;
                        }
                    }
                }
            }
        }

        let note = self.session.stop_note.lock().ok().and_then(|g| g.clone());
        let exists = self.session.output_path.exists()
            && std::fs::metadata(&self.session.output_path)
                .map(|m| m.len() > 1024)
                .unwrap_or(false);

        if exists && (exit_ok || wait_err.is_none()) {
            FinishEvent {
                path: Some(self.session.output_path),
                error: None,
                audio_summary: self.session.audio_summary,
                note,
            }
        } else {
            let err = wait_err.unwrap_or_else(|| "未生成有效录像文件".to_string());
            FinishEvent {
                path: None,
                error: Some(err),
                audio_summary: self.session.audio_summary,
                note,
            }
        }
    }
}

fn start_audio_only_pipeline(
    ffmpeg: &PathBuf,
    output_path: &PathBuf,
    audio_port: u16,
    ffmpeg_child: Arc<Mutex<Option<Child>>>,
) -> Result<(bool, Option<JoinHandle<()>>), String> {
    let mut cmd = build_ffmpeg_base(ffmpeg);
    cmd.args([
        "-f",
        "f32le",
        "-ar",
        &SAMPLE_RATE.to_string(),
        "-ac",
        &CHANNEL_COUNT.to_string(),
        "-i",
        &format!("tcp://127.0.0.1:{audio_port}"),
        "-vn",
        "-c:a",
        "aac",
        "-b:a",
        "192k",
        "-movflags",
        "+faststart",
    ]);
    cmd.arg(output_path);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());

    let child = cmd
        .spawn()
        .map_err(|e| format!("启动 FFmpeg 录音失败：{e}"))?;
    if let Ok(mut guard) = ffmpeg_child.lock() {
        *guard = Some(child);
    }
    Ok((false, None))
}

fn start_video_pipeline(
    ffmpeg: &PathBuf,
    target: &CaptureTarget,
    output_path: &PathBuf,
    show_cursor: bool,
    audio_port: Option<u16>,
    stop_flag: Arc<AtomicBool>,
    last_frame: Arc<Mutex<Option<RgbaImage>>>,
    stop_note: Arc<Mutex<Option<String>>>,
    ffmpeg_child: Arc<Mutex<Option<Child>>>,
    on_auto_stop: Arc<dyn Fn() + Send + Sync + 'static>,
) -> Result<(bool, Option<JoinHandle<()>>), String> {
    // Prefer native gdigrab / x11grab for Fullscreen/Region when available (zero-copy cursor support!)
    if let Some((x, y, w, h, use_native)) = resolve_native_grab_region(target) {
        if use_native {
            let (out_w, out_h) = compute_even_dimensions(w, h, 4096);
            let mut cmd = build_ffmpeg_base(ffmpeg);
            append_native_grab_args(&mut cmd, x, y, out_w, out_h, show_cursor);
            append_audio_and_output_args(&mut cmd, audio_port, output_path);
            cmd.stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            let child = cmd
                .spawn()
                .map_err(|e| format!("启动 FFmpeg 失败：{e}"))?;
            if let Ok(mut guard) = ffmpeg_child.lock() {
                *guard = Some(child);
            }
            return Ok((true, None));
        }
    }

    // Raw RGBA pipe mode (used for Window / Application capture, Wayland, and macOS fallback)
    let (out_w, out_h) = resolve_pipe_dimensions(target)?;
    let mut cmd = build_ffmpeg_base(ffmpeg);
    cmd.args([
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgba",
        "-s",
        &format!("{out_w}x{out_h}"),
        "-r",
        "30",
        "-i",
        "pipe:0",
    ]);
    append_audio_and_output_args(&mut cmd, audio_port, output_path);
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null());

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("启动 FFmpeg 失败：{e}"))?;
    let mut stdin = child
        .stdin
        .take()
        .ok_or_else(|| "无法打开 FFmpeg 视频输入管道".to_string())?;
    if let Ok(mut guard) = ffmpeg_child.lock() {
        *guard = Some(child);
    }

    let target_clone = target.clone();
    let handle = std::thread::spawn(move || {
        let frame_interval = Duration::from_secs_f64(1.0 / 30.0);
        let mut next_tick = Instant::now();
        let mut miss_count: u32 = 0;
        let mut cached_raw: Vec<u8> = vec![0u8; (out_w * out_h * 4) as usize];

        while !stop_flag.load(Ordering::Relaxed) {
            let captured = capture_target_frame(&target_clone);
            if let Some(img) = captured {
                miss_count = 0;
                let fitted = fit_rgba_letterbox(&img, out_w, out_h);
                cached_raw.copy_from_slice(fitted.as_raw());
                if let Ok(mut g) = last_frame.lock() {
                    *g = Some(fitted);
                }
            } else {
                miss_count += 1;
                if target_clone.window_id().is_some() && miss_count >= 15 {
                    if let Ok(mut note) = stop_note.lock() {
                        *note = Some("目标窗口已关闭，已自动保存".to_string());
                    }
                    stop_flag.store(true, Ordering::Relaxed);
                    on_auto_stop();
                    break;
                }
            }

            if stdin.write_all(&cached_raw).is_err() {
                break;
            }
            next_tick += frame_interval;
            let now = Instant::now();
            if next_tick > now {
                std::thread::sleep(next_tick - now);
            } else {
                next_tick = now;
            }
        }
        let _ = stdin.flush();
        drop(stdin);
    });

    Ok((false, Some(handle)))
}

fn resolve_native_grab_region(target: &CaptureTarget) -> Option<(i32, i32, u32, u32, bool)> {
    #[cfg(target_os = "windows")]
    {
        match target {
            CaptureTarget::Fullscreen { monitor_id } => {
                let monitors = Monitor::all().ok()?;
                let m = monitor_id
                    .and_then(|id| monitors.iter().find(|m| m.id().ok() == Some(id)))
                    .or_else(|| monitors.iter().find(|m| m.is_primary().unwrap_or(false)))
                    .or_else(|| monitors.first())?;
                Some((
                    m.x().unwrap_or(0),
                    m.y().unwrap_or(0),
                    m.width().unwrap_or(1920),
                    m.height().unwrap_or(1080),
                    true,
                ))
            }
            CaptureTarget::Region {
                x,
                y,
                width,
                height,
            } => Some((*x, *y, *width, *height, true)),
            _ => None,
        }
    }

    #[cfg(target_os = "linux")]
    {
        let is_wayland = std::env::var("XDG_SESSION_TYPE")
            .map(|v| v.eq_ignore_ascii_case("wayland"))
            .unwrap_or(false)
            || std::env::var_os("WAYLAND_DISPLAY").is_some();
        if is_wayland || std::env::var_os("DISPLAY").is_none() {
            return None;
        }
        match target {
            CaptureTarget::Fullscreen { monitor_id } => {
                let monitors = Monitor::all().ok()?;
                let m = monitor_id
                    .and_then(|id| monitors.iter().find(|m| m.id().ok() == Some(id)))
                    .or_else(|| monitors.iter().find(|m| m.is_primary().unwrap_or(false)))
                    .or_else(|| monitors.first())?;
                Some((
                    m.x().unwrap_or(0),
                    m.y().unwrap_or(0),
                    m.width().unwrap_or(1920),
                    m.height().unwrap_or(1080),
                    true,
                ))
            }
            CaptureTarget::Region {
                x,
                y,
                width,
                height,
            } => Some((*x, *y, *width, *height, true)),
            _ => None,
        }
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = target;
        None
    }
}

fn append_native_grab_args(
    cmd: &mut Command,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    show_cursor: bool,
) {
    let draw_mouse = if show_cursor { "1" } else { "0" };
    #[cfg(target_os = "windows")]
    {
        cmd.args([
            "-f",
            "gdigrab",
            "-framerate",
            "30",
            "-draw_mouse",
            draw_mouse,
            "-offset_x",
            &x.to_string(),
            "-offset_y",
            &y.to_string(),
            "-video_size",
            &format!("{width}x{height}"),
            "-i",
            "desktop",
        ]);
    }
    #[cfg(target_os = "linux")]
    {
        let display = std::env::var("DISPLAY").unwrap_or_else(|_| ":0.0".to_string());
        cmd.args([
            "-f",
            "x11grab",
            "-framerate",
            "30",
            "-draw_mouse",
            draw_mouse,
            "-video_size",
            &format!("{width}x{height}"),
            "-i",
            &format!("{display}+{x},{y}"),
        ]);
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = (cmd, x, y, width, height, draw_mouse);
    }
}

fn resolve_pipe_dimensions(target: &CaptureTarget) -> Result<(u32, u32), String> {
    let (w, h) = match target {
        CaptureTarget::Fullscreen { monitor_id } => {
            let monitors = Monitor::all().map_err(|e| format!("枚举显示器失败：{e}"))?;
            let m = monitor_id
                .and_then(|id| monitors.iter().find(|m| m.id().ok() == Some(id)))
                .or_else(|| monitors.iter().find(|m| m.is_primary().unwrap_or(false)))
                .or_else(|| monitors.first())
                .ok_or_else(|| "未找到可用显示器".to_string())?;
            (m.width().unwrap_or(1920), m.height().unwrap_or(1080))
        }
        CaptureTarget::Region { width, height, .. } => (*width, *height),
        CaptureTarget::Window { window_id, .. }
        | CaptureTarget::Application {
            primary_window_id: window_id,
            ..
        } => {
            let windows = Window::all().map_err(|e| format!("枚举窗口失败：{e}"))?;
            let win = windows
                .into_iter()
                .find(|w| w.id().ok() == Some(*window_id))
                .ok_or_else(|| "目标窗口已关闭或不可访问".to_string())?;
            (win.width().unwrap_or(1280), win.height().unwrap_or(720))
        }
        CaptureTarget::AudioOnly { .. } => return Err("纯音频模式无需视频尺寸".to_string()),
    };
    Ok(compute_even_dimensions(w, h, 4096))
}

fn capture_target_frame(target: &CaptureTarget) -> Option<RgbaImage> {
    match target {
        CaptureTarget::Fullscreen { monitor_id } => {
            let monitors = Monitor::all().ok()?;
            let m = monitor_id
                .and_then(|id| monitors.iter().find(|m| m.id().ok() == Some(id)))
                .or_else(|| monitors.iter().find(|m| m.is_primary().unwrap_or(false)))
                .or_else(|| monitors.first())?;
            m.capture_image().ok()
        }
        CaptureTarget::Region {
            x,
            y,
            width,
            height,
        } => {
            let mid_x = x + (*width as i32) / 2;
            let mid_y = y + (*height as i32) / 2;
            let m = Monitor::from_point(mid_x, mid_y)
                .ok()
                .or_else(|| Monitor::all().ok()?.into_iter().next())?;
            let rel_x = (x - m.x().unwrap_or(0)).max(0) as u32;
            let rel_y = (y - m.y().unwrap_or(0)).max(0) as u32;
            m.capture_region(rel_x, rel_y, *width, *height).ok()
        }
        CaptureTarget::Window { window_id, .. }
        | CaptureTarget::Application {
            primary_window_id: window_id,
            ..
        } => {
            let windows = Window::all().ok()?;
            let win = windows.into_iter().find(|w| w.id().ok() == Some(*window_id))?;
            win.capture_image().ok()
        }
        CaptureTarget::AudioOnly { .. } => None,
    }
}

fn fit_rgba_letterbox(src: &RgbaImage, out_w: u32, out_h: u32) -> RgbaImage {
    if src.width() == out_w && src.height() == out_h {
        return src.clone();
    }
    let mut canvas = RgbaImage::from_pixel(out_w, out_h, Rgba([20, 20, 23, 255]));
    let scale = ((out_w as f64) / (src.width().max(1) as f64))
        .min((out_h as f64) / (src.height().max(1) as f64));
    let new_w = ((src.width() as f64) * scale).round().max(1.0) as u32;
    let new_h = ((src.height() as f64) * scale).round().max(1.0) as u32;
    let resized = image::imageops::resize(src, new_w, new_h, FilterType::Triangle);
    let offset_x = ((out_w.saturating_sub(new_w)) / 2) as i64;
    let offset_y = ((out_h.saturating_sub(new_h)) / 2) as i64;
    image::imageops::overlay(&mut canvas, &resized, offset_x, offset_y);
    canvas
}

fn build_ffmpeg_base(ffmpeg: &PathBuf) -> Command {
    let mut cmd = Command::new(ffmpeg);
    cmd.args(["-y", "-loglevel", "error"]);
    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);
    cmd
}

fn append_audio_and_output_args(cmd: &mut Command, audio_port: Option<u16>, output_path: &PathBuf) {
    if let Some(port) = audio_port {
        cmd.args([
            "-f",
            "f32le",
            "-ar",
            &SAMPLE_RATE.to_string(),
            "-ac",
            &CHANNEL_COUNT.to_string(),
            "-i",
            &format!("tcp://127.0.0.1:{port}"),
        ]);
    }
    cmd.args([
        "-c:v",
        "libx264",
        "-preset",
        "veryfast",
        "-crf",
        "22",
        "-pix_fmt",
        "yuv420p",
    ]);
    if audio_port.is_some() {
        cmd.args(["-c:a", "aac", "-b:a", "192k", "-shortest"]);
    }
    cmd.args(["-movflags", "+faststart"]);
    cmd.arg(output_path);
}

fn run_audio_pump(
    listener: TcpListener,
    gains: MixerGains,
    stop_flag: Arc<AtomicBool>,
    want_mic: bool,
    want_sys: bool,
    mic_device: Option<String>,
) {
    // Wait up to 5s for FFmpeg to connect to the local PCM stream
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut stream = loop {
        match listener.accept() {
            Ok((sock, _)) => break sock,
            Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if stop_flag.load(Ordering::Relaxed) || Instant::now() >= deadline {
                    return;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(_) => return,
        }
    };
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));

    let start_time = Instant::now();
    let mixer = Arc::new(Mutex::new(AudioMixer::new(gains)));
    let capture = AudioCaptureSession::start(
        Arc::clone(&mixer),
        start_time,
        want_mic,
        want_sys,
        mic_device.as_deref(),
    );

    let mut byte_buf = Vec::<u8>::with_capacity(8192);
    while !stop_flag.load(Ordering::Relaxed) {
        std::thread::sleep(Duration::from_millis(20));
        let ready = mixer
            .lock()
            .ok()
            .map(|mut m| m.drain_ready(start_time.elapsed().as_secs_f64()))
            .unwrap_or_default();
        if ready.is_empty() {
            continue;
        }
        byte_buf.clear();
        byte_buf.reserve(ready.len() * 4);
        for s in ready {
            byte_buf.extend_from_slice(&s.to_le_bytes());
        }
        if stream.write_all(&byte_buf).is_err() {
            break;
        }
    }

    capture.stop();
    let remaining = mixer
        .lock()
        .ok()
        .map(|mut m| m.flush_remaining())
        .unwrap_or_default();
    if !remaining.is_empty() {
        byte_buf.clear();
        for s in remaining {
            byte_buf.extend_from_slice(&s.to_le_bytes());
        }
        let _ = stream.write_all(&byte_buf);
    }
    let _ = stream.flush();
}

pub fn find_ffmpeg() -> Option<PathBuf> {
    let exe_name = if cfg!(target_os = "windows") {
        "ffmpeg.exe"
    } else {
        "ffmpeg"
    };
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let candidate = dir.join(exe_name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    for fallback in [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg",
    ] {
        let p = PathBuf::from(fallback);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

fn ffmpeg_install_hint() -> String {
    if cfg!(target_os = "windows") {
        "未检测到 FFmpeg：请运行 `winget install Gyan.FFmpeg` 后重启应用".to_string()
    } else {
        "未检测到 FFmpeg：请运行 `sudo apt install ffmpeg`（或对应包管理器）后重启应用".to_string()
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio_mixer::AudioSource;
    use std::f32::consts::PI;

    #[test]
    fn ffmpeg_pipe_and_tcp_mixed_audio_end_to_end() {
        let Some(ffmpeg) = find_ffmpeg() else {
            eprintln!("skipping ffmpeg integration test: ffmpeg not found");
            return;
        };

        let out_path = std::env::temp_dir().join("sr_desktop_integration_test.mp4");
        let _ = std::fs::remove_file(&out_path);

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind audio tcp");
        let port = listener.local_addr().unwrap().port();

        let audio_thread = std::thread::spawn(move || {
            let (mut sock, _) = listener.accept().expect("accept ffmpeg audio");
            let gains = MixerGains::new(1.0, 1.0);
            let mut mixer = AudioMixer::new(gains);
            let mic_stereo: Vec<f32> = (0..48_000)
                .flat_map(|i| {
                    let s = (2.0 * PI * 440.0 * (i as f32) / 48_000.0).sin() * 0.35;
                    [s, s]
                })
                .collect();
            let sys_stereo: Vec<f32> = (0..48_000)
                .flat_map(|i| {
                    let s = (2.0 * PI * 880.0 * (i as f32) / 48_000.0).sin() * 0.35;
                    [s, s]
                })
                .collect();
            mixer.push_samples(AudioSource::Mic, 0.0, &mic_stereo);
            mixer.push_samples(AudioSource::System, 0.0, &sys_stereo);
            let mixed = mixer.flush_remaining();
            let mut bytes = Vec::with_capacity(mixed.len() * 4);
            for s in mixed {
                bytes.extend_from_slice(&s.to_le_bytes());
            }
            let _ = sock.write_all(&bytes);
            let _ = sock.flush();
        });

        let mut cmd = build_ffmpeg_base(&ffmpeg);
        cmd.args([
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgba",
            "-s",
            "320x240",
            "-r",
            "30",
            "-i",
            "pipe:0",
        ]);
        append_audio_and_output_args(&mut cmd, Some(port), &out_path);
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());

        let mut child = cmd.spawn().expect("spawn ffmpeg");
        let mut stdin = child.stdin.take().unwrap();
        let frame = RgbaImage::from_pixel(320, 240, Rgba([32, 220, 72, 255]));
        for _ in 0..30 {
            stdin.write_all(frame.as_raw()).expect("write video frame");
        }
        drop(stdin);

        let _ = audio_thread.join();
        let output = child.wait_with_output().expect("wait ffmpeg");
        assert!(
            output.status.success(),
            "ffmpeg failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let meta = std::fs::metadata(&out_path).expect("output mp4 exists");
        assert!(meta.len() > 4096, "mp4 too small: {}", meta.len());
        let _ = std::fs::remove_file(&out_path);
    }

    #[test]
    fn ffmpeg_audio_only_m4a_end_to_end() {
        let Some(ffmpeg) = find_ffmpeg() else {
            eprintln!("skipping ffmpeg audio-only integration test: ffmpeg not found");
            return;
        };

        let out_path = std::env::temp_dir().join("sr_desktop_audio_only_test.m4a");
        let _ = std::fs::remove_file(&out_path);

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind audio tcp");
        let port = listener.local_addr().unwrap().port();

        let audio_thread = std::thread::spawn(move || {
            let (mut sock, _) = listener.accept().expect("accept ffmpeg audio");
            let gains = MixerGains::new(1.0, 0.85);
            let mut mixer = AudioMixer::new(gains);
            let mic_stereo: Vec<f32> = (0..48_000)
                .flat_map(|i| {
                    let s = (2.0 * PI * 440.0 * (i as f32) / 48_000.0).sin() * 0.4;
                    [s, s]
                })
                .collect();
            mixer.push_samples(AudioSource::Mic, 0.0, &mic_stereo);
            let mixed = mixer.flush_remaining();
            let mut bytes = Vec::with_capacity(mixed.len() * 4);
            for s in mixed {
                bytes.extend_from_slice(&s.to_le_bytes());
            }
            let _ = sock.write_all(&bytes);
            let _ = sock.flush();
        });

        let mut cmd = build_ffmpeg_base(&ffmpeg);
        cmd.args([
            "-f",
            "f32le",
            "-ar",
            &SAMPLE_RATE.to_string(),
            "-ac",
            &CHANNEL_COUNT.to_string(),
            "-i",
            &format!("tcp://127.0.0.1:{port}"),
            "-vn",
            "-c:a",
            "aac",
            "-b:a",
            "192k",
            "-movflags",
            "+faststart",
        ]);
        cmd.arg(&out_path);
        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());

        let child = cmd.spawn().expect("spawn ffmpeg audio-only");
        let _ = audio_thread.join();
        let output = child.wait_with_output().expect("wait ffmpeg audio-only");
        assert!(
            output.status.success(),
            "ffmpeg audio-only failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let meta = std::fs::metadata(&out_path).expect("output m4a exists");
        assert!(meta.len() > 4096, "m4a too small: {}", meta.len());
        let _ = std::fs::remove_file(&out_path);
    }
}
