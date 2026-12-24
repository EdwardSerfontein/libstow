import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'rust/api/app.dart' as api;
import 'rust/api/types.dart';

enum Section { library, catalog, bookmarks, history, search }

/// Errors from Rust arrive as "AnyhowException(message)": keep the message.
String cleanError(Object e) {
  var s = e.toString();
  final m = RegExp(r'^AnyhowException\((.*)\)$', dotAll: true).firstMatch(s);
  if (m != null) s = m.group(1)!;
  // Drop the stack trace anyhow adds.
  final i = s.indexOf('\n\nStack backtrace');
  if (i > 0) s = s.substring(0, i);
  return s.trim();
}

/// The catalog page's state, kept while switching sections.
class CatalogState {
  String query = '';
  String language = 'eng';
  String category = '';
  List<CatalogBook> results = [];
  int total = 0;
  bool loading = false;
  String? error;
  List<CatalogBook>? featured;
  String? featuredError;
  List<CatalogLanguage> languages = [];

  bool get browsing => query.isEmpty && category.isEmpty;
}

class AppState extends ChangeNotifier {
  AppSettings settings = const AppSettings(
    libraryDir: '',
    parallelDownloads: 2,
    checkUpdates: true,
    darkPages: false,
    zoom: 1,
    keepHistory: true,
  );
  List<Book> books = [];
  bool loaded = false;

  bool readerReady = false;
  ToolProgress? installing;
  String? installError;

  Section section = Section.library;

  // Search across books.
  String query = '';
  bool searching = false;
  List<Suggestion> titleHits = [];
  List<SearchGroup> groups = [];
  String? searchError;

  final catalog = CatalogState();

  /// Short notes for a snackbar ("Ray Charles is ready to read").
  final messages = StreamController<String>.broadcast();

  /// Bookmarks and history changed (reader → saved pages lists).
  final savedChanged = ValueNotifier<int>(0);

  StreamSubscription<LibraryEvent>? _events;
  Timer? _refreshTimer;
  int _searchSeq = 0;

  Future<void> start() async {
    try {
      settings = await api.start();
    } catch (e) {
      installError = cleanError(e);
    }
    readerReady = await api.readerInstalled();
    _events = api.watchLibrary().listen(_onEvent);
    await refresh();
    loaded = true;
    if (!readerReady) installReader();
    notifyListeners();
  }

  @override
  void dispose() {
    _events?.cancel();
    _refreshTimer?.cancel();
    messages.close();
    super.dispose();
  }

  void _onEvent(LibraryEvent e) {
    switch (e.kind) {
      case 'progress':
        final i = books.indexWhere((b) => b.info.id == e.bookId);
        if (i >= 0) {
          final b = books[i];
          books[i] = Book(
            info: b.info,
            state: e.message.startsWith('Checking')
                ? BookState.checking
                : b.state,
            path: b.path,
            iconPath: b.iconPath,
            local: b.local,
            downloaded: e.downloaded,
            speed: e.speed,
            error: e.message,
            addedAt: b.addedAt,
            lastOpened: b.lastOpened,
            update: b.update,
            replaces: b.replaces,
          );
          notifyListeners();
        }
      case 'ready':
        messages.add('“${e.message}” is ready to read');
        _scheduleRefresh();
      case 'updates':
        if (e.downloaded > 0) {
          messages.add(
            e.downloaded == 1
                ? 'A newer version of a book is available'
                : 'Newer versions of ${e.downloaded} books are available',
          );
        }
        _scheduleRefresh();
      default:
        _scheduleRefresh();
    }
  }

  void _scheduleRefresh() {
    _refreshTimer?.cancel();
    _refreshTimer = Timer(const Duration(milliseconds: 150), refresh);
  }

  Future<void> refresh() async {
    try {
      books = await api.books();
    } catch (_) {}
    notifyListeners();
  }

  List<Book> get readyBooks =>
      books.where((b) => b.state == BookState.ready).toList();

  List<Book> get downloading => books
      .where(
        (b) => const [
          BookState.queued,
          BookState.downloading,
          BookState.checking,
          BookState.paused,
          BookState.failed,
        ].contains(b.state),
      )
      .toList();

  Book? bookById(String id) {
    for (final b in books) {
      if (b.info.id == id) return b;
    }
    return null;
  }

  /// The library entry for a catalog book: same file, or an older version of it.
  Book? inLibrary(CatalogBook c) => bookById(c.id);

  int get updateCount => books.where((b) => b.update != null).length;

  void setSection(Section s) {
    section = s;
    notifyListeners();
  }

  // ------------------------------------------------------------ reader program

  void installReader() {
    installError = null;
    installing = const ToolProgress(
      stage: 'downloading',
      downloaded: 0,
      total: 0,
      message: '',
    );
    notifyListeners();
    api.installReader().listen((p) async {
      installing = p;
      if (p.stage == 'done') {
        installing = null;
        readerReady = true;
        await refresh();
      } else if (p.stage == 'error') {
        installing = null;
        installError = p.message;
      }
      notifyListeners();
    });
  }

  // ------------------------------------------------------------ library actions

  /// Runs an action; a failure is shown as a message.
  Future<bool> _run(Future<void> Function() f) async {
    try {
      await f();
      return true;
    } catch (e) {
      messages.add(cleanError(e));
      return false;
    } finally {
      await refresh();
    }
  }

  Future<bool> download(CatalogBook b) => _run(() => api.downloadBook(book: b));
  Future<bool> pause(String id) => _run(() => api.pauseDownload(id: id));
  Future<bool> resume(String id) => _run(() => api.resumeDownload(id: id));
  Future<bool> pauseAll() => _run(api.pauseAll);
  Future<bool> resumeAll() => _run(api.resumeAll);
  Future<bool> update(String id) => _run(() => api.updateBook(id: id));

  Future<bool> remove(String id, {required bool deleteFile}) async {
    final ok = await _run(() => api.removeBook(id: id, deleteFile: deleteFile));
    savedChanged.value++;
    return ok;
  }

  Future<void> addFiles() async {
    try {
      final problems = await api.addBookFiles();
      if (problems.isNotEmpty) messages.add(problems.join('\n'));
    } catch (e) {
      messages.add(cleanError(e));
    }
    await refresh();
  }

  Future<void> checkUpdates() async {
    try {
      final n = await api.checkUpdates();
      if (n == 0) messages.add('Your books are up to date');
    } catch (e) {
      messages.add(cleanError(e));
    }
    await refresh();
  }

  Future<void> saveSettings(AppSettings s) async {
    try {
      await api.saveSettings(settings: s);
      settings = s;
    } catch (e) {
      messages.add(cleanError(e));
    }
    notifyListeners();
  }

  // ------------------------------------------------------------ search

  Future<void> search(String q) async {
    query = q.trim();
    section = Section.search;
    final seq = ++_searchSeq;
    if (query.isEmpty) {
      titleHits = [];
      groups = [];
      searching = false;
      notifyListeners();
      return;
    }
    searching = true;
    searchError = null;
    notifyListeners();
    try {
      final results = await Future.wait([
        api.suggest(bookId: '', term: query, count: 8),
        api.searchBooks(query: query, bookIds: const [], perBook: 5),
      ]);
      if (seq != _searchSeq) return;
      titleHits = results[0] as List<Suggestion>;
      groups = results[1] as List<SearchGroup>;
    } catch (e) {
      if (seq != _searchSeq) return;
      searchError = cleanError(e);
      titleHits = [];
      groups = [];
    }
    searching = false;
    notifyListeners();
  }

  /// More results from one book in the current search.
  Future<void> moreResults(SearchGroup g) async {
    try {
      final more = await api.searchBook(
        bookId: g.bookId,
        query: query,
        start: g.hits.length,
        count: 20,
      );
      final i = groups.indexWhere((x) => x.bookId == g.bookId);
      if (i < 0) return;
      groups[i] = SearchGroup(
        bookId: g.bookId,
        bookTitle: g.bookTitle,
        total: g.total,
        hits: [...g.hits, ...more.hits],
        titlesOnly: g.titlesOnly,
        error: g.error,
      );
      notifyListeners();
    } catch (e) {
      messages.add(cleanError(e));
    }
  }

  // ------------------------------------------------------------ catalog

  Future<void> loadCatalogStart() async {
    final c = catalog;
    if (c.languages.isEmpty) {
      api
          .catalogLanguages()
          .then((l) {
            c.languages = l;
            notifyListeners();
          })
          .catchError((_) {});
    }
    if (c.featured == null) {
      c.featuredError = null;
      try {
        c.featured = await api.catalogFeatured();
        if (c.featured!.isEmpty) {
          c.featured = null;
          c.featuredError = "Couldn't reach the Kiwix library. Check the internet connection.";
        }
      } catch (e) {
        c.featuredError = cleanError(e);
      }
      notifyListeners();
    }
  }

  Future<void> searchCatalog({
    String? query,
    String? language,
    String? category,
    bool more = false,
  }) async {
    final c = catalog;
    if (query != null) c.query = query.trim();
    if (language != null) c.language = language;
    if (category != null) c.category = category;
    if (c.browsing) {
      c.results = [];
      c.total = 0;
      c.error = null;
      notifyListeners();
      return;
    }
    c.loading = true;
    c.error = null;
    if (!more) c.results = [];
    notifyListeners();
    try {
      final page = await api.catalogSearch(
        query: c.query,
        language: c.language,
        category: c.category,
        start: more ? c.results.length : 0,
        count: 40,
      );
      c.results = more ? [...c.results, ...page.books] : page.books;
      c.total = page.total.toInt();
    } catch (e) {
      c.error = cleanError(e);
    }
    c.loading = false;
    notifyListeners();
  }
}
