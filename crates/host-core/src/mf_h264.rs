#![cfg(target_os = "windows")]

use anyhow::{anyhow, Result};
use std::{ptr, rc::Rc};
use tracing::{info, warn};
use windows::{
    core::{Interface, GUID, VARIANT},
    Win32::{
        Media::MediaFoundation::{
            CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_LowDelayVBR,
            eAVEncH264VProfile_Base, ICodecAPI, IMFActivate, IMFMediaBuffer, IMFMediaEventGenerator,
            IMFSample, IMFTransform, MFCreateMediaType, MFCreateMemoryBuffer, MFCreateSample,
            MFMediaType_Video, MFShutdown, MFStartup, MFTEnumEx, MFVideoFormat_H264, MFVideoFormat_NV12,
            MFVideoInterlace_Progressive, METransformHaveOutput, METransformNeedInput,
            MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE, MFT_ENUM_FLAG_SORTANDFILTER,
            MFT_ENUM_FLAG_SYNCMFT, MFT_MESSAGE_COMMAND_FLUSH, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING,
            MFT_MESSAGE_NOTIFY_START_OF_STREAM, MFT_OUTPUT_DATA_BUFFER,
            MFT_OUTPUT_STREAM_PROVIDES_SAMPLES, MFT_REGISTER_TYPE_INFO, MFSTARTUP_NOSOCKET,
            MF_E_NO_EVENTS_AVAILABLE, MF_E_TRANSFORM_NEED_MORE_INPUT, MF_E_TRANSFORM_STREAM_CHANGE,
            MF_EVENT_FLAG_NO_WAIT, MF_MT_AVG_BITRATE, MF_MT_FRAME_RATE, MF_MT_FRAME_SIZE,
            MF_MT_INTERLACE_MODE, MF_MT_MAJOR_TYPE, MF_MT_MPEG2_PROFILE, MF_MT_PIXEL_ASPECT_RATIO,
            MF_MT_SUBTYPE, MF_TRANSFORM_ASYNC, MF_TRANSFORM_ASYNC_UNLOCK, MF_VERSION,
            MEDIA_EVENT_GENERATOR_GET_EVENT_FLAGS,
        },
        System::Com::{CoInitializeEx, CoTaskMemFree, CoUninitialize, COINIT_MULTITHREADED},
    },
};

const CODECAPI_AV_LOW_LATENCY_MODE: GUID = GUID::from_u128(0x9c27891a_ed7a_40e1_88e8_b22727a024ee);
const CODECAPI_AV_ENC_COMMON_MEAN_BIT_RATE: GUID =
    GUID::from_u128(0xf7222374_2144_4815_b550_a37f8e12ee52);
const CODECAPI_AV_ENC_MPV_GOP_SIZE: GUID = GUID::from_u128(0x95f31b26_95a4_41aa_9303_246a7fc6eef1);
const CODECAPI_AV_ENC_VIDEO_FORCE_KEY_FRAME: GUID =
    GUID::from_u128(0x398c1b98_8353_475a_9ef2_8f265d260345);
const MF_SAMPLE_EXTENSION_CLEAN_POINT: GUID =
    GUID::from_u128(0x9cdf01d8_a0f0_43ba_b077_eaa06cbd728a);

struct MfRuntime;

impl MfRuntime {
    unsafe fn start() -> Result<Rc<Self>> {
        CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
        if let Err(err) = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET) {
            CoUninitialize();
            return Err(err.into());
        }
        Ok(Rc::new(Self))
    }
}

impl Drop for MfRuntime {
    fn drop(&mut self) {
        unsafe {
            let _ = MFShutdown();
            CoUninitialize();
        }
    }
}

struct ActiveTransform(IMFActivate);

impl Drop for ActiveTransform {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.ShutdownObject();
        }
    }
}

pub struct MfH264Encoder {
    // Shut down the activated object before releasing its interfaces, then exit COM last.
    _activation: ActiveTransform,
    transform: IMFTransform,
    event_gen: Option<IMFMediaEventGenerator>,
    pending_need_input: u32,
    consecutive_empty: u32,
    width: u32,
    height: u32,
    fps: u32,
    frame_index: u64,
    provides_samples: bool,
    output_buf_size: u32,
    pub is_hardware: bool,
    pub adapter_name: String,
    _runtime: Rc<MfRuntime>,
}

impl MfH264Encoder {
    /// Optionally probe hardware first, then fall back to the synchronous Windows encoder.
    pub fn new(
        width: u32,
        height: u32,
        fps: u32,
        bitrate_bps: u32,
        prefer_hardware: bool,
    ) -> Result<Self> {
        unsafe {
            let runtime = MfRuntime::start()?;

            if prefer_hardware {
                if let Ok(enc) = Self::try_enum(
                    &runtime, width, height, fps, bitrate_bps, MFT_ENUM_FLAG_HARDWARE, true,
                ) {
                    return Ok(enc);
                }
            }

            Self::try_enum(
                &runtime, width, height, fps, bitrate_bps, MFT_ENUM_FLAG_SYNCMFT, false,
            )
        }
    }

    unsafe fn try_enum(
        runtime: &Rc<MfRuntime>,
        width: u32,
        height: u32,
        fps: u32,
        bitrate_bps: u32,
        enum_flag: windows::Win32::Media::MediaFoundation::MFT_ENUM_FLAG,
        is_hardware: bool,
    ) -> Result<Self> {
        let output_info = MFT_REGISTER_TYPE_INFO {
            guidMajorType: MFMediaType_Video,
            guidSubtype: MFVideoFormat_H264,
        };

        let mut activates_ptr: *mut Option<IMFActivate> = ptr::null_mut();
        let mut count: u32 = 0;

        MFTEnumEx(
            MFT_CATEGORY_VIDEO_ENCODER,
            enum_flag | MFT_ENUM_FLAG_SORTANDFILTER,
            None,
            Some(&output_info),
            &mut activates_ptr,
            &mut count,
        )?;

        if activates_ptr.is_null() {
            return Err(anyhow!("No matching H.264 MFT encoder found"));
        }

        // MFTEnumEx transfers each COM reference separately from its array allocation.
        let entries = std::slice::from_raw_parts_mut(activates_ptr, count as usize);
        let activates: Vec<_> = entries.iter_mut().map(Option::take).collect();
        CoTaskMemFree(Some(activates_ptr as *const _));
        let mut last_err = anyhow!("Failed to initialize H.264 MFT encoder");

        for (idx, act_opt) in activates.iter().enumerate() {
            if let Some(act) = act_opt {
                let name = get_friendly_name(act).unwrap_or_else(|| "MF H.264".into());
                let kind = if is_hardware { "hardware" } else { "sync" };
                info!("Probing Windows {kind} H.264 MFT [{idx}]: {name}");
                match init_single_mft(
                    runtime, act, &name, is_hardware, width, height, fps, bitrate_bps,
                ) {
                    Ok(enc) => {
                        info!(
                            "Initialized Windows {kind} H.264 encoder: {} ({}x{} @{}fps, {}kbps, async={})",
                            enc.adapter_name,
                            width,
                            height,
                            fps,
                            bitrate_bps / 1000,
                            enc.event_gen.is_some()
                        );
                        return Ok(enc);
                    }
                    Err(err) => {
                        warn!("H.264 MFT [{idx}] '{name}' init failed: {err}");
                        last_err = err;
                    }
                }
            }
        }

        Err(last_err)
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn encode_nv12(
        &mut self,
        nv12: &[u8],
        force_keyframe: bool,
        out: &mut Vec<u8>,
    ) -> Result<Option<bool>> {
        unsafe {
            if force_keyframe {
                let _ = set_codec_api_u32(&self.transform, &CODECAPI_AV_ENC_VIDEO_FORCE_KEY_FRAME, 1);
            }

            let sample: IMFSample = MFCreateSample()?;
            let buffer: IMFMediaBuffer = MFCreateMemoryBuffer(nv12.len() as u32)?;
            let mut dst_ptr: *mut u8 = ptr::null_mut();
            buffer.Lock(&mut dst_ptr, None, None)?;
            ptr::copy_nonoverlapping(nv12.as_ptr(), dst_ptr, nv12.len());
            buffer.Unlock()?;
            buffer.SetCurrentLength(nv12.len() as u32)?;
            sample.AddBuffer(&buffer)?;

            let frame_duration = 10_000_000i64 / (self.fps.max(1) as i64);
            let sample_time = (self.frame_index as i64) * frame_duration;
            sample.SetSampleTime(sample_time)?;
            sample.SetSampleDuration(frame_duration)?;
            self.frame_index += 1;

            out.clear();

            if let Some(event_gen) = self.event_gen.clone() {
                // Async Hardware MFT loop (NVIDIA NVENC / Intel QSV / AMD AMF).
                // Track `pending_need_input` so we never lose a NeedInput event and deadlock.
                let mut input_sent = false;
                let mut is_key = false;

                if self.pending_need_input > 0 {
                    self.pending_need_input -= 1;
                    self.transform.ProcessInput(0, &sample, 0)?;
                    input_sent = true;
                }

                // Allow up to 1000ms for the first 3 warmup frames (Intel QSV cold start takes 250-500ms),
                // then tighten to 200ms for steady-state streaming.
                let wait_ms = if self.frame_index <= 3 { 1000 } else { 200 };

                for _ in 0..16 {
                    let event = get_event_with_timeout(&event_gen, wait_ms)?;
                    let ev_type = event.GetType()?;

                    if ev_type == METransformNeedInput.0 as u32 {
                        if !input_sent {
                            self.transform.ProcessInput(0, &sample, 0)?;
                            input_sent = true;
                        } else {
                            self.pending_need_input += 1;
                            break;
                        }
                    } else if ev_type == METransformHaveOutput.0 as u32 {
                        if self.pull_single_output(out, &mut is_key)? && input_sent {
                            break;
                        }
                    }
                }

                if out.is_empty() {
                    self.consecutive_empty += 1;
                    if self.consecutive_empty >= 5 {
                        return Err(anyhow!(
                            "Hardware MFT produced no output after 5 consecutive input frames"
                        ));
                    }
                    Ok(None)
                } else {
                    self.consecutive_empty = 0;
                    strip_leading_aud(out);
                    Ok(Some(is_key || contains_idr_nal(out)))
                }
            } else {
                // Synchronous MFT path
                self.transform.ProcessInput(0, &sample, 0)?;
                let mut is_key = false;
                loop {
                    match self.pull_single_output_sync(out, &mut is_key) {
                        Ok(true) => continue,
                        Ok(false) => break,
                        Err(e) => return Err(e),
                    }
                }
                if out.is_empty() {
                    Ok(None)
                } else {
                    strip_leading_aud(out);
                    Ok(Some(is_key || contains_idr_nal(out)))
                }
            }
        }
    }

    unsafe fn pull_single_output(&self, out: &mut Vec<u8>, is_key: &mut bool) -> Result<bool> {
        let mut out_sample: Option<IMFSample> = None;
        if !self.provides_samples {
            let s = MFCreateSample()?;
            let b = MFCreateMemoryBuffer(self.output_buf_size.max(512 * 1024))?;
            s.AddBuffer(&b)?;
            out_sample = Some(s);
        }

        let mut output_buffers = [MFT_OUTPUT_DATA_BUFFER {
            dwStreamID: 0,
            pSample: std::mem::ManuallyDrop::new(out_sample),
            dwStatus: 0,
            pEvents: std::mem::ManuallyDrop::new(None),
        }];

        let mut status: u32 = 0;
        let hr = self
            .transform
            .ProcessOutput(0, &mut output_buffers, &mut status);

        let [out_buf] = output_buffers;
        let produced = std::mem::ManuallyDrop::into_inner(out_buf.pSample);
        let _events = std::mem::ManuallyDrop::into_inner(out_buf.pEvents);

        match hr {
            Ok(()) => {
                if let Some(s) = produced {
                    if let Ok(cp) = s.GetUINT32(&MF_SAMPLE_EXTENSION_CLEAN_POINT) {
                        if cp != 0 {
                            *is_key = true;
                        }
                    }
                    let buf = s.ConvertToContiguousBuffer()?;
                    let mut p: *mut u8 = ptr::null_mut();
                    let mut cur_len: u32 = 0;
                    buf.Lock(&mut p, None, Some(&mut cur_len))?;
                    if cur_len > 0 && !p.is_null() {
                        out.extend_from_slice(std::slice::from_raw_parts(p, cur_len as usize));
                    }
                    buf.Unlock()?;
                }
                Ok(true)
            }
            Err(e) if e.code() == MF_E_TRANSFORM_STREAM_CHANGE => Ok(false),
            Err(e) if e.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => Ok(false),
            Err(e) => Err(e.into()),
        }
    }

    unsafe fn pull_single_output_sync(&self, out: &mut Vec<u8>, is_key: &mut bool) -> Result<bool> {
        self.pull_single_output(out, is_key)
    }
}

impl Drop for MfH264Encoder {
    fn drop(&mut self) {
        unsafe {
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        }
    }
}

unsafe fn init_single_mft(
    runtime: &Rc<MfRuntime>,
    activate: &IMFActivate,
    name: &str,
    is_hardware: bool,
    width: u32,
    height: u32,
    fps: u32,
    bitrate_bps: u32,
) -> Result<MfH264Encoder> {
    let transform: IMFTransform = activate
        .ActivateObject()
        .map_err(|e| anyhow!("ActivateObject failed: {e}"))?;

    let activation = ActiveTransform(activate.clone());
    let mut is_async = false;
    if let Ok(attrs) = transform.GetAttributes() {
        if let Ok(v) = attrs.GetUINT32(&MF_TRANSFORM_ASYNC) {
            if v != 0 {
                is_async = true;
                attrs.SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)?;
            }
        }
    }

    let event_gen = if is_async {
        Some(transform.cast::<IMFMediaEventGenerator>()?)
    } else {
        None
    };

    // Configure low-latency via ICodecAPI
    let _ = set_codec_api_bool(&transform, &CODECAPI_AV_LOW_LATENCY_MODE, true);
    // Allow the encoder to spend fewer bits on an almost static desktop.
    let _ = set_codec_api_u32(
        &transform,
        &CODECAPI_AVEncCommonRateControlMode,
        eAVEncCommonRateControlMode_LowDelayVBR.0 as u32,
    );
    let _ = set_codec_api_u32(&transform, &CODECAPI_AV_ENC_COMMON_MEAN_BIT_RATE, bitrate_bps);
    let _ = set_codec_api_u32(&transform, &CODECAPI_AV_ENC_MPV_GOP_SIZE, fps.max(1) * 10);

    let out_type = MFCreateMediaType()?;
    out_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
    out_type.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_H264)?;
    out_type.SetUINT32(&MF_MT_AVG_BITRATE, bitrate_bps)?;
    out_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
    out_type.SetUINT64(&MF_MT_FRAME_SIZE, pack_u32_pair(width, height))?;
    out_type.SetUINT64(&MF_MT_FRAME_RATE, pack_u32_pair(fps, 1))?;
    out_type.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack_u32_pair(1, 1))?;
    out_type.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base.0 as u32)?;
    transform
        .SetOutputType(0, &out_type, 0)
        .map_err(|e| anyhow!("SetOutputType(H264) failed: {e}"))?;

    let in_type = MFCreateMediaType()?;
    in_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
    in_type.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
    in_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
    in_type.SetUINT64(&MF_MT_FRAME_SIZE, pack_u32_pair(width, height))?;
    in_type.SetUINT64(&MF_MT_FRAME_RATE, pack_u32_pair(fps, 1))?;
    in_type.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack_u32_pair(1, 1))?;
    transform
        .SetInputType(0, &in_type, 0)
        .map_err(|e| anyhow!("SetInputType(NV12) failed: {e}"))?;

    let out_stream_info = transform.GetOutputStreamInfo(0)?;
    let provides_samples =
        (out_stream_info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32) != 0;

    transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
    transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;

    Ok(MfH264Encoder {
        _activation: activation,
        _runtime: runtime.clone(),
        transform,
        event_gen,
        pending_need_input: 0,
        consecutive_empty: 0,
        width,
        height,
        fps,
        frame_index: 0,
        provides_samples,
        output_buf_size: out_stream_info.cbSize,
        is_hardware,
        adapter_name: name.to_string(),
    })
}

unsafe fn get_event_with_timeout(
    event_gen: &IMFMediaEventGenerator,
    timeout_ms: u64,
) -> Result<windows::Win32::Media::MediaFoundation::IMFMediaEvent> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(timeout_ms);
    loop {
        match event_gen.GetEvent(MEDIA_EVENT_GENERATOR_GET_EVENT_FLAGS(
            MF_EVENT_FLAG_NO_WAIT.0 as u32,
        )) {
            Ok(ev) => return Ok(ev),
            Err(e) if e.code() == MF_E_NO_EVENTS_AVAILABLE => {
                if std::time::Instant::now() >= deadline {
                    return Err(anyhow!(
                        "Hardware MFT timed out after {timeout_ms}ms waiting for event"
                    ));
                }
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            Err(e) => return Err(e.into()),
        }
    }
}

fn pack_u32_pair(hi: u32, lo: u32) -> u64 {
    ((hi as u64) << 32) | (lo as u64)
}

unsafe fn get_friendly_name(activate: &IMFActivate) -> Option<String> {
    use windows::Win32::Media::MediaFoundation::MFT_FRIENDLY_NAME_Attribute;
    let len = activate.GetStringLength(&MFT_FRIENDLY_NAME_Attribute).ok()?;
    let mut buf = vec![0u16; (len + 1) as usize];
    activate
        .GetString(&MFT_FRIENDLY_NAME_Attribute, &mut buf, None)
        .ok()?;
    Some(String::from_utf16_lossy(&buf[..len as usize]))
}

unsafe fn set_codec_api_prop(transform: &IMFTransform, api: &GUID, val: &VARIANT) -> Result<()> {
    let codec: ICodecAPI = transform.cast()?;
    codec.SetValue(api, val)?;
    Ok(())
}

unsafe fn set_codec_api_bool(transform: &IMFTransform, api: &GUID, v: bool) -> Result<()> {
    let pv = VARIANT::from(v);
    set_codec_api_prop(transform, api, &pv)
}

unsafe fn set_codec_api_u32(transform: &IMFTransform, api: &GUID, v: u32) -> Result<()> {
    let pv = VARIANT::from(v);
    set_codec_api_prop(transform, api, &pv)
}

fn strip_leading_aud(data: &mut Vec<u8>) {
    if data.len() > 10
        && data[0] == 0
        && data[1] == 0
        && data[2] == 0
        && data[3] == 1
        && (data[4] & 0x1f) == 9
        && data[6] == 0
        && data[7] == 0
        && data[8] == 0
        && data[9] == 1
    {
        data.drain(0..6);
    }
}

fn contains_idr_nal(data: &[u8]) -> bool {
    let mut i = 0;
    while i + 4 < data.len() {
        let nal_start = if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            Some(i + 3)
        } else if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1 {
            Some(i + 4)
        } else {
            None
        };
        if let Some(pos) = nal_start {
            if pos < data.len() && (data[pos] & 0x1f) == 5 {
                return true;
            }
            i = pos;
        } else {
            i += 1;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rebuild_encoder_on_same_thread() -> Result<()> {
        let mut out = Vec::new();
        for cycle in 0..24 {
            let (width, height) = if cycle % 2 == 0 { (1280, 720) } else { (1920, 1080) };
            let mut enc = MfH264Encoder::new(width, height, 30, 6_000_000, cycle % 4 < 2)?;
            let frame = vec![128; (width * height * 3 / 2) as usize];
            for i in 0..20 {
                if enc.encode_nv12(&frame, i == 0, &mut out)?.is_some() {
                    break;
                }
            }
            assert!(!out.is_empty(), "no output after rebuild {cycle}");
        }
        Ok(())
    }

    #[test]
    fn probe_mf_hw_h264() {
        for prefer_hw in [true, false] {
            let mut enc =
                MfH264Encoder::new(1920, 1080, 60, 10_000_000, prefer_hw).expect("MF init failed");
            println!("Encoder (hw={}): {}", enc.is_hardware, enc.adapter_name);
            let mut nv12 = vec![128u8; 1920 * 1080 * 3 / 2];
            let mut out = Vec::new();
            let t0 = std::time::Instant::now();
            let mut produced = 0;
            for f in 0..20 {
                nv12[f * 100] = (f * 13) as u8;
                let key = enc.encode_nv12(&nv12, f == 0, &mut out).expect("encode failed");
                if key.is_some() {
                    produced += 1;
                }
            }
            let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
            println!(
                "  1920x1080 x20 frames ({produced} produced): total={elapsed_ms:.2}ms -> {:.2}ms/frame (~{:.1} FPS)",
                elapsed_ms / 20.0,
                20_000.0 / elapsed_ms
            );
            assert!(produced > 0);
        }
    }
}
