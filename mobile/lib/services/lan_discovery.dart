import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../models.dart';

class LanDiscoveryService {
  RawDatagramSocket? _socket;
  final Map<String, LanPeer> _peers = {};
  final _controller = StreamController<List<LanPeer>>.broadcast();
  Timer? _refresh;
  Timer? _retry;
  int _generation = 0;

  Stream<List<LanPeer>> get peersStream => _controller.stream;
  List<LanPeer> get currentPeers => _sortedPeers();

  void setVisible(bool visible) {
    _generation++;
    _refresh?.cancel();
    _retry?.cancel();
    _socket?.close();
    _socket = null;
    if (!visible || _controller.isClosed) return;
    probeNow();
    _retry = Timer(const Duration(milliseconds: 600), probeNow);
    _refresh = Timer.periodic(const Duration(seconds: 4), (_) => probeNow());
  }

  Future<void> probeNow() async {
    if (_controller.isClosed) return;
    final cutoff = DateTime.now().subtract(const Duration(seconds: 12));
    final before = _peers.length;
    _peers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
    if (before != _peers.length) _controller.add(_sortedPeers());

    final generation = _generation;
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
    if (socket == null) return;
    try {
      socket.broadcastEnabled = true;
      socket.send(
        utf8.encode('{"kind":"discover"}'),
        InternetAddress('255.255.255.255'),
        kLanDiscoveryPort,
      );
    } on SocketException {
      socket.close();
      _socket = null;
    }
  }

  void _handlePacket(Datagram dg) {
    try {
      final txt = utf8.decode(dg.data);
      final parsed = jsonDecode(txt);
      if (parsed is! Map<String, dynamic>) return;
      Map<String, dynamic>? beacon;
      if (parsed['kind'] == 'beacon') {
        beacon = parsed;
      } else if (parsed.containsKey('device_id') &&
          parsed.containsKey('ws_port')) {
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
    setVisible(false);
    _controller.close();
  }
}
