import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_mobile/pages/session_input.dart';

void main() {
  late List<String> sent;
  late SessionInput input;

  setUp(() {
    sent = [];
    input = SessionInput((message) {
      sent.add(message['event']?['kind'] ?? message['type']);
    });
  });

  testWidgets(
    'idle sync recovers a missed release without interrupting a drag',
    (tester) async {
      input.event({'kind': 'mouse_down', 'button': 'left'});
      for (var tick = 0; tick < 30; tick++) {
        input.sync(touching: true);
      }
      expect(sent, ['mouse_down']);
      await tester.pump(const Duration(seconds: 1));
      input.sync(touching: false);
      expect(sent, ['mouse_down']);
      await tester.pump(const Duration(seconds: 2));
      input.sync(touching: false);
      input.event({'kind': 'key_down', 'code': 'ControlLeft'});
      input.sync(touching: false);
      expect(sent, ['mouse_down', 'release_inputs', 'key_down']);
      await tester.pump(const Duration(seconds: 1));
      expect(sent, ['mouse_down', 'release_inputs', 'key_down']);
      input.event({'kind': 'key_up', 'code': 'ControlLeft'});
      await tester.pump(const Duration(seconds: 2));
      input.sync(touching: false);
      expect(sent, ['mouse_down', 'release_inputs', 'key_down', 'key_up']);
    },
  );

  testWidgets('sync never splits a click and reset cancels its delayed up', (
    tester,
  ) async {
    input.click(.5, .5, 'left');
    input.sync(touching: false);
    expect(sent, ['mouse_down']);
    input.reset();
    input.event({'kind': 'mouse_down', 'button': 'left'});
    await tester.pump(const Duration(milliseconds: 30));
    expect(sent, ['mouse_down', 'mouse_up', 'release_inputs', 'mouse_down']);
  });

  testWidgets('a fast second press cannot be released by the first tap', (
    tester,
  ) async {
    input.click(.5, .5, 'left');
    input.event({'kind': 'mouse_down', 'button': 'left'});
    await tester.pump(const Duration(milliseconds: 30));
    expect(sent, ['mouse_down', 'mouse_up', 'mouse_down']);
  });
}
