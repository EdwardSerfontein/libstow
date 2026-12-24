import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/types.dart';
import 'reader_page.dart';
import 'widgets.dart';

/// Ask a question in your own words; a small AI on this PC answers from your books.
class AskPage extends StatefulWidget {
  const AskPage({super.key, required this.state});

  final AppState state;

  @override
  State<AskPage> createState() => _AskPageState();
}

class _AskPageState extends State<AskPage> {
  final _field = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  String _scope = '';
  String _model = 'careful';
  int _lastLength = 0;

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    _model = state.settings.aiModel;
    state.addListener(_follow);
    if (state.ai == null) state.loadAi();
  }

  @override
  void dispose() {
    state.removeListener(_follow);
    _field.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Keep the newest answer in view while it's written.
  void _follow() {
    final len = state.askTurns.isEmpty
        ? 0
        : state.askTurns.last.answer.length + state.askTurns.length * 100000;
    if (len == _lastLength) return;
    _lastLength = len;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _send([String? text]) {
    final q = (text ?? _field.text).trim();
    if (q.isEmpty) return;
    final book = _scope.isEmpty ? null : state.bookById(_scope);
    state.ask(
      q,
      bookIds: book == null ? const [] : [book.info.id],
      scope: book?.info.title ?? 'All books',
    );
    _field.clear();
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final ai = state.ai;
        if (ai == null) return const Center(child: CircularProgressIndicator());
        if (!ai.ready) return _setup(context, ai);
        if (state.readyBooks.isEmpty) {
          return EmptyNote(
            icon: Icons.menu_book_outlined,
            title: 'No books to ask yet',
            text: 'Get a book first: answers come only from the books in your library.',
            action: FilledButton.icon(
              onPressed: () => state.setSection(Section.catalog),
              icon: const Icon(Icons.travel_explore),
              label: const Text('Get books'),
            ),
          );
        }
        return _chat(context);
      },
    );
  }

  // ------------------------------------------------------------ first-time setup

  Widget _setup(BuildContext context, AiStatus ai) {
    final theme = Theme.of(context);
    final p = state.aiInstalling;
    final memoryGb = ai.memory.toInt() / (1 << 30);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.auto_awesome, size: 36, color: theme.colorScheme.primary),
                  const SizedBox(width: 14),
                  Text('Ask your library', style: theme.textTheme.headlineSmall),
                ],
              ),
              const SizedBox(height: 16),
              Text(
                'Ask a question in your own words. Libstow finds the passages in your books '
                'that answer it, and a small AI running on this PC writes a short answer, '
                'with numbered links to the pages it used, so you can check it.',
                style: theme.textTheme.bodyLarge,
              ),
              const SizedBox(height: 8),
              Text(
                'It works without internet, and your questions never leave this computer.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 24),
              Text('Choose the AI', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              RadioGroup<String>(
                groupValue: _model,
                onChanged: (v) {
                  if (p == null && v != null) setState(() => _model = v);
                },
                child: Column(
                  children: [
                    for (final m in ai.models)
                      Card.outlined(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: RadioListTile<String>(
                          value: m.key,
                          title: Text(
                            m.key == 'careful' ? '${m.name}  ·  recommended' : m.name,
                          ),
                          subtitle: Text(
                            '${m.description} ${formatSize(m.size)} download'
                            '${m.installed ? ' (already downloaded)' : ''}.',
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Text(
                memoryGb > 0 && memoryGb < 12
                    ? 'This PC has ${memoryGb.round()} GB of memory: expect about half a minute '
                          'per answer. Libstow loads the AI only while you use it.'
                    : 'Answers take a few seconds to half a minute, depending on the PC. '
                          'Libstow loads the AI only while you use it.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 20),
              if (p != null) ...[
                LinearProgressIndicator(
                  value: p.total > 0 ? p.downloaded / p.total : null,
                ),
                const SizedBox(height: 6),
                Text(
                  p.total > 0
                      ? 'Downloading ${p.message}: ${formatSize(p.downloaded)} of ${formatSize(p.total)}'
                      : 'Starting the download…',
                  style: theme.textTheme.bodySmall,
                ),
              ] else
                FilledButton.icon(
                  onPressed: () => state.installAi(_model),
                  icon: const Icon(Icons.download),
                  label: Text(_downloadLabel(ai)),
                ),
              if (state.aiInstallError != null) ...[
                const SizedBox(height: 12),
                Text(
                  state.aiInstallError!,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: 20),
              Text(
                'Uses llama.cpp (MIT) and Qwen3.5 models (Apache-2.0), downloaded from GitHub '
                'and Hugging Face and checked against pinned checksums.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _downloadLabel(AiStatus ai) {
    final m = ai.models.firstWhere((m) => m.key == _model, orElse: () => ai.models.first);
    var size = m.installed ? 0 : m.size.toInt();
    if (!ai.engineInstalled) size += 28 * 1000 * 1000;
    if (size == 0) return 'Use this AI';
    return 'Download the AI (${formatSize(size)})';
  }

  // ------------------------------------------------------------ questions and answers

  Widget _chat(BuildContext context) {
    final theme = Theme.of(context);
    final turns = state.askTurns;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 20, 20, 8),
          child: Row(
            children: [
              Text('Ask your library', style: theme.textTheme.headlineSmall),
              const Spacer(),
              if (turns.isNotEmpty)
                TextButton.icon(
                  onPressed: state.clearAnswers,
                  icon: const Icon(Icons.delete_sweep_outlined),
                  label: const Text('Clear'),
                ),
            ],
          ),
        ),
        Expanded(
          child: turns.isEmpty
              ? _examples(theme)
              : SelectionArea(
                  child: ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(28, 8, 28, 24),
                    itemCount: turns.length,
                    itemBuilder: (context, i) => Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 820),
                        child: AnswerView(
                          turn: turns[i],
                          onOpen: (s) => openReader(context, state, s.bookId, path: s.path),
                          onStop: i == turns.length - 1 ? state.stopAnswer : null,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
        _inputBar(theme),
      ],
    );
  }

  Widget _examples(ThemeData theme) {
    final examples = exampleQuestions(state.readyBooks);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: Column(
            children: [
              Icon(Icons.auto_awesome, size: 48, color: theme.colorScheme.primary),
              const SizedBox(height: 14),
              Text(
                'Ask anything your books might answer',
                style: theme.textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                'Answers come from ${state.readyBooks.length == 1 ? 'your book' : 'your ${state.readyBooks.length} books'}, '
                'with links to the pages used. The AI runs on this PC, so it can be slow.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  for (final q in examples)
                    ActionChip(
                      avatar: const Icon(Icons.chat_bubble_outline, size: 16),
                      label: Text(q),
                      onPressed: () => _send(q),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _inputBar(ThemeData theme) {
    final books = state.readyBooks;
    if (_scope.isNotEmpty && state.bookById(_scope) == null) _scope = '';
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 14),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: Row(
              children: [
                Expanded(
                  child: CallbackShortcuts(
                    bindings: {
                      const SingleActivator(LogicalKeyboardKey.enter): _send,
                    },
                    child: TextField(
                      controller: _field,
                      focusNode: _focus,
                      autofocus: true,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: InputDecoration(
                        hintText: 'Ask a question…',
                        filled: true,
                        fillColor: theme.colorScheme.surface,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 14,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                if (books.length > 1)
                  DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _scope,
                      borderRadius: BorderRadius.circular(12),
                      items: [
                        const DropdownMenuItem(value: '', child: Text('All books')),
                        for (final b in books)
                          DropdownMenuItem(
                            value: b.info.id,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 200),
                              child: Text(b.info.title, overflow: TextOverflow.ellipsis),
                            ),
                          ),
                      ],
                      onChanged: (v) => setState(() => _scope = v ?? ''),
                    ),
                  ),
                const SizedBox(width: 8),
                state.answering
                    ? IconButton.filledTonal(
                        tooltip: 'Stop',
                        onPressed: state.stopAnswer,
                        icon: const Icon(Icons.stop),
                      )
                    : IconButton.filled(
                        tooltip: 'Ask (Enter)',
                        onPressed: _send,
                        icon: const Icon(Icons.arrow_upward),
                      ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A few questions that fit the books in the library.
List<String> exampleQuestions(List<Book> books) {
  final out = <String>[];
  void add(String q) {
    if (!out.contains(q)) out.add(q);
  }

  for (final b in books) {
    final n = b.info.name.toLowerCase();
    final t = b.info.title;
    if (n.startsWith('mdwiki') || n.contains('medicine')) {
      add('How do I treat a minor burn?');
    } else if (n.startsWith('wikipedia') && n.contains('ray-charles')) {
      add('When was Ray Charles born and what was he known for?');
    } else if (n.startsWith('wikipedia')) {
      add('Why is the sky blue?');
      add('What caused the First World War?');
    } else if (n.startsWith('wiktionary')) {
      add('What does “ephemeral” mean?');
    } else if (n.startsWith('wikivoyage')) {
      add('What should I see in Lisbon?');
    } else if (n.startsWith('wikihow')) {
      add('How do I tie a tie?');
    } else if (n.startsWith('ifixit')) {
      add('How do I replace a laptop battery?');
    } else if (n.startsWith('peps.python')) {
      add('What is the walrus operator?');
    } else if (n.contains('python')) {
      add('How do I remove an item from a list in Python?');
    } else if (n.contains('freecodecamp')) {
      add('What is a closure in JavaScript?');
    } else if (n.startsWith('superuser')) {
      add('How do I free up disk space on Windows?');
    } else {
      add('What is $t about?');
    }
    if (out.length >= 5) break;
  }
  return out;
}

/// One question with its answer, the sources it used, and progress while it's written.
class AnswerView extends StatefulWidget {
  const AnswerView({
    super.key,
    required this.turn,
    required this.onOpen,
    this.onStop,
    this.compact = false,
  });

  final AskTurn turn;
  final void Function(AskSource) onOpen;
  final VoidCallback? onStop;

  /// Narrow layout (the reader's side panel).
  final bool compact;

  @override
  State<AnswerView> createState() => _AnswerViewState();
}

class _AnswerViewState extends State<AnswerView> {
  Timer? _tick;
  bool _showSources = false;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.turn.busy) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = widget.turn;
    final cited = citedNumbers(t.answer);
    return Padding(
      padding: const EdgeInsets.only(bottom: 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t.question,
            style: widget.compact ? theme.textTheme.titleSmall : theme.textTheme.titleMedium,
          ),
          if (t.scope.isNotEmpty && t.scope != 'All books' && !widget.compact)
            Text(
              'In ${t.scope}',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          const SizedBox(height: 10),
          if (t.busy && t.answer.isEmpty) _progress(theme, t),
          if (t.answer.isNotEmpty) _answerText(theme, t),
          if (t.busy && t.answer.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Text('Writing…', style: theme.textTheme.bodySmall),
                  const Spacer(),
                  if (widget.onStop != null)
                    TextButton(onPressed: widget.onStop, child: const Text('Stop')),
                ],
              ),
            ),
          if (t.status == 'stopped')
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                t.answer.isEmpty ? 'Stopped.' : '(Stopped)',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (t.status == 'error')
            Text(
              t.error,
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error),
            ),
          if (t.sources.isNotEmpty && !widget.compact) ...[
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final s in t.sources) _sourceChip(theme, s, cited.contains(s.number)),
                TextButton(
                  onPressed: () => setState(() => _showSources = !_showSources),
                  child: Text(_showSources ? 'Hide the passages' : 'Show the passages'),
                ),
              ],
            ),
            if (_showSources)
              for (final s in t.sources) _passage(theme, s),
          ],
          if (t.status == 'done' && t.sources.isNotEmpty && !widget.compact)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                'Written by a small AI from the passages above. Check the sources for anything important.',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _progress(ThemeData theme, AskTurn t) {
    String text;
    switch (t.status) {
      case 'searching':
        text = 'Looking through your books…';
      case 'starting':
        text = 'Loading the AI…';
      case 'reading':
        final n = t.sources.length;
        final left = t.estimate - DateTime.now().difference(t.readingSince).inSeconds;
        text = 'Reading ${n == 1 ? 'the passage' : '$n passages'}'
            '${left > 2 ? ' (about ${formatDuration(left)})' : '…'}';
      default:
        text = 'Writing…';
    }
    return Row(
      children: [
        const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
        const SizedBox(width: 10),
        Flexible(child: Text(text, style: theme.textTheme.bodyMedium)),
        if (widget.onStop != null) ...[
          const SizedBox(width: 8),
          TextButton(onPressed: widget.onStop, child: const Text('Stop')),
        ],
      ],
    );
  }

  /// The answer, with [1]-style citations as small buttons that open the source.
  Widget _answerText(ThemeData theme, AskTurn t) {
    final base = (widget.compact ? theme.textTheme.bodyMedium : theme.textTheme.bodyLarge)!
        .copyWith(height: 1.5);
    final spans = <InlineSpan>[];
    final re = RegExp(r'\[(\d+(?:\s*[,–-]\s*\d+)*)\]|`([^`]+)`|\*\*([^*]+)\*\*');
    var pos = 0;
    final text = t.answer.replaceAll(RegExp(r'\n\s*\n+'), '\n\n');
    for (final m in re.allMatches(text)) {
      if (m.start > pos) spans.add(TextSpan(text: text.substring(pos, m.start)));
      if (m.group(1) != null) {
        for (final n in RegExp(r'\d+').allMatches(m.group(1)!)) {
          final number = int.parse(n.group(0)!);
          final source = t.sources.where((s) => s.number == number).firstOrNull;
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: _citation(theme, number, source),
            ),
          );
        }
      } else if (m.group(2) != null) {
        spans.add(
          TextSpan(
            text: m.group(2),
            style: TextStyle(
              fontFamily: 'Consolas',
              backgroundColor: theme.colorScheme.surfaceContainerHighest,
            ),
          ),
        );
      } else {
        spans.add(
          TextSpan(text: m.group(3), style: const TextStyle(fontWeight: FontWeight.w600)),
        );
      }
      pos = m.end;
    }
    if (pos < text.length) spans.add(TextSpan(text: text.substring(pos)));
    return Text.rich(TextSpan(style: base, children: spans));
  }

  Widget _citation(ThemeData theme, int number, AskSource? source) {
    final chip = Container(
      margin: const EdgeInsets.symmetric(horizontal: 2),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '$number',
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onPrimaryContainer,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
    if (source == null) return chip;
    return Tooltip(
      message: '${source.title} · ${source.bookTitle}',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(onTap: () => widget.onOpen(source), child: chip),
      ),
    );
  }

  Widget _number(ThemeData theme, int n, bool used) => CircleAvatar(
    radius: 11,
    backgroundColor: used
        ? theme.colorScheme.primaryContainer
        : theme.colorScheme.surfaceContainerHighest,
    child: Text(
      '$n',
      style: theme.textTheme.labelSmall?.copyWith(
        color: used ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.onSurfaceVariant,
      ),
    ),
  );

  Widget _sourceChip(ThemeData theme, AskSource s, bool used) {
    return ActionChip(
      avatar: _number(theme, s.number, used),
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 280),
        child: Text(
          '${s.title} · ${s.bookTitle}',
          overflow: TextOverflow.ellipsis,
        ),
      ),
      tooltip: 'Open this page',
      onPressed: () => widget.onOpen(s),
    );
  }

  Widget _passage(ThemeData theme, AskSource s) {
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _number(theme, s.number, true),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${s.title} · ${s.bookTitle}',
                  style: theme.textTheme.titleSmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(onPressed: () => widget.onOpen(s), child: const Text('Open')),
            ],
          ),
          const SizedBox(height: 6),
          Text(s.excerpt, style: theme.textTheme.bodySmall?.copyWith(height: 1.45)),
        ],
      ),
    );
  }
}

/// The source numbers an answer cites.
Set<int> citedNumbers(String answer) => {
  for (final m in RegExp(r'\[(\d+(?:\s*[,–-]\s*\d+)*)\]').allMatches(answer))
    for (final n in RegExp(r'\d+').allMatches(m.group(1)!)) int.parse(n.group(0)!),
};
