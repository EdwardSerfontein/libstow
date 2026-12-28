import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'rust/api/app.dart' as api;
import 'rust/api/types.dart';

enum Section { library, ask, catalog, bookmarks, highlights, history, search }

extension AppSettingsCopy on AppSettings {
  AppSettings copyWith({
    String? libraryDir,
    int? parallelDownloads,
    bool? checkUpdates,
    bool? darkPages,
    double? zoom,
    bool? keepHistory,
    String? aiModel,
    int? speedLimit,
  }) => AppSettings(
    libraryDir: libraryDir ?? this.libraryDir,
    parallelDownloads: parallelDownloads ?? this.parallelDownloads,
    checkUpdates: checkUpdates ?? this.checkUpdates,
    darkPages: darkPages ?? this.darkPages,
    zoom: zoom ?? this.zoom,
    keepHistory: keepHistory ?? this.keepHistory,
    aiModel: aiModel ?? this.aiModel,
    speedLimit: speedLimit ?? this.speedLimit,
  );
}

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

/// One question and its answer.
class AskTurn {
  AskTurn(this.question, {this.bookIds = const [], this.scope = ''});

  final String question;
  final List<String> bookIds;

  /// What was searched, for display ("All books", "Python Docs").
  final String scope;

  /// searching, starting, reading, writing, done, stopped or error.
  String status = 'searching';
  String answer = '';
  List<AskSource> sources = [];

  /// Expected seconds to read the sources (while "reading").
  int estimate = 0;
  DateTime readingSince = DateTime.now();
  String error = '';

  bool get busy =>
      const ['searching', 'starting', 'reading', 'writing'].contains(status);

  void apply(AskEvent e) {
    switch (e.kind) {
      case 'sources':
        sources = e.sources;
      case 'reading':
        status = 'reading';
        estimate = e.seconds.toInt();
        readingSince = DateTime.now();
      case 'starting':
        status = 'starting';
      case 'writing':
        status = 'writing';
      case 'text':
        answer += e.text;
      case 'done':
        status = 'done';
        answer = answer.trim();
      case 'stopped':
        status = 'stopped';
      case 'error':
        status = 'error';
        error = e.message;
      case 'searching':
        status = 'searching';
    }
  }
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
    aiModel: 'careful',
    speedLimit: 0,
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

  /// A corrected spelling when a search found nothing.
  String didYouMean = '';

  /// Show the results of one book only ('' = all books).
  String searchFilter = '';
  List<String> recentSearches = [];

  /// The latest page read in each of the last few books.
  List<SavedPage> continueReading = [];

  /// Free space where new books are saved.
  DiskSpace? space;

  /// Sharing on the home network (null = not loaded yet).
  ShareStatus? share;
  bool shareBusy = false;

  /// A book to open in the reader (from Explorer or the command line); the home page
  /// opens it and sets this back to null.
  final openRequest = ValueNotifier<String?>(null);

  /// A page to show in the reader (a link from Findstow).
  final pageRequest = ValueNotifier<PageLink?>(null);
  final List<String> _pendingFiles = [];

  final catalog = CatalogState();

  // Ask your library.
  AiStatus? ai;
  ToolProgress? aiInstalling;
  String? aiInstallError;
  final List<AskTurn> askTurns = [];
  StreamSubscription<AskEvent>? _askSub;

  /// Short notes for a snackbar ("Ray Charles is ready to read").
  final messages = StreamController<String>.broadcast();

  /// Bookmarks and history changed (reader → saved pages lists).
  final savedChanged = ValueNotifier<int>(0);

  StreamSubscription<LibraryEvent>? _events;
  Timer? _refreshTimer;
  int _searchSeq = 0;

  Future<void> start({List<String> files = const []}) async {
    try {
      settings = await api.start();
    } catch (e) {
      installError = cleanError(e);
    }
    readerReady = await api.readerInstalled();
    _events = api.watchLibrary().listen(_onEvent);
    savedChanged.addListener(_loadRecent);
    await refresh();
    _loadRecent();
    api
        .recentSearches()
        .then((r) {
          recentSearches = r;
          notifyListeners();
        })
        .catchError((_) {});
    loaded = true;
    if (!readerReady) installReader();
    notifyListeners();
    if (files.isNotEmpty) openFiles(files);
  }

  Future<void> _loadRecent() async {
    try {
      final pages = await api.history(limit: 200);
      final seen = <String>{};
      continueReading = [
        for (final p in pages)
          if (seen.add(p.bookId) &&
              bookById(p.bookId)?.state == BookState.ready)
            p,
      ].take(4).toList();
      notifyListeners();
    } catch (_) {}
  }

  /// Open .zim files: add the new ones and show the first in the reader. A
  /// `libstow://page?book=…&path=…` link (from Findstow) opens that page instead.
  Future<void> openFiles(List<String> files) async {
    final link = files.map(PageLink.parse).whereType<PageLink>().firstOrNull;
    if (link != null) {
      section = Section.library;
      notifyListeners();
      pageRequest.value = link;
      return;
    }
    final zims = files.where((f) => f.toLowerCase().endsWith('.zim')).toList();
    if (zims.isEmpty) return;
    if (!readerReady) {
      _pendingFiles.addAll(zims);
      messages.add('The book opens when the reader is ready');
      return;
    }
    try {
      final r = await api.openBookFiles(paths: zims);
      if (r.problems.isNotEmpty) messages.add(r.problems.join('\n'));
      await refresh();
      if (r.bookIds.isNotEmpty) {
        section = Section.library;
        notifyListeners();
        openRequest.value = r.bookIds.first;
      }
    } catch (e) {
      messages.add(cleanError(e));
    }
  }

  // ------------------------------------------------------------ sharing

  Future<void> loadShare() async {
    share = await api.sharingStatus();
    notifyListeners();
  }

  Future<void> startSharing() async {
    shareBusy = true;
    notifyListeners();
    try {
      share = await api.startSharing();
    } catch (e) {
      share = ShareStatus(
        sharing: false,
        url: '',
        qr: const [],
        qrWidth: 0,
        error: cleanError(e),
      );
    }
    shareBusy = false;
    notifyListeners();
  }

  Future<void> stopSharing() async {
    await api.stopSharing();
    share = await api.sharingStatus();
    notifyListeners();
  }

  @override
  void dispose() {
    _events?.cancel();
    _askSub?.cancel();
    _refreshTimer?.cancel();
    messages.close();
    openRequest.dispose();
    pageRequest.dispose();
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
    try {
      space = await api.diskSpace(path: settings.libraryDir);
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
    if (s == Section.ask) {
      loadAi().then((_) {
        if (ai?.ready ?? false) api.warmUpAi();
      });
    }
  }

  // ------------------------------------------------------------ ask your library

  Future<void> loadAi() async {
    try {
      ai = await api.aiStatus();
    } catch (e) {
      aiInstallError = cleanError(e);
    }
    notifyListeners();
  }

  void installAi(String model) {
    aiInstallError = null;
    aiInstalling = const ToolProgress(
      stage: 'downloading',
      downloaded: 0,
      total: 0,
      message: '',
    );
    notifyListeners();
    api
        .installAi(model: model)
        .listen(
          (p) async {
            aiInstalling = p;
            if (p.stage == 'done') {
              aiInstalling = null;
              settings = await api.settings();
              await loadAi();
              api.warmUpAi();
            } else if (p.stage == 'error') {
              aiInstalling = null;
              aiInstallError = p.message;
            }
            notifyListeners();
          },
          onError: (Object e) {
            aiInstalling = null;
            aiInstallError = cleanError(e);
            notifyListeners();
          },
        );
  }

  Future<void> useAiModel(String key) async {
    await saveSettings(settings.copyWith(aiModel: key));
    await loadAi();
  }

  Future<void> removeAiModel(String key) async {
    try {
      await api.removeAiModel(model: key);
    } catch (e) {
      messages.add(cleanError(e));
    }
    await loadAi();
  }

  bool get answering => askTurns.isNotEmpty && askTurns.last.busy;

  void ask(
    String question, {
    List<String> bookIds = const [],
    String scope = '',
  }) {
    final q = question.trim();
    if (q.isEmpty) return;
    _askSub?.cancel();
    if (answering) askTurns.last.status = 'stopped';
    final turn = AskTurn(q, bookIds: bookIds, scope: scope);
    askTurns.add(turn);
    notifyListeners();
    _askSub = api
        .askLibrary(question: q, bookIds: bookIds, pageBookId: '', pagePath: '')
        .listen((e) {
          turn.apply(e);
          notifyListeners();
        });
  }

  void stopAnswer() {
    api.stopAnswer();
    if (answering) {
      askTurns.last.status = 'stopped';
      notifyListeners();
    }
  }

  void clearAnswers() {
    stopAnswer();
    askTurns.clear();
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
        // A page asked for before the reader was ready.
        final link = pageRequest.value;
        if (link != null) {
          pageRequest.value = null;
          pageRequest.value = link;
        }
        if (_pendingFiles.isNotEmpty) {
          final files = List<String>.of(_pendingFiles);
          _pendingFiles.clear();
          openFiles(files);
        }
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
      final folderChanged = s.libraryDir != settings.libraryDir;
      await api.saveSettings(settings: s);
      settings = s;
      if (!s.keepHistory) {
        recentSearches = [];
        continueReading = [];
      }
      if (folderChanged) await refresh();
    } catch (e) {
      messages.add(cleanError(e));
    }
    notifyListeners();
  }

  // ------------------------------------------------------------ search

  Future<void> search(String q) async {
    final changed = q.trim() != query;
    query = q.trim();
    section = Section.search;
    final seq = ++_searchSeq;
    if (changed) searchFilter = '';
    didYouMean = '';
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
      if (titleHits.isEmpty && groups.every((g) => g.total == 0)) {
        searching = false;
        notifyListeners();
        final fixed = await api.didYouMean(query: query);
        if (seq != _searchSeq) return;
        didYouMean = fixed.toLowerCase() == query.toLowerCase() ? '' : fixed;
      }
    } catch (e) {
      if (seq != _searchSeq) return;
      searchError = cleanError(e);
      titleHits = [];
      groups = [];
    }
    searching = false;
    notifyListeners();
  }

  /// Keep the current search in the recent list (on Enter, or when a result is opened).
  Future<void> rememberSearch() async {
    if (query.isEmpty || !settings.keepHistory) return;
    try {
      await api.addRecentSearch(query: query);
      recentSearches = await api.recentSearches();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> clearRecentSearches() async {
    await api.clearRecentSearches();
    recentSearches = [];
    notifyListeners();
  }

  void filterSearch(String bookId) {
    searchFilter = bookId;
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

/// A `libstow://page?book=<id>&path=<path>[&highlight=<id>][&find=<words>]` link.
class PageLink {
  const PageLink({required this.bookId, required this.path, this.highlight, this.find});

  final String bookId;
  final String path;
  final int? highlight;
  final String? find;

  static PageLink? parse(String text) {
    if (!text.toLowerCase().startsWith('libstow://')) return null;
    final uri = Uri.tryParse(text.trim());
    final book = uri?.queryParameters['book'] ?? '';
    if (uri == null || uri.host != 'page' || book.isEmpty) return null;
    final find = uri.queryParameters['find'];
    return PageLink(
      bookId: book,
      path: uri.queryParameters['path'] ?? '',
      highlight: int.tryParse(uri.queryParameters['highlight'] ?? ''),
      find: find == null || find.trim().isEmpty ? null : find,
    );
  }
}
