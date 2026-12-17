"""Check Workroom's agent entry points, not dependencies in build directories."""

import os
import re
import subprocess
import unittest
from collections import defaultdict
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[2]

# Grandfather only these files. A third record with either number must still fail.
HISTORICAL = {
    "0082-a-gone-session-resumes-what-reported-over-osc-7577.md",
    "0082-the-sidebar-open-section-mirrors-the-workroom-tabs.md",
    "0091-a-file-opened-by-path-can-be-any-file-on-the-terminals-machine.md",
    "0091-a-file-tabs-indentation-comes-from-editorconfig-then-settings-then-detection-then-language.md",
}


def duplicate_adrs(names):
    groups = defaultdict(set)
    for name in names:
        if match := re.match(r"(\d+)-", name):
            groups[int(match[1])].add(name)
    duplicates = set()
    for group in groups.values():
        if len(group) > 1:
            duplicates.update(group - HISTORICAL)
    return sorted(duplicates)


CODE_SPAN = re.compile(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)")
DESTINATION = re.compile(r"(?:\]\(\s*|^ {0,3}\[[^\]]+\]:\s*)(?:<([^>]+)>|([^\s)]+))")
ANCHOR = re.compile(r"""<a\b[^>]*?\s(?:id|name)\s*=\s*["']?([^\s"'/>]+)""", re.I)


def prose(path):
    """Keep source line numbers. A shorter fence inside a longer example doesn't close it."""
    closing = None
    for line, text in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if closing:
            if closing.fullmatch(text):
                closing = None
        elif opening := re.match(r"^ {0,3}(`{3,}|~{3,})", text):
            fence = opening[1]
            closing = re.compile(r" {0,3}" + fence + fence[0] + r"*\s*")
        else:
            yield line, text


def markdown_anchors(path):
    headings = set()
    explicit = set()
    for _, text in prose(path):
        explicit.update(ANCHOR.findall(CODE_SPAN.sub("", text)))
        if match := re.match(r"^ {0,3}#{1,6}\s+(.+)", text):
            # Inline code contributes its text to the heading, e.g. "Available commands (`make`)".
            title = re.sub(r"\s+#+$", "", match[1].strip())
            base = re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
            slug = base
            suffix = 0
            while slug in headings:
                suffix += 1
                slug = f"{base}-{suffix}"
            headings.add(slug)
    return headings | explicit


def broken_links(source):
    for line, text in prose(source):
        for bracketed, plain in DESTINATION.findall(CODE_SPAN.sub(" ", text)):
            target = bracketed or plain
            url = urlsplit(target)
            if url.scheme or url.netloc:
                continue
            path = source.parent / unquote(url.path) if url.path else source
            if not path.exists():
                yield f"{source}:{line}: missing {target}"
            elif url.fragment and path.suffix.lower() in {".md", ".markdown"}:
                if unquote(url.fragment) not in markdown_anchors(path):
                    yield f"{source}:{line}: missing heading in {target}"


def shared_skills(root):
    link = root / ".claude/skills"
    skills = root / ".agents/skills"
    return link.is_symlink() and os.readlink(link) == "../.agents/skills" and skills.is_dir()


class InstructionTests(unittest.TestCase):
    def test_claude_uses_shared_skills(self):
        self.assertTrue(shared_skills(ROOT), ".claude/skills must link to .agents/skills")

    def test_instruction_links(self):
        paths = subprocess.check_output(
            ["git", "ls-files", "-z", "AGENTS.md", "*/AGENTS.md", ".agents/skills/*.md",
             "docs/agents/*.md", "docs/macapp/*.md"], cwd=ROOT, text=True).rstrip("\0").split("\0")
        self.assertIn("AGENTS.md", paths)
        missing = [error for path in paths for error in broken_links(ROOT / path)]
        self.assertFalse(missing, "\n".join(missing))

    def test_adr_numbers(self):
        self.assertEqual(duplicate_adrs(p.name for p in (ROOT / "docs/adr").glob("*.md")), [])

    def test_new_collisions_including_a_third_historical_use(self):
        names = HISTORICAL | {"0100-one.md"}
        self.assertEqual(duplicate_adrs(names), [])
        self.assertEqual(duplicate_adrs(names | {"0100-two.md", "0082-three.md"}),
                         ["0082-three.md", "0100-one.md", "0100-two.md"])

    def test_moved_reference(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / ".agents/skills/SKILL.md"
            source.parent.mkdir(parents=True)
            source.write_text("[Guide](../../Guide.md) [Site](https://example.org)")
            guide = root / "Guide.md"
            guide.touch()
            self.assertEqual(list(broken_links(source)), [])
            guide.unlink()
            self.assertEqual(list(broken_links(source)), [f"{source}:1: missing ../../Guide.md"])

    def test_renamed_heading_in_local_markdown(self):
        with TemporaryDirectory() as directory:
            source = Path(directory) / "SKILL.md"
            for name in ("AGENTS.md", "CONTRIBUTING.md", "Guide.markdown"):
                with self.subTest(destination=name):
                    target = f"{name}#available-commands-make"
                    source.write_text(f"# Build\n[Commands]({target})")
                    guide = source.parent / name
                    guide.write_text("### Available commands (`make`)\n")
                    self.assertEqual(list(broken_links(source)), [])
                    guide.write_text("### Build commands\n")
                    self.assertEqual(list(broken_links(source)),
                                     [f"{source}:2: missing heading in {target}"])

    def test_code_examples_are_neither_links_nor_headings(self):
        with TemporaryDirectory() as directory:
            source = Path(directory) / "AGENTS.md"
            source.write_text(
                "``[sample](example.md) ` `` [real](missing.md)\n"
                "````md\n```\n[example](example.md)\n````\n"
                "~~~sh\n# commented\n[example]: sample.md\n~~~\n"
                "[comment](#commented)\n")
            self.assertEqual(list(broken_links(source)), [
                f"{source}:1: missing missing.md",
                f"{source}:10: missing heading in #commented",
            ])

    def test_duplicate_headings_and_explicit_anchors(self):
        with TemporaryDirectory() as directory:
            source = Path(directory) / "AGENTS.md"
            (source.parent / "Guide.md").write_text(
                "# Setup\n## Setup\n# Setup-1\n# Setup\n"
                "<a id=\"pin\"></a>\n<a name='legacy'></a>\n")
            source.write_text(
                "[second](Guide.md#setup-1) [third](Guide.md#setup-2)\n"
                "[collision](Guide.md#setup-1-1) [pin](Guide.md#pin) [old](Guide.md#legacy)\n"
                "[absent](Guide.md#setup-3)\n")
            self.assertEqual(list(broken_links(source)),
                             [f"{source}:3: missing heading in Guide.md#setup-3"])

    def test_reference_destinations(self):
        with TemporaryDirectory() as directory:
            source = Path(directory) / "AGENTS.md"
            (source.parent / "Build Guide.md").touch()
            source.write_text(
                "# Build\n[guide][build] [home][] [web] [local]\n\n"
                "[build]: ./missing.md \"Build guide\"\n"
                "[home]: #build\n[web]: https://example.org\n[local]: <Build Guide.md>\n")
            self.assertEqual(list(broken_links(source)), [f"{source}:4: missing ./missing.md"])

    def test_unshared_skills(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            skills = root / ".agents/skills"
            skills.mkdir(parents=True)
            link = root / ".claude/skills"
            link.mkdir(parents=True)
            self.assertFalse(shared_skills(root))
            link.rmdir()
            link.symlink_to("../.agents/skills")
            self.assertTrue(shared_skills(root))
            skills.rename(root / "moved")
            self.assertFalse(shared_skills(root))


if __name__ == "__main__":
    unittest.main()
