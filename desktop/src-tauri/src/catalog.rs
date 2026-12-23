use serde::Serialize;
use std::collections::HashMap;
use xcap::{Monitor, Window};

#[derive(Debug, Clone, Serialize)]
pub struct MonitorInfo {
    pub id: u32,
    pub name: String,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub scale_factor: f32,
    pub is_primary: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct WindowInfo {
    pub id: u32,
    pub pid: u32,
    pub app_name: String,
    pub title: String,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub is_minimized: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct AppInfo {
    pub pid: u32,
    pub app_name: String,
    pub window_count: usize,
    pub primary_window_id: u32,
    pub primary_title: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, Serialize)]
pub struct TargetCatalog {
    pub monitors: Vec<MonitorInfo>,
    pub windows: Vec<WindowInfo>,
    pub apps: Vec<AppInfo>,
}

fn is_excluded_shell_window(app_name: &str, title: &str) -> bool {
    let lower_app = app_name.to_lowercase();
    let lower_title = title.to_lowercase();

    // Common OS shell / compositor / overlay windows across Windows, Linux, macOS
    let blocked_apps = [
        "window server",
        "windowserver",
        "dock",
        "control center",
        "notification center",
        "systemuiserver",
        "loginwindow",
        "spotlight",
        "windowmanager",
        "shellexperiencehost",
        "startmenuexperiencehost",
        "searchhost",
        "textinputhost",
        "applicationframehost",
        "gnome-shell",
        "plasmashell",
        "kwin_wayland",
        "xfdesktop",
        "xdg-desktop-portal",
    ];
    if blocked_apps.iter().any(|b| lower_app == *b) {
        return true;
    }
    if lower_app == "explorer" || lower_app == "explorer.exe" {
        if lower_title == "program manager" || lower_title.is_empty() {
            return true;
        }
    }
    if lower_title == "program manager" || lower_title == "windows input experience" {
        return true;
    }
    false
}

pub fn list_monitors() -> Result<Vec<MonitorInfo>, String> {
    let monitors = Monitor::all().map_err(|e| format!("枚举显示器失败：{e}"))?;
    let mut out = Vec::with_capacity(monitors.len());
    for m in monitors {
        let id = m.id().unwrap_or(0);
        let name = m
            .friendly_name()
            .or_else(|_| m.name())
            .unwrap_or_else(|_| format!("Display {id}"));
        let x = m.x().unwrap_or(0);
        let y = m.y().unwrap_or(0);
        let width = m.width().unwrap_or(0);
        let height = m.height().unwrap_or(0);
        let scale_factor = m.scale_factor().unwrap_or(1.0);
        let is_primary = m.is_primary().unwrap_or(false);
        if width > 0 && height > 0 {
            out.push(MonitorInfo {
                id,
                name,
                x,
                y,
                width,
                height,
                scale_factor,
                is_primary,
            });
        }
    }
    Ok(out)
}

pub fn list_targets() -> Result<TargetCatalog, String> {
    let monitors = list_monitors().unwrap_or_default();
    let self_pid = std::process::id();

    let raw_windows = Window::all().map_err(|e| format!("枚举应用窗口失败：{e}"))?;
    let mut windows = Vec::new();
    let mut app_order: Vec<u32> = Vec::new();
    let mut grouped: HashMap<u32, Vec<WindowInfo>> = HashMap::new();

    for w in raw_windows {
        let pid = w.pid().unwrap_or(0);
        if pid == self_pid {
            continue;
        }
        let width = w.width().unwrap_or(0);
        let height = w.height().unwrap_or(0);
        if width < 80 || height < 60 {
            continue;
        }
        let app_name = w
            .app_name()
            .unwrap_or_default()
            .trim()
            .to_string();
        if app_name.is_empty() {
            continue;
        }
        let title = w.title().unwrap_or_default().trim().to_string();
        if is_excluded_shell_window(&app_name, &title) {
            continue;
        }
        let id = w.id().unwrap_or(0);
        if id == 0 {
            continue;
        }
        let info = WindowInfo {
            id,
            pid,
            app_name,
            title,
            x: w.x().unwrap_or(0),
            y: w.y().unwrap_or(0),
            width,
            height,
            is_minimized: w.is_minimized().unwrap_or(false),
        };
        let key = if pid != 0 { pid } else { id };
        if !grouped.contains_key(&key) {
            app_order.push(key);
        }
        grouped.entry(key).or_default().push(info.clone());
        windows.push(info);
    }

    let mut apps = Vec::with_capacity(app_order.len());
    for key in app_order {
        if let Some(list) = grouped.get(&key) {
            let Some(first) = list.first() else { continue };
            // Prefer largest non-minimized window as the primary capture target
            let non_min: Vec<&WindowInfo> = list.iter().filter(|w| !w.is_minimized).collect();
            let candidates = if non_min.is_empty() {
                list.iter().collect::<Vec<_>>()
            } else {
                non_min
            };
            let primary = candidates
                .into_iter()
                .max_by_key(|w| (w.width as u64) * (w.height as u64))
                .unwrap_or(first);
            apps.push(AppInfo {
                pid: first.pid,
                app_name: first.app_name.clone(),
                window_count: list.len(),
                primary_window_id: primary.id,
                primary_title: if primary.title.is_empty() {
                    format!("{}（主窗口）", primary.app_name)
                } else {
                    primary.title.clone()
                },
                width: primary.width,
                height: primary.height,
            });
        }
    }

    Ok(TargetCatalog {
        monitors,
        windows,
        apps,
    })
}
