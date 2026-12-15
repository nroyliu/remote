use crate::session::SessionMessage;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use tokio::sync::mpsc;

/// Spawns a background thread that captures system loopback audio (Windows WASAPI)
/// and sends binary PCM16 frames whenever `enabled` is true and audio is non-silent.
pub fn spawn_audio_capture(
    stop: Arc<AtomicBool>,
    enabled: Arc<AtomicBool>,
    outgoing: mpsc::Sender<SessionMessage>,
) {
    #[cfg(target_os = "windows")]
    {
        std::thread::spawn(move || {
            if let Err(err) = windows_impl::run_wasapi_loopback(stop, enabled, outgoing) {
                tracing::warn!("Windows WASAPI audio loopback stopped: {err}");
            }
        });
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = (stop, enabled, outgoing);
        tracing::info!("System audio loopback capture is currently only enabled on Windows");
    }
}

#[cfg(target_os = "windows")]
mod windows_impl {
    use super::*;
    use anyhow::Result;
    use protocol::encode_audio_frame;
    use std::ptr;
    use std::time::Duration;
    use tracing::info;
    use windows::{
        core::GUID,
        Win32::{
            Media::{
                Audio::{
                    eConsole, eRender, IAudioCaptureClient, IAudioClient, IMMDeviceEnumerator,
                    MMDeviceEnumerator, AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED,
                    AUDCLNT_STREAMFLAGS_LOOPBACK, WAVEFORMATEX, WAVEFORMATEXTENSIBLE,
                    WAVE_FORMAT_PCM,
                },
                KernelStreaming::WAVE_FORMAT_EXTENSIBLE,
                Multimedia::WAVE_FORMAT_IEEE_FLOAT,
            },
            System::Com::{
                CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED,
            },
        },
    };

    const KSDATAFORMAT_SUBTYPE_IEEE_FLOAT: GUID =
        GUID::from_u128(0x00000003_0000_0010_8000_00aa00389b71);

    pub fn run_wasapi_loopback(
        stop: Arc<AtomicBool>,
        enabled: Arc<AtomicBool>,
        outgoing: mpsc::Sender<SessionMessage>,
    ) -> Result<()> {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);

            let enumerator: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
            let device = enumerator.GetDefaultAudioEndpoint(eRender, eConsole)?;
            let audio_client: IAudioClient = device.Activate(CLSCTX_ALL, None)?;

            let mix_fmt_ptr: *mut WAVEFORMATEX = audio_client.GetMixFormat()?;
            if mix_fmt_ptr.is_null() {
                return Err(anyhow::anyhow!("WASAPI GetMixFormat returned null"));
            }
            let fmt = *mix_fmt_ptr;
            let sample_rate = fmt.nSamplesPerSec;
            let channels = fmt.nChannels.clamp(1, 2) as u8;
            let src_channels = fmt.nChannels as usize;
            let bits = fmt.wBitsPerSample;

            let is_float = if fmt.wFormatTag == WAVE_FORMAT_IEEE_FLOAT as u16 {
                true
            } else if fmt.wFormatTag == WAVE_FORMAT_EXTENSIBLE as u16 {
                let ext = &*(mix_fmt_ptr as *const WAVEFORMATEXTENSIBLE);
                let sub = ext.SubFormat;
                sub == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT
            } else {
                false
            };
            let is_pcm16 = !is_float && fmt.wFormatTag == WAVE_FORMAT_PCM as u16 && bits == 16;

            // 50ms shared-mode loopback buffer
            let buffer_duration = 500_000i64;
            audio_client.Initialize(
                AUDCLNT_SHAREMODE_SHARED,
                AUDCLNT_STREAMFLAGS_LOOPBACK,
                buffer_duration,
                0,
                mix_fmt_ptr,
                None,
            )?;
            CoTaskMemFree(Some(mix_fmt_ptr as *const _));

            let capture_client: IAudioCaptureClient = audio_client.GetService()?;
            audio_client.Start()?;

            info!(
                "WASAPI loopback audio ready ({}Hz, {}ch, float={})",
                sample_rate, channels, is_float
            );

            // Target ~20ms chunks per WebSocket binary message
            let chunk_bytes = ((sample_rate as usize) / 50) * (channels as usize) * 2;
            let mut pcm_accum: Vec<u8> = Vec::with_capacity(chunk_bytes * 2);

            while !stop.load(Ordering::Relaxed) {
                let mut packet_len = capture_client.GetNextPacketSize()?;
                if packet_len == 0 {
                    std::thread::sleep(Duration::from_millis(8));
                    continue;
                }

                while packet_len > 0 && !stop.load(Ordering::Relaxed) {
                    let mut data_ptr: *mut u8 = ptr::null_mut();
                    let mut num_frames: u32 = 0;
                    let mut flags: u32 = 0;

                    capture_client.GetBuffer(
                        &mut data_ptr,
                        &mut num_frames,
                        &mut flags,
                        None,
                        None,
                    )?;

                    let is_silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32) != 0;
                    if enabled.load(Ordering::Relaxed) && !is_silent && !data_ptr.is_null() && num_frames > 0 {
                        let frames = num_frames as usize;
                        if is_float && bits == 32 {
                            let floats = std::slice::from_raw_parts(
                                data_ptr as *const f32,
                                frames * src_channels,
                            );
                            for f in 0..frames {
                                for ch in 0..(channels as usize) {
                                    let s = floats[f * src_channels + ch.min(src_channels - 1)]
                                        .clamp(-1.0, 1.0);
                                    let v = (s * 32767.0) as i16;
                                    pcm_accum.extend_from_slice(&v.to_le_bytes());
                                }
                            }
                        } else if is_pcm16 {
                            let samples = std::slice::from_raw_parts(
                                data_ptr as *const i16,
                                frames * src_channels,
                            );
                            for f in 0..frames {
                                for ch in 0..(channels as usize) {
                                    let v = samples[f * src_channels + ch.min(src_channels - 1)];
                                    pcm_accum.extend_from_slice(&v.to_le_bytes());
                                }
                            }
                        }
                    }

                    capture_client.ReleaseBuffer(num_frames)?;

                    if pcm_accum.len() >= chunk_bytes {
                        let wire = encode_audio_frame(sample_rate, channels, &pcm_accum);
                        pcm_accum.clear();
                        match outgoing.try_send(SessionMessage::Binary(wire)) {
                            Ok(()) => {}
                            Err(mpsc::error::TrySendError::Full(_)) => {}
                            Err(mpsc::error::TrySendError::Closed(_)) => {
                                let _ = audio_client.Stop();
                                return Ok(());
                            }
                        }
                    }

                    packet_len = capture_client.GetNextPacketSize()?;
                }
            }

            let _ = audio_client.Stop();
            Ok(())
        }
    }
}
