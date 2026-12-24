import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';
import 'reader_page.dart';
import 'widgets.dart';

/// Bookmarks (history = false) or pages read (history = true).
class SavedPagesPage extends StatefulWidget {
  const SavedPagesPage({super.key, required this.state, required this.history});

  final AppState state;
  final bool history;

  @override
  State<SavedPagesPage> createState() => _SavedPagesPageState();
}

class _SavedPagesPageState extends State<SavedPagesPage> {
  List<SavedPage>? _pages;
  String _filter = '';

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    state.savedChanged.addListener(_load);
    _load();
  }

  @override
  void didUpdateWidget(SavedPagesPage old) {
    super.didUpdateWidget(old);
    if (old.history != widget.history) {
      _pages = null;
      _load();
    }
  }

  @override
  void dispose() {
    state.savedChanged.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final pages = widget.history
          ? await api.history(limit: 1000)
          : await api.bookmarks();
      if (mounted) setState(() => _pages = pages);
    } catch (_) {
      if (mounted) setState(() => _pages = []);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final h = widget.history;
    final all = _pages;
    final f = _filter.toLowerCase();
    final pages = all
        ?.where(
          (p) =>
              f.isEmpty ||
              p.title.toLowerCase().contains(f) ||
              p.bookTitle.toLowerCase().contains(f),
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  h ? 'History' : 'Bookmarks',
                  style: theme.textTheme.headlineSmall,
                ),
              ),
              if (all != null && all.isNotEmpty)
                SizedBox(
                  width: 260,
                  child: TextField(
                    onChanged: (v) => setState(() => _filter = v),
                    decoration: InputDecoration(
                      hintText: h ? 'Filter history' : 'Filter bookmarks',
                      prefixIcon: const Icon(Icons.filter_list),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
              if (h && all != null && all.isNotEmpty) ...[
                const SizedBox(width: 8),
                TextButton.icon(
                  onPressed: () async {
                    await api.clearHistory();
                    _load();
                  },
                  icon: const Icon(Icons.delete_sweep_outlined),
                  label: const Text('Clear history'),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: pages == null
              ? const Center(child: CircularProgressIndicator())
              : all!.isEmpty
              ? EmptyNote(
                  icon: h ? Icons.history : Icons.bookmark_border,
                  title: h ? 'No pages read yet' : 'No bookmarks yet',
                  text: h
                      ? (state.settings.keepHistory
                            ? 'Pages you read are listed here.'
                            : 'History is turned off in Settings.')
                      : 'Click the bookmark button while reading (or press Ctrl+D) to keep a page here.',
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  itemCount: pages.length,
                  itemBuilder: (context, i) {
                    final p = pages[i];
                    final b = state.bookById(p.bookId);
                    final showDay =
                        h &&
                        (i == 0 ||
                            _day(pages[i - 1].at.toInt()) !=
                                _day(p.at.toInt()));
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (showDay)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(8, 12, 8, 4),
                            child: Text(
                              _dayLabel(p.at.toInt()),
                              style: theme.textTheme.titleSmall,
                            ),
                          ),
                        ListTile(
                          leading: BookIcon(
                            file: b?.iconPath ?? '',
                            url: b?.info.iconUrl ?? '',
                            size: 32,
                          ),
                          title: Text(
                            p.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            h
                                ? p.bookTitle
                                : '${p.bookTitle} · ${formatWhen(p.at.toInt())}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (h)
                                Text(
                                  formatTime(p.at.toInt()),
                                  style: theme.textTheme.labelSmall,
                                ),
                              IconButton(
                                tooltip: h
                                    ? 'Remove from history'
                                    : 'Remove bookmark',
                                onPressed: () async {
                                  if (h) {
                                    await api.removeHistoryEntry(id: p.id);
                                  } else {
                                    await api.removeBookmark(
                                      bookId: p.bookId,
                                      path: p.path,
                                    );
                                  }
                                  _load();
                                },
                                icon: const Icon(Icons.close, size: 18),
                              ),
                            ],
                          ),
                          enabled: b != null && b.state == BookState.ready,
                          onTap: () => openReader(
                            context,
                            state,
                            p.bookId,
                            path: p.path,
                          ),
                        ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  static int _day(int millis) {
    final t = DateTime.fromMillisecondsSinceEpoch(millis);
    return t.year * 10000 + t.month * 100 + t.day;
  }

  static String _dayLabel(int millis) {
    final w = formatWhen(millis);
    if (w.startsWith('Today')) return 'Today';
    if (w.startsWith('Yesterday')) return 'Yesterday';
    return w;
  }
}
