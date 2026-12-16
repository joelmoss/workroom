"""Build the local SwiftPM test bundles once on CI's pinned Xcode.

SwiftPM's multi-root option reads an Xcode workspace. It is not a public interface, so keep it
off developer and release builds. Each package still runs its own `swift test`: that command
discovers its test products from its own manifest, including packages with two test targets.
"""

import subprocess
import sys
from pathlib import Path
from xml.etree import ElementTree as ET


def build(directory, packages):
    # SyntaxHighlighting owns the remote grammar pins. Leave its resolution, retries and build
    # together in the ordinary package runner, rather than creating a second Package.resolved.
    roots = [p for p in packages if p.name != "SyntaxHighlighting"]
    if len(roots) < 2:
        return

    workspace = directory / "Tests.xcworkspace"
    workspace.mkdir()
    tree = ET.Element("Workspace", version="1.0")
    for package in roots:
        ET.SubElement(tree, "FileRef", location=f"absolute:{package.resolve()}")
    ET.ElementTree(tree).write(workspace / "contents.xcworkspacedata", encoding="utf-8")

    scratch = directory / "shared"
    subprocess.run([
        "swift", "build", "--build-tests", "--package-path", roots[0],
        "--scratch-path", scratch, "--multiroot-data-file", workspace,
    ], check=True)

    # Independent scratch paths keep swift test's workspace locks and package resolution local.
    # Only the already-linked products are shared. A fresh directory per run means a missing
    # product fails swift test instead of picking up a previous build.
    products = scratch / "out/Products"
    for package in roots:
        out = directory / "tests" / package.name / "out"
        out.mkdir(parents=True)
        (out / "Products").symlink_to(products, target_is_directory=True)


if __name__ == "__main__":
    build(Path(sys.argv[1]).resolve(), [Path(path) for path in sys.argv[2:]])
