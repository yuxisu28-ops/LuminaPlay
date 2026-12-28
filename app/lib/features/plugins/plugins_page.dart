import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../../platform/ovp_platform_adapter.dart';
import '../../services/tv_lan_push_server.dart';
import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/qr_code_view.dart';
import '../../widgets/tv_focus.dart';
import 'plugin_forms.dart';

class PluginsPage extends StatefulWidget {
  const PluginsPage({
    super.key,
    required this.state,
    this.focusId,
    this.lanServer,
  });

  final OvpAppState state;
  final String? focusId;
  final TvLanPushServer? lanServer;

  @override
  State<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends State<PluginsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);
  final _urlController = TextEditingController();
  final _codeController = TextEditingController();
  final _manifestController = TextEditingController();
  final _subUrlController = TextEditingController();
  final _tagController = TextEditingController();

  bool _busy = false;
  bool _allowDowngrade = false;
  bool _installOnly = false;
  bool _selectMode = false;
  final Set<String> _selectedPluginIds = {};
  bool _cleaning = false;
  String? _cleanStatus;
  String? _statusMessage;
  String? _previewManifestName;
  List<Map<String, Object?>> _previewItems = [];
  final Set<String> _selectedPreviewUrls = {};
  List<Map<String, Object?>> _subscriptions = [];

  @override
  void initState() {
    super.initState();
    _loadSubscriptions();
    if (widget.state.isTvMode && widget.lanServer != null) {
      unawaited(widget.lanServer!.start());
    }
  }

  @override
  void dispose() {
    _tabs.dispose();
    _urlController.dispose();
    _codeController.dispose();
    _manifestController.dispose();
    _subUrlController.dispose();
    _tagController.dispose();
    super.dispose();
  }

  Future<void> _loadSubscriptions() async {
    try {
      final raw = await widget.state.bridge.hostDispatch('subscriptions.list');
      if (!mounted) return;
      setState(() {
        _subscriptions = ((raw as List?) ?? const [])
            .whereType<Map>()
            .map((e) => e.cast<String, Object?>())
            .toList();
      });
    } catch (_) {}
  }

  Future<void> _fetchUrl([String? overrideUrl]) async {
    final target = (overrideUrl ?? _urlController.text).trim();
    if (target.isEmpty || _busy) return;
    _urlController.text = target;
    setState(() {
      _busy = true;
      _statusMessage = '正在拉取 $target ...';
      _previewItems = [];
      _selectedPreviewUrls.clear();
    });
    try {
      final res = (await widget.state.bridge.hostDispatch(
        'plugins.previewUrl',
        {'url': target},
      )) as Map?;
      if (!mounted || res == null) return;
      if (res['kind'] == 'manifest') {
        final preview = (res['preview'] as Map?)?.cast<String, Object?>() ?? {};
        final items = ((preview['items'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => e.cast<String, Object?>())
            .toList();
        final warnings = ((preview['warnings'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList();
        setState(() {
          _previewManifestName = preview['name']?.toString();
          _previewItems = items;
          _selectedPreviewUrls
            ..clear()
            ..addAll(
              items
                  .map((e) => e['location']?.toString() ?? '')
                  .where((u) => u.isNotEmpty),
            );
          final warnSuffix = warnings.isNotEmpty
              ? '（跳过 ${warnings.length} 条异常项）'
              : '';
          _statusMessage =
              '已解析清单「${_previewManifestName ?? ""}」，共 ${items.length} 项$warnSuffix（可勾选导入）';
          _busy = false;
        });
      } else {
        // Single JS plugin URL -> import directly!
        final code = res['code']?.toString() ?? '';
        final finalUrl = res['finalUrl']?.toString() ?? target;
        await widget.state.bridge.hostDispatch('plugins.import', {
          'code': code,
          'originKind': 'url',
          'source': finalUrl,
          'allowDowngrade': _allowDowngrade,
          'installOnly': _installOnly,
        });
        await widget.state.refreshHostState();
        if (!mounted) return;
        setState(() {
          _statusMessage = '单文件插件导入完成：$finalUrl';
          _busy = false;
        });
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _statusMessage = '拉取失败：$err';
        _busy = false;
      });
    }
  }

  Future<void> _importSelectedPreview() async {
    if (_selectedPreviewUrls.isEmpty || _busy) return;
    final targets = _selectedPreviewUrls.toList();
    setState(() {
      _busy = true;
      _statusMessage = '准备下载并导入 ${targets.length} 个插件...';
    });
    int okCount = 0;
    int failCount = 0;
    final failures = <String>[];
    try {
      for (int i = 0; i < targets.length; i++) {
        final url = targets[i];
        if (!mounted) return;
        setState(() {
          _statusMessage =
              '正在下载并导入 (${i + 1}/${targets.length})...\n当前：$url';
        });
        try {
          final res = (await widget.state.bridge.hostDispatch(
            'plugins.importUrls',
            {
              'urls': [url],
              'manifestName': _previewManifestName,
              'allowDowngrade': _allowDowngrade,
              'installOnly': _installOnly,
            },
          )) as Map?;
          final ok = ((res?['succeeded'] as num?)?.toInt() ?? 0) > 0;
          if (ok) {
            okCount++;
          } else {
            failCount++;
            final first = ((res?['results'] as List?) ?? const [])
                .whereType<Map>()
                .firstOrNull;
            failures.add(
              '• ${first?['id'] ?? url}: ${first?['error'] ?? "未知错误"}',
            );
          }
        } catch (err) {
          failCount++;
          failures.add('• $url: $err');
        }
      }
      await widget.state.refreshHostState();
      if (!mounted) return;
      final previewFailures = failures.take(8).join('\n');
      final more = failures.length > 8 ? '\n...其余 ${failures.length - 8} 条省略' : '';
      setState(() {
        _statusMessage =
            '批量导入完成：成功 $okCount 项，失败 $failCount 项'
            '${previewFailures.isNotEmpty ? "\n$previewFailures$more" : ""}';
        _busy = false;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _statusMessage = '批量导入失败：$err';
        _busy = false;
      });
    }
  }

  Future<void> _importPasted() async {
    final code = _codeController.text.trim();
    if (code.isEmpty) return;
    try {
      await widget.state.bridge.hostDispatch('plugins.import', {
        'code': code,
        'originKind': 'paste',
        'source': 'manual-paste',
        'allowDowngrade': _allowDowngrade,
        'installOnly': _installOnly,
      });
      await widget.state.refreshHostState();
      if (!mounted) return;
      setState(() => _statusMessage = '导入成功');
    } catch (err) {
      if (!mounted) return;
      setState(() => _statusMessage = '导入失败：$err');
    }
  }

  Future<void> _previewManifest() async {
    final raw = _manifestController.text.trim();
    if (raw.isEmpty) return;
    try {
      final res = (await widget.state.bridge.hostDispatch(
        'plugins.previewManifest',
        {'manifestJson': raw},
      )) as Map?;
      if (!mounted) return;
      final items = ((res?['items'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      final warnings = ((res?['warnings'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList();
      setState(() {
        _previewManifestName = res?['name']?.toString();
        _previewItems = items;
        _selectedPreviewUrls
          ..clear()
          ..addAll(
            items
                .map((e) => e['location']?.toString() ?? '')
                .where((u) => u.isNotEmpty),
          );
        final warnSuffix = warnings.isNotEmpty
            ? '（跳过 ${warnings.length} 条异常项）'
            : '';
        _statusMessage = '已解析 ${items.length} 个插件条目$warnSuffix';
      });
    } catch (err) {
      if (!mounted) return;
      setState(() => _statusMessage = '清单解析失败：$err');
    }
  }

  Future<void> _showLogsDialog(String pluginId) async {
    Future<String> fetch() async {
      final res = (await widget.state.bridge.hostDispatch('plugins.logs', {
        'id': pluginId,
      })) as Map?;
      return res?['text']?.toString() ?? '';
    }

    var rawText = await fetch();
    var filter = 'all'; // all | warn | error
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final lines = rawText.split('\n');
          final filtered = switch (filter) {
            'error' => lines
                .where((l) => l.toUpperCase().contains('[ERROR]'))
                .join('\n'),
            'warn' => lines
                .where((l) {
                  final u = l.toUpperCase();
                  return u.contains('[WARN]') || u.contains('[ERROR]');
                })
                .join('\n'),
            _ => rawText,
          };
          final shown = filtered.trim().isEmpty
              ? '（当前筛选下无日志）'
              : filtered;
          return AlertDialog(
            title: Text('$pluginId 日志'),
            content: SizedBox(
              width: 480,
              height: 400,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('全部'),
                        selected: filter == 'all',
                        onSelected: (_) => setLocal(() => filter = 'all'),
                      ),
                      ChoiceChip(
                        label: const Text('WARN+'),
                        selected: filter == 'warn',
                        onSelected: (_) => setLocal(() => filter = 'warn'),
                      ),
                      ChoiceChip(
                        label: const Text('ERROR'),
                        selected: filter == 'error',
                        onSelected: (_) => setLocal(() => filter = 'error'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: SingleChildScrollView(
                      child: SelectableText(
                        shown,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  final next = await fetch();
                  if (ctx.mounted) setLocal(() => rawText = next);
                },
                child: const Text('刷新'),
              ),
              TextButton(
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await Clipboard.setData(ClipboardData(text: shown));
                  messenger.showSnackBar(
                    const SnackBar(content: Text('已复制当前日志')),
                  );
                },
                child: const Text('复制'),
              ),
              TextButton(
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  final dir = await getApplicationDocumentsDirectory();
                  final out = File('${dir.path}/$pluginId.log');
                  await out.writeAsString(rawText);
                  if (ctx.mounted) Navigator.pop(ctx);
                  messenger.showSnackBar(
                    SnackBar(content: Text('日志已导出：${out.path}')),
                  );
                },
                child: const Text('导出 .log 文件'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _openAuthDialog(InstalledPluginVm plugin) async {
    final messenger = ScaffoldMessenger.of(context);
    Map<String, Object?>? currentForm;
    String? formError;

    if (plugin.hasMethod('auth.getLoginForm')) {
      try {
        final raw = await widget.state.callPlugin(
          plugin.id,
          'auth.getLoginForm',
        );
        if (raw is Map) {
          currentForm = raw.cast<String, Object?>();
        }
      } catch (err) {
        formError = err.toString();
      }
    }

    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text('${plugin.name} 账号登录'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (currentForm != null)
                    DynamicPluginForm(
                      form: currentForm!,
                      errorMessage: formError,
                      onSubmit: (values) async {
                        try {
                          final res = await widget.state.callPlugin(
                            plugin.id,
                            'auth.submitLoginForm',
                            {'values': values},
                          );
                          if (res is Map &&
                              res['status'] == 'next' &&
                              res['form'] is Map) {
                            setLocal(() {
                              currentForm = (res['form'] as Map)
                                  .cast<String, Object?>();
                              formError = null;
                            });
                            return;
                          }
                          if (ctx.mounted) Navigator.pop(ctx);
                          messenger.showSnackBar(
                            SnackBar(content: Text('${plugin.name} 登录已完成')),
                          );
                        } catch (err) {
                          setLocal(() => formError = err.toString());
                        }
                      },
                    )
                  else if (formError != null)
                    Text(
                      formError!,
                      style: TextStyle(
                        color: Theme.of(ctx).colorScheme.error,
                      ),
                    ),
                  if (plugin.hasMethod('auth.getWebLogin')) ...[
                    const SizedBox(height: 12),
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        try {
                          final cfg = (await widget.state.callPlugin(
                            plugin.id,
                            'auth.getWebLogin',
                          )) as Map?;
                          final initialUrl = cfg?['url']?.toString() ?? '';
                          if (initialUrl.isEmpty) return;
                          final loginRes =
                              await OvpPlatformAdapter.openIsolatedWebLogin(
                            url: initialUrl,
                            title: cfg?['title']?.toString() ?? plugin.name,
                            urlPrefix: cfg?['urlPrefix']?.toString(),
                            cookieNames: ((cfg?['cookieNames'] as List?) ??
                                    const [])
                                .map((e) => '$e')
                                .toList(),
                            timeoutSec:
                                (cfg?['timeoutSec'] as num?)?.toInt() ?? 300,
                          );
                          if (loginRes == null) return;
                          final finalUrl =
                              loginRes['finalUrl']?.toString() ?? initialUrl;
                          final cookies = (loginRes['cookies'] as List?) ??
                              const [];
                          await widget.state.bridge.hostDispatch(
                            'plugins.webLoginCommit',
                            {
                              'id': plugin.id,
                              'initialUrl': initialUrl,
                              'finalUrl': finalUrl,
                              'cookies': cookies,
                            },
                          );
                          if (plugin.hasMethod('auth.onWebLogin')) {
                            await widget.state.callPlugin(
                              plugin.id,
                              'auth.onWebLogin',
                              {'url': finalUrl},
                            );
                          }
                          if (ctx.mounted) Navigator.pop(ctx);
                          messenger.showSnackBar(
                            SnackBar(
                              content: Text('${plugin.name} 网页登录已保存'),
                            ),
                          );
                        } catch (err) {
                          setLocal(() => formError = err.toString());
                        }
                      },
                      icon: const Icon(Icons.login),
                      label: const Text('打开隔离 WebView 登录'),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            if (plugin.hasMethod('auth.logout'))
              TextButton(
                onPressed: () async {
                  await widget.state.callPlugin(plugin.id, 'auth.logout');
                  if (ctx.mounted) Navigator.pop(ctx);
                  messenger.showSnackBar(
                    SnackBar(content: Text('已退出 ${plugin.name} 登录')),
                  );
                },
                child: const Text('退出登录'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _runSelfCheck(String pluginId) async {
    final res = await widget.state.bridge.hostDispatch('plugins.selfCheck', {
      'id': pluginId,
    });
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$pluginId 自检报告'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: SelectableText(
              OvpAppState.prettyJson(res),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
            ),
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmAndRemovePlugins(
    String title,
    String message,
    List<String> ids,
  ) async {
    if (ids.isEmpty || _cleaning) return;
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          OvpFocusable(
            autofocus: true,
            borderRadius: 10,
            focusScale: 1.04,
            tapToSelect: false,
            onSelect: () => Navigator.pop(ctx, false),
            child: TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
          ),
          OvpFocusable(
            borderRadius: 10,
            focusScale: 1.04,
            tapToSelect: false,
            onSelect: () => Navigator.pop(ctx, true),
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
                foregroundColor: Theme.of(ctx).colorScheme.onError,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(title.startsWith('清空') ? '确认清空' : '确认清理'),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _cleaning = true;
      _cleanStatus = '正在清理 (0/${ids.length})...';
    });

    final result = await widget.state.removePlugins(
      ids,
      onProgress: (done, total, id) {
        if (!mounted) return;
        setState(() => _cleanStatus = '正在清理 ($done/$total)：$id');
      },
    );

    if (!mounted) return;
    final summary = result.failed > 0
        ? '已移除 ${result.removed} 个插件，失败 ${result.failed} 个'
        : '已移除 ${result.removed} 个插件';
    setState(() {
      _cleaning = false;
      _selectedPluginIds.removeAll(ids);
      if (widget.state.visiblePlugins.isEmpty) {
        _selectMode = false;
        _selectedPluginIds.clear();
      }
      _cleanStatus = summary;
    });
    messenger.showSnackBar(SnackBar(content: Text(summary)));
  }

  Future<void> _confirmAndClearKv(List<String> ids) async {
    if (ids.isEmpty || _cleaning) return;
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清理全部插件缓存'),
        content: Text(
          '将清理 ${ids.length} 个已安装插件的 KV 缓存数据，不会卸载插件，也不会删除本地收藏与观看记录。',
        ),
        actions: [
          OvpFocusable(
            autofocus: true,
            borderRadius: 10,
            focusScale: 1.04,
            tapToSelect: false,
            onSelect: () => Navigator.pop(ctx, false),
            child: TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
          ),
          OvpFocusable(
            borderRadius: 10,
            focusScale: 1.04,
            tapToSelect: false,
            onSelect: () => Navigator.pop(ctx, true),
            child: FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认清理'),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _cleaning = true;
      _cleanStatus = '正在清理缓存 (0/${ids.length})...';
    });

    final result = await widget.state.clearPluginsKv(
      ids,
      onProgress: (done, total, id) {
        if (!mounted) return;
        setState(() => _cleanStatus = '正在清理 ($done/$total)：$id');
      },
    );

    if (!mounted) return;
    final summary = result.failed > 0
        ? '已清理 ${result.cleared} 个插件缓存，失败 ${result.failed} 个'
        : '已清理 ${result.cleared} 个插件缓存';
    setState(() {
      _cleaning = false;
      _cleanStatus = summary;
    });
    messenger.showSnackBar(SnackBar(content: Text(summary)));
  }

  Future<void> _openTvPluginActions(InstalledPluginVm p) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${p.name} v${p.version}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${p.id} · ${p.status}${p.enabled ? " · 已启用" : " · 已禁用"}',
              style: const TextStyle(fontSize: 12.5),
            ),
            if (p.errorMessage != null) ...[
              const SizedBox(height: 6),
              Text(
                '错误：${p.errorMessage}',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(ctx).colorScheme.error,
                ),
              ),
            ],
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                OvpFocusable(
                  autofocus: true,
                  borderRadius: 10,
                  tapToSelect: false,
                  onSelect: () async {
                    Navigator.pop(ctx);
                    await widget.state.bridge.hostDispatch('plugins.enable', {
                      'id': p.id,
                      'enabled': !p.enabled,
                    });
                    await widget.state.refreshHostState();
                  },
                  child: FilledButton(
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await widget.state.bridge.hostDispatch('plugins.enable', {
                        'id': p.id,
                        'enabled': !p.enabled,
                      });
                      await widget.state.refreshHostState();
                    },
                    child: Text(p.enabled ? '禁用插件' : '启用插件'),
                  ),
                ),
                OvpFocusable(
                  borderRadius: 10,
                  tapToSelect: false,
                  onSelect: () {
                    Navigator.pop(ctx);
                    _runSelfCheck(p.id);
                  },
                  child: OutlinedButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _runSelfCheck(p.id);
                    },
                    child: const Text('一键自检'),
                  ),
                ),
                OvpFocusable(
                  borderRadius: 10,
                  tapToSelect: false,
                  onSelect: () async {
                    Navigator.pop(ctx);
                    await widget.state.clearPluginsKv([p.id]);
                  },
                  child: OutlinedButton(
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await widget.state.clearPluginsKv([p.id]);
                    },
                    child: const Text('清缓存'),
                  ),
                ),
                OvpFocusable(
                  borderRadius: 10,
                  tapToSelect: false,
                  onSelect: () {
                    Navigator.pop(ctx);
                    _showLogsDialog(p.id);
                  },
                  child: OutlinedButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _showLogsDialog(p.id);
                    },
                    child: const Text('查看日志'),
                  ),
                ),
                OvpFocusable(
                  borderRadius: 10,
                  tapToSelect: false,
                  onSelect: () async {
                    Navigator.pop(ctx);
                    await widget.state.removePlugins([p.id]);
                  },
                  child: OutlinedButton(
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await widget.state.removePlugins([p.id]);
                    },
                    child: const Text('移除'),
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _tvActionPill({
    required OvpColors c,
    required IconData icon,
    required String label,
    bool danger = false,
    VoidCallback? onSelect,
  }) {
    final fg = danger ? c.danger : c.textPrimary;
    final bg = danger ? c.danger.withAlpha(24) : c.surface1;
    final border = danger ? c.danger.withAlpha(110) : c.border;
    return OvpFocusable(
      borderRadius: 12,
      focusScale: 1.04,
      enabled: onSelect != null,
      onSelect: onSelect,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: border, width: 0.9),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 17, color: fg),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTvPlugins(
    BuildContext context,
    List<InstalledPluginVm> allPlugins,
    List<InstalledPluginVm> visible,
  ) {
    final c = OvpColors.of(context);
    final server = widget.lanServer;
    final failedPlugins = allPlugins
        .where((p) => p.status == 'failed' || p.errorMessage != null)
        .toList();
    final disabledPlugins = allPlugins.where((p) => !p.enabled).toList();
    final hiddenCount = allPlugins.length - visible.length;
    return Scaffold(
      appBar: AppBar(title: const Text('插件中心（手机扫码导入）')),
      body: LuminousAuraBackdrop(
        child: OvpFocusRegion(
          memoryKey: 'ovp/tv/plugins/grid',
          debugLabel: 'tv-plugins-grid',
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(24, 14, 24, 0),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
            if (server != null)
              ListenableBuilder(
                listenable: server,
                builder: (_, _) {
                  final url = server.pushUrl;
                  return Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: c.surface1,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: c.accent.withAlpha(90)),
                      boxShadow: ovpSoftShadow(context),
                    ),
                    child: Row(
                      children: [
                        if (url != null)
                          QrCodeView(data: url, size: 136)
                        else
                          Container(
                            width: 136,
                            height: 136,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: c.surface2,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const CircularProgressIndicator(),
                          ),
                        const SizedBox(width: 20),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '手机扫码导入插件 / 订阅',
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '手机与电视连同一 Wi-Fi，扫码即可直接把 manifest.json 或 .js 插件推送到电视，无需遥控器打字。',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: c.textMuted,
                                ),
                              ),
                              if (url != null) ...[
                                const SizedBox(height: 10),
                                Text(
                                  url,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 13,
                                    color: c.accent,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 6),
                              Text(
                                server.lastStatus ?? '等待手机连接…',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.textDim,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            if (allPlugins.isNotEmpty || _cleanStatus != null) ...[
              const SizedBox(height: 18),
              const LuminousSectionHeader(title: '插件清理与批量管理'),
              if (_cleanStatus != null) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: c.surface1,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: c.border, width: 0.8),
                  ),
                  child: Row(
                    children: [
                      if (_cleaning) ...[
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Expanded(
                        child: Text(
                          _cleanStatus!,
                          style: TextStyle(fontSize: 12.5, color: c.textMuted),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (allPlugins.isNotEmpty) ...[
                const SizedBox(height: 10),
                OvpFocusRegion(
                  memoryKey: 'ovp/tv/plugins/cleanup',
                  debugLabel: 'tv-plugins-cleanup',
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      if (failedPlugins.isNotEmpty)
                        _tvActionPill(
                          c: c,
                          icon: Icons.error_outline,
                          label: '清理异常（${failedPlugins.length}）',
                          danger: true,
                          onSelect: _cleaning
                              ? null
                              : () => _confirmAndRemovePlugins(
                                  '清理异常插件',
                                  '将移除 ${failedPlugins.length} 个状态异常或报错的插件，不会删除本地收藏与观看记录。',
                                  failedPlugins.map((p) => p.id).toList(),
                                ),
                        ),
                      if (disabledPlugins.isNotEmpty)
                        _tvActionPill(
                          c: c,
                          icon: Icons.block_outlined,
                          label: '清理已禁用（${disabledPlugins.length}）',
                          onSelect: _cleaning
                              ? null
                              : () => _confirmAndRemovePlugins(
                                  '清理已禁用插件',
                                  '将移除 ${disabledPlugins.length} 个已禁用的插件，不会删除本地收藏与观看记录。',
                                  disabledPlugins.map((p) => p.id).toList(),
                                ),
                        ),
                      _tvActionPill(
                        c: c,
                        icon: Icons.cleaning_services_outlined,
                        label: '清全部缓存',
                        onSelect: _cleaning
                            ? null
                            : () => _confirmAndClearKv(
                                allPlugins.map((p) => p.id).toList(),
                              ),
                      ),
                      _tvActionPill(
                        c: c,
                        icon: Icons.delete_sweep_outlined,
                        label: '清空全部（${allPlugins.length}）',
                        danger: true,
                        onSelect: _cleaning
                            ? null
                            : () {
                                final extra = hiddenCount > 0
                                    ? '（含当前范围隐藏的 $hiddenCount 个插件）'
                                    : '';
                                _confirmAndRemovePlugins(
                                  '清空全部插件',
                                  '将移除全部 ${allPlugins.length} 个已安装插件$extra，不会删除本地收藏与观看记录。',
                                  allPlugins.map((p) => p.id).toList(),
                                );
                              },
                      ),
                    ],
                  ),
                ),
              ],
            ],
            const SizedBox(height: 18),
            LuminousSectionHeader(
              title: '已安装插件',
              badge: '${visible.length} 个',
            ),
            const SizedBox(height: 12),
            if (visible.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 32),
                child: Center(
                  child: Text(
                    '暂无已安装插件，请扫描上方二维码从手机推送导入',
                    style: TextStyle(color: c.textMuted, fontSize: 14),
                  ),
                ),
              ),
                    ],
                  ),
                ),
              ),
              if (visible.isNotEmpty)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 28),
                  sliver: SliverGrid(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      childAspectRatio: 3.3,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (_, idx) {
                        final p = visible[idx];
                        final isFailed =
                            p.status == 'failed' || p.errorMessage != null;
                        final statusColor = isFailed
                            ? c.danger
                            : (!p.enabled ? c.textDim : c.success);
                        return OvpFocusable(
                          autofocus: idx == 0,
                          borderRadius: 14,
                          focusScale: 1.03,
                          onSelect: () => _openTvPluginActions(p),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              color: c.surface1,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: c.border, width: 0.8),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 10,
                                  height: 10,
                                  decoration: BoxDecoration(
                                    color: statusColor,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '${p.name} v${p.version}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w600,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '${p.id} · ${p.enabled ? "已启用" : "已禁用"} · 按确认管理',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: c.textMuted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                      childCount: visible.length,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final allPlugins = widget.state.plugins;
    final visiblePlugins = widget.state.visiblePlugins;
    if (widget.state.isTvMode) {
      return _buildTvPlugins(context, allPlugins, visiblePlugins);
    }
    final visibleIds = visiblePlugins.map((p) => p.id).toSet();
    _selectedPluginIds.removeWhere((id) => !visibleIds.contains(id));

    final failedPlugins = allPlugins
        .where((p) => p.status == 'failed' || p.errorMessage != null)
        .toList();
    final disabledPlugins = allPlugins.where((p) => !p.enabled).toList();
    final hiddenCount = allPlugins.length - visiblePlugins.length;
    final selectedCount = _selectedPluginIds.length;

    final sources = visiblePlugins.where((p) => p.kind == 'source').toList();
    final resolvers = visiblePlugins
        .where((p) => p.kind == 'resolver')
        .toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('插件中心'),
        actions: [
          PopupMenuButton<String>(
            tooltip: '清理插件',
            icon: const Icon(Icons.cleaning_services_outlined),
            enabled: !_cleaning && allPlugins.isNotEmpty,
            onSelected: (action) {
              switch (action) {
                case 'select':
                  setState(() {
                    _selectMode = !_selectMode;
                    if (!_selectMode) _selectedPluginIds.clear();
                  });
                case 'failed':
                  _confirmAndRemovePlugins(
                    '清理异常插件',
                    '将移除 ${failedPlugins.length} 个状态异常或报错的插件，不会删除本地收藏与观看记录。',
                    failedPlugins.map((p) => p.id).toList(),
                  );
                case 'disabled':
                  _confirmAndRemovePlugins(
                    '清理已禁用插件',
                    '将移除 ${disabledPlugins.length} 个已禁用的插件，不会删除本地收藏与观看记录。',
                    disabledPlugins.map((p) => p.id).toList(),
                  );
                case 'kv':
                  _confirmAndClearKv(allPlugins.map((p) => p.id).toList());
                case 'all':
                  final extra = hiddenCount > 0
                      ? '（含当前范围隐藏的 $hiddenCount 个插件）'
                      : '';
                  _confirmAndRemovePlugins(
                    '清空全部插件',
                    '将移除全部 ${allPlugins.length} 个已安装插件$extra，不会删除本地收藏与观看记录。',
                    allPlugins.map((p) => p.id).toList(),
                  );
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'select',
                child: Text(_selectMode ? '退出批量选择' : '批量勾选移除'),
              ),
              PopupMenuItem(
                value: 'failed',
                enabled: failedPlugins.isNotEmpty,
                child: Text('清理异常插件（${failedPlugins.length}）'),
              ),
              PopupMenuItem(
                value: 'disabled',
                enabled: disabledPlugins.isNotEmpty,
                child: Text('清理已禁用插件（${disabledPlugins.length}）'),
              ),
              const PopupMenuItem(
                value: 'kv',
                child: Text('清理全部插件缓存（KV）'),
              ),
              PopupMenuItem(
                value: 'all',
                child: Text('清空全部插件（${allPlugins.length}）'),
              ),
            ],
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(text: '已安装'),
            Tab(text: '导入与订阅'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabs,
        children: [
          // Installed tab
          ListView(
            padding: const EdgeInsets.all(12),
            children: [
              if (allPlugins.isNotEmpty || _cleanStatus != null)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '插件清理与批量管理',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        if (_cleanStatus != null) ...[
                          const SizedBox(height: 8),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: Theme.of(
                                context,
                              ).colorScheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: SelectableText(
                              _cleanStatus!,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              onPressed: _cleaning || visiblePlugins.isEmpty
                                  ? null
                                  : () => setState(() {
                                        _selectMode = !_selectMode;
                                        if (!_selectMode) {
                                          _selectedPluginIds.clear();
                                        }
                                      }),
                              icon: Icon(
                                _selectMode
                                    ? Icons.close
                                    : Icons.checklist_outlined,
                                size: 18,
                              ),
                              label: Text(_selectMode ? '退出选择' : '批量选择'),
                            ),
                            if (_selectMode) ...[
                              TextButton(
                                onPressed: _cleaning
                                    ? null
                                    : () => setState(() {
                                          _selectedPluginIds
                                            ..clear()
                                            ..addAll(visibleIds);
                                        }),
                                child: const Text('全选'),
                              ),
                              TextButton(
                                onPressed: _cleaning
                                    ? null
                                    : () => setState(
                                          () => _selectedPluginIds.clear(),
                                        ),
                                child: const Text('取消全选'),
                              ),
                              FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: Theme.of(
                                    context,
                                  ).colorScheme.errorContainer,
                                  foregroundColor: Theme.of(
                                    context,
                                  ).colorScheme.onErrorContainer,
                                ),
                                onPressed: _cleaning || selectedCount == 0
                                    ? null
                                    : () => _confirmAndRemovePlugins(
                                          '批量移除插件',
                                          '将移除已选中的 $selectedCount 个插件，不会删除本地收藏与观看记录。',
                                          _selectedPluginIds.toList(),
                                        ),
                                child: Text('移除所选（$selectedCount）'),
                              ),
                            ] else ...[
                              OutlinedButton(
                                onPressed: _cleaning || failedPlugins.isEmpty
                                    ? null
                                    : () => _confirmAndRemovePlugins(
                                          '清理异常插件',
                                          '将移除 ${failedPlugins.length} 个状态异常或报错的插件，不会删除本地收藏与观看记录。',
                                          failedPlugins
                                              .map((p) => p.id)
                                              .toList(),
                                        ),
                                child: Text('清理异常（${failedPlugins.length}）'),
                              ),
                              OutlinedButton(
                                onPressed: _cleaning || disabledPlugins.isEmpty
                                    ? null
                                    : () => _confirmAndRemovePlugins(
                                          '清理已禁用插件',
                                          '将移除 ${disabledPlugins.length} 个已禁用的插件，不会删除本地收藏与观看记录。',
                                          disabledPlugins
                                              .map((p) => p.id)
                                              .toList(),
                                        ),
                                child: Text('清理已禁用（${disabledPlugins.length}）'),
                              ),
                              OutlinedButton(
                                onPressed: _cleaning || allPlugins.isEmpty
                                    ? null
                                    : () => _confirmAndClearKv(
                                          allPlugins.map((p) => p.id).toList(),
                                        ),
                                child: const Text('清全部缓存'),
                              ),
                              FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: Theme.of(
                                    context,
                                  ).colorScheme.errorContainer,
                                  foregroundColor: Theme.of(
                                    context,
                                  ).colorScheme.onErrorContainer,
                                ),
                                onPressed: _cleaning || allPlugins.isEmpty
                                    ? null
                                    : () {
                                        final extra = hiddenCount > 0
                                            ? '（含当前范围隐藏的 $hiddenCount 个插件）'
                                            : '';
                                        _confirmAndRemovePlugins(
                                          '清空全部插件',
                                          '将移除全部 ${allPlugins.length} 个已安装插件$extra，不会删除本地收藏与观看记录。',
                                          allPlugins.map((p) => p.id).toList(),
                                        );
                                      },
                                child: Text('清空全部（${allPlugins.length}）'),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '内容源标签管理',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _tagController,
                              decoration: const InputDecoration(
                                hintText: '新建标签名...',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: () async {
                              final name = _tagController.text.trim();
                              if (name.isEmpty) return;
                              await widget.state.bridge.hostDispatch(
                                'tags.create',
                                {'name': name},
                              );
                              _tagController.clear();
                              await widget.state.refreshHostState();
                            },
                            child: const Text('添加'),
                          ),
                        ],
                      ),
                      if (widget.state.sourceTags.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          children: [
                            for (final t in widget.state.sourceTags)
                              InputChip(
                                label: Text('${t['name']}'),
                                onDeleted: () async {
                                  await widget.state.bridge.hostDispatch(
                                    'tags.delete',
                                    {'id': '${t['id']}'},
                                  );
                                  await widget.state.refreshHostState();
                                },
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text('数据源（${sources.length}）', style: Theme.of(context).textTheme.titleSmall),
              for (final p in sources) _buildPluginCard(p),
              const SizedBox(height: 8),
              Text('解析器（${resolvers.length}）', style: Theme.of(context).textTheme.titleSmall),
              for (final p in resolvers) _buildPluginCard(p),
            ],
          ),
          // Import & Subscriptions tab
          ListView(
            padding: const EdgeInsets.all(14),
            children: [
              if (_statusMessage != null)
                Card(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(_statusMessage!),
                  ),
                ),
              const SizedBox(height: 8),
              Text(
                '从 URL 导入（支持单个 .js 插件或 manifest.json 清单）',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _urlController,
                decoration: const InputDecoration(
                  hintText: 'https://.../manifest.json 或 https://.../plugin.js',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Checkbox(
                        value: _allowDowngrade,
                        onChanged: (v) =>
                            setState(() => _allowDowngrade = v ?? false),
                      ),
                      const Text('允许降级'),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Checkbox(
                        value: _installOnly,
                        onChanged: (v) =>
                            setState(() => _installOnly = v ?? false),
                      ),
                      const Text('仅安装不启用'),
                    ],
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: _busy ? null : () => _fetchUrl(),
                    icon: const Icon(Icons.download),
                    label: Text(_busy ? '拉取中...' : '拉取并预览 / 导入'),
                  ),
                  OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () async {
                            final loc = _urlController.text.trim();
                            if (loc.isEmpty) return;
                            await widget.state.bridge.hostDispatch(
                              'subscriptions.save',
                              {
                                'name': _previewManifestName ?? '插件订阅',
                                'location': loc,
                              },
                            );
                            await _loadSubscriptions();
                            if (mounted) {
                              setState(() => _statusMessage = '已保存订阅：$loc');
                            }
                          },
                    child: const Text('同时保存为订阅'),
                  ),
                ],
              ),
              if (_previewItems.isNotEmpty) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '清单预览（已选 ${_selectedPreviewUrls.length}/${_previewItems.length}）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    TextButton(
                      onPressed: () => setState(() {
                        _selectedPreviewUrls
                          ..clear()
                          ..addAll(
                            _previewItems
                                .map((e) => e['location']?.toString() ?? '')
                                .where((u) => u.isNotEmpty),
                          );
                      }),
                      child: const Text('全选'),
                    ),
                    TextButton(
                      onPressed: () =>
                          setState(() => _selectedPreviewUrls.clear()),
                      child: const Text('清空'),
                    ),
                  ],
                ),
                FilledButton.tonalIcon(
                  onPressed: _busy || _selectedPreviewUrls.isEmpty
                      ? null
                      : _importSelectedPreview,
                  icon: const Icon(Icons.install_mobile),
                  label: Text('下载并导入所选（${_selectedPreviewUrls.length}）'),
                ),
                for (final item in _previewItems)
                  CheckboxListTile(
                    dense: true,
                    value: _selectedPreviewUrls.contains(
                      item['location']?.toString(),
                    ),
                    onChanged: (checked) {
                      final loc = item['location']?.toString() ?? '';
                      if (loc.isEmpty) return;
                      setState(() {
                        if (checked == true) {
                          _selectedPreviewUrls.add(loc);
                        } else {
                          _selectedPreviewUrls.remove(loc);
                        }
                      });
                    },
                    title: Text('${item['name']} (${item['version']})'),
                    subtitle: Text(
                      '${item['id']} · ${item['action']}\n${item['location']}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              if (_subscriptions.isNotEmpty) ...[
                const Divider(height: 28),
                Text('已保存订阅', style: Theme.of(context).textTheme.titleSmall),
                for (final sub in _subscriptions)
                  ListTile(
                    dense: true,
                    title: Text('${sub['name']}'),
                    subtitle: Text(
                      '${sub['location']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: TextButton(
                      onPressed: _busy
                          ? null
                          : () => _fetchUrl('${sub['location']}'),
                      child: const Text('拉取预览'),
                    ),
                  ),
              ],
              const Divider(height: 28),
              Text('粘贴插件源码导入 (.js)', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 6),
              TextField(
                controller: _codeController,
                maxLines: 5,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                decoration: const InputDecoration(
                  hintText: 'export const meta = { ... }; export function create(host) { ... }',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _importPasted,
                child: const Text('导入粘贴代码'),
              ),
              const Divider(height: 28),
              Text('粘贴清单 JSON 预览', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 6),
              TextField(
                controller: _manifestController,
                maxLines: 4,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                decoration: const InputDecoration(
                  hintText: '{"name":"示例列表","plugins":[...]}',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _previewManifest,
                child: const Text('解析并预览清单'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPluginCard(InstalledPluginVm p) {
    if (_selectMode) {
      return Card(
        margin: const EdgeInsets.symmetric(vertical: 6),
        child: CheckboxListTile(
          value: _selectedPluginIds.contains(p.id),
          onChanged: _cleaning
              ? null
              : (checked) {
                  setState(() {
                    if (checked == true) {
                      _selectedPluginIds.add(p.id);
                    } else {
                      _selectedPluginIds.remove(p.id);
                    }
                  });
                },
          title: Text('${p.name} v${p.version}'),
          subtitle: Text(
            '${p.id} · ${p.status}${p.enabled ? "" : " · 已禁用"}',
          ),
        ),
      );
    }

    final c = OvpColors.of(context);
    final isFailed = p.status == 'failed' || p.errorMessage != null;
    final statusColor = isFailed
        ? c.danger
        : (!p.enabled ? c.textDim : c.success);
    final initial = p.name.trim().isNotEmpty
        ? p.name.trim().runes.take(1).map(String.fromCharCode).join()
        : 'P';

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 5),
      child: ExpansionTile(
        initiallyExpanded: widget.focusId == p.id,
        leading: Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: isFailed ? c.danger.withAlpha(32) : c.accentTint,
            borderRadius: BorderRadius.circular(10),
          ),
          alignment: Alignment.center,
          child: Text(
            initial,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: isFailed ? c.danger : c.accent,
            ),
          ),
        ),
        title: Text(
          '${p.name} v${p.version}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
        ),
        subtitle: Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: statusColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                '${p.id} · ${p.status}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: c.textDim),
              ),
            ),
          ],
        ),
        trailing: Switch(
          value: p.enabled,
          onChanged: (v) async {
            await widget.state.bridge.hostDispatch('plugins.enable', {
              'id': p.id,
              'enabled': v,
            });
            await widget.state.refreshHostState();
          },
        ),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (p.errorMessage != null)
                  Text(
                    '错误：${p.errorMessage}',
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                Text('能力方法：${p.methods.isEmpty ? "未加载" : p.methods.join(", ")}'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonal(
                      onPressed: () => _runSelfCheck(p.id),
                      child: const Text('一键自检'),
                    ),
                    OutlinedButton(
                      onPressed: () => _showLogsDialog(p.id),
                      child: const Text('日志/导出'),
                    ),
                    if (p.hasMethod('auth.getLoginForm') ||
                        p.hasMethod('auth.getWebLogin') ||
                        p.hasMethod('auth.logout'))
                      OutlinedButton(
                        onPressed: () => _openAuthDialog(p),
                        child: const Text('账号登录'),
                      ),
                    OutlinedButton(
                      onPressed: _cleaning
                          ? null
                          : () async {
                              final messenger = ScaffoldMessenger.of(context);
                              final res = await widget.state.clearPluginsKv([
                                p.id,
                              ]);
                              if (!mounted) return;
                              final msg = res.failed > 0
                                  ? '${p.name} 缓存清理失败'
                                  : '已清理 ${p.name} 缓存';
                              messenger.showSnackBar(
                                SnackBar(content: Text(msg)),
                              );
                            },
                      child: const Text('清缓存'),
                    ),
                    if (p.canRestore)
                      OutlinedButton(
                        onPressed: () async {
                          await widget.state.bridge.hostDispatch(
                            'plugins.restore',
                            {'id': p.id},
                          );
                          await widget.state.refreshHostState();
                        },
                        child: const Text('恢复上一版本'),
                      ),
                    OutlinedButton(
                      onPressed: _cleaning
                          ? null
                          : () async {
                              await widget.state.removePlugins([p.id]);
                            },
                      child: const Text('移除'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
