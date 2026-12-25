import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';
import 'reader_page.dart';
import 'share_dialog.dart';
import 'widgets.dart';

class LibraryPage extends StatelessWidget {
  const LibraryPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ready =
        state.books
            .where(
              (b) => b.state == BookState.ready || b.state == BookState.missing,
            )
            .toList()
          ..sort((a, b) {
            // Recently opened first, then newest.
            final o = b.lastOpened.compareTo(a.lastOpened);
            return o != 0 ? o : b.addedAt.compareTo(a.addedAt);
          });
    final active = state.downloading;
    final updates = state.updateCount;
    final space = state.space;
    final lowSpace =
        space != null && space.total > 0 && space.free < 2000000000;
    final recent = state.continueReading;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Library', style: theme.textTheme.headlineSmall),
                    Text(
                      ready.isEmpty
                          ? 'Books you download or add are kept here and work without internet'
                          : '${ready.length} ${ready.length == 1 ? 'book' : 'books'} · '
                                '${formatSize(ready.fold<int>(0, (s, b) => s + b.info.size.toInt()))} · '
                                'all of it works without internet'
                                '${space != null && space.total > 0 ? ' · ${formatSize(space.free)} free for more' : ''}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (ready.isNotEmpty)
                IconButton(
                  tooltip: 'Share on your Wi-Fi (phones and tablets)',
                  onPressed: state.readerReady
                      ? () => showShareDialog(context, state)
                      : null,
                  icon: Icon(
                    Icons.wifi_tethering,
                    color: (state.share?.sharing ?? false)
                        ? theme.colorScheme.primary
                        : null,
                  ),
                ),
              if (ready.isNotEmpty)
                IconButton(
                  tooltip: 'Look for newer versions',
                  onPressed: state.readerReady ? state.checkUpdates : null,
                  icon: const Icon(Icons.update),
                ),
              const SizedBox(width: 4),
              OutlinedButton.icon(
                onPressed: state.readerReady ? state.addFiles : null,
                icon: const Icon(Icons.file_open_outlined),
                label: const Text('Add ZIM files'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: () => state.setSection(Section.catalog),
                icon: const Icon(Icons.add),
                label: const Text('Get books'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ready.isEmpty && active.isEmpty
              ? EmptyNote(
                  icon: Icons.local_library_outlined,
                  title: 'Your offline library is empty',
                  text:
                      'Download Wikipedia, dictionaries, medical and repair guides, '
                      'programming documentation and more. Everything opens and '
                      'searches without an internet connection.',
                  action: FilledButton.icon(
                    onPressed: () => state.setSection(Section.catalog),
                    icon: const Icon(Icons.travel_explore),
                    label: const Text('Find books to download'),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  children: [
                    if (lowSpace)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Card.filled(
                          color: theme.colorScheme.errorContainer,
                          child: ListTile(
                            leading: const Icon(Icons.storage),
                            title: Text(
                              'Only ${formatSize(space.free)} free where books are saved',
                            ),
                            subtitle: const Text(
                              'Remove books you no longer need (⋮ › Remove…, with “Also delete the file”), '
                              'or choose a folder on another drive in Settings. A “mini” or '
                              '“no pictures” edition of a book is much smaller.',
                            ),
                          ),
                        ),
                      ),
                    if (recent.isNotEmpty) ...[
                      const _Header(title: 'Continue reading'),
                      LayoutBuilder(
                        builder: (context, c) {
                          final columns = (c.maxWidth / 300).floor().clamp(
                            1,
                            4,
                          );
                          final width =
                              (c.maxWidth - (columns - 1) * 12) / columns;
                          return Wrap(
                            spacing: 12,
                            runSpacing: 12,
                            children: [
                              for (final p in recent.take(columns))
                                SizedBox(
                                  width: width,
                                  child: _ContinueCard(state: state, page: p),
                                ),
                            ],
                          );
                        },
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (active.isNotEmpty) ...[
                      _Header(
                        title: 'Downloading',
                        trailing:
                            active.any(
                              (b) =>
                                  b.state == BookState.downloading ||
                                  b.state == BookState.queued,
                            )
                            ? TextButton.icon(
                                onPressed: state.pauseAll,
                                icon: const Icon(Icons.pause, size: 18),
                                label: const Text('Pause all'),
                              )
                            : TextButton.icon(
                                onPressed: state.resumeAll,
                                icon: const Icon(Icons.play_arrow, size: 18),
                                label: const Text('Resume all'),
                              ),
                      ),
                      for (final b in active)
                        DownloadTile(state: state, book: b),
                      const SizedBox(height: 12),
                    ],
                    if (updates > 0)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Card.filled(
                          color: theme.colorScheme.tertiaryContainer,
                          child: ListTile(
                            leading: const Icon(Icons.new_releases_outlined),
                            title: Text(
                              updates == 1
                                  ? 'A newer version of one book is available'
                                  : 'Newer versions of $updates books are available',
                            ),
                            subtitle: const Text(
                              'Updating downloads the new version, then removes the old one. '
                              'Bookmarks and history move over.',
                            ),
                          ),
                        ),
                      ),
                    if (ready.isNotEmpty &&
                        (active.isNotEmpty || recent.isNotEmpty))
                      const _Header(title: 'Your books'),
                    LayoutBuilder(
                      builder: (context, c) {
                        final columns = (c.maxWidth / 420).floor().clamp(1, 4);
                        final width =
                            (c.maxWidth - (columns - 1) * 12) / columns;
                        return Wrap(
                          spacing: 12,
                          runSpacing: 12,
                          children: [
                            for (final b in ready)
                              SizedBox(
                                width: width,
                                child: BookCard(state: state, book: b),
                              ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}

/// The page last read in a book, to carry on from.
class _ContinueCard extends StatelessWidget {
  const _ContinueCard({required this.state, required this.page});

  final AppState state;
  final SavedPage page;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final b = state.bookById(page.bookId);
    return Card.filled(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.6),
      child: Semantics(
        button: true,
        label: 'Continue reading ${page.title}',
        child: InkWell(
          onTap: () => openReader(context, state, page.bookId, path: page.path),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                BookIcon(
                  file: b?.iconPath ?? '',
                  url: b?.info.iconUrl ?? '',
                  size: 36,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        page.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall,
                      ),
                      Text(
                        '${page.bookTitle} · ${formatWhen(page.at.toInt())}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.play_arrow, color: theme.colorScheme.primary),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.title, this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 0, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(title, style: Theme.of(context).textTheme.titleMedium),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

String bookMeta(Book b, [List<CatalogLanguage> langs = const []]) {
  final i = b.info;
  return [
    if (i.language.isNotEmpty) languageName(i.language, langs),
    if (i.articleCount > 0) '${formatCount(i.articleCount)} articles',
    formatSize(i.size),
    if (i.updated.isNotEmpty) formatMonth(i.updated),
  ].join(' · ');
}

class BookCard extends StatelessWidget {
  const BookCard({super.key, required this.state, required this.book});

  final AppState state;
  final Book book;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final b = book;
    final missing = b.state == BookState.missing;
    return Card.outlined(
      clipBehavior: Clip.antiAlias,
      margin: EdgeInsets.zero,
      child: Semantics(
        button: !missing,
        label: b.info.title,
        child: InkWell(
          onTap: missing ? null : () => openReader(context, state, b.info.id),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 4, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Opacity(
                  opacity: missing ? 0.4 : 1,
                  child: BookIcon(
                    file: b.iconPath,
                    url: b.info.iconUrl,
                    size: 52,
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        b.info.title,
                        style: theme.textTheme.titleMedium,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        b.info.summary.isEmpty ? ' ' : b.info.summary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        bookMeta(b, state.catalog.languages),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      if (missing)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            'The file was moved or deleted',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: theme.colorScheme.error,
                            ),
                          ),
                        ),
                      if (b.update != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: FilledButton.tonalIcon(
                            onPressed: () => state.update(b.info.id),
                            icon: const Icon(Icons.update, size: 18),
                            label: Text(
                              'Update to ${formatMonth(b.update!.updated)} · ${formatSize(b.update!.size)}',
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                _BookMenu(state: state, book: b),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BookMenu extends StatelessWidget {
  const _BookMenu({required this.state, required this.book});

  final AppState state;
  final Book book;

  @override
  Widget build(BuildContext context) {
    final b = book;
    final missing = b.state == BookState.missing;
    return PopupMenuButton<String>(
      tooltip: 'More',
      onSelected: (v) async {
        switch (v) {
          case 'open':
            openReader(context, state, b.info.id);
          case 'random':
            openReader(context, state, b.info.id, random: true);
          case 'update':
            state.update(b.info.id);
          case 'folder':
            api.showInFolder(path: b.path);
          case 'retry':
            await api.refreshLibrary();
            await state.refresh();
          case 'download':
            state.resume(b.info.id);
          case 'remove':
            await confirmRemove(context, state, b);
        }
      },
      itemBuilder: (_) => [
        if (!missing) ...[
          const PopupMenuItem(
            value: 'open',
            child: ListTile(
              leading: Icon(Icons.menu_book_outlined),
              title: Text('Open'),
            ),
          ),
          const PopupMenuItem(
            value: 'random',
            child: ListTile(
              leading: Icon(Icons.casino_outlined),
              title: Text('A random page'),
            ),
          ),
        ],
        if (b.update != null)
          const PopupMenuItem(
            value: 'update',
            child: ListTile(
              leading: Icon(Icons.update),
              title: Text('Update to the newer version'),
            ),
          ),
        if (missing) ...[
          const PopupMenuItem(
            value: 'retry',
            child: ListTile(
              leading: Icon(Icons.refresh),
              title: Text('Look for the file again'),
            ),
          ),
          if (!b.local)
            const PopupMenuItem(
              value: 'download',
              child: ListTile(
                leading: Icon(Icons.download),
                title: Text('Download it again'),
              ),
            ),
        ],
        const PopupMenuItem(
          value: 'folder',
          child: ListTile(
            leading: Icon(Icons.folder_open_outlined),
            title: Text('Show the file'),
          ),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: 'remove',
          child: ListTile(
            leading: Icon(Icons.delete_outline),
            title: Text('Remove…'),
          ),
        ),
      ],
    );
  }
}

Future<void> confirmRemove(BuildContext context, AppState state, Book b) async {
  var deleteFile = !b.local;
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text('Remove “${b.info.title}”?'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Its bookmarks and history are removed with it.'),
              if (b.state == BookState.ready) ...[
                const SizedBox(height: 12),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: deleteFile,
                  onChanged: (v) => setState(() => deleteFile = v ?? false),
                  title: Text(
                    'Also delete the file (${formatSize(b.info.size)})',
                  ),
                  subtitle: Text(
                    b.path,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    ),
  );
  if (ok == true) {
    await state.remove(b.info.id, deleteFile: deleteFile);
  }
}

class DownloadTile extends StatelessWidget {
  const DownloadTile({super.key, required this.state, required this.book});

  final AppState state;
  final Book book;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final b = book;
    final total = b.info.size.toInt();
    final done = b.downloaded.toInt();
    final fraction = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
    String status;
    Color? statusColor;
    switch (b.state) {
      case BookState.queued:
        status = 'Waiting · ${formatSize(total)}';
      case BookState.paused:
        status = 'Paused · ${formatSize(done)} of ${formatSize(total)}';
      case BookState.checking:
        status = 'Checking the download…';
      case BookState.failed:
        status = b.error.isEmpty ? 'The download failed' : b.error;
        statusColor = theme.colorScheme.error;
      default:
        final speed = b.speed.toInt();
        final left = speed > 0 ? ((total - done) / speed).round() : -1;
        status = [
          '${formatSize(done)} of ${formatSize(total)}',
          if (speed > 0) '${formatSize(speed)}/s',
          if (left >= 0) '${formatDuration(left)} left',
          if (b.error.isNotEmpty) b.error,
        ].join(' · ');
    }
    if (b.replaces.isNotEmpty) status = 'Update · $status';
    return Card.outlined(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 12),
        child: Row(
          children: [
            BookIcon(file: b.iconPath, url: b.info.iconUrl, size: 40),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${b.info.title} · ${flavourLabel(b.info.flavour)}',
                    style: theme.textTheme.titleSmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: b.state == BookState.checking ? null : fraction,
                    color: b.state == BookState.failed
                        ? theme.colorScheme.error
                        : b.state == BookState.paused
                        ? theme.colorScheme.outline
                        : null,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    status,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: statusColor ?? theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (b.state == BookState.downloading || b.state == BookState.queued)
              IconButton(
                tooltip: 'Pause',
                onPressed: () => state.pause(b.info.id),
                icon: const Icon(Icons.pause),
              ),
            if (b.state == BookState.paused || b.state == BookState.failed)
              IconButton(
                tooltip: b.state == BookState.failed ? 'Try again' : 'Resume',
                onPressed: () => state.resume(b.info.id),
                icon: Icon(
                  b.state == BookState.failed
                      ? Icons.refresh
                      : Icons.play_arrow,
                ),
              ),
            IconButton(
              tooltip: 'Cancel',
              onPressed: () => state.remove(b.info.id, deleteFile: false),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      ),
    );
  }
}
