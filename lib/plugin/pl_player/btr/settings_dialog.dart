import 'dart:async';

import 'package:PiliPlus/plugin/pl_player/btr/config.dart';
import 'package:PiliPlus/plugin/pl_player/btr/preferences.dart';
import 'package:PiliPlus/plugin/pl_player/btr/session.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

Future<bool?> showBtrSettings(BuildContext context, {BtrSession? session}) =>
    showDialog<bool>(
      context: context,
      builder: (_) => _BtrSettingsDialog(session: session),
    );

class _BtrSettingsDialog extends StatefulWidget {
  const _BtrSettingsDialog({this.session});

  final BtrSession? session;

  @override
  State<_BtrSettingsDialog> createState() => _BtrSettingsDialogState();
}

class _BtrSettingsDialogState extends State<_BtrSettingsDialog> {
  static const _limit = 32;
  static const _connections = [0, 4, 8, 16, 32, 64, 128];
  static final _featured = defaultHosts.take(4).toList();
  static final _all = {...mainlandHosts, ...overseasHosts}.toList();
  static final _presets = {
    '标准 12': defaultHosts,
    '大陆': mainlandHosts,
    '海外': overseasHosts,
    '全部 22': _all,
    '精选 4': _featured,
  };

  final _hostInput = TextEditingController();
  late final _original = BtrPrefs.read();
  late var _enabled = _original.enabled;
  late var _audio = _original.audio;
  late var _preferD3d11 = _original.preferD3d11;
  late var _fit8k = _original.fit8k;
  late var _independent = _original.independent;
  late var _count = _original.connections;
  late var _hosts = _original.hosts.toList();
  late var _wide = _original.wide;
  late final _knownHosts = {..._all, ...defaultHosts, ..._hosts};
  late var _custom = !_presets.values.any((hosts) => listEquals(_hosts, hosts));
  bool _testing = false;
  bool _saving = false;
  String? _hostError;
  String? _compareError;
  String? _saveError;
  Map<String, int> _results = {};
  Timer? _timer;

  bool get _canUseWide =>
      listEquals(_hosts, defaultHosts) && (_count == 0 || _count >= 12);

  bool get _changed =>
      _enabled != _original.enabled ||
      _audio != _original.audio ||
      _preferD3d11 != _original.preferD3d11 ||
      _fit8k != _original.fit8k ||
      _independent != _original.independent ||
      _count != _original.connections ||
      _wide != _original.wide ||
      !listEquals(_hosts, _original.hosts);

  @override
  void initState() {
    super.initState();
    if (widget.session != null) {
      _timer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => setState(() {}),
      );
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    if (_testing) widget.session?.cancelComparison();
    _hostInput.dispose();
    super.dispose();
  }

  void _selectPreset(List<String> hosts, {bool wide = false}) {
    setState(() {
      _hosts = hosts.toList();
      _wide = wide;
      _custom = false;
      _hostError = null;
      if (wide && !_canUseWide) _count = 0;
    });
  }

  void _addHost() {
    final host = _hostInput.text.trim().toLowerCase();
    setState(() {
      if (!validHost(host)) {
        _hostError = '请输入有效的域名';
      } else if (_hosts.contains(host)) {
        _hostError = '这个站点已选中';
      } else if (_hosts.length >= _limit) {
        _hostError = '最多可选 32 个站点';
      } else {
        _knownHosts.add(host);
        _hosts.add(host);
        if (!_canUseWide) _wide = false;
        _hostError = null;
        _hostInput.clear();
      }
    });
  }

  Future<void> _compare() async {
    final session = widget.session!;
    setState(() {
      _testing = true;
      _compareError = null;
      _results = {};
    });
    try {
      final results = await session.compare();
      if (!mounted) return;
      setState(() {
        _results = {
          for (final result in results.entries)
            switch (result.key) {
              '精選 4' => '精选 4',
              '標準 12' => '标准 12',
              '放寬 12' => '放宽 12',
              _ => result.key,
            }: result.value,
        };
        _testing = false;
      });
    } on StateError catch (error) {
      if (!mounted) return;
      setState(() {
        _compareError = error.message;
        _testing = false;
      });
    }
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      await BtrPrefs.write(
        BtrConfig(
          enabled: _enabled,
          connections: _count,
          hosts: _hosts.toList(),
          wide: _canUseWide && _wide,
          audio: _audio,
          preferD3d11: _preferD3d11,
          fit8k: _fit8k,
          independent: _independent,
        ),
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = '保存失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = widget.session;
    return AlertDialog(
      scrollable: true,
      title: const Text('BTR 点播加速'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('开启 BTR 加速'),
              subtitle: const Text('桌面端进入视频页时会预读音视频，最多缓存 4.25 MiB'),
              value: _enabled,
              onChanged: (value) => setState(() => _enabled = value),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('同时加速音频'),
              value: _audio,
              onChanged: (value) => setState(() => _audio = value),
            ),
            if (defaultTargetPlatform == TargetPlatform.windows) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('独立下载（实验性）'),
                subtitle: const Text('由后台单独处理视频分段和换线，下次打开视频时生效。'),
                value: _independent,
                onChanged: (value) => setState(() => _independent = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('8K 软件解码并适配屏幕'),
                subtitle: const Text('仍接收完整 8K 视频，按屏幕大小绘制。可能提高 CPU 占用，卡顿时请关闭。'),
                value: _fit8k,
                onChanged: (value) => setState(() {
                  _fit8k = value;
                  if (value) _preferD3d11 = false;
                }),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('8K 优先使用 D3D11 硬件解码'),
                subtitle: const Text('仅用于 BTR 视频，需开启硬件解码。关闭后沿用播放器设置。'),
                value: _preferD3d11,
                onChanged: (value) => setState(() {
                  _preferD3d11 = value;
                  if (value) _fit8k = false;
                }),
              ),
            ],
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('并行连接数'),
                DropdownButton<int>(
                  value: _count,
                  items: [
                    for (final count in _connections)
                      DropdownMenuItem(
                        value: count,
                        child: Text(count == 0 ? '自动' : '$count'),
                      ),
                  ],
                  onChanged: (value) => setState(() {
                    _count = value!;
                    if (!_canUseWide) _wide = false;
                  }),
                ),
              ],
            ),
            const Divider(),
            Text('加速站点', style: theme.textTheme.titleSmall),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final preset in _presets.entries)
                  ChoiceChip(
                    label: Text(preset.key),
                    selected: !_custom && listEquals(_hosts, preset.value),
                    onSelected: (_) => _selectPreset(preset.value),
                  ),
                ChoiceChip(
                  label: const Text('自定义'),
                  selected: _custom,
                  onSelected: (value) => setState(() => _custom = value),
                ),
              ],
            ),
            if (_custom) ...[
              Text('已选 ${_hosts.length} / $_limit'),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final host in _knownHosts)
                    FilterChip(
                      label: Text(host),
                      selected: _hosts.contains(host),
                      onSelected: (selected) => setState(() {
                        if (selected && _hosts.length >= _limit) {
                          _hostError = '最多可选 32 个站点';
                          return;
                        }
                        selected ? _hosts.add(host) : _hosts.remove(host);
                        if (!_canUseWide) _wide = false;
                        _hostError = null;
                      }),
                    ),
                ],
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 8,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _hostInput,
                      decoration: InputDecoration(
                        labelText: '站点域名',
                        errorText: _hostError,
                        border: const OutlineInputBorder(),
                      ),
                      keyboardType: TextInputType.url,
                      onSubmitted: (_) => _addHost(),
                    ),
                  ),
                  TextButton(onPressed: _addHost, child: const Text('添加')),
                ],
              ),
              if (_hosts.isEmpty)
                Text(
                  '请至少选择 1 个站点',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
            ],
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('放宽站点调度'),
              subtitle: const Text('适用于标准 12 站点，连接数为自动或至少 12'),
              value: _canUseWide && _wide,
              onChanged: _canUseWide
                  ? (value) => setState(() => _wide = value)
                  : null,
            ),
            if (session != null) ...[
              const Divider(),
              Text('当前播放', style: theme.textTheme.titleSmall),
              Text(session.status),
              const Text('暂停播放后可比较站点组，最多额外消耗约 44 MiB 流量。'),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: OutlinedButton.icon(
                  onPressed: session.canCompare && !_testing ? _compare : null,
                  icon: const Icon(Icons.speed),
                  label: Text(_testing ? '正在测速…' : '比较站点组'),
                ),
              ),
              if (_testing) const LinearProgressIndicator(),
              if (_compareError case final error?)
                Text(error, style: TextStyle(color: theme.colorScheme.error)),
              for (final result in _results.entries)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(result.key),
                  subtitle: Text('中位耗时 ${result.value} 毫秒'),
                  trailing: TextButton(
                    onPressed: () => _selectPreset(
                      _presets[result.key] ?? defaultHosts,
                      wide: result.key == '放宽 12',
                    ),
                    child: const Text('套用'),
                  ),
                ),
            ],
            if (_saveError case final error?)
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving
              ? null
              : () => setState(() {
                  const defaults = BtrConfig();
                  _enabled = defaults.enabled;
                  _audio = defaults.audio;
                  _preferD3d11 = defaults.preferD3d11;
                  _fit8k = defaults.fit8k;
                  _independent = defaults.independent;
                  _count = defaults.connections;
                  _hosts = defaults.hosts.toList();
                  _wide = defaults.wide;
                  _custom = false;
                  _knownHosts
                    ..clear()
                    ..addAll(_all)
                    ..addAll(defaultHosts);
                  _hostInput.clear();
                  _hostError = null;
                }),
          child: const Text('恢复默认'),
        ),
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving || !_changed || _hosts.isEmpty ? null : _save,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}
