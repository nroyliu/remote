import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models.dart';

class StorageService {
  static const _kRelayUrl = 'rd_relay_url';
  static const _kRelayKey = 'rd_relay_key';
  static const _kToken = 'rd_account_token';
  static const _kUsername = 'rd_account_username';
  static const _kSavedPwds = 'rd_saved_pwds';
  static const _kRecent = 'rd_recent_v1';
  final List<DeviceDestination> recent = [];

  String relayUrl = '';
  String relayKey = '';
  String token = '';
  String username = '';
  Map<String, String> savedPasswords = {};

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    relayUrl = prefs.getString(_kRelayUrl) ?? '';
    relayKey = prefs.getString(_kRelayKey) ?? '';
    token = prefs.getString(_kToken) ?? '';
    username = prefs.getString(_kUsername) ?? '';
    recent.clear();
    for (final item in prefs.getStringList(_kRecent) ?? const <String>[]) {
      try {
        recent.add(DeviceDestination.fromJson(jsonDecode(item)));
      } catch (_) {
        continue;
      }
    }
    final rawPwds = prefs.getString(_kSavedPwds);
    if (rawPwds != null && rawPwds.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawPwds);
        if (decoded is Map) {
          savedPasswords = decoded.map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          );
        }
      } catch (_) {}
    }
  }

  Future<void> remember(DeviceDestination target, String remoteName) async {
    recent.removeWhere(
      (item) =>
          item.relay == target.relay &&
          (item.address == target.address ||
              (target.deviceId != null && target.deviceId == item.deviceId)),
    );
    recent.insert(
      0,
      DeviceDestination(
        address: target.address,
        name: remoteName.isEmpty ? target.name : remoteName,
        os: target.os,
        relay: target.relay,
        deviceId: target.deviceId,
        lastUsed: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (recent.length > 30) recent.length = 30;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kRecent, recent.map(jsonEncode).toList());
  }

  Future<void> saveRelay({required String url, required String key}) async {
    relayUrl = url.trim();
    relayKey = key.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kRelayUrl, relayUrl);
    await prefs.setString(_kRelayKey, relayKey);
  }

  Future<void> saveAccount({
    required String token,
    required String username,
  }) async {
    this.token = token.trim();
    this.username = username.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kToken, this.token);
    await prefs.setString(_kUsername, this.username);
  }

  Future<void> savePassword(String key, String password) async {
    if (key.trim().isEmpty || password.isEmpty) return;
    savedPasswords[key.trim()] = password;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSavedPwds, jsonEncode(savedPasswords));
  }
}
