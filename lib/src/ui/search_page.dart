import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/types.dart';
import 'reader_page.dart';
import 'widgets.dart';

/// Results of a search across every book in the library.
class SearchPage extends StatelessWidget {
  const SearchPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (state.query.isEmpty) {
      return const EmptyNote(
        icon: Icons.search,
        title: 'Search every book at once',
        text:
            'Type in the search box on the left. Libstow looks for page titles '
            'and for pages that mention your words, in all your books.',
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
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  children: [
                    if (state.titleHits.isNotEmpty) ...[
                      _GroupHeader(title: 'Pages with this title'),
                      Card.outlined(
                        margin: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          children: [
                            for (final s in state.titleHits)
                              ListTile(
                                leading: _bookIcon(s.bookId),
                                title: Text(s.title),
                                subtitle: Text(s.bookTitle),
                                onTap: () => openReader(
                                  context,
                                  state,
                                  s.bookId,
                                  path: s.path,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    for (final g in state.groups)
                      if (g.total > 0 && !g.titlesOnly) _group(context, g),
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
                  onTap: () =>
                      openReader(context, state, g.bookId, path: h.path),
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
