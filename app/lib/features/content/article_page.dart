import 'package:material_ui/material_ui.dart';

import '../../state/app_state.dart';
import 'comments_panel.dart';

/// Safe whitelist HTML sanitizer for article text (strips `<script>`, `<iframe>`,
/// `<style>`, and inline `on*` event attributes without requiring a WebView).
String stripUnsafeHtmlToReadableText(String rawHtml) {
  var text = rawHtml
      .replaceAll(
        RegExp(r'<(script|style|iframe|object|embed)[^>]*>[\s\S]*?</\1>', caseSensitive: false),
        '',
      )
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</(p|div|li|h[1-6]|blockquote)>', caseSensitive: false), '\n\n')
      .replaceAll(RegExp(r'<li[^>]*>', caseSensitive: false), '• ')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"');
  return text.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

class ArticleListPage extends StatefulWidget {
  const ArticleListPage({
    super.key,
    required this.state,
    required this.pluginId,
  });

  final OvpAppState state;
  final String pluginId;

  @override
  State<ArticleListPage> createState() => _ArticleListPageState();
}

class _ArticleListPageState extends State<ArticleListPage> {
  List<Map<String, Object?>> _items = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final raw = (await widget.state.callPlugin(
        widget.pluginId,
        'articles.list',
      )) as Map?;
      if (!mounted) return;
      setState(() {
        _items = ((raw?['items'] as List?) ?? const [])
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('图文资讯')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(child: Text(_error!))
          : ListView.separated(
              itemCount: _items.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (context, idx) {
                final item = _items[idx];
                return ListTile(
                  leading: const Icon(Icons.article_outlined),
                  title: Text('${item['title'] ?? ''}'),
                  subtitle: item['summary'] != null
                      ? Text(
                          '${item['summary']}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        )
                      : null,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => ArticleDetailPage(
                        state: widget.state,
                        pluginId: widget.pluginId,
                        articleId: '${item['id']}',
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }
}

class ArticleDetailPage extends StatefulWidget {
  const ArticleDetailPage({
    super.key,
    required this.state,
    required this.pluginId,
    required this.articleId,
  });

  final OvpAppState state;
  final String pluginId;
  final String articleId;

  @override
  State<ArticleDetailPage> createState() => _ArticleDetailPageState();
}

class _ArticleDetailPageState extends State<ArticleDetailPage> {
  Map<String, Object?>? _detail;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final raw = (await widget.state.callPlugin(
        widget.pluginId,
        'articles.getDetail',
        {'id': widget.articleId},
      )) as Map?;
      if (!mounted) return;
      setState(() {
        _detail = raw?.cast<String, Object?>();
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

  @override
  Widget build(BuildContext context) {
    final title = _detail?['title']?.toString() ?? '图文详情';
    final bodyText = _detail?['contentText']?.toString() ??
        stripUnsafeHtmlToReadableText(_detail?['contentHtml']?.toString() ?? '');
    return Scaffold(
      appBar: AppBar(
        title: Text(title, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            icon: const Icon(Icons.comment_outlined),
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.65,
                child: CommentsPanel(
                  state: widget.state,
                  pluginId: widget.pluginId,
                  target: {
                    'kind': 'article',
                    'articleId': widget.articleId,
                  },
                ),
              ),
            ),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(child: Text(_error!))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(title, style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 12),
                SelectableText(
                  bodyText,
                  style: const TextStyle(height: 1.65, fontSize: 15),
                ),
              ],
            ),
    );
  }
}
