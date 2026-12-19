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

class WindowDock extends StatelessWidget {
  const WindowDock({
    super.key,
    required this.windows,
    required this.onActivate,
    this.vertical = false,
  });
  final List<RemoteWindow> windows;
  final ValueChanged<int> onActivate;
  final bool vertical;

  @override
  Widget build(BuildContext context) {
    final axis = vertical ? Axis.vertical : Axis.horizontal;
    final dock = Container(
      margin: vertical ? EdgeInsets.zero : const EdgeInsets.only(bottom: 6),
      height: vertical ? null : 54,
      width: vertical ? 54 : null,
      padding: EdgeInsets.symmetric(
        horizontal: vertical ? 0 : 5,
        vertical: vertical ? 5 : 0,
      ),
      decoration: BoxDecoration(
        color: const Color(0xC018202D),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white12),
      ),
      child: SingleChildScrollView(
        scrollDirection: axis,
        child: Flex(
          direction: axis,
          mainAxisSize: MainAxisSize.min,
          children: [for (final window in windows) _tile(window)],
        ),
      ),
    );
    if (vertical) return Center(child: dock);
    return SafeArea(
      top: false,
      bottom: false,
      minimum: const EdgeInsets.symmetric(horizontal: 8),
      child: Center(child: dock),
    );
  }

  Widget _tile(RemoteWindow window) {
    final icon = window.icon;
    final action = window.active
        ? '最小化'
        : window.minimized
        ? '还原'
        : '切换到';
    final fallback = Text(
      window.title.trim().characters.take(1).toString(),
      style: const TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: Colors.white,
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
              color: window.active
                  ? const Color(0xFF314678)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Flex(
              direction: vertical ? Axis.horizontal : Axis.vertical,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(width: vertical ? 3 : 0, height: vertical ? 0 : 3),
                SizedBox.square(
                  dimension: 28,
                  child: Center(
                    child: icon == null
                        ? fallback
                        : Image.memory(
                            icon,
                            width: 28,
                            height: 28,
                            filterQuality: FilterQuality.high,
                            errorBuilder: (_, _, _) => fallback,
                          ),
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
                        ? const Color(0xFF86B3FF)
                        : window.minimized
                        ? Colors.transparent
                        : Colors.white38,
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
