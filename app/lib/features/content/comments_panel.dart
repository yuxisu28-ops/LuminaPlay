import 'package:material_ui/material_ui.dart';

import '../../state/app_state.dart';

class CommentsPanel extends StatefulWidget {
  const CommentsPanel({
    super.key,
    required this.state,
    required this.pluginId,
    required this.target,
  });

  final OvpAppState state;
  final String pluginId;
  final Map<String, Object?> target;

  @override
  State<CommentsPanel> createState() => _CommentsPanelState();
}

class _CommentsPanelState extends State<CommentsPanel> {
  final _draftController = TextEditingController();
  List<Map<String, Object?>> _comments = [];
  bool _loading = true;
  bool _sending = false;
  String? _error;

  InstalledPluginVm? get _plugin => widget.state.plugins
      .where((p) => p.id == widget.pluginId)
      .firstOrNull;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _draftController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_plugin?.hasMethod('comments.list') != true) {
      setState(() => _loading = false);
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final raw = (await widget.state.callPlugin(
        widget.pluginId,
        'comments.list',
        {'target': widget.target},
      )) as Map?;
      if (!mounted) return;
      setState(() {
        _comments = ((raw?['items'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => e.cast<String, Object?>())
            .toList();
        _loading = false;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = err.toString();
        _loading = false;
      });
    }
  }

  Future<void> _send() async {
    final text = _draftController.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final res = await widget.state.callPlugin(
        widget.pluginId,
        'comments.send',
        {'target': widget.target, 'text': text},
      );
      if (!mounted) return;
      _draftController.clear();
      if (res is Map) {
        setState(() {
          _comments.insert(0, res.cast<String, Object?>());
          _sending = false;
        });
      } else {
        setState(() => _sending = false);
        await _load();
      }
    } catch (err) {
      // Preserve draft on failure so users never lose typed text.
      if (!mounted) return;
      setState(() {
        _error = err.toString();
        _sending = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final canList = _plugin?.hasMethod('comments.list') == true;
    final canSend = _plugin?.hasMethod('comments.send') == true;
    final canLike = _plugin?.hasMethod('comments.like') == true;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Text('评论', style: Theme.of(context).textTheme.titleMedium),
              const Spacer(),
              IconButton(onPressed: _load, icon: const Icon(Icons.refresh)),
            ],
          ),
        ),
        const Divider(height: 1),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        Expanded(
          child: !canList
              ? const Center(child: Text('当前插件未实现评论能力'))
              : _loading
              ? const Center(child: CircularProgressIndicator())
              : _comments.isEmpty
              ? const Center(child: Text('暂无评论'))
              : ListView.builder(
                  itemCount: _comments.length,
                  itemBuilder: (context, idx) {
                    final c = _comments[idx];
                    final author =
                        ((c['author'] as Map?)?['name'] ?? '匿名').toString();
                    return ListTile(
                      title: Text(author),
                      subtitle: Text('${c['text'] ?? ''}'),
                      trailing: canLike
                          ? IconButton(
                              icon: Icon(
                                c['liked'] == true
                                    ? Icons.thumb_up
                                    : Icons.thumb_up_outlined,
                                size: 18,
                              ),
                              onPressed: () async {
                                await widget.state.callPlugin(
                                  widget.pluginId,
                                  'comments.like',
                                  {
                                    'commentId': '${c['id']}',
                                    'on': c['liked'] != true,
                                  },
                                );
                                await _load();
                              },
                            )
                          : null,
                    );
                  },
                ),
        ),
        if (canSend)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _draftController,
                    decoration: const InputDecoration(
                      hintText: '发表评论（失败会保留草稿）...',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _sending ? null : _send,
                  child: const Text('发送'),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
