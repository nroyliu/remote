import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'window_dock.dart';

enum SessionAction {
  pointer,
  keyboard,
  layout,
  rotate,
  swap,
  theme,
  more,
  visibility,
  disconnect,
  reset,
}

class SessionControls extends StatelessWidget {
  const SessionControls({
    super.key,
    required this.style,
    required this.visible,
    required this.controlsRight,
    required this.trackpad,
    required this.statsVisible,
    required this.name,
    required this.route,
    required this.latency,
    required this.fps,
    required this.bandwidth,
    required this.zoom,
    required this.windows,
    required this.hideOnRepeat,
    this.keyboardOpen = false,
    required this.onActivate,
    required this.onAction,
  });

  final SessionStyle style;
  final bool visible, controlsRight, trackpad, statsVisible, hideOnRepeat, keyboardOpen;
  final String name, route, bandwidth;
  final int? latency;
  final int fps;
  final double zoom;
  final List<RemoteWindow> windows;
  final ValueChanged<int> onActivate;
  final ValueChanged<SessionAction> onAction;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final landscape = media.orientation == Orientation.landscape;
    final safe = media.viewPadding.copyWith(
      bottom: math.max(media.viewPadding.bottom, media.systemGestureInsets.bottom),
    );
    final topSafe = media.viewPadding.top;
    final bottomSafe = media.viewPadding.bottom;
    final inset = style.floating ? 8.0 : 0.0;
    if (!visible) {
      final reveal = Align(
        alignment: !landscape
            ? Alignment.bottomCenter
            : controlsRight
            ? Alignment.centerRight
            : Alignment.centerLeft,
        child: IconButton.filled(
          tooltip: '展开工具',
          style: IconButton.styleFrom(
            backgroundColor: const Color(0xff285aff),
            minimumSize: landscape ? const Size(34, 58) : const Size(58, 34),
          ),
          onPressed: () => onAction(SessionAction.visibility),
          icon: Icon(
            !landscape
                ? Icons.expand_less
                : controlsRight
                ? Icons.chevron_left
                : Icons.chevron_right,
          ),
        ),
      );
      return landscape ? Padding(padding: safe, child: reveal) : reveal;
    }
    final dock = WindowDock(
      windows: windows,
      onActivate: onActivate,
      vertical: landscape,
      hideOnRepeat: hideOnRepeat,
      style: style,
      onLeft: controlsRight,
    );
    return Stack(
      children: [
        if (landscape) ...[
          if (windows.isNotEmpty && !keyboardOpen)
            _side(controlsRight, dock, windows.length * 48.0 + 12, safe),
          if (!keyboardOpen)
            _side(!controlsRight, _tools(true), 362, safe),
          Positioned(
            left: safe.left + 64,
            right: safe.right + 64,
            top: topSafe + 8,
            child: Center(
              child: SizedBox(
                height: 30,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 120),
                  opacity: (statsVisible || zoom > 1.01) ? 1 : 0,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: style.surface.withValues(alpha: .9),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: _metrics(),
                  ),
                ),
              ),
            ),
          ),
        ] else ...[
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: _header(topInset: topSafe),
          ),
          if (!keyboardOpen)
            Positioned(
              left: inset * 1.5,
              right: inset * 1.5,
              bottom: style.floating ? inset + bottomSafe : 0,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (windows.isNotEmpty) ...[dock, SizedBox(height: inset)],
                  _tools(
                    false,
                    bottomInset: style.floating ? 0 : bottomSafe,
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Widget _side(bool left, Widget child, double height, EdgeInsets safe) {
    final inset = style.floating ? 7.0 : 0.0;
    final edge = left ? safe.left : safe.right;
    return Positioned(
      left: left ? 0 : null,
      right: left ? null : 0,
      top: 0,
      bottom: 0,
      width: edge + inset + (style.floating ? 54 : 62),
      child: Container(
        decoration: style.floating ? null : style.rail,
        padding: EdgeInsets.only(
          left: left ? edge + inset : 0,
          right: left ? 0 : edge + inset,
          top: safe.top + inset,
          bottom: safe.bottom + inset,
        ),
        child: Center(
          child: SizedBox(
            width: double.infinity,
            height: style.floating ? height : double.infinity,
            child: child,
          ),
        ),
      ),
    );
  }

  Widget _tools(bool vertical, {double bottomInset = 0}) {
    final tools = [
      (
        SessionAction.pointer,
        trackpad ? '触控板模式' : '直点模式',
        trackpad ? Icons.mouse_outlined : Icons.touch_app_outlined,
      ),
      (SessionAction.keyboard, '打开键盘', Icons.keyboard_outlined),
      (
        SessionAction.layout,
        style.floating ? '切换到分区模式' : '切换到悬浮模式',
        style.floating
            ? Icons.fullscreen_exit_rounded
            : Icons.fullscreen_rounded,
      ),
      (
        SessionAction.rotate,
        vertical ? '切换竖屏' : '切换横屏',
        Icons.screen_rotation_outlined,
      ),
      if (vertical) (SessionAction.swap, '左右互换', Icons.swap_horiz_rounded),
      (
        SessionAction.theme,
        style.dark ? '切换到浅色模式' : '切换到深色模式',
        style.dark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
      ),
      (SessionAction.more, '会话设置', Icons.more_horiz_rounded),
      (
        SessionAction.visibility,
        '收起工具',
        !vertical
            ? Icons.expand_more_rounded
            : controlsRight
            ? Icons.chevron_right_rounded
            : Icons.chevron_left_rounded,
      ),
    ];
    final extraBottom = vertical || style.floating ? 0.0 : bottomInset;
    return Container(
      height: vertical ? null : 54 + extraBottom,
      padding: EdgeInsets.fromLTRB(4, 4, 4, 4 + extraBottom),
      decoration: vertical && !style.floating ? null : style.rail,
      child: Flex(
        direction: vertical ? Axis.vertical : Axis.horizontal,
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (final (action, label, icon) in tools)
            Flexible(
              child: IconButton(
                tooltip: label,
                onPressed: () => onAction(action),
                style: IconButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size.square(44),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  foregroundColor: action == SessionAction.pointer
                      ? Colors.white
                      : style.ink,
                  backgroundColor: action == SessionAction.pointer
                      ? const Color(0xff285aff)
                      : null,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(13),
                  ),
                ),
                icon: Icon(icon, size: 23),
              ),
            ),
        ],
      ),
    );
  }

  Widget _header({required double topInset}) => Container(
    padding: EdgeInsets.fromLTRB(
      18,
      topInset + 6,
      10,
      24,
    ),
    decoration: BoxDecoration(
      color: style.surface.withValues(alpha: .9),
      border: Border(
        bottom: BorderSide(color: style.surface.withValues(alpha: .7)),
      ),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: style.ink,
                        fontWeight: FontWeight.bold,
                        fontSize: 17,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Icon(Icons.circle, size: 6, color: Color(0xff00ad79)),
                  const SizedBox(width: 5),
                  Text(
                    route,
                    style: TextStyle(color: style.muted, fontSize: 11),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: '断开连接',
              onPressed: () => onAction(SessionAction.disconnect),
              icon: Icon(
                Icons.power_settings_new_rounded,
                size: 21,
                color: style.dark
                    ? const Color(0xffff9eae)
                    : const Color(0xffc42a41),
              ),
            ),
          ],
        ),
        SizedBox(
          height: 22,
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: statsVisible ? _metrics(includeZoom: false) : null,
                ),
              ),
              SizedBox(
                width: 56,
                child: zoom > 1.01
                    ? FittedBox(fit: BoxFit.scaleDown, child: _zoomReset())
                    : null,
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _metrics({bool includeZoom = true}) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (statsVisible)
          for (final (icon, value) in [
            (Icons.signal_cellular_alt, '${latency ?? '–'} ms'),
            (Icons.desktop_windows_outlined, '$fps FPS'),
            (Icons.speed_rounded, '$bandwidth Mbps'),
          ]) ...[
            Icon(
              icon,
              size: 15,
              color: icon == Icons.signal_cellular_alt
                  ? const Color(0xff00ad79)
                  : style.muted,
            ),
            const SizedBox(width: 4),
            Text(
              value,
              style: TextStyle(
                fontSize: 12,
                color: style.ink,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 12),
          ],
        if (includeZoom && zoom > 1.01) _zoomReset(),
      ],
    ),
  );

  Widget _zoomReset() => Tooltip(
    message: '恢复 1 倍',
    child: InkWell(
      onTap: () => onAction(SessionAction.reset),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
        child: Text(
          '${zoom.toStringAsFixed(1)}×',
          style: TextStyle(
            color: style.accent,
            fontSize: 12,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    ),
  );
}
