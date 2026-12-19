import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models.dart';
import 'window_dock.dart';
import 'session_viewport.dart';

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
  List<RemoteWindow> _windows = const [];
  bool _supportsWindows = false;

  String _connState = 'connecting'; // connecting | connected | error
  String _statusText = '正在建立连接...';
  String _remoteName = '';
  ui.Image? _frameImage;
  static const _avc = MethodChannel('remotedesk/avc');
  int? _textureId;
  Timer? _decodeTimeout;
  bool _showVideo = false;
  bool _receivingJpeg = false;
  int _videoBytes = 0;
  int _kbPerSec = 0;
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
  Rect? _previousVideoRect;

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
    _closeVideo();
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
    final (fps, quality, width, kbps) = switch (p) {
      _QualityPreset.smooth => (24, 86, 1920, 2400),
      _QualityPreset.balanced => (30, 90, 3840, 5000),
      _QualityPreset.hd => (30, 92, 3840, 32000),
    };
    return {
      'fps': _textureId == null ? fps.clamp(1, 20) : fps,
      'quality': quality,
      'max_width': width,
      'prefer_h264': _textureId != null,
      'bitrate_kbps': kbps,
      'local_cursor': _trackpadMode,
    };
  }

  Future<void> _openVideo() async {
    if (!Platform.isAndroid) return;
    try {
      final id = await _avc.invokeMethod<int>('open');
      if (id == null) return;
      if (!mounted) {
        await _avc.invokeMethod<void>('close', id);
        return;
      }
      _textureId = id;
      _avc.setMethodCallHandler((call) async {
        if (!mounted || call.arguments != _textureId) return;
        if (call.method == 'error') {
          _fallbackToJpeg();
        } else if (call.method == 'rendered') {
          _decodeTimeout?.cancel();
          _decodeTimeout = null;
          _framesThisSec++;
          if (!_showVideo && !_receivingJpeg) {
            _frameImage?.dispose();
            _frameImage = null;
            setState(() => _showVideo = true);
          }
        }
      });
    } on PlatformException {
      _textureId = null;
    }
  }

  void _closeVideo() {
    _decodeTimeout?.cancel();
    final id = _textureId;
    if (id == null) return;
    _textureId = null;
    _avc.setMethodCallHandler(null);
    unawaited(_avc.invokeMethod<void>('close', id));
  }

  void _fallbackToJpeg() {
    if (!mounted || _textureId == null) return;
    _closeVideo();
    setState(() => _showVideo = false);
    _sendJson({'type': 'stream_config', ..._presetPayload(_preset)});
  }

  Future<void> _submitVideo(Uint8List bytes) async {
    _decodeTimeout ??= Timer(const Duration(seconds: 3), _fallbackToJpeg);
    try {
      await _avc.invokeMethod<void>('frame', {
        'id': _textureId,
        'packet': bytes,
      });
    } on PlatformException {
      _fallbackToJpeg();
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
      await _openVideo();
      if (!mounted) return;
      final ws = await WebSocket.connect(
        widget.target.wsUrl,
      ).timeout(const Duration(seconds: 12));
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
        if (_supportsWindows &&
            _connState == 'connected' &&
            _barsVisible &&
            !_showKeyboard &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed) {
          _sendJson({'type': 'list_windows'});
        }
        setState(() {
          _fps = _framesThisSec;
          _kbPerSec = (_videoBytes / 1024).round();
          _videoBytes = 0;
          _framesThisSec = 0;
        });
        _sendJson({
          'type': 'ping',
          'ts': DateTime.now().millisecondsSinceEpoch,
        });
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
            _sendJson({'type': 'audio_control', 'enabled': false});
            _sendJson({'type': 'stream_config', ..._presetPayload(_preset)});
            _sendJson({'type': 'list_windows'});
          } else {
            setState(() {
              _connState = 'error';
              _statusText = msg['message']?.toString() ?? '验证失败';
            });
          }
        } else if (type == 'window_list' && msg['windows'] is List) {
          final windows = RemoteWindow.update(msg['windows'], _windows);
          setState(() {
            _supportsWindows = true;
            _windows = windows;
          });
        } else if (type == 'window_switch_failed') {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              SnackBar(
                content: Text(msg['message']?.toString() ?? '无法切换窗口'),
                duration: const Duration(seconds: 2),
              ),
            );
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
            setState(
              () => _rttMs = (DateTime.now().millisecondsSinceEpoch - ts).clamp(
                0,
                9999,
              ),
            );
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
      if (bytes.length > 9 && bytes[0] >= 1 && bytes[0] <= 3) {
        _videoBytes += bytes.length;
        final bd = ByteData.sublistView(bytes);
        final w = bd.getUint32(1, Endian.big);
        final h = bd.getUint32(5, Endian.big);
        if (w == 0 || h == 0 || w > 8192 || h > 8192) return;
        if (w != _remoteW || h != _remoteH) {
          setState(() {
            _remoteW = w;
            _remoteH = h;
          });
        }
        if (bytes[0] == 1) {
          _receivingJpeg = true;
          _decodeTimeout?.cancel();
          _decodeTimeout = null;
          _enqueueFrameDecode(Uint8List.sublistView(bytes, 9));
        } else if (_textureId != null) {
          _receivingJpeg = false;
          _pendingFrameBytes = null;
          unawaited(_submitVideo(bytes));
        }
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
      _decodingFrame = false;
      if (!mounted || !_receivingJpeg) {
        decoded.dispose();
        return;
      }
      final prev = _frameImage;
      _framesThisSec += 1;
      setState(() {
        _showVideo = false;
        _frameImage = decoded;
      });
      prev?.dispose();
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

  (double, double) _screenToNormalized(Offset screenPos, Rect vr) {
    final unscaled = (screenPos - _pan) / _scale;
    final nx = ((unscaled.dx - vr.left) / vr.width).clamp(0.0, 1.0);
    final ny = ((unscaled.dy - vr.top) / vr.height).clamp(0.0, 1.0);
    return (nx, ny);
  }

  Widget _buildDesktop(Rect videoRect, double pixelRatio) {
    final desktop = Rect.fromLTWH(
      _pan.dx + videoRect.left * _scale,
      _pan.dy + videoRect.top * _scale,
      videoRect.width * _scale,
      videoRect.height * _scale,
    );
    // Zoom affects the tip position only. The arrow stays in screen coordinates.
    const hotspot = _CursorPainter.hotspot;
    double snap(double value) => (value * pixelRatio).round() / pixelRatio;
    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.hardEdge,
      children: [
        // Impeller uses the Texture layer bounds for its GL/Vulkan bridge.
        // Keep those bounds at source resolution even at 10x zoom.
        if (_showVideo && _textureId != null)
          Positioned(
            left: desktop.left,
            top: desktop.top,
            width: _remoteW / pixelRatio,
            height: _remoteH / pixelRatio,
            child: Transform.scale(
              alignment: Alignment.topLeft,
              scaleX: desktop.width * pixelRatio / _remoteW,
              scaleY: desktop.height * pixelRatio / _remoteH,
              transformHitTests: false,
              child: Texture(
                textureId: _textureId!,
                filterQuality: FilterQuality.medium,
              ),
            ),
          )
        else
          Positioned.fromRect(
            rect: desktop,
            child: RawImage(
              image: _frameImage,
              fit: BoxFit.fill,
              filterQuality: FilterQuality.high,
            ),
          ),
        if (_trackpadMode && _connState == 'connected')
          Positioned(
            left: snap(desktop.left + _cursorX * desktop.width) - hotspot.dx,
            top: snap(desktop.top + _cursorY * desktop.height) - hotspot.dy,
            child: IgnorePointer(
              child: CustomPaint(
                size: _CursorPainter.screenSize,
                painter: _CursorPainter(_isTrackpadLeftDrag),
              ),
            ),
          ),
      ],
    );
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
    final isPureAscii = text.codeUnits.every(
      (c) => (c >= 32 && c <= 126) || c == 10,
    );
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
        const SnackBar(
          content: Text('已将手机剪贴板发送到电脑'),
          duration: Duration(seconds: 1),
        ),
      );
    }
  }

  void _toggleOrientation() {
    if (MediaQuery.orientationOf(context) == Orientation.portrait) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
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
        if (mounted && _showKeyboard) _imeFocus.requestFocus();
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
          final screen = constraints.biggest;
          final landscape = screen.width > screen.height;
          final keyboardOpen = keyboardInset > 10 || _showKeyboard;
          final dockVisible = _barsVisible && _windows.isNotEmpty;
          final vr = fittedDesktop(
            screen,
            Size(_remoteW.toDouble(), _remoteH.toDouble()),
            mq.viewPadding,
            controls: _barsVisible,
            dock: dockVisible,
          );
          final extraBottom = keyboardInset > 0
              ? (keyboardInset + 56).clamp(0.0, screen.height)
              : 0.0;
          Offset clampPan(Offset pan, double scale) =>
              clampDesktopPan(pan, scale, screen, vr, extraBottom: extraBottom);
          // Preserve the remote point at the screen centre across rotation.
          final old = _previousVideoRect;
          if (old != null && old != vr && old.width > 0 && old.height > 0) {
            final relative = (old.center - _pan) / _scale - old.center;
            final focus =
                vr.center +
                Offset(
                  relative.dx * vr.width / old.width,
                  relative.dy * vr.height / old.height,
                );
            _pan = clampPan(vr.center - focus * _scale, _scale);
          }
          _previousVideoRect = vr;

          // Smart auto-reveal: when keyboard opens, only nudge pan upward if the active cursor/input
          // would be covered by the keyboard; when keyboard closes, restore normal bounds.
          if (keyboardInset != _lastKeyboardInset) {
            final prevInset = _lastKeyboardInset;
            _lastKeyboardInset = keyboardInset;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              if (keyboardInset > prevInset && keyboardInset > 10) {
                final cursorScreenY =
                    _pan.dy + (vr.top + _cursorY * vr.height) * _scale;
                final safeVisibleBottom = screen.height - extraBottom - 24;
                if (cursorScreenY > safeVisibleBottom) {
                  final shiftY = safeVisibleBottom - cursorScreenY;
                  setState(() {
                    _pan = clampPan(Offset(_pan.dx, _pan.dy + shiftY), _scale);
                  });
                }
              } else if (keyboardInset <= 10 && prevInset > 10) {
                setState(() {
                  _showKeyboard = false;
                  _pan = clampDesktopPan(_pan, _scale, screen, vr);
                });
                _imeFocus.unfocus();
              }
            });
          }

          return Stack(
            children: [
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
                      _holdDragTimer = Timer(
                        const Duration(milliseconds: 260),
                        () {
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
                        },
                      );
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
                    final elapsed = now
                        .difference(_firstDownTime)
                        .inMilliseconds;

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
                    if (_trackpadMode &&
                        _peakPointers == 2 &&
                        elapsed < 300 &&
                        _peakMove < 22) {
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
                        if (!vr.contains((e.localPosition - _pan) / _scale)) {
                          return;
                        }
                        final (nx, ny) = _screenToNormalized(
                          e.localPosition,
                          vr,
                        );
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

                      if (!_isTwoFingerGesture &&
                          !_trackpadMode &&
                          _scale <= 1.02 &&
                          vr.contains(
                            (details.localFocalPoint - _pan) / _scale,
                          )) {
                        final (nx, ny) = _screenToNormalized(
                          details.localFocalPoint,
                          vr,
                        );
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

                        final frameDelta =
                            details.localFocalPoint - _lastPointerPos;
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
                            final wheel = (-_twoFingerAccumScrollY * 4.5)
                                .round();
                            _twoFingerAccumScrollY = 0;
                            _sendInput({
                              'kind': 'mouse_wheel',
                              'delta_x': 0,
                              'delta_y': wheel,
                            });
                          }
                          return;
                        }

                        final nextScale = (_scaleStart * details.scale).clamp(
                          1.0,
                          10.0,
                        );
                        final focalInContent =
                            (_focalStart - _panStart) / _scaleStart;
                        final rawPan =
                            details.localFocalPoint -
                            focalInContent * nextScale;
                        setState(() {
                          _scale = nextScale;
                          _pan = clampPan(rawPan, nextScale);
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
                        final dxNorm =
                            (delta.dx * accel) / (vr.width * zoomDamp);
                        final dyNorm =
                            (delta.dy * accel) / (vr.height * zoomDamp);
                        final nextX = (_cursorX + dxNorm).clamp(0.0, 1.0);
                        final nextY = (_cursorY + dyNorm).clamp(0.0, 1.0);
                        setState(() {
                          _cursorX = nextX;
                          _cursorY = nextY;
                        });
                        final now = DateTime.now();
                        if (now.difference(_lastMoveSent).inMilliseconds >=
                            14) {
                          _lastMoveSent = now;
                          _sendInput({
                            'kind': 'mouse_move',
                            'x': nextX,
                            'y': nextY,
                          });
                        }
                      } else if (_scale > 1.02 && !_isDirectDragging) {
                        setState(() {
                          _pan = clampPan(_pan + delta, _scale);
                        });
                      } else if (_isDirectDragging) {
                        final (nx, ny) = _screenToNormalized(
                          details.localFocalPoint,
                          vr,
                        );
                        setState(() {
                          _cursorX = nx;
                          _cursorY = ny;
                        });
                        final now = DateTime.now();
                        if (now.difference(_lastMoveSent).inMilliseconds >=
                            14) {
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
                      child: _buildDesktop(vr, mq.devicePixelRatio),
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
                    style: const TextStyle(
                      color: Colors.transparent,
                      fontSize: 1,
                    ),
                    decoration: const InputDecoration.collapsed(hintText: ''),
                  ),
                ),
              ),

              if (_barsVisible && landscape && !keyboardOpen)
                _buildLandscapeControls(mq)
              else if (_barsVisible && !landscape)
                Positioned(
                  left: mq.padding.left,
                  right: mq.padding.right,
                  top: 0,
                  child: _buildTopBar(topPad),
                )
              else if (!_barsVisible && !keyboardOpen)
                Positioned(
                  top: topPad,
                  left: (screen.width - 104) / 2,
                  child: GestureDetector(
                    onTap: () => setState(() => _barsVisible = true),
                    child: Container(
                      width: 104,
                      height: 22,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: const Color(0xCC0A1230),
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(color: const Color(0x446E8CFF)),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.keyboard_arrow_down,
                            size: 15,
                            color: Colors.white70,
                          ),
                          SizedBox(width: 2),
                          Text(
                            '显示工具栏',
                            style: TextStyle(color: Colors.white, fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

              if (_barsVisible && !landscape && _scale > 1.01)
                Positioned(
                  top: topPad + 44,
                  right: mq.padding.right + 12 + _portraitButtonWidth(mq),
                  child: _zoomReset(),
                ),

              if (keyboardOpen || (_barsVisible && !landscape))
                Positioned(
                  left: mq.padding.left,
                  right: mq.padding.right,
                  bottom: keyboardInset > 0 ? keyboardInset : bottomPad,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!keyboardOpen && _windows.isNotEmpty)
                        WindowDock(
                          windows: _windows,
                          onActivate: _activateWindow,
                        ),
                      _buildUnifiedBottomBar(keyboardOpen),
                    ],
                  ),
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
                            const Icon(
                              Icons.error_outline,
                              color: Color(0xFFDC2626),
                              size: 32,
                            ),
                          const SizedBox(height: 14),
                          Text(
                            _connState == 'connecting'
                                ? '正在连接 $_remoteName'
                                : '会话已中断',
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
                            style: const TextStyle(
                              fontSize: 13,
                              color: Color(0xFF475569),
                            ),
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

  Widget _sessionInfo({required bool compact}) {
    final latency = _rttMs == null ? '' : '  ·  ${_rttMs}ms';
    final stats =
        '$_fps fps$latency  ·  ${_showVideo ? "H.264" : "JPEG"}  ·  $_kbPerSec KB/s';
    const shadows = [
      Shadow(blurRadius: 3),
      Shadow(blurRadius: 6),
      Shadow(blurRadius: 2),
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(
          Icons.circle,
          size: 6,
          color: Color(0xFF52E1AE),
          shadows: shadows,
        ),
        const SizedBox(width: 6),
        Flexible(
          child: IgnorePointer(
            child: Text(
              compact ? '$_remoteName\n$stats' : '$_remoteName  ·  $stats',
              maxLines: compact ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                height: 1.35,
                fontWeight: FontWeight.w500,
                shadows: shadows,
              ),
            ),
          ),
        ),
        if (!compact && _scale > 1.01) _zoomReset(),
      ],
    );
  }

  Widget _zoomReset() {
    return Tooltip(
      message: '恢复 1 倍',
      child: InkWell(
        onTap: _resetZoom,
        borderRadius: BorderRadius.circular(10),
        child: SizedBox(
          width: 48,
          height: 34,
          child: Center(
            child: Text(
              '${_scale.toStringAsFixed(1)}×',
              style: const TextStyle(
                color: Color(0xFF96D8FF),
                fontSize: 12,
                fontWeight: FontWeight.w600,
                shadows: [
                  Shadow(blurRadius: 3),
                  Shadow(blurRadius: 6),
                  Shadow(blurRadius: 2),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(double topPad) {
    return Padding(
      padding: EdgeInsets.fromLTRB(8, topPad + 6, 8, 0),
      child: Row(
        children: [
          _barIconBtn(
            icon: Icons.arrow_back_ios_new_rounded,
            tip: '返回',
            onTap: () => Navigator.of(context).pop(),
          ),
          const SizedBox(width: 8),
          Expanded(child: _sessionInfo(compact: true)),
          _topPill(
            _presetLabel(_preset),
            _cycleQuality,
            accent: _preset == _QualityPreset.hd,
          ),
          const SizedBox(width: 4),
          _barIconBtn(
            icon: Icons.stay_current_landscape_rounded,
            tip: '切换横屏',
            onTap: _toggleOrientation,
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
          color: accent ? const Color(0xFF002BFF) : const Color(0xB818202D),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
            color: accent ? const Color(0xFF3B66FF) : Colors.white12,
          ),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            text,
            maxLines: 1,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  void _activateWindow(int id) {
    HapticFeedback.selectionClick();
    _sendJson({'type': 'activate_window', 'id': id});
  }

  Widget _buildLandscapeControls(MediaQueryData mq) {
    final left = mq.viewPadding.left + 4;
    final right = mq.viewPadding.right + 4;
    final top = mq.padding.top + 6;
    final bottom = mq.padding.bottom + 6;
    return Positioned.fill(
      child: Stack(
        children: [
          Positioned(
            top: top,
            bottom: bottom,
            left: left,
            width: 54,
            child: Column(
              children: [
                _barIconBtn(
                  icon: Icons.arrow_back_ios_new_rounded,
                  tip: '返回',
                  onTap: () => Navigator.of(context).pop(),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: _windows.isEmpty
                        ? const SizedBox.shrink()
                        : WindowDock(
                            windows: _windows,
                            onActivate: _activateWindow,
                            vertical: true,
                          ),
                  ),
                ),
                _topPill(
                  _presetLabel(_preset),
                  _cycleQuality,
                  accent: _preset == _QualityPreset.hd,
                ),
                const SizedBox(height: 4),
                _barIconBtn(
                  icon: Icons.stay_current_portrait_rounded,
                  tip: '切换竖屏',
                  onTap: _toggleOrientation,
                ),
              ],
            ),
          ),
          Positioned(
            right: right,
            top: top,
            bottom: bottom,
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 1),
                decoration: BoxDecoration(
                  color: const Color(0xB818202D),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.white12),
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ..._pointerButtons(),
                      _barIconBtn(
                        icon: Icons.keyboard_rounded,
                        tip: '打开键盘',
                        onTap: _toggleKeyboard,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: mq.viewPadding.top + 5,
            left: left + 60,
            right: right + 60,
            child: Center(child: _sessionInfo(compact: false)),
          ),
        ],
      ),
    );
  }

  List<Widget> _pointerButtons() {
    return [
      _barIconBtn(
        icon: Icons.visibility_off_outlined,
        tip: '隐藏工具栏',
        onTap: () => setState(() => _barsVisible = false),
      ),
      _barIconBtn(
        icon: _trackpadMode ? Icons.mouse_rounded : Icons.touch_app_rounded,
        tip: _trackpadMode ? '触控板模式' : '直点模式',
        active: _trackpadMode,
        onTap: () {
          setState(() => _trackpadMode = !_trackpadMode);
          _sendJson({'type': 'stream_config', ..._presetPayload(_preset)});
        },
      ),
      _barIconBtn(
        icon: Icons.ads_click_rounded,
        tip: '鼠标右键',
        onTap: () {
          _clickAt(_cursorX, _cursorY, button: 'right');
          HapticFeedback.lightImpact();
        },
      ),
      _barIconBtn(
        icon: Icons.content_paste_go_rounded,
        tip: '发送剪贴板',
        onTap: _syncLocalClipboardToRemote,
      ),
      _barIconBtn(
        icon: Icons.keyboard_arrow_up_rounded,
        tip: '向上滚动',
        onTap: () =>
            _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': -160}),
      ),
      _barIconBtn(
        icon: Icons.keyboard_arrow_down_rounded,
        tip: '向下滚动',
        onTap: () =>
            _sendInput({'kind': 'mouse_wheel', 'delta_x': 0, 'delta_y': 160}),
      ),
    ];
  }

  Widget _buildUnifiedBottomBar(bool kbOpen) {
    return Container(
      height: kbOpen ? 46 : 40,
      margin: kbOpen ? EdgeInsets.zero : const EdgeInsets.fromLTRB(8, 0, 8, 8),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: const Color(0xC018202D),
        borderRadius: BorderRadius.circular(kbOpen ? 0 : 18),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          if (!kbOpen)
            ..._pointerButtons()
          else ...[
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _keyChip('Esc', () => _sendKeyTap('Escape', 'Escape')),
                    _keyChip('Tab', () => _sendKeyTap('Tab', 'Tab')),
                    _keyChip('Win', () => _sendKeyTap('Meta', 'MetaLeft')),
                    _keyChip(
                      'Ctrl+C',
                      () => _sendCombo('Control', 'ControlLeft', 'c', 'KeyC'),
                    ),
                    _keyChip(
                      'Ctrl+V',
                      () => _sendCombo('Control', 'ControlLeft', 'v', 'KeyV'),
                    ),
                    _keyChip(
                      'Ctrl+A',
                      () => _sendCombo('Control', 'ControlLeft', 'a', 'KeyA'),
                    ),
                    _keyChip(
                      'Ctrl+Z',
                      () => _sendCombo('Control', 'ControlLeft', 'z', 'KeyZ'),
                    ),
                    _keyChip('退格', () => _sendKeyTap('Backspace', 'Backspace')),
                    _keyChip('回车', () => _sendKeyTap('Enter', 'Enter')),
                    _keyChip('↑', () => _sendKeyTap('ArrowUp', 'ArrowUp')),
                    _keyChip('↓', () => _sendKeyTap('ArrowDown', 'ArrowDown')),
                    _keyChip('←', () => _sendKeyTap('ArrowLeft', 'ArrowLeft')),
                    _keyChip(
                      '→',
                      () => _sendKeyTap('ArrowRight', 'ArrowRight'),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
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

  double _portraitButtonWidth(MediaQueryData media) =>
      ((media.size.width - media.padding.horizontal - 27) / 7).clamp(0.0, 44.0);

  Widget _barIconBtn({
    required IconData icon,
    required String tip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final media = MediaQuery.of(context);
    final sideButton = media.orientation == Orientation.landscape;
    return Tooltip(
      message: tip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(9),
        child: Container(
          width: sideButton ? 36 : _portraitButtonWidth(media),
          height: sideButton ? 36 : 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? const Color(0xFF3478F6) : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Icon(
            icon,
            size: 18,
            color: Colors.white,
            shadows: const [Shadow(blurRadius: 5), Shadow(blurRadius: 2)],
          ),
        ),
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
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: const Color(0xFF19295A),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: const Color(0x446E8CFF)),
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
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
  bool shouldRepaint(covariant _WaterRipplePainter old) =>
      old.progress != progress;
}

class _CursorPainter extends CustomPainter {
  const _CursorPainter(this.isLeftDragging);

  static const screenSize = Size(26, 32);
  static const hotspot = Offset(10, 10);
  final bool isLeftDragging;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.translate(hotspot.dx, hotspot.dy);
    if (isLeftDragging) {
      canvas.drawCircle(
        Offset.zero,
        8,
        Paint()..color = const Color(0x553B66FF),
      );
    }
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(0, 13.8)
      ..lineTo(3.3, 10.8)
      ..lineTo(6, 16)
      ..lineTo(7.9, 15.1)
      ..lineTo(5.2, 9.9)
      ..lineTo(9.8, 9.9)
      ..close();
    canvas.drawPath(
      path.shift(const Offset(0.7, 1)),
      Paint()
        ..color = Colors.black45
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.4),
    );
    canvas.drawPath(path, Paint()..color = const Color(0xFF002BFF));
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CursorPainter old) =>
      old.isLeftDragging != isLeftDragging;
}
