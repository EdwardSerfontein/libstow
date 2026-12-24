import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../rust/api/types.dart';

String formatSize(num bytes) {
  final b = bytes.toDouble();
  if (b >= 1e9) return '${(b / 1e9).toStringAsFixed(b >= 1e11 ? 0 : 1)} GB';
  if (b >= 1e6) return '${(b / 1e6).round()} MB';
  if (b >= 1e3) return '${(b / 1e3).round()} KB';
  return '${b.round()} bytes';
}

String formatCount(num n) {
  final v = n.toInt();
  if (v >= 1000000) {
    return '${(v / 1000000).toStringAsFixed(v >= 10000000 ? 0 : 1)} million';
  }
  if (v >= 10000) return '${(v / 1000).round()}k';
  if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}k';
  return '$v';
}

String formatDuration(int seconds) {
  if (seconds < 60) return '${seconds}s';
  final m = seconds ~/ 60;
  if (m < 60) return '$m min';
  final h = m ~/ 60;
  return '$h h ${m % 60} min';
}

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// "2026-11-18" → "Nov 2026".
String formatMonth(String date) {
  final parts = date.split('-');
  if (parts.length < 2) return date;
  final m = int.tryParse(parts[1]) ?? 0;
  if (m < 1 || m > 12) return date;
  return '${_months[m - 1]} ${parts[0]}';
}

String formatTime(int millis) {
  final t = DateTime.fromMillisecondsSinceEpoch(millis);
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

String formatWhen(int millis) {
  final t = DateTime.fromMillisecondsSinceEpoch(millis);
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(t.year, t.month, t.day);
  final hm =
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  final diff = today.difference(day).inDays;
  if (diff == 0) return 'Today $hm';
  if (diff == 1) return 'Yesterday $hm';
  return '${t.day} ${_months[t.month - 1]} ${t.year}';
}

/// Words for a book's flavour.
String flavourLabel(String flavour) => switch (flavour) {
  'maxi' => 'With pictures',
  'nopic' => 'No pictures',
  'mini' => 'Introductions only',
  _ => 'Complete',
};

String flavourHelp(String flavour) => switch (flavour) {
  'maxi' => 'Every article, with pictures',
  'nopic' => 'Every article, text only: about half the size',
  'mini' => 'The opening section of each article: smallest',
  _ => '',
};

const _languageNames = {
  'eng': 'English',
  'fra': 'Français',
  'deu': 'Deutsch',
  'spa': 'Español',
  'por': 'Português',
  'ita': 'Italiano',
  'nld': 'Nederlands',
  'afr': 'Afrikaans',
  'rus': 'Русский',
  'ara': 'العربية',
  'zho': '中文',
  'jpn': '日本語',
  'kor': '한국어',
  'hin': 'हिन्दी',
  'pol': 'Polski',
  'tur': 'Türkçe',
  'swe': 'Svenska',
  'ukr': 'Українська',
  'fas': 'فارسی',
  'heb': 'עברית',
  'ind': 'Bahasa Indonesia',
  'vie': 'Tiếng Việt',
  'zul': 'isiZulu',
  'xho': 'isiXhosa',
  'swa': 'Kiswahili',
  'mul': 'Several languages',
};

String languageName(String codes, [List<CatalogLanguage> known = const []]) {
  final names = codes.split(',').where((c) => c.isNotEmpty).map((c) {
    for (final l in known) {
      if (l.code == c) return l.name;
    }
    return _languageNames[c] ?? c;
  }).toList();
  return names.join(', ');
}

const categoryNames = {
  'wikipedia': 'Wikipedia',
  'wiktionary': 'Dictionaries (Wiktionary)',
  'stack_exchange': 'Questions & answers (Stack Exchange)',
  'other': 'Guides, docs and more',
  'gutenberg': 'Books (Project Gutenberg)',
  'wikibooks': 'Textbooks (Wikibooks)',
  'wikivoyage': 'Travel (Wikivoyage)',
  'ted': 'Talks (TED)',
  'ifixit': 'Repair guides (iFixit)',
  'iFixit': 'Repair guides (iFixit)',
  'wikiquote': 'Quotes (Wikiquote)',
  'wikisource': 'Source texts (Wikisource)',
  'wikiversity': 'Courses (Wikiversity)',
  'phet': 'Science simulations (PhET)',
  'mooc': 'Courses',
  'vikidia': 'Encyclopedia for children (Vikidia)',
};

/// A book's picture: the saved icon, a catalog address, or a placeholder.
class BookIcon extends StatelessWidget {
  const BookIcon({super.key, this.file = '', this.url = '', this.size = 48});

  final String file;
  final String url;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final placeholder = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(size / 5),
      ),
      child: Icon(
        Icons.menu_book_outlined,
        size: size * 0.55,
        color: scheme.onSecondaryContainer,
      ),
    );
    Widget? image;
    if (file.isNotEmpty && File(file).existsSync()) {
      image = Image.file(
        File(file),
        width: size,
        height: size,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => placeholder,
      );
    } else if (url.startsWith('http')) {
      image = Image.network(
        url,
        width: size,
        height: size,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => placeholder,
      );
    }
    if (image == null) return placeholder;
    return ClipRRect(
      borderRadius: BorderRadius.circular(size / 6),
      child: SizedBox(width: size, height: size, child: image),
    );
  }
}

/// Text with [matched] words highlighted.
Widget snippetText(
  BuildContext context,
  String text, {
  int maxLines = 3,
  TextStyle? style,
}) {
  final theme = Theme.of(context);
  final base = style ?? theme.textTheme.bodyMedium!;
  final strong = base.copyWith(
    fontWeight: FontWeight.w700,
    color: theme.colorScheme.onSurface,
    backgroundColor: theme.colorScheme.primaryContainer.withValues(alpha: 0.6),
  );
  final spans = <TextSpan>[];
  final re = RegExp(r'\[([^\]]*)\]');
  var i = 0;
  for (final m in re.allMatches(text)) {
    if (m.start > i) spans.add(TextSpan(text: text.substring(i, m.start)));
    spans.add(TextSpan(text: m.group(1), style: strong));
    i = m.end;
  }
  if (i < text.length) spans.add(TextSpan(text: text.substring(i)));
  return Text.rich(
    TextSpan(style: base, children: spans),
    maxLines: maxLines,
    overflow: TextOverflow.ellipsis,
  );
}

/// A centered note for empty lists.
class EmptyNote extends StatelessWidget {
  const EmptyNote({
    super.key,
    required this.icon,
    required this.title,
    this.text = '',
    this.action,
  });

  final IconData icon;
  final String title;
  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 56, color: theme.colorScheme.outline),
              const SizedBox(height: 16),
              Text(
                title,
                style: theme.textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              if (text.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  text,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              if (action != null) ...[const SizedBox(height: 20), action!],
            ],
          ),
        ),
      ),
    );
  }
}
