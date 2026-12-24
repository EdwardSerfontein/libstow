//! Try "Ask your library" from the command line against the books in LIBSTOW_HOME:
//!   cargo run --release --example ask_check -- [--quick] "question" ["question"...]
//! Downloads the AI first if needed. `--page <book id> <path> "question"` asks about one page.

use std::io::Write;
use std::time::Instant;

use rust_lib_libstow::engine::{ai, ask, library};

fn main() -> anyhow::Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let quick = args.first().map(|a| a == "--quick").unwrap_or(false);
    if quick {
        args.remove(0);
    }
    let mut page: Option<(String, String)> = None;
    if args.first().map(|a| a == "--page").unwrap_or(false) {
        page = Some((args[1].clone(), args[2].clone()));
        args.drain(0..3);
    }
    let lib = library::get()?;
    let mut s = lib.settings();
    s.ai_model = if quick { "quick" } else { "careful" }.into();
    lib.save_settings(&s)?;
    let started = Instant::now();
    ai::install(&s.ai_model, &|p| {
        if p.stage == "downloading" {
            print!("\rdownloading {}: {} / {} MB   ", p.message, p.downloaded >> 20, p.total >> 20);
            let _ = std::io::stdout().flush();
        }
    })?;
    println!("\nAI ready in {:.1}s ({})", started.elapsed().as_secs_f64(), s.ai_model);
    for b in lib.books() {
        println!("book: {} {:?} {}", b.info.title, b.state, b.info.id);
    }
    for q in &args {
        println!("\n=== {q}");
        let t = Instant::now();
        let (pb, pp) = page.clone().unwrap_or_default();
        ask::ask(q, &[], &pb, &pp, &|e| match e.kind.as_str() {
            "text" => {
                print!("{}", e.text);
                let _ = std::io::stdout().flush();
            }
            "sources" => {
                println!("[{:.1}s] sources:", t.elapsed().as_secs_f64());
                for s in &e.sources {
                    println!(
                        "  [{}] {} ({}) {} words: {}…",
                        s.number,
                        s.title,
                        s.book_title,
                        s.excerpt.split_whitespace().count(),
                        s.excerpt.chars().take(90).collect::<String>().replace('\n', " ")
                    );
                }
            }
            "reading" => println!("[{:.1}s] reading, about {}s", t.elapsed().as_secs_f64(), e.seconds),
            "writing" => println!("[{:.1}s] first words after {}s:", t.elapsed().as_secs_f64(), e.seconds),
            "error" => println!("ERROR: {}", e.message),
            k => println!("[{:.1}s] {k}", t.elapsed().as_secs_f64()),
        });
    }
    ai::stop();
    Ok(())
}
