use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
pub struct ServiceStatusDto {
    pub supported: bool,
    pub installed: bool,
    pub running: bool,
}

#[cfg(target_os = "windows")]
mod imp {
    use super::ServiceStatusDto;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::process::CommandExt;
    use std::process::Command;
    use std::ptr;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::Duration;
    use windows::{
        core::{PCWSTR, PWSTR},
        Win32::{
            Foundation::{CloseHandle, HANDLE, WAIT_OBJECT_0},
            Security::{
                DuplicateTokenEx, SecurityIdentification, SetTokenInformation, TokenPrimary,
                TokenSessionId, TOKEN_ALL_ACCESS,
            },
            System::{
                RemoteDesktop::WTSGetActiveConsoleSessionId,
                Services::{
                    RegisterServiceCtrlHandlerExW, SetServiceStatus,
                    StartServiceCtrlDispatcherW, SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP,
                    SERVICE_CONTROL_SHUTDOWN, SERVICE_CONTROL_STOP, SERVICE_RUNNING,
                    SERVICE_START_PENDING, SERVICE_STATUS, SERVICE_STATUS_HANDLE,
                    SERVICE_STOPPED, SERVICE_STOP_PENDING, SERVICE_TABLE_ENTRYW,
                    SERVICE_WIN32_OWN_PROCESS,
                },
                Threading::{
                    CreateProcessAsUserW, GetCurrentProcess, OpenProcessToken,
                    TerminateProcess, WaitForSingleObject, CREATE_NO_WINDOW,
                    PROCESS_INFORMATION, STARTUPINFOW,
                },
            },
            UI::{
                Shell::ShellExecuteW,
                WindowsAndMessaging::SW_HIDE,
            },
        },
    };

    pub const SERVICE_NAME: &str = "RemoteDeskService";
    const NO_WIN: u32 = 0x0800_0000;

    static STOP_SERVICE: AtomicBool = AtomicBool::new(false);
    static mut STATUS_HANDLE: SERVICE_STATUS_HANDLE = SERVICE_STATUS_HANDLE(ptr::null_mut());

    fn wide_null(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    }

    pub fn query_status() -> ServiceStatusDto {
        let out = Command::new("sc")
            .args(["query", SERVICE_NAME])
            .creation_flags(NO_WIN)
            .output();

        let Ok(out) = out else {
            return ServiceStatusDto {
                supported: true,
                installed: false,
                running: false,
            };
        };

        if !out.status.success() {
            return ServiceStatusDto {
                supported: true,
                installed: false,
                running: false,
            };
        }

        let text = String::from_utf8_lossy(&out.stdout);
        let running = text.contains("RUNNING") || text.contains(": 4 ");
        ServiceStatusDto {
            supported: true,
            installed: true,
            running,
        }
    }

    /// Triggers a UAC-elevated invocation of `remote-client.exe --install-service` or `--uninstall-service`.
    pub fn request_elevated_action(arg: &str) -> Result<(), String> {
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let verb = wide_null("runas");
        let file = wide_null(&exe.display().to_string());
        let params = wide_null(arg);

        let res = unsafe {
            ShellExecuteW(
                None,
                PCWSTR(verb.as_ptr()),
                PCWSTR(file.as_ptr()),
                PCWSTR(params.as_ptr()),
                PCWSTR::null(),
                SW_HIDE,
            )
        };

        if (res.0 as isize) <= 32 {
            return Err("管理员授权被取消或启动失败".to_string());
        }
        Ok(())
    }

    /// Executed inside the UAC-elevated helper process (`--install-service`).
    pub fn install_service_elevated() -> Result<(), String> {
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let bin_path = format!("\"{}\" --service", exe.display());

        // Stop & delete existing service if present so reinstall is idempotent.
        let _ = Command::new("sc")
            .args(["stop", SERVICE_NAME])
            .creation_flags(NO_WIN)
            .output();
        std::thread::sleep(Duration::from_millis(400));
        let _ = Command::new("sc")
            .args(["delete", SERVICE_NAME])
            .creation_flags(NO_WIN)
            .output();
        std::thread::sleep(Duration::from_millis(400));

        let create = Command::new("sc")
            .args([
                "create",
                SERVICE_NAME,
                "binPath=",
                &bin_path,
                "start=",
                "auto",
                "DisplayName=",
                "RemoteDesk Unattended Service",
            ])
            .creation_flags(NO_WIN)
            .output()
            .map_err(|e| e.to_string())?;

        if !create.status.success() {
            return Err(format!(
                "创建系统服务失败: {}",
                String::from_utf8_lossy(&create.stdout)
            ));
        }

        let _ = Command::new("sc")
            .args([
                "description",
                SERVICE_NAME,
                "RemoteDesk 无人值守后台服务，支持重启锁屏界面远程连接与 UAC 控制",
            ])
            .creation_flags(NO_WIN)
            .output();

        // Auto-restart service on failure
        let _ = Command::new("sc")
            .args([
                "failure",
                SERVICE_NAME,
                "reset=",
                "60",
                "actions=",
                "restart/3000/restart/5000/restart/10000",
            ])
            .creation_flags(NO_WIN)
            .output();

        let start = Command::new("sc")
            .args(["start", SERVICE_NAME])
            .creation_flags(NO_WIN)
            .output()
            .map_err(|e| e.to_string())?;

        if !start.status.success() {
            return Err(format!(
                "启动系统服务失败: {}",
                String::from_utf8_lossy(&start.stdout)
            ));
        }
        Ok(())
    }

    /// Executed inside the UAC-elevated helper process (`--start-service`).
    pub fn start_service_elevated() -> Result<(), String> {
        let start = Command::new("sc")
            .args(["start", SERVICE_NAME])
            .creation_flags(NO_WIN)
            .output()
            .map_err(|e| e.to_string())?;
        if !start.status.success() {
            return Err(format!(
                "启动系统服务失败: {}",
                String::from_utf8_lossy(&start.stdout)
            ));
        }
        Ok(())
    }

    /// Executed inside the UAC-elevated helper process (`--uninstall-service`).
    pub fn uninstall_service_elevated() -> Result<(), String> {
        let _ = Command::new("sc")
            .args(["stop", SERVICE_NAME])
            .creation_flags(NO_WIN)
            .output();
        std::thread::sleep(Duration::from_millis(500));
        let _ = Command::new("sc")
            .args(["delete", SERVICE_NAME])
            .creation_flags(NO_WIN)
            .output();
        Ok(())
    }

    /// Entrypoint when launched by Windows Service Control Manager (`--service`).
    pub fn run_windows_service_dispatcher() {
        let mut name = wide_null(SERVICE_NAME);
        let table = [
            SERVICE_TABLE_ENTRYW {
                lpServiceName: PWSTR(name.as_mut_ptr()),
                lpServiceProc: Some(service_main),
            },
            SERVICE_TABLE_ENTRYW {
                lpServiceName: PWSTR::null(),
                lpServiceProc: None,
            },
        ];
        unsafe {
            let _ = StartServiceCtrlDispatcherW(table.as_ptr());
        }
    }

    unsafe fn set_status(state: u32, controls: u32) {
        let status = SERVICE_STATUS {
            dwServiceType: SERVICE_WIN32_OWN_PROCESS,
            dwCurrentState: windows::Win32::System::Services::SERVICE_STATUS_CURRENT_STATE(state),
            dwControlsAccepted: controls,
            dwWin32ExitCode: 0,
            dwServiceSpecificExitCode: 0,
            dwCheckPoint: 0,
            dwWaitHint: 2000,
        };
        let _ = SetServiceStatus(STATUS_HANDLE, &status);
    }

    unsafe extern "system" fn service_ctrl_handler(
        control: u32,
        _event_type: u32,
        _event_data: *mut std::ffi::c_void,
        _context: *mut std::ffi::c_void,
    ) -> u32 {
        match control {
            SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => {
                STOP_SERVICE.store(true, Ordering::SeqCst);
                set_status(SERVICE_STOP_PENDING.0, 0);
                0
            }
            _ => 0,
        }
    }

    unsafe extern "system" fn service_main(_argc: u32, _argv: *mut PWSTR) {
        let name = wide_null(SERVICE_NAME);
        let Ok(handle) =
            RegisterServiceCtrlHandlerExW(PCWSTR(name.as_ptr()), Some(service_ctrl_handler), None)
        else {
            return;
        };
        STATUS_HANDLE = handle;
        set_status(SERVICE_START_PENDING.0, 0);
        set_status(
            SERVICE_RUNNING.0,
            SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN,
        );

        let mut active_child: Option<(HANDLE, u32)> = None;

        while !STOP_SERVICE.load(Ordering::SeqCst) {
            let console_session = WTSGetActiveConsoleSessionId();
            if console_session != 0xFFFF_FFFF {
                let need_spawn = match active_child {
                    None => true,
                    Some((proc_h, sess_id)) => {
                        if sess_id != console_session {
                            let _ = TerminateProcess(proc_h, 0);
                            let _ = CloseHandle(proc_h);
                            active_child = None;
                            true
                        } else {
                            let wait = WaitForSingleObject(proc_h, 0);
                            if wait == WAIT_OBJECT_0 {
                                let _ = CloseHandle(proc_h);
                                active_child = None;
                                true
                            } else {
                                false
                            }
                        }
                    }
                };

                if need_spawn {
                    if let Ok(proc_h) = spawn_daemon_in_session(console_session) {
                        active_child = Some((proc_h, console_session));
                    }
                }
            }

            std::thread::sleep(Duration::from_millis(1200));
        }

        if let Some((proc_h, _)) = active_child {
            let _ = TerminateProcess(proc_h, 0);
            let _ = CloseHandle(proc_h);
        }

        set_status(SERVICE_STOPPED.0, 0);
    }

    unsafe fn spawn_daemon_in_session(session_id: u32) -> Result<HANDLE, String> {
        let mut cur_token = HANDLE::default();
        OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, &mut cur_token)
            .map_err(|e| e.to_string())?;

        let mut dup_token = HANDLE::default();
        let dup_res = DuplicateTokenEx(
            cur_token,
            TOKEN_ALL_ACCESS,
            None,
            SecurityIdentification,
            TokenPrimary,
            &mut dup_token,
        );
        let _ = CloseHandle(cur_token);
        dup_res.map_err(|e| e.to_string())?;

        let set_res = SetTokenInformation(
            dup_token,
            TokenSessionId,
            (&session_id as *const u32).cast(),
            std::mem::size_of::<u32>() as u32,
        );
        if let Err(e) = set_res {
            let _ = CloseHandle(dup_token);
            return Err(e.to_string());
        }

        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let mut cmd_line = wide_null(&format!("\"{}\" --host-daemon", exe.display()));
        let mut desktop = wide_null("winsta0\\default");

        let si = STARTUPINFOW {
            cb: std::mem::size_of::<STARTUPINFOW>() as u32,
            lpDesktop: PWSTR(desktop.as_mut_ptr()),
            ..Default::default()
        };
        let mut pi = PROCESS_INFORMATION::default();

        let create_res = CreateProcessAsUserW(
            dup_token,
            PCWSTR::null(),
            PWSTR(cmd_line.as_mut_ptr()),
            None,
            None,
            false,
            CREATE_NO_WINDOW,
            None,
            PCWSTR::null(),
            &si,
            &mut pi,
        );
        let _ = CloseHandle(dup_token);
        create_res.map_err(|e| e.to_string())?;

        let _ = CloseHandle(pi.hThread);
        Ok(pi.hProcess)
    }
}

#[cfg(not(target_os = "windows"))]
mod imp {
    use super::ServiceStatusDto;

    pub fn query_status() -> ServiceStatusDto {
        ServiceStatusDto {
            supported: false,
            installed: false,
            running: false,
        }
    }

    pub fn request_elevated_action(_arg: &str) -> Result<(), String> {
        Err("系统服务模式仅支持 Windows".to_string())
    }

    pub fn install_service_elevated() -> Result<(), String> {
        Ok(())
    }

    pub fn start_service_elevated() -> Result<(), String> {
        Ok(())
    }

    pub fn uninstall_service_elevated() -> Result<(), String> {
        Ok(())
    }

    pub fn run_windows_service_dispatcher() {}
}

pub fn query_service_status() -> ServiceStatusDto {
    imp::query_status()
}

pub fn request_install_service() -> Result<(), String> {
    imp::request_elevated_action("--install-service")
}

pub fn request_start_service() -> Result<(), String> {
    imp::request_elevated_action("--start-service")
}

pub fn request_uninstall_service() -> Result<(), String> {
    imp::request_elevated_action("--uninstall-service")
}

pub fn install_service_elevated() -> Result<(), String> {
    imp::install_service_elevated()
}

pub fn start_service_elevated() -> Result<(), String> {
    imp::start_service_elevated()
}

pub fn uninstall_service_elevated() -> Result<(), String> {
    imp::uninstall_service_elevated()
}

pub fn run_windows_service_dispatcher() {
    imp::run_windows_service_dispatcher()
}
