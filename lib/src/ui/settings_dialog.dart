import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';
import 'widgets.dart';

Future<void> showSettings(BuildContext context, AppState state) {
  return showDialog(
    context: context,
    builder: (_) => _SettingsDialog(state: state),
  );
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.state});

  final AppState state;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  late AppSettings s = widget.state.settings;
  String _version = '';
  String _data = '';

  @override
  void initState() {
    super.initState();
    api.readerVersion().then((v) => setState(() => _version = v));
    api.dataDir().then((v) => setState(() => _data = v));
    widget.state.loadAi().then((_) {
      if (mounted) setState(() {});
    });
  }

  AppSettings _with({
    String? libraryDir,
    int? parallel,
    bool? checkUpdates,
    bool? keepHistory,
    String? aiModel,
    bool? darkPages,
    double? zoom,
    int? speedLimit,
  }) => s.copyWith(
    libraryDir: libraryDir,
    parallelDownloads: parallel,
    checkUpdates: checkUpdates,
    keepHistory: keepHistory,
    aiModel: aiModel,
    darkPages: darkPages,
    zoom: zoom,
    speedLimit: speedLimit,
  );

  static const _limits = <int, String>{
    0: 'No limit',
    5000000: '5 MB/s',
    2000000: '2 MB/s',
    1000000: '1 MB/s',
    500000: '500 KB/s',
    250000: '250 KB/s',
  };

  static const _zooms = [0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('Settings'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Library folder', style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              Text(
                'New books are saved here. Books already downloaded stay where they are. '
                'An external drive works too.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      s.libraryDir,
                      style: theme.textTheme.bodyMedium,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: () async {
                      final dir = await api.chooseFolder(current: s.libraryDir);
                      if (dir != null) {
                        setState(() => s = _with(libraryDir: dir));
                      }
                    },
                    child: const Text('Change…'),
                  ),
                ],
              ),
              const Divider(height: 32),
              Row(
                children: [
                  const Expanded(child: Text('Downloads at the same time')),
                  DropdownButton<int>(
                    value: s.parallelDownloads,
                    items: [
                      for (final n in [1, 2, 3, 4])
                        DropdownMenuItem(value: n, child: Text('$n')),
                    ],
                    onChanged: (v) => setState(() => s = _with(parallel: v)),
                  ),
                ],
              ),
              Row(
                children: [
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Download speed limit'),
                        Text(
                          'Leaves room for other things on the internet. Applies to all downloads together.',
                          style: TextStyle(fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  DropdownButton<int>(
                    value: _limits.containsKey(s.speedLimit) ? s.speedLimit : 0,
                    items: [
                      for (final e in _limits.entries)
                        DropdownMenuItem(value: e.key, child: Text(e.value)),
                    ],
                    onChanged: (v) => setState(() => s = _with(speedLimit: v)),
                  ),
                ],
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: s.checkUpdates,
                onChanged: (v) => setState(() => s = _with(checkUpdates: v)),
                title: const Text('Look for newer versions of books'),
                subtitle: const Text(
                  'Once a day, when connected. Nothing downloads without asking.',
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: s.keepHistory,
                onChanged: (v) => setState(() => s = _with(keepHistory: v)),
                title: const Text('Keep a history of pages read'),
                subtitle: const Text(
                  'Turning this off also clears the history.',
                ),
              ),
              const Divider(height: 32),
              Text('Reading', style: theme.textTheme.titleSmall),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: s.darkPages,
                onChanged: (v) => setState(() => s = _with(darkPages: v)),
                title: const Text('Dark pages'),
                subtitle: const Text(
                  'Light text on a dark background. Pictures keep their colours.',
                ),
              ),
              Row(
                children: [
                  const Expanded(child: Text('Text size of pages')),
                  DropdownButton<double>(
                    value: _zooms.reduce(
                      (a, b) =>
                          (a - s.zoom).abs() <= (b - s.zoom).abs() ? a : b,
                    ),
                    items: [
                      for (final z in _zooms)
                        DropdownMenuItem(
                          value: z,
                          child: Text('${(z * 100).round()} %'),
                        ),
                    ],
                    onChanged: (v) => setState(() => s = _with(zoom: v)),
                  ),
                ],
              ),
              const Divider(height: 32),
              ..._aiSection(theme),
              const Divider(height: 32),
              Text(
                'Libstow ${_appVersion()} · reads ZIM files with kiwix-tools $_version '
                '(GPL-3.0). Books come from the Kiwix library (library.kiwix.org).',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 4),
              SelectableText(
                'App data: $_data',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () async {
            await widget.state.saveSettings(s);
            if (context.mounted) Navigator.pop(context);
          },
          child: const Text('Save'),
        ),
      ],
    );
  }

  String _appVersion() => '1.2';

  List<Widget> _aiSection(ThemeData theme) {
    final ai = widget.state.ai;
    if (ai == null) return [];
    final installed = ai.models.where((m) => m.installed).toList();
    return [
      Text('Ask your library', style: theme.textTheme.titleSmall),
      const SizedBox(height: 4),
      Text(
        installed.isEmpty
            ? 'The AI isn\'t downloaded. Open “Ask your library” to set it up.'
            : 'The AI that writes answers. Runs on this PC with llama.cpp ${ai.engineVersion}.',
        style: theme.textTheme.bodySmall,
      ),
      for (final m in ai.models.where((m) => m.installed))
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            s.aiModel == m.key
                ? Icons.radio_button_checked
                : Icons.radio_button_off,
            color: s.aiModel == m.key ? theme.colorScheme.primary : null,
          ),
          title: Text(m.name),
          subtitle: Text('${formatSize(m.size)} · ${m.description}'),
          onTap: () => setState(() => s = _with(aiModel: m.key)),
          trailing: IconButton(
            tooltip: 'Delete this AI model',
            icon: const Icon(Icons.delete_outline),
            onPressed: () async {
              await widget.state.removeAiModel(m.key);
              if (!mounted) return;
              // Don't keep choosing a model that's gone.
              final left =
                  widget.state.ai?.models.where((x) => x.installed).toList() ??
                  [];
              setState(() {
                if (s.aiModel == m.key && left.isNotEmpty) {
                  s = _with(aiModel: left.first.key);
                }
              });
            },
          ),
        ),
      for (final m in ai.models.where(
        (m) => !m.installed && installed.isNotEmpty,
      ))
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.download_outlined),
          title: Text(m.name),
          subtitle: Text('${formatSize(m.size)} download · ${m.description}'),
          onTap: widget.state.aiInstalling != null
              ? null
              : () {
                  widget.state.installAi(m.key);
                  widget.state.setSection(Section.ask);
                  Navigator.pop(context);
                },
        ),
    ];
  }
}
