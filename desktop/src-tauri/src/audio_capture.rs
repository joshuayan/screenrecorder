use crate::audio_mixer::{resample_to_stereo_48k, AudioMixer, AudioSource};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream, StreamConfig};
use serde::Serialize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Instant;

#[derive(Debug, Clone, Serialize)]
pub struct AudioInputDevice {
    pub id: String,
    pub name: String,
    pub is_default: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct AudioProbe {
    pub mic_available: bool,
    pub mic_name: String,
    pub system_audio_supported: bool,
    pub input_devices: Vec<AudioInputDevice>,
}

pub fn list_audio_input_devices() -> Vec<AudioInputDevice> {
    let host = cpal::default_host();
    let default_name = host
        .default_input_device()
        .and_then(|d| d.name().ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let mut seen = Vec::<String>::new();
    let mut devices = Vec::<AudioInputDevice>::new();
    if let Ok(iter) = host.input_devices() {
        for dev in iter {
            let Ok(raw_name) = dev.name() else {
                continue;
            };
            let name = raw_name.trim().to_string();
            if name.is_empty() || seen.iter().any(|s| s == &name) {
                continue;
            }
            let is_default = default_name.as_deref() == Some(name.as_str());
            seen.push(name.clone());
            devices.push(AudioInputDevice {
                id: name.clone(),
                name,
                is_default,
            });
        }
    }

    devices.sort_by(|a, b| {
        b.is_default
            .cmp(&a.is_default)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    devices
}

pub fn probe_audio(preferred_device: &str) -> AudioProbe {
    let host = cpal::default_host();
    let input_devices = list_audio_input_devices();
    let preferred = preferred_device.trim();

    let mic_name = if !preferred.is_empty() {
        input_devices
            .iter()
            .find(|d| d.id == preferred)
            .map(|d| d.name.clone())
    } else {
        None
    }
    .or_else(|| input_devices.iter().find(|d| d.is_default).map(|d| d.name.clone()))
    .or_else(|| host.default_input_device().and_then(|d| d.name().ok()))
    .unwrap_or_default();

    let mic_available = !input_devices.is_empty() || host.default_input_device().is_some();

    #[cfg(any(target_os = "windows", target_os = "linux"))]
    let system_audio_supported = true;
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    let system_audio_supported = false;

    AudioProbe {
        mic_available,
        mic_name,
        system_audio_supported,
        input_devices,
    }
}

/// Active native audio capture streams feeding an `AudioMixer`.
pub struct AudioCaptureSession {
    streams: Vec<Stream>,
    stop_flag: Arc<AtomicBool>,
    threads: Vec<JoinHandle<()>>,
}

impl AudioCaptureSession {
    pub fn start(
        mixer: Arc<Mutex<AudioMixer>>,
        start_time: Instant,
        want_mic: bool,
        want_system: bool,
        mic_device: Option<&str>,
    ) -> Self {
        let mut streams = Vec::new();
        let mut threads = Vec::new();
        let stop_flag = Arc::new(AtomicBool::new(false));

        if want_mic {
            if let Some(stream) =
                open_cpal_input(AudioSource::Mic, Arc::clone(&mixer), start_time, mic_device)
            {
                if stream.play().is_ok() {
                    streams.push(stream);
                }
            }
        }

        if want_system {
            #[cfg(target_os = "windows")]
            {
                if let Some(stream) = open_windows_loopback(Arc::clone(&mixer), start_time) {
                    if stream.play().is_ok() {
                        streams.push(stream);
                    }
                }
            }

            #[cfg(target_os = "linux")]
            {
                if let Some(handle) =
                    start_linux_monitor_capture(Arc::clone(&mixer), start_time, Arc::clone(&stop_flag))
                {
                    threads.push(handle);
                } else if let Some(stream) =
                    open_linux_cpal_monitor(Arc::clone(&mixer), start_time)
                {
                    if stream.play().is_ok() {
                        streams.push(stream);
                    }
                }
            }

            #[cfg(target_os = "macos")]
            {
                let _ = (&mixer, &start_time, &stop_flag, &mut streams, &mut threads);
            }
        }

        Self {
            streams,
            stop_flag,
            threads,
        }
    }

    pub fn stop(mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        self.streams.clear();
        for handle in self.threads.drain(..) {
            let _ = handle.join();
        }
    }
}

impl Drop for AudioCaptureSession {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        self.streams.clear();
    }
}

fn build_stream_for_device(
    device: &cpal::Device,
    supported: cpal::SupportedStreamConfig,
    source: AudioSource,
    mixer: Arc<Mutex<AudioMixer>>,
    start_time: Instant,
) -> Option<Stream> {
    let channels = supported.channels() as usize;
    let sample_rate = supported.sample_rate().0;
    let format = supported.sample_format();
    let config: StreamConfig = supported.into();
    let err_fn = move |err| eprintln!("[audio:{source:?}] stream error: {err}");

    match format {
        SampleFormat::F32 => device
            .build_input_stream(
                &config,
                move |data: &[f32], _| {
                    let stereo = resample_to_stereo_48k(data, channels, sample_rate);
                    if !stereo.is_empty() {
                        if let Ok(mut guard) = mixer.lock() {
                            guard.push_samples(source, start_time.elapsed().as_secs_f64(), &stereo);
                        }
                    }
                },
                err_fn,
                None,
            )
            .ok(),
        SampleFormat::I16 => device
            .build_input_stream(
                &config,
                move |data: &[i16], _| {
                    let f32_buf: Vec<f32> = data.iter().map(|&s| (s as f32) / 32_768.0).collect();
                    let stereo = resample_to_stereo_48k(&f32_buf, channels, sample_rate);
                    if !stereo.is_empty() {
                        if let Ok(mut guard) = mixer.lock() {
                            guard.push_samples(source, start_time.elapsed().as_secs_f64(), &stereo);
                        }
                    }
                },
                err_fn,
                None,
            )
            .ok(),
        SampleFormat::U16 => device
            .build_input_stream(
                &config,
                move |data: &[u16], _| {
                    let f32_buf: Vec<f32> = data
                        .iter()
                        .map(|&s| ((s as f32) - 32_768.0) / 32_768.0)
                        .collect();
                    let stereo = resample_to_stereo_48k(&f32_buf, channels, sample_rate);
                    if !stereo.is_empty() {
                        if let Ok(mut guard) = mixer.lock() {
                            guard.push_samples(source, start_time.elapsed().as_secs_f64(), &stereo);
                        }
                    }
                },
                err_fn,
                None,
            )
            .ok(),
        _ => None,
    }
}

fn open_cpal_input(
    source: AudioSource,
    mixer: Arc<Mutex<AudioMixer>>,
    start_time: Instant,
    preferred_device: Option<&str>,
) -> Option<Stream> {
    let host = cpal::default_host();
    let target_name = preferred_device.map(|s| s.trim()).filter(|s| !s.is_empty());
    let matched = target_name.and_then(|target| {
        host.input_devices()
            .ok()?
            .find(|d| d.name().ok().as_deref() == Some(target))
    });
    let device = matched.or_else(|| host.default_input_device())?;
    let supported = device.default_input_config().ok()?;
    build_stream_for_device(&device, supported, source, mixer, start_time)
}

#[cfg(target_os = "windows")]
fn open_windows_loopback(mixer: Arc<Mutex<AudioMixer>>, start_time: Instant) -> Option<Stream> {
    let host = cpal::default_host();
    let device = host.default_output_device()?;
    let supported = device.default_output_config().ok()?;
    build_stream_for_device(&device, supported, AudioSource::System, mixer, start_time)
}

#[cfg(target_os = "linux")]
fn start_linux_monitor_capture(
    mixer: Arc<Mutex<AudioMixer>>,
    start_time: Instant,
    stop_flag: Arc<AtomicBool>,
) -> Option<JoinHandle<()>> {
    use std::io::Read;
    use std::process::{Command, Stdio};

    let monitor_source = resolve_linux_monitor_source()?;
    let mut child = Command::new("parec")
        .args([
            "--format=float32le",
            "--rate=48000",
            "--channels=2",
            "--latency-msec=20",
            &format!("--device={monitor_source}"),
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;

    let mut stdout = child.stdout.take()?;
    Some(std::thread::spawn(move || {
        // 960 frames * 2 ch * 4 bytes = 7680 bytes (~20ms)
        let mut raw = vec![0u8; 7680];
        let mut floats = Vec::with_capacity(1920);
        while !stop_flag.load(Ordering::Relaxed) {
            match stdout.read(&mut raw) {
                Ok(0) => break,
                Ok(n) => {
                    let valid_bytes = n - (n % 8);
                    if valid_bytes == 0 {
                        continue;
                    }
                    floats.clear();
                    for chunk in raw[..valid_bytes].chunks_exact(4) {
                        floats.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
                    }
                    if let Ok(mut guard) = mixer.lock() {
                        guard.push_samples(
                            AudioSource::System,
                            start_time.elapsed().as_secs_f64(),
                            &floats,
                        );
                    }
                }
                Err(_) => break,
            }
        }
        let _ = child.kill();
        let _ = child.wait();
    }))
}

#[cfg(target_os = "linux")]
fn resolve_linux_monitor_source() -> Option<String> {
    use std::process::Command;

    if let Ok(output) = Command::new("pactl").args(["get-default-sink"]).output() {
        if output.status.success() {
            let sink = String::from_utf8_lossy(&output.stdout).trim().to_string();
            if !sink.is_empty() {
                return Some(format!("{sink}.monitor"));
            }
        }
    }
    if let Ok(output) = Command::new("pactl").args(["info"]).output() {
        if output.status.success() {
            let text = String::from_utf8_lossy(&output.stdout);
            for line in text.lines() {
                if let Some(rest) = line.strip_prefix("Default Sink:") {
                    let sink = rest.trim();
                    if !sink.is_empty() {
                        return Some(format!("{sink}.monitor"));
                    }
                }
            }
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn open_linux_cpal_monitor(mixer: Arc<Mutex<AudioMixer>>, start_time: Instant) -> Option<Stream> {
    let host = cpal::default_host();
    let devices = host.input_devices().ok()?;
    for device in devices {
        let name = device.name().unwrap_or_default().to_lowercase();
        if name.contains("monitor") || name.contains("loopback") {
            if let Ok(supported) = device.default_input_config() {
                if let Some(stream) = build_stream_for_device(
                    &device,
                    supported,
                    AudioSource::System,
                    Arc::clone(&mixer),
                    start_time,
                ) {
                    return Some(stream);
                }
            }
        }
    }
    None
}
