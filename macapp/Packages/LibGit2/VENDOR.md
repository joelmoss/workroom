# Vendored libgit2

`libgit2/` is the part of upstream's tree that its CMake build compiles on macOS for the
configuration in `macapp/Scripts/vendor-libgit2.sh`, unmodified, except for the two
headers CMake would generate, which that script renders from upstream's templates:
`src/util/git2_features.h` (not in upstream's tree) and `include/git2/experimental.h`
(replacing the copy upstream's tree carries).
**Do not edit these files by hand.** Refresh with `macapp/Scripts/vendor-libgit2.sh`.

- Version: `v1.9.8`
- Commit: `22ebbe6b04048de51b74d4735de48503f9f3a7b6`
- Source: https://github.com/libgit2/libgit2/tree/v1.9.8
- Tree SHA-256: `cf5999b62f533778caf25d01e0862064b6335dda5d999f0dcb029cd11b10dc79`
