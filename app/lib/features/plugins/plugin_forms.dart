import 'package:material_ui/material_ui.dart';

/// Dynamic multi-step form renderer driving both `auth` login flows and `ui`
/// custom plugin actions across all 8 OVP field types.
class DynamicPluginForm extends StatefulWidget {
  const DynamicPluginForm({
    super.key,
    required this.form,
    required this.onSubmit,
    this.errorMessage,
  });

  final Map<String, Object?> form;
  final Future<void> Function(Map<String, String> values) onSubmit;
  final String? errorMessage;

  @override
  State<DynamicPluginForm> createState() => _DynamicPluginFormState();
}

class _DynamicPluginFormState extends State<DynamicPluginForm> {
  final Map<String, String> _values = {};
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _seedDefaults(widget.form);
  }

  @override
  void didUpdateWidget(covariant DynamicPluginForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.form != widget.form) {
      // Preserve previously entered values across multi-step `{ status: "next" }` transitions.
      _seedDefaults(widget.form);
    }
  }

  void _seedDefaults(Map<String, Object?> form) {
    final fields = ((form['fields'] as List?) ?? const []).whereType<Map>();
    for (final f in fields) {
      final key = f['key']?.toString() ?? '';
      if (key.isEmpty) continue;
      final val = f['value']?.toString();
      if (f['type'] == 'hidden' && val != null) {
        _values[key] = val;
      } else {
        _values.putIfAbsent(key, () => val ?? '');
      }
    }
  }

  bool get _canSubmit {
    final fields = ((widget.form['fields'] as List?) ?? const [])
        .whereType<Map>();
    for (final f in fields) {
      if (f['required'] == true) {
        final key = f['key']?.toString() ?? '';
        if ((_values[key] ?? '').trim().isEmpty) return false;
      }
    }
    return !_submitting;
  }

  @override
  Widget build(BuildContext context) {
    final fields = ((widget.form['fields'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.form['title'] != null)
          Text(
            '${widget.form['title']}',
            style: Theme.of(context).textTheme.titleSmall,
          ),
        if (widget.form['description'] != null)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            child: Text('${widget.form['description']}'),
          ),
        if (widget.errorMessage != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              widget.errorMessage!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        for (final f in fields) _buildField(f),
        const SizedBox(height: 10),
        FilledButton(
          onPressed: _canSubmit
              ? () async {
                  setState(() => _submitting = true);
                  try {
                    await widget.onSubmit(Map<String, String>.from(_values));
                  } finally {
                    if (mounted) setState(() => _submitting = false);
                  }
                }
              : null,
          child: Text('${widget.form['submitLabel'] ?? "提交"}'),
        ),
      ],
    );
  }

  Widget _buildField(Map f) {
    final type = f['type']?.toString() ?? 'text';
    final key = f['key']?.toString() ?? '';
    final label = f['label']?.toString() ?? key;
    final placeholder = f['placeholder']?.toString();

    if (type == 'hidden') return const SizedBox.shrink();

    if (type == 'select') {
      final options = ((f['options'] as List?) ?? const [])
          .whereType<Map>()
          .toList();
      final current = _values[key]?.isNotEmpty == true
          ? _values[key]
          : (options.isNotEmpty ? options.first['value']?.toString() : null);
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: DropdownButtonFormField<String>(
          initialValue: current,
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
            isDense: true,
          ),
          items: [
            for (final opt in options)
              DropdownMenuItem(
                value: opt['value']?.toString(),
                child: Text('${opt['label']}'),
              ),
          ],
          onChanged: (v) => setState(() => _values[key] = v ?? ''),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (type == 'captcha')
            Container(
              height: 44,
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              alignment: Alignment.centerLeft,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white24),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text('验证码图片（将通过所属插件媒体代理加载）'),
            ),
          TextFormField(
            initialValue: _values[key] ?? '',
            obscureText: type == 'password',
            keyboardType: switch (type) {
              'number' => TextInputType.number,
              'otp' => TextInputType.number,
              'email' => TextInputType.emailAddress,
              _ => TextInputType.text,
            },
            decoration: InputDecoration(
              labelText: label,
              hintText: placeholder,
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => setState(() => _values[key] = v),
          ),
        ],
      ),
    );
  }
}
