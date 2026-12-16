import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models.dart';

class SessionPage extends StatefulWidget {
  final SessionTarget target;
  const SessionPage({super.key, required this.target});

  @override
  State<SessionPage> createState() => _SessionPageState();
}

enum _QualityPreset { smooth, balanced, hd }

class _SessionPageState extends State<SessionPage> {
  WebSocket? _ws;
  StreamSubscription? _sub;
  Timer? _statsTimer;

  String _connState = 'connecting'; // connecting | connected | error
  String _statusText = '正在建立连接...';
  String _remoteName = '';
  Uint8List? _frameBytes;
  int _remoteW = 1920;
  int _remoteH = 1080;

  int _framesThisSec = 0;
  int _bytesThisSec = 0;
  int _fps = 0;
  int? _rttMs;
  String _bandwidth = '0 KB/s';

  bool _trackpadMode = false;
  bool _hudExpanded = false;
  bool _showKeyboard = false;
  bool _landscape = false;
  _QualityPreset _preset = _QualityPreset.balanced;

  double _cursorX = 0.5;
  double _cursorY = 0.5;
  Offset _hudOffset = const Offset(12, 12);

  final _textCtrl = TextEditingController();
  final _textFocus = FocusNode();
  String _lastText = '';
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _remoteName = widget.target.label;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _connect();
  }

  @override
  void dispose() {
    _statsTimer?.cancel();
    _sub?.cancel();
    _ws?.close();
    _textCtrl.dispose();
    _textFocus.dispose();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  Map<String, dynamic> _presetPayload(_QualityPreset p) {
    switch (p) {
      case _QualityPreset.smooth:
        return {'fps': 25, 'quality': 48, 'max_width': 1280, 'prefer_h264': false};
      case _QualityPreset.balanced:
        return {'fps': 35, 'quality': 65, 'max_width': 1440, 'prefer_h264': false};
      case _QualityPreset.hd:
        return {'fps': 45, 'quality': 80, 'max_width': 1920, 'prefer_h264': false};
    }
  }

  Future<void> _connect() async {
    setState(() {
      _connState = 'connecting';
      _statusText = '正在连接远端主机...';
    });
    try {
      final ws = await WebSocket.connect(widget.target.wsUrl)
          .timeout(const Duration(seconds: 12));
      if (!mounted) {
        await ws.close();
        return;
      }
      _ws = ws;
      _sendAuth();

      _sub = ws.listen(
        _onMessage,
        onError: (_) {
          if (!mounted) return;
          setState(() {
            _connState = 'error';
            _statusText = '连接异常断开，请检查网络';
          });
        },
        onDone: () {
          if (!mounted) return;
          if (_connState == 'connected') {
            setState(() {
              _connState = 'error';
              _statusText = '远端连接已断开';
            });
          }
        },
      );

      _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() {
          _fps = _framesThisSec;
          _framesThisSec = 0;
          _bandwidth = _formatBw(_bytesThisSec);
          _bytesThisSec = 0;
        });
        _sendJson({'type': 'ping', 'ts': DateTime.now().millisecondsSinceEpoch});
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connState = 'error';
        _statusText = '无法连接到目标设备，请确认在线且网络可达';
      });
    }
  }

  void _sendAuth() {
    switch (widget.target.authMode) {
      case SessionAuthMode.trusted:
        setState(() => _statusText = '已连接，正在通过同账号免密票据进入...');
        _sendJson({'type': 'trusted_connect'});
        break;
      case SessionAuthMode.request:
        setState(() => _statusText = '已发送控制申请，等待对方在右下角弹窗同意...');
        _sendJson({
          'type': 'request_control',
          'requester_name': widget.target.requesterName,
        });
        break;
      case SessionAuthMode.password:
        setState(() => _statusText = '已连接，正在验证访问密码...');
        _sendJson({'type': 'auth', 'password': widget.target.password});
        break;
    }
  }

  void _onMessage(dynamic data) {
    if (!mounted) return;
    if (data is String) {
      try {
        final msg = jsonDecode(data) as Map<String, dynamic>;
        final type = msg['type']?.toString();
        if (type == 'waiting_approval') {
          setState(() {
            _connState = 'connecting';
            _statusText = msg['message']?.toString() ?? '等待对方同意控制请求...';
          });
        } else if (type == 'auth_result') {
          if (msg['ok'] == true) {
            final w = (msg['width'] as num?)?.toInt() ?? 1920;
            final h = (msg['height'] as num?)?.toInt() ?? 1080;
            setState(() {
              _connState = 'connected';
              _remoteName = (msg['device_name'] ?? _remoteName).toString();
              if (w > 0 && h > 0) {
                _remoteW = w;
                _remoteH = h;
              }
            });
            _sendJson({'type': 'stream_config', ..._presetPayload(_preset)});
          } else {
            setState(() {
              _connState = 'error';
              _statusText = msg['message']?.toString() ?? '验证失败';
            });
          }
        } else if (type == 'screen_info') {
          final w = (msg['width'] as num?)?.toInt() ?? _remoteW;
          final h = (msg['height'] as num?)?.toInt() ?? _remoteH;
          if (w > 0 && h > 0) {
            setState(() {
              _remoteW = w;
              _remoteH = h;
            });
          }
        } else if (type == 'pong') {
          final ts = (msg['ts'] as num?)?.toInt();
          if (ts != null) {
            setState(() => _rttMs = (DateTime.now().millisecondsSinceEpoch - ts).clamp(0, 9999));
          }
        } else if (type == 'clipboard_text') {
          final txt = msg['text']?.toString();
          if (txt != null && txt.isNotEmpty) {
            Clipboard.setData(ClipboardData(text: txt));
          }
        } else if (type == 'error') {
          setState(() {
            _connState = 'error';
            _statusText = msg['message']?.toString() ?? '会话错误';
          });
        }
      } catch (_) {}
    } else if (data is List<int>) {
      final bytes = data is Uint8List ? data : Uint8List.fromList(data);
      _bytesThisSec += bytes.length;
      if (bytes.length > 9 && bytes[0] == 1) {
        final bd = ByteData.sublistView(bytes);
        final w = bd.getUint32(1, Endian.big);
        final h = bd.getUint32(5, Endian.big);
        final payload = Uint8List.sublistView(bytes, 9);
        _framesThisSec += 1;
        setState(() {
          if (w > 0 && h > 0) {
            _remoteW = w;
            _remoteH = h;
          }
          _frameBytes = payload;
        });
      }
    }
  }

  void _sendJson(Map<String, dynamic> obj) {
    final ws = _ws;
    if (ws == null || ws.readyState != WebSocket.open) return;
    try {
      ws.add(jsonEncode(obj));
    } catch (_) {}
  }

  void _sendInput(Map<String, dynamic> event) {
    if (_connState != 'connected') return;
    _sendJson({'type': 'input', 'event': event});
  }

  (double, double) _toNormalized(Offset localPos, Size boxSize) {
    final videoAspect = _remoteW / _remoteH;
    final boxAspect = boxSize.width / boxSize.height;
    double drawW, drawH;
    if (boxAspect > videoAspect) {
      drawH = boxSize.height;
      drawW = drawH * videoAspect;
    } else {
      drawW = boxSize.width;
      drawH = drawW / videoAspect;
    }
    final offsetX = (boxSize.width - drawW) / 2;
    final offsetY = (boxSize.height - drawH) / 2;
    final nx = ((localPos.dx - offsetX) / drawW).clamp(0.0, 1.0);
    final ny = ((localPos.dy - offsetY) / drawH).clamp(0.0, 1.0);
    return (nx, ny);
  }

  void _clickAt(double x, double y, {String button = 'left'}) {
    _sendInput({'kind': 'mouse_down', 'button': button, 'x': x, 'y': y});
    _sendInput({'kind': 'mouse_up', 'button': button, 'x': x, 'y': y});
  }

  void _sendKeyTap(String key, String code) {
    _sendInput({'kind': 'key_down', 'key': key, 'code': code});
    _sendInput({'kind': 'key_up', 'key': key, 'code': code});
  }

  void _sendCombo(String modKey, String modCode, String key, String code) {
    _sendInput({'kind': 'key_down', 'key': modKey, 'code': modCode});
    _sendInput({'kind': 'key_down', 'key': key, 'code': code});
    _sendInput({'kind': 'key_up', 'key': key, 'code': code});
    _sendInput({'kind': 'key_up', 'key': modKey, 'code': modCode});
  }

  void _onVirtualTextChanged(String val) {
    if (val.length > _lastText.length) {
      final added = val.substring(_lastText.length);
      for (final ch in added.characters) {
        final code = _charToCode(ch);
        _sendKeyTap(ch, code);
      }
    } else if (val.length < _lastText.length) {
      final diff = _lastText.length - val.length;
      for (var i = 0; i < diff; i++) {
        _sendKeyTap('Backspace', 'Backspace');
      }
    }
    _lastText = val;
    if (val.length > 40) {
      _textCtrl.clear();
      _lastText = '';
    }
  }

  String _charToCode(String ch) {
    if (ch == ' ') return 'Space';
    if (ch == '\n') return 'Enter';
    final upper = ch.toUpperCase();
    if (upper.length == 1 && upper.codeUnitAt(0) >= 65 && upper.codeUnitAt(0) <= 90) {
      return 'Key$upper';
    }
    if (ch.length == 1 && ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57) {
      return 'Digit$ch';
    }
    return '';
  }

  Future<void> _syncLocalClipboardToRemote() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final txt = data?.text ?? '';
    if (txt.isEmpty) return;
    _sendJson({'type': 'clipboard_text', 'text': txt});
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已将手机剪贴板发送到电脑'), duration: Duration(seconds: 1)),
      );
    }
  }

  void _toggleOrientation() {
    setState(() => _landscape = !_landscape);
    if (_landscape) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
  }

  String _formatBw(int bytes) {
    if (bytes >= 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    if (bytes >= 1024) return '${(bytes / 1024).round()} KB/s';
    return '$bytes B/s';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final stageSize = Size(constraints.maxWidth, constraints.maxHeight);
                  return Stack(
                    children: [
                      // Remote screen canvas with pinch-to-zoom + touch/trackpad control
                      Positioned.fill(
                        child: InteractiveViewer(
                          minScale: 1.0,
                          maxScale: 4.0,
                          panEnabled: false,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapUp: (details) {
                              if (_trackpadMode) {
                                _clickAt(_cursorX, _cursorY);
                              } else {
                                final (nx, ny) = _toNormalized(details.localPosition, stageSize);
                                _cursorX = nx;
                                _cursorY = ny;
                                _clickAt(nx, ny);
                              }
                            },
                            onDoubleTap: () {
                              _clickAt(_cursorX, _cursorY);
                              _clickAt(_cursorX, _cursorY);
                            },
                            onLongPressStart: (details) {
                              if (_trackpadMode) {
                                _clickAt(_cursorX, _cursorY, button: 'right');
                              } else {
                                final (nx, ny) = _toNormalized(details.localPosition, stageSize);
                                _cursorX = nx;
                                _cursorY = ny;
                                _clickAt(nx, ny, button: 'right');
                              }
                              HapticFeedback.mediumImpact();
                            },
                            onPanStart: (details) {
                              if (!_trackpadMode) {
                                final (nx, ny) = _toNormalized(details.localPosition, stageSize);
                                _cursorX = nx;
                                _cursorY = ny;
                                _sendInput({'kind': 'mouse_down', 'button': 'left', 'x': nx, 'y': ny});
                              }
                            },
                            onPanUpdate: (details) {
                              final now = DateTime.now();
                              if (now.difference(_lastMoveSent).inMilliseconds < 18) return;
                              _lastMoveSent = now;
                              if (_trackpadMode) {
                                setState(() {
                                  _cursorX = (_cursorX + details.delta.dx / stageSize.width * 1.45)
                                      .clamp(0.0, 1.0);
                                  _cursorY = (_cursorY + details.delta.dy / stageSize.height * 1.45)
                                      .clamp(0.0, 1.0);
                                });
                                _sendInput({'kind': 'mouse_move', 'x': _cursorX, 'y': _cursorY});
                              } else {
                                final (nx, ny) = _toNormalized(details.localPosition, stageSize);
                                _cursorX = nx;
                                _cursorY = ny;
                                _sendInput({'kind': 'mouse_move', 'x': nx, 'y': ny});
                              }
                            },
                            onPanEnd: (_) {
                              if (!_trackpadMode) {
                                _sendInput({'kind': 'mouse_up', 'button': 'left', 'x': _cursorX, 'y': _cursorY});
                              }
                            },
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                if (_frameBytes != null)
                                  Image.memory(
                                    _frameBytes!,
                                    gaplessPlayback: true,
                                    fit: BoxFit.contain,
                                    filterQuality: FilterQuality.medium,
                                  )
                                else
                                  const SizedBox.expand(),
                                if (_trackpadMode && _connState == 'connected')
                                  _buildTrackpadCursor(stageSize),
                              ],
                            ),
                          ),
                        ),
                      ),

                      // Draggable & Inline-Expandable Glass HUD
                      Positioned(
                        left: _hudOffset.dx.clamp(8.0, (stageSize.width - 120).clamp(8.0, 2000.0)),
                        top: _hudOffset.dy.clamp(8.0, (stageSize.height - 56).clamp(8.0, 2000.0)),
                        child: GestureDetector(
                          onPanUpdate: (d) {
                            setState(() {
                              _hudOffset = Offset(
                                (_hudOffset.dx + d.delta.dx).clamp(8.0, stageSize.width - 120),
                                (_hudOffset.dy + d.delta.dy).clamp(8.0, stageSize.height - 56),
                              );
                            });
                          },
                          child: _buildHud(),
                        ),
                      ),

                      // Connecting / Error Overlay
                      if (_connState != 'connected')
                        Positioned.fill(
                          child: Container(
                            color: const Color(0xCC060B1D),
                            alignment: Alignment.center,
                            padding: const EdgeInsets.all(24),
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 340),
                              padding: const EdgeInsets.all(22),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_connState == 'connecting')
                                    const SizedBox(
                                      width: 28,
                                      height: 28,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2.6,
                                        color: Color(0xFF002BFF),
                                      ),
                                    )
                                  else
                                    const Icon(Icons.error_outline, color: Color(0xFFDC2626), size: 32),
                                  const SizedBox(height: 14),
                                  Text(
                                    _connState == 'connecting' ? '正在连接 $_remoteName' : '会话已中断',
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    _statusText,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(fontSize: 13, color: Color(0xFF475569)),
                                  ),
                                  const SizedBox(height: 18),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.end,
                                    children: [
                                      if (_connState == 'error')
                                        TextButton(
                                          onPressed: _connect,
                                          child: const Text('重试'),
                                        ),
                                      const SizedBox(width: 8),
                                      FilledButton(
                                        onPressed: () => Navigator.of(context).pop(),
                                        child: const Text('返回'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),

            // Bottom Virtual Keyboard & PC Shortcut Bar
            if (_showKeyboard) _buildKeyboardBar(),
          ],
        ),
      ),
    );
  }

  Widget _buildTrackpadCursor(Size stageSize) {
    final videoAspect = _remoteW / _remoteH;
    final boxAspect = stageSize.width / stageSize.height;
    double drawW, drawH;
    if (boxAspect > videoAspect) {
      drawH = stageSize.height;
      drawW = drawH * videoAspect;
    } else {
      drawW = stageSize.width;
      drawH = drawW / videoAspect;
    }
    final ox = (stageSize.width - drawW) / 2;
    final oy = (stageSize.height - drawH) / 2;
    return Positioned(
      left: ox + _cursorX * drawW - 8,
      top: oy + _cursorY * drawH - 8,
      child: IgnorePointer(
        child: Container(
          width: 16,
          height: 16,
          decoration: BoxDecoration(
            color: const Color(0xFF002BFF),
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 2),
            boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 4)],
          ),
        ),
      ),
    );
  }

  Widget _buildHud() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xEB0A1230),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0x556E8CFF)),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 12)],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.drag_indicator, size: 15, color: Colors.white54),
          const SizedBox(width: 4),
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: _connState == 'connected' ? const Color(0xFF22C55E) : const Color(0xFFEF4444),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            _hudExpanded
                ? '$_fps FPS${_rttMs != null ? " · ${_rttMs}ms" : ""} · $_bandwidth'
                : '$_fps FPS',
            style: const TextStyle(color: Color(0xFFDBE6FF), fontSize: 11.5, fontFamily: 'monospace'),
          ),
          const SizedBox(width: 6),
          _hudBtn(
            icon: _trackpadMode ? Icons.touch_app : Icons.mouse,
            active: _trackpadMode,
            tip: _trackpadMode ? '触控板模式' : '直点模式',
            onTap: () => setState(() => _trackpadMode = !_trackpadMode),
          ),
          _hudBtn(
            icon: Icons.keyboard,
            active: _showKeyboard,
            tip: '键盘与快捷键',
            onTap: () {
              setState(() => _showKeyboard = !_showKeyboard);
              if (_showKeyboard) {
                Future.delayed(const Duration(milliseconds: 80), () => _textFocus.requestFocus());
              } else {
                _textFocus.unfocus();
              }
            },
          ),
          if (_hudExpanded) ...[
            _hudBtn(
              icon: Icons.screen_rotation,
              active: _landscape,
              tip: '横竖屏切换',
              onTap: _toggleOrientation,
            ),
            _hudBtn(
              icon: Icons.content_paste_go,
              tip: '发送剪贴板',
              onTap: _syncLocalClipboardToRemote,
            ),
            _hudBtn(
              icon: Icons.ads_click,
              tip: '鼠标右键',
              onTap: () => _clickAt(_cursorX, _cursorY, button: 'right'),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: GestureDetector(
                onTap: () {
                  final next = _QualityPreset.values[(_preset.index + 1) % 3];
                  setState(() => _preset = next);
                  _sendJson({'type': 'stream_config', ..._presetPayload(next)});
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFF002BFF),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    _preset == _QualityPreset.smooth
                        ? '流畅'
                        : _preset == _QualityPreset.balanced
                            ? '平衡'
                            : '高清',
                    style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ),
          ],
          _hudBtn(
            icon: _hudExpanded ? Icons.chevron_left : Icons.chevron_right,
            active: _hudExpanded,
            tip: _hudExpanded ? '收起' : '展开更多',
            onTap: () => setState(() => _hudExpanded = !_hudExpanded),
          ),
          _hudBtn(
            icon: Icons.power_settings_new,
            danger: true,
            tip: '断开',
            onTap: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  Widget _hudBtn({
    required IconData icon,
    required String tip,
    required VoidCallback onTap,
    bool active = false,
    bool danger = false,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(99),
        child: Tooltip(
          message: tip,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: danger
                  ? const Color(0x44EF4444)
                  : active
                      ? const Color(0xFF002BFF)
                      : Colors.white12,
            ),
            child: Icon(
              icon,
              size: 15,
              color: danger ? const Color(0xFFFCA5A5) : Colors.white,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildKeyboardBar() {
    return Container(
      color: const Color(0xFF0A1230),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _keyChip('Esc', () => _sendKeyTap('Escape', 'Escape')),
                _keyChip('Tab', () => _sendKeyTap('Tab', 'Tab')),
                _keyChip('Win', () => _sendKeyTap('Meta', 'MetaLeft')),
                _keyChip('Ctrl+C', () => _sendCombo('Control', 'ControlLeft', 'c', 'KeyC')),
                _keyChip('Ctrl+V', () => _sendCombo('Control', 'ControlLeft', 'v', 'KeyV')),
                _keyChip('Ctrl+Z', () => _sendCombo('Control', 'ControlLeft', 'z', 'KeyZ')),
                _keyChip('Alt+Tab', () => _sendCombo('Alt', 'AltLeft', 'Tab', 'Tab')),
                _keyChip('↑', () => _sendKeyTap('ArrowUp', 'ArrowUp')),
                _keyChip('↓', () => _sendKeyTap('ArrowDown', 'ArrowDown')),
                _keyChip('←', () => _sendKeyTap('ArrowLeft', 'ArrowLeft')),
                _keyChip('→', () => _sendKeyTap('ArrowRight', 'ArrowRight')),
                _keyChip('滚轮↑', () => _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': -120})),
                _keyChip('滚轮↓', () => _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': 120})),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 36,
                  child: TextField(
                    controller: _textCtrl,
                    focusNode: _textFocus,
                    onChanged: _onVirtualTextChanged,
                    onSubmitted: (_) => _sendKeyTap('Enter', 'Enter'),
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: '在此输入文字实时发送到电脑...',
                      hintStyle: const TextStyle(color: Colors.white54, fontSize: 12.5),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
                      filled: true,
                      fillColor: Colors.white12,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _keyChip('退格', () => _sendKeyTap('Backspace', 'Backspace')),
              _keyChip('回车', () => _sendKeyTap('Enter', 'Enter')),
            ],
          ),
        ],
      ),
    );
  }

  Widget _keyChip(String label, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFF19295A),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: const Color(0x446E8CFF)),
          ),
          child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 12)),
        ),
      ),
    );
  }
}
