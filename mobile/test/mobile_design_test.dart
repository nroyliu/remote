import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:remotedesk_mobile/models.dart';
import 'package:remotedesk_mobile/pages/home_devices.dart';
import 'package:remotedesk_mobile/pages/home_page.dart';
import 'package:remotedesk_mobile/pages/session_controls.dart';
import 'package:remotedesk_mobile/pages/session_page.dart';
import 'package:remotedesk_mobile/pages/window_dock.dart';
import 'package:remotedesk_mobile/services/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('quick connect distinguishes relay IDs and direct hosts', () {
    final relay = DeviceDestination.parse('123 456 789')!;
    expect(relay.relay, isTrue);
    expect(relay.address, '123456789');
    expect(
      DeviceDestination.parse('192.168.0.1:19800')!.address,
      '192.168.0.1',
    );
    expect(DeviceDestination.parse('studio.local:7777')!.relay, isFalse);
    for (final invalid in [
      '',
      '12345678',
      '999.0.0.1',
      '10.0.0.1:0',
      'localhost:65536',
    ]) {
      expect(DeviceDestination.parse(invalid), isNull);
    }
  });

  test(
    'recent devices follow LAN address changes and retain separate relay routes',
    () async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService();
      await storage.remember(DeviceDestination.parse('123456789')!, 'MacBook');
      for (final address in ['10.0.0.1', '10.0.0.3']) {
        await storage.remember(
          DeviceDestination(
            address: address,
            name: 'MacBook',
            os: 'macos',
            relay: false,
            deviceId: '123456789',
          ),
          'MacBook',
        );
      }
      final restored = StorageService();
      await restored.load();
      expect(restored.recent.map((item) => item.address), [
        '10.0.0.3',
        '123456789',
      ]);
      expect(restored.recent.first.os, 'macos');
      expect(restored.recent.first.lastUsed, greaterThan(0));
    },
  );

  test('every shared device rule has a bundled PNG', () async {
    final rules =
        jsonDecode(await rootBundle.loadString('assets/devices/rules.json'))
            as Map;
    expect(rules.length, 18);
    for (final name in rules.keys) {
      final bytes = await rootBundle.load('assets/devices/$name.png');
      expect(bytes.getUint32(0), 0x89504e47);
    }
  });

  testWidgets(
    'narrow home supports grid, connection methods, LAN and settings',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.reset);
      final storage = StorageService();
      storage.recent.add(
        const DeviceDestination(
          address: '10.0.0.3',
          name: 'MacBook Air',
          os: 'macos',
          relay: false,
        ),
      );
      await tester.pumpWidget(MaterialApp(home: HomePage(storage: storage)));
      await tester.pumpAndSettle();
      expect(find.text('MacBook Air'), findsOneWidget);
      await tester.tap(find.byTooltip('网格视图'));
      await tester.pumpAndSettle();
      expect(tester.widget<DeviceTile>(find.byType(DeviceTile)).grid, isTrue);
      await tester.tap(find.text('MacBook Air'));
      await tester.pumpAndSettle();
      expect(find.text('申请控制'), findsOneWidget);
      await tester.tap(find.text('使用密码连接'));
      await tester.pumpAndSettle();
      expect(find.text('密码连接'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('局域网'));
      await tester.pumpAndSettle();
      expect(find.text('重新扫描'), findsOneWidget);
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.text('公网中继服务端'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('session starts fitted and stays fitted on rotation', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const channel = MethodChannel('remotedesk/ui');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final page = MaterialApp(
      home: SessionPage(
        target: SessionTarget(
          mode: 'lan',
          label: 'Test',
          wsUrl: 'invalid:',
          authMode: SessionAuthMode.request,
        ),
      ),
    );
    for (final screen in [const Size(390, 844), const Size(844, 390)]) {
      tester.view.physicalSize = screen;
      await tester.pumpWidget(page);
      final desktop = tester.getRect(find.byType(RawImage));
      final fit = applyBoxFit(BoxFit.contain, const Size(1920, 1080), screen);
      expect(desktop.width, closeTo(fit.destination.width, .001));
      expect(desktop.height, closeTo(fit.destination.height, .001));
      expect((desktop.center - screen.center(Offset.zero)).distance, lessThan(.001));
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'portrait zoom changes do not rescale or move header metrics',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.viewPadding = const FakeViewPadding(top: 47);
      addTearDown(tester.view.reset);
      SessionAction? action;
      Future<List<Rect>> measure(double zoom, {required bool floating}) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SessionControls(
                style: SessionStyle(floating: floating),
                visible: true,
                controlsRight: true,
                trackpad: true,
                statsVisible: true,
                name: 'MacBook Pro',
                route: '局域网直连',
                latency: 123,
                fps: 30,
                bandwidth: '12.3',
                zoom: zoom,
                windows: const [],
                hideOnRepeat: true,
                onActivate: (_) {},
                onAction: (value) => action = value,
              ),
            ),
          ),
        );
        final header = tester.getRect(
          find.ancestor(
            of: find.text('MacBook Pro'),
            matching: find.byType(Container),
          ).first,
        );
        expect(header.top, 0);
        expect(header.bottom, lessThanOrEqualTo(47 + 56));
        expect(
          tester.getTopLeft(find.text('MacBook Pro')).dy,
          greaterThanOrEqualTo(47),
        );
        return [
          for (final finder in [
            find.text('MacBook Pro'),
            find.byIcon(Icons.signal_cellular_alt),
            find.text('123 ms'),
            find.byIcon(Icons.desktop_windows_outlined),
            find.text('30 FPS'),
            find.byIcon(Icons.speed_rounded),
            find.text('12.3 Mbps'),
          ])
            Rect.fromPoints(
              tester.getTopLeft(finder),
              tester.getBottomRight(finder),
            ),
        ];
      }

      for (final width in [320.0, 428.0]) {
        tester.view.physicalSize = Size(width, 926);
        final original = await measure(1, floating: false);
        expect(find.byTooltip('恢复 1 倍'), findsNothing);
        expect(await measure(2.1, floating: true), original);
        expect(await measure(10, floating: true), original);
        await tester.tap(find.text('10.0×'));
        expect(action, SessionAction.reset);
        expect(await measure(1, floating: true), original);
      }
    },
  );

  testWidgets(
    'landscape rails and reveal button avoid cutouts and bottom gestures',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(844, 390);
      addTearDown(tester.view.reset);
      final windows = List.generate(
        12,
        (index) => RemoteWindow(
          id: index,
          title: 'Editor $index',
          active: false,
          minimized: false,
        ),
      );
      for (final padding in const [
        FakeViewPadding(left: 47, right: 47, bottom: 21),
        FakeViewPadding(left: 36),
        FakeViewPadding(right: 36),
      ]) {
        tester.view.viewPadding = padding;
        tester.view.systemGestureInsets = const FakeViewPadding(bottom: 16);
        void expectSafe(Finder finder) {
          final rect = tester.getRect(finder);
          expect(rect.left, greaterThanOrEqualTo(padding.left));
          expect(rect.right, lessThanOrEqualTo(844 - padding.right));
          expect(rect.bottom, lessThanOrEqualTo(390 - padding.bottom));
          expect(rect.bottom, lessThanOrEqualTo(390 - 16));
        }

        for (final floating in [false, true]) {
          for (final right in [false, true]) {
            for (final visible in [true, false]) {
              await tester.pumpWidget(
                MaterialApp(
                  home: Scaffold(
                    body: SessionControls(
                      style: SessionStyle(floating: floating),
                      visible: visible,
                      controlsRight: right,
                      trackpad: true,
                      statsVisible: true,
                      name: 'MacBook Pro',
                      route: '局域网直连',
                      latency: 12,
                      fps: 30,
                      bandwidth: '3.2',
                      zoom: 1,
                      windows: windows,
                      hideOnRepeat: true,
                      onActivate: (_) {},
                      onAction: (_) {},
                    ),
                  ),
                ),
              );
              if (!visible) {
                expectSafe(find.byTooltip('展开工具'));
                continue;
              }
              expectSafe(find.byType(WindowDock));
              expectSafe(find.byTooltip('左右互换'));
              expectSafe(find.byTooltip('收起工具'));
              await tester.drag(
                find.byType(SingleChildScrollView),
                const Offset(0, -480),
              );
              await tester.pumpAndSettle();
              expectSafe(find.byKey(const ValueKey(11)));
            }
          }
        }
      }
    },
  );

  testWidgets(
    'portrait stacks the dock above tools, both landscape modes swap sides',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SessionAction? action;
      int? activated;
      Future<void> show(
        Size size, {
        bool right = true,
        bool floating = true,
        bool visible = true,
      }) async {
        tester.view.physicalSize = size;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SessionControls(
                style: SessionStyle(dark: !right, floating: floating),
                visible: visible,
                controlsRight: right,
                trackpad: true,
                statsVisible: true,
                name: 'MacBook Pro',
                route: '局域网直连',
                latency: 12,
                fps: 30,
                bandwidth: '3.2',
                zoom: 2.1,
                windows: RemoteWindow.update([
                  {'id': 1, 'title': 'Editor', 'active': true},
                ], []),
                hideOnRepeat: true,
                onActivate: (id) => activated = id,
                onAction: (value) => action = value,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      const portrait = Size(320, 568);
      const landscape = Size(568, 320);
      final dock = find.byKey(const ValueKey(1));
      final keyboard = find.byTooltip('打开键盘');
      for (final floating in [true, false]) {
        await show(portrait, floating: floating);
        expect(find.text('局域网直连'), findsOneWidget);
        expect(find.byTooltip('左右互换'), findsNothing);
        expect(
          tester.getCenter(dock).dy,
          lessThan(tester.getCenter(keyboard).dy),
        );
        await tester.tap(dock);
        expect(activated, 1);
        await tester.tap(find.byTooltip(floating ? '切换到分区模式' : '切换到悬浮模式'));
        expect(action, SessionAction.layout);
        for (final right in [true, false]) {
          await show(landscape, right: right, floating: floating);
          expect(find.text('30 FPS'), findsOneWidget);
          expect(
            tester.getCenter(dock).dx < tester.getCenter(keyboard).dx,
            right,
          );
          await tester.tap(find.byTooltip('左右互换'));
          expect(action, SessionAction.swap);
          await tester.tap(find.byTooltip(right ? '切换到深色模式' : '切换到浅色模式'));
          expect(action, SessionAction.theme);
        }
      }
      await show(landscape, visible: false);
      expect(dock, findsNothing);
      await tester.tap(find.byTooltip('展开工具'));
      expect(action, SessionAction.visibility);
    },
  );
}
