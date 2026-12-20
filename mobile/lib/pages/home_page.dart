import 'dart:async';
import 'package:flutter/material.dart';
import '../models.dart';
import '../services/api_service.dart';
import '../services/lan_discovery.dart';
import '../services/storage_service.dart';
import 'home_devices.dart';
import 'session_page.dart';

class HomePage extends StatefulWidget {
  final StorageService storage;
  const HomePage({super.key, required this.storage});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  static const _kBlue = Color(0xFF2352F5);
  static const _kBg = Color(0xFFF3F6FC);
  static const _kFieldBg = Color(0xFFF1F4FA);
  static const _kInk = Color(0xFF0B132B);
  static const _kDim = Color(0xFF5A6887);
  static const _kMuted = Color(0xFF8C98B3);

  int _tab = 0;
  bool _grid = false;
  final _lanDiscovery = LanDiscoveryService();
  StreamSubscription<List<LanPeer>>? _lanSub;
  List<LanPeer> _lanPeers = [];
  List<AccountDevice> _myDevices = [];
  bool _loadingDevices = false;

  final _address = TextEditingController();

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
      if (const bool.fromEnvironment('LAN_DIAGNOSTICS')) {
        debugPrint('[LAN] home tab=$_tab peers=${peers.length}');
      }
      if (mounted) setState(() => _lanPeers = peers);
    });
    WidgetsBinding.instance.addObserver(this);
    _updateDiscovery();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateDiscovery();
    });

    if (widget.storage.relayUrl.isNotEmpty && widget.storage.token.isNotEmpty) {
      _refreshMyDevices();
    }
  }

  bool _inSession = false;

  void _updateDiscovery() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _lanDiscovery.setVisible(
      _tab <= 1 &&
          !_inSession &&
          lifecycle != AppLifecycleState.paused,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _updateDiscovery();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lanSub?.cancel();
    _lanDiscovery.dispose();
    _address.dispose();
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
    final token = widget.storage.token;
    final res = await ApiService.fetchMyDevices(
      relayUrl: widget.storage.relayUrl,
      token: token,
    );
    if (!mounted || widget.storage.token != token) return;
    setState(() => _loadingDevices = false);
    if (res.statusCode == 401) {
      await _signOut();
      _toast('登录已过期，请重新登录');
      return;
    }
    if (res.ok && res.data != null) {
      setState(() => _myDevices = res.data!);
    }
  }

  Future<void> _signOut() async {
    await widget.storage.saveAccount(token: '', username: '');
    if (!mounted) return;
    setState(() {
      _myDevices = [];
      _loadingDevices = false;
      if (_tab == 3) _tab = 0;
    });
    _updateDiscovery();
  }

  Future<void> _openSession(
    SessionTarget target,
    DeviceDestination destination,
  ) async {
    if (_inSession) return;
    _inSession = true;
    FocusScope.of(context).unfocus();
    _updateDiscovery();
    try {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SessionPage(
            target: target,
            onConnected: (name) {
              widget.storage.remember(destination, name);
              if (target.password.isNotEmpty) {
                widget.storage.savePassword(
                  destination.deviceId ?? destination.address,
                  target.password,
                );
              }
            },
          ),
        ),
      );
    } finally {
      _inSession = false;
      if (mounted) _selectTab(0);
    }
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
      if (widget.storage.relayKey.isNotEmpty)
        'server_key': widget.storage.relayKey,
    };
    final wsUrl = Uri.parse(
      '$wsBase/ws/viewer',
    ).replace(queryParameters: qs).toString();
    _openSession(
      SessionTarget(
        mode: 'relay',
        label: dev.displayName,
        wsUrl: wsUrl,
        authMode: SessionAuthMode.trusted,
      ),
      DeviceDestination.account(dev),
    );
  }

  void _selectTab(int tab) {
    FocusScope.of(context).unfocus();
    setState(() => _tab = tab);
    _updateDiscovery();
  }

  AccountDevice? _accountFor(DeviceDestination device) => device.relay
      ? _myDevices.where((item) => item.deviceId == device.address).firstOrNull
      : null;

  LanPeer? _peerFor(DeviceDestination device) => device.relay
      ? null
      : _lanPeers
            .where(
              (peer) => device.deviceId != null
                  ? device.deviceId == peer.deviceId
                  : device.address == peer.addressLabel,
            )
            .firstOrNull;

  Future<void> _connect([DeviceDestination? device]) async {
    final destination = device ?? DeviceDestination.parse(_address.text);
    if (destination == null) {
      _toast('请输入 9 位设备 ID 或局域网地址，例如 192.168.1.20');
      return;
    }
    if (destination.relay && widget.storage.relayUrl.isEmpty) {
      _toast('请先配置公网中继服务端');
      _selectTab(2);
      return;
    }
    final peer = _peerFor(destination);
    if (peer?.allowControl == false) {
      _toast('对方已暂停被控');
      return;
    }
    if (!destination.relay &&
        destination.deviceId != null &&
        peer == null &&
        _lanPeers.any((item) => item.addressLabel == destination.address)) {
      _toast('该地址已分配给其他设备，请从局域网列表重新选择');
      return;
    }
    final account = _accountFor(destination);
    final current = peer != null
        ? DeviceDestination.lan(peer)
        : account != null
        ? DeviceDestination.account(account)
        : destination;
    final knownDestination =
        current.relay || peer != null || current.deviceId == null;
    final saved = knownDestination
        ? widget.storage.savedPasswords[current.deviceId ?? current.address] ??
              ''
        : '';
    FocusScope.of(context).unfocus();
    final result = await showModalBottomSheet<(SessionAuthMode, String)>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      builder: (_) =>
          ConnectSheet(destination: current, saved: saved, account: account),
    );
    if (!mounted || result == null) return;
    if (peer != null &&
        _lanPeers.any(
          (item) =>
              item.addressLabel == current.address &&
              item.deviceId != current.deviceId,
        )) {
      _toast('设备地址已变更，请重新选择');
      return;
    }
    final (auth, password) = result;
    if (account != null && auth == SessionAuthMode.trusted) {
      await _connectTrustedDevice(account);
      return;
    }
    final (host, port) = parseHostAndPort(current.address);
    final base = normalizeWsBase(widget.storage.relayUrl);
    final url = current.relay
        ? Uri.parse('$base/ws/viewer')
              .replace(
                queryParameters: {
                  'target': current.address,
                  if (widget.storage.relayKey.isNotEmpty)
                    'server_key': widget.storage.relayKey,
                },
              )
              .toString()
        : 'ws://$host:$port/ws/direct';
    await _openSession(
      SessionTarget(
        mode: current.relay ? 'relay' : 'lan',
        label: current.name,
        wsUrl: url,
        authMode: auth,
        password: password,
      ),
      current,
    );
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
                          ? widget.storage.username
                                .substring(0, 1)
                                .toUpperCase()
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
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(13),
                    ),
                  ),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await _signOut();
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

  Future<void> _showAuthSheet() async {
    if (widget.storage.relayUrl.isEmpty) {
      _toast('请先在「设置」中配置公网服务端地址');
      _selectTab(2);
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
            padding: EdgeInsets.fromLTRB(
              20,
              14,
              20,
              MediaQuery.of(ctx).viewInsets.bottom + 24,
            ),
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
                          decoration: _softInput(
                            '6 位验证码',
                            icon: Icons.pin_outlined,
                          ).copyWith(counterText: ''),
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
                  decoration: _softInput(
                    '密码（至少 6 位）',
                    icon: Icons.lock_outline,
                  ),
                ),
                if (info.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    info,
                    style: const TextStyle(
                      color: Color(0xFF15803D),
                      fontSize: 12.5,
                    ),
                  ),
                ],
                if (err.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    err,
                    style: const TextStyle(
                      color: Color(0xFFB91C1C),
                      fontSize: 12.5,
                    ),
                  ),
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
                              await widget.storage.saveAccount(
                                token: tok,
                                username: uname,
                              );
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
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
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
                title: const Text(
                  '解绑此设备',
                  style: TextStyle(color: Color(0xFFDC2626)),
                ),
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
        title: const Text(
          '修改设备备注',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        content: TextField(
          controller: ctrl,
          decoration: _softInput('输入新备注（留空恢复主机名）'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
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
    final login = widget.storage.token.isNotEmpty;
    final devices = switch (_tab) {
      1 => _lanPeers.map(DeviceDestination.lan).toList(),
      3 => _myDevices.map(DeviceDestination.account).toList(),
      _ => widget.storage.recent,
    };
    final settings = _tab == 2;
    return PopScope(
      canPop: !settings,
      onPopInvokedWithResult: (popped, result) {
        if (!popped && settings) _selectTab(0);
      },
      child: Scaffold(
        backgroundColor: _kBg,
        body: DecoratedBox(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.white, _kBg, _kBg],
            ),
          ),
          child: SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 6, 14, 10),
                  child: Row(
                    children: [
                      if (settings)
                        IconButton(
                          onPressed: () => _selectTab(0),
                          icon: const Icon(Icons.arrow_back_ios_new_rounded),
                          tooltip: '返回',
                        )
                      else
                        Container(
                          width: 33,
                          height: 33,
                          decoration: BoxDecoration(
                            color: _kBlue,
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: const Icon(
                            Icons.swap_horiz_rounded,
                            color: Colors.white,
                            size: 27,
                          ),
                        ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          settings ? '设置' : 'RemoteDesk',
                          style: const TextStyle(
                            fontSize: 21,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -.6,
                            color: _kInk,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: login ? '账号信息' : '登录 / 注册',
                        onPressed: login ? _showAccountSheet : _showAuthSheet,
                        color: login ? _kBlue : _kDim,
                        icon: Icon(
                          login
                              ? Icons.account_circle
                              : Icons.person_outline_rounded,
                        ),
                      ),
                      if (!settings)
                        IconButton(
                          tooltip: '设置',
                          onPressed: () => _selectTab(2),
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.white,
                            side: const BorderSide(color: Color(0xffe8edf5)),
                          ),
                          icon: const Icon(
                            Icons.settings_outlined,
                            size: 21,
                            color: _kInk,
                          ),
                        ),
                    ],
                  ),
                ),
                Expanded(
                  child: settings
                      ? _buildSettingsTab()
                      : RefreshIndicator(
                          onRefresh: () async {
                            if (_tab != 3) await _lanDiscovery.probeNow();
                            if (mounted && login && _tab != 1) {
                              await _refreshMyDevices();
                            }
                          },
                          child: CustomScrollView(
                            key: PageStorageKey('devices-$_tab'),
                            physics: const AlwaysScrollableScrollPhysics(),
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            slivers: [
                              SliverToBoxAdapter(
                                child: QuickConnect(
                                  controller: _address,
                                  onConnect: () => _connect(),
                                  status: _lanPeers.isNotEmpty
                                      ? '已发现 ${_lanPeers.length} 台设备'
                                      : widget.storage.relayUrl.isNotEmpty
                                      ? '已配置公网服务'
                                      : '局域网发现中',
                                ),
                              ),
                              SliverToBoxAdapter(
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    18,
                                    10,
                                    10,
                                    7,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: SingleChildScrollView(
                                          scrollDirection: Axis.horizontal,
                                          child: Row(
                                            children: [
                                              _deviceTab(
                                                0,
                                                '最近连接',
                                                widget.storage.recent.length,
                                              ),
                                              _deviceTab(
                                                1,
                                                '局域网',
                                                _lanPeers.length,
                                              ),
                                              if (login)
                                                _deviceTab(
                                                  3,
                                                  '我的设备',
                                                  _myDevices.length,
                                                ),
                                            ],
                                          ),
                                        ),
                                      ),
                                      IconButton(
                                        onPressed: () =>
                                            setState(() => _grid = !_grid),
                                        tooltip: _grid ? '列表视图' : '网格视图',
                                        icon: Icon(
                                          _grid
                                              ? Icons.view_list_outlined
                                              : Icons.grid_view_rounded,
                                          size: 20,
                                          color: _kDim,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              if (devices.isEmpty)
                                SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.all(16),
                                    child: _card(
                                      child: Column(
                                        children: [
                                          const SizedBox(height: 12),
                                          Icon(
                                            _tab == 1
                                                ? Icons.wifi_find_rounded
                                                : Icons.devices_rounded,
                                            color: _kMuted,
                                            size: 33,
                                          ),
                                          const SizedBox(height: 10),
                                          if (_tab == 1)
                                            ValueListenableBuilder<String>(
                                              valueListenable:
                                                  _lanDiscovery.hint,
                                              builder: (context, hint, child) =>
                                                  Text(
                                                    hint,
                                                    textAlign: TextAlign.center,
                                                    style: const TextStyle(
                                                      color: _kDim,
                                                    ),
                                                  ),
                                            )
                                          else
                                            Text(
                                              switch (_tab) {
                                                3 =>
                                                  _loadingDevices
                                                      ? '正在刷新…'
                                                      : '暂无绑定设备',
                                                _ => '暂无最近连接',
                                              },
                                              style: const TextStyle(
                                                color: _kDim,
                                              ),
                                            ),
                                          TextButton(
                                            onPressed: () {
                                              if (_tab == 0) {
                                                _selectTab(1);
                                              } else if (_tab == 1) {
                                                _lanDiscovery.probeNow();
                                                _toast('正在扫描局域网');
                                              } else {
                                                _refreshMyDevices();
                                              }
                                            },
                                            child: Text(
                                              _tab == 0
                                                  ? '查看局域网设备'
                                                  : _tab == 1
                                                  ? '重新扫描'
                                                  : '刷新设备',
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              SliverPadding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  0,
                                  16,
                                  20,
                                ),
                                sliver: SliverGrid.builder(
                                  itemCount: devices.length,
                                  gridDelegate:
                                      SliverGridDelegateWithMaxCrossAxisExtent(
                                        maxCrossAxisExtent: _grid ? 260 : 600,
                                        mainAxisExtent: _grid ? 162 : 90,
                                        crossAxisSpacing: 10,
                                        mainAxisSpacing: 10,
                                      ),
                                  itemBuilder: (context, index) {
                                    final item = devices[index];
                                    final peer = _peerFor(item);
                                    final account = _accountFor(item);
                                    return DeviceTile(
                                      device: item,
                                      grid: _grid,
                                      account: account,
                                      peer: peer,
                                      onTap: () => _tab == 3 && account != null
                                          ? _connectTrustedDevice(account)
                                          : _connect(item),
                                      onMenu: account == null
                                          ? null
                                          : () => _showDeviceMenu(account),
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _deviceTab(int index, String label, int count) {
    final selected = _tab == index;
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        onTap: () => _selectTab(index),
        child: Padding(
          padding: const EdgeInsets.only(right: 14),
          child: Column(
            children: [
              Row(
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      color: selected ? _kInk : _kDim,
                      fontSize: selected ? 16 : 14,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: selected
                          ? const Color(0xffe2ebff)
                          : const Color(0xffe7edf7),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '$count',
                      style: TextStyle(
                        fontSize: 11,
                        color: selected ? _kBlue : _kDim,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 7),
              Container(
                width: 22,
                height: 3,
                decoration: BoxDecoration(
                  color: selected ? _kBlue : Colors.transparent,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ],
          ),
        ),
      ),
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
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: _kInk,
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                '连接到你的自建公网中继与账号服务端',
                style: TextStyle(fontSize: 12.5, color: _kDim),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _serverUrlCtrl,
                decoration: _softInput(
                  'http://服务器IP:9000 或 https://域名',
                  icon: Icons.dns_outlined,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _serverKeyCtrl,
                obscureText: true,
                decoration: _softInput(
                  '服务端密钥 (server_key)',
                  icon: Icons.vpn_key_outlined,
                ),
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
                                _healthMsg = r.ok
                                    ? (r.data ?? '连通正常')
                                    : (r.message ?? '连接失败');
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
                        child: const Text(
                          '保存配置',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (_healthMsg.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: _healthOk
                        ? const Color(0x1416A34A)
                        : const Color(0x12DC2626),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _healthMsg,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: _healthOk
                          ? const Color(0xFF15803D)
                          : const Color(0xFFB91C1C),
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

  Widget _card({
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.all(14),
  }) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0x14002BFF)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x080B132B),
            blurRadius: 14,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: child,
    );
  }
}
