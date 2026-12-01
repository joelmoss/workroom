//! `/download`, checked by what the build writes: the `_redirects` file in the output folder. The
//! appcasts are fixtures shaped like the real feed (`tests/fixtures/appcasts`), so nothing here
//! needs a network.

use std::path::{Path, PathBuf};

use wr_site::{Appcast, Settings};

const RELEASES: &str = "https://github.com/joelmoss/workroom/releases/download";

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures")
}

/// Builds the fixture site against `appcast` into a folder of the test's own and returns the
/// `_redirects` file's text, or the build's error.
fn build_with(appcast: Appcast) -> Result<String, String> {
    let output = wr_site::build(&fixtures().join("site"), &Settings { appcast })
        .map_err(|error| error.to_string())?;
    let dir = std::env::temp_dir().join(format!(
        "wr-site-download-{}-{}",
        std::process::id(),
        std::thread::current()
            .name()
            .unwrap_or("t")
            .replace("::", "-")
    ));
    let _ = std::fs::remove_dir_all(&dir);
    output.write_to(&dir).map_err(|error| error.to_string())?;
    let redirects = std::fs::read_to_string(dir.join("_redirects")).map_err(|e| e.to_string());
    let _ = std::fs::remove_dir_all(&dir);
    // Only `/download`'s own rule: the old-URL map shares the file (`tests/delivery.rs`).
    Ok(redirects?
        .lines()
        .filter(|line| line.starts_with("/download "))
        .map(|line| format!("{line}\n"))
        .collect())
}

fn fixture_feed(name: &str) -> Appcast {
    Appcast::File(fixtures().join("appcasts").join(name))
}

fn feed(xml: &str) -> Appcast {
    Appcast::Text(xml.to_string())
}

#[test]
fn download_redirects_to_the_newest_prerelease_ahead_of_stable() {
    assert_eq!(
        build_with(fixture_feed("pre-ahead.xml")).unwrap(),
        format!("/download {RELEASES}/v3.3.0-beta.1/workroom-macos-app_3.3.0-beta.1.dmg 302\n")
    );
}

#[test]
fn download_skips_the_nightly_and_never_offers_a_delta_patch() {
    assert_eq!(
        build_with(fixture_feed("stable-ahead.xml")).unwrap(),
        format!("/download {RELEASES}/v3.2.0/workroom-macos-app_3.2.0.dmg 302\n")
    );
}

/// An item that names a channel we don't offer, or a download we don't trust, must not hide the
/// good item behind it.
#[test]
fn download_skips_items_that_are_not_offerable() {
    let item = |channel: &str, url: &str, version: &str| {
        format!(
            "<item><sparkle:shortVersionString>{version}</sparkle:shortVersionString>{channel}\
             <enclosure url=\"{url}\" length=\"1\" type=\"application/octet-stream\"/></item>"
        )
    };
    let good = format!("{RELEASES}/v1.0.0/workroom-macos-app_1.0.0.dmg");
    let xml = format!(
        "<rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel>{}{}{}{}{}{}{}</channel></rss>",
        item("<sparkle:channel>beta</sparkle:channel>", &good, "9.0.0"),
        item("", "https://evil.example/workroom.dmg", "8.0.0"),
        item("", &format!("{RELEASES}/../../evil/x.dmg"), "7.0.0"),
        item("", &format!("{RELEASES}/v6.0.0/checksums.txt"), "6.0.0"),
        item(
            "",
            "http://github.com/joelmoss/workroom/releases/download/v5.0.0/x.dmg",
            "5.0.0"
        ),
        item("", &format!("{RELEASES}/v4.0.0/a b.dmg"), "4.0.0"),
        item("", &good, "1.0.0"),
    );
    assert_eq!(
        build_with(feed(&xml)).unwrap(),
        format!("/download {good} 302\n")
    );
}

#[test]
fn a_feed_with_nothing_to_offer_fails_the_build_and_says_why() {
    let error = build_with(fixture_feed("nightly-only.xml")).unwrap_err();
    assert!(error.contains("no release to offer"), "{error}");
    assert!(error.contains("1 items"), "{error}");
}

#[test]
fn a_malformed_feed_fails_the_build_and_says_so() {
    let error = build_with(feed("<rss><channel><item></channel>")).unwrap_err();
    assert!(error.contains("not valid XML"), "{error}");
}

#[test]
fn a_feed_that_cannot_be_read_fails_the_build_and_names_it() {
    let missing = fixtures().join("appcasts/missing.xml");
    let error = build_with(Appcast::File(missing)).unwrap_err();
    assert!(error.contains("missing.xml"), "{error}");
}

#[test]
fn an_unreachable_feed_fails_the_build_and_says_how_to_go_offline() {
    // A port nothing listens on, over https so the URL is accepted as a feed.
    let error = build_with(Appcast::Url("https://127.0.0.1:9/appcast.xml".into())).unwrap_err();
    assert!(error.contains("can't fetch the appcast"), "{error}");
    assert!(error.contains("--appcast"), "{error}");
}

#[test]
fn a_source_is_a_url_or_a_file() {
    assert_eq!(
        Appcast::from_source("https://example.test/a.xml"),
        Appcast::Url("https://example.test/a.xml".into())
    );
    assert_eq!(
        Appcast::from_source("/tmp/a.xml"),
        Appcast::File("/tmp/a.xml".into())
    );
}

#[test]
fn the_real_site_gets_its_download_redirect() {
    let site = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../site");
    if !site.join("docs/nav.yml").is_file() {
        eprintln!("no {}, so the real site isn't built here", site.display());
        return;
    }
    let output = wr_site::build(
        &site,
        &Settings {
            appcast: fixture_feed("pre-ahead.xml"),
        },
    )
    .unwrap();
    assert!(
        output
            .redirects()
            .iter()
            .any(|rule| rule.from == "/download")
    );
}
