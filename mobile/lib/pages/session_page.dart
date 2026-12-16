import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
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
  static const _kSentinel = '\u200B'; // Zero-width space to detect Backspace on empty field

  WebSocket? _ws;
  StreamSubscription? _sub;
  Timer? _statsTimer;

  String _connState = 'connecting'; // connecting | connected | error
  String _statusText = '正在建立连接...';
  String _remoteName = '';
  ui.Image? _frameImage;
  bool _decodingFrame = false;
  Uint8List? _pendingFrameBytes;
  int _remoteW = 1920;
  int _remoteH = 1080;

  int _framesThisSec = 0;
  int _bytesThisSec = 0;
  int _fps = 0;
  int? _rttMs;
  String _bandwidth = '0 KB/s';

  // Default to trackpad pointer mode (like a laptop touchpad)
  bool _trackpadMode = true;
  bool _hudExpanded = false;
  bool _showKeyboard = false;
  bool _landscape = false;
  _QualityPreset _preset = _QualityPreset.balanced;

  // Remote normalized cursor (0..1)
  double _cursorX = 0.5;
  double _cursorY = 0.5;

  // Pinch-to-zoom & pan transform state (managed natively without gesture conflicts)
  double _scale = 1.0;
  Offset _pan = Offset.zero;
  double _scaleStart = 1.0;
  Offset _panStart = Offset.zero;
  Offset _focalStart = Offset.zero;
  Offset _lastPointerPos = Offset.zero;
  bool _isTwoFingerGesture = false;
  bool _isDirectDragging = false;
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);

  Offset? _hudOffset;

  final _imeCtrl = TextEditingController(text: _kSentinel);
  final _imeFocus = FocusNode();
  bool _suppressIme = false;

  @override
  void initState() {
    super.initState();
    _remoteName = widget.target.label;
    _imeCtrl.selection = const TextSelection.collapsed(offset: 1);
    _imeCtrl.addListener(_handleImeUpdate);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _connect();
  }

  @override
  void dispose() {
    _imeCtrl.removeListener(_handleImeUpdate);
    _statsTimer?.cancel();
    _sub?.cancel();
    _ws?.close();
    _frameImage?.dispose();
    _frameImage = null;
    _imeCtrl.dispose();
    _imeFocus.dispose();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  Map<String, dynamic> _presetPayload(_QualityPreset p) {
    switch (p) {
      case _QualityPreset.smooth:
        return {'fps': 25, 'quality': 60, 'max_width': 1280, 'prefer_h264': false};
      case _QualityPreset.balanced:
        return {'fps': 35, 'quality': 78, 'max_width': 1920, 'prefer_h264': false};
      case _QualityPreset.hd:
        return {'fps': 30, 'quality': 92, 'max_width': 3840, 'prefer_h264': false};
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

      _statsTimer?.cancel();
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
    } catch (_) {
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
        if (w > 0 && h > 0 && (w != _remoteW || h != _remoteH)) {
          _remoteW = w;
          _remoteH = h;
        }
        _enqueueFrameDecode(payload);
      }
    }
  }

  void _enqueueFrameDecode(Uint8List jpegBytes) {
    if (_decodingFrame) {
      _pendingFrameBytes = jpegBytes;
      return;
    }
    _decodingFrame = true;
    ui.decodeImageFromList(jpegBytes, (ui.Image decoded) {
      if (!mounted) {
        decoded.dispose();
        return;
      }
      final prev = _frameImage;
      _framesThisSec += 1;
      setState(() {
        _frameImage = decoded;
      });
      prev?.dispose();
      _decodingFrame = false;
      final next = _pendingFrameBytes;
      if (next != null) {
        _pendingFrameBytes = null;
        _enqueueFrameDecode(next);
      }
    });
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

  // Video draw rect inside the unscaled stage
  Rect _videoRect(Size stageSize) {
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
    return Rect.fromLTWH(
      (stageSize.width - drawW) / 2,
      (stageSize.height - drawH) / 2,
      drawW,
      drawH,
    );
  }

  // Convert screen touch position (taking zoom & pan into account) -> normalized (0..1)
  (double, double) _screenToNormalized(Offset screenPos, Size stageSize) {
    final unscaled = (screenPos - _pan) / _scale;
    final vr = _videoRect(stageSize);
    final nx = ((unscaled.dx - vr.left) / vr.width).clamp(0.0, 1.0);
    final ny = ((unscaled.dy - vr.top) / vr.height).clamp(0.0, 1.0);
    return (nx, ny);
  }

  Offset _clampPan(Offset pan, double scale, Size stageSize) {
    if (scale <= 1.001) return Offset.zero;
    final minX = stageSize.width * (1.0 - scale);
    final minY = stageSize.height * (1.0 - scale);
    return Offset(pan.dx.clamp(minX, 0.0), pan.dy.clamp(minY, 0.0));
  }

  void _resetZoom() {
    setState(() {
      _scale = 1.0;
      _pan = Offset.zero;
    });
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

  /// Reliably handles Android/iOS IME input (Samsung Keyboard, Gboard, Chinese Pinyin, etc.)
  void _handleImeUpdate() {
    if (_suppressIme) return;
    final val = _imeCtrl.value;
    // Wait until IME finishes composing (e.g. Chinese Pinyin selection)
    if (val.composing.isValid && !val.composing.isCollapsed) {
      return;
    }

    final text = val.text;
    if (text == _kSentinel) return;

    if (text.isEmpty) {
      // User tapped Backspace on the phone keyboard!
      _sendKeyTap('Backspace', 'Backspace');
    } else {
      final committed = text.replaceAll(_kSentinel, '');
      if (committed.isNotEmpty) {
        _sendCommittedText(committed);
      }
    }

    // Reset back to sentinel so input box never accumulates text
    _suppressIme = true;
    _imeCtrl.value = const TextEditingValue(
      text: _kSentinel,
      selection: TextSelection.collapsed(offset: 1),
    );
    _suppressIme = false;
  }

  void _sendCommittedText(String text) {
    // Check if pure printable ASCII so even older hosts without InputEvent::Text work cleanly
    final isPureAscii = text.codeUnits.every((c) => c >= 32 && c <= 126 || c == 10);
    if (isPureAscii) {
      for (final ch in text.characters) {
        _sendAsciiChar(ch);
      }
    } else {
      // Unicode / Chinese / Emoji -> native enigo.text() on host
      _sendInput({'kind': 'text', 'text': text});
    }
  }

  void _sendAsciiChar(String ch) {
    if (ch == '\n') {
      _sendKeyTap('Enter', 'Enter');
      return;
    }
    if (ch == ' ') {
      _sendKeyTap(' ', 'Space');
      return;
    }
    final codeUnit = ch.codeUnitAt(0);
    // Uppercase A-Z
    if (codeUnit >= 65 && codeUnit <= 90) {
      _sendCombo('Shift', 'ShiftLeft', ch, 'Key$ch');
      return;
    }
    // Lowercase a-z
    if (codeUnit >= 97 && codeUnit <= 122) {
      _sendKeyTap(ch, 'Key${ch.toUpperCase()}');
      return;
    }
    // Digits 0-9
    if (codeUnit >= 48 && codeUnit <= 57) {
      _sendKeyTap(ch, 'Digit$ch');
      return;
    }
    // Shifted symbols & punctuation
    const shiftedMap = <String, String>{
      '!': 'Digit1',
      '@': 'Digit2',
      '#': 'Digit3',
      '\$': 'Digit4',
      '%': 'Digit5',
      '^': 'Digit6',
      '&': 'Digit7',
      '*': 'Digit8',
      '(': 'Digit9',
      ')': 'Digit0',
      '_': 'Minus',
      '+': 'Equal',
      '{': 'BracketLeft',
      '}': 'BracketRight',
      '|': 'Backslash',
      ':': 'Semicolon',
      '"': 'Quote',
      '<': 'Comma',
      '>': 'Period',
      '?': 'Slash',
      '~': 'Backquote',
    };
    const plainMap = <String, String>{
      '-': 'Minus',
      '=': 'Equal',
      '[': 'BracketLeft',
      ']': 'BracketRight',
      '\\': 'Backslash',
      ';': 'Semicolon',
      "'": 'Quote',
      ',': 'Comma',
      '.': 'Period',
      '/': 'Slash',
      '`': 'Backquote',
    };
    if (shiftedMap.containsKey(ch)) {
      _sendCombo('Shift', 'ShiftLeft', ch, shiftedMap[ch]!);
    } else if (plainMap.containsKey(ch)) {
      _sendKeyTap(ch, plainMap[ch]!);
    } else {
      _sendInput({'kind': 'text', 'text': ch});
    }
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
                  final vr = _videoRect(stageSize);
                  return Stack(
                    children: [
                      // Unified Pinch-Zoom + Pan + Trackpad/Direct-Touch Stage
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapUp: (details) {
                            if (_trackpadMode) {
                              _clickAt(_cursorX, _cursorY);
                            } else {
                              final (nx, ny) = _screenToNormalized(details.localPosition, stageSize);
                              setState(() {
                                _cursorX = nx;
                                _cursorY = ny;
                              });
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
                              final (nx, ny) = _screenToNormalized(details.localPosition, stageSize);
                              setState(() {
                                _cursorX = nx;
                                _cursorY = ny;
                              });
                              _clickAt(nx, ny, button: 'right');
                            }
                            HapticFeedback.mediumImpact();
                          },
                          onScaleStart: (details) {
                            _isTwoFingerGesture = details.pointerCount >= 2;
                            _scaleStart = _scale;
                            _panStart = _pan;
                            _focalStart = details.localFocalPoint;
                            _lastPointerPos = details.localFocalPoint;
                            _isDirectDragging = false;

                            if (!_isTwoFingerGesture && !_trackpadMode && _scale <= 1.02) {
                              final (nx, ny) =
                                  _screenToNormalized(details.localFocalPoint, stageSize);
                              setState(() {
                                _cursorX = nx;
                                _cursorY = ny;
                              });
                              _isDirectDragging = true;
                              _sendInput({
                                'kind': 'mouse_down',
                                'button': 'left',
                                'x': nx,
                                'y': ny,
                              });
                            }
                          },
                          onScaleUpdate: (details) {
                            // Two fingers: smooth pinch-to-zoom + pan!
                            if (details.pointerCount >= 2) {
                              if (!_isTwoFingerGesture) {
                                _isTwoFingerGesture = true;
                                if (_isDirectDragging) {
                                  _isDirectDragging = false;
                                  _sendInput({
                                    'kind': 'mouse_up',
                                    'button': 'left',
                                    'x': _cursorX,
                                    'y': _cursorY,
                                  });
                                }
                                _scaleStart = _scale;
                                _panStart = _pan;
                                _focalStart = details.localFocalPoint;
                              }
                              final nextScale = (_scaleStart * details.scale).clamp(1.0, 10.0);
                              final focalInContent = (_focalStart - _panStart) / _scaleStart;
                              final rawPan =
                                  details.localFocalPoint - focalInContent * nextScale;
                              setState(() {
                                _scale = nextScale;
                                _pan = _clampPan(rawPan, nextScale, stageSize);
                              });
                              return;
                            }

                            if (_isTwoFingerGesture) return;

                            final delta = details.localFocalPoint - _lastPointerPos;
                            _lastPointerPos = details.localFocalPoint;

                            if (_trackpadMode) {
                              // Laptop-style relative trackpad cursor movement (finer when zoomed in)
                              final sensitivity = 1.35 / _scale.clamp(1.0, 6.0);
                              final nextX =
                                  (_cursorX + delta.dx / vr.width * sensitivity).clamp(0.0, 1.0);
                              final nextY =
                                  (_cursorY + delta.dy / vr.height * sensitivity).clamp(0.0, 1.0);
                              setState(() {
                                _cursorX = nextX;
                                _cursorY = nextY;
                              });
                              final now = DateTime.now();
                              if (now.difference(_lastMoveSent).inMilliseconds >= 16) {
                                _lastMoveSent = now;
                                _sendInput({'kind': 'mouse_move', 'x': nextX, 'y': nextY});
                              }
                            } else if (_scale > 1.02 && !_isDirectDragging) {
                              // Direct mode while zoomed in: 1-finger pans the zoomed viewport
                              setState(() {
                                _pan = _clampPan(_pan + delta, _scale, stageSize);
                              });
                            } else if (_isDirectDragging) {
                              final (nx, ny) =
                                  _screenToNormalized(details.localFocalPoint, stageSize);
                              setState(() {
                                _cursorX = nx;
                                _cursorY = ny;
                              });
                              final now = DateTime.now();
                              if (now.difference(_lastMoveSent).inMilliseconds >= 16) {
                                _lastMoveSent = now;
                                _sendInput({'kind': 'mouse_move', 'x': nx, 'y': ny});
                              }
                            }
                          },
                          onScaleEnd: (_) {
                            if (_isDirectDragging) {
                              _isDirectDragging = false;
                              _sendInput({
                                'kind': 'mouse_up',
                                'button': 'left',
                                'x': _cursorX,
                                'y': _cursorY,
                              });
                            }
                            _isTwoFingerGesture = false;
                          },
                          child: ClipRect(
                            child: CustomPaint(
                              size: stageSize,
                              painter: _RemoteScreenPainter(
                                image: _frameImage,
                                videoRect: vr,
                                scale: _scale,
                                pan: _pan,
                                showCursor: _trackpadMode && _connState == 'connected',
                                cursorX: _cursorX,
                                cursorY: _cursorY,
                              ),
                            ),
                          ),
                        ),
                      ),

                      // Compact Draggable Floating Pill (starts at bottom-center for easy thumb reach)
                      if (!_hudExpanded)
                        Positioned(
                          left: (_hudOffset?.dx ?? ((stageSize.width - 176) / 2))
                              .clamp(8.0, (stageSize.width - 176).clamp(8.0, 2000.0)),
                          top: (_hudOffset?.dy ?? (stageSize.height - 56))
                              .clamp(8.0, (stageSize.height - 48).clamp(8.0, 2000.0)),
                          child: GestureDetector(
                            onPanUpdate: (d) {
                              final cur = _hudOffset ??
                                  Offset((stageSize.width - 176) / 2, stageSize.height - 56);
                              setState(() {
                                _hudOffset = Offset(
                                  (cur.dx + d.delta.dx)
                                      .clamp(8.0, (stageSize.width - 176).clamp(8.0, 2000.0)),
                                  (cur.dy + d.delta.dy)
                                      .clamp(8.0, (stageSize.height - 48).clamp(8.0, 2000.0)),
                                );
                              });
                            },
                            child: _buildCompactFloatingPill(),
                          ),
                        ),

                      // Full-width Mobile Control Dock (when expanded: 100% visible, thumb-friendly)
                      if (_hudExpanded)
                        Positioned(
                          left: 10,
                          right: 10,
                          bottom: 10,
                          child: _buildControlDock(),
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
                                borderRadius: BorderRadius.circular(18),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_connState == 'connecting')
                                    const SizedBox(
                                      width: 28,
                                      height: 28,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2.8,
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

            // Bottom Live IME Keyboard + PC Shortcut Strip
            if (_showKeyboard) _buildKeyboardBar(),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactFloatingPill() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xEC0A1230),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0x666E8CFF)),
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
          const SizedBox(width: 5),
          Text(
            '$_fps',
            style: const TextStyle(
              color: Color(0xFFDBE6FF),
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              fontFamily: 'monospace',
            ),
          ),
          const SizedBox(width: 6),
          _hudBtn(
            icon: Icons.keyboard,
            active: _showKeyboard,
            tip: '键盘',
            onTap: () {
              setState(() {
                _hudExpanded = false;
                _showKeyboard = !_showKeyboard;
              });
              if (_showKeyboard) {
                Future.delayed(const Duration(milliseconds: 60), () => _imeFocus.requestFocus());
              } else {
                _imeFocus.unfocus();
              }
            },
          ),
          _hudBtn(
            icon: _hudExpanded ? Icons.close : Icons.tune_rounded,
            active: _hudExpanded,
            tip: _hudExpanded ? '收起菜单' : '展开控制面板',
            onTap: () {
              setState(() {
                _hudExpanded = !_hudExpanded;
                if (_hudExpanded && _showKeyboard) {
                  _showKeyboard = false;
                  _imeFocus.unfocus();
                }
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _buildControlDock() {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: const Color(0xF50A1230),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0x556E8CFF)),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 20, offset: Offset(0, 6))],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header: Host name + live stats + close
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _connState == 'connected'
                      ? const Color(0xFF22C55E)
                      : const Color(0xFFEF4444),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '$_remoteName  ·  $_fps FPS${_rttMs != null ? " · ${_rttMs}ms" : ""} · $_bandwidth',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              InkWell(
                onTap: () => setState(() => _hudExpanded = false),
                borderRadius: BorderRadius.circular(99),
                child: const Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white70, size: 22),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Row 1: Primary 5 Controls (including Keyboard)
          Row(
            children: [
              _dockAction(
                icon: Icons.keyboard_rounded,
                label: '键盘',
                active: _showKeyboard,
                onTap: () {
                  setState(() {
                    _hudExpanded = false;
                    _showKeyboard = true;
                  });
                  Future.delayed(const Duration(milliseconds: 60), () => _imeFocus.requestFocus());
                },
              ),
              _dockAction(
                icon: _trackpadMode ? Icons.mouse_rounded : Icons.touch_app_rounded,
                label: _trackpadMode ? '触控板' : '直点',
                active: _trackpadMode,
                onTap: () => setState(() => _trackpadMode = !_trackpadMode),
              ),
              _dockAction(
                icon: Icons.ads_click_rounded,
                label: '右键',
                onTap: () {
                  _clickAt(_cursorX, _cursorY, button: 'right');
                  HapticFeedback.lightImpact();
                },
              ),
              _dockAction(
                icon: Icons.screen_rotation_rounded,
                label: _landscape ? '竖屏' : '横屏',
                active: _landscape,
                onTap: _toggleOrientation,
              ),
              _dockAction(
                icon: Icons.content_paste_go_rounded,
                label: '剪贴板',
                onTap: _syncLocalClipboardToRemote,
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Row 2: Quality selector + Zoom reset + Disconnect
          Row(
            children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      _qualityChip(_QualityPreset.smooth, '流畅'),
                      _qualityChip(_QualityPreset.balanced, '平衡'),
                      _qualityChip(_QualityPreset.hd, '高清'),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (_scale > 1.05) ...[
                InkWell(
                  onTap: _resetZoom,
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: Colors.white12,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '${_scale.toStringAsFixed(1)}x 复位',
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              InkWell(
                onTap: () => Navigator.of(context).pop(),
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: const Color(0xFFDC2626),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.power_settings_new, size: 15, color: Colors.white),
                      SizedBox(width: 4),
                      Text(
                        '断开',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _dockAction({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(
              color: active ? const Color(0xFF002BFF) : Colors.white10,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 19, color: Colors.white),
                const SizedBox(height: 4),
                Text(
                  label,
                  style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w500),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _qualityChip(_QualityPreset p, String label) {
    final active = _preset == p;
    return Expanded(
      child: GestureDetector(
        onTap: () {
          setState(() => _preset = p);
          _sendJson({'type': 'stream_config', ..._presetPayload(p)});
        },
        child: Container(
          height: 30,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? const Color(0xFF002BFF) : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 12,
              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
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
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
      child: Row(
        children: [
          // Hidden/minimal live IME bridge (zero visible clutter, sends keystrokes straight to PC)
          SizedBox(
            width: 1,
            height: 1,
            child: TextField(
              controller: _imeCtrl,
              focusNode: _imeFocus,
              autocorrect: false,
              enableSuggestions: true,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) {
                _sendKeyTap('Enter', 'Enter');
                _imeFocus.requestFocus();
              },
              style: const TextStyle(color: Colors.transparent, fontSize: 1),
              decoration: const InputDecoration.collapsed(hintText: ''),
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _keyChip('Esc', () => _sendKeyTap('Escape', 'Escape')),
                  _keyChip('Tab', () => _sendKeyTap('Tab', 'Tab')),
                  _keyChip('Win', () => _sendKeyTap('Meta', 'MetaLeft')),
                  _keyChip('Ctrl+C', () => _sendCombo('Control', 'ControlLeft', 'c', 'KeyC')),
                  _keyChip('Ctrl+V', () => _sendCombo('Control', 'ControlLeft', 'v', 'KeyV')),
                  _keyChip('Ctrl+A', () => _sendCombo('Control', 'ControlLeft', 'a', 'KeyA')),
                  _keyChip('Ctrl+Z', () => _sendCombo('Control', 'ControlLeft', 'z', 'KeyZ')),
                  _keyChip('Alt+Tab', () => _sendCombo('Alt', 'AltLeft', 'Tab', 'Tab')),
                  _keyChip('退格', () => _sendKeyTap('Backspace', 'Backspace')),
                  _keyChip('回车', () => _sendKeyTap('Enter', 'Enter')),
                  _keyChip('↑', () => _sendKeyTap('ArrowUp', 'ArrowUp')),
                  _keyChip('↓', () => _sendKeyTap('ArrowDown', 'ArrowDown')),
                  _keyChip('←', () => _sendKeyTap('ArrowLeft', 'ArrowLeft')),
                  _keyChip('→', () => _sendKeyTap('ArrowRight', 'ArrowRight')),
                  _keyChip('滚轮↑', () => _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': -120})),
                  _keyChip('滚轮↓', () => _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': 120})),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          InkWell(
            onTap: () {
              setState(() => _showKeyboard = false);
              _imeFocus.unfocus();
            },
            borderRadius: BorderRadius.circular(6),
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: Colors.white12,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Icon(Icons.keyboard_hide, size: 16, color: Colors.white),
            ),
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
        borderRadius: BorderRadius.circular(7),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFF19295A),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: const Color(0x446E8CFF)),
          ),
          child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w500)),
        ),
      ),
    );
  }
}

/// Renders the full-resolution GPU texture directly into the zoomed viewport
/// with zero intermediate downsampling, plus a crisp desktop arrow cursor.
class _RemoteScreenPainter extends CustomPainter {
  final ui.Image? image;
  final Rect videoRect;
  final double scale;
  final Offset pan;
  final bool showCursor;
  final double cursorX;
  final double cursorY;

  _RemoteScreenPainter({
    required this.image,
    required this.videoRect,
    required this.scale,
    required this.pan,
    required this.showCursor,
    required this.cursorX,
    required this.cursorY,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final img = image;
    if (img != null) {
      final dst = Rect.fromLTWH(
        pan.dx + videoRect.left * scale,
        pan.dy + videoRect.top * scale,
        videoRect.width * scale,
        videoRect.height * scale,
      );
      final src = Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble());
      final paint = Paint()
        ..filterQuality = FilterQuality.high
        ..isAntiAlias = true;
      canvas.drawImageRect(img, src, dst, paint);
    }

    if (showCursor) {
      final cx = pan.dx + (videoRect.left + cursorX * videoRect.width) * scale;
      final cy = pan.dy + (videoRect.top + cursorY * videoRect.height) * scale;
      canvas.save();
      canvas.translate(cx, cy);
      final path = Path()
        ..moveTo(0, 0)
        ..lineTo(0, 19)
        ..lineTo(4.6, 14.8)
        ..lineTo(8.2, 22)
        ..lineTo(10.8, 20.8)
        ..lineTo(7.2, 13.6)
        ..lineTo(13.5, 13.6)
        ..close();

      canvas.drawPath(
        path.shift(const Offset(1, 1.5)),
        Paint()
          ..color = Colors.black45
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2),
      );
      canvas.drawPath(path, Paint()..color = const Color(0xFF002BFF));
      canvas.drawPath(
        path,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..strokeJoin = StrokeJoin.round,
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _RemoteScreenPainter old) {
    return old.image != image ||
        old.scale != scale ||
        old.pan != pan ||
        old.showCursor != showCursor ||
        old.cursorX != cursorX ||
        old.cursorY != cursorY ||
        old.videoRect != videoRect;
  }
}
