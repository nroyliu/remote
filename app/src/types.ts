export interface AppStatus {
  device_id: string;
  device_name: string;
  os: string;
  lan_ip: string;
  lan_port: number;
  password: string;
  allow_control: boolean;
  local_mouse_priority: boolean;
  auto_start: boolean;
  relay_enabled: boolean;
  relay_url: string;
  relay_key: string;
  relay_status: string;
  account_username: string;
  account_token: string;
}

export interface AccountDevice {
  device_id: string;
  device_name: string;
  alias?: string | null;
  os: string;
  online: boolean;
  last_seen_at: number;
}

export interface LanPeer {
  device_id: string;
  device_name: string;
  os: string;
  ip: string;
  ws_port: number;
  allow_control: boolean;
  last_seen_unix: number;
}

export interface SessionTarget {
  mode: "lan" | "relay";
  label: string;
  wsUrl: string;
  authMode: "password" | "request" | "trusted";
  password: string;
  requesterName: string;
}

export function formatDeviceId(id: string): string {
  const clean = id.replace(/\s+/g, "");
  return clean.replace(/(\d{3})(?=\d)/g, "$1 ");
}

export function normalizeWsBase(input: string): string {
  const trimmed = input.trim().replace(/\/+$/, "");
  if (trimmed.startsWith("https://")) return "wss://" + trimmed.slice(8);
  if (trimmed.startsWith("http://")) return "ws://" + trimmed.slice(7);
  if (trimmed.startsWith("ws://") || trimmed.startsWith("wss://")) return trimmed;
  return "ws://" + trimmed;
}

export function normalizeHttpBase(input: string): string {
  const trimmed = input.trim().replace(/\/+$/, "");
  if (trimmed.startsWith("wss://")) return "https://" + trimmed.slice(6);
  if (trimmed.startsWith("ws://")) return "http://" + trimmed.slice(5);
  if (trimmed.startsWith("http://") || trimmed.startsWith("https://")) return trimmed;
  return "http://" + trimmed;
}
