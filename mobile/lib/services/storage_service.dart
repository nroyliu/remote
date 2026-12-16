import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class StorageService {
  static const _kRelayUrl = 'rd_relay_url';
  static const _kRelayKey = 'rd_relay_key';
  static const _kToken = 'rd_account_token';
  static const _kUsername = 'rd_account_username';
  static const _kSavedPwds = 'rd_saved_pwds';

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
    final rawPwds = prefs.getString(_kSavedPwds);
    if (rawPwds != null && rawPwds.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawPwds);
        if (decoded is Map) {
          savedPasswords = decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
        }
      } catch (_) {}
    }
  }

  Future<void> saveRelay({required String url, required String key}) async {
    relayUrl = url.trim();
    relayKey = key.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kRelayUrl, relayUrl);
    await prefs.setString(_kRelayKey, relayKey);
  }

  Future<void> saveAccount({required String token, required String username}) async {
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
