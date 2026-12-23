use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;

pub const SAMPLE_RATE: u32 = 48_000;
pub const CHANNEL_COUNT: usize = 2;
/// 60ms sliding mixing window allowing slight arrival jitter between mic and system audio.
pub const LATENCY_FRAMES: usize = 2_880;
/// ±10ms stitch tolerance to keep contiguous chunks seamless.
const STITCH_TOLERANCE_FRAMES: i64 = 480;
/// Cap extreme lookahead jumps to 4 seconds.
const MAX_LOOKAHEAD_FRAMES: i64 = 48_000 * 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AudioSource {
    Mic,
    #[cfg_attr(target_os = "macos", allow(dead_code))]
    System,
}

/// Lock-free gain handles so UI sliders can adjust volume live during recording.
#[derive(Clone)]
pub struct MixerGains {
    mic_bits: Arc<AtomicU32>,
    system_bits: Arc<AtomicU32>,
}

impl MixerGains {
    pub fn new(mic: f32, system: f32) -> Self {
        Self {
            mic_bits: Arc::new(AtomicU32::new(mic.clamp(0.0, 1.5).to_bits())),
            system_bits: Arc::new(AtomicU32::new(system.clamp(0.0, 1.5).to_bits())),
        }
    }

    pub fn mic(&self) -> f32 {
        f32::from_bits(self.mic_bits.load(Ordering::Relaxed))
    }

    pub fn system(&self) -> f32 {
        f32::from_bits(self.system_bits.load(Ordering::Relaxed))
    }

    pub fn set_mic(&self, gain: f32) {
        self.mic_bits
            .store(gain.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
    }

    pub fn set_system(&self, gain: f32) {
        self.system_bits
            .store(gain.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
    }
}

/// Smooth knee soft-limiter: linear up to 0.9, smoothly compressed into [-1.0, 1.0].
pub fn soft_limit(x: f32) -> f32 {
    let mag = x.abs();
    if mag <= 0.9 {
        return x;
    }
    let limited = 0.9 + 0.1 * ((mag - 0.9) / 0.1).tanh();
    limited.copysign(x).clamp(-1.0, 1.0)
}

/// Convert interleaved PCM samples of any channel count & sample rate into interleaved 48kHz stereo f32.
pub fn resample_to_stereo_48k(samples: &[f32], src_channels: usize, src_rate: u32) -> Vec<f32> {
    if samples.is_empty() || src_channels == 0 || src_rate == 0 {
        return Vec::new();
    }
    let src_frames = samples.len() / src_channels;
    if src_frames == 0 {
        return Vec::new();
    }

    let mut stereo = vec![0.0f32; src_frames * 2];
    for i in 0..src_frames {
        let base = i * src_channels;
        let l = samples[base];
        let r = if src_channels >= 2 { samples[base + 1] } else { l };
        stereo[i * 2] = l;
        stereo[i * 2 + 1] = r;
    }

    if src_rate == SAMPLE_RATE {
        return stereo;
    }

    let ratio = (SAMPLE_RATE as f64) / (src_rate as f64);
    let out_frames = ((src_frames as f64) * ratio).round().max(1.0) as usize;
    let mut resampled = vec![0.0f32; out_frames * 2];
    for i in 0..out_frames {
        let pos = (i as f64) / ratio;
        let idx0 = (pos.floor() as usize).min(src_frames - 1);
        let idx1 = (idx0 + 1).min(src_frames - 1);
        let frac = (pos - (idx0 as f64)) as f32;
        let l0 = stereo[idx0 * 2];
        let l1 = stereo[idx1 * 2];
        let r0 = stereo[idx0 * 2 + 1];
        let r1 = stereo[idx1 * 2 + 1];
        resampled[i * 2] = l0 + (l1 - l0) * frac;
        resampled[i * 2 + 1] = r0 + (r1 - r0) * frac;
    }
    resampled
}

/// Real-time 48kHz stereo dual-source audio mixer.
pub struct AudioMixer {
    gains: MixerGains,
    buffer_start_frame: i64,
    max_written_frame: i64,
    samples: VecDeque<f32>,
    last_end_frame: HashMap<AudioSource, i64>,
}

impl AudioMixer {
    pub fn new(gains: MixerGains) -> Self {
        Self {
            gains,
            buffer_start_frame: 0,
            max_written_frame: 0,
            samples: VecDeque::with_capacity(SAMPLE_RATE as usize * 2),
            last_end_frame: HashMap::new(),
        }
    }

    /// Mix interleaved 48kHz stereo samples at `elapsed_secs` into the timeline.
    pub fn push_samples(&mut self, source: AudioSource, elapsed_secs: f64, stereo_48k: &[f32]) {
        let frame_count = (stereo_48k.len() / CHANNEL_COUNT) as i64;
        if frame_count == 0 {
            return;
        }
        let gain = match source {
            AudioSource::Mic => self.gains.mic(),
            AudioSource::System => self.gains.system(),
        };
        let raw_start = (elapsed_secs.max(0.0) * (SAMPLE_RATE as f64)).round() as i64;
        let start_frame = if let Some(&prev) = self.last_end_frame.get(&source) {
            if (raw_start - prev).abs() <= STITCH_TOLERANCE_FRAMES {
                prev
            } else {
                raw_start
            }
        } else {
            raw_start
        };

        let end_frame = start_frame + frame_count;
        if end_frame <= self.buffer_start_frame {
            return;
        }
        if start_frame - self.buffer_start_frame > MAX_LOOKAHEAD_FRAMES {
            return;
        }

        let needed_frames = (end_frame - self.buffer_start_frame) as usize;
        let needed_samples = needed_frames * CHANNEL_COUNT;
        if self.samples.len() < needed_samples {
            self.samples.resize(needed_samples, 0.0);
        }

        let skip = if start_frame < self.buffer_start_frame {
            (self.buffer_start_frame - start_frame) as usize
        } else {
            0
        };
        for i in skip..(frame_count as usize) {
            let dst_frame = (start_frame + (i as i64) - self.buffer_start_frame) as usize;
            let dst_idx = dst_frame * 2;
            self.samples[dst_idx] += stereo_48k[i * 2] * gain;
            self.samples[dst_idx + 1] += stereo_48k[i * 2 + 1] * gain;
        }

        self.last_end_frame.insert(source, end_frame);
        if end_frame > self.max_written_frame {
            self.max_written_frame = end_frame;
        }
    }

    /// Drain mixed frames ready up to `elapsed_secs - 60ms` (emits silence for quiet gaps so FFmpeg never stalls).
    pub fn drain_ready(&mut self, elapsed_secs: f64) -> Vec<f32> {
        let now_frame = (elapsed_secs.max(0.0) * (SAMPLE_RATE as f64)).floor() as i64;
        let target_frame = now_frame - (LATENCY_FRAMES as i64);
        if target_frame <= self.buffer_start_frame {
            return Vec::new();
        }
        let frames = (target_frame - self.buffer_start_frame) as usize;
        self.pop_frames(frames)
    }

    /// Drain all remaining buffered audio frames on recording stop.
    pub fn flush_remaining(&mut self) -> Vec<f32> {
        if self.max_written_frame <= self.buffer_start_frame {
            return Vec::new();
        }
        let frames = (self.max_written_frame - self.buffer_start_frame) as usize;
        self.pop_frames(frames)
    }

    fn pop_frames(&mut self, frames: usize) -> Vec<f32> {
        let count = frames * CHANNEL_COUNT;
        if self.samples.len() < count {
            self.samples.resize(count, 0.0);
        }
        let mut out = Vec::with_capacity(count);
        for _ in 0..count {
            let v = self.samples.pop_front().unwrap_or(0.0);
            out.push(soft_limit(v));
        }
        self.buffer_start_frame += frames as i64;
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

    #[test]
    fn soft_limit_preserves_low_and_caps_peaks() {
        assert!((soft_limit(0.5) - 0.5).abs() < 1e-5);
        assert!((soft_limit(-0.5) + 0.5).abs() < 1e-5);
        assert!(soft_limit(2.0) <= 1.0 && soft_limit(2.0) > 0.95);
        assert!(soft_limit(-2.0) >= -1.0 && soft_limit(-2.0) < -0.95);
    }

    #[test]
    fn resamples_mono_44100_to_centered_stereo_48000() {
        let src_rate = 44_100;
        let mono: Vec<f32> = (0..4410)
            .map(|i| (2.0 * PI * 440.0 * (i as f32) / (src_rate as f32)).sin() * 0.4)
            .collect();
        let stereo = resample_to_stereo_48k(&mono, 1, src_rate);
        assert_eq!(stereo.len(), 4800 * 2);
        // Mono must be duplicated equally to L and R
        for i in 0..100 {
            assert!((stereo[i * 2] - stereo[i * 2 + 1]).abs() < 1e-6);
        }
    }

    #[test]
    fn mixes_mic_and_system_audio_with_live_gains() {
        let gains = MixerGains::new(1.0, 1.0);
        let mut mixer = AudioMixer::new(gains.clone());

        let mic_mono: Vec<f32> = (0..44_100)
            .map(|i| (2.0 * PI * 440.0 * (i as f32) / 44_100.0).sin() * 0.35)
            .collect();
        let sys_stereo: Vec<f32> = (0..48_000)
            .flat_map(|i| {
                let s = (2.0 * PI * 880.0 * (i as f32) / 48_000.0).sin() * 0.35;
                [s, s]
            })
            .collect();

        let mic_48k = resample_to_stereo_48k(&mic_mono, 1, 44_100);
        mixer.push_samples(AudioSource::Mic, 0.0, &mic_48k);
        mixer.push_samples(AudioSource::System, 0.0, &sys_stereo);

        let mixed = mixer.flush_remaining();
        assert_eq!(mixed.len(), 48_000 * 2);
        let peak_l = mixed
            .iter()
            .step_by(2)
            .fold(0.0f32, |m, &v| m.max(v.abs()));
        let peak_r = mixed
            .iter()
            .skip(1)
            .step_by(2)
            .fold(0.0f32, |m, &v| m.max(v.abs()));
        assert!(peak_l > 0.5 && peak_l < 0.75, "peak_l={peak_l}");
        assert!(peak_r > 0.5 && peak_r < 0.75, "peak_r={peak_r}");

        // Live gain update test
        gains.set_mic(0.0);
        gains.set_system(0.5);
        assert_eq!(gains.mic(), 0.0);
        assert!((gains.system() - 0.5).abs() < 1e-6);
    }
}
