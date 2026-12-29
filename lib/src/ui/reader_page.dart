import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:webview_windows/webview_windows.dart';

import '../app_state.dart';
import '../rust/api/app.dart' as api;
import '../rust/api/types.dart';
import '../stow_links.dart';
import 'ask_page.dart';
import 'highlights_page.dart';
import 'widgets.dart';

/// Open a book (its main page, a page, or a random page) in the reader.
Future<void> openReader(
  BuildContext context,
  AppState state,
  String bookId, {
  String path = '',
  bool random = false,
  int? highlight,
  String? find,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => ReaderPage(
        state: state,
        bookId: bookId,
        path: path,
        random: random,
        highlight: highlight,
        find: find,
      ),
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
// The reader's shortcuts also work while the page has the keyboard.
document.addEventListener('keydown', function (e) {
  var k = (e.key || '').toLowerCase();
  if (e.ctrlKey && !e.altKey && !e.shiftKey && 'fdhl'.indexOf(k) >= 0 && k.length === 1) {
    e.preventDefault();
    window.chrome.webview.postMessage({type: 'key', key: k});
  } else if (k === 'escape') {
    window.chrome.webview.postMessage({type: 'key', key: 'escape'});
  }
}, true);
''';

/// Highlights (marked text) and read-aloud.
const _toolsScript = r'''
(function () {
  var css = 'mark.libstow-hl{background:#ffe58a;color:#202122 !important;border-radius:2px;padding:0 1px;cursor:help}' +
    '.libstow-reading{background:rgba(255,213,79,.33)!important;border-radius:4px;box-shadow:0 0 0 4px rgba(255,213,79,.33)}';
  function addCss() {
    if (document.getElementById('libstow-tools')) return;
    var s = document.createElement('style');
    s.id = 'libstow-tools';
    s.textContent = css;
    (document.head || document.documentElement).appendChild(s);
  }
  document.addEventListener('DOMContentLoaded', addCss);

  function textNodes(root) {
    var w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode: function (n) {
        var p = n.parentNode && n.parentNode.nodeName;
        return /^(SCRIPT|STYLE|NOSCRIPT|TEXTAREA)$/.test(p) ? 2 : 1;
      }
    });
    var out = [], n;
    while ((n = w.nextNode())) out.push(n);
    return out;
  }
  // Wrap one stretch of text, found ignoring spaces and line breaks, in <mark>s.
  function markOne(h) {
    var q = h.text.replace(/\s+/g, '');
    if (!q) return false;
    var nodes = textNodes(document.body), flat = '', map = [];
    for (var i = 0; i < nodes.length; i++) {
      var v = nodes[i].nodeValue;
      for (var j = 0; j < v.length; j++) {
        if (!/\s/.test(v[j])) { flat += v[j]; map.push([i, j]); }
      }
    }
    var at = flat.indexOf(q);
    if (at < 0) return false;
    var a = map[at], b = map[at + q.length - 1];
    for (var k = b[0]; k >= a[0]; k--) {
      var t = nodes[k], s = k === a[0] ? a[1] : 0, e = k === b[0] ? b[1] + 1 : t.nodeValue.length;
      if (s >= e || !t.nodeValue.slice(s, e).trim()) continue;
      var mid = s > 0 ? t.splitText(s) : t;
      if (e - s < mid.nodeValue.length) mid.splitText(e - s);
      var m = document.createElement('mark');
      m.className = 'libstow-hl';
      m.dataset.id = h.id;
      if (h.note) m.title = h.note;
      mid.parentNode.insertBefore(m, mid);
      m.appendChild(mid);
    }
    return true;
  }
  window.__libstowMark = function (list, scrollTo) {
    addCss();
    document.querySelectorAll('mark.libstow-hl').forEach(function (m) {
      var p = m.parentNode;
      while (m.firstChild) p.insertBefore(m.firstChild, m);
      p.removeChild(m);
      p.normalize();
    });
    list.forEach(function (h) { try { markOne(h); } catch (e) {} });
    if (scrollTo >= 0) {
      var m = document.querySelector('mark.libstow-hl[data-id="' + scrollTo + '"]');
      if (m) m.scrollIntoView({block: 'center'});
    }
  };

  window.__libstowSpeech = (function () {
    var gen = 0, queue = [], cur = null, rate = 1;
    function post(state) {
      try { window.chrome.webview.postMessage({type: 'speech', state: state}); } catch (e) {}
    }
    function blocks() {
      var root = document.querySelector('#mw-content-text') ||
        document.querySelector('main, article, [role=main], #content') || document.body;
      var all = root.querySelectorAll('h1,h2,h3,h4,h5,p,li,dd,dt,blockquote,figcaption');
      var out = [];
      for (var i = 0; i < all.length; i++) {
        var n = all[i];
        if (n.closest('table,nav,footer,sup,.navbox,.reflist,.references,.mw-references-wrap,#toc,.toc,.metadata,.hatnote')) continue;
        if (n.tagName === 'LI' && n.querySelector('p,li')) continue;
        if (n.offsetParent === null) continue;
        var t = (n.innerText || '').replace(/\[[^\]]{1,8}\]/g, '').replace(/\s+/g, ' ').trim();
        if (t.length > 1) out.push({node: n, text: t});
      }
      return out;
    }
    function sentences(t) {
      var parts = t.match(/[^.!?]+[.!?]+["')\]]*\s*|[^.!?]+$/g) || [t], out = [], buf = '';
      parts.forEach(function (p) {
        if (buf && (buf + p).length > 220) { out.push(buf); buf = p; } else buf += p;
      });
      if (buf.trim()) out.push(buf);
      return out;
    }
    function mark(n) {
      if (cur) cur.classList.remove('libstow-reading');
      cur = n;
      if (n) {
        addCss();
        n.classList.add('libstow-reading');
        n.scrollIntoView({block: 'center', behavior: 'smooth'});
      }
    }
    function next(g) {
      if (g !== gen) return;
      if (!queue.length) { stop(); post('ended'); return; }
      var item = queue.shift();
      if (item.node) mark(item.node);
      var u = new SpeechSynthesisUtterance(item.text);
      if (document.documentElement.lang) u.lang = document.documentElement.lang;
      u.rate = rate;
      u.onend = function () { next(g); };
      u.onerror = function (e) {
        if (e.error !== 'interrupted' && e.error !== 'canceled') next(g);
      };
      speechSynthesis.speak(u);
    }
    function start(r) {
      stop();
      rate = r || 1;
      var bs = blocks(), first = 0;
      for (var i = 0; i < bs.length; i++) {
        if (bs[i].node.getBoundingClientRect().bottom > 60) { first = i; break; }
      }
      queue = [];
      bs.slice(first).forEach(function (b) {
        sentences(b.text).forEach(function (s, j) { queue.push({node: j === 0 ? b.node : null, text: s}); });
      });
      if (!queue.length) return false;
      next(gen);
      return true;
    }
    function stop() {
      gen++;
      queue = [];
      speechSynthesis.cancel();
      mark(null);
    }
    window.addEventListener('pagehide', stop);
    return {start: start, stop: stop};
  })();
})();
''';

/// Dark colours for pages: invert, then turn pictures back.
const _darkScript = r'''
(function () {
  var css = 'html{filter:invert(0.9) hue-rotate(180deg);background:#fff !important}' +
    'img,video,picture,canvas,svg image,[style*="background-image"],.mwe-math-fallback-image-inline,.mwe-math-fallback-image-display' +
    '{filter:invert(1) hue-rotate(180deg)}';
  // Wikipedia has its own dark colours: switch them on instead of inverting.
  function wikipedia() {
    var h = document.documentElement;
    if (!h) return false;
    if (/skin-theme-clientpref-(os|day)/.test(h.className)) {
      h.className = h.className.replace(/skin-theme-clientpref-(os|day)/, 'skin-theme-clientpref-night');
    }
    return /skin-theme-clientpref-night/.test(h.className);
  }
  function lightness(el) {
    if (!el) return null;
    var m = getComputedStyle(el).backgroundColor.match(/[\d.]+/g);
    if (!m || m.length < 3 || (m.length > 3 && +m[3] === 0)) return null;
    return (0.2126 * m[0] + 0.7152 * m[1] + 0.0722 * m[2]) / 255;
  }
  // A page that is dark already (it follows Windows' dark mode) mustn't be inverted.
  function darkAlready() {
    var mine = document.getElementById('libstow-dark');
    if (mine) mine.disabled = true;
    var l = lightness(document.body);
    if (l === null) l = lightness(document.documentElement);
    if (mine) mine.disabled = false;
    return l !== null && l < 0.4;
  }
  function add() {
    var mine = document.getElementById('libstow-dark');
    if (wikipedia() || (document.body && darkAlready())) {
      if (mine) mine.remove();
      return;
    }
    if (mine) return;
    var s = document.createElement('style');
    s.id = 'libstow-dark';
    s.textContent = css;
    (document.head || document.documentElement).appendChild(s);
  }
  if (document.documentElement) add();
  document.addEventListener('DOMContentLoaded', add);
  window.addEventListener('load', add);
})();
''';

/// Light colours for pages, also when Windows is in dark mode.
const _lightScript = r'''
(function () {
  function light() {
    var mine = document.getElementById('libstow-dark');
    if (mine) mine.remove();
    var h = document.documentElement;
    if (h && /skin-theme-clientpref-(os|night)/.test(h.className)) {
      h.className = h.className.replace(/skin-theme-clientpref-(os|night)/, 'skin-theme-clientpref-day');
    }
  }
  light();
  document.addEventListener('DOMContentLoaded', light);
})();
''';

class ReaderPage extends StatefulWidget {
  const ReaderPage({
    super.key,
    required this.state,
    required this.bookId,
    this.path = '',
    this.random = false,
    this.highlight,
    this.find,
  });

  final AppState state;
  final String bookId;
  final String path;
  final bool random;

  /// A highlight to scroll to once the page is open.
  final int? highlight;

  /// Words to find on the page once it is open (from Findstow).
  final String? find;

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

  // Highlights and notes on this page.
  late int? _scrollTo = widget.highlight;
  Highlight? _pageNote;

  // Read aloud.
  bool _speaking = false;
  double _rate = 1.0;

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
    // Theme.of needs the widget to be in the tree: start after the first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  Future<void> _start() async {
    if (!mounted) return;
    try {
      await _web.initialize();
      await _web.setBackgroundColor(
        state.settings.darkPages ? const Color(0xFF202122) : Colors.white,
      );
      await _web.setPopupWindowPolicy(WebviewPopupWindowPolicy.sameWindow);
      await _web.addScriptToExecuteOnDocumentCreated(_linkScript);
      await _web.addScriptToExecuteOnDocumentCreated(_toolsScript);
      _darkId = await _web.addScriptToExecuteOnDocumentCreated(
        state.settings.darkPages ? _darkScript : _lightScript,
      );
      _subs.addAll([
        _web.url.listen(_onUrl),
        _web.title.listen(_onTitle),
        _web.loadingState.listen((s) {
          if (mounted) setState(() => _loading = s == LoadingState.loading);
          if (s == LoadingState.navigationCompleted) {
            _applyHighlights();
            _findOnOpen();
          }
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
      setState(() {
        _path = '';
        _speaking = false;
        _pageNote = null;
      });
      return;
    }
    final marked = await api.isBookmarked(bookId: ref.bookId, path: ref.path);
    if (!mounted) return;
    final moved = ref.path != _path || ref.bookId != _bookId;
    setState(() {
      _bookId = ref.bookId;
      _path = ref.path;
      _bookmarked = marked;
      if (moved) _speaking = false;
    });
    if (_title.isNotEmpty) _record();
    _applyHighlights();
  }

  // ------------------------------------------------------------ highlights and notes

  /// Mark this page's highlights, and find its note.
  Future<void> _applyHighlights() async {
    if (_path.isEmpty) return;
    final book = _bookId, path = _path;
    try {
      final list = await api.pageHighlights(bookId: book, path: path);
      if (!mounted || book != _bookId || path != _path) return;
      final marks = [
        for (final h in list)
          if (h.text.isNotEmpty) {'id': h.id, 'text': h.text, 'note': h.note},
      ];
      Highlight? note;
      for (final h in list) {
        if (h.text.isEmpty) note = h;
      }
      setState(() => _pageNote = note);
      final scroll = _scrollTo ?? -1;
      await _web.executeScript(
        'window.__libstowMark && window.__libstowMark(${jsonEncode(marks)}, $scroll)',
      );
      if (marks.isNotEmpty) _scrollTo = null;
    } catch (_) {}
  }

  /// Highlight the selected text; with nothing selected, write a note about the page.
  Future<void> _highlight() async {
    if (_path.isEmpty) return;
    final sel = await _web.executeScript('window.getSelection().toString()');
    final text = (sel is String ? sel : '').trim();
    if (!mounted) return;
    if (text.isEmpty) {
      await _editPageNote();
      return;
    }
    try {
      final id = await api.addHighlight(
        bookId: _bookId,
        path: _path,
        pageTitle: _pageTitle,
        text: text,
        note: '',
      );
      await _web.executeScript('window.getSelection().removeAllRanges()');
      await _applyHighlights();
      state.savedChanged.value++;
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: const Text(
              'Highlighted. Find it again in Highlights & notes.',
            ),
            persist: false,
            action: SnackBarAction(
              label: 'Add a note',
              onPressed: () async {
                final note = await editNote(context, '', quote: text);
                if (note == null) return;
                await api.setHighlightNote(id: id, note: note);
                state.savedChanged.value++;
                _applyHighlights();
              },
            ),
          ),
        );
    } catch (e) {
      _snack(cleanError(e));
    }
  }

  Future<void> _editPageNote() async {
    final current = _pageNote;
    final note = await editNote(
      context,
      current?.note ?? '',
      title: 'Note about “$_pageTitle”',
    );
    if (note == null) return;
    try {
      if (current != null) {
        await api.setHighlightNote(id: current.id, note: note);
      } else if (note.trim().isNotEmpty) {
        await api.addHighlight(
          bookId: _bookId,
          path: _path,
          pageTitle: _pageTitle,
          text: '',
          note: note,
        );
      }
      state.savedChanged.value++;
      await _applyHighlights();
      if (note.trim().isNotEmpty) _snack('Note saved');
    } catch (e) {
      _snack(cleanError(e));
    }
  }

  // ------------------------------------------------------------ read aloud

  Future<void> _toggleSpeech() async {
    if (_speaking) {
      await _web.executeScript(
        'window.__libstowSpeech && window.__libstowSpeech.stop()',
      );
      if (mounted) setState(() => _speaking = false);
      return;
    }
    final ok = await _web.executeScript(
      'window.__libstowSpeech ? window.__libstowSpeech.start($_rate) : false',
    );
    if (!mounted) return;
    if (ok == true) {
      setState(() => _speaking = true);
    } else {
      _snack('There\'s no text to read on this page');
    }
  }

  Future<void> _setRate(double rate) async {
    setState(() => _rate = rate);
    if (_speaking) {
      await _web.executeScript('window.__libstowSpeech.start($rate)');
    }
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
    if (m is Map && m['type'] == 'speech') {
      if (mounted) setState(() => _speaking = false);
      return;
    }
    if (m is Map && m['type'] == 'key') {
      switch (m['key']) {
        case 'f':
          setState(() => _finding = true);
        case 'd':
          _toggleBookmark();
        case 'h':
          _highlight();
        case 'l':
          _searchFocus.requestFocus();
        case 'escape':
          if (_finding) setState(() => _finding = false);
      }
      return;
    }
    if (m is Map && m['type'] == 'external' && m['url'] is String) {
      final url = m['url'] as String;
      api.openExternal(url: url).catchError((_) {});
      final video = isVideoLink(url);
      final keep = isWebLink(url) && hasStowApp(video ? 'Reelstow' : 'Sitestow');
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: const Text(
              'Opened in your browser (this link leaves the book)',
            ),
            duration: Duration(seconds: keep ? 6 : 2),
            persist: false,
            action: keep
                ? SnackBarAction(
                    label: video ? 'Download with Reelstow' : 'Save to Sitestow',
                    onPressed: () => _send(
                      video ? getWithReelstow(url) : saveToSitestow(url),
                    ),
                  )
                : null,
          ),
        );
    }
  }

  Future<void> _send(Future<String?> sending) async {
    final problem = await sending;
    if (problem != null && mounted) _snack(problem);
  }

  Future<String> _selection() async {
    final sel = await _web.executeScript('window.getSelection().toString()');
    return (sel is String ? sel : '').trim();
  }

  Future<void> _findEverywhere() async {
    final words = await _selection();
    if (!mounted) return;
    await _send(findEverywhere(words.isEmpty ? _pageTitle : words));
  }

  Future<void> _addToProject() async {
    final text = await _selection();
    if (!mounted) return;
    await _send(
      addToProject(
        title: _pageTitle,
        from: book?.info.title ?? '',
        text: text,
        link: stowLink('libstow://page', {
          'book': _bookId,
          'path': _path,
          'find': text.split(RegExp(r'\s+')).take(8).join(' '),
        }),
      ),
    );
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
    final script = dark ? _darkScript : _lightScript;
    _darkId = await _web.addScriptToExecuteOnDocumentCreated(script);
    await _web.executeScript(script);
    await _web.setBackgroundColor(
      dark ? const Color(0xFF202122) : Colors.white,
    );
    await state.saveSettings(state.settings.copyWith(darkPages: dark));
    setState(() {});
  }

  Future<void> _zoom(double z) async {
    final zoom = double.parse(z.clamp(0.5, 3.0).toStringAsFixed(2));
    await _web.setZoomFactor(zoom);
    await state.saveSettings(state.settings.copyWith(zoom: zoom));
    setState(() {});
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

  /// The words Findstow asked to find, once, when the first page is open.
  late String? _pendingFind = widget.find;

  Future<void> _findOnOpen() async {
    final q = _pendingFind?.trim() ?? '';
    _pendingFind = null;
    if (q.isEmpty || !mounted) return;
    _findField.text = q;
    setState(() => _finding = true);
    // Give the page a moment to lay out first.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (mounted) await _find();
  }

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
        const SingleActivator(LogicalKeyboardKey.keyH, control: true):
            _highlight,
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
              if (_pageNote != null)
                IconButton(
                  tooltip: 'Your note: ${_pageNote!.note}',
                  onPressed: _editPageNote,
                  icon: Icon(
                    Icons.sticky_note_2,
                    color: theme.colorScheme.tertiary,
                  ),
                ),
              IconButton(
                tooltip:
                    'Highlight the selected text (Ctrl+H).\n'
                    'With nothing selected: write a note about this page.',
                onPressed: _ready && _path.isNotEmpty ? _highlight : null,
                icon: const Icon(Icons.border_color_outlined),
              ),
              IconButton(
                tooltip: _speaking
                    ? 'Stop reading aloud'
                    : 'Read aloud from here',
                isSelected: _speaking,
                onPressed: _ready ? _toggleSpeech : null,
                icon: const Icon(Icons.volume_up_outlined),
                selectedIcon: Icon(
                  Icons.stop_circle,
                  color: theme.colorScheme.primary,
                ),
              ),
              IconButton(
                tooltip: 'Ask about this page',
                isSelected: _asking,
                onPressed: _ready ? _toggleAsk : null,
                icon: const Icon(Icons.auto_awesome_outlined),
                selectedIcon: Icon(
                  Icons.auto_awesome,
                  color: theme.colorScheme.primary,
                ),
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
                  if (hasStowApp('Findstow'))
                    MenuItemButton(
                      leadingIcon: const Icon(Icons.travel_explore),
                      onPressed: _findEverywhere,
                      child: const Text('Find the selection in Findstow'),
                    ),
                  if (hasStowApp('Homestow'))
                    MenuItemButton(
                      leadingIcon: const Icon(Icons.create_new_folder_outlined),
                      onPressed: _addToProject,
                      child: const Text('Add to a project…'),
                    ),
                  CheckboxMenuButton(
                    value: dark,
                    onChanged: (v) => _setDark(v ?? false),
                    child: const Text('Dark pages'),
                  ),
                  SubmenuButton(
                    leadingIcon: const Icon(Icons.record_voice_over_outlined),
                    menuChildren: [
                      for (final r in const [0.8, 1.0, 1.25, 1.5, 1.75])
                        RadioMenuButton<double>(
                          value: r,
                          groupValue: _rate,
                          onChanged: (v) => _setRate(v ?? 1.0),
                          child: Text(r == 1.0 ? 'Normal' : '$r×'),
                        ),
                    ],
                    child: const Text('Reading-aloud speed'),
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
    if (_askTurns.isNotEmpty && _askTurns.last.busy) {
      _askTurns.last.status = 'stopped';
    }
    final turn = AskTurn(q, scope: _pageTitle);
    setState(() => _askTurns.add(turn));
    _askField.clear();
    _askSub = api
        .askLibrary(
          question: q,
          bookIds: const [],
          pageBookId: _bookId,
          pagePath: _path,
        )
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
                Icon(
                  Icons.auto_awesome,
                  size: 20,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Ask about this page',
                    style: theme.textTheme.titleSmall,
                  ),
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
                text:
                    'A small AI that runs on this PC can summarise and explain pages. '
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
                                avatar: const Icon(
                                  Icons.chat_bubble_outline,
                                  size: 16,
                                ),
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
                              onStop: identical(t, _askTurns.last)
                                  ? _stopPageAnswer
                                  : null,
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
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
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
