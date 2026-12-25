import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/types.dart';
import 'reader_page.dart';
import 'widgets.dart';

/// Results of a search across every book in the library.
class SearchPage extends StatelessWidget {
  const SearchPage({super.key, required this.state, required this.onSearch});

  final AppState state;

  /// Search for these words, as if typed in the search box.
  final void Function(String) onSearch;

  void _open(BuildContext context, String bookId, String path) {
    state.rememberSearch();
    openReader(context, state, bookId, path: path);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (state.query.isEmpty) {
      return EmptyNote(
        icon: Icons.search,
        title: 'Search every book at once',
        text:
            'Type in the search box on the left. Libstow looks for page titles '
            'and for pages that mention your words, in all your books.',
        action: state.recentSearches.isEmpty
            ? null
            : Column(
                children: [
                  Text('Recent searches', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      for (final q in state.recentSearches)
                        ActionChip(
                          avatar: const Icon(Icons.history, size: 16),
                          label: Text(q),
                          onPressed: () => onSearch(q),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  TextButton(
                    onPressed: state.clearRecentSearches,
                    child: const Text('Clear recent searches'),
                  ),
                ],
              ),
      );
    }
    if (state.readyBooks.isEmpty) {
      return EmptyNote(
        icon: Icons.local_library_outlined,
        title: 'No books to search yet',
        text:
            'Download a book first; then it can be searched without internet.',
        action: FilledButton(
          onPressed: () => state.setSection(Section.catalog),
          child: const Text('Get books'),
        ),
      );
    }
    final nothing =
        !state.searching &&
        state.titleHits.isEmpty &&
        state.groups.every((g) => g.total == 0);
    final filter = state.searchFilter;
    final found = state.groups
        .where((g) => g.total > 0 && !g.titlesOnly)
        .toList();
    final titleHits = state.titleHits
        .where((s) => filter.isEmpty || s.bookId == filter)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 8),
          child: Text(
            'Results for “${state.query}”',
            style: theme.textTheme.headlineSmall,
          ),
        ),
        if (found.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  label: const Text('All books'),
                  selected: filter.isEmpty,
                  onSelected: (_) => state.filterSearch(''),
                ),
                for (final g in found)
                  ChoiceChip(
                    label: Text('${g.bookTitle} (${formatCount(g.total)})'),
                    selected: filter == g.bookId,
                    onSelected: (_) => state.filterSearch(g.bookId),
                  ),
              ],
            ),
          ),
        if (state.searching) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: state.searchError != null
              ? EmptyNote(
                  icon: Icons.error_outline,
                  title: 'Search failed',
                  text: state.searchError!,
                )
              : nothing
              ? EmptyNote(
                  icon: Icons.search_off,
                  title: 'Nothing found',
                  text:
                      'None of your ${state.readyBooks.length} books mention '
                      '“${state.query}”. Try fewer or other words.',
                  action: state.didYouMean.isEmpty
                      ? null
                      : FilledButton.tonalIcon(
                          onPressed: () => onSearch(state.didYouMean),
                          icon: const Icon(Icons.spellcheck),
                          label: Text('Did you mean “${state.didYouMean}”?'),
                        ),
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  children: [
                    if (titleHits.isNotEmpty) ...[
                      _GroupHeader(title: 'Pages with this title'),
                      Card.outlined(
                        margin: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          children: [
                            for (final s in titleHits)
                              ListTile(
                                leading: _bookIcon(s.bookId),
                                title: Text(s.title),
                                subtitle: Text(s.bookTitle),
                                onTap: () => _open(context, s.bookId, s.path),
                              ),
                          ],
                        ),
                      ),
                    ],
                    for (final g in found)
                      if (filter.isEmpty || g.bookId == filter)
                        _group(context, g),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _bookIcon(String bookId) {
    final b = state.bookById(bookId);
    return BookIcon(
      file: b?.iconPath ?? '',
      url: b?.info.iconUrl ?? '',
      size: 32,
    );
  }

  Widget _group(BuildContext context, SearchGroup g) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _GroupHeader(
          title: g.bookTitle,
          subtitle:
              '${formatCount(g.total)} ${g.total == 1 ? 'page mentions' : 'pages mention'} it',
          leading: _bookIcon(g.bookId),
        ),
        Card.outlined(
          margin: const EdgeInsets.only(bottom: 16),
          child: Column(
            children: [
              for (final h in g.hits)
                ListTile(
                  title: Text(h.title),
                  subtitle: snippetText(
                    context,
                    h.snippet,
                    maxLines: 2,
                    style: theme.textTheme.bodySmall,
                  ),
                  onTap: () => _open(context, g.bookId, h.path),
                ),
              if (g.hits.length < g.total)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextButton(
                    onPressed: () => state.moreResults(g),
                    child: Text('More from ${g.bookTitle}'),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({required this.title, this.subtitle, this.leading});

  final String title;
  final String? subtitle;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
      child: Row(
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: 10)],
          Text(title, style: theme.textTheme.titleMedium),
          if (subtitle != null) ...[
            const SizedBox(width: 10),
            Text(
              subtitle!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
