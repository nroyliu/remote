import { useState, type MouseEvent } from "react";
import deviceRules from "../../mobile/assets/devices/rules.json";
import { IconArrowRight, IconMonitor } from "./Icons";
import { formatDeviceId, type AccountDevice, type LanPeer } from "./types";

export interface DeviceTarget {
  mode: "lan" | "relay";
  label: string;
  address: string;
  deviceId?: string;
  os?: string;
}

export interface RecentConnection extends DeviceTarget {
  id: string;
  lastUsedAt: number;
}

export interface DeviceEntry extends DeviceTarget {
  recent?: RecentConnection;
  account?: AccountDevice;
  unavailable?: string;
  online?: boolean;
  saved: boolean;
}

export function parseDestination(input: string) {
  const address = input.trim();
  const digits = address.replace(/\s/g, "");
  if (/^\d{9}$/.test(digits)) return { mode: "relay", address: digits } as const;
  const match = address.match(/^(\d{1,3}(?:\.\d{1,3}){3})(?::(\d{1,5}))?$/);
  if (!match || match[1].split(".").some(part => Number(part) > 255)) return null;
  if (match[2] && (Number(match[2]) < 1 || Number(match[2]) > 65535)) return null;
  return { mode: "lan", address } as const;
}

function peerAddress(peer: LanPeer) {
  return peer.ws_port === 19800 ? peer.ip : `${peer.ip}:${peer.ws_port}`;
}

export function passwordFor(target: DeviceTarget, passwords: Record<string, string>, history: RecentConnection[]) {
  const previous = history.find(item => item.mode === target.mode && item.address === target.address);
  const reassigned = target.deviceId && previous?.deviceId && previous.deviceId !== target.deviceId;
  return (target.deviceId && passwords[target.deviceId]) || (!reassigned && passwords[target.address]) || "";
}

export function deviceLists(
  peers: LanPeer[], accounts: AccountDevice[], history: RecentConnection[],
  passwords: Record<string, string>, selfId?: string,
) {
  const lan = peers.map((peer): DeviceEntry => {
    const address = peerAddress(peer);
    const target = { address, label: peer.device_name, deviceId: peer.device_id, os: peer.os, mode: "lan" } as const;
    return {
      ...target, saved: !!passwordFor(target, passwords, history), online: true,
      unavailable: peer.allow_control ? undefined : "暂停被控",
      recent: history.find(item => item.mode === "lan" &&
        (item.deviceId ? item.deviceId === peer.device_id : item.address === address)),
    };
  });
  const cloud = accounts.map((device): DeviceEntry => ({
    mode: "relay", account: device, deviceId: device.device_id, address: device.device_id,
    label: device.alias || device.device_name, os: device.os, online: device.online, saved: false,
    unavailable: device.device_id === selfId ? "本机" : device.online ? undefined : "离线",
  }));
  const recent = history.map((item): DeviceEntry => {
    const current = item.mode === "lan"
      ? lan.find(entry => entry.address === item.address)
      : cloud.find(entry => entry.address === item.address);
    const changed = current && item.deviceId && item.deviceId !== current.deviceId;
    return {
      ...item, ...(!changed && current), recent: item,
      saved: !changed && !!passwordFor(current ?? item, passwords, history),
      unavailable: changed ? "地址已变更" : current?.unavailable,
    };
  });
  return { lan, cloud, recent };
}

const PINS_KEY = "remotedesk_device_pins_v1";

function pinKey(device: DeviceEntry) {
  return `${device.mode}:${device.deviceId || device.address}`;
}

export function useDevicePins(lists: ReturnType<typeof deviceLists>, notify: (text: string) => void, onPin: () => void) {
  const [pins, setPins] = useState<string[]>(() => {
    try {
      const stored = JSON.parse(localStorage.getItem(PINS_KEY) || "[]");
      return Array.isArray(stored) ? stored.filter(value => typeof value === "string") : [];
    } catch {
      return [];
    }
  });
  function toggle(device: DeviceEntry) {
    const key = pinKey(device);
    const pinned = pins.includes(key);
    const next = pinned ? pins.filter(pin => pin !== key) : [key, ...pins];
    if (next.length > 3) {
      const known = new Set([...lists.lan, ...lists.cloud, ...lists.recent].map(pinKey));
      const missing = next.findIndex(pin => !known.has(pin));
      if (missing >= 0) next.splice(missing, 1);
    }
    if (next.length > 3) {
      notify("最多置顶 3 台，请先取消一台");
      return;
    }
    setPins(next);
    if (!pinned) onPin();
    notify(pinned ? "已取消置顶" : "已在所属列表置顶");
    try {
      localStorage.setItem(PINS_KEY, JSON.stringify(next));
    } catch {
      notify("无法保存置顶设置");
    }
  }
  return { pins, toggle };
}

const pictures = Object.entries(deviceRules).map(([name, pattern]) => ({
  matcher: new RegExp(pattern, "i"),
  src: new URL(`../../mobile/assets/devices/${name}.png`, import.meta.url).href,
}));

function DevicePicture({ device }: { device: DeviceEntry }) {
  const description = [device.account?.device_name, device.label, device.os].join(" ");
  const picture = pictures.find(({ matcher }) => matcher.test(description));
  return <img className="device-picture" src={picture?.src} alt="" draggable={false} />;
}

function relativeTime(timestamp: number) {
  const seconds = (Date.now() - timestamp) / 1000;
  if (seconds < 60) return "刚刚";
  if (seconds < 3600) return `${Math.floor(seconds / 60)} 分钟前`;
  if (seconds < 86400) return `${Math.floor(seconds / 3600)} 小时前`;
  return `${Math.floor(seconds / 86400)} 天前`;
}

const systemNames: Record<string, string> = { macos: "macOS", windows: "Windows", linux: "Linux" };

interface DeviceListProps {
  devices: DeviceEntry[];
  layout: "lan" | "recent" | "directory" | "history";
  pins: ReturnType<typeof useDevicePins>;
  onOpen: (device: DeviceEntry, quick: boolean) => void;
  onMenu: (event: MouseEvent, device: DeviceEntry) => void;
}

export function DeviceList({ devices, layout, pins, onOpen, onMenu }: DeviceListProps) {
  const cards = layout === "lan" || layout === "recent";
  const isHistory = layout === "history" || layout === "recent";
  const rank = (device: DeviceEntry) => {
    const position = pins.pins.indexOf(pinKey(device));
    return (device.unavailable ? 10 : 0) + (position < 0 ? 3 : position);
  };
  const sorted = layout === "history" ? devices : [...devices].sort((left, right) => rank(left) - rank(right));
  if (!devices.length) {
    return (
      <div className="device-empty">
        <IconMonitor size={26} />
        {isHistory ? "暂无最近连接" : "暂未发现局域网设备"}
        <span>{isHistory ? "输入设备 ID 或 IP 地址发起连接" : "请确认对方已启动 RemoteDesk，或点击「扫描局域网」"}</span>
      </div>
    );
  }
  return (
    <div className={cards ? "device-cards" : "device-rows"}>
      {sorted.map(device => {
        const pinned = pins.pins.includes(pinKey(device));
        const route = device.mode === "lan" ? "局域网" : "公网";
        const address = device.mode === "lan" ? device.address : formatDeviceId(device.address);
        const action = device.account ? "免密直连" : device.saved ? "密码连接" : "申请控制";
        const detail = isHistory && device.recent ? relativeTime(device.recent.lastUsedAt)
          : device.saved ? "已记住密码" : device.recent ? "曾连接" : device.account ? "同账号设备" : "新发现";
        const menu = (event: MouseEvent) => onMenu(event, device);
        return (
          <article key={`${device.mode}:${device.address}`} className={`device-entry${device.unavailable ? " unavailable" : ""}`} onContextMenu={menu}>
            <div className="device-network">
              <span className={`dot ${device.unavailable || !device.online ? "dot-off" : "dot-ok"}`} />
              {route}{device.os && ` · ${systemNames[device.os] || device.os}`}
            </div>
            <div className="device-tools">
              {layout !== "history" && (!device.unavailable || pinned) && (
                <button className="icon-btn pin-btn" aria-pressed={pinned} title={pinned ? "取消置顶" : "在所属列表置顶"} onClick={() => pins.toggle(device)}>
                  <svg width="15" height="15" viewBox="0 0 24 24" fill={pinned ? "currentColor" : "none"} stroke="currentColor" strokeWidth="1.75" strokeLinejoin="round" strokeLinecap="round">
                    <path d="M14 3 21 10 18 11 14 15 13 20 4 11 9 10 13 6Z M8.5 15.5 3 21" />
                  </svg>
                </button>
              )}
              <button className="icon-btn device-more" aria-label={`${device.label} 更多操作`} onClick={menu}>•••</button>
            </div>
            <button className="device-open" disabled={!!device.unavailable} onClick={() => onOpen(device, false)}>
              <DevicePicture device={device} />
              <span className="device-info">
                <strong title={device.label}>{device.label}</strong>
                <span title={address}>{address}</span>
              </span>
            </button>
            <div className="device-bottom">
              <span>{detail}</span>
              {device.unavailable ? <span>{device.unavailable}</span> : (
                <button className="device-go" onClick={() => onOpen(device, true)}>{action}<IconArrowRight size={14} /></button>
              )}
            </div>
          </article>
        );
      })}
    </div>
  );
}
