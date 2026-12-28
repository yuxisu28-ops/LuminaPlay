import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../player/ovp_player_surface.dart';
import '../../player/platform_player_adapters.dart';
import '../../player/video_player_adapter.dart';
import '../../state/app_state.dart';
import '../../widgets/tv_focus.dart';

class LivePage extends StatefulWidget {
  const LivePage({
    super.key,
    required this.state,
    required this.pluginId,
    this.adapterBuilder,
  });

  final OvpAppState state;
  final String pluginId;
  final VideoPlayerAdapter Function()? adapterBuilder;

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  VideoPlayerAdapter? _adapter;
  final OvpPlayerController _playerController = OvpPlayerController();
  bool _fullscreen = false;
  List<Map<String, Object?>> _groups = [];
  List<Map<String, Object?>> _channels = [];
  List<Map<String, Object?>> _programmes = [];
  String? _groupId;
  String? _activeChannelId;
  String? _activeChannelName;
  String? _sessionId;
  List<Map<String, Object?>> _streams = const [];
  int _selectedStreamIndex = 0;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadGroups();
  }

  @override
  void dispose() {
    if (_fullscreen) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    }
    if (_sessionId != null) {
      widget.state.bridge.hostDispatch('media.release', {
        'sessionId': _sessionId,
      });
    }
    _adapter?.dispose();
    super.dispose();
  }

  Future<void> _setFullscreen(bool enabled) async {
    if (_fullscreen == enabled) return;
    setState(() => _fullscreen = enabled);
    if (enabled) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
  }

  Future<void> _loadGroups() async {
    try {
      final raw = await widget.state.callPlugin(
        widget.pluginId,
        'live.getGroups',
      );
      final groups = ((raw as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      if (!mounted) return;
      setState(() {
        _groups = groups;
        _groupId = groups.isNotEmpty ? groups.first['id']?.toString() : null;
        _loading = false;
      });
      await _loadChannels();
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = err.toString();
        _loading = false;
      });
    }
  }

  Future<void> _loadChannels() async {
    try {
      final raw = (await widget.state.callPlugin(
        widget.pluginId,
        'live.listChannels',
        {'groupId': _groupId},
      )) as Map?;
      final channels = ((raw?['items'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      if (!mounted) return;
      setState(() => _channels = channels);
    } catch (err) {
      if (!mounted) return;
      setState(() => _error = err.toString());
    }
  }

  Future<void> _playChannel(
    Map<String, Object?> ch, {
    int streamIndex = 0,
  }) async {
    final cid = ch['id']?.toString() ?? '';
    final cname = ch['name']?.toString() ?? cid;
    final isSameChannel = _activeChannelId == cid;
    setState(() {
      _activeChannelId = cid;
      _activeChannelName = cname;
      _selectedStreamIndex = streamIndex;
      if (!isSameChannel) {
        _streams = const [];
      }
      _error = null;
      _programmes = [];
    });
    if (_sessionId != null) {
      await widget.state.bridge.hostDispatch('media.release', {
        'sessionId': _sessionId,
      });
    }
    try {
      final res = (await widget.state.bridge.hostDispatch('live.prepare', {
        'id': widget.pluginId,
        'args': {
          'channelId': cid,
          'reason': 'play',
          'codecs': ['h264', 'hevc'],
        },
        'streamIndex': streamIndex,
        'reason': 'play',
      })) as Map?;
      if (res != null && res['kind'] == 'media') {
        _sessionId = res['sessionId']?.toString();
        final rawStreams = ((res['streams'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => e.cast<String, Object?>())
            .toList();
        if (mounted) {
          setState(() => _streams = rawStreams);
        }
        _adapter ??= widget.adapterBuilder?.call() ??
            createPlatformVideoPlayerAdapter();
        await _adapter!.open(url: '${res['url']}');
      }
      final plugin = widget.state.plugins
          .where((p) => p.id == widget.pluginId)
          .firstOrNull;
      if (plugin?.hasMethod('live.getProgrammes') == true) {
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final epg = await widget.state.callPlugin(
          widget.pluginId,
          'live.getProgrammes',
          {'channelId': cid, 'from': now, 'to': now + 86400},
        );
        if (mounted) {
          setState(() {
            _programmes = ((epg as List?) ?? const [])
                .whereType<Map>()
                .map((e) => e.cast<String, Object?>())
                .toList();
          });
        }
      }
    } catch (err) {
      if (!mounted) return;
      setState(() => _error = err.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.sizeOf(context).width >= 900;
    final activeChannel = _channels
        .where((ch) => ch['id']?.toString() == _activeChannelId)
        .firstOrNull;
    final playerCore = _adapter == null
        ? null
        : OvpPlayerSurface(
            adapter: _adapter!,
            title: _activeChannelName,
            fullscreen: _fullscreen,
            tvMode: widget.state.isTvMode,
            controller: _playerController,
            streams: _streams,
            selectedStreamIndex: _selectedStreamIndex,
            onSelectStream: activeChannel == null
                ? null
                : (idx) => unawaited(
                      _playChannel(activeChannel, streamIndex: idx),
                    ),
            onToggleFullscreen: () => _setFullscreen(!_fullscreen),
            onBackFullscreen: () => _setFullscreen(false),
          );

    if (_fullscreen && playerCore != null) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) {
            if (_playerController.handleBackPress()) return;
            _setFullscreen(false);
          }
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: SizedBox.expand(child: playerCore),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: Text(_activeChannelName ?? '直播频道')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                if (playerCore != null)
                  isWide
                      ? ColoredBox(
                          color: Colors.black,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight: (MediaQuery.sizeOf(context).height *
                                      0.55)
                                  .clamp(240.0, 480.0),
                            ),
                            child: Center(
                              child: AspectRatio(
                                aspectRatio: 16 / 9,
                                child: playerCore,
                              ),
                            ),
                          ),
                        )
                      : AspectRatio(
                          aspectRatio: 16 / 9,
                          child: playerCore,
                        ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                if (_groups.isNotEmpty)
                  OvpFocusRegion(
                    memoryKey: 'ovp/live/groups',
                    debugLabel: 'live-groups',
                    child: SizedBox(
                      height: 46,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        children: [
                          for (final g in _groups)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: OvpFocusable(
                                borderRadius: 20,
                                focusScale: 1.04,
                                tapToSelect: false,
                                onSelect: () {
                                  setState(
                                    () => _groupId = g['id']?.toString(),
                                  );
                                  _loadChannels();
                                },
                                child: ChoiceChip(
                                  label: Text('${g['label']}'),
                                  selected: _groupId == g['id']?.toString(),
                                  onSelected: (_) {
                                    setState(
                                      () => _groupId = g['id']?.toString(),
                                    );
                                    _loadChannels();
                                  },
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                Expanded(
                  child: OvpFocusRegion(
                    memoryKey: 'ovp/live/channels',
                    debugLabel: 'live-channels',
                    child: ListView(
                      children: [
                        for (final ch in _channels)
                          OvpFocusable(
                            borderRadius: 12,
                            focusScale: 1.02,
                            tapToSelect: false,
                            onSelect: () => _playChannel(ch),
                            child: ListTile(
                              selected: _activeChannelId == ch['id']?.toString(),
                              leading: const Icon(Icons.live_tv),
                              title: Text('${ch['name']}'),
                              subtitle: ch['now'] != null
                                  ? Text('正在播出：${ch['now']}')
                                  : null,
                              onTap: () => _playChannel(ch),
                            ),
                          ),
                      if (_programmes.isNotEmpty) ...[
                        const Divider(),
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(
                            '节目单 (EPG)',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        for (final prog in _programmes)
                          ListTile(
                            dense: true,
                            leading: const Icon(Icons.schedule, size: 18),
                            title: Text('${prog['title']}'),
                            subtitle: prog['description'] != null
                                ? Text('${prog['description']}')
                                : null,
                          ),
                      ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
