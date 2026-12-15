#![cfg(target_os = "windows")]

use anyhow::{anyhow, Result};
use tracing::info;
use windows::{
    core::Interface,
    Win32::Graphics::{
        Direct3D::{D3D_DRIVER_TYPE_UNKNOWN, D3D_FEATURE_LEVEL_11_0},
        Direct3D11::{
            D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D,
            D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE,
            D3D11_MAP_READ, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
        },
        Dxgi::{
            Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC},
            CreateDXGIFactory1, IDXGIAdapter1, IDXGIFactory1, IDXGIOutput1,
            IDXGIOutputDuplication, IDXGIResource, DXGI_ERROR_ACCESS_LOST,
            DXGI_ERROR_NOT_FOUND, DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO,
        },
    },
};

pub enum DxgiCaptureStatus {
    NewFrame,
    NoChange,
    AccessLost,
}

pub struct DxgiCapturer {
    _device: ID3D11Device,
    context: ID3D11DeviceContext,
    duplication: IDXGIOutputDuplication,
    staging: ID3D11Texture2D,
    pub width: u32,
    pub height: u32,
}

impl DxgiCapturer {
    pub fn new() -> Result<Self> {
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1()?;

            // Enumerate all adapters and outputs so multi-GPU (iGPU + NVIDIA/AMD) laptops
            // and desktops always find the adapter actually driving the primary display.
            let mut chosen: Option<(IDXGIAdapter1, IDXGIOutput1)> = None;
            let mut fallback: Option<(IDXGIAdapter1, IDXGIOutput1)> = None;

            let mut adapter_idx = 0u32;
            loop {
                let adapter = match factory.EnumAdapters1(adapter_idx) {
                    Ok(a) => a,
                    Err(e) if e.code() == DXGI_ERROR_NOT_FOUND => break,
                    Err(_) => break,
                };
                adapter_idx += 1;

                let mut output_idx = 0u32;
                loop {
                    let output = match adapter.EnumOutputs(output_idx) {
                        Ok(o) => o,
                        Err(e) if e.code() == DXGI_ERROR_NOT_FOUND => break,
                        Err(_) => break,
                    };
                    output_idx += 1;

                    let desc = match output.GetDesc() {
                        Ok(d) => d,
                        Err(_) => continue,
                    };
                    if !desc.AttachedToDesktop.as_bool() {
                        continue;
                    }
                    let Ok(output1) = output.cast::<IDXGIOutput1>() else {
                        continue;
                    };

                    let is_primary = desc.DesktopCoordinates.left == 0 && desc.DesktopCoordinates.top == 0;
                    if is_primary {
                        chosen = Some((adapter.clone(), output1));
                        break;
                    } else if fallback.is_none() {
                        fallback = Some((adapter.clone(), output1));
                    }
                }
                if chosen.is_some() {
                    break;
                }
            }

            let (adapter, output1) = chosen
                .or(fallback)
                .ok_or_else(|| anyhow!("no attached DXGI display output found"))?;

            let mut device: Option<ID3D11Device> = None;
            let mut context: Option<ID3D11DeviceContext> = None;
            let feature_levels = [D3D_FEATURE_LEVEL_11_0];

            // When passing an explicit adapter, driver type must be D3D_DRIVER_TYPE_UNKNOWN.
            D3D11CreateDevice(
                &adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                None,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                Some(&feature_levels),
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )?;

            let device = device.ok_or_else(|| anyhow!("D3D11CreateDevice returned no device"))?;
            let context = context.ok_or_else(|| anyhow!("D3D11CreateDevice returned no context"))?;
            let duplication = output1.DuplicateOutput(&device)?;

            let dup_desc = duplication.GetDesc();
            let width = dup_desc.ModeDesc.Width;
            let height = dup_desc.ModeDesc.Height;
            if width == 0 || height == 0 {
                return Err(anyhow!("DXGI output reported zero dimensions"));
            }

            let tex_desc = D3D11_TEXTURE2D_DESC {
                Width: width,
                Height: height,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                Usage: D3D11_USAGE_STAGING,
                BindFlags: 0,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                MiscFlags: 0,
            };

            let mut staging: Option<ID3D11Texture2D> = None;
            device.CreateTexture2D(&tex_desc, None, Some(&mut staging))?;
            let staging = staging.ok_or_else(|| anyhow!("CreateTexture2D failed"))?;

            info!("DXGI Desktop Duplication ready on primary output ({width}x{height})");

            Ok(Self {
                _device: device,
                context,
                duplication,
                staging,
                width,
                height,
            })
        }
    }

    pub fn capture_next_into(&mut self, timeout_ms: u32, dst: &mut Vec<u8>) -> Result<DxgiCaptureStatus> {
        unsafe {
            let mut frame_info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut resource: Option<IDXGIResource> = None;

            match self
                .duplication
                .AcquireNextFrame(timeout_ms, &mut frame_info, &mut resource)
            {
                Ok(()) => {}
                Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => {
                    return Ok(DxgiCaptureStatus::NoChange);
                }
                Err(e) if e.code() == DXGI_ERROR_ACCESS_LOST => {
                    return Ok(DxgiCaptureStatus::AccessLost);
                }
                Err(e) => return Err(e.into()),
            }

            // When only the hardware cursor changed without a desktop redraw,
            // LastPresentTime is 0 and the surface does not contain a new desktop image.
            if frame_info.LastPresentTime == 0 {
                let _ = self.duplication.ReleaseFrame();
                return Ok(DxgiCaptureStatus::NoChange);
            }

            let copy_res: Result<()> = (|| {
                let res = resource.ok_or_else(|| anyhow!("missing DXGI frame resource"))?;
                let src_tex: ID3D11Texture2D = res.cast()?;
                self.context.CopyResource(&self.staging, &src_tex);

                let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
                self.context
                    .Map(&self.staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;

                let row_bytes = (self.width as usize) * 4;
                let total_bytes = row_bytes * (self.height as usize);
                dst.resize(total_bytes, 0);
                let pitch = mapped.RowPitch as usize;
                let src_ptr = mapped.pData as *const u8;

                if pitch == row_bytes {
                    std::ptr::copy_nonoverlapping(src_ptr, dst.as_mut_ptr(), total_bytes);
                } else {
                    for y in 0..(self.height as usize) {
                        let s = src_ptr.add(y * pitch);
                        let d = dst.as_mut_ptr().add(y * row_bytes);
                        std::ptr::copy_nonoverlapping(s, d, row_bytes);
                    }
                }

                self.context.Unmap(&self.staging, 0);
                Ok(())
            })();

            let _ = self.duplication.ReleaseFrame();
            copy_res?;
            Ok(DxgiCaptureStatus::NewFrame)
        }
    }
}
