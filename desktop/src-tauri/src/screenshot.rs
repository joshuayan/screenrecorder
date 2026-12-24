use crate::config::unique_output_path_in;
use image::RgbaImage;
use std::path::{Path, PathBuf};
use xcap::{Monitor, Window};

pub fn save_rgba_png(image: &RgbaImage, dir: &Path) -> Result<PathBuf, String> {
    let path = unique_output_path_in(dir, "Shot", "png");
    image
        .save(&path)
        .map_err(|e| format!("保存截图失败：{e}"))?;
    Ok(path)
}

pub fn capture_fullscreen(monitor_id: Option<u32>, dir: &Path) -> Result<PathBuf, String> {
    let monitors = Monitor::all().map_err(|e| format!("枚举显示器失败：{e}"))?;
    let target = if let Some(id) = monitor_id {
        monitors
            .iter()
            .find(|m| m.id().ok() == Some(id))
            .or_else(|| monitors.iter().find(|m| m.is_primary().unwrap_or(false)))
            .or_else(|| monitors.first())
    } else {
        monitors
            .iter()
            .find(|m| m.is_primary().unwrap_or(false))
            .or_else(|| monitors.first())
    }
    .ok_or_else(|| "未找到可用显示器".to_string())?;

    let image = target
        .capture_image()
        .map_err(|e| format!("截取屏幕失败：{e}"))?;
    save_rgba_png(&image, dir)
}

pub fn capture_region(
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    dir: &Path,
) -> Result<PathBuf, String> {
    if width < 8 || height < 8 {
        return Err("选区过小".to_string());
    }
    let mid_x = x + (width as i32) / 2;
    let mid_y = y + (height as i32) / 2;
    let monitors = Monitor::all().map_err(|e| format!("枚举显示器失败：{e}"))?;
    let target = Monitor::from_point(mid_x, mid_y)
        .ok()
        .or_else(|| monitors.iter().find(|m| m.is_primary().unwrap_or(false)).cloned())
        .or_else(|| monitors.into_iter().next())
        .ok_or_else(|| "未找到包含选区的显示器".to_string())?;

    let mon_x = target.x().unwrap_or(0);
    let mon_y = target.y().unwrap_or(0);
    let rel_x = (x - mon_x).max(0) as u32;
    let rel_y = (y - mon_y).max(0) as u32;
    let image = target
        .capture_region(rel_x, rel_y, width, height)
        .map_err(|e| format!("区域截图失败：{e}"))?;
    save_rgba_png(&image, dir)
}

pub fn capture_window(window_id: u32, dir: &Path) -> Result<PathBuf, String> {
    let windows = Window::all().map_err(|e| format!("枚举窗口失败：{e}"))?;
    let target = windows
        .into_iter()
        .find(|w| w.id().ok() == Some(window_id))
        .ok_or_else(|| "目标窗口已关闭".to_string())?;
    let image = target
        .capture_image()
        .map_err(|e| format!("截取窗口失败：{e}"))?;
    save_rgba_png(&image, dir)
}
