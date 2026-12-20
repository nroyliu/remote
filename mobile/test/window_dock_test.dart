import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_mobile/pages/window_dock.dart';
import 'package:remotedesk_mobile/pages/session_viewport.dart';

void main() {
  test('1x desktop is centered between controls without a status strip', () {
    const screen = Size(832, 384);
    const remote = Size(1920, 1080);
    final wide = fittedDesktop(
      screen,
      remote,
      EdgeInsets.zero,
      controls: true,
      dock: true,
    );
    expect((wide.center - screen.center(Offset.zero)).distance, lessThan(0.001));
    expect(wide.top, 0);
    expect(wide.bottom, screen.height);
    expect(wide.left, greaterThanOrEqualTo(58));
    const safe = EdgeInsets.fromLTRB(30, 4, 8, 12);
    final inset = fittedDesktop(
      screen,
      remote,
      safe,
      controls: true,
      dock: true,
    );
    expect(inset.left, greaterThanOrEqualTo(30 + 58));
    expect((inset.center - screen.center(Offset.zero)).distance, lessThan(0.001));
    const portrait = Size(384, 832);
    final tall = fittedDesktop(
      portrait,
      remote,
      EdgeInsets.zero,
      controls: true,
      dock: true,
    );
    expect((tall.center - portrait.center(Offset.zero)).distance, lessThan(0.001));
    expect(tall.width, portrait.width);
  });

  test(
    'zoom covers the screen under floating controls and pans to either edge',
    () {
      const screen = Size(832, 384);
      final video = fittedDesktop(
        screen,
        const Size(1920, 1080),
        EdgeInsets.zero,
        controls: true,
        dock: true,
      );
      Rect projected(Offset delta, double scale) {
        final pan = clampDesktopPan(delta, scale, screen, video);
        return (video.topLeft * scale + pan) & (video.size * scale);
      }

      const far = Offset(10000, 10000);
      expect(projected(far, 1), video);
      expect((projected(far, 2).topLeft - Offset.zero).distance, lessThan(0.001));
      expect((projected(-far, 2).bottomRight - screen.bottomRight(Offset.zero)).distance, lessThan(0.001));
      final zoom = projected(-video.center, 2);
      expect(zoom.contains(const Offset(1, 1)), isTrue);
      expect(zoom.contains(const Offset(831, 383)), isTrue);
    },
  );

  test('window snapshots reuse icons only for the same open window', () {
    final first = RemoteWindow.update([
      {'id': 1, 'title': 'First', 'icon': 'AQID'},
      {'id': 2, 'title': 'Second', 'icon': 'BAUG'},
    ], []);
    final next = RemoteWindow.update([
      {'id': 2, 'title': 'Updated', 'active': true},
      {'id': 3, 'title': 'Third', 'minimized': true},
    ], first);
    expect(next.first.icon, same(first.last.icon));
    expect(next.first.active, isTrue);
    expect(next.last.icon, isNull);
    expect(next.last.minimized, isTrue);
  });

  testWidgets('Mac hide and restore keep the same icon and position', (tester) async {
    final first = RemoteWindow.update([
      {'id': 4, 'title': 'Editor', 'active': true},
      {'id': 7, 'title': 'Browser'},
    ], []);
    int? selected;
    Future<void> show(List<RemoteWindow> windows) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WindowDock(
            windows: windows,
            hideOnRepeat: true,
            onActivate: (id) => selected = id,
          ),
        ),
      ),
    );
    await show(first);
    final tile = find.byKey(const ValueKey(4));
    final position = tester.getCenter(tile);
    expect(find.byTooltip('隐藏应用 · Editor'), findsOneWidget);
    await tester.tap(tile);
    expect(selected, 4);
    selected = null;
    await show(RemoteWindow.update([
      {'id': 4, 'title': 'Editor', 'minimized': true},
      {'id': 7, 'title': 'Browser', 'active': true},
    ], first));
    await tester.pumpAndSettle();
    expect(tester.getCenter(tile), position);
    expect(find.byTooltip('还原 · Editor'), findsOneWidget);
    await tester.tap(tile);
    expect(selected, 4);
  });

  testWidgets('Mac icons are larger without changing either dock layout', (
    tester,
  ) async {
    final windows = RemoteWindow.update([
      {
        'id': 1,
        'title': 'Editor',
        'icon': 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4'
            'z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
      },
    ], []);
    for (final vertical in [false, true]) {
      for (final mac in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WindowDock(
                windows: windows,
                vertical: vertical,
                hideOnRepeat: mac,
                onActivate: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.getSize(find.byType(Image)), Size.square(mac ? 32 : 28));
        expect(
          tester.getSize(find.byKey(const ValueKey(1))),
          vertical ? const Size(44, 48) : const Size(48, 44),
        );
      }
    }
  });

  testWidgets('scroll and select a window by ID even with duplicate titles', (
    tester,
  ) async {
    int? selected;
    final windows = List.generate(
      12,
      (i) => RemoteWindow(
        id: i,
        title: 'Editor',
        active: i == 0,
        minimized: i == 11,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: WindowDock(
              windows: windows,
              onActivate: (id) => selected = id,
            ),
          ),
        ),
      ),
    );
    expect(find.byTooltip('最小化 · Editor'), findsOneWidget);
    expect(find.byTooltip('还原 · Editor'), findsOneWidget);
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();
    expect(selected, isNull);
    await tester.tap(find.byKey(const ValueKey(11)));
    await tester.pumpAndSettle();
    expect(selected, 11);
  });
  testWidgets('landscape dock scrolls vertically and selects the last window', (
    tester,
  ) async {
    int? selected;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 54,
            height: 180,
            child: WindowDock(
              vertical: true,
              windows: List.generate(
                12,
                (i) => RemoteWindow(
                  id: i,
                  title: 'Editor $i',
                  active: i == 0,
                  minimized: false,
                ),
              ),
              onActivate: (id) => selected = id,
            ),
          ),
        ),
      ),
    );
    expect(
      tester.getCenter(find.byKey(const ValueKey(1))).dy,
      greaterThan(tester.getCenter(find.byKey(const ValueKey(0))).dy),
    );
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -500),
    );
    await tester.pumpAndSettle();
    expect(selected, isNull);
    await tester.tap(find.byKey(const ValueKey(11)));
    await tester.pumpAndSettle();
    expect(selected, 11);
  });
}
