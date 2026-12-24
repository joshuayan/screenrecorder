use chrono::Local;
use directories::{ProjectDirs, UserDirs};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputKind {
    Screenshot,
    Video,
    Audio,
}

/// Persisted user settings shared across UI, tray, and recorder engine.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct AppSettings {
    /// "panel" (full panel) or "toolbar" (single-row floating bar)
    pub display_mode: String,
    pub mic_wanted: bool,
    pub system_audio_wanted: bool,
    pub mic_volume: f32,
    pub system_audio_volume: f32,
    pub show_cursor: bool,
    pub mic_device: String,
    pub prompter_text: String,
    pub prompter_font_size: u32,
    pub prompter_scroll_speed: u32,
    pub prompter_opacity: f32,
    pub prompter_auto_scroll: bool,
    pub screenshot_dir: String,
    pub video_dir: String,
    pub audio_dir: String,
    pub toolbar_orientation: String,
    pub toolbar_dock_edge: String,
    pub toolbar_auto_hide: bool,
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            display_mode: "panel".to_string(),
            mic_wanted: true,
            system_audio_wanted: true,
            mic_volume: 1.0,
            system_audio_volume: 0.85,
            show_cursor: true,
            mic_device: String::new(),
            prompter_text: String::new(),
            prompter_font_size: 22,
            prompter_scroll_speed: 36,
            prompter_opacity: 0.94,
            prompter_auto_scroll: true,
            screenshot_dir: String::new(),
            video_dir: String::new(),
            audio_dir: String::new(),
            toolbar_orientation: "horizontal".to_string(),
            toolbar_dock_edge: "none".to_string(),
            toolbar_auto_hide: true,
        }
    }
}

impl AppSettings {
    pub fn normalized(&self) -> Self {
        let toolbar_orientation = if self.toolbar_orientation == "vertical" {
            "vertical".to_string()
        } else {
            "horizontal".to_string()
        };
        let toolbar_dock_edge = match self.toolbar_dock_edge.as_str() {
            "left" | "right" | "top" => self.toolbar_dock_edge.clone(),
            _ => "none".to_string(),
        };
        Self {
            display_mode: if self.display_mode == "toolbar" {
                "toolbar".to_string()
            } else {
                "panel".to_string()
            },
            mic_wanted: self.mic_wanted,
            system_audio_wanted: self.system_audio_wanted,
            mic_volume: self.mic_volume.clamp(0.0, 1.0),
            system_audio_volume: self.system_audio_volume.clamp(0.0, 1.0),
            show_cursor: self.show_cursor,
            mic_device: self.mic_device.trim().to_string(),
            prompter_text: self.prompter_text.clone(),
            prompter_font_size: self.prompter_font_size.clamp(14, 40),
            prompter_scroll_speed: self.prompter_scroll_speed.clamp(10, 120),
            prompter_opacity: self.prompter_opacity.clamp(0.45, 1.0),
            prompter_auto_scroll: self.prompter_auto_scroll,
            screenshot_dir: self.screenshot_dir.trim().to_string(),
            video_dir: self.video_dir.trim().to_string(),
            audio_dir: self.audio_dir.trim().to_string(),
            toolbar_orientation,
            toolbar_dock_edge,
            toolbar_auto_hide: self.toolbar_auto_hide,
        }
    }

    pub fn planned_audio_summary(&self, mic_available: bool) -> String {
        let use_mic = self.mic_wanted && mic_available;
        let use_sys = self.system_audio_wanted;
        match (use_mic, use_sys) {
            (true, true) => "混音（麦克风+系统声）".to_string(),
            (true, false) => "仅麦克风".to_string(),
            (false, true) => "仅系统声".to_string(),
            (false, false) => "仅画面".to_string(),
        }
    }
}

pub fn settings_path() -> Option<PathBuf> {
    ProjectDirs::from("com", "joshua", "ScreenRecorder")
        .map(|dirs| dirs.config_dir().join("settings.json"))
}

pub fn load_settings() -> AppSettings {
    let Some(path) = settings_path() else {
        return AppSettings::default();
    };
    let Ok(raw) = fs::read_to_string(&path) else {
        return AppSettings::default();
    };
    serde_json::from_str::<AppSettings>(&raw)
        .map(|s| s.normalized())
        .unwrap_or_default()
}

pub fn save_settings(settings: &AppSettings) {
    let Some(path) = settings_path() else {
        return;
    };
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(json) = serde_json::to_string_pretty(&settings.normalized()) {
        let _ = fs::write(path, json);
    }
}

/// Default output folder: `<Videos>/ScreenRecorder` (fallback `~/Videos/ScreenRecorder`).
pub fn default_output_dir() -> PathBuf {
    let base = UserDirs::new()
        .and_then(|u| u.video_dir().map(|p| p.to_path_buf()))
        .or_else(|| UserDirs::new().map(|u| u.home_dir().join("Videos")))
        .unwrap_or_else(std::env::temp_dir);
    let dir = base.join("ScreenRecorder");
    let _ = fs::create_dir_all(&dir);
    dir
}

pub fn output_dir() -> PathBuf {
    default_output_dir()
}

fn expand_tilde_path(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if trimmed == "~" {
        if let Some(u) = UserDirs::new() {
            return u.home_dir().to_path_buf();
        }
    } else if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Some(u) = UserDirs::new() {
            return u.home_dir().join(rest);
        }
    }
    PathBuf::from(trimmed)
}

/// Resolve effective output directory for a media kind; falls back to `default_output_dir()` if unset or unusable.
pub fn resolve_output_dir(settings: &AppSettings, kind: OutputKind) -> PathBuf {
    let raw = match kind {
        OutputKind::Screenshot => settings.screenshot_dir.trim(),
        OutputKind::Video => settings.video_dir.trim(),
        OutputKind::Audio => settings.audio_dir.trim(),
    };
    if !raw.is_empty() {
        let candidate = expand_tilde_path(raw);
        if fs::create_dir_all(&candidate).is_ok() && candidate.is_dir() {
            return candidate;
        }
    }
    default_output_dir()
}

pub fn timestamp() -> String {
    Local::now().format("%Y-%m-%d_%H-%M-%S").to_string()
}

pub fn sanitized_file_prefix(app_name: &str) -> String {
    let cleaned: String = app_name
        .chars()
        .filter(|c| {
            !c.is_control()
                && !c.is_whitespace()
                && !matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|')
        })
        .take(24)
        .collect();
    if cleaned.is_empty() {
        "App".to_string()
    } else {
        format!("App_{cleaned}")
    }
}

pub fn unique_output_path_in(dir: &std::path::Path, prefix: &str, ext: &str) -> PathBuf {
    let _ = fs::create_dir_all(dir);
    let base = format!("{prefix}_{}", timestamp());
    let mut candidate = dir.join(format!("{base}.{ext}"));
    let mut idx = 2;
    while candidate.exists() {
        candidate = dir.join(format!("{base}-{idx}.{ext}"));
        idx += 1;
    }
    candidate
}

pub fn unique_output_path_for(
    settings: &AppSettings,
    kind: OutputKind,
    prefix: &str,
    ext: &str,
) -> PathBuf {
    let dir = resolve_output_dir(settings, kind);
    unique_output_path_in(&dir, prefix, ext)
}

#[allow(dead_code)]
pub fn unique_output_path(prefix: &str, ext: &str) -> PathBuf {
    unique_output_path_in(&default_output_dir(), prefix, ext)
}

/// Compute even H.264-safe pixel dimensions (`>= 16`, `<= max_dim`) preserving aspect ratio.
pub fn compute_even_dimensions(width: u32, height: u32, max_dim: u32) -> (u32, u32) {
    let mut w = (width.max(16)) as f64;
    let mut h = (height.max(16)) as f64;
    let max_side = w.max(h);
    let cap = max_dim.max(16) as f64;
    if max_side > cap {
        let ratio = cap / max_side;
        w = (w * ratio).round();
        h = (h * ratio).round();
    }
    let even_w = ((w as u32) & !1).max(16);
    let even_h = ((h as u32) & !1).max(16);
    (even_w, even_h)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_prefix_cases() {
        assert_eq!(sanitized_file_prefix("Google Chrome"), "App_GoogleChrome");
        assert_eq!(sanitized_file_prefix("Foo/Bar:Baz*?"), "App_FooBarBaz");
        assert_eq!(sanitized_file_prefix("   "), "App");
        assert_eq!(sanitized_file_prefix(""), "App");
    }

    #[test]
    fn even_dimensions_constraints() {
        assert_eq!(compute_even_dimensions(501, 301, 4096), (500, 300));
        let (w, h) = compute_even_dimensions(6016, 3384, 4096);
        assert!(w <= 4096 && h <= 4096);
        assert_eq!(w % 2, 0);
        assert_eq!(h % 2, 0);
        assert_eq!(compute_even_dimensions(1, 2, 4096), (16, 16));
    }

    #[test]
    fn settings_normalization_and_summary() {
        let s = AppSettings {
            display_mode: "invalid".to_string(),
            mic_wanted: true,
            system_audio_wanted: true,
            mic_volume: 1.8,
            system_audio_volume: -0.2,
            show_cursor: false,
            mic_device: "  USB Mic  ".to_string(),
            prompter_text: "Hello".to_string(),
            prompter_font_size: 80,
            prompter_scroll_speed: 2,
            prompter_opacity: 0.1,
            prompter_auto_scroll: true,
            screenshot_dir: "  /tmp/shots  ".to_string(),
            video_dir: "  /tmp/videos  ".to_string(),
            audio_dir: "  /tmp/audio  ".to_string(),
            toolbar_orientation: "bad".to_string(),
            toolbar_dock_edge: "bottom".to_string(),
            toolbar_auto_hide: false,
        }
        .normalized();
        assert_eq!(s.display_mode, "panel");
        assert_eq!(s.mic_volume, 1.0);
        assert_eq!(s.system_audio_volume, 0.0);
        assert_eq!(s.mic_device, "USB Mic");
        assert_eq!(s.prompter_font_size, 40);
        assert_eq!(s.prompter_scroll_speed, 10);
        assert!((s.prompter_opacity - 0.45).abs() < 1e-5);
        assert_eq!(s.screenshot_dir, "/tmp/shots");
        assert_eq!(s.video_dir, "/tmp/videos");
        assert_eq!(s.audio_dir, "/tmp/audio");
        assert_eq!(s.toolbar_orientation, "horizontal");
        assert_eq!(s.toolbar_dock_edge, "none");
        assert!(!s.toolbar_auto_hide);
        assert_eq!(s.planned_audio_summary(true), "混音（麦克风+系统声）");
        assert_eq!(s.planned_audio_summary(false), "仅系统声");
    }

    #[test]
    fn custom_output_dirs_resolve_and_fallback() {
        let base = std::env::temp_dir().join(format!(
            "sr_dirs_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let shot_dir = base.join("shots");
        let vid_dir = base.join("videos");
        let aud_dir = base.join("audio");

        let s = AppSettings {
            screenshot_dir: shot_dir.to_string_lossy().to_string(),
            video_dir: vid_dir.to_string_lossy().to_string(),
            audio_dir: aud_dir.to_string_lossy().to_string(),
            ..AppSettings::default()
        };

        assert_eq!(resolve_output_dir(&s, OutputKind::Screenshot), shot_dir);
        assert_eq!(resolve_output_dir(&s, OutputKind::Video), vid_dir);
        assert_eq!(resolve_output_dir(&s, OutputKind::Audio), aud_dir);
        assert_eq!(
            unique_output_path_for(&s, OutputKind::Screenshot, "Shot", "png")
                .parent()
                .unwrap(),
            shot_dir.as_path()
        );
        assert_eq!(
            unique_output_path_for(&s, OutputKind::Audio, "Audio", "m4a")
                .parent()
                .unwrap(),
            aud_dir.as_path()
        );

        let cleared = AppSettings::default();
        assert_eq!(
            resolve_output_dir(&cleared, OutputKind::Video),
            default_output_dir()
        );

        let _ = fs::remove_dir_all(&base);
    }
}
