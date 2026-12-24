//! Try the engine against the real Kiwix catalog in a throwaway library.
//!   $env:LIBSTOW_HOME = "C:\temp\libcheck"; cargo run --release --example lib_check [zim files to add...]

use std::time::{Duration, Instant};

use rust_lib_libstow::api::types::BookState;
use rust_lib_libstow::engine::{catalog, library, search, server, tools};

fn main() -> anyhow::Result<()> {
    let t = Instant::now();
    if !tools::installed() {
        tools::install(&|p| {
            if p.stage != "downloading" {
                println!("reader: {} {}", p.stage, p.message);
            }
        })?;
    }
    println!("reader installed ({:.1}s)", t.elapsed().as_secs_f64());

    let local_only = std::env::args().any(|a| a == "--local-only");
    if local_only {
        let lib = library::get()?;
        let files: Vec<String> = std::env::args().skip(1).filter(|a| !a.starts_with("--")).collect();
        println!("add files: {:?}", lib.add_files(&files));
        for b in lib.books() {
            let c = server::content_name(&b.info.id)?;
            println!("  {:?} {} | {} | {} | icon={} | {}", b.state, b.info.title, b.info.name, b.info.language, !b.icon_path.is_empty(), c);
            let s = search::suggest(&b.info.id, &b.info.title, "hit the", 2)?;
            println!("  suggest: {:?}", s.iter().map(|s| &s.title).collect::<Vec<_>>());
        }
        lib.remove(&lib.books()[0].info.id, false)?;
        println!("after remove: {} books, file still there: {}", lib.books().len(), std::path::Path::new(&files[0]).exists());
        return Ok(());
    }
    let page = catalog::search("python", "eng", "", 0, 5)?;
    println!("catalog 'python': {} results", page.total);
    for b in &page.books {
        println!("  {} [{}] {} MB {}", b.title, b.flavour, b.size / 1_000_000, b.updated);
    }
    let langs = catalog::languages()?;
    println!("languages: {} (top: {} {})", langs.len(), langs[0].name, langs[0].count);
    let t = Instant::now();
    let featured = catalog::featured();
    println!("featured: {} books in {:.1}s", featured.len(), t.elapsed().as_secs_f64());

    let lib = library::get()?;
    lib.set_emitter(Box::new(|e| {
        if e.kind != "progress" {
            println!("event {} {} {}", e.kind, e.book_id, e.message);
        }
    }));
    for name in ["devdocs_en_python", "wikipedia_en_ray-charles"] {
        let mut list = catalog::by_name(name)?;
        list.sort_by_key(|b| b.size);
        let b = list.into_iter().next().unwrap();
        println!("downloading {} ({} MB)", b.title, b.size / 1_000_000);
        if let Err(e) = lib.download(b) {
            println!("  {e:#}");
        }
    }
    let t = Instant::now();
    loop {
        let books = lib.books();
        if books.iter().all(|b| matches!(b.state, BookState::Ready | BookState::Failed)) {
            for b in &books {
                println!("  {:?} {} {}", b.state, b.info.title, b.error);
            }
            break;
        }
        if t.elapsed() > Duration::from_secs(600) {
            anyhow::bail!("downloads took too long");
        }
        std::thread::sleep(Duration::from_millis(500));
    }
    println!("downloads finished in {:.1}s", t.elapsed().as_secs_f64());

    let extra: Vec<String> = std::env::args().skip(1).filter(|a| !a.starts_with("--")).collect();
    if !extra.is_empty() {
        println!("add files: {:?}", lib.add_files(&extra));
    }

    let base = server::base_url()?;
    println!("server {base}");
    let client = tools::quick_client()?;
    for b in lib.books() {
        let content = server::content_name(&b.info.id)?;
        let url = format!("{base}/content/{content}/");
        let r = client.get(&url).send()?;
        println!("  {} → {} {} ({} bytes)", b.info.title, url, r.status(), r.bytes()?.len());
        let g = search::search_book(&b.info.id, &b.info.title, "list comprehension", 0, 3);
        println!("    search: {} results, titles_only={} err={}", g.total, g.titles_only, g.error);
        for h in g.hits.iter().take(2) {
            println!("      {} | {} | {}", h.title, h.path, h.snippet.chars().take(100).collect::<String>());
            let page = client.get(format!("{base}/content/{content}/{}", h.path)).send()?;
            println!("      page {}", page.status());
        }
        let s = search::suggest(&b.info.id, &b.info.title, "georgia", 3)?;
        println!("    suggest: {:?}", s.iter().map(|s| (&s.title, &s.path)).collect::<Vec<_>>());
    }
    println!("updates: {}", lib.check_updates()?);
    Ok(())
}
