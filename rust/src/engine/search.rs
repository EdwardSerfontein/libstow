//! Searching books through the local kiwix-serve: full text (/search) and titles (/suggest).

use anyhow::{bail, Context, Result};

use crate::api::types::{SearchGroup, SearchHit, Suggestion};
use crate::engine::{server, tools};

/// Full-text search of one book. Falls back to matching titles when the book
/// has no full-text index.
pub fn search_book(
    book_id: &str,
    book_title: &str,
    query: &str,
    start: u32,
    count: u32,
) -> SearchGroup {
    let mut group = SearchGroup {
        book_id: book_id.to_string(),
        book_title: book_title.to_string(),
        ..Default::default()
    };
    match full_text(book_id, query, start, count) {
        Ok((total, hits)) => {
            group.total = total;
            group.hits = hits;
        }
        Err(e) => match suggest(book_id, book_title, query, count.max(5)) {
            Ok(s) if start == 0 => {
                group.titles_only = true;
                group.total = s.len() as i64;
                group.hits = s
                    .into_iter()
                    .map(|s| SearchHit {
                        book_id: s.book_id,
                        title: s.title,
                        path: s.path,
                        ..Default::default()
                    })
                    .collect();
            }
            _ => group.error = format!("{e:#}"),
        },
    }
    group
}

fn full_text(book_id: &str, query: &str, start: u32, count: u32) -> Result<(i64, Vec<SearchHit>)> {
    let base = server::base_url()?;
    let resp = tools::quick_client()?
        .get(format!("{base}/search"))
        .query(&[
            ("books.id", book_id),
            ("pattern", query),
            ("format", "xml"),
            ("start", &start.to_string()),
            ("pageLength", &count.max(1).to_string()),
        ])
        .send()?;
    let ok = resp.status().is_success();
    let body = resp.text()?;
    if !ok {
        bail!("{}", error_detail(&body));
    }
    parse_results(book_id, &body)
}

pub fn parse_results(book_id: &str, xml: &str) -> Result<(i64, Vec<SearchHit>)> {
    let doc = roxmltree::Document::parse(xml).context("reading search results")?;
    let channel = doc
        .descendants()
        .find(|n| n.has_tag_name("channel"))
        .context("reading search results")?;
    let total = channel
        .children()
        .find(|n| n.tag_name().name() == "totalResults")
        .and_then(|n| n.text())
        .and_then(|t| t.trim().parse().ok())
        .unwrap_or(0);
    let hits = channel
        .children()
        .filter(|n| n.has_tag_name("item"))
        .map(|item| {
            let text = |tag: &str| {
                item.children()
                    .find(|n| n.tag_name().name() == tag)
                    .and_then(|n| n.text())
                    .unwrap_or("")
                    .trim()
                    .to_string()
            };
            SearchHit {
                book_id: book_id.to_string(),
                title: text("title"),
                path: page_path(&text("link")),
                snippet: item
                    .children()
                    .find(|n| n.tag_name().name() == "description")
                    .map(|d| clean_snippet(&marked_text(d)))
                    .unwrap_or_default(),
                word_count: text("wordCount").parse().unwrap_or(0),
            }
        })
        .collect();
    Ok((total, hits))
}

/// All text inside a node, with words inside <b> elements wrapped as <b>…</b> again.
fn marked_text(node: roxmltree::Node) -> String {
    let mut out = String::new();
    for d in node.descendants().filter(|n| n.is_text()) {
        let t = d.text().unwrap_or("");
        if d.parent().map(|p| p.has_tag_name("b")).unwrap_or(false) {
            out.push_str("<b>");
            out.push_str(&t.replace('<', "&lt;"));
            out.push_str("</b>");
        } else {
            out.push_str(&t.replace('<', "&lt;"));
        }
    }
    out
}

/// "/content/<name>/A/Page" → "A/Page" (still %-encoded).
pub fn page_path(link: &str) -> String {
    let rest = link.strip_prefix("/content/").unwrap_or(link);
    match rest.find('/') {
        Some(i) => rest[i + 1..].to_string(),
        None => String::new(),
    }
}

/// Matches come wrapped in <b>; turn them into [ ] and drop other markup.
pub fn clean_snippet(html: &str) -> String {
    let mut s = html.replace("<b>", "[").replace("</b>", "]");
    // Remove any other tags.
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
    s = out
        .replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&nbsp;", " ");
    // Neighbouring matches read better as one: "[soul] [music]" → "[soul music]".
    s = s.replace("] [", " ");
    let s = s.trim().trim_start_matches("...").trim_end_matches("...").trim();
    format!("{s}…")
        .replace("……", "…")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn error_detail(body: &str) -> String {
    let detail = body
        .split("<detail>")
        .nth(2)
        .or_else(|| body.split("<detail>").nth(1))
        .and_then(|d| d.split("</detail>").next())
        .unwrap_or("")
        .trim()
        .to_string();
    if detail.is_empty() {
        "This book can't be searched.".to_string()
    } else {
        detail
    }
}

/// Page titles that start with or contain the words typed.
pub fn suggest(book_id: &str, book_title: &str, term: &str, count: u32) -> Result<Vec<Suggestion>> {
    let content = server::content_name(book_id)?;
    let base = server::base_url()?;
    let body = tools::quick_client()?
        .get(format!("{base}/suggest"))
        .query(&[
            ("content", content.as_str()),
            ("term", term),
            ("count", &count.max(1).to_string()),
        ])
        .send()?
        .error_for_status()?
        .text()?;
    let items: Vec<serde_json::Value> = serde_json::from_str(&body).unwrap_or_default();
    Ok(items
        .into_iter()
        .filter(|v| v["kind"] == "path")
        .filter_map(|v| {
            Some(Suggestion {
                book_id: book_id.to_string(),
                book_title: book_title.to_string(),
                title: v["value"].as_str()?.to_string(),
                path: encode_path(v["path"].as_str()?),
            })
        })
        .collect())
}

/// A corrected spelling of the query, from words in page titles that are a letter or two
/// away from a misspelled word; empty when nothing better is found.
pub fn did_you_mean(book_ids: &[String], query: &str) -> String {
    let words: Vec<String> = query.split_whitespace().map(|w| w.to_string()).collect();
    if words.is_empty() || book_ids.is_empty() {
        return String::new();
    }
    let mut changed = false;
    let mut out = Vec::new();
    for w in &words {
        let lower = w.to_lowercase();
        let letters: Vec<char> = lower.chars().collect();
        if letters.len() < 4 || !letters.iter().all(|c| c.is_alphabetic()) {
            out.push(w.clone());
            continue;
        }
        let best = correct_word(book_ids, &lower);
        match best {
            Some(c) if c != lower => {
                changed = true;
                out.push(c);
            }
            _ => out.push(w.clone()),
        }
    }
    if changed {
        out.join(" ")
    } else {
        String::new()
    }
}

/// Words from page titles that start like `word` (shorter and shorter prefixes), the
/// closest within two edits. A word found as typed is right already.
fn correct_word(book_ids: &[String], word: &str) -> Option<String> {
    let chars: Vec<char> = word.chars().collect();
    let max = if chars.len() >= 7 { 2 } else { 1 };
    let mut best: Option<(usize, String)> = None;
    let mut prefix_len = chars.len();
    while prefix_len >= 2 {
        let prefix: String = chars[..prefix_len].iter().collect();
        let handles: Vec<_> = book_ids
            .iter()
            .take(4)
            .cloned()
            .map(|id| {
                let prefix = prefix.clone();
                std::thread::spawn(move || suggest(&id, "", &prefix, 40).unwrap_or_default())
            })
            .collect();
        for s in handles.into_iter().filter_map(|h| h.join().ok()).flatten() {
            for t in s.title.split(|c: char| !c.is_alphanumeric()) {
                let t = t.to_lowercase();
                if t.is_empty() {
                    continue;
                }
                if t == word {
                    return None;
                }
                let d = edit_distance(word, &t);
                if d <= max && best.as_ref().map(|(bd, _)| d < *bd).unwrap_or(true) {
                    best = Some((d, t));
                }
            }
        }
        if best.is_some() {
            break;
        }
        prefix_len = if prefix_len > 4 { prefix_len - 2 } else { prefix_len - 1 };
    }
    best.map(|(_, w)| w)
}

/// Edits (insert, delete, change, swap two neighbours) to turn one word into the other.
pub fn edit_distance(a: &str, b: &str) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    let (n, m) = (a.len(), b.len());
    let mut d = vec![vec![0usize; m + 1]; n + 1];
    for (i, row) in d.iter_mut().enumerate() {
        row[0] = i;
    }
    for j in 0..=m {
        d[0][j] = j;
    }
    for i in 1..=n {
        for j in 1..=m {
            let cost = usize::from(a[i - 1] != b[j - 1]);
            d[i][j] = (d[i - 1][j] + 1).min(d[i][j - 1] + 1).min(d[i - 1][j - 1] + cost);
            if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                d[i][j] = d[i][j].min(d[i - 2][j - 2] + 1);
            }
        }
    }
    d[n][m]
}

/// Percent-encode a page path for use in an address (keeps / separators).
pub fn encode_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for b in path.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' | b'(' | b')' | b',' | b'\'' | b'!' => {
                out.push(b as char)
            }
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn measures_spelling() {
        assert_eq!(edit_distance("pyhton", "python"), 1);
        assert_eq!(edit_distance("charls", "charles"), 1);
        assert_eq!(edit_distance("ray", "ray"), 0);
        assert_eq!(edit_distance("kitten", "sitting"), 3);
    }

    #[test]
    fn reads_results() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:opensearch="http://a9.com/-/spec/opensearch/1.1/">
  <channel>
    <title>Search: soul music</title>
    <opensearch:totalResults>80</opensearch:totalResults>
    <item>
      <title>Category:Soul music</title>
      <link>/content/rc/Category%3ASoul_music</link>
        <description>...<b>Soul</b> <b>music</b> Wikimedia &amp; more......</description>
        <book><title>Ray Charles</title></book>
        <wordCount>91</wordCount>
    </item>
  </channel>
</rss>"#;
        let (total, hits) = parse_results("b1", xml).unwrap();
        assert_eq!(total, 80);
        assert_eq!(hits[0].title, "Category:Soul music");
        assert_eq!(hits[0].path, "Category%3ASoul_music");
        assert_eq!(hits[0].snippet, "[Soul music] Wikimedia & more…");
        assert_eq!(hits[0].word_count, 91);
        assert_eq!(encode_path("A/Café au lait"), "A/Caf%C3%A9%20au%20lait");
        assert_eq!(page_path("/content/rc"), "");
    }
}
