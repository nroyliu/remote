import React, { useEffect, useRef, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";
import {
  IconArrowRight,
  IconClock,
  IconCopy,
  IconEdit,
  IconEye,
  IconEyeOff,
  IconGlobe,
  IconKey,
  IconLogout,
  IconMonitor,
  IconMouse,
  IconRadar,
  IconRefresh,
  IconSliders,
  IconShield,
  IconTerminal,
  IconUser,
  IconX,
} from "./Icons";
import { RemoteSessionView } from "./RemoteSessionView";
import { PENDING_TARGET_KEY, ScreenWall } from "./ScreenWall";
import { Titlebar } from "./Titlebar";
import {
  DeviceList, deviceLists, parseDestination, passwordFor, useDevicePins,
  type DeviceEntry, type DeviceTarget, type RecentConnection,
} from "./Devices";
import {
  AccountDevice,
  AppStatus,
  LanPeer,
  SessionTarget,
  formatDeviceId,
  normalizeHttpBase,
  normalizeWsBase,
} from "./types";

type NavPage = "home" | "wall" | "devices" | "history" | "server" | "logs" | "account";

const navigation = [
  { page: "home", label: "远程控制", Icon: IconMonitor },
  { page: "devices", label: "全部设备", Icon: IconGlobe },
  { page: "history", label: "最近连接", Icon: IconClock },
  { page: "logs", label: "运行日志", Icon: IconTerminal },
  { page: "server", label: "设置", Icon: IconSliders },
] as const;

const SAVED_PWDS_KEY = "remotedesk_saved_passwords_v1";
const RECENT_CONNS_KEY = "remotedesk_recent_connections_v1";

interface MacPermissions {
  is_macos: boolean;
  screen_recording: boolean;
  accessibility: boolean;
}

const MAC_PERMISSION_ITEMS = [
  { key: "screen_recording", kind: "screen", name: "屏幕录制", description: "允许对方查看本机屏幕" },
  { key: "accessibility", kind: "accessibility", name: "辅助功能", description: "允许对方操作鼠标和键盘" },
] as const;

interface ServiceStatus {
  supported: boolean;
  installed: boolean;
  running: boolean;
}

function loadRecentConnections(): RecentConnection[] {
  try {
    const raw = localStorage.getItem(RECENT_CONNS_KEY);
    if (!raw) return [];
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

function persistRecentConnections(list: RecentConnection[]) {
  try {
    localStorage.setItem(RECENT_CONNS_KEY, JSON.stringify(list.slice(0, 12)));
  } catch {
    // ignore
  }
}

function loadSavedPasswords(): Record<string, string> {
  try {
    const raw = localStorage.getItem(SAVED_PWDS_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw);
    return typeof parsed === "object" && parsed ? parsed : {};
  } catch {
    return {};
  }
}

function persistSavedPasswords(map: Record<string, string>) {
  try {
    localStorage.setItem(SAVED_PWDS_KEY, JSON.stringify(map));
  } catch {
    // ignore quota errors
  }
}

export default function App({ wallWindow = false }: { wallWindow?: boolean }) {
  const [nativeFrame, setNativeFrame] = useState(isTauri);
  const [status, setStatus] = useState<AppStatus | null>(null);
  const [lanPeers, setLanPeers] = useState<LanPeer[]>([]);
  const [page, setPage] = useState<NavPage>(wallWindow ? "wall" : "home");
  const [activeSession, setActiveSession] = useState<SessionTarget | null>(null);
  const wallConnectRef = useRef(false);

  // Local password UI
  const [showPwd, setShowPwd] = useState(false);
  const [editingPwd, setEditingPwd] = useState(false);
  const [customPwd, setCustomPwd] = useState("");
  const [toast, setToast] = useState("");

  const [addressInput, setAddressInput] = useState("");
  const [typedPassword, setTypedPassword] = useState<string | null>(null);
  const destination = parseDestination(addressInput);
  const [scanningLan, setScanningLan] = useState(false);

  // Peer / recent click modal
  const [modalTarget, setModalTarget] = useState<DeviceTarget | null>(null);
  const [modalPwd, setModalPwd] = useState("");
  const [rememberModalPwd, setRememberModalPwd] = useState(true);
  const [savedPwds, setSavedPwds] = useState<Record<string, string>>(() => loadSavedPasswords());
  const [recentConns, setRecentConns] = useState<RecentConnection[]>(() => loadRecentConnections());
  useEffect(() => {
    const syncDevices = (event: StorageEvent) => {
      if (event.key === RECENT_CONNS_KEY) setRecentConns(loadRecentConnections());
      if (event.key === SAVED_PWDS_KEY) setSavedPwds(loadSavedPasswords());
    };
    window.addEventListener("storage", syncDevices);
    return () => window.removeEventListener("storage", syncDevices);
  }, []);
  const [deviceTab, setDeviceTab] = useState<"lan" | "recent">(recentConns.length ? "recent" : "lan");
  const listRef = useRef<HTMLElement>(null);
  const scrollPositions = useRef({ recent: 0, lan: 0 });
  const selectDeviceTab = (tab: "lan" | "recent") => {
    if (listRef.current) scrollPositions.current[deviceTab] = listRef.current.scrollTop;
    setDeviceTab(tab);
  };
  React.useLayoutEffect(() => {
    if (page === "home" && listRef.current) listRef.current.scrollTop = scrollPositions.current[deviceTab];
  }, [page, deviceTab, activeSession]);
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    target: DeviceEntry;
    recentId?: string;
    hasSavedPwd: boolean;
  } | null>(null);

  // Relay server settings
  const [relayEnabled, setRelayEnabled] = useState(false);
  const [relayUrl, setRelayUrl] = useState("");
  const [relayKey, setRelayKey] = useState("");
  const [relayTestMsg, setRelayTestMsg] = useState("");

  // Account & My Devices
  const [myDevices, setMyDevices] = useState<AccountDevice[]>([]);
  const [loadingDevices, setLoadingDevices] = useState(false);
  const [authModalOpen, setAuthModalOpen] = useState(false);
  const [authTab, setAuthTab] = useState<"login" | "register">("login");
  const [authUsername, setAuthUsername] = useState("");
  const [authEmail, setAuthEmail] = useState("");
  const [authCode, setAuthCode] = useState("");
  const [authPassword, setAuthPassword] = useState("");
  const [authBusy, setAuthBusy] = useState(false);
  const [sendingCode, setSendingCode] = useState(false);
  const [codeCooldown, setCodeCooldown] = useState(0);
  const [authErr, setAuthErr] = useState("");
  const [authInfo, setAuthInfo] = useState("");
  const [aliasTarget, setAliasTarget] = useState<AccountDevice | null>(null);
  const [aliasInput, setAliasInput] = useState("");
  const [acctCtxMenu, setAcctCtxMenu] = useState<{
    x: number;
    y: number;
    device: AccountDevice;
  } | null>(null);

  // Live logs
  const [logs, setLogs] = useState<string[]>([]);
  const [autoScrollLogs, setAutoScrollLogs] = useState(true);
  const logEndRef = useRef<HTMLDivElement | null>(null);
  const [macPerms, setMacPerms] = useState<MacPermissions | null>(null);
  const [svcStatus, setSvcStatus] = useState<ServiceStatus | null>(null);
  const [svcBusy, setSvcBusy] = useState(false);

  const showToast = (msg: string) => {
    setToast(msg);
    window.setTimeout(() => setToast((cur) => (cur === msg ? "" : cur)), 2000);
  };

  const lists = deviceLists(lanPeers, myDevices, recentConns, savedPwds, status?.device_id);
  const pins = useDevicePins(lists, showToast, () => listRef.current?.scrollTo(0, 0));
  const knownPeer = destination?.mode === "lan" ? lists.lan.find(peer => peer.address === destination.address) : undefined;
  const cachedPassword = knownPeer ? passwordFor(knownPeer, savedPwds, recentConns) : destination && savedPwds[destination.address];
  const passwordInput = typedPassword ?? cachedPassword ?? "";

  const refreshStatus = async () => {
    try {
      setStatus(await invoke<AppStatus>("get_status"));
    } catch {
      // ignore
    }
  };

  useEffect(() => {
    if (page !== "home" && page !== "devices" && page !== "history" && page !== "wall") return;
    let disposed = false;
    let pending = false;
    const refresh = async (discover: boolean) => {
      if (document.hidden || pending || disposed) return;
      pending = true;
      try {
        const peers = await invoke<LanPeer[]>("get_lan_peers", { discover });
        if (!disposed) setLanPeers(peers);
      } catch {
        // Keep the previous list until the next refresh.
      } finally {
        pending = false;
      }
    };
    const discover = () => void refresh(true);
    void refresh(false).then(discover);
    const timer = window.setInterval(discover, 4000);
    window.addEventListener("focus", discover);
    document.addEventListener("visibilitychange", discover);
    return () => {
      disposed = true;
      window.clearInterval(timer);
      window.removeEventListener("focus", discover);
      document.removeEventListener("visibilitychange", discover);
    };
  }, [page]);

  const refreshMacPerms = async () => {
    try {
      setMacPerms(await invoke<MacPermissions>("check_macos_permissions"));
    } catch {
      // ignore
    }
  };

  const refreshSvcStatus = async () => {
    try {
      setSvcStatus(await invoke<ServiceStatus>("get_service_status"));
    } catch {
      // ignore
    }
  };

  useEffect(() => {
    if (isTauri()) {
      getCurrentWindow().isDecorated().then(setNativeFrame).catch(() => setNativeFrame(false));
    }
    (async () => {
      try {
        const s = await invoke<AppStatus>("get_status");
        setStatus(s);
        setRelayEnabled(s.relay_enabled);
        setRelayUrl(s.relay_url);
        setRelayKey(s.relay_key);
      } catch {
        // ignore
      }
    })();

    void refreshMacPerms();
    void refreshSvcStatus();
    const onFocus = () => {
      void refreshMacPerms();
      void refreshSvcStatus();
    };
    window.addEventListener("focus", onFocus);
    const timer = window.setInterval(() => {
      refreshStatus();
    }, 2500);
    return () => {
      window.clearInterval(timer);
      window.removeEventListener("focus", onFocus);
    };
  }, []);

  useEffect(() => {
    if (!ctxMenu && !acctCtxMenu) return;
    const close = () => {
      setCtxMenu(null);
      setAcctCtxMenu(null);
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setCtxMenu(null);
        setAcctCtxMenu(null);
      }
    };
    window.addEventListener("click", close);
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("click", close);
      window.removeEventListener("keydown", onKey);
    };
  }, [ctxMenu, acctCtxMenu]);

  const refreshMyDevices = async (overrideUrl?: string, overrideToken?: string) => {
    const baseUrl = (overrideUrl ?? status?.relay_url ?? "").trim();
    const token = (overrideToken ?? status?.account_token ?? "").trim();
    if (!baseUrl || !token) {
      setMyDevices([]);
      return;
    }
    setLoadingDevices(true);
    try {
      const res = await fetch(`${normalizeHttpBase(baseUrl)}/api/devices`, {
        headers: { Authorization: `Bearer ${token}` },
      });
      if (res.status === 401) {
        const next = await invoke<AppStatus>("set_account_session", { token: "", username: "" });
        setStatus(next);
        setMyDevices([]);
        showToast("账号登录已过期，请重新登录");
        return;
      }
      if (res.ok) {
        const data = await res.json();
        setMyDevices(Array.isArray(data.devices) ? data.devices : []);
      }
    } catch {
      // ignore transient network errors
    } finally {
      setLoadingDevices(false);
    }
  };

  useEffect(() => {
    if (!status?.relay_url || !status?.account_token) {
      setMyDevices([]);
      return;
    }
    void refreshMyDevices(status.relay_url, status.account_token);
    if (page !== "devices" && page !== "home" && page !== "history" && page !== "wall") return;
    const timer = window.setInterval(() => {
      void refreshMyDevices(status.relay_url, status.account_token);
    }, 5000);
    return () => window.clearInterval(timer);
  }, [page, status?.relay_url, status?.account_token]);

  useEffect(() => {
    if (codeCooldown <= 0) return;
    const t = window.setTimeout(() => setCodeCooldown((v) => Math.max(0, v - 1)), 1000);
    return () => window.clearTimeout(t);
  }, [codeCooldown]);

  const handleSendEmailCode = async () => {
    const baseUrl = (status?.relay_url || relayUrl).trim();
    if (!baseUrl) {
      setAuthErr("请先在「设置」中配置公网服务端地址");
      return;
    }
    if (!authEmail.trim() || !authEmail.includes("@")) {
      setAuthErr("请先输入有效的邮箱地址");
      return;
    }
    setSendingCode(true);
    setAuthErr("");
    setAuthInfo("");
    try {
      const res = await fetch(`${normalizeHttpBase(baseUrl)}/api/auth/send-code`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          email: authEmail.trim(),
          server_key: (status?.relay_key || relayKey).trim() || undefined,
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok) {
        setAuthErr(data.message || `发送验证码失败 (${res.status})`);
        return;
      }
      setAuthInfo(data.message || "验证码已发送至邮箱，10 分钟内有效");
      setCodeCooldown(60);
    } catch {
      setAuthErr("无法连接到公网服务端，请检查地址与网络");
    } finally {
      setSendingCode(false);
    }
  };

  const handleAuthSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    const baseUrl = (status?.relay_url || relayUrl).trim();
    if (!baseUrl) {
      setAuthErr("请先在「设置」中配置公网服务端地址");
      return;
    }
    if (!authUsername.trim() || !authPassword) {
      setAuthErr("请输入用户名和密码");
      return;
    }
    if (authTab === "register" && (!authEmail.trim() || !authCode.trim())) {
      setAuthErr("请填写注册邮箱并输入 6 位邮箱验证码");
      return;
    }
    setAuthBusy(true);
    setAuthErr("");
    setAuthInfo("");
    try {
      const endpoint = authTab === "register" ? "/api/auth/register" : "/api/auth/login";
      const payload =
        authTab === "register"
          ? {
              username: authUsername.trim(),
              email: authEmail.trim(),
              code: authCode.trim(),
              password: authPassword,
              server_key: (status?.relay_key || relayKey).trim() || undefined,
            }
          : {
              username: authUsername.trim(),
              password: authPassword,
              server_key: (status?.relay_key || relayKey).trim() || undefined,
            };
      const res = await fetch(`${normalizeHttpBase(baseUrl)}${endpoint}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok || !data.token) {
        setAuthErr(data.message || `操作失败 (${res.status})`);
        return;
      }
      const next = await invoke<AppStatus>("set_account_session", {
        token: data.token,
        username: data.user?.username || authUsername.trim(),
      });
      setStatus(next);
      setAuthModalOpen(false);
      setAuthPassword("");
      setAuthCode("");
      showToast(
        authTab === "register"
          ? `注册并登录成功：${next.account_username}，本机正在自动绑定`
          : `已登录：${next.account_username}，本机已绑定到该账号`
      );
      void refreshMyDevices(next.relay_url, next.account_token);
      window.setTimeout(() => {
        void refreshMyDevices(next.relay_url, next.account_token);
      }, 1500);
    } catch {
      setAuthErr("无法连接到公网服务端，请检查地址与网络");
    } finally {
      setAuthBusy(false);
    }
  };

  const handleLogout = async () => {
    const baseUrl = (status?.relay_url || "").trim();
    const token = (status?.account_token || "").trim();
    const selfId = status?.device_id || "";
    if (baseUrl && token && selfId) {
      try {
        await fetch(`${normalizeHttpBase(baseUrl)}/api/devices/${encodeURIComponent(selfId)}`, {
          method: "DELETE",
          headers: { Authorization: `Bearer ${token}` },
        });
      } catch {
        // proceed with local logout even if offline
      }
    }
    try {
      const next = await invoke<AppStatus>("set_account_session", { token: "", username: "" });
      setStatus(next);
      setMyDevices([]);
      showToast("已退出账号并解绑本机");
    } catch {
      // ignore
    }
  };

  const handleTrustedConnect = async (dev: AccountDevice) => {
    if (!status?.relay_url || !status?.account_token) {
      wallConnectRef.current = false;
      return;
    }
    if (!dev.online) {
      showToast("该设备当前离线");
      wallConnectRef.current = false;
      return;
    }
    try {
      const res = await fetch(
        `${normalizeHttpBase(status.relay_url)}/api/devices/${encodeURIComponent(dev.device_id)}/ticket`,
        {
          method: "POST",
          headers: { Authorization: `Bearer ${status.account_token}` },
        }
      );
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.ok || !data.ticket) {
        showToast(data.message || "获取免密授权票据失败");
        wallConnectRef.current = false;
        return;
      }
      const wsBase = normalizeWsBase(status.relay_url);
      const qs = new URLSearchParams({ target: dev.device_id, ticket: data.ticket });
      if (status.relay_key.trim()) {
        qs.set("server_key", status.relay_key.trim());
      }
      recordRecentConnection({
        mode: "relay", address: dev.device_id, deviceId: dev.device_id,
        label: dev.alias || dev.device_name, os: dev.os,
      });
      void openRemoteWindow({
        mode: "relay",
        label: dev.alias || dev.device_name,
        wsUrl: `${wsBase}/ws/viewer?${qs.toString()}`,
        authMode: "trusted",
        password: "",
        requesterName: status.device_name,
      }, dev.device_id);
    } catch {
      showToast("请求免密连接失败，请检查网络");
      wallConnectRef.current = false;
    }
  };

  const handleSaveAlias = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!aliasTarget || !status?.relay_url || !status?.account_token) return;
    try {
      const res = await fetch(
        `${normalizeHttpBase(status.relay_url)}/api/devices/${encodeURIComponent(aliasTarget.device_id)}/alias`,
        {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: `Bearer ${status.account_token}`,
          },
          body: JSON.stringify({ alias: aliasInput.trim() || null }),
        }
      );
      if (res.ok) {
        showToast("已更新设备备注");
        setAliasTarget(null);
        void refreshMyDevices();
      }
    } catch {
      showToast("更新备注失败");
    }
  };

  const handleUnbindDevice = async (dev: AccountDevice) => {
    if (!status?.relay_url || !status?.account_token) return;
    try {
      const res = await fetch(
        `${normalizeHttpBase(status.relay_url)}/api/devices/${encodeURIComponent(dev.device_id)}`,
        {
          method: "DELETE",
          headers: { Authorization: `Bearer ${status.account_token}` },
        }
      );
      if (res.ok) {
        showToast(`已解绑设备 ${dev.alias || dev.device_name}`);
        void refreshMyDevices();
      }
    } catch {
      showToast("解绑失败");
    }
  };

  useEffect(() => {
    if (page !== "logs") return;
    const fetchLogs = async () => {
      try {
        const lines = await invoke<string[]>("get_logs");
        setLogs(lines);
      } catch {
        // ignore
      }
    };
    fetchLogs();
    const timer = window.setInterval(fetchLogs, 1000);
    return () => window.clearInterval(timer);
  }, [page]);

  useEffect(() => {
    if (page === "logs" && autoScrollLogs) {
      logEndRef.current?.scrollIntoView({ behavior: "auto" });
    }
  }, [logs, page, autoScrollLogs]);

  const copyText = (text: string, label: string) => {
    navigator.clipboard.writeText(text).catch(() => {});
    showToast(`已复制${label}`);
  };

  const handleToggleAllow = async () => {
    if (!status) return;
    const next = await invoke<AppStatus>("set_allow_control", { allow: !status.allow_control });
    setStatus(next);
    showToast(next.allow_control ? "已开启允许被控" : "已暂停允许被控");
  };

  const handleToggleLocalPriority = async () => {
    if (!status) return;
    const next = await invoke<AppStatus>("set_local_mouse_priority", {
      enabled: !status.local_mouse_priority,
    });
    setStatus(next);
    showToast(
      next.local_mouse_priority
        ? "已开启本地鼠标优先（防抢鼠标）"
        : "已关闭本地鼠标优先"
    );
  };

  const handleToggleAutoStart = async () => {
    if (!status) return;
    try {
      const next = await invoke<AppStatus>("set_auto_start", {
        enabled: !status.auto_start,
      });
      setStatus(next);
      showToast(next.auto_start ? "已开启开机自启动" : "已关闭开机自启动");
    } catch (err) {
      showToast(`开机自启设置失败: ${String(err)}`);
    }
  };

  const handleInstallService = async () => {
    setSvcBusy(true);
    try {
      await invoke("install_windows_service");
      showToast("已请求管理员权限安装系统服务，请稍候...");
      window.setTimeout(() => {
        void refreshSvcStatus();
        setSvcBusy(false);
      }, 2200);
    } catch (err) {
      showToast(String(err));
      setSvcBusy(false);
    }
  };

  const handleStartService = async () => {
    setSvcBusy(true);
    try {
      await invoke("start_windows_service");
      showToast("正在启动系统服务...");
      window.setTimeout(() => {
        void refreshSvcStatus();
        setSvcBusy(false);
      }, 1800);
    } catch (err) {
      showToast(String(err));
      setSvcBusy(false);
    }
  };

  const handleUninstallService = async () => {
    setSvcBusy(true);
    try {
      await invoke("uninstall_windows_service");
      showToast("已请求管理员权限卸载系统服务...");
      window.setTimeout(() => {
        void refreshSvcStatus();
        setSvcBusy(false);
      }, 2200);
    } catch (err) {
      showToast(String(err));
      setSvcBusy(false);
    }
  };

  const handleRegenPwd = async () => {
    const next = await invoke<AppStatus>("regenerate_password");
    setStatus(next);
    showToast("已刷新访问密码");
  };

  const handleSaveCustomPwd = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!customPwd.trim()) {
      setEditingPwd(false);
      return;
    }
    const next = await invoke<AppStatus>("set_password", { password: customPwd.trim() });
    setStatus(next);
    setCustomPwd("");
    setEditingPwd(false);
    showToast("访问密码已更新");
  };

  const openRemoteWindow = async (target: SessionTarget, deviceId?: string) => {
    if (wallConnectRef.current) {
      const id = deviceId || target.wsUrl;
      try {
        await invoke("open_wall_window");
        localStorage.setItem(PENDING_TARGET_KEY, JSON.stringify({ id, target }));
      } catch (error) {
        showToast(`无法打开屏幕墙：${String(error)}`);
      } finally {
        wallConnectRef.current = false;
      }
      return;
    }
    try {
      await invoke("open_session_window", {
        mode: target.mode,
        label: target.label,
        wsUrl: target.wsUrl,
        authMode: target.authMode,
        password: target.password,
        requesterName: target.requesterName,
      });
    } catch {
      // Fallback to in-window mode if running outside Tauri
      setActiveSession(target);
    }
  };

  const recordRecentConnection = (item: Omit<RecentConnection, "id" | "lastUsedAt">) => {
    const key = `${item.mode}:${item.address}`;
    setRecentConns((prev) => {
      const filtered = prev.filter((r) => r.id !== key);
      const next: RecentConnection[] = [
        { ...item, id: key, lastUsedAt: Date.now() },
        ...filtered,
      ].slice(0, 12);
      persistRecentConnections(next);
      return next;
    });
  };

  const removeRecentConnection = (id: string) => {
    setRecentConns((prev) => {
      const next = prev.filter((r) => r.id !== id);
      persistRecentConnections(next);
      return next;
    });
  };

  const launchLanSession = (
    addr: string,
    authMode: "password" | "request",
    password: string,
    label?: string,
    meta?: { deviceId?: string; os?: string }
  ) => {
    const trimmed = addr.trim();
    if (!trimmed) return;
    if (authMode === "password" && !password.trim()) return;
    const hostPort = trimmed.includes(":") ? trimmed : `${trimmed}:19800`;
    recordRecentConnection({
      mode: "lan",
      label: label || trimmed,
      address: trimmed,
      deviceId: meta?.deviceId,
      os: meta?.os,
    });
    void openRemoteWindow({
      mode: "lan",
      label: label || trimmed,
      wsUrl: `ws://${hostPort}/ws/direct`,
      authMode,
      password: password.trim(),
      requesterName: status?.device_name || "RemoteDesk",
    }, meta?.deviceId);
  };

  const savePasswordFor = (keys: string[], password: string) => {
    const clean = password.trim();
    if (!clean) return;
    setSavedPwds((prev) => {
      const next = { ...prev };
      for (const k of keys) {
        const ck = k.trim();
        if (ck) next[ck] = clean;
      }
      persistSavedPasswords(next);
      return next;
    });
  };

  const forgetPasswordFor = (keys: string[]) => {
    setSavedPwds((prev) => {
      const next = { ...prev };
      let changed = false;
      for (const k of keys) {
        const ck = k.trim();
        if (ck && ck in next) {
          delete next[ck];
          changed = true;
        }
      }
      if (changed) persistSavedPasswords(next);
      return next;
    });
  };

  const launchRelayByTarget = (
    targetId: string,
    authMode: "password" | "request",
    password: string,
    label?: string,
    os?: string
  ) => {
    if (!status?.relay_url.trim()) {
      if (!wallWindow) setPage("server");
      showToast("请先配置公网服务端地址");
      return;
    }
    const cleanId = targetId.replace(/\s+/g, "");
    if (!cleanId) return;
    if (authMode === "password" && !password.trim()) return;
    const wsBase = normalizeWsBase(status.relay_url);
    const params = new URLSearchParams({ target: cleanId });
    if (status.relay_key.trim()) {
      params.set("server_key", status.relay_key.trim());
    }
    recordRecentConnection({
      mode: "relay",
      label: label || `ID ${formatDeviceId(cleanId)}`,
      address: cleanId,
      deviceId: cleanId,
      os,
    });
    void openRemoteWindow({
      mode: "relay",
      label: label || `ID ${formatDeviceId(cleanId)}`,
      wsUrl: `${wsBase}/ws/viewer?${params.toString()}`,
      authMode,
      password: password.trim(),
      requesterName: status.device_name || "RemoteDesk",
    }, cleanId);
  };

  const handleModalConnect = (e: React.FormEvent) => {
    e.preventDefault();
    if (!modalTarget) return;
    const keys = [modalTarget.address, modalTarget.deviceId || ""].filter(Boolean);
    if (modalPwd.trim()) {
      if (rememberModalPwd) {
        savePasswordFor(keys, modalPwd);
      } else {
        forgetPasswordFor(keys);
      }
      if (modalTarget.mode === "lan") {
        launchLanSession(modalTarget.address, "password", modalPwd, modalTarget.label, {
          deviceId: modalTarget.deviceId,
          os: modalTarget.os,
        });
      } else {
        launchRelayByTarget(
          modalTarget.address,
          "password",
          modalPwd,
          modalTarget.label,
          modalTarget.os
        );
      }
    } else if (modalTarget.mode === "lan") {
      launchLanSession(modalTarget.address, "request", "", modalTarget.label, {
        deviceId: modalTarget.deviceId,
        os: modalTarget.os,
      });
    } else {
      launchRelayByTarget(modalTarget.address, "request", "", modalTarget.label, modalTarget.os);
    }
    setModalTarget(null);
    setModalPwd("");
  };

  const handleModalRequestControl = () => {
    if (!modalTarget) return;
    if (modalTarget.mode === "lan") {
      launchLanSession(modalTarget.address, "request", "", modalTarget.label, {
        deviceId: modalTarget.deviceId,
        os: modalTarget.os,
      });
    } else {
      launchRelayByTarget(modalTarget.address, "request", "", modalTarget.label, modalTarget.os);
    }
    setModalTarget(null);
    setModalPwd("");
  };

  const cancelModalConnection = () => {
    wallConnectRef.current = false;
    setModalTarget(null);
    setModalPwd("");
  };

  const openDevice = (device: DeviceEntry, quick: boolean) => {
    if (device.unavailable) return;
    if (device.account && (quick || page === "devices")) {
      void handleTrustedConnect(device.account);
      return;
    }
    if (quick && !device.saved) {
      if (device.mode === "lan") launchLanSession(device.address, "request", "", device.label, device);
      else launchRelayByTarget(device.address, "request", "", device.label, device.os);
      return;
    }
    setModalTarget(device);
    setModalPwd(passwordFor(device, savedPwds, recentConns));
    setRememberModalPwd(true);
  };

  const openDeviceMenu = (event: React.MouseEvent, device: DeviceEntry) => {
    event.preventDefault();
    event.stopPropagation();
    const bounds = event.currentTarget.getBoundingClientRect();
    const x = Math.max(8, Math.min(event.clientX || bounds.left, window.innerWidth - 192));
    const y = Math.max(8, Math.min(event.clientY || bounds.bottom, window.innerHeight - 208));
    setAcctCtxMenu(null);
    setCtxMenu(null);
    if (device.account && page === "devices") {
      setAcctCtxMenu({ x, y, device: device.account });
    } else {
      const recentId = page === "history" || (page === "home" && deviceTab === "recent") ? device.recent?.id : undefined;
      setCtxMenu({ x, y, target: device, recentId, hasSavedPwd: device.saved });
    }
  };

  const handleQuickConnect = (event: React.FormEvent) => {
    event.preventDefault();
    if (!destination) {
      showToast("请输入 9 位设备 ID 或 IPv4 地址（可带端口）");
      return;
    }
    const { address, mode } = destination;
    const authMode = passwordInput.trim() ? "password" : "request";
    if (mode === "relay") {
      if (status?.relay_url) savePasswordFor([address], passwordInput);
      const device = myDevices.find(item => item.device_id === address);
      launchRelayByTarget(address, authMode, passwordInput, device?.alias || device?.device_name, device?.os);
    } else {
      savePasswordFor([address, knownPeer?.deviceId || ""], passwordInput);
      launchLanSession(address, authMode, passwordInput, knownPeer?.label, knownPeer);
    }
  };

  const handleScanLan = async () => {
    if (page === "home") selectDeviceTab("lan");
    setScanningLan(true);
    try {
      const peers = await invoke<LanPeer[]>("scan_lan_peers");
      setLanPeers(peers);
      showToast(`扫描完成，发现 ${peers.length} 台在线设备`);
    } catch {
      showToast("局域网扫描失败");
    } finally {
      setScanningLan(false);
    }
  };

  const handleSaveRelay = async (e: React.FormEvent) => {
    e.preventDefault();
    const next = await invoke<AppStatus>("update_relay_config", {
      enabled: relayEnabled,
      url: relayUrl.trim(),
      serverKey: relayKey.trim(),
    });
    setStatus(next);
    showToast("公网服务端配置已保存");
  };

  const handleTestRelay = async () => {
    if (!relayUrl.trim()) {
      setRelayTestMsg("请先填写服务端地址");
      return;
    }
    setRelayTestMsg("正在检测服务端与密钥...");
    try {
      const qs = new URLSearchParams({ check: "1" });
      if (relayKey.trim()) {
        qs.set("server_key", relayKey.trim());
      }
      const res = await fetch(`${normalizeHttpBase(relayUrl)}/health?${qs.toString()}`);
      if (res.status === 401) {
        setRelayTestMsg("服务端密钥错误，请核对后重试");
        return;
      }
      if (!res.ok) {
        setRelayTestMsg(`服务端返回异常 (${res.status})`);
        return;
      }
      const data = await res.json();
      setRelayTestMsg(
        `连通正常 · ${data.requires_key ? "密钥验证通过" : "未开启密钥验证"} · 在线主机 ${data.online_hosts ?? 0} 台`
      );
    } catch {
      setRelayTestMsg("连接失败，请检查地址与服务器防火墙端口");
    }
  };

  if (activeSession) {
    return <RemoteSessionView target={activeSession} onClose={() => setActiveSession(null)} />;
  }

  const localLanDisplay = status
    ? status.lan_port === 19800
      ? status.lan_ip
      : `${status.lan_ip}:${status.lan_port}`
    : "...";

  const relayDotClass =
    status?.relay_status === "connected"
      ? "dot-ok"
      : status?.relay_status === "connecting"
      ? "dot-warn"
      : status?.relay_status?.startsWith("error")
      ? "dot-err"
      : "dot-off";

  const listActions = { pins, onOpen: openDevice, onMenu: openDeviceMenu };
  const scanButton = (
    <button className="desk-btn surface-btn" disabled={scanningLan} onClick={handleScanLan}>
      <IconRadar size={15} className={scanningLan ? "spin" : ""} />
      {scanningLan ? "正在扫描…" : "扫描局域网"}
    </button>
  );
  const allowSwitch = (
    <label className="desk-switch">
      <input type="checkbox" role="switch" aria-label="允许远程控制" disabled={!status}
        checked={status?.allow_control ?? false} onChange={handleToggleAllow} />
      <span className="desk-switch-slider" />
    </label>
  );
  const missingPermissions = MAC_PERMISSION_ITEMS.filter(item => !macPerms?.[item.key]);
  const permissions = macPerms?.is_macos && (
    <section className="permission-row">
      <strong>macOS 权限</strong>
      {MAC_PERMISSION_ITEMS.map(({ key, kind, name, description }) => macPerms[key] ? (
        <span className="granted" key={key} title={description}>✓ {name}</span>
      ) : (
        <button key={key} className="desk-btn desk-btn-subtle" title={description}
          onClick={() => void invoke("open_macos_permission_settings", { kind })}>
          {name} · 去授权
        </button>
      ))}
      <button className="desk-btn permission-refresh" onClick={refreshMacPerms} title="授权后若未生效，请重启 RemoteDesk">
        <IconRefresh size={13} />重新检测
      </button>
    </section>
  );
  const login = () => {
    setAuthErr("");
    setAuthInfo("");
    setAuthModalOpen(true);
  };
  const loginButton = status?.relay_url ? (
    <button className="desk-btn desk-btn-primary" onClick={login}>登录 / 注册</button>
  ) : (
    <button className="desk-btn desk-btn-primary" onClick={() => setPage("server")}>去配置公网服务端</button>
  );

  return (
    <div
      className={nativeFrame ? "desk-window native-frame" : "desk-window"}
      onContextMenu={(e) => {
        if (!(e.target instanceof HTMLInputElement)) e.preventDefault();
      }}
    >
      {!nativeFrame && !wallWindow && <Titlebar />}
      <div className="desk-body">
        {!wallWindow && <nav className="rail" data-tauri-drag-region aria-label="主导航">
          {navigation.map(({ page: target, label, Icon }) => (
            <button key={target} className="rail-btn" aria-current={page === target ? "page" : undefined}
              onClick={() => setPage(target)}>
              <Icon size={21} />{label}
            </button>
          ))}
          <button className="rail-account" title={status?.account_username || "个人账号"} aria-label="个人账号"
            aria-current={page === "account" ? "page" : undefined}
            onClick={() => setPage("account")}>
            {status?.account_username ? status.account_username.slice(0, 2).toUpperCase() : <IconUser size={18} />}
          </button>
        </nav>}
        <main className="workspace" data-tauri-drag-region={!wallWindow}>
          {wallWindow && <ScreenWall />}
          {page === "home" && (
            <div className="page-content home-page" data-tauri-drag-region>
              <h2 data-tauri-drag-region>RemoteDesk 远程控制</h2>
              <div className="connection-panes" data-tauri-drag-region>
                <section className="connection-pane host-pane" data-tauri-drag-region>
                  <h2 data-tauri-drag-region><IconShield size={19} />允许远程控制{allowSwitch}</h2>
                  <div className="identity-id">
                    <span>本机设备 ID（公网）</span>
                    <div className="host-value">
                      <strong className="selectable">{status ? formatDeviceId(status.device_id) : "--- --- ---"}</strong>
                      {status && (
                        <button className="icon-btn" title="复制设备 ID" onClick={() => copyText(status.device_id, "设备 ID")}><IconCopy size={16} /></button>
                      )}
                    </div>
                  </div>
                  <div className="host-value">
                    <span className="host-label">访问密码</span>
                    {editingPwd ? (
                      <form className="pwd-edit-form" onSubmit={handleSaveCustomPwd}>
                        <input className="mini-input" autoFocus placeholder="新密码" value={customPwd}
                          onChange={event => setCustomPwd(event.target.value)}
                          onKeyDown={event => { if (event.key === "Escape") setEditingPwd(false); }} />
                        <button className="desk-btn desk-btn-primary desk-btn-xs">确定</button>
                        <button type="button" className="icon-btn" title="取消" onClick={() => setEditingPwd(false)}><IconX /></button>
                      </form>
                    ) : (
                      <>
                        <strong className="host-password selectable">{showPwd ? status?.password : "••••••"}</strong>
                        <button className="icon-btn" title={showPwd ? "隐藏密码" : "显示密码"} onClick={() => setShowPwd(!showPwd)}>
                          {showPwd ? <IconEyeOff /> : <IconEye />}
                        </button>
                        <button className="icon-btn" title="刷新随机密码" onClick={handleRegenPwd}><IconRefresh /></button>
                        <button className="icon-btn" title="自定义密码" onClick={() => { setCustomPwd(""); setEditingPwd(true); }}><IconEdit /></button>
                      </>
                    )}
                  </div>
                  <div className="host-value">
                    <span className="host-label">局域网 IP</span>
                    <strong className="selectable">{localLanDisplay}</strong>
                    <button className="icon-btn" title="复制局域网 IP" disabled={!status} onClick={() => copyText(localLanDisplay, "局域网 IP")}><IconCopy /></button>
                  </div>
                </section>
                <form className="connection-pane connect-pane" onSubmit={handleQuickConnect} data-tauri-drag-region>
                  <h2 data-tauri-drag-region><IconMonitor size={19} />控制远程设备</h2>
                  <label className="quick-field">
                    <IconMonitor size={17} />
                    <input placeholder="输入设备 ID 或 IP 地址" aria-label="目标设备 ID 或 IP 地址" spellCheck={false}
                      title="支持 9 位设备 ID 或 IPv4 地址，可指定端口。本机测试输入 127.0.0.1"
                      value={addressInput} onChange={event => {
                        const value = event.target.value;
                        const next = parseDestination(value);
                        setAddressInput(value);
                        if (destination && next?.address !== destination.address) setTypedPassword(null);
                      }} />
                    {destination && <span>{destination.mode === "lan" ? "IP 直连" : "公网"}</span>}
                  </label>
                  <label className="quick-field">
                    <IconKey size={17} />
                    <input type="password" aria-label="访问密码" placeholder="访问密码，留空则申请控制"
                      value={passwordInput} onChange={event => setTypedPassword(event.target.value)} />
                  </label>
                  <button type="submit" className="desk-btn desk-btn-primary quick-submit">
                    {passwordInput.trim() ? "密码连接" : "申请控制"}<IconArrowRight size={16} />
                  </button>
                </form>
              </div>
              {missingPermissions.length > 0 && permissions}
              <div className="device-toolbar" data-tauri-drag-region>
                <div className="device-tabs" role="group" aria-label="设备列表">
                  <button aria-pressed={deviceTab === "recent"} onClick={() => selectDeviceTab("recent")}>
                    <IconClock size={16} />最近连接<span>{lists.recent.length}</span>
                  </button>
                  <button aria-pressed={deviceTab === "lan"} onClick={() => selectDeviceTab("lan")}>
                    <IconGlobe size={16} />局域网设备<span>{lists.lan.length}</span>
                  </button>
                </div>
                {scanButton}
              </div>
              <section className="device-scroll" ref={listRef} aria-label={deviceTab === "recent" ? "最近连接" : "局域网设备"}
                onScroll={event => { scrollPositions.current[deviceTab] = event.currentTarget.scrollTop; }}>
                <DeviceList layout={deviceTab} devices={lists[deviceTab]} {...listActions} />
              </section>
            </div>
          )}

          {page === "devices" && (
            <div className="page-content" data-tauri-drag-region>
              <h2 data-tauri-drag-region>全部设备</h2>
              <div className="section-bar" data-tauri-drag-region>
                <h3>局域网设备 <span>{lists.lan.length}</span></h3>{scanButton}
              </div>
              <DeviceList layout="directory" devices={lists.lan} {...listActions} />
              <div className="section-bar" data-tauri-drag-region>
                <h3>我的设备 · 公网 <span>{lists.cloud.length}</span></h3>
                <div className="section-actions">
                  {status?.account_username && (
                    <button className="desk-btn surface-btn" onClick={() => setPage("account")}><IconUser />{status.account_username}</button>
                  )}
                  <button className="desk-btn surface-btn" title={status?.relay_url} onClick={() => setPage("server")}>
                    <span className={`dot ${relayDotClass}`} />服务端
                  </button>
                  {status?.account_username && (
                    <button className="desk-btn surface-btn" disabled={loadingDevices} onClick={() => void refreshMyDevices()}>
                      <IconRefresh className={loadingDevices ? "spin" : ""} />刷新
                    </button>
                  )}
                </div>
              </div>
              {lists.cloud.length ? <DeviceList layout="directory" devices={lists.cloud} {...listActions} /> : (
                <div className="device-empty">
                  {!status?.relay_url ? "尚未配置公网服务端" : !status.account_username ? "登录账号后，可免密连接自己的设备" : "暂无已绑定设备"}
                  {(!status?.account_username || !status.relay_url) && loginButton}
                </div>
              )}
            </div>
          )}

          {page === "history" && (
            <div className="page-content" data-tauri-drag-region>
              <h2 data-tauri-drag-region>最近连接</h2>
              <DeviceList layout="history" devices={lists.recent} {...listActions} />
            </div>
          )}

          {page === "account" && (
            <div className="page-content" data-tauri-drag-region>
              <h2 data-tauri-drag-region>个人账号</h2>
              <div className="settings-sheet">
                {status?.account_username ? (
                  <>
                    <div className="setting-row"><strong>当前账号 · {status.account_username}</strong><span className="granted">已登录</span></div>
                    <div className="setting-row">本机 · {status.device_name}
                      <button className="desk-btn surface-btn" onClick={() => setPage("devices")}>管理设备</button>
                    </div>
                    <div className="setting-actions">
                      <button className="desk-btn desk-btn-subtle" onClick={handleLogout}><IconLogout />退出登录并解绑本机</button>
                    </div>
                  </>
                ) : <div className="setting-row">登录账号统一管理你的设备{loginButton}</div>}
              </div>
            </div>
          )}

          {page === "server" && (
            <div className="page-content" data-tauri-drag-region>
              <h2 data-tauri-drag-region>设置</h2>
              {permissions}
              <div className="section-bar">
                <div className="section-title-group">
                  <span className="section-title">本机被控与系统设置</span>
                </div>
              </div>

              <div className="settings-sheet">
                <div className="setting-row">
                  <span className="setting-name">允许远程控制</span>{allowSwitch}
                </div>
                <div className="setting-row">
                  <div className="setting-info">
                    <div className="setting-name">本地鼠标优先（防抢鼠标）</div>
                    <div className="setting-desc">
                      作为被控端时，一旦检测到本机物理鼠标移动，自动暂停远端鼠标控制 3 秒，防止双方抢鼠标
                    </div>
                  </div>
                  <label className="desk-switch">
                    <input
                      type="checkbox"
                      checked={status?.local_mouse_priority ?? true}
                      onChange={handleToggleLocalPriority}
                    />
                    <span className="desk-switch-slider" />
                  </label>
                </div>

                <div className="setting-row">
                  <div className="setting-info">
                    <div className="setting-name">开机自启动（后台静默运行）</div>
                    <div className="setting-desc">
                      电脑重启并登录后自动在后台启动，无需管理员权限
                    </div>
                  </div>
                  <label className="desk-switch">
                    <input
                      type="checkbox"
                      checked={status?.auto_start ?? false}
                      onChange={handleToggleAutoStart}
                    />
                    <span className="desk-switch-slider" />
                  </label>
                </div>

                {svcStatus?.supported && (
                  <div className="setting-row" style={{ borderBottom: "none", paddingBottom: 0 }}>
                    <div className="setting-info">
                      <div className="setting-name">
                        无人值守系统服务（锁屏 / 重启可连）
                        <span
                          className={`tile-mode-tag ${svcStatus.running ? "tag-lan" : "tag-relay"}`}
                          style={{ marginLeft: 8 }}
                        >
                          {svcStatus.running
                            ? "运行中"
                            : svcStatus.installed
                            ? "已安装（未运行）"
                            : "未安装"}
                        </span>
                      </div>
                      <div className="setting-desc">
                        以 Windows SYSTEM 系统服务开机运行：重启停在锁屏登录界面时也能直接远程输入密码解锁，并支持操作 UAC 管理员弹窗
                      </div>
                    </div>
                    <div className="setting-actions">
                      {svcStatus.installed && !svcStatus.running && (
                        <button
                          type="button"
                          className="desk-btn desk-btn-primary"
                          disabled={svcBusy}
                          onClick={handleStartService}
                        >
                          {svcBusy ? "启动中..." : "启动服务"}
                        </button>
                      )}
                      {svcStatus.installed ? (
                        <button
                          type="button"
                          className="desk-btn desk-btn-subtle"
                          disabled={svcBusy}
                          onClick={handleUninstallService}
                        >
                          {svcBusy ? "处理中..." : "卸载服务"}
                        </button>
                      ) : (
                        <button
                          type="button"
                          className="desk-btn desk-btn-primary"
                          disabled={svcBusy}
                          onClick={handleInstallService}
                        >
                          {svcBusy ? "安装中..." : "安装系统服务"}
                        </button>
                      )}
                    </div>
                  </div>
                )}
              </div>

              <div className="section-bar" style={{ marginTop: 6 }}>
                <div className="section-title-group">
                  <span className="section-title">公网服务端配置</span>
                </div>
              </div>

              <form className="settings-sheet" onSubmit={handleSaveRelay}>
                <div className="setting-row">
                  <div className="setting-info">
                    <div className="setting-name">启用公网服务端</div>
                    <div className="setting-desc">
                      开启后本机将自动注册到指定服务端，支持跨公网通过设备 ID 互连
                    </div>
                  </div>
                  <label className="desk-switch">
                    <input
                      type="checkbox"
                      checked={relayEnabled}
                      onChange={(e) => setRelayEnabled(e.target.checked)}
                    />
                    <span className="desk-switch-slider" />
                  </label>
                </div>

                <div className="setting-field">
                  <label>服务端地址</label>
                  <input
                    type="text"
                    className="desk-input mono"
                    placeholder="例如 http://your-server.com:9000 或 https://remote.yourdomain.com"
                    value={relayUrl}
                    onChange={(e) => setRelayUrl(e.target.value)}
                  />
                </div>

                <div className="setting-field">
                  <label>访问密钥（可选，对应服务端 --server-key）</label>
                  <input
                    type="password"
                    className="desk-input mono"
                    placeholder="服务端未设置密钥时留空"
                    value={relayKey}
                    onChange={(e) => setRelayKey(e.target.value)}
                  />
                </div>

                <div className="setting-actions">
                  <button type="submit" className="desk-btn desk-btn-primary">
                    保存并应用
                  </button>
                  <button
                    type="button"
                    className="desk-btn desk-btn-subtle"
                    onClick={handleTestRelay}
                  >
                    测试连通性
                  </button>
                </div>

                {relayTestMsg && <div className="test-result mono">{relayTestMsg}</div>}
              </form>
            </div>
          )}

          {page === "logs" && (
            <div className="page-content logs-page" data-tauri-drag-region>
              <h2 data-tauri-drag-region>运行日志</h2>
              <div className="log-panel">
                <div className="section-bar" data-tauri-drag-region>
                  <div className="section-title-group">
                    <span className="section-title">实时日志</span>
                    <span className="count-badge mono">{logs.length}</span>
                  </div>
                  <div className="logs-toolbar">
                    <label className="logs-check">
                      <input
                        type="checkbox"
                        checked={autoScrollLogs}
                        onChange={(e) => setAutoScrollLogs(e.target.checked)}
                      />
                      <span>自动滚动</span>
                    </label>
                    <button
                      className="desk-btn desk-btn-subtle"
                      onClick={async () => {
                        await invoke("clear_logs");
                        setLogs([]);
                        showToast("日志已清空");
                      }}
                    >
                      清空
                    </button>
                    <button
                      className="desk-btn desk-btn-primary"
                      onClick={() => copyText(logs.join("\n"), "全部日志")}
                    >
                      <IconCopy size={13} />
                      <span>复制全部日志</span>
                    </button>
                  </div>
                </div>

                <div className="log-terminal mono selectable" role="log" aria-label="运行日志内容">
                  {logs.length === 0 ? (
                    <div className="log-empty">暂无日志输出...</div>
                  ) : (
                    logs.map((line, idx) => {
                      const parts = line.match(/^(.*?)\b(TRACE|DEBUG|INFO|WARN|ERROR)\b(.*)$/);
                      return (
                        <div key={idx} className="log-line">
                          {parts ? <><time>{parts[1]}</time><span className={`level-${parts[2]}`}>{parts[2]}</span>{parts[3]}</> : line}
                        </div>
                      );
                    })
                  )}
                  <div ref={logEndRef} />
                </div>
              </div>
            </div>
          )}
        </main>
      </div>

      {/* Bottom Native Status Bar */}
      {wallWindow ? (toast && <div className="wall-toast" role="status">{toast}</div>) : <footer className="statusbar" data-tauri-drag-region>
        <div className="statusbar-left">
          <span className="sb-item">
            <span className="dot dot-ok" />
            <span>局域网 · {status?.lan_port ?? "..."}</span>
          </span>
          <span className="sb-sep" />
          <button className="sb-item" onClick={() => setPage("server")} title={status?.relay_url || "配置公网服务端"}>
            <span className={`dot ${relayDotClass}`} />
            <span>
              公网服务端：
              {status?.relay_status === "connected"
                ? "已连接"
                : status?.relay_status === "connecting"
                ? "连接中"
                : status?.relay_status === "disabled"
                ? "未启用"
                : status?.relay_status || "未启用"}
            </span>
          </button>
        </div>
        <button className="sb-item" disabled={!status} onClick={handleToggleAllow} title="切换允许远程控制">
          <span className={`dot ${status?.allow_control ? "dot-ok" : "dot-off"}`} />
          {status?.allow_control ? "可被远程控制" : "已暂停被控"}
        </button>
        <div className="statusbar-right">
          {toast && <span className="sb-toast" role="status">{toast}</span>}
          <span className="sb-ver">RemoteDesk 0.1.0</span>
        </div>
      </footer>}

      {/* Desktop Context Menu */}
      {ctxMenu && (
        <div
          className="ctx-menu"
          style={{ left: ctxMenu.x, top: ctxMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          <button
            className="ctx-item"
            disabled={!!ctxMenu.target.unavailable}
            onClick={() => {
              wallConnectRef.current = true;
              openDevice(ctxMenu.target, false);
              setCtxMenu(null);
            }}
          >在屏幕墙中打开</button>
          <div className="ctx-sep" />
          <button
            className="ctx-item"
            disabled={!!ctxMenu.target.unavailable}
            onClick={() => {
              openDevice(ctxMenu.target, false);
              setCtxMenu(null);
            }}
          >
            连接此设备
          </button>
          <button
            className="ctx-item"
            disabled={!!ctxMenu.target.unavailable}
            onClick={() => {
              const t = ctxMenu.target;
              if (t.mode === "lan") {
                launchLanSession(t.address, "request", "", t.label, {
                  deviceId: t.deviceId,
                  os: t.os,
                });
              } else {
                launchRelayByTarget(t.address, "request", "", t.label, t.os);
              }
              setCtxMenu(null);
            }}
          >
            免密申请控制
          </button>
          <button
            className="ctx-item"
            onClick={() => {
              copyText(
                ctxMenu.target.address,
                ctxMenu.target.mode === "relay" ? "设备 ID" : "局域网 IP"
              );
              setCtxMenu(null);
            }}
          >
            复制{ctxMenu.target.mode === "relay" ? "设备 ID" : " IP 地址"}
          </button>
          {ctxMenu.hasSavedPwd && (
            <button
              className="ctx-item"
              onClick={() => {
                forgetPasswordFor(
                  [ctxMenu.target.address, ctxMenu.target.deviceId || ""].filter(Boolean)
                );
                showToast("已清除该设备保存的密码");
                setCtxMenu(null);
              }}
            >
              忘记已存密码
            </button>
          )}
          {ctxMenu.recentId && (
            <>
              <div className="ctx-sep" />
              <button
                className="ctx-item ctx-danger"
                onClick={() => {
                  removeRecentConnection(ctxMenu.recentId!);
                  showToast("已从最近连接移除");
                  setCtxMenu(null);
                }}
              >
                从最近连接移除
              </button>
            </>
          )}
        </div>
      )}

      {/* Account Device Right-Click Context Menu */}
      {acctCtxMenu && (
        <div
          className="ctx-menu"
          style={{ left: acctCtxMenu.x, top: acctCtxMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          <button
            className="ctx-item"
            disabled={!acctCtxMenu.device.online || acctCtxMenu.device.device_id === status?.device_id}
            onClick={() => {
              const d = acctCtxMenu.device;
              setAcctCtxMenu(null);
              void handleTrustedConnect(d);
            }}
          >
            {acctCtxMenu.device.online ? "免密直接连接" : "设备离线"}
          </button>
          <button
            className="ctx-item"
            disabled={!acctCtxMenu.device.online || acctCtxMenu.device.device_id === status?.device_id}
            onClick={() => {
              const device = acctCtxMenu.device;
              wallConnectRef.current = true;
              setAcctCtxMenu(null);
              void handleTrustedConnect(device);
            }}
          >在屏幕墙中打开</button>
          <button className="ctx-item" onClick={() => {
            copyText(acctCtxMenu.device.device_id, "设备 ID");
            setAcctCtxMenu(null);
          }}>复制设备 ID</button>
          <button
            className="ctx-item"
            onClick={() => {
              const d = acctCtxMenu.device;
              setAcctCtxMenu(null);
              setAliasTarget(d);
              setAliasInput(d.alias || d.device_name);
            }}
          >
            修改设备备注
          </button>
          <div className="ctx-sep" />
          <button
            className="ctx-item ctx-danger"
            onClick={() => {
              const d = acctCtxMenu.device;
              setAcctCtxMenu(null);
              void handleUnbindDevice(d);
            }}
          >
            解绑此设备
          </button>
        </div>
      )}

      {/* Login / Register Modal */}
      {authModalOpen && (
        <div className="modal-backdrop" onClick={() => setAuthModalOpen(false)}>
          <form
            className="modal-box"
            onClick={(e) => e.stopPropagation()}
            onSubmit={handleAuthSubmit}
          >
            <div className="auth-tabs">
              <button
                type="button"
                className={`auth-tab ${authTab === "login" ? "active" : ""}`}
                onClick={() => {
                  setAuthTab("login");
                  setAuthErr("");
                  setAuthInfo("");
                }}
              >
                登录账号
              </button>
              <button
                type="button"
                className={`auth-tab ${authTab === "register" ? "active" : ""}`}
                onClick={() => {
                  setAuthTab("register");
                  setAuthErr("");
                  setAuthInfo("");
                }}
              >
                邮箱注册
              </button>
            </div>
            <p className="modal-desc">
              {authTab === "login"
                ? "支持用户名或邮箱登录，登录后本机自动绑定，同账号设备免密直连"
                : "通过服务端配置的 SMTP 邮箱收取 6 位验证码完成注册"}
            </p>
            <input
              autoFocus
              type="text"
              className="desk-input"
              placeholder={authTab === "login" ? "用户名或邮箱" : "用户名（3-32 个字符）"}
              value={authUsername}
              onChange={(e) => setAuthUsername(e.target.value)}
            />
            {authTab === "register" && (
              <>
                <input
                  type="email"
                  className="desk-input"
                  placeholder="注册邮箱地址"
                  value={authEmail}
                  onChange={(e) => setAuthEmail(e.target.value)}
                />
                <div className="auth-code-row">
                  <input
                    type="text"
                    className="desk-input mono"
                    placeholder="6 位邮箱验证码"
                    maxLength={6}
                    value={authCode}
                    onChange={(e) => setAuthCode(e.target.value)}
                  />
                  <button
                    type="button"
                    className="desk-btn desk-btn-subtle auth-code-btn"
                    disabled={sendingCode || codeCooldown > 0}
                    onClick={() => void handleSendEmailCode()}
                  >
                    {sendingCode
                      ? "发送中..."
                      : codeCooldown > 0
                      ? `${codeCooldown}s 后重试`
                      : "获取验证码"}
                  </button>
                </div>
              </>
            )}
            <input
              type="password"
              className="desk-input"
              placeholder="密码（至少 6 位）"
              value={authPassword}
              onChange={(e) => setAuthPassword(e.target.value)}
            />
            {authInfo && <div className="auth-ok">{authInfo}</div>}
            {authErr && <div className="auth-err">{authErr}</div>}
            <div className="modal-actions">
              <button
                type="button"
                className="desk-btn desk-btn-subtle"
                onClick={() => setAuthModalOpen(false)}
              >
                取消
              </button>
              <button
                type="submit"
                className="desk-btn desk-btn-primary"
                disabled={authBusy}
              >
                {authBusy ? "处理中..." : authTab === "login" ? "登录并绑定本机" : "注册并登录"}
              </button>
            </div>
          </form>
        </div>
      )}

      {/* Device Alias Rename Modal */}
      {aliasTarget && (
        <div className="modal-backdrop" onClick={() => setAliasTarget(null)}>
          <form
            className="modal-box"
            onClick={(e) => e.stopPropagation()}
            onSubmit={handleSaveAlias}
          >
            <div className="modal-title">修改设备备注</div>
            <p className="modal-desc mono">
              原主机名：{aliasTarget.device_name} · ID {formatDeviceId(aliasTarget.device_id)}
            </p>
            <input
              autoFocus
              type="text"
              className="desk-input"
              placeholder="输入备注名（留空恢复默认主机名）"
              value={aliasInput}
              onChange={(e) => setAliasInput(e.target.value)}
            />
            <div className="modal-actions">
              <button
                type="button"
                className="desk-btn desk-btn-subtle"
                onClick={() => setAliasTarget(null)}
              >
                取消
              </button>
              <button type="submit" className="desk-btn desk-btn-primary">
                保存备注
              </button>
            </div>
          </form>
        </div>
      )}

      {/* Peer / Recent Quick Connect Modal */}
      {modalTarget && (
        <div className="modal-backdrop connect-backdrop" onClick={cancelModalConnection}>
          <form
            className="modal-box connect-modal"
            role="dialog"
            aria-labelledby="connect-device"
            onClick={(e) => e.stopPropagation()}
            onKeyDown={(e) => {
              if (e.key === "Escape") cancelModalConnection();
            }}
            onSubmit={handleModalConnect}
          >
            <div className="control-peer">
              <span className="control-peer-icon"><IconMonitor size={22} /></span>
              <div className="control-peer-info">
                <bdi className="control-peer-name" id="connect-device" title={modalTarget.label}>
                  {modalTarget.label}
                </bdi>
                <div>
                  {modalTarget.mode === "relay" ? "公网远程 · ID " : "局域网 · "}
                  <span className="mono">
                    {modalTarget.mode === "relay" ? formatDeviceId(modalTarget.address) : modalTarget.address}
                  </span>
                </div>
              </div>
              <button
                type="button"
                className="icon-btn"
                aria-label="取消连接"
                onClick={cancelModalConnection}
              >
                <IconX size={15} />
              </button>
            </div>
            <div className="connect-request">
              <div>
                <strong>无需密码</strong>
                <div>对方同意后即可连接</div>
              </div>
              <button
                type="button"
                className={`desk-btn ${modalPwd.trim() ? "desk-btn-subtle" : "desk-btn-primary"}`}
                onClick={handleModalRequestControl}
              >
                <IconMouse size={16} />
                申请控制
              </button>
            </div>
            <div className="connect-password">
              <input
                autoFocus
                type="password"
                className="desk-input"
                aria-label="访问密码"
                placeholder="输入访问密码"
                value={modalPwd}
                onChange={(e) => setModalPwd(e.target.value)}
              />
              <button
                type="submit"
                className={`desk-btn ${modalPwd.trim() ? "desk-btn-primary" : "desk-btn-subtle"}`}
                disabled={!modalPwd.trim()}
              >
                <IconKey size={15} />
                密码连接
              </button>
            </div>
            <label className="remember-row">
              <input
                type="checkbox"
                checked={rememberModalPwd}
                onChange={(e) => setRememberModalPwd(e.target.checked)}
              />
              <span>记住此设备的访问密码</span>
            </label>
          </form>
        </div>
      )}
    </div>
  );
}
