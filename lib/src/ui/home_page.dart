import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import 'ask_page.dart';
import 'catalog_page.dart';
import 'library_page.dart';
import 'saved_pages.dart';
import 'search_page.dart';
import 'settings_dialog.dart';
import 'widgets.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.state});

  final AppState state;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _search = TextEditingController();
  Timer? _debounce;
  StreamSubscription<String>? _messages;

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    _messages = state.messages.stream.listen((m) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(m)));
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _messages?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onSearch(String q) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () => state.search(q));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final theme = Theme.of(context);
        return Scaffold(
          body: Row(
            children: [
              SizedBox(width: 250, child: _sidebar(theme)),
              VerticalDivider(
                width: 1,
                color: theme.colorScheme.outlineVariant,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!state.readerReady) _setupBanner(theme),
                    Expanded(child: _content()),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _content() {
    return switch (state.section) {
      Section.library => LibraryPage(state: state),
      Section.ask => AskPage(state: state),
      Section.catalog => CatalogPage(state: state),
      Section.bookmarks => SavedPagesPage(state: state, history: false),
      Section.history => SavedPagesPage(state: state, history: true),
      Section.search => SearchPage(state: state),
    };
  }

  Widget _sidebar(ThemeData theme) {
    final downloading = state.downloading.length;
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 16, 14),
            child: Row(
              children: [
                Icon(Icons.auto_stories, color: theme.colorScheme.primary),
                const SizedBox(width: 10),
                Text('Libstow', style: theme.textTheme.titleLarge),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: TextField(
              controller: _search,
              onChanged: _onSearch,
              onSubmitted: (q) {
                _debounce?.cancel();
                state.search(q);
              },
              onTap: () {
                if (_search.text.isNotEmpty) state.setSection(Section.search);
              },
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Search all books',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Clear',
                        onPressed: () {
                          _search.clear();
                          state.search('');
                          state.setSection(Section.library);
                        },
                        icon: const Icon(Icons.close, size: 18),
                      ),
                isDense: true,
                border: const OutlineInputBorder(),
              ),
            ),
          ),
          const SizedBox(height: 12),
          _nav(
            Section.library,
            Icons.local_library_outlined,
            Icons.local_library,
            'Library',
            badge: downloading > 0
                ? '$downloading ↓'
                : state.readyBooks.isEmpty
                ? null
                : '${state.readyBooks.length}',
          ),
          _nav(
            Section.ask,
            Icons.auto_awesome_outlined,
            Icons.auto_awesome,
            'Ask your library',
          ),
          _nav(
            Section.catalog,
            Icons.travel_explore_outlined,
            Icons.travel_explore,
            'Get books',
          ),
          _nav(
            Section.bookmarks,
            Icons.bookmark_border,
            Icons.bookmark,
            'Bookmarks',
          ),
          _nav(Section.history, Icons.history, Icons.history, 'History'),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
            child: ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: const Text('Settings'),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(28),
              ),
              onTap: () => showSettings(context, state),
            ),
          ),
        ],
      ),
    );
  }

  Widget _nav(
    Section s,
    IconData icon,
    IconData selectedIcon,
    String label, {
    String? badge,
  }) {
    final selected = state.section == s;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: ListTile(
        selected: selected,
        selectedTileColor: theme.colorScheme.secondaryContainer,
        selectedColor: theme.colorScheme.onSecondaryContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        leading: Icon(selected ? selectedIcon : icon),
        title: Text(label),
        trailing: badge == null
            ? null
            : Text(badge, style: theme.textTheme.labelMedium),
        onTap: () => state.setSection(s),
      ),
    );
  }

  Widget _setupBanner(ThemeData theme) {
    final p = state.installing;
    final error = state.installError;
    return Material(
      color: error != null
          ? theme.colorScheme.errorContainer
          : theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 16, 12),
        child: Row(
          children: [
            Icon(
              error != null
                  ? Icons.error_outline
                  : Icons.download_for_offline_outlined,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    error != null ? 'The reader couldn’t be installed' : 'Getting the reader ready (a one-time 18 MB download)…',
                    style: theme.textTheme.titleSmall,
                  ),
                  if (error != null)
                    Text(error, style: theme.textTheme.bodySmall)
                  else if (p != null) ...[
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: p.total > 0 ? p.downloaded / p.total : null,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      p.stage == 'installing'
                          ? 'Installing…'
                          : '${formatSize(p.downloaded)} of ${formatSize(p.total)}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
            if (error != null)
              FilledButton(
                onPressed: state.installReader,
                child: const Text('Try again'),
              ),
          ],
        ),
      ),
    );
  }
}
