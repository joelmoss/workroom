//! `/download`, checked by what the build writes: the `_redirects` file in the output folder. The
//! appcasts are fixtures shaped like the real feed (`tests/fixtures/appcasts`), so nothing here
//! needs a network.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use wr_site::{Appcast, Settings};

const RELEASES: &str = "https://github.com/joelmoss/workroom/releases/download";

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures")
}

/// Builds the fixture site against `appcast` into a folder of the test's own and returns the
/// `/download` rules of its `_redirects` file, or the build's error.
fn build_with(appcast: Appcast) -> Result<String, String> {
    let output = wr_site::build(&fixtures().join("site"), &Settings { appcast })
        .map_err(|error| error.to_string())?;
    let work = tempfile::Builder::new()
        .prefix("wr-site-download-")
        .tempdir()
        .map_err(|error| error.to_string())?;
    let dir = work.path().join("out");
    output.write_to(&dir).map_err(|error| error.to_string())?;
    let rules = std::fs::read_to_string(dir.join("_redirects")).map_err(|e| e.to_string())?;
    Ok(rules
        .split_inclusive('\n')
        .filter(|rule| rule.starts_with("/download"))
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

/// The download is the enclosure's plain `url`, never a namespaced attribute that shares its local
/// name, whichever comes first.
#[test]
fn download_reads_only_the_enclosures_plain_url() {
    let good = format!("{RELEASES}/v1.0.0/workroom-macos-app_1.0.0.dmg");
    let other = format!("{RELEASES}/v2.0.0/workroom-macos-app_2.0.0.dmg");
    let xml = format!(
        "<rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel>\
         <item><sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>\
         <enclosure sparkle:url=\"{other}\" url=\"{good}\" length=\"1\" \
         type=\"application/octet-stream\"/></item></channel></rss>"
    );
    let offered = wr_site::download::latest(&xml).expect("an offer");
    assert_eq!(offered.url, good);
}

/// The channels a release tag can be classified into, read from the fixture the CLI's
/// `commands/channel.rs` and `channel-helper.sh` share, so a channel added or renamed there fails
/// here until `/download` decides whether it offers it.
fn shared_channels() -> BTreeSet<String> {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../testdata/channel_cases.tsv"
    );
    let data = std::fs::read_to_string(path).expect("read channel_cases.tsv");
    let mut rows = 0;
    let mut channels = BTreeSet::new();
    for line in data.split('\n') {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let fields: Vec<&str> = line.split('\t').collect();
        assert_eq!(fields.len(), 2, "malformed line (want 2 fields): {line:?}");
        rows += 1;
        if fields[1] != "EXCLUDED" {
            channels.insert(fields[1].to_string());
        }
    }
    assert!(rows >= 20, "fixture read only {rows} rows");
    channels
}

/// `/download` offers what the app's `pre` floor accepts: stable and `pre`, never Nightly. Each
/// channel the classifiers know is fed in as `appcast.sh` writes it: stable untagged, the others
/// in `<sparkle:channel>`.
#[test]
fn download_offers_the_pre_floor_of_the_shared_channels() {
    // Whether `/download` offers a channel's items, and as a prerelease.
    let decided = |channel: &str| match channel {
        "stable" => Some(false),
        "pre" => Some(true),
        "nightly" => None,
        other => panic!(
            "testdata/channel_cases.tsv has a channel {other:?} that /download hasn't decided on: \
             decide in src/download.rs and here"
        ),
    };
    let channels = shared_channels();
    assert_eq!(
        channels,
        BTreeSet::from(["nightly".into(), "pre".into(), "stable".into()])
    );
    let url = format!("{RELEASES}/v1.0.0/workroom-macos-app_1.0.0.dmg");
    for channel in &channels {
        let tag = match channel.as_str() {
            "stable" => String::new(),
            other => format!("<sparkle:channel>{other}</sparkle:channel>"),
        };
        let xml = format!(
            "<rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel>\
             <item><sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>{tag}\
             <enclosure url=\"{url}\" length=\"1\" type=\"application/octet-stream\"/></item>\
             </channel></rss>"
        );
        let offered = wr_site::download::latest(&xml).ok();
        assert_eq!(
            offered.map(|release| release.prerelease),
            decided(channel),
            "channel {channel}"
        );
    }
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
fn a_source_is_an_https_url_or_a_file() {
    assert_eq!(
        Appcast::from_source("https://example.test/a.xml").unwrap(),
        Appcast::Url("https://example.test/a.xml".into())
    );
    assert_eq!(
        Appcast::from_source("/tmp/a.xml").unwrap(),
        Appcast::File("/tmp/a.xml".into())
    );
}

/// The feed decides where `/download` sends everyone, so it is only ever fetched over https.
#[test]
fn a_plain_http_feed_is_refused() {
    let error = Appcast::from_source("http://example.test/a.xml").unwrap_err();
    assert!(error.0.contains("https"), "{error}");
    let error = build_with(Appcast::Url("http://127.0.0.1:9/appcast.xml".into())).unwrap_err();
    assert!(error.contains("https"), "{error}");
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
