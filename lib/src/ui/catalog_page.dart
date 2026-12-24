import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';
import 'reader_page.dart';
import 'widgets.dart';

/// Why each starter-shelf book is worth having.
const featuredReasons = {
  'wikipedia_en_top':
      'The most-read Wikipedia articles. A good first download.',
  'wikipedia_en_all': 'All of English Wikipedia: nearly 7 million articles.',
  'wiktionary_en_all':
      'A dictionary and thesaurus with meanings, spellings and translations.',
  'mdwiki_en_all': 'A medical encyclopedia: illnesses, medicines, first aid.',
  'wikihow_en': 'Step-by-step guides for everyday tasks.',
  'wikivoyage_en_all': 'Travel guides for countries, cities and regions.',
  'ifixit_en_all': 'Repair guides for phones, computers, cars and appliances.',
  'superuser.com_en_all': 'Questions and answers about computers and software.',
  'wikibooks_en_all': 'Free textbooks and manuals on hundreds of subjects.',
  'devdocs_en_python': 'The Python documentation.',
  'freecodecamp_en_all': 'Programming lessons and exercises.',
  'phet_en_all': 'Interactive science and maths simulations.',
  'wikipedia_en_100': 'Wikipedia’s 100 most important articles. A small book to try Libstow with.',
};

const _categories = [
  '',
  'wikipedia',
  'wiktionary',
  'stack_exchange',
  'other',
  'wikibooks',
  'wikivoyage',
  'gutenberg',
  'iFixit',
  'ted',
  'phet',
  'wikiquote',
  'wikisource',
  'wikiversity',
  'vikidia',
];

/// Catalog books with the same name and language are one publication in
/// several sizes. Keeps the catalog's order.
List<List<CatalogBook>> groupPublications(List<CatalogBook> books) {
  final groups = <String, List<CatalogBook>>{};
  for (final b in books) {
    final key = b.name.isEmpty ? b.id : '${b.name}|${b.language}';
    groups.putIfAbsent(key, () => []).add(b);
  }
  return [
    for (final g in groups.values) g..sort((a, b) => a.size.compareTo(b.size)),
  ];
}

class CatalogPage extends StatefulWidget {
  const CatalogPage({super.key, required this.state});

  final AppState state;

  @override
  State<CatalogPage> createState() => _CatalogPageState();
}

class _CatalogPageState extends State<CatalogPage> {
  late final _query = TextEditingController(text: widget.state.catalog.query);
  DiskSpace? _space;

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    state.loadCatalogStart();
    api.diskSpace(path: state.settings.libraryDir).then((s) {
      if (mounted) setState(() => _space = s);
    });
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = state.catalog;
    final browsing = c.browsing;
    final books = browsing ? (c.featured ?? const <CatalogBook>[]) : c.results;
    final pubs = groupPublications(books);
    final languages = c.languages.isEmpty
        ? const [CatalogLanguage(code: 'eng', name: 'English', count: 0)]
        : c.languages;
    final drive = state.settings.libraryDir.length >= 2
        ? state.settings.libraryDir.substring(0, 2)
        : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Get books', style: theme.textTheme.headlineSmall),
                    Text(
                      'Free, open libraries from Kiwix, made to read without internet',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (_space != null && _space!.total > 0)
                Tooltip(
                  message:
                      'New books are saved in ${state.settings.libraryDir}',
                  child: Text(
                    '${formatSize(_space!.free)} free on $drive',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _query,
                  onSubmitted: (q) => state.searchCatalog(query: q),
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: 'Search the Kiwix library: medicine, cooking, Python, travel…',
                    prefixIcon: const Icon(Icons.travel_explore),
                    suffixIcon: c.query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear',
                            onPressed: () {
                              _query.clear();
                              state.searchCatalog(query: '');
                            },
                            icon: const Icon(Icons.close),
                          ),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 220,
                child: DropdownButtonFormField<String>(
                  initialValue: c.language,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Language',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: [
                    const DropdownMenuItem(
                      value: '',
                      child: Text('All languages'),
                    ),
                    for (final l in languages)
                      DropdownMenuItem(
                        value: l.code,
                        child: Text(
                          l.count > 0 ? '${l.name} (${l.count})' : l.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) {
                    c.language = v ?? '';
                    if (!c.browsing) state.searchCatalog();
                  },
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 6),
            children: [
              for (final cat in _categories)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(
                      cat.isEmpty ? 'Suggested' : (categoryNames[cat] ?? cat),
                    ),
                    selected:
                        c.category == cat &&
                        (cat.isNotEmpty || c.query.isEmpty),
                    onSelected: (_) {
                      if (cat.isEmpty) _query.clear();
                      state.searchCatalog(
                        category: cat,
                        query: cat.isEmpty ? '' : null,
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        if (c.loading && c.results.isEmpty)
          const LinearProgressIndicator(minHeight: 2),
        Expanded(child: _list(theme, browsing, pubs)),
      ],
    );
  }

  Widget _list(ThemeData theme, bool browsing, List<List<CatalogBook>> pubs) {
    final c = state.catalog;
    if (browsing && c.featured == null) {
      if (c.featuredError != null) {
        return EmptyNote(
          icon: Icons.wifi_off,
          title: 'The Kiwix library can’t be reached',
          text: c.featuredError!,
          action: OutlinedButton(
            onPressed: state.loadCatalogStart,
            child: const Text('Try again'),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }
    if (!browsing && c.error != null) {
      return EmptyNote(
        icon: Icons.wifi_off,
        title: 'Search failed',
        text: c.error!,
      );
    }
    if (!browsing && !c.loading && pubs.isEmpty) {
      return const EmptyNote(
        icon: Icons.search_off,
        title: 'No books found',
        text: 'Try other words, another language, or All languages.',
      );
    }
    final showMore = !browsing && c.results.length < c.total;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
      children: [
        if (browsing)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 0, 10),
            child: Text(
              'A starter shelf: what’s most useful to have without internet',
              style: theme.textTheme.titleMedium,
            ),
          )
        else if (c.total > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 0, 10),
            child: Text(
              '${c.total} ${c.total == 1 ? 'book' : 'books'}',
              style: theme.textTheme.titleMedium,
            ),
          ),
        for (final p in pubs) PublicationCard(state: state, versions: p),
        if (showMore)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Center(
              child: c.loading
                  ? const CircularProgressIndicator()
                  : OutlinedButton(
                      onPressed: () => state.searchCatalog(more: true),
                      child: const Text('Show more'),
                    ),
            ),
          ),
      ],
    );
  }
}

/// One publication with its sizes to choose from.
class PublicationCard extends StatelessWidget {
  const PublicationCard({
    super.key,
    required this.state,
    required this.versions,
  });

  final AppState state;
  final List<CatalogBook> versions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final first = versions.first;
    final reason = featuredReasons[first.name];
    final largest = versions.last;
    final meta = [
      languageName(first.language, state.catalog.languages),
      if (largest.articleCount > 0)
        '${formatCount(largest.articleCount)} articles',
      if (first.publisher.length > 1 && first.publisher != 'openZIM')
        first.publisher
      else if (first.author.length > 1)
        first.author,
      if (first.updated.isNotEmpty) formatMonth(first.updated),
    ].join(' · ');
    return Card.outlined(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BookIcon(url: first.iconUrl, size: 48),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(first.title, style: theme.textTheme.titleMedium),
                  const SizedBox(height: 2),
                  Text(
                    reason ?? first.summary,
                    style: theme.textTheme.bodyMedium,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    meta,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final v in versions)
                        _VersionButton(state: state, book: v),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VersionButton extends StatelessWidget {
  const _VersionButton({required this.state, required this.book});

  final AppState state;
  final CatalogBook book;

  @override
  Widget build(BuildContext context) {
    final have = state.inLibrary(book);
    final label = '${flavourLabel(book.flavour)} · ${formatSize(book.size)}';
    final help = flavourHelp(book.flavour);
    Widget button;
    if (have == null) {
      button = OutlinedButton.icon(
        onPressed: () async {
          if (await state.download(book)) {
            state.messages.add(
              'Downloading “${book.title}” (${formatSize(book.size)})',
            );
          }
        },
        icon: const Icon(Icons.download, size: 18),
        label: Text(label),
      );
    } else if (have.state == BookState.ready) {
      button = FilledButton.tonalIcon(
        onPressed: () => openReader(context, state, book.id),
        icon: const Icon(Icons.menu_book, size: 18),
        label: Text('${flavourLabel(book.flavour)} · Open'),
      );
    } else {
      final total = have.info.size.toInt();
      final pct = total > 0 ? (have.downloaded.toInt() * 100 ~/ total) : 0;
      final text = switch (have.state) {
        BookState.paused => 'Paused at $pct %',
        BookState.failed => 'Download failed',
        BookState.queued => 'Waiting to download',
        BookState.checking => 'Checking…',
        _ => 'Downloading $pct %',
      };
      button = OutlinedButton.icon(
        onPressed: () => state.setSection(Section.library),
        icon: const Icon(Icons.downloading, size: 18),
        label: Text('${flavourLabel(book.flavour)} · $text'),
      );
    }
    return help.isEmpty ? button : Tooltip(message: help, child: button);
  }
}
