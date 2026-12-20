import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';

class RemoteWindow {
  final int id;
  final String title;
  final bool active;
  final bool minimized;
  final Uint8List? icon;

  const RemoteWindow({
    required this.id,
    required this.title,
    required this.active,
    required this.minimized,
    this.icon,
  });

  static List<RemoteWindow> update(
    List<dynamic> items,
    List<RemoteWindow> previous,
  ) {
    final cached = {for (final w in previous) w.id: w.icon};
    final windows = <RemoteWindow>[];
    for (final item in items.take(128)) {
      if (item is! Map || item['id'] is! int || item['title'] is! String) {
        continue;
      }
      final id = item['id'] as int;
      final png = item['icon'];
      var icon = cached[id];
      if (png is String && png.length <= 96 * 1024) {
        try {
          icon = base64Decode(png);
        } on FormatException {
          icon = null;
        }
      }
      windows.add(
        RemoteWindow(
          id: id,
          title: item['title'],
          active: item['active'] == true,
          minimized: item['minimized'] == true,
          icon: icon,
        ),
      );
    }
    return windows;
  }
}

class SessionStyle {
  const SessionStyle({this.dark = false, this.floating = true});

  final bool dark;
  final bool floating;
  Color get ink => dark ? const Color(0xffe0ecff) : const Color(0xff25385c);
  Color get muted => dark ? const Color(0xffacbdd7) : const Color(0xff586b88);
  Color get accent => dark ? const Color(0xff93baff) : const Color(0xff285aff);
  Color get surface => dark ? const Color(0xff202b42) : Colors.white;
  Color get selected =>
      dark ? const Color(0x995071ab) : const Color(0xffdce8ff);
  BoxDecoration get rail => BoxDecoration(
    color: surface.withValues(alpha: floating ? .76 : .9),
    borderRadius: BorderRadius.circular(floating ? 19 : 0),
    border: Border.all(color: dark ? Colors.white12 : Colors.white60),
    boxShadow: floating
        ? const [
            BoxShadow(
              color: Color(0x241f5094),
              blurRadius: 16,
              offset: Offset(0, 4),
            ),
          ]
        : null,
  );
}

class WindowDock extends StatelessWidget {
  const WindowDock({
    super.key,
    required this.windows,
    required this.onActivate,
    this.vertical = false,
    this.hideOnRepeat = false,
    this.onLeft = true,
    this.style = const SessionStyle(),
  });
  final List<RemoteWindow> windows;
  final ValueChanged<int> onActivate;
  final bool vertical;
  final bool hideOnRepeat;
  final bool onLeft;
  final SessionStyle style;

  @override
  Widget build(BuildContext context) {
    final axis = vertical ? Axis.vertical : Axis.horizontal;
    return Container(
      height: vertical ? null : 54,
      width: vertical ? 54 : null,
      alignment: Alignment.center,
      padding: EdgeInsets.symmetric(
        horizontal: vertical ? 0 : 5,
        vertical: vertical ? 5 : 0,
      ),
      decoration: vertical && !style.floating ? null : style.rail,
      child: SingleChildScrollView(
        scrollDirection: axis,
        child: Flex(
          direction: axis,
          mainAxisSize: MainAxisSize.min,
          children: [for (final window in windows) _tile(window)],
        ),
      ),
    );
  }

  Widget _tile(RemoteWindow window) {
    final icon = window.icon;
    final action = window.active
        ? (hideOnRepeat ? '隐藏应用' : '最小化')
        : window.minimized
        ? '还原'
        : '切换到';
    final fallback = Text(
      window.title.trim().characters.take(1).toString(),
      style: TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: style.ink,
      ),
    );
    return Semantics(
      key: ValueKey(window.id),
      button: true,
      selected: window.active,
      child: Tooltip(
        message: '$action · ${window.title}',
        preferBelow: false,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => onActivate(window.id),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: 44,
            height: 44,
            margin: vertical
                ? const EdgeInsets.symmetric(vertical: 2)
                : const EdgeInsets.symmetric(horizontal: 2),
            decoration: BoxDecoration(
              color: window.active ? style.selected : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Flex(
              direction: vertical ? Axis.horizontal : Axis.vertical,
              textDirection: vertical && !onLeft
                  ? TextDirection.rtl
                  : TextDirection.ltr,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(width: vertical ? 3 : 0, height: vertical ? 0 : 3),
                SizedBox.square(
                  dimension: hideOnRepeat ? 32 : 28,
                  child: icon == null
                      ? Center(child: fallback)
                      : Image.memory(
                          icon,
                          fit: BoxFit.contain,
                          filterQuality: FilterQuality.high,
                          errorBuilder: (_, _, _) => Center(child: fallback),
                        ),
                ),
                SizedBox(width: vertical ? 4 : 0, height: vertical ? 0 : 4),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  width: vertical
                      ? 3
                      : window.active
                      ? 18
                      : 5,
                  height: vertical ? (window.active ? 18 : 5) : 3,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(2),
                    color: window.active
                        ? style.accent
                        : window.minimized
                        ? Colors.transparent
                        : style.muted.withValues(alpha: .45),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
