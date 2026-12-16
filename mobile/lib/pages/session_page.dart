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
  static const _kSentinel = '\u200B';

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
  int _fps = 0;
  int? _rttMs;

  bool _trackpadMode = true;
  bool _barsVisible = true;
  bool _showKeyboard = false;
  bool _landscape = false;
  _QualityPreset _preset = _QualityPreset.balanced;

  double _cursorX = 0.5;
  double _cursorY = 0.5;

  // Pinch-to-zoom, pan & touchpad gesture state
  double _scale = 1.0;
  Offset _pan = Offset.zero;
  double _scaleStart = 1.0;
  Offset _panStart = Offset.zero;
  Offset _focalStart = Offset.zero;
  Offset _lastPointerPos = Offset.zero;
  bool _isTwoFingerGesture = false;
  double _twoFingerAccumScrollY = 0;
  double _twoFingerMaxScaleDelta = 0;
  bool _isDirectDragging = false;
  bool _isTrackpadLeftDrag = false;
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);
  double _lastKeyboardInset = 0;

  // Hardware-level pointer tracker for 0ms single-tap, double-tap/hold-drag, and 2-finger tap right-click
  final Map<int, Offset> _downPointers = {};
  int _peakPointers = 0;
  double _peakMove = 0;
  DateTime _firstDownTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSingleTapUp = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _holdDragTimer;

  // Expanding circle tap ripple feedback for Direct Touch mode
  final List<_TapRipple> _ripples = [];
  int _rippleSeq = 0;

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
    _holdDragTimer?.cancel();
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

  String _presetLabel(_QualityPreset p) {
    switch (p) {
      case _QualityPreset.smooth:
        return '流畅';
      case _QualityPreset.balanced:
        return '平衡';
      case _QualityPreset.hd:
        return '高清';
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

  (double, double) _screenToNormalized(Offset screenPos, Size stageSize) {
    final unscaled = (screenPos - _pan) / _scale;
    final vr = _videoRect(stageSize);
    final nx = ((unscaled.dx - vr.left) / vr.width).clamp(0.0, 1.0);
    final ny = ((unscaled.dy - vr.top) / vr.height).clamp(0.0, 1.0);
    return (nx, ny);
  }

  Offset _clampPan(Offset pan, double scale, Size stageSize, {double extraBottom = 0}) {
    if (scale <= 1.001 && extraBottom <= 0) return Offset.zero;
    final minX = stageSize.width * (1.0 - scale);
    final minY = stageSize.height * (1.0 - scale) - extraBottom;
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
    Future.delayed(const Duration(milliseconds: 14), () {
      _sendInput({'kind': 'mouse_up', 'button': button, 'x': x, 'y': y});
    });
  }

  void _spawnTapRipple(Offset screenPos) {
    final id = ++_rippleSeq;
    setState(() {
      _ripples.add(_TapRipple(id: id, pos: screenPos));
    });
    Future.delayed(const Duration(milliseconds: 560), () {
      if (!mounted) return;
      setState(() {
        _ripples.removeWhere((r) => r.id == id);
      });
    });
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

  void _handleImeUpdate() {
    if (_suppressIme) return;
    final val = _imeCtrl.value;
    if (val.composing.isValid && !val.composing.isCollapsed) {
      return;
    }

    final text = val.text;
    if (text == _kSentinel) return;

    if (text.isEmpty) {
      _sendKeyTap('Backspace', 'Backspace');
    } else {
      final committed = text.replaceAll(_kSentinel, '');
      if (committed.isNotEmpty) {
        _sendCommittedText(committed);
      }
    }

    _suppressIme = true;
    _imeCtrl.value = const TextEditingValue(
      text: _kSentinel,
      selection: TextSelection.collapsed(offset: 1),
    );
    _suppressIme = false;
  }

  void _sendCommittedText(String text) {
    final isPureAscii = text.codeUnits.every((c) => (c >= 32 && c <= 126) || c == 10);
    if (isPureAscii) {
      for (final ch in text.characters) {
        _sendAsciiChar(ch);
      }
    } else {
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
    if (codeUnit >= 65 && codeUnit <= 90) {
      _sendCombo('Shift', 'ShiftLeft', ch, 'Key$ch');
      return;
    }
    if (codeUnit >= 97 && codeUnit <= 122) {
      _sendKeyTap(ch, 'Key${ch.toUpperCase()}');
      return;
    }
    if (codeUnit >= 48 && codeUnit <= 57) {
      _sendKeyTap(ch, 'Digit$ch');
      return;
    }
    const shiftedMap = <String, String>{
      '!': 'Digit1', '@': 'Digit2', '#': 'Digit3', '\$': 'Digit4', '%': 'Digit5',
      '^': 'Digit6', '&': 'Digit7', '*': 'Digit8', '(': 'Digit9', ')': 'Digit0',
      '_': 'Minus', '+': 'Equal', '{': 'BracketLeft', '}': 'BracketRight',
      '|': 'Backslash', ':': 'Semicolon', '"': 'Quote', '<': 'Comma',
      '>': 'Period', '?': 'Slash', '~': 'Backquote',
    };
    const plainMap = <String, String>{
      '-': 'Minus', '=': 'Equal', '[': 'BracketLeft', ']': 'BracketRight',
      '\\': 'Backslash', ';': 'Semicolon', "'": 'Quote', ',': 'Comma',
      '.': 'Period', '/': 'Slash', '`': 'Backquote',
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

  void _cycleQuality() {
    final next = _QualityPreset.values[(_preset.index + 1) % 3];
    setState(() => _preset = next);
    _sendJson({'type': 'stream_config', ..._presetPayload(next)});
  }

  void _toggleKeyboard() {
    final next = !_showKeyboard;
    setState(() => _showKeyboard = next);
    if (next) {
      Future.delayed(const Duration(milliseconds: 50), () {
        if (mounted) _imeFocus.requestFocus();
      });
    } else {
      _imeFocus.unfocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final keyboardInset = mq.viewInsets.bottom;
    final topPad = mq.padding.top;
    final bottomPad = mq.padding.bottom;

    return Scaffold(
      backgroundColor: Colors.black,
      // CRITICAL: keep false so opening the keyboard NEVER resizes or shifts the zoomed canvas!
      resizeToAvoidBottomInset: false,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final stageSize = Size(constraints.maxWidth, constraints.maxHeight);
          final vr = _videoRect(stageSize);
          final extraBottom = keyboardInset > 0 ? keyboardInset + 56.0 : 0.0;

          // Smart auto-reveal: when keyboard opens, only nudge pan upward if the active cursor/input
          // would be covered by the keyboard; when keyboard closes, restore normal bounds.
          if ((keyboardInset - _lastKeyboardInset).abs() > 20) {
            final prevInset = _lastKeyboardInset;
            _lastKeyboardInset = keyboardInset;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              if (keyboardInset > 40 && prevInset <= 40) {
                final cursorScreenY = _pan.dy + (vr.top + _cursorY * vr.height) * _scale;
                final safeVisibleBottom = stageSize.height - keyboardInset - 88.0;
                if (cursorScreenY > safeVisibleBottom) {
                  final shiftY = safeVisibleBottom - cursorScreenY;
                  setState(() {
                    _pan = _clampPan(
                      Offset(_pan.dx, _pan.dy + shiftY),
                      _scale,
                      stageSize,
                      extraBottom: extraBottom,
                    );
                  });
                }
              } else if (keyboardInset <= 10 && prevInset > 40) {
                setState(() {
                  _showKeyboard = false;
                  _pan = _clampPan(_pan, _scale, stageSize, extraBottom: 0);
                });
                _imeFocus.unfocus();
              }
            });
          }

          return Stack(
            children: [
              // 1. Full-Screen Immutable Remote Canvas
              // - 1-finger tap: Left-click (0ms latency)
              // - 1-finger double-tap & hold + slide: Left-button drag (select text / drag windows)
              // - 2-finger tap: Right-click
              // - 2-finger vertical slide (at 1x): Mouse wheel scroll
              // - 2-finger pinch/pan: Zoom 1x-10x & pan
              Positioned.fill(
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (e) {
                    final now = DateTime.now();
                    if (_downPointers.isEmpty) {
                      _peakPointers = 0;
                      _peakMove = 0;
                      _firstDownTime = now;
                    }
                    _downPointers[e.pointer] = e.localPosition;
                    if (_downPointers.length > _peakPointers) {
                      _peakPointers = _downPointers.length;
                    }

                    // 1) Double-tap-and-hold in Trackpad mode -> press & hold Left Mouse Button immediately
                    if (_trackpadMode &&
                        _downPointers.length == 1 &&
                        now.difference(_lastSingleTapUp).inMilliseconds < 320) {
                      _holdDragTimer?.cancel();
                      setState(() => _isTrackpadLeftDrag = true);
                      _sendInput({
                        'kind': 'mouse_down',
                        'button': 'left',
                        'x': _cursorX,
                        'y': _cursorY,
                      });
                      HapticFeedback.selectionClick();
                    } else if (_trackpadMode && _downPointers.length == 1) {
                      // 2) Hold-still 260ms -> press & hold Left Mouse Button WITHOUT sending a prior click
                      // (so multi-selected files/text stay selected and can be dragged cleanly!)
                      _holdDragTimer?.cancel();
                      _holdDragTimer = Timer(const Duration(milliseconds: 260), () {
                        if (!mounted ||
                            !_trackpadMode ||
                            _downPointers.length != 1 ||
                            _peakPointers != 1 ||
                            _peakMove > 12 ||
                            _isTrackpadLeftDrag) {
                          return;
                        }
                        setState(() => _isTrackpadLeftDrag = true);
                        _sendInput({
                          'kind': 'mouse_down',
                          'button': 'left',
                          'x': _cursorX,
                          'y': _cursorY,
                        });
                        HapticFeedback.mediumImpact();
                      });
                    } else if (_downPointers.length >= 2) {
                      _holdDragTimer?.cancel();
                      if (_isTrackpadLeftDrag) {
                        setState(() => _isTrackpadLeftDrag = false);
                        _sendInput({
                          'kind': 'mouse_up',
                          'button': 'left',
                          'x': _cursorX,
                          'y': _cursorY,
                        });
                      }
                    }
                  },
                  onPointerMove: (e) {
                    final origin = _downPointers[e.pointer];
                    if (origin != null) {
                      final dist = (e.localPosition - origin).distance;
                      if (dist > _peakMove) _peakMove = dist;
                      if (dist > 12) {
                        _holdDragTimer?.cancel();
                      }
                    }
                  },
                  onPointerUp: (e) {
                    _holdDragTimer?.cancel();
                    _downPointers.remove(e.pointer);
                    if (_downPointers.isNotEmpty) return;

                    final now = DateTime.now();
                    final elapsed = now.difference(_firstDownTime).inMilliseconds;

                    if (_isTrackpadLeftDrag) {
                      setState(() => _isTrackpadLeftDrag = false);
                      _sendInput({
                        'kind': 'mouse_up',
                        'button': 'left',
                        'x': _cursorX,
                        'y': _cursorY,
                      });
                      _lastSingleTapUp = DateTime.fromMillisecondsSinceEpoch(0);
                      return;
                    }

                    // Two-finger quick tap -> Right-Click (Trackpad mode)
                    if (_trackpadMode && _peakPointers == 2 && elapsed < 300 && _peakMove < 22) {
                      _clickAt(_cursorX, _cursorY, button: 'right');
                      HapticFeedback.lightImpact();
                      _lastSingleTapUp = DateTime.fromMillisecondsSinceEpoch(0);
                      return;
                    }

                    // Single-finger quick tap -> Left-Click
                    if (_peakPointers == 1 && elapsed < 260 && _peakMove < 14) {
                      if (_trackpadMode) {
                        _clickAt(_cursorX, _cursorY);
                        _lastSingleTapUp = now;
                      } else {
                        final (nx, ny) = _screenToNormalized(e.localPosition, stageSize);
                        setState(() {
                          _cursorX = nx;
                          _cursorY = ny;
                        });
                        _clickAt(nx, ny);
                        _spawnTapRipple(e.localPosition);
                        _lastSingleTapUp = now;
                      }
                    }
                  },
                  onPointerCancel: (e) {
                    _holdDragTimer?.cancel();
                    _downPointers.remove(e.pointer);
                    if (_downPointers.isEmpty && _isTrackpadLeftDrag) {
                      setState(() => _isTrackpadLeftDrag = false);
                      _sendInput({
                        'kind': 'mouse_up',
                        'button': 'left',
                        'x': _cursorX,
                        'y': _cursorY,
                      });
                    }
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onScaleStart: (details) {
                      _isTwoFingerGesture = details.pointerCount >= 2;
                      _twoFingerAccumScrollY = 0;
                      _twoFingerMaxScaleDelta = 0;
                      _scaleStart = _scale;
                      _panStart = _pan;
                      _focalStart = details.localFocalPoint;
                      _lastPointerPos = details.localFocalPoint;
                      _isDirectDragging = false;

                      if (!_isTwoFingerGesture && !_trackpadMode && _scale <= 1.02) {
                        final (nx, ny) = _screenToNormalized(details.localFocalPoint, stageSize);
                        setState(() {
                          _cursorX = nx;
                          _cursorY = ny;
                        });
                        _isDirectDragging = true;
                        _sendInput({'kind': 'mouse_down', 'button': 'left', 'x': nx, 'y': ny});
                      }
                    },
                    onScaleUpdate: (details) {
                      // Two-finger gestures: pinch-to-zoom, pan when zoomed, or two-finger scroll at 1x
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
                          _lastPointerPos = details.localFocalPoint;
                          return;
                        }

                        final frameDelta = details.localFocalPoint - _lastPointerPos;
                        _lastPointerPos = details.localFocalPoint;
                        final scaleDelta = (details.scale - 1.0).abs();
                        if (scaleDelta > _twoFingerMaxScaleDelta) {
                          _twoFingerMaxScaleDelta = scaleDelta;
                        }

                        if (_scaleStart <= 1.03 &&
                            _twoFingerMaxScaleDelta < 0.12 &&
                            frameDelta.dy.abs() > frameDelta.dx.abs() * 1.1) {
                          _twoFingerAccumScrollY += frameDelta.dy;
                          if (_twoFingerAccumScrollY.abs() >= 14) {
                            final wheel = (-_twoFingerAccumScrollY * 4.5).round();
                            _twoFingerAccumScrollY = 0;
                            _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': wheel});
                          }
                          return;
                        }

                        final nextScale = (_scaleStart * details.scale).clamp(1.0, 10.0);
                        final focalInContent = (_focalStart - _panStart) / _scaleStart;
                        final rawPan = details.localFocalPoint - focalInContent * nextScale;
                        setState(() {
                          _scale = nextScale;
                          _pan = _clampPan(rawPan, nextScale, stageSize, extraBottom: extraBottom);
                        });
                        return;
                      }

                      if (_isTwoFingerGesture) return;

                      final delta = details.localFocalPoint - _lastPointerPos;
                      _lastPointerPos = details.localFocalPoint;

                      if (_trackpadMode) {
                        if (delta.distance < 0.35) return;
                        final speed = delta.distance;
                        final accel = (0.85 + (speed * 0.045)).clamp(0.85, 2.2);
                        final zoomDamp = _scale.clamp(1.0, 6.0);
                        final dxNorm = (delta.dx * accel) / (vr.width * zoomDamp);
                        final dyNorm = (delta.dy * accel) / (vr.height * zoomDamp);
                        final nextX = (_cursorX + dxNorm).clamp(0.0, 1.0);
                        final nextY = (_cursorY + dyNorm).clamp(0.0, 1.0);
                        setState(() {
                          _cursorX = nextX;
                          _cursorY = nextY;
                        });
                        final now = DateTime.now();
                        if (now.difference(_lastMoveSent).inMilliseconds >= 14) {
                          _lastMoveSent = now;
                          _sendInput({'kind': 'mouse_move', 'x': nextX, 'y': nextY});
                        }
                      } else if (_scale > 1.02 && !_isDirectDragging) {
                        setState(() {
                          _pan = _clampPan(_pan + delta, _scale, stageSize, extraBottom: extraBottom);
                        });
                      } else if (_isDirectDragging) {
                        final (nx, ny) = _screenToNormalized(details.localFocalPoint, stageSize);
                        setState(() {
                          _cursorX = nx;
                          _cursorY = ny;
                        });
                        final now = DateTime.now();
                        if (now.difference(_lastMoveSent).inMilliseconds >= 14) {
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
                          isLeftDragging: _isTrackpadLeftDrag,
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // 1.5 Concentric Water-Ripple Waves (波纹/涟漪效果)
              for (final r in _ripples)
                Positioned(
                  left: r.pos.dx - 70,
                  top: r.pos.dy - 70,
                  child: IgnorePointer(
                    child: TweenAnimationBuilder<double>(
                      key: ValueKey(r.id),
                      tween: Tween(begin: 0.0, end: 1.0),
                      duration: const Duration(milliseconds: 520),
                      curve: Curves.easeOutCubic,
                      builder: (_, t, _) => CustomPaint(
                        size: const Size(140, 140),
                        painter: _WaterRipplePainter(progress: t),
                      ),
                    ),
                  ),
                ),

              // 2. Hidden IME Bridge (always mounted cleanly so soft keyboard sends directly to PC)
              Positioned(
                left: 0,
                bottom: 0,
                child: SizedBox(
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
              ),

              // 3. Top Slim Status & Stream Bar (or tiny restore tab when hidden)
              if (_barsVisible)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: _buildTopBar(topPad),
                )
              else
                Positioned(
                  top: topPad + 6,
                  left: (stageSize.width - 104) / 2,
                  child: GestureDetector(
                    onTap: () => setState(() => _barsVisible = true),
                    child: Container(
                      width: 104,
                      height: 26,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: const Color(0xCC0A1230),
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(color: const Color(0x446E8CFF)),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.keyboard_arrow_down, size: 15, color: Colors.white70),
                          SizedBox(width: 2),
                          Text('显示工具栏', style: TextStyle(color: Colors.white, fontSize: 11)),
                        ],
                      ),
                    ),
                  ),
                ),

              // 4. Unified Slim Bottom Bar (rides natively above keyboard, same keyboard toggle position!)
              if (_barsVisible || _showKeyboard || keyboardInset > 10)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: keyboardInset > 0 ? keyboardInset : bottomPad,
                  child: _buildUnifiedBottomBar(keyboardInset > 10 || _showKeyboard),
                ),

              // 5. Connecting / Error Overlay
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
    );
  }

  Widget _buildTopBar(double topPad) {
    return Container(
      padding: EdgeInsets.fromLTRB(12, topPad + 6, 12, 10),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xD9050B1C), Color(0x00050B1C)],
        ),
      ),
      child: Row(
        children: [
          // Clean circular back/disconnect button
          InkWell(
            onTap: () => Navigator.of(context).pop(),
            borderRadius: BorderRadius.circular(99),
            child: Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: const Color(0xB80A1230),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white12),
              ),
              child: const Icon(Icons.arrow_back_ios_new_rounded, size: 15, color: Colors.white),
            ),
          ),
          const SizedBox(width: 8),
          // Sleek single-line status pill
          Flexible(
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 11),
              decoration: BoxDecoration(
                color: const Color(0xB80A1230),
                borderRadius: BorderRadius.circular(99),
                border: Border.all(color: Colors.white12),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _connState == 'connected'
                          ? const Color(0xFF22C55E)
                          : const Color(0xFFEF4444),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Text(
                      _remoteName,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$_fps fps${_rttMs != null ? " · ${_rttMs}ms" : ""}',
                    style: const TextStyle(
                      color: Color(0xFFB8CAFF),
                      fontSize: 11,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          if (_scale > 1.05) ...[
            _topPill('${_scale.toStringAsFixed(1)}x', _resetZoom, accent: true),
            const SizedBox(width: 6),
          ],
          _topPill(_presetLabel(_preset), _cycleQuality, accent: _preset == _QualityPreset.hd),
          const SizedBox(width: 6),
          InkWell(
            onTap: _toggleOrientation,
            borderRadius: BorderRadius.circular(99),
            child: Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: const Color(0xB80A1230),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white12),
              ),
              child: Icon(
                _landscape ? Icons.stay_current_portrait_rounded : Icons.stay_current_landscape_rounded,
                size: 16,
                color: Colors.white,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _topPill(String text, VoidCallback onTap, {bool accent = false}) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(99),
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 11),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: accent ? const Color(0xFF002BFF) : const Color(0xB80A1230),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: accent ? const Color(0xFF3B66FF) : Colors.white12),
        ),
        child: Text(
          text,
          style: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }

  Widget _buildUnifiedBottomBar(bool kbOpen) {
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: const BoxDecoration(
        color: Color(0xEC0A1230),
        border: Border(top: BorderSide(color: Color(0x2E6E8CFF))),
      ),
      child: Row(
        children: [
          if (!kbOpen) ...[
            _barIconBtn(
              icon: Icons.visibility_off_outlined,
              tip: '隐藏工具栏',
              onTap: () => setState(() => _barsVisible = false),
            ),
            const Spacer(),
            _barIconBtn(
              icon: _trackpadMode ? Icons.mouse_rounded : Icons.touch_app_rounded,
              tip: _trackpadMode ? '触控板模式' : '直点模式',
              active: _trackpadMode,
              onTap: () => setState(() => _trackpadMode = !_trackpadMode),
            ),
            const SizedBox(width: 10),
            _barIconBtn(
              icon: Icons.ads_click_rounded,
              tip: '鼠标右键',
              onTap: () {
                _clickAt(_cursorX, _cursorY, button: 'right');
                HapticFeedback.lightImpact();
              },
            ),
            const SizedBox(width: 10),
            _barIconBtn(
              icon: Icons.content_paste_go_rounded,
              tip: '发送剪贴板',
              onTap: _syncLocalClipboardToRemote,
            ),
            const SizedBox(width: 10),
            _barIconBtn(
              icon: Icons.keyboard_arrow_up_rounded,
              tip: '向上滚动',
              onTap: () => _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': -160}),
            ),
            const SizedBox(width: 6),
            _barIconBtn(
              icon: Icons.keyboard_arrow_down_rounded,
              tip: '向下滚动',
              onTap: () => _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': 160}),
            ),
            const Spacer(),
          ] else ...[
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
                    _keyChip('退格', () => _sendKeyTap('Backspace', 'Backspace')),
                    _keyChip('回车', () => _sendKeyTap('Enter', 'Enter')),
                    _keyChip('↑', () => _sendKeyTap('ArrowUp', 'ArrowUp')),
                    _keyChip('↓', () => _sendKeyTap('ArrowDown', 'ArrowDown')),
                    _keyChip('←', () => _sendKeyTap('ArrowLeft', 'ArrowLeft')),
                    _keyChip('→', () => _sendKeyTap('ArrowRight', 'ArrowRight')),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],

          // Pinned Right: Keyboard toggle NEVER moves whether opening or closing!
          _barIconBtn(
            icon: kbOpen ? Icons.keyboard_hide_rounded : Icons.keyboard_rounded,
            tip: kbOpen ? '收起键盘' : '打开键盘',
            active: kbOpen,
            onTap: _toggleKeyboard,
          ),
        ],
      ),
    );
  }

  Widget _barIconBtn({
    required IconData icon,
    required String tip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return Tooltip(
      message: tip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(9),
        child: Container(
          width: 36,
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? const Color(0xFF002BFF) : Colors.white10,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Icon(icon, size: 18, color: Colors.white),
        ),
      ),
    );
  }

  Widget _keyChip(String label, VoidCallback onTap, {bool active = false}) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? const Color(0xFF002BFF) : const Color(0xFF19295A),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: active ? const Color(0xFF4C76FF) : const Color(0x446E8CFF),
            ),
          ),
          child: Text(
            label,
            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w500),
          ),
        ),
      ),
    );
  }
}

class _TapRipple {
  final int id;
  final Offset pos;

  _TapRipple({required this.id, required this.pos});
}

class _WaterRipplePainter extends CustomPainter {
  final double progress;
  _WaterRipplePainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);

    // Center drop dot (fades quickly as waves radiate outward)
    if (progress < 0.55) {
      final dotAlpha = (1.0 - progress / 0.55).clamp(0.0, 1.0);
      canvas.drawCircle(
        center,
        4.5,
        Paint()..color = Colors.white.withValues(alpha: 0.9 * dotAlpha),
      );
    }

    // Two staggered concentric water-ripple rings expanding past the fingertip
    for (final delay in [0.0, 0.24]) {
      final waveT = ((progress - delay) / (1.0 - delay)).clamp(0.0, 1.0);
      if (waveT <= 0.0 || waveT >= 1.0) continue;
      final radius = 8.0 + waveT * 60.0; // expands up to 136dp diameter
      final alpha = (1.0 - waveT).clamp(0.0, 1.0);
      final strokeW = 2.6 * (1.0 - waveT * 0.65);

      // Subtle blue outer glow
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeW + 2.0
          ..color = const Color(0xFF2B5BFF).withValues(alpha: 0.45 * alpha),
      );
      // Crisp white ripple crest
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeW
          ..color = Colors.white.withValues(alpha: 0.92 * alpha),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaterRipplePainter old) => old.progress != progress;
}

class _RemoteScreenPainter extends CustomPainter {
  final ui.Image? image;
  final Rect videoRect;
  final double scale;
  final Offset pan;
  final bool showCursor;
  final double cursorX;
  final double cursorY;
  final bool isLeftDragging;

  _RemoteScreenPainter({
    required this.image,
    required this.videoRect,
    required this.scale,
    required this.pan,
    required this.showCursor,
    required this.cursorX,
    required this.cursorY,
    required this.isLeftDragging,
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
      if (isLeftDragging) {
        canvas.drawCircle(
          Offset.zero,
          12,
          Paint()..color = const Color(0x553B66FF),
        );
      }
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
        old.isLeftDragging != isLeftDragging ||
        old.videoRect != videoRect;
  }
}
