import React, { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import {
  IconApple,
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
  IconRadar,
  IconRefresh,
  IconServer,
  IconShield,
  IconTerminal,
  IconUser,
  IconWindows,
} from "./Icons";
import { RemoteSessionView } from "./RemoteSessionView";
import { Titlebar } from "./Titlebar";
import {
  AccountDevice,
  AppStatus,
  LanPeer,
  SessionTarget,
  formatDeviceId,
  normalizeHttpBase,
  normalizeWsBase,
} from "./types";

type NavPage = "lan" | "relay" | "server" | "logs";

const SAVED_PWDS_KEY = "remotedesk_saved_passwords_v1";
const RECENT_CONNS_KEY = "remotedesk_recent_connections_v1";

interface RecentConnection {
  id: string;
  mode: "lan" | "relay";
  label: string;
  address: string;
  deviceId?: string;
  os?: string;
  lastUsedAt: number;
}

interface MacPermissions {
  is_macos: boolean;
  screen_recording: boolean;
  accessibility: boolean;
}

interface ServiceStatus {
  supported: boolean;
  installed: boolean;
  running: boolean;
}

interface ConnectModalTarget {
  mode: "lan" | "relay";
  label: string;
  address: string;
  deviceId?: string;
  os?: string;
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

function formatRelativeTime(ts: number): string {
  const diffSec = Math.max(0, Math.floor((Date.now() - ts) / 1000));
  if (diffSec < 60) return "刚刚";
  if (diffSec < 3600) return `${Math.floor(diffSec / 60)} 分钟前`;
  if (diffSec < 86400) return `${Math.floor(diffSec / 3600)} 小时前`;
  return `${Math.floor(diffSec / 86400)} 天前`;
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

export default function App() {
  const [status, setStatus] = useState<AppStatus | null>(null);
  const [lanPeers, setLanPeers] = useState<LanPeer[]>([]);
  const [page, setPage] = useState<NavPage>("lan");
  const [activeSession, setActiveSession] = useState<SessionTarget | null>(null);

  // Local password UI
  const [showPwd, setShowPwd] = useState(true);
  const [editingPwd, setEditingPwd] = useState(false);
  const [customPwd, setCustomPwd] = useState("");
  const [toast, setToast] = useState("");

  // Quick connect bar (LAN)
  const [lanIpInput, setLanIpInput] = useState("");
  const [lanPwdInput, setLanPwdInput] = useState("");
  const [scanningLan, setScanningLan] = useState(false);

  // Peer / recent click modal
  const [modalTarget, setModalTarget] = useState<ConnectModalTarget | null>(null);
  const [modalPwd, setModalPwd] = useState("");
  const [rememberModalPwd, setRememberModalPwd] = useState(true);
  const [savedPwds, setSavedPwds] = useState<Record<string, string>>(() => loadSavedPasswords());
  const [recentConns, setRecentConns] = useState<RecentConnection[]>(() => loadRecentConnections());
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    target: ConnectModalTarget;
    recentId?: string;
    hasSavedPwd: boolean;
  } | null>(null);

  // Relay connect
  const [remoteIdInput, setRemoteIdInput] = useState("");
  const [remotePwdInput, setRemotePwdInput] = useState("");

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

  const refreshStatus = async () => {
    try {
      setStatus(await invoke<AppStatus>("get_status"));
    } catch {
      // ignore
    }
  };

  useEffect(() => {
    if (page !== "lan") return;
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
    if (page !== "relay") return;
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
    if (!status?.relay_url || !status?.account_token) return;
    if (!dev.online) {
      showToast("该设备当前离线");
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
        return;
      }
      const wsBase = normalizeWsBase(status.relay_url);
      const qs = new URLSearchParams({ target: dev.device_id, ticket: data.ticket });
      if (status.relay_key.trim()) {
        qs.set("server_key", status.relay_key.trim());
      }
      void openRemoteWindow({
        mode: "relay",
        label: dev.alias || dev.device_name,
        wsUrl: `${wsBase}/ws/viewer?${qs.toString()}`,
        authMode: "trusted",
        password: "",
        requesterName: status.device_name,
      });
    } catch {
      showToast("请求免密连接失败，请检查网络");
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

  const openRemoteWindow = async (target: SessionTarget) => {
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
    });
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

  const handleQuickLanConnect = (e: React.FormEvent) => {
    e.preventDefault();
    if (lanPwdInput.trim()) {
      savePasswordFor([lanIpInput.trim()], lanPwdInput);
      launchLanSession(lanIpInput, "password", lanPwdInput);
    } else {
      launchLanSession(lanIpInput, "request", "");
    }
  };

  const launchRelayByTarget = (
    targetId: string,
    authMode: "password" | "request",
    password: string,
    label?: string,
    os?: string
  ) => {
    if (!status?.relay_url.trim()) {
      setPage("server");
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
    });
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

  const openTileContextMenu = (
    e: React.MouseEvent,
    target: ConnectModalTarget,
    hasSavedPwd: boolean,
    recentId?: string
  ) => {
    e.preventDefault();
    e.stopPropagation();
    const menuW = 176;
    const menuH = recentId ? 176 : 140;
    const x = Math.min(e.clientX, window.innerWidth - menuW - 8);
    const y = Math.min(e.clientY, window.innerHeight - menuH - 8);
    setCtxMenu({ x: Math.max(8, x), y: Math.max(8, y), target, recentId, hasSavedPwd });
  };

  const handleScanLan = async () => {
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

  const launchRelaySession = (authMode: "password" | "request") => {
    const cleanId = remoteIdInput.replace(/\s+/g, "");
    if (!cleanId) return;
    if (authMode === "password" && remotePwdInput.trim()) {
      savePasswordFor([cleanId], remotePwdInput);
    }
    launchRelayByTarget(cleanId, authMode, remotePwdInput);
  };

  const handleConnectRelay = (e: React.FormEvent) => {
    e.preventDefault();
    launchRelaySession(remotePwdInput.trim() ? "password" : "request");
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

  return (
    <div
      className="desk-window"
      onContextMenu={(e) => {
        if (!(e.target instanceof HTMLInputElement)) e.preventDefault();
      }}
    >
      <Titlebar />

      <div className="desk-body">
        {/* Left Compact Icon Rail */}
        <nav className="rail">
          <div className="rail-top">
            <button
              className={`rail-btn ${page === "lan" ? "active" : ""}`}
              onClick={() => setPage("lan")}
              title="局域网直连"
            >
              <IconMonitor size={18} />
              <span>局域网</span>
            </button>
            <button
              className={`rail-btn ${page === "relay" ? "active" : ""}`}
              onClick={() => setPage("relay")}
              title="公网远程"
            >
              <IconGlobe size={18} />
              <span>公网</span>
            </button>
            <button
              className={`rail-btn ${page === "server" ? "active" : ""}`}
              onClick={() => setPage("server")}
              title="本机设置与公网服务端"
            >
              <IconServer size={18} />
              <span>设置</span>
            </button>
            <button
              className={`rail-btn ${page === "logs" ? "active" : ""}`}
              onClick={() => setPage("logs")}
              title="实时运行日志"
            >
              <IconTerminal size={18} />
              <span>日志</span>
            </button>
          </div>

          <div className="rail-bottom">
            <button
              className={`rail-account ${status?.account_username ? "logged-in" : ""}`}
              onClick={() => {
                if (status?.account_username) {
                  setPage("relay");
                } else {
                  setAuthErr("");
                  setAuthModalOpen(true);
                }
              }}
              title={
                status?.account_username
                  ? `已登录账号：${status.account_username}（点击查看我的设备）`
                  : "登录账号（统一管理设备、免密直连）"
              }
            >
              {status?.account_username ? (
                <span className="rail-avatar">
                  {status.account_username.slice(0, 1).toUpperCase()}
                </span>
              ) : (
                <IconUser size={16} />
              )}
            </button>
            <button
              className={`rail-shield ${status?.allow_control ? "on" : "off"}`}
              onClick={handleToggleAllow}
              title={status?.allow_control ? "允许被控：已开启（点击暂停）" : "允许被控：已暂停（点击开启）"}
            >
              <IconShield size={16} />
            </button>
          </div>
        </nav>

        {/* Main Workspace */}
        <main className="workspace">
          {/* Compact Host Identity Ribbon */}
          <section className="host-ribbon">
            <div className="host-cell">
              <span className="cell-label">本机局域网 IP</span>
              <div className="cell-val-row">
                <span className="cell-val mono selectable">{localLanDisplay}</span>
                <button
                  className="icon-btn"
                  title="复制局域网 IP"
                  onClick={() => copyText(localLanDisplay, "局域网 IP")}
                >
                  <IconCopy />
                </button>
              </div>
            </div>

            <div className="ribbon-divider" />

            <div className="host-cell">
              <span className="cell-label">设备 ID（公网）</span>
              <div className="cell-val-row">
                <span className="cell-val cell-id mono selectable">
                  {status ? formatDeviceId(status.device_id) : "--- --- ---"}
                </span>
                {status && (
                  <button
                    className="icon-btn"
                    title="复制设备 ID"
                    onClick={() => copyText(status.device_id, "设备 ID")}
                  >
                    <IconCopy />
                  </button>
                )}
              </div>
            </div>

            <div className="ribbon-divider" />

            <div className="host-cell host-cell-pwd">
              <span className="cell-label">本机访问密码</span>
              {editingPwd ? (
                <form className="pwd-edit-form" onSubmit={handleSaveCustomPwd}>
                  <input
                    autoFocus
                    className="mini-input mono"
                    placeholder="输入新密码"
                    value={customPwd}
                    onChange={(e) => setCustomPwd(e.target.value)}
                    onBlur={() => {
                      if (!customPwd.trim()) setEditingPwd(false);
                    }}
                  />
                  <button type="submit" className="desk-btn desk-btn-xs desk-btn-primary">
                    确定
                  </button>
                </form>
              ) : (
                <div className="cell-val-row">
                  <span className="cell-val mono selectable">
                    {status ? (showPwd ? status.password : "••••••") : "------"}
                  </span>
                  <button
                    className="icon-btn"
                    title={showPwd ? "隐藏密码" : "显示密码"}
                    onClick={() => setShowPwd((v) => !v)}
                  >
                    {showPwd ? <IconEyeOff /> : <IconEye />}
                  </button>
                  <button className="icon-btn" title="刷新随机密码" onClick={handleRegenPwd}>
                    <IconRefresh />
                  </button>
                  <button
                    className="icon-btn"
                    title="自定义密码"
                    onClick={() => setEditingPwd(true)}
                  >
                    <IconEdit />
                  </button>
                </div>
              )}
            </div>

            <div className="host-cell-right">
              <button
                className={`allow-toggle ${status?.allow_control ? "enabled" : ""}`}
                onClick={handleToggleAllow}
              >
                <span className={`dot ${status?.allow_control ? "dot-ok" : "dot-off"}`} />
                <span>{status?.allow_control ? "可被远程控制" : "已暂停被控"}</span>
              </button>
            </div>
          </section>

          {/* macOS Permission Guide Banner (only shown on macOS when missing permissions) */}
          {macPerms?.is_macos && (!macPerms.screen_recording || !macPerms.accessibility) && (
            <section className="mac-perm-banner">
              <div className="mac-perm-head">
                <div className="mac-perm-title">
                  <IconShield size={15} />
                  <span>macOS 被控端需要授予系统隐私权限</span>
                  <span className="mac-perm-note">授权后如未立即生效，请重启 RemoteDesk</span>
                </div>
                <button
                  className="desk-btn desk-btn-xs desk-btn-subtle"
                  onClick={() => void refreshMacPerms()}
                >
                  重新检测
                </button>
              </div>
              <div className="mac-perm-items">
                <div className="mac-perm-item">
                  <span className={`dot ${macPerms.screen_recording ? "dot-ok" : "dot-warn"}`} />
                  <span>屏幕录制（采集桌面画面）</span>
                  {macPerms.screen_recording ? (
                    <span className="perm-ok-tag">已授权</span>
                  ) : (
                    <button
                      className="desk-btn desk-btn-xs desk-btn-primary"
                      onClick={() =>
                        void invoke("open_macos_permission_settings", { kind: "screen" })
                      }
                    >
                      去授权
                    </button>
                  )}
                </div>
                <div className="mac-perm-item">
                  <span className={`dot ${macPerms.accessibility ? "dot-ok" : "dot-warn"}`} />
                  <span>辅助功能（控制鼠标与键盘）</span>
                  {macPerms.accessibility ? (
                    <span className="perm-ok-tag">已授权</span>
                  ) : (
                    <button
                      className="desk-btn desk-btn-xs desk-btn-primary"
                      onClick={() =>
                        void invoke("open_macos_permission_settings", { kind: "accessibility" })
                      }
                    >
                      去授权
                    </button>
                  )}
                </div>
              </div>
            </section>
          )}

          {/* Page 1: LAN */}
          {page === "lan" && (
            <div className="page-content">
              <form className="quick-bar" onSubmit={handleQuickLanConnect}>
                <div className="quick-field quick-field-main">
                  <span className="quick-prefix">IP</span>
                  <input
                    type="text"
                    className="mono"
                    placeholder="输入目标局域网 IP（例如 192.168.1.20，本机自测输 127.0.0.1）"
                    value={lanIpInput}
                    onChange={(e) => {
                      const val = e.target.value;
                      setLanIpInput(val);
                      const cached = savedPwds[val.trim()];
                      if (cached) setLanPwdInput(cached);
                    }}
                  />
                </div>
                <div className="quick-field quick-field-pwd">
                  <input
                    type="password"
                    placeholder="密码（留空则免密申请控制）"
                    value={lanPwdInput}
                    onChange={(e) => setLanPwdInput(e.target.value)}
                  />
                </div>
                <button
                  type="submit"
                  className="desk-btn desk-btn-primary quick-submit"
                  disabled={!lanIpInput.trim()}
                >
                  <span>{lanPwdInput.trim() ? "密码直连" : "申请控制"}</span>
                  <IconArrowRight size={14} />
                </button>
              </form>

              <div className="section-bar">
                <div className="section-title-group">
                  <span className="section-title">局域网设备</span>
                  <span className="count-badge mono">{lanPeers.length}</span>
                </div>
                <button
                  className="desk-btn desk-btn-subtle"
                  onClick={handleScanLan}
                  disabled={scanningLan}
                >
                  <IconRadar size={14} className={scanningLan ? "spin" : ""} />
                  <span>{scanningLan ? "正在扫描网段..." : "扫描局域网"}</span>
                </button>
              </div>

              {lanPeers.length === 0 ? (
                <div className="empty-state">
                  <div className="empty-icon">
                    <IconRadar size={26} />
                  </div>
                  <div className="empty-title">正在查找局域网设备</div>
                  <div className="empty-sub">
                    请确认两台设备连接到同一网络，并已打开 RemoteDesk
                  </div>
                </div>
              ) : (
                <div className="device-grid">
                  {lanPeers.map((peer) => {
                    const isMac = peer.os.toLowerCase().includes("mac");
                    const addrLabel =
                      peer.ws_port === 19800 ? peer.ip : `${peer.ip}:${peer.ws_port}`;
                    const remembered = savedPwds[peer.device_id] || savedPwds[peer.ip] || "";
                    return (
                      <div
                        key={peer.device_id}
                        className="device-tile"
                        onClick={() => {
                          setModalTarget({
                            mode: "lan",
                            label: peer.device_name,
                            address: addrLabel,
                            deviceId: peer.device_id,
                            os: peer.os,
                          });
                          setModalPwd(remembered);
                          setRememberModalPwd(true);
                        }}
                        onContextMenu={(e) =>
                          openTileContextMenu(
                            e,
                            {
                              mode: "lan",
                              label: peer.device_name,
                              address: addrLabel,
                              deviceId: peer.device_id,
                              os: peer.os,
                            },
                            Boolean(remembered)
                          )
                        }
                      >
                        <div className="tile-main">
                          <div className={`tile-os-icon ${isMac ? "os-mac" : "os-win"}`}>
                            {isMac ? <IconApple size={18} /> : <IconWindows size={16} />}
                          </div>
                          <div className="tile-meta">
                            <div className="tile-name-row">
                              <span className="tile-name">{peer.device_name}</span>
                              <span className={`dot ${peer.allow_control ? "dot-ok" : "dot-warn"}`} />
                            </div>
                            <div className="tile-sub-row">
                              <span className="tile-ip mono">{addrLabel}</span>
                              {remembered && (
                                <span className="tile-key-badge" title="已记住访问密码">
                                  <IconKey size={10} />
                                </span>
                              )}
                            </div>
                          </div>
                          <div className="tile-go">
                            <IconArrowRight size={14} />
                          </div>
                        </div>
                      </div>
                    );
                  })}
                </div>
              )}

              {recentConns.length > 0 && (
                <>
                  <div className="section-bar" style={{ marginTop: 6 }}>
                    <div className="section-title-group">
                      <IconClock size={13} className="section-icon" />
                      <span className="section-title">最近连接</span>
                      <span className="count-badge mono">{recentConns.length}</span>
                    </div>
                  </div>
                  <div className="device-grid">
                    {recentConns.map((rec) => {
                      const isMac = (rec.os || "").toLowerCase().includes("mac");
                      const remembered =
                        savedPwds[rec.address] ||
                        (rec.deviceId ? savedPwds[rec.deviceId] : "") ||
                        "";
                      return (
                        <div
                          key={rec.id}
                          className="device-tile recent-tile"
                          onClick={() => {
                            setModalTarget({
                              mode: rec.mode,
                              label: rec.label,
                              address: rec.address,
                              deviceId: rec.deviceId,
                              os: rec.os,
                            });
                            setModalPwd(remembered);
                            setRememberModalPwd(true);
                          }}
                          onContextMenu={(e) =>
                            openTileContextMenu(
                              e,
                              {
                                mode: rec.mode,
                                label: rec.label,
                                address: rec.address,
                                deviceId: rec.deviceId,
                                os: rec.os,
                              },
                              Boolean(remembered),
                              rec.id
                            )
                          }
                        >
                          <div className="tile-main">
                            <div className={`tile-os-icon ${isMac ? "os-mac" : "os-win"}`}>
                              {rec.mode === "relay" ? (
                                <IconGlobe size={16} />
                              ) : isMac ? (
                                <IconApple size={18} />
                              ) : (
                                <IconWindows size={16} />
                              )}
                            </div>
                            <div className="tile-meta">
                              <div className="tile-name-row">
                                <span className="tile-name">{rec.label}</span>
                                <span className={`tile-mode-tag ${rec.mode === "relay" ? "tag-relay" : "tag-lan"}`}>
                                  {rec.mode === "relay" ? "公网" : "局域网"}
                                </span>
                              </div>
                              <div className="tile-sub-row">
                                <span className="tile-ip mono">
                                  {rec.mode === "relay"
                                    ? formatDeviceId(rec.address)
                                    : rec.address}
                                </span>
                                <span className="tile-time">· {formatRelativeTime(rec.lastUsedAt)}</span>
                                {remembered && (
                                  <span className="tile-key-badge" title="已记住访问密码">
                                    <IconKey size={10} />
                                  </span>
                                )}
                              </div>
                            </div>
                            <div className="tile-go">
                              <IconArrowRight size={14} />
                            </div>
                          </div>
                        </div>
                      );
                    })}
                  </div>
                </>
              )}
            </div>
          )}

          {/* Page 2: Public Relay */}
          {page === "relay" && (
            <div className="page-content">
              {!status?.relay_url ? (
                <div className="empty-state">
                  <div className="empty-icon">
                    <IconGlobe size={26} />
                  </div>
                  <div className="empty-title">尚未配置公网服务端</div>
                  <div className="empty-sub">
                    配置你的自建公网服务端地址后，即可跨网免密直连自己的设备，或通过 9 位 ID 临时协助
                  </div>
                  <button
                    className="desk-btn desk-btn-primary"
                    style={{ marginTop: 14 }}
                    onClick={() => setPage("server")}
                  >
                    去配置公网服务端
                  </button>
                </div>
              ) : (
                <>
                  <form className="quick-bar" onSubmit={handleConnectRelay}>
                    <div className="quick-field quick-field-main">
                      <span className="quick-prefix">ID</span>
                      <input
                        type="text"
                        className="mono"
                        placeholder="输入对方 9 位设备 ID，例如 123 456 789"
                        value={remoteIdInput}
                        onChange={(e) => {
                          const val = e.target.value;
                          setRemoteIdInput(val);
                          const clean = val.replace(/\s+/g, "");
                          const cached = savedPwds[clean];
                          if (cached) setRemotePwdInput(cached);
                        }}
                      />
                    </div>
                    <div className="quick-field quick-field-pwd">
                      <input
                        type="password"
                        placeholder="密码（留空则免密申请控制）"
                        value={remotePwdInput}
                        onChange={(e) => setRemotePwdInput(e.target.value)}
                      />
                    </div>
                    <button
                      type="submit"
                      className="desk-btn desk-btn-primary quick-submit"
                      disabled={!remoteIdInput.trim()}
                    >
                      <span>{remotePwdInput.trim() ? "密码连接" : "申请控制"}</span>
                      <IconArrowRight size={14} />
                    </button>
                  </form>

                  <div className="section-bar">
                    <div className="section-title-group">
                      <span className="section-title">我的设备</span>
                      {status.account_username && (
                        <span className="count-badge mono">{myDevices.length}</span>
                      )}
                      {status.account_username && (
                        <span className="acct-chip">
                          <span className="dot dot-ok" />
                          <span>{status.account_username}</span>
                          <button
                            className="acct-chip-logout"
                            onClick={() => void handleLogout()}
                            title="退出登录并解绑本机"
                          >
                            <IconLogout size={11} />
                          </button>
                        </span>
                      )}
                    </div>

                    <div className="section-actions">
                      <button
                        className="relay-pill-btn"
                        onClick={() => setPage("server")}
                        title={`当前服务端：${status.relay_url}（点击切换）`}
                      >
                        <span className={`dot ${relayDotClass}`} />
                        <span>服务端</span>
                      </button>
                      {status.account_username ? (
                        <button
                          className="desk-btn desk-btn-subtle"
                          onClick={() => void refreshMyDevices()}
                          disabled={loadingDevices}
                        >
                          <IconRefresh size={13} className={loadingDevices ? "spin" : ""} />
                          <span>刷新</span>
                        </button>
                      ) : (
                        <button
                          className="desk-btn desk-btn-primary"
                          onClick={() => {
                            setAuthErr("");
                            setAuthInfo("");
                            setAuthModalOpen(true);
                          }}
                        >
                          <IconUser size={13} />
                          <span>登录 / 注册</span>
                        </button>
                      )}
                    </div>
                  </div>

                  {!status.account_username ? (
                    <div className="empty-state">
                      <div className="empty-icon">
                        <IconUser size={24} />
                      </div>
                      <div className="empty-title">登录账号统一管理你的设备</div>
                      <div className="empty-sub">
                        每台设备登录同一账号后会自动出现在这里，点击在线设备即可一键免密直连
                      </div>
                      <button
                        className="desk-btn desk-btn-primary"
                        style={{ marginTop: 14 }}
                        onClick={() => {
                          setAuthErr("");
                          setAuthInfo("");
                          setAuthModalOpen(true);
                        }}
                      >
                        登录 / 邮箱注册
                      </button>
                    </div>
                  ) : myDevices.length === 0 ? (
                    <div className="empty-state">
                      <div className="empty-icon">
                        <IconGlobe size={24} />
                      </div>
                      <div className="empty-title">暂无已绑定设备</div>
                      <div className="empty-sub">
                        请确认公网服务端已连接，登录同一账号的设备会自动同步到此处
                      </div>
                    </div>
                  ) : (
                    <div className="device-grid">
                      {myDevices.map((dev) => {
                        const isMac = dev.os.toLowerCase().includes("mac");
                        const isSelf = dev.device_id === status.device_id;
                        const displayName = dev.alias || dev.device_name;
                        return (
                          <div
                            key={dev.device_id}
                            className={`device-tile ${dev.online ? "" : "tile-offline"}`}
                            onClick={() => {
                              if (dev.online) {
                                void handleTrustedConnect(dev);
                              } else {
                                showToast("该设备当前离线");
                              }
                            }}
                            onContextMenu={(e) => {
                              e.preventDefault();
                              e.stopPropagation();
                              setCtxMenu(null);
                              const menuW = 168;
                              const menuH = 128;
                              setAcctCtxMenu({
                                x: Math.min(e.clientX, window.innerWidth - menuW - 8),
                                y: Math.min(e.clientY, window.innerHeight - menuH - 8),
                                device: dev,
                              });
                            }}
                          >
                            <div className="tile-main">
                              <div className={`tile-os-icon ${isMac ? "os-mac" : "os-win"}`}>
                                {isMac ? <IconApple size={18} /> : <IconWindows size={16} />}
                              </div>
                              <div className="tile-meta">
                                <div className="tile-name-row">
                                  <span className="tile-name">{displayName}</span>
                                  {isSelf && <span className="tile-self-tag">本机</span>}
                                  <span className={`dot ${dev.online ? "dot-ok" : "dot-off"}`} />
                                </div>
                                <div className="tile-sub-row">
                                  <span className="tile-ip mono">{formatDeviceId(dev.device_id)}</span>
                                  <span className={`tile-trust-tag ${dev.online ? "online" : ""}`}>
                                    {dev.online ? "免密直连" : "离线"}
                                  </span>
                                </div>
                              </div>
                              <div className="tile-go">
                                <IconArrowRight size={14} />
                              </div>
                            </div>
                          </div>
                        );
                      })}
                    </div>
                  )}
                </>
              )}
            </div>
          )}

          {/* Page 3: Host & Relay Server Settings */}
          {page === "server" && (
            <div className="page-content">
              <div className="section-bar">
                <div className="section-title-group">
                  <span className="section-title">本机被控与系统设置</span>
                </div>
              </div>

              <div className="settings-sheet">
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

          {/* Page 4: Real-time Logs */}
          {page === "logs" && (
            <div className="page-content logs-page">
              <div className="section-bar">
                <div className="section-title-group">
                  <span className="section-title">实时运行日志</span>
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

              <div className="log-terminal mono selectable">
                {logs.length === 0 ? (
                  <div className="log-empty">暂无日志输出...</div>
                ) : (
                  logs.map((line, idx) => {
                    const cls = line.includes(" ERROR ")
                      ? "log-line log-err"
                      : line.includes(" WARN ")
                      ? "log-line log-warn"
                      : "log-line";
                    return (
                      <div key={idx} className={cls}>
                        {line}
                      </div>
                    );
                  })
                )}
                <div ref={logEndRef} />
              </div>
            </div>
          )}
        </main>
      </div>

      {/* Bottom Native Status Bar */}
      <footer className="statusbar">
        <div className="statusbar-left">
          <span className="sb-item">
            <span className="dot dot-ok" />
            <span>LAN 就绪 · {localLanDisplay}</span>
          </span>
          <span className="sb-sep" />
          <span className="sb-item">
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
          </span>
        </div>
        <div className="statusbar-right">
          {toast && <span className="sb-toast">{toast}</span>}
          <span className="sb-ver mono">v0.1.0</span>
        </div>
      </footer>

      {/* Desktop Context Menu */}
      {ctxMenu && (
        <div
          className="ctx-menu"
          style={{ left: ctxMenu.x, top: ctxMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          <button
            className="ctx-item"
            onClick={() => {
              const t = ctxMenu.target;
              const remembered =
                savedPwds[t.address] || (t.deviceId ? savedPwds[t.deviceId] : "") || "";
              setModalTarget(t);
              setModalPwd(remembered);
              setRememberModalPwd(true);
              setCtxMenu(null);
            }}
          >
            连接此设备
          </button>
          <button
            className="ctx-item"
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
            disabled={!acctCtxMenu.device.online}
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
        <div className="modal-backdrop" onClick={() => setModalTarget(null)}>
          <form
            className="modal-box"
            onClick={(e) => e.stopPropagation()}
            onSubmit={handleModalConnect}
          >
            <div className="modal-title">连接到 {modalTarget.label}</div>
            <p className="modal-desc mono">
              {modalTarget.mode === "relay" ? "公网远程 · ID " : "局域网 · "}
              {modalTarget.mode === "relay"
                ? formatDeviceId(modalTarget.address)
                : modalTarget.address}
            </p>
            <input
              autoFocus
              type="password"
              className="desk-input"
              placeholder="输入访问密码，或直接点击「申请控制」"
              value={modalPwd}
              onChange={(e) => setModalPwd(e.target.value)}
            />
            <label className="remember-row">
              <input
                type="checkbox"
                checked={rememberModalPwd}
                onChange={(e) => setRememberModalPwd(e.target.checked)}
              />
              <span>记住此设备的访问密码</span>
            </label>
            <div className="modal-actions">
              <button
                type="button"
                className="desk-btn desk-btn-subtle"
                onClick={() => setModalTarget(null)}
              >
                取消
              </button>
              <button
                type="button"
                className="desk-btn desk-btn-subtle"
                onClick={handleModalRequestControl}
              >
                申请控制
              </button>
              <button
                type="submit"
                className="desk-btn desk-btn-primary"
                disabled={!modalPwd.trim()}
              >
                密码连接
              </button>
            </div>
          </form>
        </div>
      )}
    </div>
  );
}
