import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_mobile/models.dart';

void main() {
  test('formatDeviceId groups 9-digit IDs cleanly', () {
    expect(formatDeviceId('186212760'), '186 212 760');
  });

  test('normalizeWsBase maps http/https to ws/wss', () {
    expect(normalizeWsBase('https://desk.example.com/'), 'wss://desk.example.com');
    expect(normalizeWsBase('http://1.2.3.4:9000'), 'ws://1.2.3.4:9000');
  });
}
