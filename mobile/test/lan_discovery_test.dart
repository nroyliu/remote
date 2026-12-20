import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_mobile/services/lan_discovery.dart';

void main() {
  const cellular = (name: 'pdp_ip0', address: '10.1.2.3');
  const vpn = (name: 'utun2', address: '172.16.0.2');
  const wifi = (name: 'en0', address: '192.168.2.186');
  const ethernet = (name: 'en5', address: '10.0.0.4');

  test('iOS prefers Wi-Fi regardless of interface order', () {
    for (final addresses in [
      [cellular, vpn, ethernet, wifi],
      [vpn, wifi, cellular],
      [wifi, vpn],
    ]) {
      expect(selectLanAddress(addresses, ios: true), wifi);
    }
  });

  test('iOS never falls back to cellular, VPN or an unspecified subnet', () {
    expect(selectLanAddress([cellular, vpn], ios: true), isNull);
    expect(selectLanAddress([], ios: true), isNull);
    expect(selectLanAddress([vpn, ethernet], ios: true), ethernet);
    expect(
      selectLanAddress([(name: 'en0', address: '0.0.0.0')], ios: true),
      isNull,
    );
  });

  test('Android prefers wlan and still supports Ethernet', () {
    const wlan = (name: 'wlan0', address: '172.31.0.7');
    expect(selectLanAddress([vpn, wlan], ios: false), wlan);
    expect(selectLanAddress([ethernet], ios: false), ethernet);
  });
}
