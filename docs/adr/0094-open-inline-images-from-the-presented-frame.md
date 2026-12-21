# Open inline images from the frame GhosttyKit presents

For [#1017](https://github.com/joelmoss/workroom/issues/1017), allow two macOS GhosttyKit patches as exceptions to [ADR 0061](0061-build-stock-ghosttykit-from-source.md). The daemon stays unpatched. It can already hold a replacement under the same image ID while the pane still shows the original. It also lacks images the renderer loaded from a local path.

The first patch lets Workroom retain the source image from the frame presented in the pane. This works for terminals on this Mac and on a host without a new daemon API. Inline images and image files will ship together in the same read-only image viewer. Supported image files open in image tabs instead of file tabs, a narrow exception to [ADR 0086](0086-workroom-has-no-external-editor-files-open-only-in-file-tabs.md). Host files use the existing host file access path.

The second patch lets Workroom create the terminal at the pane's size in pixels. Ghostty otherwise starts at 800 × 600. The daemon can crop a restored image to that temporary grid and place it over the text above it. Waiting for a resize delays even panes with no images and still leaves a race. Both the terminal and its attach helper need the right grid from the start.

At each engine upgrade, require both patches to apply cleanly and the image probe to pass, including the first placement before any resize. If a patch blocks an upgrade, drop inline image support rather than delay the upgrade. Offer both capabilities upstream and remove each patch when upstream provides its equivalent.
