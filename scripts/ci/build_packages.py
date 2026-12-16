"""Build the local SwiftPM test bundles once on CI's pinned Xcode.

SwiftPM's multi-root option reads an Xcode workspace. It is not a public interface, so keep it
off developer and release builds. Each package still runs its own `swift test`: that command
discovers its test products from its own manifest, including packages with two test targets.
"""

import os
import shutil
import subprocess
import sys
import time
from pathlib import Path
from xml.etree import ElementTree as ET


def build(directory, roots):
    workspace = directory / "Tests.xcworkspace"
    workspace.mkdir()
    tree = ET.Element("Workspace", version="1.0")
    for package in roots:
        ET.SubElement(tree, "FileRef", location=f"absolute:{package.resolve()}")
    ET.ElementTree(tree).write(workspace / "contents.xcworkspacedata", encoding="utf-8")

    # SyntaxHighlighting is the only root with remote packages. Give the workspace its pins and
    # keep its resolved checkouts for swift test. Only CI supplies a private copy of the app cache.
    syntax = next((p for p in roots if p.name == "SyntaxHighlighting"), None)
    scratch = directory / "tests" / (syntax or roots[0]).name
    flags = ["--package-path", roots[0], "--scratch-path", scratch,
             "--multiroot-data-file", workspace]
    if syntax:
        pins = workspace / "xcshareddata/swiftpm"
        pins.mkdir(parents=True)
        shutil.copyfile(syntax / "Package.resolved", pins / "Package.resolved")
        flags.append("--force-resolved-versions")
        if cache := os.environ.get("CI_GRAMMAR_CACHE"):
            flags.extend(["--cache-path", cache])
        for attempt in range(3):
            try:
                subprocess.run(["swift", "package", "resolve", *flags], check=True)
                break
            except subprocess.CalledProcessError:
                if attempt == 2:
                    raise
                time.sleep(15)
    subprocess.run(["swift", "build", "--build-tests", *flags], check=True)

    # Independent scratch paths keep swift test's workspace locks and package resolution local.
    # Only the already-linked products are shared. A fresh directory per run means a missing
    # product fails swift test instead of picking up a previous build.
    products = scratch / "out/Products"
    if not products.is_dir():
        sys.exit(f"SwiftPM produced no shared test products in {products}")
    for package in roots:
        out = directory / "tests" / package.name / "out"
        if out == products.parent:
            continue
        out.mkdir(parents=True)
        (out / "Products").symlink_to(products, target_is_directory=True)


if __name__ == "__main__":
    build(Path(sys.argv[1]).resolve(), [Path(path) for path in sys.argv[2:]])
