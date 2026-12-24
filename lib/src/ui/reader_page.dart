import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:webview_windows/webview_windows.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';
import 'ask_page.dart';
import 'widgets.dart';

/// Open a book (its main page, a page, or a random page) in the reader.
Future<void> openReader(
  BuildContext context,
  AppState state,
  String bookId, {
  String path = '',
  bool random = false,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) =>
          ReaderPage(state: state, bookId: bookId, path: path, random: random),
    ),
  );
}

/// Links that leave the book open in the default browser instead.
const _linkScript = r'''
document.addEventListener('click', function (e) {
  var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
  if (!a) return;
  var u;
  try { u = new URL(a.getAttribute('href'), location.href); } catch (x) { return; }
  if (u.origin !== location.origin && /^(https?|mailto):$/.test(u.protocol)) {
    e.preventDefault();
    e.stopPropagation();
    window.chrome.webview.postMessage({type: 'external', url: u.href});
  }
}, true);
''';

/// Dark colours for pages: invert, then turn pictures back.
const _darkScript = r'''
(function () {
  var css = 'html{filter:invert(0.9) hue-rotate(180deg);background:#fff !important}' +
    'img,video,picture,canvas,svg image,[style*="background-image"],.mwe-math-fallback-image-inline,.mwe-math-fallback-image-display' +
    '{filter:invert(1) hue-rotate(180deg)}';
  function add() {
    if (document.getElementById('libstow-dark')) return;
    var s = document.createElement('style');
    s.id = 'libstow-dark';
    s.textContent = css;
    (document.head || document.documentElement).appendChild(s);
  }
  if (document.documentElement) add();
  document.addEventListener('DOMContentLoaded', add);
})();
''';

class ReaderPage extends StatefulWidget {
  const ReaderPage({
    super.key,
    required this.state,
    required this.bookId,
    this.path = '',
    this.random = false,
  });

  final AppState state;
  final String bookId;
  final String path;
  final bool random;

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage> {
  final _web = WebviewController();
  final _subs = <StreamSubscription>[];
  bool _ready = false;
  String? _error;
  bool _loading = true;
  bool _canBack = false;
  bool _canForward = false;
  late String _bookId = widget.bookId;
  String _path = '';
  String _title = '';
  bool _bookmarked = false;
  String? _darkId;

  // Search in this book.
  final _searchField = TextEditingController();
  final _searchFocus = FocusNode();
  Timer? _suggestTimer;
  List<Suggestion> _suggestions = [];
  SearchGroup? _results;
  bool _searching = false;
  String _searched = '';

  // Ask about this page.
  bool _asking = false;
  final _askField = TextEditingController();
  final _askTurns = <AskTurn>[];
  StreamSubscription<AskEvent>? _askSub;

  // Find on this page.
  bool _finding = false;
  final _findField = TextEditingController();

  AppState get state => widget.state;
  Book? get book => state.bookById(_bookId);

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(() {
      if (!_searchFocus.hasFocus) {
        Future.delayed(const Duration(milliseconds: 200), () {
          if (mounted && !_searchFocus.hasFocus) {
            setState(() => _suggestions = []);
          }
        });
      }
    });
    _start();
  }

  Future<void> _start() async {
    try {
      final dark = Theme.of(context).brightness == Brightness.dark;
      await _web.initialize();
      await _web.setBackgroundColor(
        state.settings.darkPages || dark
            ? const Color(0xFF1E1E1E)
            : Colors.white,
      );
      await _web.setPopupWindowPolicy(WebviewPopupWindowPolicy.sameWindow);
      await _web.addScriptToExecuteOnDocumentCreated(_linkScript);
      if (state.settings.darkPages) {
        _darkId = await _web.addScriptToExecuteOnDocumentCreated(_darkScript);
      }
      _subs.addAll([
        _web.url.listen(_onUrl),
        _web.title.listen(_onTitle),
        _web.loadingState.listen((s) {
          if (mounted) setState(() => _loading = s == LoadingState.loading);
        }),
        _web.historyChanged.listen((h) {
          if (mounted) {
            setState(() {
              _canBack = h.canGoBack;
              _canForward = h.canGoForward;
            });
          }
        }),
        _web.webMessage.listen(_onMessage),
      ]);
      final url = widget.random
          ? await api.randomUrl(bookId: widget.bookId)
          : await api.pageUrl(bookId: widget.bookId, path: widget.path);
      await _web.loadUrl(url);
      await _web.setZoomFactor(state.settings.zoom);
      if (mounted) setState(() => _ready = true);
    } catch (e) {
      if (mounted) setState(() => _error = cleanError(e));
    }
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _suggestTimer?.cancel();
    if (_askTurns.isNotEmpty && _askTurns.last.busy) api.stopAnswer();
    _askSub?.cancel();
    _askField.dispose();
    _searchField.dispose();
    _searchFocus.dispose();
    _findField.dispose();
    _web.dispose();
    super.dispose();
  }

  Future<void> _onUrl(String url) async {
    final ref = await api.locate(url: url);
    if (!mounted) return;
    if (ref == null) {
      setState(() => _path = '');
      return;
    }
    final marked = await api.isBookmarked(bookId: ref.bookId, path: ref.path);
    if (!mounted) return;
    setState(() {
      _bookId = ref.bookId;
      _path = ref.path;
      _bookmarked = marked;
    });
    if (_title.isNotEmpty) _record();
  }

  void _onTitle(String title) {
    if (!mounted) return;
    setState(() => _title = title);
    _record();
  }

  void _record() {
    if (_path.isEmpty && _title.isEmpty) return;
    api
        .recordVisit(bookId: _bookId, path: _path, title: _pageTitle)
        .then((_) => state.savedChanged.value++)
        .catchError((_) => 0);
  }

  /// The page's title without the book name some books add.
  String get _pageTitle {
    var t = _title.trim();
    // A book's main page is best called by the book's name.
    final b = book;
    if (b != null &&
        (_path.isEmpty || _path == 'index' || _path.endsWith('/index')) &&
        (t.isEmpty || t == 'Wikipedia' || t == b.info.name)) {
      return b.info.title;
    }
    if (t.isEmpty) {
      t = Uri.decodeComponent(_path.split('/').last).replaceAll('_', ' ');
    }
    return t;
  }

  void _onMessage(dynamic m) {
    if (m is Map && m['type'] == 'external' && m['url'] is String) {
      api.openExternal(url: m['url'] as String).catchError((_) {});
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Opened in your browser (this link leaves the book)'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _go(Future<String> Function() url) async {
    try {
      await _web.loadUrl(await url());
    } catch (e) {
      _snack(cleanError(e));
    }
  }

  void _snack(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _toggleBookmark() async {
    if (_path.isEmpty && _title.isEmpty) return;
    try {
      if (_bookmarked) {
        await api.removeBookmark(bookId: _bookId, path: _path);
      } else {
        await api.addBookmark(bookId: _bookId, path: _path, title: _pageTitle);
      }
      setState(() => _bookmarked = !_bookmarked);
      state.savedChanged.value++;
      _snack(_bookmarked ? 'Bookmarked' : 'Bookmark removed');
    } catch (e) {
      _snack(cleanError(e));
    }
  }

  Future<void> _setDark(bool dark) async {
    if (_darkId != null) {
      await _web.removeScriptToExecuteOnDocumentCreated(_darkId!);
      _darkId = null;
    }
    if (dark) {
      _darkId = await _web.addScriptToExecuteOnDocumentCreated(_darkScript);
      await _web.executeScript(_darkScript);
    } else {
      await _web.executeScript(
        "var s=document.getElementById('libstow-dark'); if(s) s.remove();",
      );
    }
    await state.saveSettings(_copySettings(darkPages: dark));
    setState(() {});
  }

  Future<void> _zoom(double z) async {
    final zoom = double.parse(z.clamp(0.5, 3.0).toStringAsFixed(2));
    await _web.setZoomFactor(zoom);
    await state.saveSettings(_copySettings(zoom: zoom));
    setState(() {});
  }

  AppSettings _copySettings({bool? darkPages, double? zoom}) {
    final s = state.settings;
    return AppSettings(
      libraryDir: s.libraryDir,
      parallelDownloads: s.parallelDownloads,
      checkUpdates: s.checkUpdates,
      darkPages: darkPages ?? s.darkPages,
      zoom: zoom ?? s.zoom,
      keepHistory: s.keepHistory,
      aiModel: s.aiModel,
    );
  }

  // ------------------------------------------------------------ search in book

  void _onSearchChanged(String text) {
    _suggestTimer?.cancel();
    if (text.trim().isEmpty) {
      setState(() => _suggestions = []);
      return;
    }
    _suggestTimer = Timer(const Duration(milliseconds: 180), () async {
      try {
        final s = await api.suggest(bookId: _bookId, term: text, count: 8);
        if (mounted && _searchField.text == text) {
          setState(() => _suggestions = s);
        }
      } catch (_) {}
    });
  }

  Future<void> _searchBook(String q) async {
    q = q.trim();
    if (q.isEmpty) return;
    setState(() {
      _suggestions = [];
      _searching = true;
      _searched = q;
      _results = null;
    });
    try {
      final r = await api.searchBook(
        bookId: _bookId,
        query: q,
        start: 0,
        count: 25,
      );
      if (mounted) setState(() => _results = r);
    } catch (e) {
      _snack(cleanError(e));
    }
    if (mounted) setState(() => _searching = false);
  }

  Future<void> _moreResults() async {
    final r = _results;
    if (r == null) return;
    try {
      final more = await api.searchBook(
        bookId: _bookId,
        query: _searched,
        start: r.hits.length,
        count: 25,
      );
      setState(() {
        _results = SearchGroup(
          bookId: r.bookId,
          bookTitle: r.bookTitle,
          total: r.total,
          hits: [...r.hits, ...more.hits],
          titlesOnly: r.titlesOnly,
          error: r.error,
        );
      });
    } catch (e) {
      _snack(cleanError(e));
    }
  }

  void _openPath(String path) {
    setState(() => _suggestions = []);
    _searchFocus.unfocus();
    _go(() => api.pageUrl(bookId: _bookId, path: path));
  }

  // ------------------------------------------------------------ find on page

  Future<void> _find({bool back = false}) async {
    final q = _findField.text;
    if (q.isEmpty) return;
    final js =
        'window.find(${_jsString(q)}, false, $back, true, false, false, false)';
    final found = await _web.executeScript(js);
    if (found == false && mounted) _snack('“$q” isn’t on this page');
  }

  static String _jsString(String s) =>
      "'${s.replaceAll(r'\', r'\\').replaceAll("'", r"\'").replaceAll('\n', ' ')}'";

  // ------------------------------------------------------------ building

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final b = book;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            setState(() => _finding = true),
        const SingleActivator(LogicalKeyboardKey.keyD, control: true):
            _toggleBookmark,
        const SingleActivator(LogicalKeyboardKey.keyL, control: true): () =>
            _searchFocus.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_finding) setState(() => _finding = false);
        },
      },
      child: Scaffold(
        body: Column(
          children: [
            _toolbar(theme, b),
            if (_loading && _ready)
              const LinearProgressIndicator(minHeight: 2)
            else
              const SizedBox(height: 2),
            if (_finding) _findBar(theme),
            Expanded(
              child: Row(
                children: [
                  Expanded(child: _body(theme)),
                  if (_asking)
                    _askPanel(theme)
                  else if (_searching || _results != null)
                    _resultsPanel(theme),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body(ThemeData theme) {
    if (_error != null) {
      return EmptyNote(
        icon: Icons.error_outline,
        title: 'This book can’t be opened',
        text: _error!,
      );
    }
    if (!_ready) return const Center(child: CircularProgressIndicator());
    return Stack(
      children: [
        Positioned.fill(child: Webview(_web)),
        if (_suggestions.isNotEmpty)
          Positioned(
            top: 0,
            right: 140,
            width: 420,
            child: Material(
              elevation: 6,
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(12),
              ),
              color: theme.colorScheme.surfaceContainerHigh,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final s in _suggestions)
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.article_outlined, size: 20),
                      title: Text(
                        s.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => _openPath(s.path),
                    ),
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.manage_search, size: 20),
                    title: Text(
                      'Pages that mention “${_searchField.text.trim()}”',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => _searchBook(_searchField.text),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _toolbar(ThemeData theme, Book? b) {
    final dark = state.settings.darkPages;
    return Material(
      color: theme.colorScheme.surfaceContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back to the library',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.local_library_outlined),
              ),
              const SizedBox(width: 2),
              IconButton(
                tooltip: 'Back',
                onPressed: _canBack ? _web.goBack : null,
                icon: const Icon(Icons.arrow_back),
              ),
              IconButton(
                tooltip: 'Forward',
                onPressed: _canForward ? _web.goForward : null,
                icon: const Icon(Icons.arrow_forward),
              ),
              IconButton(
                tooltip: 'Main page',
                onPressed: () =>
                    _go(() => api.pageUrl(bookId: _bookId, path: '')),
                icon: const Icon(Icons.home_outlined),
              ),
              IconButton(
                tooltip: 'A random page',
                onPressed: () => _go(() => api.randomUrl(bookId: _bookId)),
                icon: const Icon(Icons.casino_outlined),
              ),
              const SizedBox(width: 8),
              if (b != null)
                BookIcon(file: b.iconPath, url: b.info.iconUrl, size: 26),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _pageTitle.isEmpty ? (b?.info.title ?? '') : _pageTitle,
                      style: theme.textTheme.titleSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      b?.info.title ?? '',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 340,
                height: 40,
                child: TextField(
                  controller: _searchField,
                  focusNode: _searchFocus,
                  onChanged: _onSearchChanged,
                  onSubmitted: _searchBook,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: 'Search in ${b?.info.title ?? 'this book'}',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    isDense: true,
                    filled: true,
                    fillColor: theme.colorScheme.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(20),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: 'Ask about this page',
                isSelected: _asking,
                onPressed: _ready ? _toggleAsk : null,
                icon: const Icon(Icons.auto_awesome_outlined),
                selectedIcon: Icon(Icons.auto_awesome, color: theme.colorScheme.primary),
              ),
              IconButton(
                tooltip: _bookmarked
                    ? 'Remove bookmark (Ctrl+D)'
                    : 'Bookmark this page (Ctrl+D)',
                onPressed: _ready ? _toggleBookmark : null,
                icon: Icon(
                  _bookmarked ? Icons.bookmark : Icons.bookmark_border,
                ),
                color: _bookmarked ? theme.colorScheme.primary : null,
              ),
              MenuAnchor(
                builder: (context, controller, _) => IconButton(
                  tooltip: 'More',
                  onPressed: () => controller.isOpen
                      ? controller.close()
                      : controller.open(),
                  icon: const Icon(Icons.more_vert),
                ),
                menuChildren: [
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.find_in_page_outlined),
                    shortcut: const SingleActivator(
                      LogicalKeyboardKey.keyF,
                      control: true,
                    ),
                    onPressed: () => setState(() => _finding = true),
                    child: const Text('Find on this page'),
                  ),
                  CheckboxMenuButton(
                    value: dark,
                    onChanged: (v) => _setDark(v ?? false),
                    child: const Text('Dark pages'),
                  ),
                  const Divider(),
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.zoom_in),
                    closeOnActivate: false,
                    onPressed: () => _zoom(state.settings.zoom + 0.1),
                    child: const Text('Larger text'),
                  ),
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.zoom_out),
                    closeOnActivate: false,
                    onPressed: () => _zoom(state.settings.zoom - 0.1),
                    child: const Text('Smaller text'),
                  ),
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.text_fields),
                    onPressed: () => _zoom(1),
                    child: Text(
                      'Normal size (now ${(state.settings.zoom * 100).round()} %)',
                    ),
                  ),
                  const Divider(),
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.print_outlined),
                    onPressed: () => _web.executeScript('window.print()'),
                    child: const Text('Print or save as PDF'),
                  ),
                  MenuItemButton(
                    leadingIcon: const Icon(Icons.open_in_browser),
                    onPressed: () async {
                      final url = await api.pageUrl(
                        bookId: _bookId,
                        path: _path,
                      );
                      await api.openExternal(url: url);
                    },
                    child: const Text('Open in the browser'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _findBar(ThemeData theme) {
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            const Icon(Icons.find_in_page_outlined, size: 20),
            const SizedBox(width: 10),
            SizedBox(
              width: 300,
              child: TextField(
                controller: _findField,
                autofocus: true,
                onSubmitted: (_) => _find(),
                decoration: const InputDecoration(
                  hintText: 'Find on this page',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Previous',
              onPressed: () => _find(back: true),
              icon: const Icon(Icons.keyboard_arrow_up),
            ),
            IconButton(
              tooltip: 'Next',
              onPressed: _find,
              icon: const Icon(Icons.keyboard_arrow_down),
            ),
            const Spacer(),
            IconButton(
              tooltip: 'Close',
              onPressed: () => setState(() => _finding = false),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------ ask about this page

  void _toggleAsk() {
    setState(() => _asking = !_asking);
    if (_asking) {
      state.loadAi().then((_) {
        if (state.ai?.ready ?? false) api.warmUpAi();
        if (mounted) setState(() {});
      });
    }
  }

  void _askPage(String question) {
    final q = question.trim();
    if (q.isEmpty || _path.isEmpty) return;
    _askSub?.cancel();
    if (_askTurns.isNotEmpty && _askTurns.last.busy) _askTurns.last.status = 'stopped';
    final turn = AskTurn(q, scope: _pageTitle);
    setState(() => _askTurns.add(turn));
    _askField.clear();
    _askSub = api
        .askLibrary(question: q, bookIds: const [], pageBookId: _bookId, pagePath: _path)
        .listen((e) {
          if (mounted) setState(() => turn.apply(e));
        });
  }

  void _stopPageAnswer() {
    api.stopAnswer();
    if (_askTurns.isNotEmpty && _askTurns.last.busy) {
      setState(() => _askTurns.last.status = 'stopped');
    }
  }

  Widget _askPanel(ThemeData theme) {
    final ready = state.ai?.ready ?? false;
    final busy = _askTurns.isNotEmpty && _askTurns.last.busy;
    return Container(
      width: 400,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(left: BorderSide(color: theme.colorScheme.outlineVariant)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 4, 4),
            child: Row(
              children: [
                Icon(Icons.auto_awesome, size: 20, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('Ask about this page', style: theme.textTheme.titleSmall),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: () => setState(() => _asking = false),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          if (state.ai == null)
            const Expanded(child: Center(child: CircularProgressIndicator()))
          else if (!ready)
            Expanded(
              child: EmptyNote(
                icon: Icons.auto_awesome_outlined,
                title: 'Set up the AI first',
                text: 'A small AI that runs on this PC can summarise and explain pages. '
                    'It\'s a one-time download.',
                action: FilledButton(
                  onPressed: () {
                    state.setSection(Section.ask);
                    Navigator.of(context).pop();
                  },
                  child: const Text('Set it up'),
                ),
              ),
            )
          else ...[
            Expanded(
              child: _askTurns.isEmpty
                  ? ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        Text(
                          'The AI reads this page and answers from it.',
                          style: theme.textTheme.bodySmall,
                        ),
                        const SizedBox(height: 12),
                        for (final q in const [
                          'Summarise this page',
                          'Explain it in simple words',
                          'What are the key points?',
                        ])
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: ActionChip(
                                avatar: const Icon(Icons.chat_bubble_outline, size: 16),
                                label: Text(q),
                                onPressed: () => _askPage(q),
                              ),
                            ),
                          ),
                      ],
                    )
                  : SelectionArea(
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        reverse: true,
                        children: [
                          for (final t in _askTurns.reversed)
                            AnswerView(
                              turn: t,
                              compact: true,
                              onOpen: (s) => _openPath(s.path),
                              onStop: identical(t, _askTurns.last) ? _stopPageAnswer : null,
                            ),
                        ],
                      ),
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: TextField(
                controller: _askField,
                autofocus: true,
                onSubmitted: _askPage,
                textInputAction: TextInputAction.send,
                decoration: InputDecoration(
                  hintText: 'Ask about this page…',
                  isDense: true,
                  filled: true,
                  fillColor: theme.colorScheme.surface,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(20)),
                  suffixIcon: busy
                      ? IconButton(
                          tooltip: 'Stop',
                          onPressed: _stopPageAnswer,
                          icon: const Icon(Icons.stop),
                        )
                      : IconButton(
                          tooltip: 'Ask',
                          onPressed: () => _askPage(_askField.text),
                          icon: const Icon(Icons.arrow_upward),
                        ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _resultsPanel(ThemeData theme) {
    final r = _results;
    return Container(
      width: 380,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          left: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 4, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    r == null
                        ? 'Searching…'
                        : r.total == 0
                        ? 'Nothing found for “$_searched”'
                        : r.titlesOnly
                        ? 'Pages called “$_searched”'
                        : '${formatCount(r.total)} pages mention “$_searched”',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: () => setState(() {
                    _results = null;
                    _searching = false;
                  }),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          if (r != null && r.titlesOnly)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'This book can only be searched by page title.',
                style: theme.textTheme.bodySmall,
              ),
            ),
          if (_searching) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: r == null
                ? const SizedBox()
                : ListView.builder(
                    itemCount:
                        r.hits.length + (r.hits.length < r.total ? 1 : 0),
                    itemBuilder: (context, i) {
                      if (i == r.hits.length) {
                        return Padding(
                          padding: const EdgeInsets.all(12),
                          child: OutlinedButton(
                            onPressed: _moreResults,
                            child: const Text('More results'),
                          ),
                        );
                      }
                      final h = r.hits[i];
                      return ListTile(
                        title: Text(
                          h.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: h.snippet.isEmpty
                            ? null
                            : snippetText(
                                context,
                                h.snippet,
                                style: theme.textTheme.bodySmall,
                              ),
                        selected: h.path == _path,
                        onTap: () => _openPath(h.path),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
