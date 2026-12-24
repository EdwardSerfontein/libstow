//! The Kiwix catalog (OPDS): what can be downloaded. The same Atom format describes
//! the local library file, so its reader is shared.

use std::collections::HashMap;
use std::sync::Mutex;

use anyhow::{Context, Result};

use crate::api::types::{CatalogBook, CatalogLanguage, CatalogPage};
use crate::engine::tools;

pub const OPDS: &str = "https://opds.library.kiwix.org";

/// A starter shelf: useful libraries, most useful first.
pub const FEATURED: &[&str] = &[
    "wikipedia_en_top",
    "wikipedia_en_all",
    "wiktionary_en_all",
    "mdwiki_en_all",
    "wikihow_en",
    "wikivoyage_en_all",
    "ifixit_en_all",
    "superuser.com_en_all",
    "wikibooks_en_all",
    "devdocs_en_python",
    "freecodecamp_en_all",
    "phet_en_all",
    "wikipedia_en_100",
];

static LANGUAGES: Mutex<Option<Vec<CatalogLanguage>>> = Mutex::new(None);

/// Search or browse the catalog. Empty values mean "any".
pub fn search(
    query: &str,
    language: &str,
    category: &str,
    start: u32,
    count: u32,
) -> Result<CatalogPage> {
    let mut params: Vec<(&str, String)> = vec![
        ("count", count.max(1).to_string()),
        ("start", start.to_string()),
    ];
    if !query.trim().is_empty() {
        params.push(("q", query.trim().to_string()));
    }
    if !language.is_empty() {
        params.push(("lang", language.to_string()));
    }
    if !category.is_empty() {
        params.push(("category", category.to_string()));
    }
    let xml = fetch("/catalog/v2/entries", &params)?;
    let (total, books) = parse_feed(&xml, OPDS)?;
    Ok(CatalogPage { total, books })
}

/// Every version of a publication offered in the catalog (all flavours).
pub fn by_name(name: &str) -> Result<Vec<CatalogBook>> {
    let xml = fetch(
        "/catalog/v2/entries",
        &[("name", name.to_string()), ("count", "50".into())],
    )?;
    Ok(parse_feed(&xml, OPDS)?.1)
}

/// The starter shelf, in order. Publications that fail to load are left out.
pub fn featured() -> Vec<CatalogBook> {
    let handles: Vec<_> = FEATURED
        .iter()
        .map(|name| {
            let name = name.to_string();
            std::thread::spawn(move || by_name(&name).unwrap_or_default())
        })
        .collect();
    let mut out = Vec::new();
    for h in handles {
        let mut books = h.join().unwrap_or_default();
        // English first if a name covers several languages; small sizes first.
        books.sort_by_key(|b| b.size);
        out.extend(books);
    }
    out
}

pub fn languages() -> Result<Vec<CatalogLanguage>> {
    if let Some(cached) = LANGUAGES.lock().unwrap().clone() {
        return Ok(cached);
    }
    let xml = fetch("/catalog/v2/languages", &[])?;
    let doc = roxmltree::Document::parse(&xml).context("reading the language list")?;
    let mut out: Vec<CatalogLanguage> = doc
        .root_element()
        .children()
        .filter(|n| n.has_tag_name("entry"))
        .map(|e| CatalogLanguage {
            code: child_text(e, "language"),
            name: child_text(e, "title"),
            count: child_text(e, "count").parse().unwrap_or(0),
        })
        .filter(|l| !l.code.is_empty())
        .collect();
    out.sort_by(|a, b| b.count.cmp(&a.count));
    *LANGUAGES.lock().unwrap() = Some(out.clone());
    Ok(out)
}

fn fetch(path: &str, params: &[(&str, String)]) -> Result<String> {
    let client = tools::quick_client()?;
    let resp = client
        .get(format!("{OPDS}{path}"))
        .query(params)
        .send()
        .and_then(|r| r.error_for_status())
        .context("Couldn't reach the Kiwix library. Check the internet connection")?;
    Ok(resp.text()?)
}

/// Read an OPDS acquisition feed. `base` makes relative links absolute.
pub fn parse_feed(xml: &str, base: &str) -> Result<(i64, Vec<CatalogBook>)> {
    let doc = roxmltree::Document::parse(xml).context("reading the catalog")?;
    let root = doc.root_element();
    let entries: Vec<CatalogBook> = root
        .children()
        .filter(|n| n.has_tag_name("entry"))
        .map(|e| parse_entry(e, base))
        .filter(|b| !b.id.is_empty())
        .collect();
    let total = child_text(root, "totalResults")
        .parse()
        .unwrap_or(entries.len() as i64);
    Ok((total, entries))
}

fn parse_entry(e: roxmltree::Node, base: &str) -> CatalogBook {
    let tags = child_text(e, "tags");
    let tag = |name: &str| -> Option<bool> {
        tags.split(';')
            .find_map(|t| t.strip_prefix(&format!("_{name}:")))
            .map(|v| v == "yes")
    };
    let mut book = CatalogBook {
        id: child_text(e, "id")
            .trim_start_matches("urn:uuid:")
            .to_string(),
        name: child_text(e, "name"),
        flavour: child_text(e, "flavour"),
        title: child_text(e, "title"),
        summary: child_text(e, "summary"),
        language: child_text(e, "language"),
        category: child_text(e, "category"),
        article_count: child_text(e, "articleCount").parse().unwrap_or(0),
        media_count: child_text(e, "mediaCount").parse().unwrap_or(0),
        author: nested_name(e, "author"),
        publisher: nested_name(e, "publisher"),
        pictures: tag("pictures").unwrap_or(true),
        videos: tag("videos").unwrap_or(false),
        full_text: tag("ftindex").unwrap_or(true),
        ..Default::default()
    };
    let issued = child_text(e, "issued");
    let date = if issued.is_empty() { child_text(e, "updated") } else { issued };
    book.updated = date.chars().take(10).collect();
    book.tags = tags;
    for link in e.children().filter(|n| n.has_tag_name("link")) {
        let rel = link.attribute("rel").unwrap_or("");
        let href = link.attribute("href").unwrap_or("");
        if rel.ends_with("/image/thumbnail") {
            book.icon_url = absolute(href, base);
        } else if rel.ends_with("/acquisition/open-access") {
            book.url = absolute(href, base);
            book.size = link
                .attribute("length")
                .and_then(|l| l.parse().ok())
                .unwrap_or(0);
        }
    }
    book
}

fn absolute(href: &str, base: &str) -> String {
    if href.starts_with('/') && !href.starts_with("//") && !base.is_empty() {
        format!("{}{}", base.trim_end_matches('/'), href)
    } else {
        href.to_string()
    }
}

fn child_text(node: roxmltree::Node, tag: &str) -> String {
    node.children()
        .find(|n| n.tag_name().name() == tag)
        .and_then(|n| n.text())
        .unwrap_or("")
        .trim()
        .to_string()
}

fn nested_name(node: roxmltree::Node, tag: &str) -> String {
    node.children()
        .find(|n| n.tag_name().name() == tag)
        .map(|n| child_text(n, "name"))
        .unwrap_or_default()
}

/// The links a local kiwix-serve gives each book: book id → content name.
pub fn content_names(xml: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let Ok(doc) = roxmltree::Document::parse(xml) else {
        return out;
    };
    for e in doc.root_element().children().filter(|n| n.has_tag_name("entry")) {
        let id = child_text(e, "id").trim_start_matches("urn:uuid:").to_string();
        let content = e
            .children()
            .filter(|n| n.has_tag_name("link"))
            .filter_map(|l| l.attribute("href"))
            .find_map(|h| h.strip_prefix("/content/"))
            .map(|s| s.trim_end_matches('/').to_string());
        if let Some(c) = content {
            out.insert(id, c);
        }
    }
    out
}

/// Words for a flavour, as shown to people.
pub fn flavour_label(flavour: &str) -> &'static str {
    match flavour {
        "maxi" => "Complete, with pictures",
        "nopic" => "Complete, no pictures",
        "mini" => "Introductions only",
        _ => "Complete",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FEED: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/">
  <totalResults>3</totalResults>
  <entry>
    <id>urn:uuid:f215c060-6efa-ed76-ebca-82706f69f20e</id>
    <title>Ray Charles</title>
    <updated>2026-10-31T00:00:00Z</updated>
    <summary>Wikipedia articles about Ray Charles</summary>
    <language>eng</language>
    <name>wikipedia_en_ray-charles</name>
    <flavour>maxi</flavour>
    <category>wikipedia</category>
    <tags>wikipedia;_category:wikipedia;_pictures:yes;_videos:no;_details:yes;_ftindex:yes</tags>
    <articleCount>25572</articleCount>
    <mediaCount>627</mediaCount>
    <link rel="http://opds-spec.org/image/thumbnail" href="/catalog/v2/illustration/f215/?size=48" type="image/png"/>
    <link type="text/html" href="/content/wikipedia_en_ray-charles_maxi_2026-10" />
    <author><name>Wikipedia</name></author>
    <publisher><name>openZIM</name></publisher>
    <dc:issued>2026-10-30T00:00:00Z</dc:issued>
    <link rel="http://opds-spec.org/acquisition/open-access" type="application/x-zim" href="https://lb.download.kiwix.org/zim/wikipedia/wikipedia_en_ray-charles_maxi_2026-10.zim" length="29887083" />
  </entry>
</feed>"#;

    #[test]
    fn reads_catalog_entries() {
        let (total, books) = parse_feed(FEED, OPDS).unwrap();
        assert_eq!(total, 3);
        let b = &books[0];
        assert_eq!(b.id, "f215c060-6efa-ed76-ebca-82706f69f20e");
        assert_eq!(b.name, "wikipedia_en_ray-charles");
        assert_eq!(b.flavour, "maxi");
        assert_eq!(b.size, 29887083);
        assert_eq!(b.updated, "2026-10-30");
        assert_eq!(b.author, "Wikipedia");
        assert_eq!(b.publisher, "openZIM");
        assert!(b.pictures && !b.videos && b.full_text);
        assert_eq!(
            b.icon_url,
            "https://opds.library.kiwix.org/catalog/v2/illustration/f215/?size=48"
        );
        assert!(b.url.ends_with("maxi_2026-10.zim"));
        let names = content_names(FEED);
        assert_eq!(
            names["f215c060-6efa-ed76-ebca-82706f69f20e"],
            "wikipedia_en_ray-charles_maxi_2026-10"
        );
    }
}
