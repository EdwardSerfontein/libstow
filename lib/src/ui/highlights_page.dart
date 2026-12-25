import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';
import 'reader_page.dart';
import 'widgets.dart';

/// Every highlight and note, newest first.
class HighlightsPage extends StatefulWidget {
  const HighlightsPage({super.key, required this.state});

  final AppState state;

  @override
  State<HighlightsPage> createState() => _HighlightsPageState();
}

class _HighlightsPageState extends State<HighlightsPage> {
  List<Highlight>? _items;
  String _filter = '';

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    state.savedChanged.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    state.savedChanged.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final items = await api.highlights();
      if (mounted) setState(() => _items = items);
    } catch (_) {
      if (mounted) setState(() => _items = []);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final all = _items;
    final f = _filter.toLowerCase();
    final items = all
        ?.where(
          (h) =>
              f.isEmpty ||
              h.text.toLowerCase().contains(f) ||
              h.note.toLowerCase().contains(f) ||
              h.pageTitle.toLowerCase().contains(f) ||
              h.bookTitle.toLowerCase().contains(f),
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
                  'Highlights & notes',
                  style: theme.textTheme.headlineSmall,
                ),
              ),
              if (all != null && all.isNotEmpty)
                SizedBox(
                  width: 260,
                  child: TextField(
                    onChanged: (v) => setState(() => _filter = v),
                    decoration: const InputDecoration(
                      hintText: 'Search highlights and notes',
                      prefixIcon: Icon(Icons.filter_list),
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: items == null
              ? const Center(child: CircularProgressIndicator())
              : all!.isEmpty
              ? const EmptyNote(
                  icon: Icons.border_color_outlined,
                  title: 'No highlights or notes yet',
                  text:
                      'While reading, select some text and press the highlighter button '
                      '(or Ctrl+H) to keep it here. With nothing selected, the same '
                      'button writes a note about the page.',
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  itemCount: items.length,
                  itemBuilder: (context, i) => _tile(context, items[i]),
                ),
        ),
      ],
    );
  }

  Widget _tile(BuildContext context, Highlight h) {
    final theme = Theme.of(context);
    final b = state.bookById(h.bookId);
    final canOpen = b != null && b.state == BookState.ready;
    return Card.outlined(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        button: canOpen,
        label: h.text.isNotEmpty ? h.text : h.note,
        child: InkWell(
          onTap: canOpen
              ? () => openReader(
                  context,
                  state,
                  h.bookId,
                  path: h.path,
                  highlight: h.id.toInt(),
                )
              : null,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BookIcon(
                  file: b?.iconPath ?? '',
                  url: b?.info.iconUrl ?? '',
                  size: 32,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (h.text.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.only(left: 10),
                          decoration: const BoxDecoration(
                            border: Border(
                              left: BorderSide(
                                color: Color(0xFFF2C94C),
                                width: 4,
                              ),
                            ),
                          ),
                          child: Text(
                            h.text,
                            maxLines: 6,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                      if (h.note.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(top: h.text.isEmpty ? 0 : 8),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.sticky_note_2_outlined,
                                size: 18,
                                color: theme.colorScheme.primary,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  h.note,
                                  style: theme.textTheme.bodyMedium,
                                ),
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(height: 6),
                      Text(
                        '${h.pageTitle} · ${h.bookTitle.isEmpty ? 'Removed book' : h.bookTitle} · '
                        '${formatWhen(h.at.toInt())}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: h.note.isEmpty ? 'Add a note' : 'Edit the note',
                  onPressed: () async {
                    final note = await editNote(
                      context,
                      h.note,
                      title: h.text.isEmpty ? 'Note about this page' : 'Note',
                    );
                    if (note == null) return;
                    await api.setHighlightNote(id: h.id, note: note);
                    _load();
                  },
                  icon: const Icon(Icons.edit_note),
                ),
                IconButton(
                  tooltip: 'Delete',
                  onPressed: () async {
                    await api.removeHighlight(id: h.id);
                    _load();
                  },
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Ask for a note; null when cancelled.
Future<String?> editNote(
  BuildContext context,
  String current, {
  String title = 'Note',
  String? quote,
}) {
  final field = TextEditingController(text: current);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (quote != null && quote.isNotEmpty) ...[
              Text(
                '“$quote”',
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              controller: field,
              autofocus: true,
              minLines: 3,
              maxLines: 8,
              decoration: const InputDecoration(
                hintText: 'Write your note',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, field.text),
          child: const Text('Save'),
        ),
      ],
    ),
  );
}
