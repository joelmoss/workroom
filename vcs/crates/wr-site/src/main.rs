//! `wr-site`: build, check or preview the site.
//!
//! ```text
//! wr-site build <site> <out>       build <site> (the repo's site/) into <out>, a new folder
//! wr-site check <site>             check <site>/docs against its format contract
//! wr-site preview <site> [port]    serve <site> and rebuild it on save (default port 4000)
//! ```

use std::path::Path;
use std::process::ExitCode;

const USAGE: &str = "usage: wr-site build <site> <out> | check <site> | preview <site> [port]";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let result = match args.as_slice() {
        ["build", site, out] => build(Path::new(site), Path::new(out)),
        ["check", site] => check(Path::new(site)),
        ["preview", site] => wr_site::preview::serve(Path::new(site), 4000).map_err(|e| e.0),
        ["preview", site, port] => match port.parse() {
            Ok(port) => wr_site::preview::serve(Path::new(site), port).map_err(|e| e.0),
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

/// The contract first: a site whose docs break it isn't built.
fn build(site: &Path, out: &Path) -> Result<(), String> {
    check(site)?;
    let output = wr_site::build(site).map_err(|error| error.0)?;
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
