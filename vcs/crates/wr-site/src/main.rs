//! `wr-site`: build, check or preview the site, or list its URLs.
//!
//! ```text
//! wr-site build <site> <out> [--appcast <url|file>]       build <site> (the repo's site/) into <out>, a new folder
//! wr-site check <site>                                    check <site>/docs against its format contract
//! wr-site urls <site>                                     add <site>/docs' new URLs to its urls.txt
//! wr-site preview <site> [port] [--appcast <url|file>]    serve <site> and rebuild it on save (default port 4000)
//! ```
//!
//! `/download` comes from the release appcast: the real feed unless `--appcast` (or the
//! `WR_SITE_APPCAST` environment variable) names another https URL or a file, for a build with no
//! network.

use std::path::Path;
use std::process::ExitCode;

use wr_site::{Appcast, Settings};

const USAGE: &str = "usage: wr-site build <site> <out> [--appcast <url|file>] | check <site> | \
                     urls <site> | preview <site> [port] [--appcast <url|file>]";

fn main() -> ExitCode {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let settings = match take_appcast(&mut args) {
        Ok(settings) => settings,
        Err(message) => {
            eprintln!("{message}");
            return ExitCode::FAILURE;
        }
    };
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let result = match args.as_slice() {
        ["build", site, out] => build(Path::new(site), Path::new(out), &settings),
        ["check", site] => check(Path::new(site)),
        ["urls", site] => wr_site::urls::update(&Path::new(site).join("docs"))
            .map(|added| println!("Added {added} URLs to {site}/docs/urls.txt")),
        ["preview", site] => {
            wr_site::preview::serve(Path::new(site), 4000, &settings).map_err(|e| e.0)
        }
        ["preview", site, port] => match port.parse() {
            Ok(port) => wr_site::preview::serve(Path::new(site), port, &settings).map_err(|e| e.0),
            Err(_) => Err(format!("{port} is not a port\n{USAGE}")),
        },
        _ => Err(USAGE.to_string()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}

/// The build's settings: `--appcast <url|file>` (removed from `args`) over `WR_SITE_APPCAST`.
fn take_appcast(args: &mut Vec<String>) -> Result<Settings, String> {
    if let Some(at) = args.iter().position(|arg| arg == "--appcast") {
        let source = args
            .get(at + 1)
            .ok_or_else(|| format!("--appcast needs an https URL or a file\n{USAGE}"))?;
        let appcast = Appcast::from_source(source).map_err(|error| error.0)?;
        args.drain(at..=at + 1);
        return Ok(Settings { appcast });
    }
    Settings::from_env().map_err(|error| error.0)
}

/// The contract first: a site whose docs break it isn't built.
fn build(site: &Path, out: &Path, settings: &Settings) -> Result<(), String> {
    check(site)?;
    let output = wr_site::build(site, settings).map_err(|error| error.0)?;
    output.write_to(out).map_err(|error| error.0)?;
    println!(
        "Built {} files into {}",
        output.paths().count(),
        out.display()
    );
    Ok(())
}

fn check(site: &Path) -> Result<(), String> {
    let problems = wr_site::contract::check(&site.join("docs"));
    if problems.is_empty() {
        Ok(())
    } else {
        Err(problems.join("\n"))
    }
}
