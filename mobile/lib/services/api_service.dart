import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models.dart';

class ApiResult<T> {
  final bool ok;
  final T? data;
  final String? message;
  final int statusCode;

  ApiResult({
    required this.ok,
    this.data,
    this.message,
    this.statusCode = 200,
  });
}

class ApiService {
  static const _timeout = Duration(seconds: 12);

  static Future<ApiResult<String>> checkHealth(String relayUrl, String serverKey) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final qs = <String, String>{'check': '1'};
      if (serverKey.trim().isNotEmpty) qs['server_key'] = serverKey.trim();
      final uri = Uri.parse('$base/health').replace(queryParameters: qs);
      final res = await http.get(uri).timeout(_timeout);
      if (res.statusCode == 401) {
        return ApiResult(ok: false, statusCode: 401, message: '服务端密钥错误，请核对后重试');
      }
      if (res.statusCode != 200) {
        return ApiResult(ok: false, statusCode: res.statusCode, message: '服务端返回异常 (${res.statusCode})');
      }
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final hosts = body['online_hosts'] ?? 0;
      final reqKey = body['requires_key'] == true;
      return ApiResult(
        ok: true,
        data: '连通正常 · ${reqKey ? "密钥验证通过" : "未开启密钥"} · 在线主机 $hosts 台',
      );
    } catch (e) {
      return ApiResult(ok: false, statusCode: 0, message: '连接失败，请检查地址与网络');
    }
  }

  static Future<ApiResult<String>> sendEmailCode({
    required String relayUrl,
    required String serverKey,
    required String email,
  }) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final res = await http
          .post(
            Uri.parse('$base/api/auth/send-code'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'email': email.trim(),
              if (serverKey.trim().isNotEmpty) 'server_key': serverKey.trim(),
            }),
          )
          .timeout(const Duration(seconds: 20));
      final body = _tryJson(res.body);
      if (res.statusCode == 200 && body['ok'] == true) {
        return ApiResult(ok: true, message: body['message']?.toString() ?? '验证码已发送');
      }
      return ApiResult(
        ok: false,
        statusCode: res.statusCode,
        message: body['message']?.toString() ?? '发送验证码失败 (${res.statusCode})',
      );
    } catch (_) {
      return ApiResult(ok: false, statusCode: 0, message: '无法连接服务端，请检查网络');
    }
  }

  static Future<ApiResult<(String, String)>> login({
    required String relayUrl,
    required String serverKey,
    required String username,
    required String password,
  }) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final res = await http
          .post(
            Uri.parse('$base/api/auth/login'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'username': username.trim(),
              'password': password,
              if (serverKey.trim().isNotEmpty) 'server_key': serverKey.trim(),
            }),
          )
          .timeout(_timeout);
      final body = _tryJson(res.body);
      if (res.statusCode == 200 && body['ok'] == true && body['token'] != null) {
        final user = (body['user'] as Map?) ?? {};
        return ApiResult(
          ok: true,
          data: (body['token'].toString(), (user['username'] ?? username.trim()).toString()),
        );
      }
      return ApiResult(
        ok: false,
        statusCode: res.statusCode,
        message: body['message']?.toString() ?? '登录失败 (${res.statusCode})',
      );
    } catch (_) {
      return ApiResult(ok: false, statusCode: 0, message: '无法连接服务端，请检查网络');
    }
  }

  static Future<ApiResult<(String, String)>> register({
    required String relayUrl,
    required String serverKey,
    required String username,
    required String email,
    required String code,
    required String password,
  }) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final res = await http
          .post(
            Uri.parse('$base/api/auth/register'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'username': username.trim(),
              'email': email.trim(),
              'code': code.trim(),
              'password': password,
              if (serverKey.trim().isNotEmpty) 'server_key': serverKey.trim(),
            }),
          )
          .timeout(_timeout);
      final body = _tryJson(res.body);
      if (res.statusCode == 200 && body['ok'] == true && body['token'] != null) {
        final user = (body['user'] as Map?) ?? {};
        return ApiResult(
          ok: true,
          data: (body['token'].toString(), (user['username'] ?? username.trim()).toString()),
        );
      }
      return ApiResult(
        ok: false,
        statusCode: res.statusCode,
        message: body['message']?.toString() ?? '注册失败 (${res.statusCode})',
      );
    } catch (_) {
      return ApiResult(ok: false, statusCode: 0, message: '无法连接服务端，请检查网络');
    }
  }

  static Future<ApiResult<List<AccountDevice>>> fetchMyDevices({
    required String relayUrl,
    required String token,
  }) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final res = await http
          .get(
            Uri.parse('$base/api/devices'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(_timeout);
      if (res.statusCode == 401) {
        return ApiResult(ok: false, statusCode: 401, message: '登录已过期，请重新登录');
      }
      final body = _tryJson(res.body);
      if (res.statusCode == 200 && body['ok'] == true) {
        final list = (body['devices'] as List? ?? [])
            .whereType<Map<String, dynamic>>()
            .map(AccountDevice.fromJson)
            .toList();
        return ApiResult(ok: true, data: list);
      }
      return ApiResult(ok: false, statusCode: res.statusCode, message: '获取设备列表失败');
    } catch (_) {
      return ApiResult(ok: false, statusCode: 0, message: '网络异常');
    }
  }

  static Future<ApiResult<String>> createTrustedTicket({
    required String relayUrl,
    required String token,
    required String deviceId,
  }) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final res = await http
          .post(
            Uri.parse('$base/api/devices/${Uri.encodeComponent(deviceId)}/ticket'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(_timeout);
      final body = _tryJson(res.body);
      if (res.statusCode == 200 && body['ok'] == true && body['ticket'] != null) {
        return ApiResult(ok: true, data: body['ticket'].toString());
      }
      return ApiResult(
        ok: false,
        statusCode: res.statusCode,
        message: body['message']?.toString() ?? '获取免密授权票据失败',
      );
    } catch (_) {
      return ApiResult(ok: false, statusCode: 0, message: '请求免密授权失败');
    }
  }

  static Future<bool> setDeviceAlias({
    required String relayUrl,
    required String token,
    required String deviceId,
    required String? alias,
  }) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final res = await http
          .post(
            Uri.parse('$base/api/devices/${Uri.encodeComponent(deviceId)}/alias'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({'alias': alias}),
          )
          .timeout(_timeout);
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> unbindDevice({
    required String relayUrl,
    required String token,
    required String deviceId,
  }) async {
    try {
      final base = normalizeHttpBase(relayUrl);
      final res = await http
          .delete(
            Uri.parse('$base/api/devices/${Uri.encodeComponent(deviceId)}'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(_timeout);
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Map<String, dynamic> _tryJson(String raw) {
    try {
      final d = jsonDecode(raw);
      if (d is Map<String, dynamic>) return d;
    } catch (_) {}
    return {};
  }
}
