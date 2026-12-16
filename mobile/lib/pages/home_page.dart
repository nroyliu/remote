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

class _HomePageState extends State<HomePage> {
  static const _kBlue = Color(0xFF002BFF);
  static const _kBg = Color(0xFFF4F6FC);
  static const _kInk = Color(0xFF0F172A);
  static const _kDim = Color(0xFF475569);

  int _tab = 0; // 0: 公网, 1: 局域网, 2: 设置
  final _lanDiscovery = LanDiscoveryService();
  StreamSubscription<List<LanPeer>>? _lanSub;
  List<LanPeer> _lanPeers = [];
  List<AccountDevice> _myDevices = [];
  bool _loadingDevices = false;

  // Quick connect inputs
  final _relayIdCtrl = TextEditingController();
  final _relayPwdCtrl = TextEditingController();
  final _lanIpCtrl = TextEditingController();
  final _lanPwdCtrl = TextEditingController();

  // Settings inputs
  late final TextEditingController _serverUrlCtrl;
  late final TextEditingController _serverKeyCtrl;
  String _healthMsg = '';
  bool _testingHealth = false;

  @override
  void initState() {
    super.initState();
    _serverUrlCtrl = TextEditingController(text: widget.storage.relayUrl);
    _serverKeyCtrl = TextEditingController(text: widget.storage.relayKey);

    _lanSub = _lanDiscovery.peersStream.listen((peers) {
      if (mounted) setState(() => _lanPeers = peers);
    });
    _lanDiscovery.start();

    if (widget.storage.relayUrl.isNotEmpty && widget.storage.token.isNotEmpty) {
      _refreshMyDevices();
    }
  }

  @override
  void dispose() {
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
        content: Text(msg),
        behavior: SnackBarBehavior.floating,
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

  void _openSession(SessionTarget target) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => SessionPage(target: target)),
    );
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
      _toast('请先在「设置」中配置公网服务端地址');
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

  Future<void> _showLanConnectDialog(LanPeer peer) async {
    final cached = widget.storage.savedPasswords[peer.deviceId] ??
        widget.storage.savedPasswords[peer.ip] ??
        '';
    final pwdCtrl = TextEditingController(text: cached);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('连接到 ${peer.deviceName}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('局域网 · ${peer.addressLabel}', style: const TextStyle(color: _kDim, fontSize: 12.5)),
            const SizedBox(height: 12),
            TextField(
              controller: pwdCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                hintText: '输入访问密码，或直接点「申请控制」',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              _connectLanDirect(peer.addressLabel, '', label: peer.deviceName, deviceId: peer.deviceId);
            },
            child: const Text('申请控制'),
          ),
          FilledButton(
            onPressed: () {
              final p = pwdCtrl.text.trim();
              Navigator.pop(ctx);
              _connectLanDirect(peer.addressLabel, p, label: peer.deviceName, deviceId: peer.deviceId);
            },
            child: const Text('密码连接'),
          ),
        ],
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
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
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
              20,
              20,
              MediaQuery.of(ctx).viewInsets.bottom + 24,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('登录账号')),
                    ButtonSegment(value: true, label: Text('邮箱注册')),
                  ],
                  selected: {isRegister},
                  onSelectionChanged: (s) {
                    setSheetState(() {
                      isRegister = s.first;
                      err = '';
                      info = '';
                    });
                  },
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: userCtrl,
                  decoration: InputDecoration(
                    labelText: isRegister ? '用户名（3-32 字符）' : '用户名或邮箱',
                    border: const OutlineInputBorder(),
                  ),
                ),
                if (isRegister) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: emailCtrl,
                    keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(
                      labelText: '注册邮箱地址',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: codeCtrl,
                          keyboardType: TextInputType.number,
                          maxLength: 6,
                          decoration: const InputDecoration(
                            labelText: '6 位邮箱验证码',
                            counterText: '',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        height: 52,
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
                                ? '发送中...'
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
                  decoration: const InputDecoration(
                    labelText: '密码（至少 6 位）',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (info.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(info, style: const TextStyle(color: Color(0xFF15803D), fontSize: 12.5)),
                ],
                if (err.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(err, style: const TextStyle(color: Color(0xFFB91C1C), fontSize: 12.5)),
                ],
                const SizedBox(height: 16),
                FilledButton(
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
                  child: Text(busy ? '处理中...' : (isRegister ? '注册并登录' : '登录')),
                ),
              ],
            ),
          );
        },
      ),
    );
    cdTimer?.cancel();
  }

  Future<void> _showDeviceMenu(AccountDevice dev) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.play_arrow_rounded, color: _kBlue),
              title: Text(dev.online ? '免密直接连接' : '设备当前离线'),
              enabled: dev.online,
              onTap: () {
                Navigator.pop(ctx);
                _connectTrustedDevice(dev);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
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
    );
  }

  Future<void> _showRenameDialog(AccountDevice dev) async {
    final ctrl = TextEditingController(text: dev.displayName);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改设备备注'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(hintText: '输入新备注（留空恢复主机名）', border: OutlineInputBorder()),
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
      appBar: AppBar(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(height: 1, color: const Color(0x1C002BFF)),
        ),
        title: Row(
          children: [
            Container(
              width: 28,
              height: 28,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _kBlue,
                borderRadius: BorderRadius.circular(7),
              ),
              child: const Text(
                'RD',
                style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w800),
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              'RemoteDesk',
              style: TextStyle(color: _kInk, fontWeight: FontWeight.w700, fontSize: 17),
            ),
          ],
        ),
        actions: [
          if (widget.storage.username.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: ActionChip(
                avatar: const CircleAvatar(
                  backgroundColor: _kBlue,
                  child: Icon(Icons.person, size: 14, color: Colors.white),
                ),
                label: Text(widget.storage.username),
                onPressed: () async {
                  await widget.storage.saveAccount(token: '', username: '');
                  setState(() => _myDevices = []);
                  _toast('已退出登录');
                },
              ),
            )
          else
            TextButton.icon(
              onPressed: _showAuthSheet,
              icon: const Icon(Icons.person_outline, size: 18),
              label: const Text('登录'),
            ),
        ],
      ),
      body: IndexedStack(
        index: _tab,
        children: [
          _buildRelayTab(),
          _buildLanTab(),
          _buildSettingsTab(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        backgroundColor: Colors.white,
        indicatorColor: const Color(0x1A002BFF),
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.public_outlined),
            selectedIcon: Icon(Icons.public, color: _kBlue),
            label: '公网',
          ),
          NavigationDestination(
            icon: Icon(Icons.radar_outlined),
            selectedIcon: Icon(Icons.radar, color: _kBlue),
            label: '局域网',
          ),
          NavigationDestination(
            icon: Icon(Icons.tune_outlined),
            selectedIcon: Icon(Icons.tune, color: _kBlue),
            label: '设置',
          ),
        ],
      ),
    );
  }

  Widget _buildRelayTab() {
    if (widget.storage.relayUrl.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.public, size: 48, color: _kBlue),
              const SizedBox(height: 12),
              const Text('尚未配置公网服务端', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              const Text(
                '填写你的自建公网服务端地址后，即可免密直连账号下的电脑',
                textAlign: TextAlign.center,
                style: TextStyle(color: _kDim, fontSize: 13),
              ),
              const SizedBox(height: 18),
              FilledButton(
                onPressed: () => setState(() => _tab = 2),
                child: const Text('去配置服务端'),
              ),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _refreshMyDevices,
      child: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          // Quick ID connect card
          _card(
            child: Column(
              children: [
                TextField(
                  controller: _relayIdCtrl,
                  keyboardType: TextInputType.number,
                  onChanged: (v) {
                    final clean = v.replaceAll(RegExp(r'\s+'), '');
                    final cached = widget.storage.savedPasswords[clean];
                    if (cached != null) _relayPwdCtrl.text = cached;
                  },
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.tag, color: _kBlue),
                    hintText: '输入对方 9 位设备 ID（临时协助）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _relayPwdCtrl,
                        obscureText: true,
                        decoration: const InputDecoration(
                          hintText: '密码（留空则申请控制）',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      onPressed: _connectRelayById,
                      child: const Text('连接'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // My Devices header
          Row(
            children: [
              const Text('我的设备', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: _kInk)),
              const SizedBox(width: 6),
              if (widget.storage.username.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0x18002BFF),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    '${_myDevices.length}',
                    style: const TextStyle(color: _kBlue, fontSize: 11.5, fontWeight: FontWeight.w700),
                  ),
                ),
              const Spacer(),
              if (widget.storage.username.isNotEmpty)
                TextButton.icon(
                  onPressed: _loadingDevices ? null : _refreshMyDevices,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('刷新'),
                )
              else
                FilledButton.tonalIcon(
                  onPressed: _showAuthSheet,
                  icon: const Icon(Icons.login, size: 16),
                  label: const Text('登录 / 注册'),
                ),
            ],
          ),
          const SizedBox(height: 8),

          if (widget.storage.username.isEmpty)
            _card(
              child: Column(
                children: [
                  const Text('登录账号，一键免密直连你的电脑', style: TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  const Text(
                    '每台电脑登录同一账号后会自动出现在这里，点击在线设备直接进入画面',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _kDim, fontSize: 12.5),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: _showAuthSheet, child: const Text('立即登录 / 邮箱注册')),
                ],
              ),
            )
          else if (_myDevices.isEmpty)
            _card(
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Text(
                  '暂无已绑定设备，请在电脑端登录同一账号',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _kDim),
                ),
              ),
            )
          else
            ..._myDevices.map((dev) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Opacity(
                    opacity: dev.online ? 1.0 : 0.55,
                    child: _card(
                      padding: EdgeInsets.zero,
                      child: ListTile(
                        leading: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: const Color(0x14002BFF),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(
                            dev.isMac ? Icons.laptop_mac : Icons.desktop_windows,
                            color: _kBlue,
                          ),
                        ),
                        title: Row(
                          children: [
                            Flexible(
                              child: Text(
                                dev.displayName,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: dev.online ? const Color(0xFF16A34A) : Colors.grey,
                              ),
                            ),
                          ],
                        ),
                        subtitle: Text(
                          '${formatDeviceId(dev.deviceId)} · ${dev.online ? "免密直连" : "离线"}',
                          style: const TextStyle(fontSize: 12, color: _kDim),
                        ),
                        trailing: IconButton(
                          icon: const Icon(Icons.more_vert),
                          onPressed: () => _showDeviceMenu(dev),
                        ),
                        onTap: () => _connectTrustedDevice(dev),
                        onLongPress: () => _showDeviceMenu(dev),
                      ),
                    ),
                  ),
                )),
        ],
      ),
    );
  }

  Widget _buildLanTab() {
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        _card(
          child: Column(
            children: [
              TextField(
                controller: _lanIpCtrl,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.lan_outlined, color: _kBlue),
                  hintText: '输入目标局域网 IP（如 192.168.1.20）',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _lanPwdCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        hintText: '访问密码（留空申请控制）',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    onPressed: () => _connectLanDirect(_lanIpCtrl.text, _lanPwdCtrl.text.trim()),
                    child: const Text('直连'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            const Text('局域网设备', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: _kInk)),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0x18002BFF),
                borderRadius: BorderRadius.circular(99),
              ),
              child: Text(
                '${_lanPeers.length}',
                style: const TextStyle(color: _kBlue, fontSize: 11.5, fontWeight: FontWeight.w700),
              ),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: () {
                _lanDiscovery.probeNow();
                _toast('已发送局域网扫描探测');
              },
              icon: const Icon(Icons.radar, size: 16),
              label: const Text('扫描'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (_lanPeers.isEmpty)
          _card(
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 18),
              child: Text(
                '未发现同 Wi-Fi 下的电脑，请确保电脑已运行 RemoteDesk 或点击右上角「扫描」',
                textAlign: TextAlign.center,
                style: TextStyle(color: _kDim, fontSize: 13),
              ),
            ),
          )
        else
          ..._lanPeers.map((peer) => Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _card(
                  padding: EdgeInsets.zero,
                  child: ListTile(
                    leading: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: const Color(0x14002BFF),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        peer.isMac ? Icons.laptop_mac : Icons.desktop_windows,
                        color: _kBlue,
                      ),
                    ),
                    title: Text(peer.deviceName, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text(peer.addressLabel, style: const TextStyle(fontSize: 12, color: _kDim)),
                    trailing: const Icon(Icons.chevron_right, color: _kBlue),
                    onTap: () => _showLanConnectDialog(peer),
                  ),
                ),
              )),
      ],
    );
  }

  Widget _buildSettingsTab() {
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        _card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('公网中继服务端', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              const SizedBox(height: 12),
              TextField(
                controller: _serverUrlCtrl,
                decoration: const InputDecoration(
                  labelText: '服务端地址',
                  hintText: 'http://你的服务器IP:9000 或 https://域名',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _serverKeyCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: '服务端密钥 (server_key)',
                  hintText: '与服务端 --server-key 一致',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  OutlinedButton(
                    onPressed: _testingHealth
                        ? null
                        : () async {
                            setState(() {
                              _testingHealth = true;
                              _healthMsg = '正在检测服务端与密钥...';
                            });
                            final r = await ApiService.checkHealth(
                              _serverUrlCtrl.text,
                              _serverKeyCtrl.text,
                            );
                            if (!mounted) return;
                            setState(() {
                              _testingHealth = false;
                              _healthMsg = r.ok ? (r.data ?? '连通正常') : (r.message ?? '连接失败');
                            });
                          },
                    child: Text(_testingHealth ? '检测中...' : '测试连通'),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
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
                      child: const Text('保存配置'),
                    ),
                  ),
                ],
              ),
              if (_healthMsg.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(_healthMsg, style: const TextStyle(fontSize: 12.5, color: _kDim)),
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
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0x1C002BFF)),
        boxShadow: const [
          BoxShadow(color: Color(0x0A0F172A), blurRadius: 8, offset: Offset(0, 2)),
        ],
      ),
      child: child,
    );
  }
}
