use chrono::Local;
use directories::{ProjectDirs, UserDirs};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;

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
        }
    }
}

impl AppSettings {
    pub fn normalized(&self) -> Self {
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
pub fn output_dir() -> PathBuf {
    let base = UserDirs::new()
        .and_then(|u| u.video_dir().map(|p| p.to_path_buf()))
        .or_else(|| UserDirs::new().map(|u| u.home_dir().join("Videos")))
        .unwrap_or_else(std::env::temp_dir);
    let dir = base.join("ScreenRecorder");
    let _ = fs::create_dir_all(&dir);
    dir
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

pub fn unique_output_path(prefix: &str, ext: &str) -> PathBuf {
    let dir = output_dir();
    let base = format!("{prefix}_{}", timestamp());
    let mut candidate = dir.join(format!("{base}.{ext}"));
    let mut idx = 2;
    while candidate.exists() {
        candidate = dir.join(format!("{base}-{idx}.{ext}"));
        idx += 1;
    }
    candidate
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
        }
        .normalized();
        assert_eq!(s.display_mode, "panel");
        assert_eq!(s.mic_volume, 1.0);
        assert_eq!(s.system_audio_volume, 0.0);
        assert_eq!(s.planned_audio_summary(true), "混音（麦克风+系统声）");
        assert_eq!(s.planned_audio_summary(false), "仅系统声");
    }
}
