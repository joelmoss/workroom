# Retire the v2.0.0 session helper client and lift the WorkroomWire freeze

Decision, 2026-12-18. Workroom no longer attaches to terminals held by the legacy Swift session
helper. We removed the `workroom-session` client, its pinned v2.0.0 fixture, the compatibility tests
and the Sentry event. `WorkroomWire` can change again. Its frames still have to agree with the Rust
daemon under [ADR 0005](0005-wire-frame-duplicated.md).

We originally froze the wire and planned to keep the client until at least 2027. An older helper
could not change its protocol or hand a running shell to the daemon. Removing the client would
leave anyone still using that helper unable to reattach.

On November 8 we replaced the date with a measure of actual use. [#610](https://github.com/joelmoss/workroom/pull/610)
reported one event per launch that used the client. Stable v3.0.0 shipped it on November 11.
On December 18, Sentry showed no such events in the preceding 37 days. Both Stable and Nightly
reported other events during that period. That met the agreed threshold, though it cannot rule
out unreported use.

Source: [the retirement decision in #591](https://github.com/joelmoss/workroom/issues/591#issuecomment-7856300733).
The older daemon socket and v2.1.0 fixture are a separate decision under #526.
