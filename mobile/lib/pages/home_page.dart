import 'dart:async';
import 'package:flutter/material.dart';
import '../models.dart';
import '../services/api_service.dart';
import '../services/lan_discovery.dart';
import '../services/storage_service.dart';
import 'session_page.dart';

class HomePage extends StatefulWidget {
  final StorageService storage;
  const HomePage({super.key, required this.storage});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  static const _kBlue = Color(0xFF002BFF);
  static const _kBg = Color(0xFFF3F6FC);
  static const _kFieldBg = Color(0xFFF1F4FA);
  static const _kInk = Color(0xFF0B132B);
  static const _kDim = Color(0xFF5A6887);
  static const _kMuted = Color(0xFF8C98B3);

  int _tab = 0; // 0: 公网, 1: 局域网, 2: 设置
  final _lanDiscovery = LanDiscoveryService();
  StreamSubscription<List<LanPeer>>? _lanSub;
  List<LanPeer> _lanPeers = [];
  List<AccountDevice> _myDevices = [];
  bool _loadingDevices = false;

  final _relayIdCtrl = TextEditingController();
  final _relayPwdCtrl = TextEditingController();
  final _lanIpCtrl = TextEditingController();
  final _lanPwdCtrl = TextEditingController();

  late final TextEditingController _serverUrlCtrl;
  late final TextEditingController _serverKeyCtrl;
  String _healthMsg = '';
  bool _healthOk = false;
  bool _testingHealth = false;

  @override
  void initState() {
    super.initState();
    _serverUrlCtrl = TextEditingController(text: widget.storage.relayUrl);
    _serverKeyCtrl = TextEditingController(text: widget.storage.relayKey);

    _lanSub = _lanDiscovery.peersStream.listen((peers) {
      if (mounted) setState(() => _lanPeers = peers);
    });
    WidgetsBinding.instance.addObserver(this);

    if (widget.storage.relayUrl.isNotEmpty && widget.storage.token.isNotEmpty) {
      _refreshMyDevices();
    }
  }

  bool _inSession = false;

  void _updateDiscovery() {
    _lanDiscovery.setVisible(_tab == 1 && !_inSession &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _updateDiscovery();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lanSub?.cancel();
    _lanDiscovery.dispose();
    _relayIdCtrl.dispose();
    _relayPwdCtrl.dispose();
    _lanIpCtrl.dispose();
    _lanPwdCtrl.dispose();
    _serverUrlCtrl.dispose();
    _serverKeyCtrl.dispose();
    super.dispose();
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg, style: const TextStyle(fontWeight: FontWeight.w500)),
        behavior: SnackBarBehavior.floating,
        backgroundColor: _kInk,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _refreshMyDevices() async {
    if (widget.storage.relayUrl.isEmpty || widget.storage.token.isEmpty) {
      setState(() => _myDevices = []);
      return;
    }
    setState(() => _loadingDevices = true);
    final res = await ApiService.fetchMyDevices(
      relayUrl: widget.storage.relayUrl,
      token: widget.storage.token,
    );
    if (!mounted) return;
    setState(() => _loadingDevices = false);
    if (res.statusCode == 401) {
      await widget.storage.saveAccount(token: '', username: '');
      setState(() => _myDevices = []);
      _toast('登录已过期，请重新登录');
      return;
    }
    if (res.ok && res.data != null) {
      setState(() => _myDevices = res.data!);
    }
  }

  Future<void> _openSession(SessionTarget target) async {
    _inSession = true;
    _updateDiscovery();
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => SessionPage(target: target)),
    );
    _inSession = false;
    if (mounted) _updateDiscovery();
  }

  Future<void> _connectTrustedDevice(AccountDevice dev) async {
    if (!dev.online) {
      _toast('该设备当前离线');
      return;
    }
    final res = await ApiService.createTrustedTicket(
      relayUrl: widget.storage.relayUrl,
      token: widget.storage.token,
      deviceId: dev.deviceId,
    );
    if (!mounted) return;
    if (!res.ok || res.data == null) {
      _toast(res.message ?? '获取免密授权票据失败');
      return;
    }
    final wsBase = normalizeWsBase(widget.storage.relayUrl);
    final qs = <String, String>{
      'target': dev.deviceId,
      'ticket': res.data!,
      if (widget.storage.relayKey.isNotEmpty) 'server_key': widget.storage.relayKey,
    };
    final wsUrl = Uri.parse('$wsBase/ws/viewer').replace(queryParameters: qs).toString();
    _openSession(SessionTarget(
      mode: 'relay',
      label: dev.displayName,
      wsUrl: wsUrl,
      authMode: SessionAuthMode.trusted,
    ));
  }

  void _connectRelayById() {
    final cleanId = _relayIdCtrl.text.replaceAll(RegExp(r'\s+'), '');
    if (cleanId.isEmpty) return;
    if (widget.storage.relayUrl.isEmpty) {
      _toast('请先在「设置」中配置公网服务端');
      setState(() => _tab = 2);
      return;
    }
    final pwd = _relayPwdCtrl.text.trim();
    if (pwd.isNotEmpty) {
      widget.storage.savePassword(cleanId, pwd);
    }
    final wsBase = normalizeWsBase(widget.storage.relayUrl);
    final qs = <String, String>{
      'target': cleanId,
      if (widget.storage.relayKey.isNotEmpty) 'server_key': widget.storage.relayKey,
    };
    final wsUrl = Uri.parse('$wsBase/ws/viewer').replace(queryParameters: qs).toString();
    _openSession(SessionTarget(
      mode: 'relay',
      label: formatDeviceId(cleanId),
      wsUrl: wsUrl,
      authMode: pwd.isEmpty ? SessionAuthMode.request : SessionAuthMode.password,
      password: pwd,
    ));
  }

  void _connectLanDirect(String rawAddr, String pwd, {String? label, String? deviceId}) {
    final (host, port) = parseHostAndPort(rawAddr);
    if (host.isEmpty) return;
    if (pwd.isNotEmpty) {
      widget.storage.savePassword(deviceId ?? host, pwd);
    }
    _openSession(SessionTarget(
      mode: 'lan',
      label: label ?? rawAddr,
      wsUrl: 'ws://$host:$port/ws/direct',
      authMode: pwd.isEmpty ? SessionAuthMode.request : SessionAuthMode.password,
      password: pwd,
    ));
  }

  InputDecoration _softInput(String hint, {IconData? icon, Widget? suffix}) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(color: _kMuted, fontSize: 13.5),
      prefixIcon: icon != null ? Icon(icon, size: 19, color: _kBlue) : null,
      suffixIcon: suffix,
      filled: true,
      fillColor: _kFieldBg,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(13),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(13),
        borderSide: const BorderSide(color: _kBlue, width: 1.5),
      ),
    );
  }

  Future<void> _showAccountSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFFDDE3F0),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  Container(
                    width: 46,
                    height: 46,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _kBlue,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Text(
                      widget.storage.username.isNotEmpty
                          ? widget.storage.username.substring(0, 1).toUpperCase()
                          : 'R',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.storage.username,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: _kInk,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '已绑定 ${_myDevices.length} 台设备',
                          style: const TextStyle(fontSize: 12.5, color: _kDim),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                height: 46,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFDC2626),
                    side: const BorderSide(color: Color(0x33DC2626)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
                  ),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await widget.storage.saveAccount(token: '', username: '');
                    setState(() => _myDevices = []);
                    _toast('已退出登录');
                  },
                  icon: const Icon(Icons.logout, size: 18),
                  label: const Text('退出当前账号'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showLanConnectSheet(LanPeer peer) async {
    final cached = widget.storage.savedPasswords[peer.deviceId] ??
        widget.storage.savedPasswords[peer.ip] ??
        '';
    final pwdCtrl = TextEditingController(text: cached);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: EdgeInsets.fromLTRB(20, 14, 20, MediaQuery.of(ctx).viewInsets.bottom + 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFFDDE3F0),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '连接到 ${peer.deviceName}',
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: _kInk),
            ),
            const SizedBox(height: 4),
            Text(
              '局域网直连 · ${peer.addressLabel}',
              style: const TextStyle(fontSize: 12.5, color: _kDim),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: pwdCtrl,
              obscureText: true,
              decoration: _softInput('输入访问密码，或直接点击「申请控制」', icon: Icons.lock_outline),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 46,
                    child: OutlinedButton(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _connectLanDirect(
                          peer.addressLabel,
                          '',
                          label: peer.deviceName,
                          deviceId: peer.deviceId,
                        );
                      },
                      child: const Text('申请控制'),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: SizedBox(
                    height: 46,
                    child: FilledButton(
                      onPressed: () {
                        final p = pwdCtrl.text.trim();
                        Navigator.pop(ctx);
                        _connectLanDirect(
                          peer.addressLabel,
                          p,
                          label: peer.deviceName,
                          deviceId: peer.deviceId,
                        );
                      },
                      child: const Text('密码连接'),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showAuthSheet() async {
    if (widget.storage.relayUrl.isEmpty) {
      _toast('请先在「设置」中配置公网服务端地址');
      setState(() => _tab = 2);
      return;
    }
    bool isRegister = false;
    final userCtrl = TextEditingController();
    final emailCtrl = TextEditingController();
    final codeCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    bool busy = false;
    bool sending = false;
    int cooldown = 0;
    String err = '';
    String info = '';
    Timer? cdTimer;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          void startCooldown() {
            cooldown = 60;
            cdTimer?.cancel();
            cdTimer = Timer.periodic(const Duration(seconds: 1), (t) {
              if (!ctx.mounted) {
                t.cancel();
                return;
              }
              setSheetState(() {
                cooldown--;
                if (cooldown <= 0) t.cancel();
              });
            });
          }

          return Padding(
            padding: EdgeInsets.fromLTRB(20, 14, 20, MediaQuery.of(ctx).viewInsets.bottom + 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: const Color(0xFFDDE3F0),
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: _kFieldBg,
                    borderRadius: BorderRadius.circular(13),
                  ),
                  child: Row(
                    children: [
                      _segTab('登录账号', !isRegister, () {
                        setSheetState(() {
                          isRegister = false;
                          err = '';
                          info = '';
                        });
                      }),
                      _segTab('邮箱注册', isRegister, () {
                        setSheetState(() {
                          isRegister = true;
                          err = '';
                          info = '';
                        });
                      }),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: userCtrl,
                  decoration: _softInput(
                    isRegister ? '用户名（3-32 字符）' : '用户名或邮箱',
                    icon: Icons.person_outline,
                  ),
                ),
                if (isRegister) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: emailCtrl,
                    keyboardType: TextInputType.emailAddress,
                    decoration: _softInput('注册邮箱地址', icon: Icons.mail_outline),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: codeCtrl,
                          keyboardType: TextInputType.number,
                          maxLength: 6,
                          decoration: _softInput('6 位验证码', icon: Icons.pin_outlined).copyWith(
                            counterText: '',
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        height: 48,
                        child: OutlinedButton(
                          onPressed: (sending || cooldown > 0)
                              ? null
                              : () async {
                                  setSheetState(() {
                                    sending = true;
                                    err = '';
                                    info = '';
                                  });
                                  final r = await ApiService.sendEmailCode(
                                    relayUrl: widget.storage.relayUrl,
                                    serverKey: widget.storage.relayKey,
                                    email: emailCtrl.text,
                                  );
                                  if (!ctx.mounted) return;
                                  setSheetState(() {
                                    sending = false;
                                    if (r.ok) {
                                      info = r.message ?? '验证码已发送';
                                      startCooldown();
                                    } else {
                                      err = r.message ?? '发送失败';
                                    }
                                  });
                                },
                          child: Text(
                            sending
                                ? '发送中'
                                : cooldown > 0
                                    ? '${cooldown}s'
                                    : '获取验证码',
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                TextField(
                  controller: passCtrl,
                  obscureText: true,
                  decoration: _softInput('密码（至少 6 位）', icon: Icons.lock_outline),
                ),
                if (info.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(info, style: const TextStyle(color: Color(0xFF15803D), fontSize: 12.5)),
                ],
                if (err.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(err, style: const TextStyle(color: Color(0xFFB91C1C), fontSize: 12.5)),
                ],
                const SizedBox(height: 18),
                SizedBox(
                  height: 48,
                  child: FilledButton(
                    onPressed: busy
                        ? null
                        : () async {
                            setSheetState(() {
                              busy = true;
                              err = '';
                            });
                            final res = isRegister
                                ? await ApiService.register(
                                    relayUrl: widget.storage.relayUrl,
                                    serverKey: widget.storage.relayKey,
                                    username: userCtrl.text,
                                    email: emailCtrl.text,
                                    code: codeCtrl.text,
                                    password: passCtrl.text,
                                  )
                                : await ApiService.login(
                                    relayUrl: widget.storage.relayUrl,
                                    serverKey: widget.storage.relayKey,
                                    username: userCtrl.text,
                                    password: passCtrl.text,
                                  );
                            if (!ctx.mounted) return;
                            if (res.ok && res.data != null) {
                              final (tok, uname) = res.data!;
                              await widget.storage.saveAccount(token: tok, username: uname);
                              if (ctx.mounted) Navigator.pop(ctx);
                              setState(() {});
                              _toast('已登录：$uname');
                              await _refreshMyDevices();
                            } else {
                              setSheetState(() {
                                busy = false;
                                err = res.message ?? '操作失败';
                              });
                            }
                          },
                    child: Text(
                      busy ? '处理中...' : (isRegister ? '注册并登录' : '登录'),
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    cdTimer?.cancel();
  }

  Widget _segTab(String label, bool active, VoidCallback onTap) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? _kBlue : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : _kDim,
              fontWeight: FontWeight.w600,
              fontSize: 13.5,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showDeviceMenu(AccountDevice dev) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFFDDE3F0),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.play_circle_fill, color: _kBlue),
                title: Text(dev.online ? '免密直接连接' : '设备当前离线'),
                enabled: dev.online,
                onTap: () {
                  Navigator.pop(ctx);
                  _connectTrustedDevice(dev);
                },
              ),
              ListTile(
                leading: const Icon(Icons.edit_outlined, color: _kInk),
                title: const Text('修改设备备注'),
                onTap: () {
                  Navigator.pop(ctx);
                  _showRenameDialog(dev);
                },
              ),
              ListTile(
                leading: const Icon(Icons.link_off, color: Color(0xFFDC2626)),
                title: const Text('解绑此设备', style: TextStyle(color: Color(0xFFDC2626))),
                onTap: () async {
                  Navigator.pop(ctx);
                  final ok = await ApiService.unbindDevice(
                    relayUrl: widget.storage.relayUrl,
                    token: widget.storage.token,
                    deviceId: dev.deviceId,
                  );
                  _toast(ok ? '已解绑设备' : '解绑失败');
                  if (ok) _refreshMyDevices();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showRenameDialog(AccountDevice dev) async {
    final ctrl = TextEditingController(text: dev.displayName);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Text('修改设备备注', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        content: TextField(
          controller: ctrl,
          decoration: _softInput('输入新备注（留空恢复主机名）'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final ok = await ApiService.setDeviceAlias(
                relayUrl: widget.storage.relayUrl,
                token: widget.storage.token,
                deviceId: dev.deviceId,
                alias: ctrl.text.trim().isEmpty ? null : ctrl.text.trim(),
              );
              _toast(ok ? '已更新备注' : '更新失败');
              if (ok) _refreshMyDevices();
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _kBg,
      body: SafeArea(
        child: Column(
          children: [
            // Sleek Native App Header
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 8),
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _kBlue,
                      borderRadius: BorderRadius.circular(10),
                      boxShadow: const [
                        BoxShadow(color: Color(0x38002BFF), blurRadius: 10, offset: Offset(0, 4)),
                      ],
                    ),
                    child: const Text(
                      'RD',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                  const SizedBox(width: 11),
                  const Text(
                    'RemoteDesk',
                    style: TextStyle(
                      color: _kInk,
                      fontWeight: FontWeight.w800,
                      fontSize: 19,
                      letterSpacing: -0.3,
                    ),
                  ),
                  const Spacer(),
                  if (widget.storage.username.isNotEmpty)
                    GestureDetector(
                      onTap: _showAccountSheet,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(5, 4, 12, 4),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: const Color(0x1F002BFF)),
                          boxShadow: const [
                            BoxShadow(color: Color(0x0A0B132B), blurRadius: 8, offset: Offset(0, 2)),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 24,
                              height: 24,
                              alignment: Alignment.center,
                              decoration: const BoxDecoration(
                                color: _kBlue,
                                shape: BoxShape.circle,
                              ),
                              child: Text(
                                widget.storage.username.substring(0, 1).toUpperCase(),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const SizedBox(width: 7),
                            Text(
                              widget.storage.username,
                              style: const TextStyle(
                                color: _kInk,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                  else
                    GestureDetector(
                      onTap: _showAuthSheet,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                        decoration: BoxDecoration(
                          color: _kBlue,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: const Text(
                          '登录',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),

            // Page Body
            Expanded(
              child: IndexedStack(
                index: _tab,
                children: [
                  _buildRelayTab(),
                  _buildLanTab(),
                  _buildSettingsTab(),
                ],
              ),
            ),
          ],
        ),
      ),

      // Sleek Clean Bottom Navigation Bar
      bottomNavigationBar: Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          border: Border(top: BorderSide(color: Color(0x14002BFF))),
        ),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: 60,
            child: Row(
              children: [
                _navItem(0, Icons.public_rounded, '公网'),
                _navItem(1, Icons.radar_rounded, '局域网'),
                _navItem(2, Icons.tune_rounded, '设置'),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _navItem(int idx, IconData icon, String label) {
    final active = _tab == idx;
    return Expanded(
      child: InkWell(
        onTap: () {
          setState(() => _tab = idx);
          _updateDiscovery();
        },
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 22, color: active ? _kBlue : _kMuted),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                color: active ? _kBlue : _kMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRelayTab() {
    if (widget.storage.relayUrl.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: _card(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: const Color(0x14002BFF),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: const Icon(Icons.public_rounded, size: 30, color: _kBlue),
                ),
                const SizedBox(height: 16),
                const Text(
                  '尚未配置公网服务端',
                  style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700, color: _kInk),
                ),
                const SizedBox(height: 6),
                const Text(
                  '填写你的自建服务端地址后，登录账号即可免密直连所有电脑',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _kDim, fontSize: 13, height: 1.5),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  height: 46,
                  child: FilledButton(
                    onPressed: () => setState(() => _tab = 2),
                    child: const Text('去配置服务端'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return RefreshIndicator(
      color: _kBlue,
      onRefresh: _refreshMyDevices,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
        children: [
          // Quick ID connect card
          _card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _relayIdCtrl,
                  keyboardType: TextInputType.number,
                  onChanged: (v) {
                    final clean = v.replaceAll(RegExp(r'\s+'), '');
                    final cached = widget.storage.savedPasswords[clean];
                    if (cached != null) _relayPwdCtrl.text = cached;
                  },
                  decoration: _softInput('输入 9 位设备 ID 临时协助', icon: Icons.tag_rounded),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _relayPwdCtrl,
                        obscureText: true,
                        decoration: _softInput('密码（留空申请控制）', icon: Icons.lock_outline),
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      height: 46,
                      child: FilledButton(
                        onPressed: _connectRelayById,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
                        ),
                        child: const Text('连接', style: TextStyle(fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),

          // My Devices section header
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Row(
              children: [
                const Text(
                  '我的设备',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: _kInk),
                ),
                const SizedBox(width: 8),
                if (widget.storage.username.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0x16002BFF),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      '${_myDevices.length}',
                      style: const TextStyle(
                        color: _kBlue,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                const Spacer(),
                if (widget.storage.username.isNotEmpty)
                  InkWell(
                    onTap: _loadingDevices ? null : _refreshMyDevices,
                    borderRadius: BorderRadius.circular(99),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      child: Row(
                        children: [
                          Icon(
                            Icons.refresh_rounded,
                            size: 16,
                            color: _loadingDevices ? _kMuted : _kBlue,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '刷新',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: _loadingDevices ? _kMuted : _kBlue,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          if (widget.storage.username.isEmpty)
            _card(
              padding: const EdgeInsets.all(22),
              child: Column(
                children: [
                  const Text(
                    '登录账号，免密直连你的电脑',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: _kInk),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    '所有登录同一账号的电脑会自动同步到这里，点击在线设备直接进入画面',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _kDim, fontSize: 12.5, height: 1.5),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    height: 44,
                    child: FilledButton(
                      onPressed: _showAuthSheet,
                      child: const Text('登录 / 邮箱注册'),
                    ),
                  ),
                ],
              ),
            )
          else if (_myDevices.isEmpty)
            _card(
              padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
              child: const Text(
                '暂无已绑定设备，请在电脑端登录同一账号',
                textAlign: TextAlign.center,
                style: TextStyle(color: _kDim, fontSize: 13.5),
              ),
            )
          else
            ..._myDevices.map(_buildAccountDeviceCard),
        ],
      ),
    );
  }

  Widget _buildAccountDeviceCard(AccountDevice dev) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Opacity(
        opacity: dev.online ? 1.0 : 0.56,
        child: Material(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () => _connectTrustedDevice(dev),
            onLongPress: () => _showDeviceMenu(dev),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: dev.online ? const Color(0x1F002BFF) : const Color(0x140B132B),
                ),
                boxShadow: const [
                  BoxShadow(color: Color(0x070B132B), blurRadius: 10, offset: Offset(0, 3)),
                ],
              ),
              child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: dev.online ? const Color(0x12002BFF) : _kFieldBg,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      dev.isMac ? Icons.laptop_mac_rounded : Icons.desktop_windows_rounded,
                      color: dev.online ? _kBlue : _kMuted,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                dev.displayName,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: _kInk,
                                ),
                              ),
                            ),
                            const SizedBox(width: 7),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: dev.online
                                    ? const Color(0x1A16A34A)
                                    : const Color(0x1464748B),
                                borderRadius: BorderRadius.circular(99),
                              ),
                              child: Text(
                                dev.online ? '在线' : '离线',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: dev.online ? const Color(0xFF15803D) : _kMuted,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${formatDeviceId(dev.deviceId)}  ·  ${dev.online ? "一键免密直连" : "等待上线"}',
                          style: const TextStyle(
                            fontSize: 12,
                            color: _kDim,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.more_horiz_rounded, color: _kMuted),
                    onPressed: () => _showDeviceMenu(dev),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLanTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      children: [
        _card(
          child: Column(
            children: [
              TextField(
                controller: _lanIpCtrl,
                decoration: _softInput('输入目标局域网 IP（如 192.168.1.20）', icon: Icons.lan_outlined),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _lanPwdCtrl,
                      obscureText: true,
                      decoration: _softInput('密码（留空申请控制）', icon: Icons.lock_outline),
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    height: 46,
                    child: FilledButton(
                      onPressed: () => _connectLanDirect(_lanIpCtrl.text, _lanPwdCtrl.text.trim()),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
                      ),
                      child: const Text('直连', style: TextStyle(fontWeight: FontWeight.w600)),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Row(
            children: [
              const Text(
                '局域网设备',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: _kInk),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0x16002BFF),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  '${_lanPeers.length}',
                  style: const TextStyle(color: _kBlue, fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
              const Spacer(),
              InkWell(
                onTap: () {
                  _lanDiscovery.probeNow();
                  _toast('已发送局域网扫描探测');
                },
                borderRadius: BorderRadius.circular(99),
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Row(
                    children: [
                      Icon(Icons.radar_rounded, size: 16, color: _kBlue),
                      SizedBox(width: 4),
                      Text(
                        '扫描',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _kBlue),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        if (_lanPeers.isEmpty)
          _card(
            padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
            child: const Text(
              '正在查找局域网设备…\n请确认电脑已连接同一网络并打开 RemoteDesk',
              textAlign: TextAlign.center,
              style: TextStyle(color: _kDim, fontSize: 13, height: 1.5),
            ),
          )
        else
          ..._lanPeers.map((peer) => Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Material(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () => _showLanConnectSheet(peer),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0x1C002BFF)),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: const Color(0x12002BFF),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              peer.isMac
                                  ? Icons.laptop_mac_rounded
                                  : Icons.desktop_windows_rounded,
                              color: _kBlue,
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 13),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  peer.deviceName,
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                    color: _kInk,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  peer.addressLabel,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: _kDim,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Icon(Icons.chevron_right_rounded, color: _kBlue),
                        ],
                      ),
                    ),
                  ),
                ),
              )),
      ],
    );
  }

  Widget _buildSettingsTab() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      children: [
        _card(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '公网中继服务端',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: _kInk),
              ),
              const SizedBox(height: 4),
              const Text(
                '连接到你的自建公网中继与账号服务端',
                style: TextStyle(fontSize: 12.5, color: _kDim),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _serverUrlCtrl,
                decoration: _softInput('http://服务器IP:9000 或 https://域名', icon: Icons.dns_outlined),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _serverKeyCtrl,
                obscureText: true,
                decoration: _softInput('服务端密钥 (server_key)', icon: Icons.vpn_key_outlined),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  SizedBox(
                    height: 46,
                    child: OutlinedButton(
                      onPressed: _testingHealth
                          ? null
                          : () async {
                              setState(() {
                                _testingHealth = true;
                                _healthMsg = '正在检测服务端与密钥...';
                                _healthOk = false;
                              });
                              final r = await ApiService.checkHealth(
                                _serverUrlCtrl.text,
                                _serverKeyCtrl.text,
                              );
                              if (!mounted) return;
                              setState(() {
                                _testingHealth = false;
                                _healthOk = r.ok;
                                _healthMsg =
                                    r.ok ? (r.data ?? '连通正常') : (r.message ?? '连接失败');
                              });
                            },
                      child: Text(_testingHealth ? '检测中...' : '测试连通'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SizedBox(
                      height: 46,
                      child: FilledButton(
                        onPressed: () async {
                          await widget.storage.saveRelay(
                            url: _serverUrlCtrl.text,
                            key: _serverKeyCtrl.text,
                          );
                          setState(() {});
                          _toast('已保存服务端配置');
                          if (widget.storage.token.isNotEmpty) {
                            _refreshMyDevices();
                          }
                        },
                        child: const Text('保存配置', style: TextStyle(fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ),
                ],
              ),
              if (_healthMsg.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: _healthOk ? const Color(0x1416A34A) : const Color(0x12DC2626),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _healthMsg,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: _healthOk ? const Color(0xFF15803D) : const Color(0xFFB91C1C),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _card({required Widget child, EdgeInsetsGeometry padding = const EdgeInsets.all(14)}) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0x14002BFF)),
        boxShadow: const [
          BoxShadow(color: Color(0x080B132B), blurRadius: 14, offset: Offset(0, 4)),
        ],
      ),
      child: child,
    );
  }
}
