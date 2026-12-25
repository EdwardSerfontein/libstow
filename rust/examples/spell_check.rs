//! Try "did you mean" against a library: LIBSTOW_HOME=<folder> cargo run --release --example spell_check -- "raay charlse"
use rust_lib_libstow::api::app;

fn main() -> anyhow::Result<()> {
    app::start()?;
    for q in std::env::args().skip(1) {
        let found: i64 = app::search_books(q.clone(), vec![], 3)?.iter().map(|g| g.total).sum();
        let fixed = app::did_you_mean(q.clone())?;
        println!("{q:?}: {found} results; did you mean {fixed:?}");
    }
    Ok(())
}
