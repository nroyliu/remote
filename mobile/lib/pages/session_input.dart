import 'dart:async';

class SessionInput {
  SessionInput(this._send);

  final void Function(Map<String, dynamic>) _send;
  Timer? _clickTimer;
  Map<String, dynamic>? _pendingUp;
  final Set<String> _heldKeys = {};
  final Set<String> _heldButtons = {};
  Timer? _recoveryTimer;
  bool _touching = false;

  void event(Map<String, dynamic> event) {
    if (event['kind'] == 'mouse_down') _finishClick();
    final kind = event['kind'];
    final code = event['code'];
    final button = event['button'];
    if (code is String && kind == 'key_down') _heldKeys.add(code);
    if (code is String && kind == 'key_up') _heldKeys.remove(code);
    if (button is String && kind == 'mouse_down') _heldButtons.add(button);
    if (button is String && kind == 'mouse_up') _heldButtons.remove(button);
    if (_heldKeys.isEmpty && _heldButtons.isEmpty) {
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
    }
    _send({'type': 'input', 'event': event});
  }

  void click(double horizontal, double vertical, String button) {
    final position = {'button': button, 'x': horizontal, 'y': vertical};
    event({'kind': 'mouse_down', ...position});
    _pendingUp = {'kind': 'mouse_up', ...position};
    _clickTimer = Timer(const Duration(milliseconds: 14), _finishClick);
  }

  void _finishClick() {
    final pending = _pendingUp;
    if (pending == null) return;
    _clickTimer?.cancel();
    _pendingUp = null;
    event(pending);
  }

  void sync({required bool touching}) {
    final hasHeldInput = _heldKeys.isNotEmpty || _heldButtons.isNotEmpty;
    _touching = touching;
    if (touching || _pendingUp != null || !hasHeldInput) {
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
      return;
    }
    _recoveryTimer ??= Timer(const Duration(seconds: 2), () {
      _recoveryTimer = null;
      if (!_touching && (_heldKeys.isNotEmpty || _heldButtons.isNotEmpty)) {
        reset();
      }
    });
  }

  void reset() {
    _finishClick();
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _heldKeys.clear();
    _heldButtons.clear();
    _send({'type': 'release_inputs'});
  }
}
