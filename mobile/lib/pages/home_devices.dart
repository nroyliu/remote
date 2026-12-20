import 'package:flutter/material.dart';
import '../models.dart';
import 'device_picture.dart';

const _blue = Color(0xff2352f5);
const _ink = Color(0xff111e38);
const _sub = Color(0xff64738e);

class QuickConnect extends StatelessWidget {
  const QuickConnect({
    super.key,
    required this.controller,
    required this.status,
    required this.onConnect,
  });
  final TextEditingController controller;
  final String status;
  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.symmetric(horizontal: 16),
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
    decoration: BoxDecoration(
      border: Border.all(color: const Color(0xffd7e5ff)),
      borderRadius: BorderRadius.circular(23),
      gradient: const LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.topRight,
        colors: [Color(0xffeff5ff), Color(0xffdbe9ff), Color(0xffc6dcff)],
      ),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 108,
          child: Row(
            children: [
              Expanded(
                flex: 46,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '快速连接',
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w700,
                          color: _ink,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        const Icon(
                          Icons.circle,
                          size: 8,
                          color: Color(0xff15ba80),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            status,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xff4e6588),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Expanded(
                flex: 54,
                child: Image.asset(
                  'assets/quick-connect.png',
                  fit: BoxFit.contain,
                  excludeFromSemantics: true,
                ),
              ),
            ],
          ),
        ),
        TextField(
          controller: controller,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.go,
          onSubmitted: (_) => onConnect(),
          decoration: InputDecoration(
            hintText: '输入设备 ID 或局域网 IP',
            hintStyle: const TextStyle(fontSize: 14, color: Color(0xff76869f)),
            filled: true,
            fillColor: Colors.white,
            prefixIcon: const Icon(
              Icons.desktop_windows_outlined,
              size: 19,
              color: _sub,
            ),
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(vertical: 14),
            border: OutlineInputBorder(
              borderSide: BorderSide.none,
              borderRadius: BorderRadius.circular(13),
            ),
          ),
        ),
        const SizedBox(height: 10),
        FilledButton.icon(
          style: FilledButton.styleFrom(
            backgroundColor: _blue,
            minimumSize: const Size(0, 48),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(13),
            ),
          ),
          onPressed: onConnect,
          iconAlignment: IconAlignment.end,
          icon: const Icon(Icons.arrow_forward_rounded, size: 20),
          label: const Text(
            '发起连接',
            style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
          ),
        ),
      ],
    ),
  );
}

class DeviceTile extends StatelessWidget {
  const DeviceTile({
    super.key,
    required this.device,
    required this.grid,
    required this.onTap,
    this.account,
    this.peer,
    this.onMenu,
  });
  final DeviceDestination device;
  final bool grid;
  final VoidCallback onTap;
  final AccountDevice? account;
  final LanPeer? peer;
  final VoidCallback? onMenu;

  String get _detail {
    if (peer?.allowControl == false) return '暂停被控';
    if (account?.online == false) return '离线';
    if (device.lastUsed == 0) return device.relay ? '同账号 · 免密直连' : '局域网直连';
    final elapsed = DateTime.now().difference(
      DateTime.fromMillisecondsSinceEpoch(device.lastUsed),
    );
    final time = elapsed.inMinutes < 1
        ? '刚刚'
        : elapsed.inHours < 1
        ? '${elapsed.inMinutes} 分钟前'
        : elapsed.inDays < 1
        ? '${elapsed.inHours} 小时前'
        : '${elapsed.inDays} 天前';
    return '${device.route} · $time';
  }

  @override
  Widget build(BuildContext context) {
    final name = account?.displayName ?? peer?.deviceName ?? device.name;
    final online = account?.online ?? peer?.allowControl;
    final picture = DevicePicture(
      '${account?.deviceName ?? ''} $name',
      os: account?.os ?? peer?.os ?? device.os,
      width: grid ? 103 : 76,
    );
    final meta = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: grid ? 14 : 15,
                  fontWeight: FontWeight.w700,
                  color: _ink,
                ),
              ),
            ),
            if (online != null) ...[
              const SizedBox(width: 7),
              Icon(
                Icons.circle,
                size: 7,
                color: online
                    ? const Color(0xff15ba80)
                    : const Color(0xffa4aec0),
              ),
            ],
          ],
        ),
        const SizedBox(height: 3),
        Text(
          peer?.addressLabel ?? device.addressLabel,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: _sub),
        ),
        Text(
          _detail,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 11.5, color: _sub),
        ),
      ],
    );
    final menu = IconButton(
      onPressed: onMenu,
      tooltip: '设备操作',
      icon: const Icon(Icons.more_horiz, color: _sub),
    );
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onMenu,
        child: grid
            ? Stack(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 9,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(child: picture),
                        const SizedBox(height: 6),
                        meta,
                      ],
                    ),
                  ),
                  if (onMenu != null) Positioned(top: 0, right: 0, child: menu),
                ],
              )
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    picture,
                    const SizedBox(width: 12),
                    Expanded(child: meta),
                    if (onMenu != null)
                      menu
                    else
                      const CircleAvatar(
                        radius: 16,
                        backgroundColor: Color(0xffedf2ff),
                        child: Icon(
                          Icons.arrow_forward_rounded,
                          color: _blue,
                          size: 18,
                        ),
                      ),
                  ],
                ),
              ),
      ),
    );
  }
}

class ConnectSheet extends StatefulWidget {
  const ConnectSheet({
    super.key,
    required this.destination,
    required this.saved,
    this.account,
  });
  final DeviceDestination destination;
  final String saved;
  final AccountDevice? account;

  @override
  State<ConnectSheet> createState() => _ConnectSheetState();
}

class _ConnectSheetState extends State<ConnectSheet> {
  late final _password = TextEditingController(text: widget.saved);
  late bool _usePassword = widget.saved.isNotEmpty;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final target = widget.destination;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          16,
          20,
          MediaQuery.viewInsetsOf(context).bottom + 24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '连接设备',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      color: _ink,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  tooltip: '关闭',
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              decoration: BoxDecoration(
                color: const Color(0xfff3f6fc),
                borderRadius: BorderRadius.circular(18),
              ),
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  DevicePicture(
                    '${target.name} ${widget.account?.displayName ?? ''}',
                    os: target.os,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.account?.displayName ?? target.name,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: _ink,
                          ),
                        ),
                        Text(
                          '${target.route} · ${target.addressLabel}',
                          style: const TextStyle(fontSize: 12, color: _sub),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('使用密码连接'),
              value: _usePassword,
              onChanged: (value) => setState(() => _usePassword = value),
            ),
            if (_usePassword)
              TextField(
                controller: _password,
                obscureText: true,
                autofocus: widget.saved.isEmpty,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  hintText: '输入访问密码',
                  prefixIcon: Icon(Icons.lock_outline),
                  border: OutlineInputBorder(),
                ),
              )
            else
              const Text(
                '不输入密码，向对方申请控制。',
                style: TextStyle(fontSize: 13, color: _sub),
              ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _usePassword && _password.text.trim().isEmpty
                  ? null
                  : () => Navigator.pop(context, (
                      _usePassword
                          ? SessionAuthMode.password
                          : SessionAuthMode.request,
                      _usePassword ? _password.text.trim() : '',
                    )),
              style: FilledButton.styleFrom(
                backgroundColor: _blue,
                minimumSize: const Size(0, 48),
              ),
              child: Text(_usePassword ? '密码连接' : '申请控制'),
            ),
            if (widget.account?.online == true)
              TextButton(
                onPressed: () =>
                    Navigator.pop(context, (SessionAuthMode.trusted, '')),
                child: const Text('同账号免密直连'),
              ),
          ],
        ),
      ),
    );
  }
}
