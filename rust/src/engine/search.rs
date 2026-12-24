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
