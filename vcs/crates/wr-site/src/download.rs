//! `/download`: a redirect to the newest installer the app's own updater would offer, read from
//! the Sparkle appcast at build time. The site is static, so a new release reaches it by a rebuild
//! (the release workflow dispatches one); between rebuilds the link keeps pointing at the release
//! it was built with.
//!
//! Items are newest-first, and the first one on Sparkle's default channel (stable, untagged) or
//! `pre` wins: what the app's updater offers a user on the `pre` channel (the floor model in the
//! CLI's `commands/channel.rs`). A `nightly` item, or one on a channel the site doesn't know, is
//! skipped. `tests/download.rs` reads the channels from `testdata/channel_cases.tsv`, the fixture
//! the release classifiers share, so a new channel fails it until this module decides whether to
//! offer it. An item's installer is the `.dmg` in its own
//! `<enclosure>`, never a delta patch nested under `<sparkle:deltas>`, and it must live under the
//! repo's release downloads. A feed that is unreachable, malformed or offers nothing fails the
//! build: a stale or invented link would be worse than a build that says why it stopped.

use std::path::PathBuf;
use std::time::Duration;

use crate::Error;
use crate::output::Output;

/// Every release asset of the repo, the appcast included, lives under this prefix, so it doubles
/// as the allowlist for the URLs the feed hands us.
const DOWNLOAD_PREFIX: &str = "https://github.com/joelmoss/workroom/releases/download/";

/// Where the real appcast is published: `SUFeedURL` in `macapp/project.yml`.
pub const FEED_URL: &str =
    "https://github.com/joelmoss/workroom/releases/download/appcast/appcast.xml";

/// Sparkle's XML namespace, which the feed's `sparkle:` prefix stands for.
const SPARKLE: &str = "http://www.andymatuschak.org/xml-namespaces/sparkle";

/// Channels the site offers, as the appcast names them in `<sparkle:channel>`. `None` is Sparkle's
/// default (untagged) channel, where stable items ship.
const OFFERED_CHANNELS: [Option<&str>; 2] = [None, Some("pre")];

const TIMEOUT: Duration = Duration::from_secs(10);

/// Where a build reads the appcast from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Appcast {
    /// An https URL: the real feed.
    Url(String),
    /// A file, for tests, `make site-preview` and builds that have no network.
    File(PathBuf),
    /// The feed's text itself, read once (the preview rebuilds on every save and must not fetch
    /// each time).
    Text(String),
}

impl Appcast {
    /// What `--appcast` and `WR_SITE_APPCAST` name: an `https://` URL, otherwise a file path. A
    /// plain `http://` URL is refused: the feed decides where `/download` sends everyone.
    pub fn from_source(source: &str) -> Result<Appcast, Error> {
        if source.starts_with("https://") {
            Ok(Appcast::Url(source.to_string()))
        } else if source.starts_with("http://") {
            Err(not_https(source))
        } else {
            Ok(Appcast::File(PathBuf::from(source)))
        }
    }

    /// The feed's text.
    pub fn read(&self) -> Result<String, Error> {
        match self {
            Appcast::Text(text) => Ok(text.clone()),
            Appcast::File(path) => std::fs::read_to_string(path).map_err(|error| {
                Error::new(format!(
                    "can't read the appcast {}: {error}",
                    path.display()
                ))
            }),
            Appcast::Url(url) => fetch(url),
        }
    }
}

impl Default for Appcast {
    fn default() -> Appcast {
        Appcast::Url(FEED_URL.to_string())
    }
}

fn not_https(url: &str) -> Error {
    Error::new(format!(
        "the appcast {url} is not an https URL: the feed is only fetched over https, or read from \
         a local file"
    ))
}

fn fetch(url: &str) -> Result<String, Error> {
    if !url.starts_with("https://") {
        return Err(not_https(url));
    }
    let unreachable = |error: &dyn std::fmt::Display| {
        Error::new(format!(
            "can't fetch the appcast {url}: {error}\n\
             The build needs the release feed. Offline, point --appcast (or WR_SITE_APPCAST) at a \
             local appcast.xml."
        ))
    };
    #[expect(
        deprecated,
        reason = "rustls 0.23.48 deprecates ring for lacking post-quantum key exchange; we keep ring (no aws-lc, see workroomd/Cargo.toml) until rustls 0.24 settles the provider split"
    )]
    let provider = rustls::crypto::ring::default_provider();
    let tls = ureq::tls::TlsConfig::builder()
        .root_certs(ureq::tls::RootCerts::PlatformVerifier)
        .unversioned_rustls_crypto_provider(std::sync::Arc::new(provider))
        .build();
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .https_only(true)
        .timeout_global(Some(TIMEOUT))
        .tls_config(tls)
        .build()
        .into();
    let mut response = agent.get(url).call().map_err(|error| unreachable(&error))?;
    response
        .body_mut()
        .with_config()
        .limit(16 * 1024 * 1024)
        .read_to_string()
        .map_err(|error| unreachable(&error))
}

/// The release `/download` points at.
#[derive(Debug, PartialEq, Eq)]
pub struct Release {
    /// `v3.2.0`.
    pub version: String,
    /// The `.dmg`'s URL.
    pub url: String,
    /// On the `pre` channel rather than stable. The feed states it, so the landing page needn't
    /// guess from the version's suffix.
    pub prerelease: bool,
}

/// The newest release in an appcast document that the site offers.
pub fn latest(xml: &str) -> Result<Release, Error> {
    let document = roxmltree::Document::parse(xml)
        .map_err(|error| Error::new(format!("the appcast is not valid XML: {error}")))?;
    let items: Vec<_> = document
        .descendants()
        .filter(|node| node.has_tag_name("item"))
        .collect();
    items.iter().find_map(offer).ok_or_else(|| {
        Error::new(format!(
            "the appcast has no release to offer: none of its {} items is on the stable or \
                 pre channel with a .dmg under {DOWNLOAD_PREFIX}",
            items.len()
        ))
    })
}

/// What an item offers, or `None` when it is on a channel we don't offer or doesn't describe a
/// usable download. A skipped item must not hide the good ones behind it.
fn offer(item: &roxmltree::Node) -> Option<Release> {
    let child = |namespace: Option<&str>, name: &str| {
        item.children()
            .find(|node| node.is_element() && node.tag_name().name() == name)
            .filter(|node| node.tag_name().namespace() == namespace)
    };
    // An empty `<sparkle:channel/>` is not a channel of its own: it is the untagged default.
    let channel = child(Some(SPARKLE), "channel")
        .and_then(|node| node.text())
        .map(str::trim)
        .filter(|text| !text.is_empty());
    if !OFFERED_CHANNELS.contains(&channel) {
        return None;
    }
    let version = child(Some(SPARKLE), "shortVersionString")?.text()?.trim();
    // The item's own enclosure: delta patches sit in `<sparkle:deltas>`, which is not a child.
    // Its plain `url`: roxmltree's `attribute("url")` would also match a namespaced `x:url`.
    let url = child(None, "enclosure")?
        .attributes()
        .find(|attribute| attribute.namespace().is_none() && attribute.name() == "url")?
        .value();
    if version.is_empty() || !offerable_url(url) {
        return None;
    }
    Some(Release {
        version: format!("v{}", version.trim_start_matches('v')),
        url: url.to_string(),
        prerelease: channel == Some("pre"),
    })
}

/// This URL becomes where `/download` sends everyone, so only the app's own installer is
/// accepted: under the release download prefix, not climbing back out of it with `..`, and a
/// `.dmg` rather than a checksums file, a CLI archive or the appcast, which live there too.
fn offerable_url(url: &str) -> bool {
    url.starts_with(DOWNLOAD_PREFIX)
        && !url.contains("..")
        && url.ends_with(".dmg")
        && !url.chars().any(|c| c.is_whitespace() || c.is_control())
}

/// Registers `/download`, a temporary redirect to `release`'s installer.
pub fn add(release: &Release, output: &mut Output) -> Result<(), Error> {
    output.redirect("/download", &release.url, 302)?;
    Ok(())
}
