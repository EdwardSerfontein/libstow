//! "Ask your library": find the passages in your books that answer a question, then have
//! the local AI write a short answer from them, citing each source by number.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

use anyhow::Result;

use crate::api::types::{AskEvent, AskSource, Book, BookState};
use crate::engine::{ai, library, search, server, tools};

static GENERATION: AtomicU64 = AtomicU64::new(0);

/// Stop the answer being written (if any).
pub fn cancel() {
    GENERATION.fetch_add(1, Ordering::SeqCst);
}

const SYSTEM: &str = "You answer questions using only the numbered sources below. \
After each fact, write the number of the source it comes from in square brackets, like [1]. \
If the sources don't answer the question, say: \"I couldn't find this in your library.\" \
Don't add facts that aren't in the sources. Keep the answer short: a few sentences, \
or a short list when the question asks for steps.";

const SYSTEM_PAGE: &str = "You answer questions about the page below, using only what it says. \
If the page doesn't answer the question, say so. Keep the answer short: a few sentences, \
or a short list when the question asks for steps.";

/// Answer `question` from the ready books (or only `book_ids`), or from one page when
/// `page_book`/`page_path` are given. Events go to `emit` as the work goes on.
pub fn ask(
    question: &str,
    book_ids: &[String],
    page_book: &str,
    page_path: &str,
    emit: &dyn Fn(AskEvent),
) {
    let generation = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    let current = || GENERATION.load(Ordering::SeqCst) == generation;
    let event = |kind: &str| AskEvent {
        kind: kind.into(),
        ..Default::default()
    };
    let result = (|| -> Result<()> {
        let lib = library::get()?;
        let model = lib.settings().ai_model;
        if !ai::engine_installed() || !ai::model_installed(&model) {
            anyhow::bail!("The AI isn't set up yet.");
        }
        let budget = ai::spec(&model).budget_words;
        emit(event("searching"));
        let on_page = !page_book.is_empty();
        let sources = if on_page {
            page_sources(question, page_book, page_path, budget)?
        } else {
            let books: Vec<Book> = lib
                .books()
                .into_iter()
                .filter(|b| b.state == BookState::Ready)
                .filter(|b| book_ids.is_empty() || book_ids.contains(&b.info.id))
                .collect();
            if books.is_empty() {
                anyhow::bail!("There are no books in your library yet.");
            }
            find_sources(question, &books, budget)?
        };
        if !current() {
            return Ok(());
        }
        emit(AskEvent {
            kind: "sources".into(),
            sources: sources.clone(),
            ..Default::default()
        });
        if sources.is_empty() {
            emit(AskEvent {
                kind: "text".into(),
                text: "I couldn't find anything about this in your library. Try other words, \
                       or get a book that covers it."
                    .into(),
                ..Default::default()
            });
            return Ok(());
        }
        let prompt = build_prompt(question, &sources, on_page);
        // Rough time to read the sources, from the speed of the last answer.
        let tokens = ((prompt.split_whitespace().count() + 90) as f64 * 1.6) as i64;
        let speed = *LAST_SPEED.lock().unwrap();
        let read_rate = if speed.read > 1.0 { speed.read } else { 25.0 };
        emit(AskEvent {
            kind: "reading".into(),
            seconds: (tokens as f64 / read_rate).ceil() as i64,
            ..Default::default()
        });
        let started = Instant::now();
        let mut first = true;
        let measured = ai::chat(
            &model,
            if on_page { SYSTEM_PAGE } else { SYSTEM },
            &prompt,
            450,
            &|| emit(event("starting")),
            &mut |t| {
                if first {
                    first = false;
                    emit(AskEvent {
                        kind: "writing".into(),
                        seconds: started.elapsed().as_secs() as i64,
                        ..Default::default()
                    });
                }
                emit(AskEvent {
                    kind: "text".into(),
                    text: t.to_string(),
                    ..Default::default()
                });
            },
            &current,
        )?;
        if measured.read > 0.0 {
            *LAST_SPEED.lock().unwrap() = measured;
        }
        Ok(())
    })();
    if !current() {
        emit(event("stopped"));
        return;
    }
    match result {
        Ok(()) => emit(event("done")),
        Err(e) => emit(AskEvent {
            kind: "error".into(),
            message: format!("{e:#}"),
            ..Default::default()
        }),
    }
}

static LAST_SPEED: std::sync::Mutex<ai::Speed> = std::sync::Mutex::new(ai::Speed { read: 0.0, write: 0.0 });

fn build_prompt(question: &str, sources: &[AskSource], on_page: bool) -> String {
    let mut s = String::new();
    if on_page {
        let src = &sources[0];
        s.push_str(&format!("Page: {} ({})\n{}\n\n", src.title, src.book_title, src.excerpt));
    } else {
        s.push_str("Sources:\n\n");
        for src in sources {
            s.push_str(&format!(
                "[{}] {} ({})\n{}\n\n",
                src.number, src.title, src.book_title, src.excerpt
            ));
        }
    }
    s.push_str("Question: ");
    s.push_str(question.trim());
    s
}

// ------------------------------------------------------------ finding passages

const STOP: &[&str] = &[
    "a", "about", "after", "all", "also", "am", "an", "and", "any", "are", "as", "at", "be",
    "because", "been", "before", "being", "between", "both", "but", "by", "can", "could", "did",
    "do", "does", "doing", "done", "for", "from", "get", "give", "had", "has", "have", "having",
    "he", "her", "here", "him", "his", "how", "i", "if", "in", "into", "is", "it", "its", "just",
    "know", "like", "make", "me", "mean", "means", "more", "most", "much", "my", "need", "no",
    "not", "of", "on", "one", "or", "other", "our", "out", "over", "please", "should", "so",
    "some", "such", "tell", "than", "that", "the", "their", "them", "then", "there", "these",
    "they", "this", "those", "to", "too", "up", "use", "used", "using", "very", "want", "was",
    "way", "we", "were", "what", "whats", "when", "where", "which", "while", "who", "whom", "why",
    "will", "with", "would", "you", "your", "explain", "describe", "difference", "best",
    "good", "happens", "happen", "work", "works", "thing", "things", "really", "many",
];

/// The words that matter in a question, most telling (longest) first, keeping their order
/// among equals. "How do I remove an item from a list?" → remove, item, list.
pub fn keywords(question: &str) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut words: Vec<String> = question
        .split(|c: char| !(c.is_alphanumeric() || c == '\'' || c == '-' || c == '_' || c == '.'))
        .map(|w| w.trim_matches(|c: char| c == '\'' || c == '-' || c == '.').to_string())
        .map(|w| w.strip_suffix("'s").map(str::to_string).unwrap_or(w))
        .filter(|w| !w.is_empty())
        .filter(|w| !STOP.contains(&w.to_lowercase().as_str()))
        .filter(|w| w.chars().count() > 1 || w.chars().all(|c| c.is_ascii_digit()))
        .filter(|w| seen.insert(w.to_lowercase()))
        .collect();
    words.truncate(8);
    words
}

/// Words with a capital letter not at the start of the question, joined: "Ray Charles".
fn name_phrase(question: &str) -> Option<String> {
    let mut best: Vec<&str> = vec![];
    let mut run: Vec<&str> = vec![];
    for (i, w) in question.split_whitespace().enumerate() {
        let w = w.trim_matches(|c: char| !c.is_alphanumeric());
        let capital = w.chars().next().map(|c| c.is_uppercase()).unwrap_or(false);
        let _ = i;
        if capital && !STOP.contains(&w.to_lowercase().as_str()) {
            run.push(w);
        } else {
            if run.len() > best.len() {
                best = std::mem::take(&mut run);
            }
            run.clear();
        }
    }
    if run.len() > best.len() {
        best = run;
    }
    (!best.is_empty()).then(|| best.join(" "))
}

/// Ways to search for the keywords, from all of them to fewer: kiwix's search needs every
/// word to be on a page, so a long question often finds nothing until words are dropped.
fn query_variants(words: &[String]) -> Vec<String> {
    let mut out: Vec<String> = vec![];
    let n = words.len();
    if n == 0 {
        return out;
    }
    out.push(words.join(" "));
    // Drop one word at a time, the shortest (least telling) first.
    if n > 2 {
        let mut order: Vec<usize> = (0..n).collect();
        order.sort_by_key(|&i| words[i].chars().count());
        for &drop in order.iter().take(3) {
            out.push(
                words
                    .iter()
                    .enumerate()
                    .filter(|(i, _)| *i != drop)
                    .map(|(_, w)| w.as_str())
                    .collect::<Vec<_>>()
                    .join(" "),
            );
        }
    }
    // The two most telling words, then each of them alone.
    if n > 1 {
        let mut by_len: Vec<&String> = words.iter().collect();
        by_len.sort_by_key(|w| std::cmp::Reverse(w.chars().count()));
        out.push(format!("{} {}", by_len[0], by_len[1]));
        out.push(by_len[0].clone());
        out.push(by_len[1].clone());
    }
    let mut seen = HashSet::new();
    out.retain(|q| seen.insert(q.to_lowercase()));
    out
}

#[derive(Clone)]
struct Candidate {
    book_id: String,
    book_title: String,
    title: String,
    path: String,
    /// Higher is better: earlier in a stricter search, or a title match.
    rank: f64,
}

fn find_sources(question: &str, books: &[Book], budget: usize) -> Result<Vec<AskSource>> {
    let words = keywords(question);
    if words.is_empty() {
        return Ok(vec![]);
    }
    server::base_url()?;
    let variants = query_variants(&words);
    let phrase = name_phrase(question);
    let handles: Vec<_> = books
        .iter()
        .map(|b| {
            let (id, title) = (b.info.id.clone(), b.info.title.clone());
            let variants = variants.clone();
            let words = words.clone();
            let phrase = phrase.clone();
            std::thread::spawn(move || book_candidates(&id, &title, &variants, &words, phrase.as_deref()))
        })
        .collect();
    let mut all: Vec<Candidate> = handles
        .into_iter()
        .filter_map(|h| h.join().ok())
        .flatten()
        .collect();
    all.sort_by(|a, b| b.rank.partial_cmp(&a.rank).unwrap_or(std::cmp::Ordering::Equal));
    let mut seen = HashSet::new();
    all.retain(|c| seen.insert((c.book_id.clone(), c.path.clone())));
    all.truncate(8);

    // Read the pages and keep each one's best passage.
    let handles: Vec<_> = all
        .into_iter()
        .map(|c| {
            let words = words.clone();
            std::thread::spawn(move || {
                let text = page_text(&c.book_id, &c.path).ok()?;
                let (passage, score) = best_passage(&text, &words, 190)?;
                Some((c, passage, score))
            })
        })
        .collect();
    let mut found: Vec<(Candidate, String, f64)> = handles
        .into_iter()
        .filter_map(|h| h.join().ok().flatten())
        .collect();
    // Order by how well the passage matches, helped a little by the search's own ranking.
    found.sort_by(|a, b| {
        (b.2 + b.0.rank * 0.15)
            .partial_cmp(&(a.2 + a.0.rank * 0.15))
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    let best = found.first().map(|f| f.2).unwrap_or(0.0);
    let mut out = vec![];
    let mut used = 0;
    for (c, passage, score) in found {
        // Leave out weak matches once there's a good one.
        if score < best * 0.35 || score <= 0.0 {
            continue;
        }
        let n = passage.split_whitespace().count();
        if used + n > budget && !out.is_empty() {
            continue;
        }
        used += n;
        out.push(AskSource {
            number: out.len() as u32 + 1,
            book_id: c.book_id,
            book_title: c.book_title,
            title: c.title,
            path: c.path,
            excerpt: passage,
        });
        if out.len() >= 4 {
            break;
        }
    }
    Ok(out)
}

fn book_candidates(
    book_id: &str,
    book_title: &str,
    variants: &[String],
    words: &[String],
    phrase: Option<&str>,
) -> Vec<Candidate> {
    let mut out = vec![];
    // Pages named after what's asked about are usually the best source.
    let mut title_terms: Vec<String> = vec![];
    if let Some(p) = phrase {
        title_terms.push(p.to_string());
    }
    title_terms.push(words.join(" "));
    for term in title_terms {
        if let Ok(s) = search::suggest(book_id, book_title, &term, 3) {
            for (i, s) in s.into_iter().enumerate() {
                let exact = s.title.to_lowercase() == term.to_lowercase();
                out.push(Candidate {
                    book_id: book_id.into(),
                    book_title: book_title.into(),
                    title: s.title,
                    path: s.path,
                    rank: if exact { 4.0 } else { 2.5 - i as f64 * 0.5 },
                });
            }
        }
    }
    // Full-text: the strictest search that finds something.
    let mut got = 0;
    for (vi, q) in variants.iter().enumerate() {
        let g = search::search_book(book_id, book_title, q, 0, 5);
        if g.titles_only || !g.error.is_empty() {
            break;
        }
        for (i, h) in g.hits.into_iter().enumerate() {
            out.push(Candidate {
                book_id: book_id.into(),
                book_title: book_title.into(),
                title: h.title,
                path: h.path,
                rank: 3.0 - vi as f64 * 0.6 - i as f64 * 0.3,
            });
            got += 1;
        }
        if got >= 3 {
            break;
        }
    }
    out
}

/// For "Ask about this page": the page's best passages for the question, or its start.
fn page_sources(question: &str, book_id: &str, path: &str, budget: usize) -> Result<Vec<AskSource>> {
    server::base_url()?;
    let lib = library::get()?;
    let book_title = lib.book(book_id).map(|b| b.info.title).unwrap_or_default();
    let (title, text) = page_text_titled(book_id, path)?;
    let words = keywords(question);
    let general = words.is_empty()
        || ["summar", "overview", "main point", "about this", "key point", "tl;dr", "simpl"]
            .iter()
            .any(|w| question.to_lowercase().contains(w));
    let excerpt = if general {
        first_words(&text, budget)
    } else {
        // The best part of the page, plus its beginning for context.
        let intro = first_words(&text, 120);
        let (passage, _) = best_passage(&text, &words, budget.saturating_sub(120)).unwrap_or_default();
        if passage.is_empty() || intro.contains(&passage[..passage.len().min(60)]) {
            first_words(&text, budget + 100)
        } else {
            format!("{intro}\n…\n{passage}")
        }
    };
    Ok(vec![AskSource {
        number: 1,
        book_id: book_id.into(),
        book_title,
        title,
        path: path.into(),
        excerpt,
    }])
}

fn first_words(paragraphs: &[String], limit: usize) -> String {
    let mut out = vec![];
    let mut n = 0;
    for p in paragraphs {
        let w = p.split_whitespace().count();
        if n + w > limit && !out.is_empty() {
            break;
        }
        out.push(p.clone());
        n += w;
        if n >= limit {
            break;
        }
    }
    out.join("\n")
}

fn page_text(book_id: &str, path: &str) -> Result<Vec<String>> {
    Ok(page_text_titled(book_id, path)?.1)
}

/// The readable paragraphs of a page (and its title), without menus and scripts.
fn page_text_titled(book_id: &str, path: &str) -> Result<(String, Vec<String>)> {
    let base = server::base_url()?;
    let content = server::content_name(book_id)?;
    let html = tools::quick_client()?
        .get(format!("{base}/content/{content}/{}", path.trim_start_matches('/')))
        .send()?
        .error_for_status()?
        .text()?;
    Ok(html_paragraphs(&html))
}

pub fn html_paragraphs(html: &str) -> (String, Vec<String>) {
    let title = between(html, "<title>", "</title>")
        .map(|t| decode(&strip_tags(t)).trim().to_string())
        .unwrap_or_default();
    let mut s = html.to_string();
    if let Some(i) = s.find("<body") {
        s = s[i..].to_string();
    }
    for tag in ["script", "style", "noscript", "svg", "math", "nav", "footer", "sup", "table"] {
        s = remove_elements(&s, tag);
    }
    // Block elements end a paragraph.
    let mut marked = String::with_capacity(s.len());
    let mut rest = s.as_str();
    while let Some(i) = rest.find('<') {
        marked.push_str(&rest[..i]);
        let Some(j) = rest[i..].find('>') else {
            break;
        };
        let tag = rest[i + 1..i + j].trim_start_matches('/').to_lowercase();
        let name: String = tag.chars().take_while(|c| c.is_alphanumeric()).collect();
        if matches!(
            name.as_str(),
            "p" | "div" | "li" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "br" | "tr" | "dd" | "dt"
                | "pre" | "blockquote" | "section" | "ul" | "ol" | "dl" | "figcaption"
        ) {
            marked.push('\n');
        } else if name == "td" || name == "th" {
            marked.push(' ');
        }
        rest = &rest[i + j + 1..];
    }
    marked.push_str(rest);
    let text = decode(&marked);
    let paragraphs = text
        .split('\n')
        .map(|l| l.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|l| l.split_whitespace().count() >= 6)
        .collect();
    (title, paragraphs)
}

fn between<'a>(s: &'a str, a: &str, b: &str) -> Option<&'a str> {
    let i = s.find(a)? + a.len();
    let j = s[i..].find(b)?;
    Some(&s[i..i + j])
}

fn strip_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut in_tag = false;
    for c in s.chars() {
        match c {
            '<' => in_tag = true,
            '>' if in_tag => in_tag = false,
            _ if !in_tag => out.push(c),
            _ => {}
        }
    }
    out
}

/// Remove <tag ...>...</tag> blocks (case-insensitive, not nested-aware beyond counting).
fn remove_elements(s: &str, tag: &str) -> String {
    let lower = s.to_lowercase();
    let open = format!("<{tag}");
    let close = format!("</{tag}>");
    let mut out = String::with_capacity(s.len());
    let mut pos = 0;
    while let Some(i) = lower[pos..].find(&open) {
        let start = pos + i;
        // Make sure it's this tag and not e.g. <sup> when removing <su>.
        let next = lower[start + open.len()..].chars().next().unwrap_or(' ');
        if next.is_alphanumeric() {
            out.push_str(&s[pos..start + open.len()]);
            pos = start + open.len();
            continue;
        }
        out.push_str(&s[pos..start]);
        // Find the matching close, allowing nesting of the same tag.
        let mut depth = 0;
        let mut k = start;
        let end = loop {
            let o = lower[k + 1..].find(&open).map(|x| x + k + 1);
            let c = lower[k + 1..].find(&close).map(|x| x + k + 1);
            match (o, c) {
                (Some(o), Some(c)) if o < c => {
                    depth += 1;
                    k = o;
                }
                (_, Some(c)) => {
                    if depth == 0 {
                        break c + close.len();
                    }
                    depth -= 1;
                    k = c;
                }
                _ => break lower.len(),
            }
        };
        pos = end;
    }
    out.push_str(&s[pos..]);
    out
}

fn decode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(i) = rest.find('&') {
        out.push_str(&rest[..i]);
        let after = &rest[i..];
        let end = after.find(';').filter(|&e| e <= 10);
        let Some(e) = end else {
            out.push('&');
            rest = &rest[i + 1..];
            continue;
        };
        let entity = &after[1..e];
        let decoded = match entity {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" | "#39" => Some('\''),
            "nbsp" | "#160" => Some(' '),
            "ndash" => Some('–'),
            "mdash" => Some('—'),
            "hellip" => Some('…'),
            "rsquo" => Some('’'),
            "lsquo" => Some('‘'),
            "rdquo" => Some('”'),
            "ldquo" => Some('“'),
            e if e.starts_with("#x") || e.starts_with("#X") => {
                u32::from_str_radix(&e[2..], 16).ok().and_then(char::from_u32)
            }
            e if e.starts_with('#') => e[1..].parse().ok().and_then(char::from_u32),
            _ => None,
        };
        match decoded {
            Some(c) => {
                out.push(c);
                rest = &after[e + 1..];
            }
            None => {
                out.push('&');
                rest = &rest[i + 1..];
            }
        }
    }
    out.push_str(rest);
    out
}

/// A word's stem for matching: lower case, first 6 letters ("removing" ~ "remove").
fn stem(w: &str) -> String {
    let w = w.to_lowercase();
    let w = w.trim_end_matches("'s");
    w.chars().take(6).collect()
}

/// The run of paragraphs (up to `limit` words) that mentions the keywords most,
/// and its score. Rare keywords count for more than common ones.
pub fn best_passage(paragraphs: &[String], words: &[String], limit: usize) -> Option<(String, f64)> {
    if paragraphs.is_empty() {
        return None;
    }
    let stems: Vec<String> = words.iter().map(|w| stem(w)).collect();
    // How many paragraphs mention each keyword: the rarer, the more it counts.
    let mut df: HashMap<&str, usize> = HashMap::new();
    let para_stems: Vec<HashSet<String>> = paragraphs
        .iter()
        .map(|p| {
            p.split(|c: char| !c.is_alphanumeric())
                .filter(|w| !w.is_empty())
                .map(stem)
                .collect()
        })
        .collect();
    for s in &stems {
        df.insert(s, para_stems.iter().filter(|ps| ps.contains(s)).count());
    }
    let n = paragraphs.len() as f64;
    let weight = |s: &str| {
        let d = *df.get(s).unwrap_or(&0) as f64;
        if d == 0.0 {
            0.0
        } else {
            1.0 + (n / d).ln()
        }
    };
    let total_weight: f64 = stems.iter().map(|s| weight(s).max(1.0)).sum();
    let mut best: Option<(usize, usize, f64)> = None;
    for start in 0..paragraphs.len() {
        let mut covered: HashSet<&str> = HashSet::new();
        let mut count = 0usize;
        let mut end = start;
        while end < paragraphs.len() {
            let w = paragraphs[end].split_whitespace().count();
            if count + w > limit && end > start {
                break;
            }
            count += w;
            for s in &stems {
                if para_stems[end].contains(s) {
                    covered.insert(s);
                }
            }
            end += 1;
            if count >= limit {
                break;
            }
        }
        // Covering more of the question matters most; an early position helps a little
        // (introductions summarise).
        let covered_weight: f64 = covered.iter().map(|s| weight(s)).sum();
        let score = covered_weight / total_weight.max(1.0) + if start == 0 { 0.05 } else { 0.0 };
        if best.map(|b| score > b.2).unwrap_or(true) {
            best = Some((start, end, score));
        }
    }
    let (start, end, score) = best?;
    let mut text = paragraphs[start..end].join("\n");
    // One long paragraph: cut it at the limit.
    let words_in: Vec<&str> = text.split_whitespace().collect();
    if words_in.len() > limit + 20 {
        text = format!("{} …", words_in[..limit].join(" "));
    }
    Some((text, score))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn picks_keywords_and_passages() {
        assert_eq!(keywords("How do I remove an item from a list?"), vec!["remove", "item", "list"]);
        assert_eq!(keywords("What's Ray Charles's birthday?"), vec!["Ray", "Charles", "birthday"]);
        assert_eq!(name_phrase("When was Ray Charles born?").as_deref(), Some("Ray Charles"));
        assert_eq!(name_phrase("how are you"), None);
        let v = query_variants(&keywords("treat a minor burn at home"));
        assert_eq!(v[0], "treat minor burn home");
        assert!(v.contains(&"minor".to_string()) || v.contains(&"treat".to_string()));

        let html = "<html><head><title>Lists &amp; more</title><style>p{}</style></head><body>\
            <nav>Menu menu menu menu menu menu</nav><p>Python has many built-in types for your data.</p>\
            <p>To remove an item from a list, call list.remove(x) or use del with an index.</p>\
            <table><tr><td>a b c d e f g</td></tr></table><p>Tuples can't be changed once they are made.</p>\
            <script>var x = '<p>no</p>';</script></body></html>";
        let (title, paras) = html_paragraphs(html);
        assert_eq!(title, "Lists & more");
        assert_eq!(paras.len(), 3, "{paras:?}");
        let (p, score) = best_passage(&paras, &keywords("how to remove items from a list"), 15).unwrap();
        assert!(p.starts_with("To remove an item"), "{p}");
        assert!(score > 0.5);
    }
}
