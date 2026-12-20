const int kDefaultLanWsPort = 19800;
const int kLanDiscoveryPort = 19801;

class LanPeer {
  final String deviceId;
  final String deviceName;
  final String os;
  final String ip;
  final int wsPort;
  final bool allowControl;
  final DateTime lastSeen;

  LanPeer({
    required this.deviceId,
    required this.deviceName,
    required this.os,
    required this.ip,
    required this.wsPort,
    required this.allowControl,
    required this.lastSeen,
  });

  String get addressLabel => wsPort == kDefaultLanWsPort ? ip : '$ip:$wsPort';
  bool get isMac => os.toLowerCase().contains('mac');
}

class AccountDevice {
  final String deviceId;
  final String deviceName;
  final String? alias;
  final String os;
  final bool online;
  final int lastSeenAt;

  AccountDevice({
    required this.deviceId,
    required this.deviceName,
    required this.alias,
    required this.os,
    required this.online,
    required this.lastSeenAt,
  });

  factory AccountDevice.fromJson(Map<String, dynamic> j) => AccountDevice(
    deviceId: (j['device_id'] ?? '').toString(),
    deviceName: (j['device_name'] ?? '未知设备').toString(),
    alias: (j['alias'] as String?)?.trim().isEmpty == true
        ? null
        : j['alias'] as String?,
    os: (j['os'] ?? 'windows').toString(),
    online: j['online'] == true,
    lastSeenAt: (j['last_seen_at'] as num?)?.toInt() ?? 0,
  );

  String get displayName =>
      (alias != null && alias!.isNotEmpty) ? alias! : deviceName;
  bool get isMac => os.toLowerCase().contains('mac');
}

class DeviceDestination {
  final String address;
  final String name;
  final String os;
  final String? deviceId;
  final bool relay;
  final int lastUsed;

  const DeviceDestination({
    required this.address,
    required this.name,
    required this.relay,
    this.deviceId,
    this.os = '',
    this.lastUsed = 0,
  });

  factory DeviceDestination.lan(LanPeer peer) => DeviceDestination(
    address: peer.addressLabel,
    name: peer.deviceName,
    os: peer.os,
    deviceId: peer.deviceId,
    relay: false,
  );

  factory DeviceDestination.account(AccountDevice device) => DeviceDestination(
    address: device.deviceId,
    deviceId: device.deviceId,
    name: device.deviceName,
    os: device.os,
    relay: true,
  );

  String get addressLabel => relay ? formatDeviceId(address) : address;
  String get route => relay ? '公网' : '局域网';

  static DeviceDestination? parse(String raw) {
    final value = raw.trim();
    final digits = value.replaceAll(RegExp(r'\s+'), '');
    if (RegExp(r'^\d{9}$').hasMatch(digits)) {
      return DeviceDestination(
        address: digits,
        name: formatDeviceId(digits),
        relay: true,
        deviceId: digits,
      );
    }
    final match = RegExp(
      r'^(?:(?:https?|wss?)://)?([\w.-]+)(?::(\d{1,5}))?/?$',
    ).firstMatch(value);
    if (match == null) return null;
    final host = match[1]!;
    if (RegExp(r'^[\d.]+$').hasMatch(host)) {
      final parts = host.split('.');
      if (parts.length != 4 ||
          parts.any(
            (part) => part.isEmpty || part.length > 3 || int.parse(part) > 255,
          )) {
        return null;
      }
    }
    final port = int.parse(match[2] ?? '$kDefaultLanWsPort');
    if (port < 1 || port > 65535) return null;
    final address = port == kDefaultLanWsPort ? host : '$host:$port';
    return DeviceDestination(address: address, name: address, relay: false);
  }

  Map<String, dynamic> toJson() => {
    'address': address,
    'name': name,
    'relay': relay,
    'os': os,
    'deviceId': deviceId,
    'lastUsed': lastUsed,
  };

  factory DeviceDestination.fromJson(Map<String, dynamic> data) =>
      DeviceDestination(
        address: data['address'],
        name: data['name'],
        relay: data['relay'],
        os: data['os'],
        deviceId: data['deviceId'],
        lastUsed: data['lastUsed'],
      );
}

enum SessionAuthMode { password, request, trusted }

class SessionTarget {
  final String mode; // 'lan' or 'relay'
  final String label;
  final String wsUrl;
  final SessionAuthMode authMode;
  final String password;
  final String requesterName;

  SessionTarget({
    required this.mode,
    required this.label,
    required this.wsUrl,
    required this.authMode,
    this.password = '',
    this.requesterName = 'RemoteDesk 手机端',
  });
}

String formatDeviceId(String id) {
  final clean = id.replaceAll(RegExp(r'\s+'), '');
  return clean.replaceAllMapped(RegExp(r'(\d{3})(?=\d)'), (m) => '${m[1]} ');
}

String normalizeHttpBase(String input) {
  final t = input.trim().replaceAll(RegExp(r'/+$'), '');
  if (t.startsWith('wss://')) return 'https://${t.substring(6)}';
  if (t.startsWith('ws://')) return 'http://${t.substring(5)}';
  if (t.startsWith('http://') || t.startsWith('https://')) return t;
  return 'http://$t';
}

String normalizeWsBase(String input) {
  final t = input.trim().replaceAll(RegExp(r'/+$'), '');
  if (t.startsWith('https://')) return 'wss://${t.substring(8)}';
  if (t.startsWith('http://')) return 'ws://${t.substring(7)}';
  if (t.startsWith('ws://') || t.startsWith('wss://')) return t;
  return 'ws://$t';
}

(String, int) parseHostAndPort(String raw) {
  final t = raw.trim().replaceFirst(RegExp(r'^(ws|wss|http|https)://'), '');
  final hostPart = t.split('/').first;
  final idx = hostPart.lastIndexOf(':');
  if (idx > 0) {
    final port = int.tryParse(hostPart.substring(idx + 1));
    if (port != null && port > 0 && port <= 65535) {
      return (hostPart.substring(0, idx), port);
    }
  }
  return (hostPart, kDefaultLanWsPort);
}
