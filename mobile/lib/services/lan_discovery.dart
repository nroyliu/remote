import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../models.dart';

typedef LanAddress = ({String name, String address});

bool _isPrivateIpv4(String value) {
  final ip = InternetAddress.tryParse(value);
  if (ip == null || ip.type != InternetAddressType.IPv4) return false;
  final bytes = ip.rawAddress;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168);
}

LanAddress? selectLanAddress(
  Iterable<LanAddress> addresses, {
  required bool ios,
}) {
  final local = addresses.where((item) => _isPrivateIpv4(item.address));
  if (ios) {
    return local.where((item) => item.name == 'en0').firstOrNull ??
        local
            .where((item) => RegExp(r'^en\d+$').hasMatch(item.name))
            .firstOrNull;
  }
  return local.where((item) => item.name.startsWith('wlan')).firstOrNull ??
      local.firstOrNull;
}

void _trace(String message) {
  if (const bool.fromEnvironment('LAN_DIAGNOSTICS')) {
    debugPrint('[LAN] $message');
  }
}

class LanDiscoveryService {
  RawDatagramSocket? _socket;
  final Map<String, LanPeer> _peers = {};
  final _controller = StreamController<List<LanPeer>>.broadcast();
  Timer? _refresh;
  Timer? _retry;
  int _generation = 0;
  Future<void>? _scan;
  HttpClient? _client;
  final hint = ValueNotifier<String>('正在查找局域网设备…');

  Stream<List<LanPeer>> get peersStream => _controller.stream;
  List<LanPeer> get currentPeers => _sortedPeers();

  void setVisible(bool visible) {
    if (visible == (_refresh != null) || _controller.isClosed) return;
    _trace('visible=$visible');
    _generation++;
    _refresh?.cancel();
    _refresh = null;
    _retry?.cancel();
    _client?.close(force: true);
    _client = null;
    _scan = null;
    _socket?.close();
    _socket = null;
    if (!visible) return;
    hint.value = '正在查找局域网设备…';
    _refresh = Timer.periodic(const Duration(seconds: 4), (_) => probeNow());
    unawaited(probeNow());
    _retry = Timer(
      const Duration(milliseconds: 600),
      () => _probeUdp(_generation),
    );
  }

  Future<void> probeNow() {
    if (_refresh == null) return Future.value();
    final pending = _scan;
    if (pending != null) return pending;
    final cutoff = DateTime.now().subtract(const Duration(seconds: 12));
    final before = _peers.length;
    _peers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
    if (before != _peers.length) _controller.add(_sortedPeers());

    final generation = _generation;
    unawaited(_probeUdp(generation));
    return _scan = _scanLocalSubnet(generation).whenComplete(() {
      if (generation == _generation) _scan = null;
    });
  }

  Future<void> _probeUdp(int generation) async {
    if (_socket == null) {
      for (final port in [kLanDiscoveryPort, 0]) {
        try {
          final socket = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4,
            port,
          );
          if (generation != _generation || _socket != null) {
            socket.close();
            return;
          }
          _socket = socket;
          socket.listen(
            (event) {
              if (event != RawSocketEvent.read || socket != _socket) return;
              final packet = socket.receive();
              if (packet != null) _handlePacket(packet);
            },
            onError: (_) {
              if (_socket == socket) _socket = null;
              socket.close();
            },
          );
          break;
        } on SocketException {
          // A busy discovery port can still receive unicast replies on a free port.
        }
      }
    }
    final socket = _socket;
    if (socket == null || generation != _generation) return;
    try {
      socket.broadcastEnabled = true;
      socket.send(
        utf8.encode('{"kind":"discover"}'),
        InternetAddress('255.255.255.255'),
        kLanDiscoveryPort,
      );
    } on SocketException catch (error) {
      _trace('UDP error=${error.osError?.errorCode}');
      socket.close();
      _socket = null;
    }
  }

  Future<void> _scanLocalSubnet(int generation) async {
    if (generation != _generation || _controller.isClosed) return;
    List<NetworkInterface> interfaces;
    try {
      interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
        includeLinkLocal: false,
      );
    } on SocketException {
      if (generation == _generation) hint.value = '无法读取网络信息，请检查 Wi-Fi 连接';
      return;
    }
    if (generation != _generation) return;
    final addresses = [
      for (final network in interfaces)
        for (final ip in network.addresses)
          (name: network.name, address: ip.address),
    ];
    final local = selectLanAddress(addresses, ios: Platform.isIOS);
    _trace(
      'private=${addresses.where((item) => _isPrivateIpv4(item.address)).map((item) => item.name).toList()} selected=${local?.name}',
    );
    if (local == null) {
      hint.value = '未找到可用的局域网地址，请检查 Wi-Fi 连接';
      return;
    }
    final prefix = local.address.split('.').take(3).join('.');
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 260)
      ..userAgent = 'RemoteDesk-Mobile';
    _client = client;
    try {
      for (var start = 1; start < 255; start += 24) {
        if (generation != _generation) return;
        await Future.wait([
          for (var last = start; last < start + 24 && last < 255; last++)
            if ('$prefix.$last' != local.address)
              _probeInfo(client, '$prefix.$last', generation),
        ]);
      }
      if (generation != _generation) return;
      _trace('round complete peers=${_peers.length}');
      hint.value = Platform.isIOS
          ? '请确认电脑和手机在同一局域网，并在设置中允许 RemoteDesk 访问「本地网络」'
          : '请确认电脑和手机在同一局域网，且电脑端已启动';
    } finally {
      if (_client == client) {
        client.close(force: true);
        _client = null;
      }
    }
  }

  Future<void> _probeInfo(
    HttpClient client,
    String host,
    int generation,
  ) async {
    try {
      final request = await client
          .getUrl(Uri.parse('http://$host:$kDefaultLanWsPort/info'))
          .timeout(const Duration(milliseconds: 420));
      request.followRedirects = false;
      request.persistentConnection = false;
      final response = await request.close().timeout(
        const Duration(milliseconds: 420),
      );
      if (response.statusCode != 200 || response.contentLength > 8192) return;
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(milliseconds: 420));
      if (generation != _generation) return;
      final parsed = jsonDecode(body);
      if (parsed is Map<String, dynamic> &&
          parsed['device_id'] != null &&
          parsed['ws_port'] != null) {
        _acceptBeacon(parsed, host);
      }
    } catch (_) {
      // Most addresses are expected to refuse or time out.
    }
  }

  void _handlePacket(Datagram dg) {
    try {
      final txt = utf8.decode(dg.data);
      final parsed = jsonDecode(txt);
      if (parsed is! Map) return;
      final packet = Map<String, dynamic>.from(parsed);
      Map<String, dynamic>? beacon;
      if (packet['kind'] == 'beacon') {
        beacon = packet;
      } else if (packet.containsKey('device_id') &&
          packet.containsKey('ws_port')) {
        beacon = packet;
      }
      if (beacon == null) return;
      final id = (beacon['device_id'] ?? '').toString();
      if (id.isEmpty) return;
      _acceptBeacon(beacon, dg.address.address);
    } catch (_) {}
  }

  void _acceptBeacon(Map<String, dynamic> beacon, String host) {
    try {
      final id = (beacon['device_id'] ?? '').toString();
      if (id.isEmpty) return;
      _peers[id] = LanPeer(
        deviceId: id,
        deviceName: (beacon['device_name'] ?? host).toString(),
        os: (beacon['os'] ?? 'windows').toString(),
        ip: host,
        wsPort: (beacon['ws_port'] as num?)?.toInt() ?? kDefaultLanWsPort,
        allowControl: beacon['allow_control'] != false,
        lastSeen: DateTime.now(),
      );
      _controller.add(_sortedPeers());
    } catch (_) {}
  }

  List<LanPeer> _sortedPeers() {
    final list = _peers.values.toList()
      ..sort((a, b) => a.deviceName.compareTo(b.deviceName));
    return list;
  }

  void dispose() {
    setVisible(false);
    hint.dispose();
    _controller.close();
  }
}
