import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';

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
  }

  AppSettings _with({
    String? libraryDir,
    int? parallel,
    bool? checkUpdates,
    bool? keepHistory,
  }) => AppSettings(
    libraryDir: libraryDir ?? s.libraryDir,
    parallelDownloads: parallel ?? s.parallelDownloads,
    checkUpdates: checkUpdates ?? s.checkUpdates,
    darkPages: s.darkPages,
    zoom: s.zoom,
    keepHistory: keepHistory ?? s.keepHistory,
  );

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

  String _appVersion() => '1.0';
}
