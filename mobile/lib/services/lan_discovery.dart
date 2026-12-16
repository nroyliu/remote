import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../models.dart';

class LanDiscoveryService {
  RawDatagramSocket? _socket;
  final Map<String, LanPeer> _peers = {};
  final _controller = StreamController<List<LanPeer>>.broadcast();
  Timer? _pruneTimer;

  Stream<List<LanPeer>> get peersStream => _controller.stream;
  List<LanPeer> get currentPeers => _sortedPeers();

  Future<void> start() async {
    if (_socket != null) return;
    try {
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        kLanDiscoveryPort,
        reuseAddress: true,
        reusePort: false,
      );
      _socket!.broadcastEnabled = true;
      _socket!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _socket?.receive();
        if (dg == null) return;
        _handlePacket(dg);
      });
    } catch (_) {
      // Fallback: bind ephemeral port for active broadcast probe
      try {
        _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        _socket!.broadcastEnabled = true;
        _socket!.listen((event) {
          if (event != RawSocketEvent.read) return;
          final dg = _socket?.receive();
          if (dg == null) return;
          _handlePacket(dg);
        });
      } catch (_) {}
    }

    _pruneTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      final cutoff = DateTime.now().subtract(const Duration(seconds: 12));
      final before = _peers.length;
      _peers.removeWhere((_, p) => p.lastSeen.isBefore(cutoff));
      if (_peers.length != before) {
        _controller.add(_sortedPeers());
      }
    });

    probeNow();
  }

  void probeNow() {
    final sock = _socket;
    if (sock == null) return;
    final payload = utf8.encode(jsonEncode({'kind': 'discover'}));
    try {
      sock.send(payload, InternetAddress('255.255.255.255'), kLanDiscoveryPort);
    } catch (_) {}
  }

  void _handlePacket(Datagram dg) {
    try {
      final txt = utf8.decode(dg.data);
      final parsed = jsonDecode(txt);
      if (parsed is! Map<String, dynamic>) return;
      Map<String, dynamic>? beacon;
      if (parsed['kind'] == 'beacon') {
        beacon = parsed;
      } else if (parsed.containsKey('device_id') && parsed.containsKey('ws_port')) {
        beacon = parsed;
      }
      if (beacon == null) return;
      final id = (beacon['device_id'] ?? '').toString();
      if (id.isEmpty) return;
      _peers[id] = LanPeer(
        deviceId: id,
        deviceName: (beacon['device_name'] ?? dg.address.address).toString(),
        os: (beacon['os'] ?? 'windows').toString(),
        ip: dg.address.address,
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
    _pruneTimer?.cancel();
    _socket?.close();
    _socket = null;
    _controller.close();
  }
}
