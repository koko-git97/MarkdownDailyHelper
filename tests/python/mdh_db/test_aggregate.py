from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import NamedTemporaryFile, TemporaryDirectory
import time
import unittest
from unittest.mock import Mock, patch
from urllib.parse import unquote, urlsplit

from markdown_it import MarkdownIt

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "40_scripts" / "py_scripts"))

from mdh_db import aggregate_output as output
from mdh_db.aggregate import AggregateError, collect_entries, conflicts, filename_part, relative_url, split_type
from mdh_db.aggregate_cli import _arguments, _execute
from mdh_db.aggregate_markdown import render_topics
from mdh_db.aggregate_output import (_canonical_volume_path, _check_spelling, _junction_destination, _location, _physically_within,
                                     _resolve, _writer, generated_bytes, publish)


def volume_alias(path):
    """Get the fixture volume's GUID without altering its mount points."""
    import ctypes
    from ctypes import wintypes

    get_volume = ctypes.WinDLL("kernel32", use_last_error=True).GetVolumeNameForVolumeMountPointW
    get_volume.argtypes = (wintypes.LPCWSTR, wintypes.LPWSTR, wintypes.DWORD)
    get_volume.restype = wintypes.BOOL
    buffer = ctypes.create_unicode_buffer(128)
    if not get_volume(path.anchor, buffer, len(buffer)):
        raise ctypes.WinError(ctypes.get_last_error())
    return Path(buffer.value).joinpath(*path.parts[1:])


class KnowledgeTests(unittest.TestCase):
    def test_operations_and_protection(self):
        from mdh_db.aggregate import edit_knowledge
        text = '{\r\n  "custom": 1.2300, "categories":{"未分類":{"concepts":{}}}\r\n}'
        def edit(kind, action, **kw):
            nonlocal text
            text = edit_knowledge(text, dict(kind=kind, action=action, **kw))
        edit("category", "add", name="Alpha")
        edit("category", "edit", old="Alpha", name="Group")
        edit("concept", "add", name="Sample", category="Group", keywords=["first"])
        for case in [dict(kind="category", action="delete", old="Group"),
                     dict(kind="category", action="edit", old="未分類", name="Other"),
                     dict(kind="category", action="add", name=" "),
                     dict(kind="concept", action="add", name="Ｓample", category="未分類"),
                     dict(kind="concept", action="edit", old="Sample", name="New", category="Group", keywords=[1])]:
            with self.assertRaises(AggregateError):
                edit(**case)
        edit("concept", "edit", old="Sample", name="New", origin="Group", category="未分類")
        edit("category", "delete", old="Group")
        self.assertEqual(json.loads(text)["categories"]["未分類"]["concepts"]["New"]["keywords"], ["first"])
        edit("concept", "delete", old="New", category="未分類")
        self.assertIn('"custom": 1.2300, ', text)
        self.assertNotIn("\n", text.replace("\r\n", ""))

    def test_failed_or_conflicting_publish_retains_original(self):
        from mdh_db.aggregate_cli import _knowledge
        with TemporaryDirectory() as folder:
            path = Path(folder) / "config.json"
            raw = b'\xef\xbb\xbf' + json.dumps({"categories":{"未分類":{"concepts":{}}}}).encode()
            path.write_bytes(raw)
            request = json.dumps({"kind":"save", "edit":json.dumps({"action":"add","kind":"category","name":"A"})})
            args = Mock(config=path, expected_config_hash=sha256(raw).hexdigest(), request=request)
            with patch("mdh_db.aggregate_output.os.replace", side_effect=OSError("locked")), self.assertRaises(OSError):
                _knowledge(args, {})
            self.assertEqual(path.read_bytes(), raw)
            _knowledge(args, {})
            updated = path.read_bytes()
            self.assertTrue(updated.startswith(b"\xef\xbb\xbf"))
            with self.assertRaises(ValueError):
                _knowledge(args, {})
            self.assertEqual(path.read_bytes(), updated)


class AggregateTests(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.daily = self.root / "Daily"
        self.daily.mkdir()
        self.aggregate = self.root / "Aggregate"
        self.config = self.root / "config.json"
        self.set_concepts({})

    def set_concepts(self, concepts):
        categories = {}
        for name, settings in concepts.items():
            values = settings.copy()
            category = values.pop("category", "未分類")
            categories.setdefault(category, {"concepts": {}})["concepts"][name] = values
        categories.setdefault("未分類", {"concepts": {}})
        self.config.write_text(json.dumps({"daily": {"keep": True}, "categories": categories}), encoding="utf-8")

    def write_daily(self, day, text):
        path = self.daily / day[:4] / day[:7] / (day + ".md")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(("# ✅ やったこと\n\n" + text).encode("utf-8"))
        return path

    def command(self, operation, *options):
        args = _arguments([
            operation, f"--config={self.config}", f"--daily-root={self.daily}",
            f"--aggregate-root={self.aggregate}", f"--cwd={self.root}", *options,
        ])
        results = {"registered": False, "warnings": [], "concepts": [], "markdown": None, "index_changed": False}
        issues = []
        code = _execute(args, results, issues)
        return code, results, issues

    def test_type_prefix_and_windows_output_names(self):
        for title, result in [
            ("[Meeting]図書整理", ("Meeting", "図書整理")),
            ("[Meeting] 図書整理", ("Meeting", "図書整理")),
            ("[ Meeting ] 図書整理", ("Meeting", "図書整理")),
            ("[] 図書整理", (None, "[] 図書整理")),
            ("[  ] 図書整理", (None, "[  ] 図書整理")),
            ("[Meeting][Review] 図書整理", ("Meeting", "[Review] 図書整理")),
            ("図書整理", (None, "図書整理")),
        ]:
            self.assertEqual(split_type(title), result)
        self.assertEqual(filename_part("Ｐｙｔｈｏｎ　基礎", suffix=".md"), "Python_基礎.md")
        self.assertEqual(filename_part("C/C++ 入門", suffix=".md"), "C_C++_入門.md")
        self.assertEqual(filename_part("ＣＯＮ", suffix=".md"), "_CON.md")
        for value in ("..", " / ", "a" * 256):
            with self.assertRaises(AggregateError):
                filename_part(value)
        self.assertEqual(conflicts({"a": ("x.md",), "b": ("X.MD", "y.md"), "c": ("INDEX.MD",)},
                                   {"b": "X.MD"}),
                         {"a", "b", "c"})

    def test_root_readme_is_excluded_without_relaxing_daily_validation(self):
        readme = self.daily / "README.md"
        text = "# ✅ やったこと\n## 架空の図書整理\n"
        readme.write_text(text, encoding="utf-8")
        self.assertEqual(collect_entries(self.daily), [])
        self.assertEqual(readme.read_text(encoding="utf-8"), text)
        path = self.write_daily("2026-11-23", "## 図書\n")
        self.assertEqual([entry.path for entry in collect_entries(self.daily)], [path])
        (path.parent / "README.md").write_text(text, encoding="utf-8")
        with self.assertRaisesRegex(AggregateError, "Invalid Daily filename"):
            collect_entries(self.daily)

    def test_title_matching_date_order_and_duplicate_headings(self):
        self.set_concepts({"Python": {"keywords": ["API", "ｐｙｔｈｏｎ"], "category": "開発"}, "API": {}})
        old = self.write_daily("2026-11-01", "## [Review] API\n\nold\n")
        middle = self.write_daily("2026-11-15", "## [Meeting] API\n\nmiddle\n")
        latest = self.write_daily("2026-11-23", "## [Review] ＰＹＴＨＯＮ API\n\nfirst\n"
                                  "\n## [Review] ＰＹＴＨＯＮ API\n\nsecond\n"
                                  "\n## API\n\nuntyped\n\n## [未分類] API\n\nexplicit\n"
                                  "\n## Without match\nPython API\n")
        source_hashes = {path: sha256(path.read_bytes()).digest() for path in (old, middle, latest)}
        output = self.aggregate / "Concept" / "開発" / "Python.md"
        output.parent.mkdir(parents=True)
        output.write_bytes(generated_bytes("# Python\n\n## Review\n\n### 2026-11-01｜API\n",
                                           "aggregate", "Python"))
        code, report, issues = self.command("run")
        self.assertEqual((code, issues), (0, []))
        self.assertEqual([item["topics"] for item in report["concepts"]], [6, 6])
        self.assertTrue(report["concepts"][0]["changed"])
        body = output.read_text(encoding="utf-8")
        self.assertEqual([line for line in body.splitlines() if line.startswith("#")], [
            "# Python",
            "## 目次",
            "## [Review] ＰＹＴＨＯＮ API",
            "## [Review] ＰＹＴＨＯＮ API",
            "## [Review] API",
            "## [未分類] API",
            "## [未分類] API",
            "## [Meeting] API",
        ])
        self.assertLess(body.index("first"), body.index("second"))
        self.assertLess(body.index("untyped"), body.index("explicit"))
        code, preview, issues = self.command("reverse", "--concept=Python", "--type=未分類")
        self.assertEqual((code, issues), (0, []))
        self.assertEqual(preview["markdown"].count("## [未分類] API"), 1)
        self.assertIn("explicit", preview["markdown"])
        self.assertNotIn("untyped", preview["markdown"])
        self.assertEqual({path: sha256(path.read_bytes()).digest() for path in source_hashes}, source_hashes)
        self.assertNotIn("Without match", body)
        snapshot, timestamp = output.read_bytes(), output.stat().st_mtime_ns
        self.assertFalse(self.command("run")[1]["concepts"][0]["changed"])
        self.assertEqual((output.read_bytes(), output.stat().st_mtime_ns), (snapshot, timestamp))

    def test_markdown_uses_token_boundaries_and_rebases_paths(self):
        path = self.write_daily("2026-11-23", """## [ Meeting ]Test

### H3
#### H4
##### H5
###### H6
[Link](asset.txt "title") ![Picture](picture.png) [Anchor](#section) [Web](https://example.org) [Ref][id]

`[code](keep.md)`

```md
### Unchanged
![code](keep.png)
```

> ### Quoted
>
> quoted paragraph

- #### In list

<div>
##### HTML
</div>

<a href="keep.md">HTML</a>

[id]: ref.md
""")
        (path.parent / "asset.txt").write_text("fixture")
        source = path.read_bytes()
        code, report, _ = self.command("reverse", "--concept=Test", "--type= meeting ")
        self.assertEqual(code, 0)
        text = report["markdown"]
        for fragment in ("> ### Quoted", "- #### In list", "<div>\n##### HTML\n</div>",
                         '](Daily/2026/2026-11/asset.txt "title")',
                         "](Daily/2026/2026-11/picture.png)", "](Daily/2026/2026-11/2026-11-23.md#section)",
                         "](https://example.org)", "[Ref][id]", "`[code](keep.md)`",
                         "### Unchanged\n![code](keep.png)", '<a href="keep.md">'):
            self.assertIn(fragment, text)
        self.assertNotIn("## [ Meeting ]Test", text)
        tokens = MarkdownIt().parse(text)
        self.assertEqual([(token.tag, tokens[index + 1].content) for index, token in enumerate(tokens)
                          if token.type == "heading_open" and token.level == 0], [
            ("h1", "Test"), ("h2", "目次"), ("h2", "[Meeting] Test"), ("h3", "H3"),
            ("h4", "H4"), ("h5", "H5"), ("h6", "H6"),
        ])
        self.assertFalse(any("H6 is already" in warning for warning in report["warnings"]))
        self.assertTrue(any("missing" in warning for warning in report["warnings"]))
        self.assertTrue(any("Reference" in warning for warning in report["warnings"]))
        self.assertFalse(self.aggregate.exists())
        self.assertEqual(path.read_bytes(), source)

    def test_table_images_and_links_rebase_without_rewriting_cells(self):
        header = r'| ![Picture](picture.png) | ![Picture](picture.png) |'
        separator = '| :--- | ---: |'
        row = r'| ![A\|B](<picture.png> "title") | [file](notes.txt?q=a\|b#part) |'
        mixed = r'| `![code](keep.png)` ![Picture](picture.png) | ![Web](https://example.org/a.png) |'
        nested = '> ![Picture](picture.png) | Text\n> --- | ---\n> [file](notes.txt) | note'
        fenced = '\n'.join(("~~~md", header, separator, row, "~~~"))
        path = self.write_daily("2026-11-23", "\n".join((
            "## Alpha", "", header, separator, row, mixed, "", nested, "", fenced, "",
        )))
        picture = path.with_name("picture.png")
        notes = path.with_name("notes.txt")
        picture.touch()
        notes.touch()
        original = path.read_bytes()
        self.set_concepts({"Alpha": {}})
        export = self.root / "exports" / "nested" / "report.md"

        for operation, options, output_path in (
            ("run", (), self.aggregate / "Concept" / "未分類" / "Alpha.md"),
            ("reverse", ("--concept=Alpha", f"--output={export}"), export),
        ):
            with self.subTest(operation=operation):
                code, report, issues = self.command(operation, *options)
                self.assertEqual((code, issues), (0, []))
                self.assertEqual(report["warnings"], [])
                image_url = relative_url(picture, output_path.parent)
                notes_url = relative_url(notes, output_path.parent)
                body = output_path.read_text(encoding="utf-8")
                self.assertIn("\n".join((header.replace("picture.png", image_url), separator,
                                         row.replace("picture.png", image_url).replace("notes.txt", notes_url),
                                         mixed.replace("picture.png", image_url))), body)
                self.assertIn(nested.replace("picture.png", image_url).replace("notes.txt", notes_url), body)
                self.assertIn(fenced, body)
        self.assertEqual(path.read_bytes(), original)

    def test_index_compact_categories_preserve_information_and_order(self):
        self.set_concepts({"Beta": {"category": "A"}, "Alpha": {"category": "A"},
                           "Empty": {"category": "A"}, "Gamma": {"category": "B"}})
        self.write_daily("2026-11-22", "## Alpha\nold\n")
        self.write_daily("2026-11-23", "## Beta\nnew\n\n## Gamma\nother\n")
        code, report, issues = self.command("run")
        self.assertEqual((code, issues), (0, []))
        self.assertTrue(report["index_changed"])
        path = self.aggregate / "Concept/index.md"
        text = path.read_text(encoding="utf-8")
        self.assertEqual(text[text.index("# Concept index"):],
                         "# Concept index\n\n## A\n"
                         "- [Beta](A/Beta.md)（1件・2026-11-23）\n"
                         "- [Alpha](A/Alpha.md)（1件・2026-11-22）\n"
                         "- Empty（0件・—）\n\n## B\n"
                         "- [Gamma](B/Gamma.md)（1件・2026-11-23）\n")
        tokens = MarkdownIt().parse(text)
        self.assertEqual([t.tag for t in tokens if t.type == "heading_open"], ["h1", "h2", "h2"])
        self.assertTrue(all(t.hidden for t in tokens if t.type == "paragraph_open" and t.level == 2))
        before = (path.read_bytes(), path.stat().st_mtime_ns)
        self.assertFalse(self.command("run")[1]["index_changed"])
        self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), before)

    def test_unregistered_export_and_zero_topic_file_protection(self):
        self.write_daily("2026-11-23", "## Alpha\nbody\n")
        self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 0)
        standard = self.aggregate / "Concept" / "未分類" / "Alpha.md"
        before = standard.read_bytes()
        export = self.root / "report.md"
        self.assertEqual(self.command("reverse", "--concept=Alpha", f"--output={export}")[0], 0)
        self.assertEqual(standard.read_bytes(), before)
        self.assertIn(b'"kind":"export"', export.read_bytes())
        self.set_concepts({"No match": {}})
        self.assertEqual(self.command("run")[0], 0)
        index = (self.aggregate / "Concept" / "index.md").read_text(encoding="utf-8")
        self.assertIn("No match（0件・—）", index)
        self.assertNotIn("[No match]", index)
        self.assertIsNone(self.command("reverse", "--concept=No match")[1]["concepts"][0]["path"])
        self.assertFalse((self.aggregate / "Concept" / "未分類" / "No_match.md").exists())
        self.assertFalse(json.loads(self.config.read_bytes())["categories"]["未分類"]["concepts"].get("Alpha"))

    def test_generated_local_links_keep_unicode_and_escape_path_delimiters(self):
        self.daily = self.root / "日報 (資料)#100%"
        self.daily.mkdir()
        self.set_concepts({"書誌": {"category": "開発 (設計)#100%"}})
        path = self.write_daily(
            "2026-11-23",
            "## 書誌\n\n[資料](<資料 (第1版) %23100%25.txt?mode=raw#節>)\n\n"
            "![画像](画像%20%28書誌%29%23100%25.png)\n",
        )
        (path.parent / "資料 (第1版) #100%.txt").write_text("fixture", encoding="utf-8")
        (path.parent / "画像 (書誌)#100%.png").touch()
        code, report, issues = self.command("run")
        self.assertEqual((code, issues, report["warnings"]), (0, [], []))

        index = (self.aggregate / "Concept" / "index.md").read_text(encoding="utf-8")
        self.assertIn("[書誌](開発_%28設計%29%23100%25/書誌.md)", index)
        topic = (self.aggregate / "Concept" / "開発_(設計)#100%" / "書誌.md").read_text(encoding="utf-8")
        prefix = "../../../日報%20%28資料%29%23100%25/2026/2026-11/"
        self.assertIn(f"[元の日報]({prefix}2026-11-23.md)", topic)
        self.assertIn(f"[資料](<{prefix}資料%20%28第1版%29%20%23100%25.txt?mode=raw#節>)", topic)
        self.assertIn(f"![画像]({prefix}画像%20%28書誌%29%23100%25.png)", topic)

    @unittest.skipUnless(os.name == "nt", "requires Windows drive paths")
    def test_render_uses_file_uris_for_links_across_windows_drives(self):
        self.daily = self.root / "日報 #100%"
        self.daily.mkdir()
        path = self.write_daily("2026-11-23", "## Alpha\n\n[資料](資料%20%23%25.txt?view=raw#section)\n")
        asset = path.with_name("資料 #%.txt")
        asset.touch()
        drive = "Y" if path.drive.upper() == "Z:" else "Z"
        output = Path(f"{drive}:\\Aggregate")
        warnings = []

        body = render_topics("Alpha", collect_entries(self.daily), output, warnings)

        self.assertEqual(warnings, [])
        for prefix, expected in (("[元の日報](", path), ("[資料](", asset)):
            with self.subTest(prefix=prefix):
                uri = urlsplit(body.split(prefix, 1)[1].split(")", 1)[0])
                self.assertEqual((uri.scheme, uri.netloc), ("file", ""))
                self.assertEqual(Path(unquote(uri.path[1:])), expected)
                self.assertIn("%20%23", uri.path)
                self.assertIn("%25", uri.path)
        self.assertIn("?view=raw#section)", body)

    def test_reparsed_query_and_anchor_keep_their_meaning(self):
        path = self.write_daily(
            "2026-11-23",
            r"## [Meeting] 書誌" "\n\n"
            r"[資料](<資料 (版) %23%25.txt?q=a\)b%2F%3F&next=1#節\)>) "
            r"[アンカー](#a\)b) ![画像](画像.png?size=a\(b#img\))" "\n",
        )
        asset = path.parent / "資料 (版) #%.txt"
        image = path.parent / "画像.png"
        asset.touch()
        image.touch()
        code, report, issues = self.command("reverse", "--concept=書誌", "--type=Meeting")
        self.assertEqual((code, issues, report["warnings"]), (0, [], []))
        tokens = [child for token in MarkdownIt().parse(report["markdown"]) for child in token.children or []]
        source_tokens = [child for token in MarkdownIt().parse(path.read_text(encoding="utf-8"))
                         for child in token.children or []]
        original = [urlsplit(child.attrGet("href") or child.attrGet("src"))
                    for child in source_tokens if child.type in ("link_open", "image")]
        converted = [urlsplit(child.attrGet("href") or child.attrGet("src"))
                     for child in tokens if child.type in ("link_open", "image")
                     and not (child.attrGet("href") or "").startswith("#mdh-")][1:]
        self.assertEqual(len(converted), len(original))
        for before, after, target in zip(original, converted, (asset, path, image)):
            self.assertEqual((after.query, after.fragment), (before.query, before.fragment))
            self.assertEqual((self.root / unquote(after.path)).resolve(), target.resolve())
        self.assertIn("資料%20%28版%29%20%23%25.txt", report["markdown"])
        # Windows forbids '?' in real filenames. Check the encoding on a lexical path.
        self.assertEqual(relative_url(self.root / "資料?.md", self.root), "資料%3F.md")

    def test_multiline_setext_topic_renders_as_one_heading(self):
        path = self.write_daily("2026-11-23", "[R&D * <案> ] First *line*\nSecond line `x_y` ##\n-----------\n\nBody\n")
        original = path.read_bytes()
        code, report, issues = self.command("reverse", "--concept=Second line", "--type=R&D * <案>")
        self.assertEqual((code, issues), (0, []))
        tokens = MarkdownIt().parse(report["markdown"])
        headings = [tokens[index + 1] for index, token in enumerate(tokens)
                    if token.type == "heading_open" and token.tag == "h2"
                    and tokens[index + 1].content != "目次"]
        self.assertEqual(len(headings), 1)
        self.assertEqual([token.type for token in headings[0].children],
                         ["text", "em_open", "text", "em_close", "text", "code_inline", "text"])
        self.assertEqual("".join(token.content for token in headings[0].children),
                         "[R&D * <案>] First line Second line x_y ##")
        self.assertNotIn("\nSecond line\n", report["markdown"])
        self.assertEqual(path.read_bytes(), original)


    def test_type_separators_do_not_replace_source_rules(self):
        self.write_daily("2026-11-23", "## Alpha first\n\nfirst\n\n---\n\nlast\n\n## Alpha second\n\nbody\n")
        parser = MarkdownIt("commonmark")
        entries = collect_entries(self.daily)
        body = render_topics("Alpha", entries, self.root, [])
        self.assertEqual(sum(t.type == "hr" for t in parser.parse(body)), 1)
        empty = render_topics("Alpha", [], self.root, [])
        self.assertEqual(sum(t.type == "hr" for t in parser.parse(empty)), 0)
        self.assertIn("## [未分類] Alpha first", body)

    def test_compact_preserves_markdown_blocks_and_reduces_only_empty_gaps(self):
        from mdh_db.aggregate_markdown import _compact_blank_lines
        parser = MarkdownIt("commonmark").enable("table")
        blocks = [
            "### H3\n\n#### H4\n\n##### H5\n\n###### H6",
            "first  \nforced\nsoft\n\nsecond paragraph",
            "- first\n\n  paragraph\n\n  - nested\n\n- second",
            "> first\n>\n> second",
            "    indented\n\n    still code",
            "```python\nfirst\n\n\nlast\n```",
            "| A | B |\n| --- | --- |\n| x | y |",
            "<pre>\nfirst\n\n\nlast\n</pre>",
        ]
        original = "\n\n\n\n".join(blocks)
        compact = _compact_blank_lines(parser, original)
        self.assertLess(len(compact), len(original))
        self.assertEqual(parser.render(compact), parser.render(original))
        for block in blocks:
            self.assertIn(block, compact)
        self.assertEqual(_compact_blank_lines(parser, compact), compact)

    def test_toc_counts_collision_and_plain_labels(self):
        path = self.write_daily(
            "2026-11-23",
            "## [Review] Alpha *案* [読む](guide.txt) ![画像 `alt`](pic.png) <b>HTML</b> &amp;\n\n"
            "### m**dh**-topic-1\n\n<a name='mdh2-toc'></a>\n\n"
            "## Alpha [括弧] \n\n## [未分類] Alpha\n\n## [Review]\n",
        )
        for asset in ("guide.txt", "pic.png"):
            (path.parent / asset).touch()
        before = sha256(path.read_bytes()).digest()
        entries = collect_entries(self.daily)
        body = render_topics("Alpha", entries, self.root, [])
        self.assertEqual(body, render_topics("Alpha", entries, self.root, []))
        self.assertEqual(before, sha256(path.read_bytes()).digest())
        self.assertIn("Topic数：4件\n- 記録期間：2026-11-23\n", body)
        self.assertIn("**未分類（2件）**", body)
        self.assertIn('id="mdh3-topic-1"', body)
        self.assertEqual(body.count("](#mdh3-toc)"), 4)
        self.assertIn("[（無題）](#mdh3-topic-2) (2026-11-23)", body)
        self.assertIn("[読む](Daily/2026/2026-11/guide.txt)", body)
        tokens = MarkdownIt().parse(body)
        self.assertTrue(any(
            child.content == "Alpha 案 読む 画像 alt HTML &"
            for token in tokens for child in token.children or []
        ))
        empty = render_topics("Alpha", [], self.root, [])
        self.assertIn("Topic数：0件\n- 記録期間：記録なし", empty)
        self.assertIn("該当なし", empty)

    def test_toc_fence_repair_keeps_later_heading_and_source(self):
        self.write_daily("2026-11-22", "## Alpha older\n\n> ~~~\n> quote")
        for opener in ("````py", "  ~~~~"):
            with self.subTest(opener=opener):
                path = self.write_daily("2026-11-23", f"## Alpha newest\n\n{opener}\n## 偽見出し")
                original = path.read_bytes()
                entries = collect_entries(self.daily)
                warnings = []
                body = render_topics("Alpha", entries, self.root, warnings)
                self.assertIn("](#mdh-topic-2)", body)
                self.assertIn("記録期間：2026-11-22 ～ 2026-11-23", body)
                tokens = MarkdownIt().parse(body)
                self.assertEqual(sum(t.type == "heading_open" and t.tag == "h2" for t in tokens), 3)
                self.assertEqual(sum("Unclosed code fence" in warning for warning in warnings), 1)
                self.assertEqual(path.read_bytes(), original)

    def test_toc_structure_failure_preserves_owned_output_and_index(self):
        self.set_concepts({"Alpha": {}, "Beta": {}})
        self.write_daily("2026-11-22", "## Alpha older\ntext\n")
        self.write_daily("2026-11-23", "## Beta\ntext\n")
        self.assertEqual(self.command("run")[0], 0)
        alpha = self.aggregate / "Concept" / "未分類" / "Alpha.md"
        index = self.aggregate / "Concept" / "index.md"
        previous = (alpha.read_bytes(), index.read_bytes())
        for html in ("<!-- open", "<pre>\nopen", "<script>\nopen", "<![CDATA[\nopen"):
            with self.subTest(html=html):
                self.write_daily("2026-11-24", f"## Alpha newest\n\n{html}")
                code, report, issues = self.command("run")
                self.assertEqual(code, 1)
                self.assertEqual([entry["name"] for entry in report["concepts"]], ["Beta"])
                self.assertIn("Navigation", issues[0]["message"])
                self.assertEqual((alpha.read_bytes(), index.read_bytes()), previous)
        self.write_daily("2026-11-24", "## Alpha newest\n\n<div>\ncontent")
        self.assertEqual(self.command("run")[0], 0)

    def test_partial_failures_keep_index_and_skip_all_collisions(self):
        self.write_daily("2026-11-23", "## A/ Test Python Alpha\nbody\n")
        self.aggregate.mkdir()
        index = self.aggregate / "Concept" / "index.md"
        index.parent.mkdir()
        index.write_bytes(b"manual index")
        self.set_concepts({"A/ Test": {}, "A: Test": {}, "Alpha": {}, "index": {"category": "index.md"}})
        code, report, issues = self.command("run")
        self.assertEqual((code, len(issues)), (1, 3))
        self.assertEqual([item["name"] for item in report["concepts"]], ["Alpha"])
        self.assertFalse((self.aggregate / "Concept" / "未分類" / "A_Test.md").exists())
        self.assertEqual(index.read_bytes(), b"manual index")
        self.set_concepts({"Alpha": {}})
        self.assertEqual(self.command("run")[2][0]["code"], "INDEX_FAILED")
        self.assertEqual(index.read_bytes(), b"manual index")

    def test_category_directory_collision_skips_all_affected_concepts(self):
        self.write_daily("2026-11-23", "## Python, PowerShell, Beta and Alpha\nbody\n")
        self.set_concepts({"Python": {"category": "Work A"}, "Beta": {"category": "Work A"}, "Alpha": {}})
        self.assertEqual(self.command("run")[0], 0)
        index = self.aggregate / "Concept" / "index.md"
        target = self.aggregate / "Concept" / "Work_A" / "Python.md"
        beta = self.aggregate / "Concept" / "Work_A" / "Beta.md"
        before = (index.read_bytes(), target.read_bytes(), beta.read_bytes())
        self.set_concepts({"Python": {"category": "Work A"}, "Beta": {"category": "Work A"},
                           "PowerShell": {"category": "Work_A"}, "Alpha": {}})
        self.write_daily("2026-11-23", "## Python, PowerShell, Beta and Alpha\nupdated\n")

        code, report, issues = self.command("run")
        self.assertEqual((code, len(issues)), (1, 3))
        self.assertTrue(all("Category directory" in issue["message"] for issue in issues))
        self.assertEqual([item["name"] for item in report["concepts"]], ["Alpha"])
        self.assertIn(b"updated", (self.aggregate / "Concept" / "未分類" / "Alpha.md").read_bytes())
        self.assertEqual(self.command("reverse", "--concept=Python")[0], 4)
        self.assertFalse((self.aggregate / "Concept" / "Work_A" / "PowerShell.md").exists())
        self.assertEqual((index.read_bytes(), target.read_bytes(), beta.read_bytes()), before)

    def test_json_ui_contract_includes_formal_category_for_preview_and_registration(self):
        self.set_concepts({"Alpha": {"category": "学習 分類"}})
        self.write_daily("2026-11-23", "## [Meeting] Alpha and Beta\nbody\n")
        args = [sys.executable, "-B", "-m", "mdh_db.aggregate_cli", "reverse",
                f"--config={self.config}", f"--daily-root={self.daily}",
                f"--aggregate-root={self.aggregate}", f"--cwd={self.root}"]
        common = {"topics": 1, "path": None, "changed": False}
        process = subprocess.run([*args, "--concept=ａｌｐｈａ", "--type=Meeting"],
                                 cwd=Path(__file__).resolve().parents[3] / "40_scripts" / "py_scripts",
                                 capture_output=True, check=True)
        result = json.loads(process.stdout)
        self.assertEqual(result["contract_version"], 1)
        self.assertEqual(result["exit_code"], 0)
        self.assertEqual(result["result"]["concepts"], [{"name": "Alpha", "category": "学習 分類", **common}])
        self.assertIn("body", result["result"]["markdown"])
        self.assertFalse(self.aggregate.exists())

        code, report, issues = self.command("reverse", "--concept=Beta", "--register")
        self.assertEqual((code, issues), (0, []))
        self.assertTrue(report["registered"])
        self.assertEqual(report["concepts"][0]["category"], "未分類")

    def test_category_run_preserves_index_and_unselected_outputs(self):
        self.set_concepts({"Alpha": {"category": "Work A"}, "Beta": {}})
        self.write_daily("2026-11-23", "## Alpha and Beta\nbody\n")
        self.assertEqual(self.command("run")[0], 0)
        index = self.aggregate / "Concept" / "index.md"
        beta = self.aggregate / "Concept" / "未分類" / "Beta.md"
        before = (index.read_bytes(), beta.read_bytes())
        self.write_daily("2026-11-23", "## Alpha and Beta\nupdated\n")
        code, report, issues = self.command("run", "--category=ＷＯＲＫ Ａ")
        self.assertEqual((code, issues), (0, []))
        self.assertEqual([(item["name"], item["category"]) for item in report["concepts"]], [("Alpha", "Work A")])
        self.assertFalse(report["index_changed"])
        alpha = self.aggregate / "Concept" / "Work_A" / "Alpha.md"
        self.assertIn(b"updated", alpha.read_bytes())
        self.assertEqual((index.read_bytes(), beta.read_bytes()), before)

        with patch("mdh_db.aggregate.collect_entries", side_effect=AssertionError("unexpected scan")):
            with self.assertRaisesRegex(ValueError, "Unknown Category"):
                self.command("run", "--category=missing")
            config = json.loads(self.config.read_bytes())
            config["categories"]["空 分類"] = {"concepts": {}}
            self.config.write_text(json.dumps(config), encoding="utf-8")
            code, report, issues = self.command("run", "--category=空 分類")
        self.assertEqual((code, report["concepts"], issues), (0, [], []))
        self.assertEqual((index.read_bytes(), beta.read_bytes()), before)

    def test_category_run_reports_partial_success_without_replacing_unowned_output(self):
        self.set_concepts({"Alpha": {"category": "Work"}, "Beta": {"category": "Work"}, "Gamma": {}})
        self.write_daily("2026-11-23", "## Alpha, Beta and Gamma\nbody\n")
        manual = self.aggregate / "Concept" / "Work" / "Alpha.md"
        manual.parent.mkdir(parents=True)
        manual.write_bytes(b"manual file")
        code, report, issues = self.command("run", "--category=work")
        self.assertEqual((code, len(issues)), (1, 1))
        self.assertEqual([(item["name"], item["category"]) for item in report["concepts"]], [("Beta", "Work")])
        self.assertEqual(manual.read_bytes(), b"manual file")
        self.assertFalse((self.aggregate / "Concept" / "index.md").exists())
        self.assertFalse((self.aggregate / "Concept" / "未分類" / "Gamma.md").exists())

    def test_category_run_checks_collisions_with_unselected_categories(self):
        self.set_concepts({"Alpha": {"category": "Work A"}, "Beta": {"category": "Work_A"},
                           "Other": {"category": "Work A"}})
        self.write_daily("2026-11-23", "## Alpha, Beta and Other\nbody\n")
        code, report, issues = self.command("run", "--category=Work A")
        self.assertEqual((code, report["concepts"], len(issues)), (4, [], 2))
        self.assertTrue(all("Category directory" in issue["message"] for issue in issues))
        self.assertFalse(self.aggregate.exists())

    def test_individual_replace_failure_does_not_publish_index(self):
        self.set_concepts({"Alpha": {}, "Beta": {}})
        self.write_daily("2026-11-23", "## Alpha\nfirst\n\n## Beta\nfirst\n")
        self.assertEqual(self.command("run")[0], 0)
        alpha = self.aggregate / "Concept" / "未分類" / "Alpha.md"
        index = self.aggregate / "Concept" / "index.md"
        before = (alpha.read_bytes(), index.read_bytes())
        self.write_daily("2026-11-23", "## Alpha\nsecond\n\n## Beta\nsecond\n")
        original_replace = os.replace

        def fail_alpha(source, target):
            if Path(target).name == "Alpha.md":
                raise PermissionError("simulated locked output")
            return original_replace(source, target)

        with patch("mdh_db.aggregate_output.os.replace", side_effect=fail_alpha):
            code, report, issues = self.command("run")
        self.assertEqual(code, 1)
        self.assertIn("simulated locked output", issues[0]["message"])
        self.assertEqual([item["name"] for item in report["concepts"]], ["Beta"])
        self.assertIn(b"second", (self.aggregate / "Concept" / "未分類" / "Beta.md").read_bytes())
        self.assertEqual((alpha.read_bytes(), index.read_bytes()), before)
        self.assertFalse(list(self.aggregate.glob(".mdh-*.tmp")))

    def test_bad_inputs_leave_every_output_unchanged(self):
        self.set_concepts({"Alpha": {}})
        self.write_daily("2026-11-01", "## Alpha\nbody\n")
        self.assertEqual(self.command("run")[0], 0)
        before = {path.name: path.read_bytes() for path in self.aggregate.rglob("*.md")}
        valid_location = self.daily / "2026" / "2026-11"
        cases = [
            (self.daily / "2026-11-30.md", b"bad hierarchy"),
            (valid_location / "2026-11-31.md", b"bad date"),
            (valid_location / "2026-11-30.md", b"\xff"),
            (valid_location / "2026-11-30.md", b"missing worklog"),
        ]
        for path, data in cases:
            with self.subTest(path=path, data=data):
                path.write_bytes(data)
                with self.assertRaisesRegex(AggregateError, path.name.replace(".", r"\.")):
                    self.command("run")
                path.unlink()
                self.assertEqual({p.name: p.read_bytes() for p in self.aggregate.rglob("*.md")}, before)
        for bad in ("{", '{"concepts":[]}', '{"concepts":{"A":{"keywords":[2]}}}'):
            self.config.write_text(bad)
            with self.assertRaises(ValueError):
                self.command("run")
            self.assertEqual({p.name: p.read_bytes() for p in self.aggregate.rglob("*.md")}, before)

    def test_registration_is_saved_before_collecting_and_preserves_existing_settings(self):
        self.write_daily("2026-11-23", "## Other\nbody\n")
        code, report, _ = self.command("reverse", "--concept=Alpha", "--register")
        self.assertEqual(code, 0)
        self.assertTrue(report["registered"])
        self.assertEqual(json.loads(self.config.read_bytes()),
                         {"daily": {"keep": True}, "categories": {"未分類": {"concepts": {"Alpha": {"keywords": []}}}}})
        before = self.config.read_bytes()
        self.assertFalse(self.command("reverse", "--concept=Alpha", "--register")[1]["registered"])
        self.assertEqual(self.config.read_bytes(), before)
        (self.daily / "2026-11-30.md").write_bytes(b"bad hierarchy")
        with self.assertRaises(AggregateError):
            self.command("reverse", "--concept=Beta", "--register")
        self.assertIn("Beta", json.loads(self.config.read_bytes())["categories"]["未分類"]["concepts"])
        self.assertFalse(self.aggregate.exists())
        with self.assertRaises(ValueError):
            self.command("reverse", "--concept=Bad", "--register", "--type=Meeting")

    def test_registration_preserves_json_number_tokens_and_unrelated_settings(self):
        self.write_daily("2026-11-23", "## Other\nbody\n")
        unrelated = '"ネスト": { "値": [0.123456789123456789, 1e400, 123456789012345678901234567890], "型": [true,null,"1e400"] }'
        for concepts in ('{}', '{ "既存": { "keywords": ["日本語"] } }'):
            with self.subTest(concepts=concepts):
                categories = r', "cate\u0067ories": {"未分\u985e": {"c\u006fncepts": CONCEPTS}}'
                original = ('\ufeff \r\n\t{ ' + unrelated + categories.replace("CONCEPTS", concepts) + ' }\r\n').encode()
                self.config.write_bytes(original)
                code, report, issues = self.command("reverse", "--concept=追加", "--register")
                self.assertEqual((code, report["registered"], issues), (0, True, []))
                updated = self.config.read_bytes()
                member = '"追加": {"keywords": []}'
                expected = '{' + member + '}' if concepts == '{}' else '{ ' + member + ', ' + concepts[2:]
                self.assertEqual(updated, original.replace(concepts.encode(), expected.encode(), 1))
                code, report, issues = self.command("reverse", "--concept=追加", "--register")
                self.assertEqual((code, report["registered"], issues), (0, False, []))
                self.assertEqual(self.config.read_bytes(), updated)

    def test_config_hash_uses_bom_and_direct_cli_retains_optional_argument(self):
        self.set_concepts({"Alpha": {}})
        self.write_daily("2026-11-23", "## [Review] Alpha\n")
        raw = b"\xef\xbb\xbf" + self.config.read_bytes()
        self.config.write_bytes(raw)
        args = ("reverse", "--concept=Alpha", "--type=Review")
        self.assertEqual(self.command(*args)[0], 0)
        self.assertEqual(self.command(*args, f"--expected-config-hash={sha256(raw).hexdigest().upper()}")[0], 0)
        with self.assertRaisesRegex(ValueError, "Configuration changed"):
            self.command(*args, f"--expected-config-hash={sha256(raw[3:]).hexdigest()}")
        with self.assertRaisesRegex(ValueError, "64 hexadecimal"):
            self.command(*args, "--expected-config-hash=" + "é" * 64)

    def test_config_change_during_render_blocks_before_directory_creation(self):
        from mdh_db import aggregate_markdown
        self.set_concepts({"Alpha": {}})
        self.write_daily("2026-11-23", "## Alpha\n")
        for destination in ("fixed", "export"):
            for change in ("edit", "delete", "denied"):
                with self.subTest(destination=destination, change=change):
                    self.set_concepts({"Alpha": {}})
                    original = Path.read_bytes
                    extra = ()
                    faults = []

                    def denied(path):
                        if path == self.config:
                            raise PermissionError("fixture")
                        return original(path)

                    def render(*args):
                        if change == "delete":
                            self.config.unlink()
                        elif change == "edit":
                            self.config.write_bytes(self.config.read_bytes() + b"\n")
                        else:
                            fault = patch.object(Path, "read_bytes", denied)
                            fault.start()
                            faults.append(fault)
                        return render_topics(*args)

                    if destination == "export":
                        extra = (f"--output={self.root / 'export' / 'Alpha.md'}",)
                    try:
                        with patch.object(aggregate_markdown, "render_topics", side_effect=render):
                            code, _, issues = self.command("reverse", "--concept=Alpha", *extra)
                        self.assertEqual(code, 4)
                        self.assertIn("configuration", issues[0]["message"].lower())
                        self.assertFalse(self.aggregate.exists())
                        self.assertFalse((self.root / "export").exists())
                    finally:
                        for fault in faults:
                            fault.stop()

    def test_config_change_after_first_publish_stops_later_outputs_and_index(self):
        self.set_concepts({"Alpha": {}, "Beta": {}, "Gamma": {}})
        source = self.write_daily("2026-11-23", "## Alpha\n\n## Beta\n\n## Gamma\n")
        digest = sha256(source.read_bytes()).digest()
        self.assertEqual(self.command("run")[0], 0)
        index = self.aggregate / "Concept" / "index.md"
        before = index.read_bytes()
        beta = self.aggregate / "Concept" / "未分類" / "Beta.md"
        beta_before = beta.read_bytes()

        def mutate_after_publish(path, *args, **kwargs):
            changed = publish(path, *args, **kwargs)
            if path.name == "Alpha.md":
                self.config.write_bytes(self.config.read_bytes() + b"\n")
            return changed

        with patch.object(output, "publish", side_effect=mutate_after_publish) as publisher:
            code, result, issues = self.command("run")
        self.assertEqual(code, 1)
        self.assertEqual(publisher.call_count, 1)
        self.assertEqual([entry["name"] for entry in result["concepts"]], ["Alpha"])
        self.assertIn("Configuration changed", issues[0]["message"])
        self.assertEqual(beta.read_bytes(), beta_before)
        self.assertEqual(index.read_bytes(), before)
        self.assertEqual(sha256(source.read_bytes()).digest(), digest)

    def test_category_config_validation(self):
        from mdh_db.aggregate import decode_config, read_categories, read_concepts

        valid = '{"categories":{"未分類":{"concepts":{}},"Work":{"concepts":{}}}}'
        self.assertEqual(read_categories(decode_config(valid)), ["未分類", "Work"])
        self.assertEqual(read_concepts(decode_config(valid)), [])
        cases = [
            ('{}', 'Set categories'),
            ('{"categories":[]}', 'Set categories'),
            ('{"categories":{"Work":{"concepts":{}}}}', 'Add the category'),
            (valid.replace('"Work":{"concepts":{}}', '"Work":{}'), 'set concepts'),
            (valid.replace('"concepts":{}', '"concepts":[]'), 'set concepts'),
            (valid.replace('"Work"', '""'), 'blank Category'),
            (valid.replace('"Work"', '"Work":{"concepts":{}},"ＷＯＲＫ"'), 'duplicates'),
            (valid.replace('"concepts":{}', '"concepts":{" ": {}}'), 'blank Concept'),
            (valid.replace('"concepts":{}', '"concepts":{"Alpha":{}}'), 'duplicates'),
            (valid.replace('"concepts":{}', '"concepts":{"Alpha":{"keywords":[1]}}'), 'array of strings'),
            (valid.replace('"Work"', '"Work":{"concepts":{}},"Work"'), 'Duplicate JSON key'),
            ('{"concepts":{}}', 'Move top-level concepts'),
            ('{"concepts":{},' + valid[1:], 'Move top-level concepts'),
        ]
        for content, message in cases:
            with self.subTest(content=content):
                with self.assertRaisesRegex(AggregateError, message):
                    read_concepts(decode_config(content))

    def test_registration_uses_formal_names_and_old_outputs_are_retained(self):
        self.write_daily("2026-11-23", "## Alpha\nbody\n")
        self.set_concepts({"Other": {"category": "Work"}})
        self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 0)
        old = self.aggregate / "Concept" / "未分類" / "Alpha.md"
        before = old.read_bytes()
        original = self.config.read_bytes()
        for options in (("--category=Work",), ("--register", "--category=missing")):
            with self.assertRaises(ValueError):
                self.command("reverse", "--concept=Alpha", *options)
            self.assertEqual(self.config.read_bytes(), original)
        self.assertTrue(self.command("reverse", "--concept=Alpha", "--register",
                                     "--category=ＷＯＲＫ")[1]["registered"])
        target = self.aggregate / "Concept" / "Work" / "Alpha.md"
        self.assertIn(b'"concept":"Alpha"', target.read_bytes())
        registered = self.config.read_bytes()
        for options in ((), ("--category=work",)):
            code, report, _ = self.command("reverse", "--concept=ＡＬＰＨＡ", "--register", *options)
            self.assertEqual(code, 0)
            self.assertFalse(report["registered"])
            self.assertEqual(report["concepts"][0]["name"], "Alpha")
        with self.assertRaisesRegex(ValueError, "belongs to"):
            self.command("reverse", "--concept=alpha", "--register", "--category=未分類")
        self.assertEqual(self.config.read_bytes(), registered)
        config = json.loads(registered)
        concept = config["categories"]["Work"]["concepts"].pop("Alpha")
        config["categories"]["Archive"] = {"concepts": {"Alpha": concept}}
        self.config.write_text(json.dumps(config), encoding="utf-8")
        self.assertEqual(self.command("run")[0], 0)
        self.assertTrue((self.aggregate / "Concept" / "Archive" / "Alpha.md").is_file())
        self.assertTrue(target.is_file())
        self.assertEqual(old.read_bytes(), before)

    def test_registration_rejects_invalid_json_without_writing(self):
        for content in (b'{"value":NaN}', b'{"value":Infinity}', b'{"value":-Infinity}', b'{"value":1,}'):
            with self.subTest(content=content):
                self.config.write_bytes(content)
                with self.assertRaises(ValueError):
                    self.command("reverse", "--concept=追加", "--register")
                self.assertEqual(self.config.read_bytes(), content)

    def test_registration_save_failure_stops_before_collection(self):
        before = self.config.read_bytes()
        with patch("mdh_db.aggregate_output.publish", side_effect=OSError("blocked")), \
                patch("mdh_db.aggregate.collect_entries") as collect:
            with self.assertRaisesRegex(OSError, "blocked"):
                self.command("reverse", "--concept=Alpha", "--register")
            collect.assert_not_called()
        self.assertEqual(self.config.read_bytes(), before)
        self.assertFalse(self.aggregate.exists())

    def test_read_failure_and_empty_index(self):
        self.assertEqual(self.command("run")[0], 0)
        index = (self.aggregate / "Concept" / "index.md").read_bytes()
        self.assertNotIn("0件".encode(), index)
        self.set_concepts({"Alpha": {}})
        self.write_daily("2026-11-23", "## Alpha\nbody\n")
        with patch.object(Path, "read_bytes", side_effect=OSError("unreadable")):
            with self.assertRaisesRegex(AggregateError, "2026-11-23.md: unreadable"):
                collect_entries(self.daily)
        self.assertEqual((self.aggregate / "Concept" / "index.md").read_bytes(), index)

    def test_output_ownership_conflicts_and_race_rejection(self):
        path = self.root / "report.md"
        expected = generated_bytes("first\n", "export", "A", "Meeting")
        self.assertTrue(publish(path, expected))
        self.assertFalse(publish(path, expected))
        for different in (
            generated_bytes("new\n", "export", "B", "Meeting"),
            generated_bytes("new\n", "export", "A", "Review"),
            generated_bytes("new\n", "aggregate", "A"),
        ):
            with self.assertRaises(AggregateError):
                publish(path, different)
            self.assertEqual(path.read_bytes(), expected)
        self.assertTrue(publish(path, generated_bytes("changed\n", "export", "A", "ｍｅｅｔｉｎｇ")))
        path.write_bytes(b"manual")
        with self.assertRaises(AggregateError):
            publish(path, expected)
        self.assertEqual(path.read_bytes(), b"manual")
        path.write_bytes(expected)
        with patch("mdh_db.aggregate_output._read_existing", side_effect=(expected, b"changed externally")):
            with self.assertRaisesRegex(AggregateError, "changed before saving"):
                publish(path, generated_bytes("new\n", "export", "A", "Meeting"))
        self.assertEqual(path.read_bytes(), expected)
        self.assertFalse(list(self.root.glob(".mdh-*.tmp")))

    def test_export_protects_daily_and_config_and_aggregate_roots(self):
        daily = self.write_daily("2026-11-23", "## Alpha\nbody\n")
        source, config = daily.read_bytes(), self.config.read_bytes()
        for target in (daily, self.config, self.aggregate / "external.md"):
            code, _, issues = self.command("reverse", "--concept=Alpha", f"--output={target}")
            self.assertEqual(code, 4)
            self.assertIn("Protected output", issues[0]["message"])
        self.assertFalse(self.aggregate.exists())
        self.assertEqual((daily.read_bytes(), self.config.read_bytes()), (source, config))

    def junction(self, alias, actual):
        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", str(alias), str(actual)],
                       check=True, capture_output=True)
        self.addCleanup(lambda: alias.rmdir() if os.path.lexists(alias) else None)

    def config_junction(self):
        install = self.root / "install"
        settings = install / "50_settings"
        settings.mkdir(parents=True)
        alias = self.root / "alias"
        self.junction(alias, volume_alias(install))
        self.config = alias / "50_settings" / "config.json"
        self.set_concepts({})
        module = patch("mdh_db.aggregate_cli.__file__", str(install / "40_scripts/py_scripts/mdh_db/aggregate_cli.py"))
        module.start()
        self.addCleanup(module.stop)
        return settings / "config.json"

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID junctions")
    def test_config_guid_registration_and_knowledge_reload(self):
        from mdh_db.aggregate_cli import _knowledge
        actual = self.config_junction()
        self.assertTrue(self.command("reverse", "--concept=Alpha", "--register")[1]["registered"])
        for edit in (dict(kind="category", action="add", name="Group"),
                     dict(kind="concept", action="edit", old="Alpha", origin="未分類",
                          category="Group", name="Beta", keywords=["first"])):
            request = json.dumps(dict(kind="save", edit=json.dumps(edit)))
            args = Mock(config=self.config, expected_config_hash=sha256(actual.read_bytes()).hexdigest(),
                        request=request)
            report = {}
            _knowledge(args, report)
            self.assertEqual(report["hash"], sha256(actual.read_bytes()).hexdigest())
        data = json.loads(actual.read_bytes())
        self.assertEqual(data["categories"]["Group"]["concepts"]["Beta"]["keywords"], ["first"])
        self.assertEqual(data["daily"], {"keep": True})

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID junctions")
    def test_config_rejects_nested_and_foreign_junctions(self):
        actual = self.config_junction()
        before = actual.read_bytes()
        other = self.root / "other"
        other.mkdir()
        self.junction(other / "50_settings", actual.parent)
        foreign = self.root / "foreign"
        self.junction(foreign, actual.parents[1])
        with patch("mdh_db.aggregate_cli.__file__", str(other / "40_scripts/py_scripts/mdh_db/aggregate_cli.py")):
            for root in (other, foreign):
                self.config = root / "50_settings/config.json"
                with self.assertRaises(ValueError):
                    self.command("reverse", "--concept=Beta", "--register")
                self.assertEqual(actual.read_bytes(), before)

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID junctions")
    def test_config_retarget_after_flush(self):
        actual = self.config_junction()
        before = actual.read_bytes()
        other = self.root / "other/50_settings/config.json"
        other.parent.mkdir(parents=True)
        other.write_bytes(before)
        alias = self.config.parents[1]
        flush = os.fsync

        def retarget(fd):
            flush(fd)
            alias.rmdir()
            self.junction(alias, volume_alias(other.parents[1]))

        with patch.object(os, "fsync", side_effect=retarget), self.assertRaises(AggregateError):
            self.command("reverse", "--concept=Beta", "--register")
        self.assertEqual((actual.read_bytes(), other.read_bytes()), (before, before))
        self.assertFalse(list(actual.parent.glob(".mdh-*.tmp")))

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID paths")
    def test_guid_spelling_and_missing_ancestor_identity(self):
        import stat
        from types import SimpleNamespace

        root = volume_alias(self.root)
        _check_spelling(Path(root.anchor), allow_volume=True)
        final = _canonical_volume_path(root / "missing" / "folder")
        self.assertEqual(_location(final), _location(self.root / "missing" / "folder"))
        for invalid in (root, Path(r"\\?\Volume{bad}\folder"), Path(r"\\server\share\folder"),
                        Path(r"\\?\GLOBALROOT\Device\folder"), Path(r"\\.\C:\folder"),
                        root / ".." / "folder", root / "NUL"):
            with self.subTest(path=invalid), self.assertRaises(AggregateError):
                _check_spelling(invalid, allow_volume=invalid != root)
        self.assertEqual(_location(root / "missing" / "file.md"),
                         _location(self.root / "missing" / "FILE.md"))
        self.assertNotEqual(_location(root / "elsewhere" / "file.md"),
                            _location(self.root / "missing" / "file.md"))
        self.assertTrue(_physically_within(root / "missing" / "file.md", self.root / "missing"))
        self.assertFalse(_physically_within(root / "elsewhere" / "file.md", self.root / "missing"))
        info = SimpleNamespace(st_reparse_tag=stat.IO_REPARSE_TAG_MOUNT_POINT,
                               st_file_attributes=stat.FILE_ATTRIBUTE_DIRECTORY)
        with patch("mdh_db.aggregate_output.os.readlink", return_value=root.anchor):
            self.assertEqual(_junction_destination(self.root / "link", info), Path(root.anchor))
        for invalid in (root.anchor.rstrip("\\"), r"\\?\Volume{bad}\folder",
                        r"\\?\UNC\server\share\folder", r"\\?\GLOBALROOT\Device\folder", r"C:relative"):
            with self.subTest(destination=invalid), patch("mdh_db.aggregate_output.os.readlink", return_value=str(invalid)):
                with self.assertRaises(AggregateError):
                    _junction_destination(self.root / "link", info)
        self.assertEqual(relative_url(root / "file.md", root), "file.md")
        self.assertEqual(relative_url(self.root / "file.md", root), "file.md")
        with self.assertRaises(AggregateError):
            relative_url(root / "file.md", self.root)
        with patch("mdh_db.aggregate_output._canonical_volume_path", side_effect=PermissionError):
            with self.assertRaises(PermissionError):
                _resolve(root)

    @unittest.skipUnless(os.name == "nt", "requires Windows paths")
    def test_relative_url_guid_mixed_paths(self):
        guid = Path("\\\\?\\Volume{01234567-89ab-cdef-0123-456789abcdef}\\")
        directory = guid / "output"
        target = Path("C:/source/資料 空白.md")
        canonical = Path(str(guid).upper()) / "source" / target.name
        with patch.object(output, "_canonical_volume_path", return_value=canonical):
            self.assertEqual(relative_url(target, directory), "../source/資料%20空白.md")

        cases = (Path(str(canonical).replace("01234567", "76543210")),
                 OSError("no GUID"), AggregateError("path too long"))
        for result in cases:
            with self.subTest(result=result), patch.object(
                    output, "_canonical_volume_path",
                    **({"side_effect": result} if isinstance(result, Exception) else {"return_value": result})):
                self.assertEqual(relative_url(target, directory), target.as_uri())

        unc = Path(r"\\server\share\missing file.md")
        with patch.object(output, "_canonical_volume_path", return_value=unc):
            self.assertEqual(relative_url(unc, directory), unc.as_uri())
        self.assertEqual(relative_url(target, Path("c:/output")), "../source/資料%20空白.md")

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID paths")
    def test_guid_and_dos_output_use_same_mutex(self):
        path = self.root / "missing.md"
        with patch.object(output, "_windows_mutex") as mutex:
            with _writer(path):
                pass
            with _writer(volume_alias(self.root) / path.name):
                pass
        keys = [call.args[0] for call in mutex.call_args_list]
        self.assertEqual(len(keys), 2)
        self.assertEqual(keys[0], keys[1])

    @unittest.skipUnless(os.name == "nt", "requires Windows API bindings")
    def test_canonical_volume_path_windows_api_branches(self):
        import ctypes

        path = self.root / "missing"
        guid = volume_alias(self.root)
        invalid = ctypes.c_void_p(-1).value
        cases = (
            ("DOS fallback", [7], 0, [(0, 3, None), (4, 0, str(path))], [1, 0], path, None),
            ("GUID", [7], 0, [(4, 0, str(guid / path.name))], [1], guid / path.name, None),
            ("GUID failure", [7], 0, [(0, 3, None), (0, 3, None)], [1, 0], None, 3),
            ("missing", [invalid, 7], 2, [(4, 0, str(guid))], [1], guid / path.name, None),
            ("open denied", [invalid], 5, [], [], None, 5),
            ("query denied", [7], 0, [(0, 5, None)], [1], None, 5),
            ("buffer full", [7], 0, [(32768, 0, None)], [1], None, "too long"),
        )
        for name, handles, open_error, replies, flags, expected, error in cases:
            with self.subTest(case=name):
                kernel = Mock()
                kernel.CreateFileW.side_effect = handles
                responses = iter(replies)

                def final_name(handle, buffer, capacity, mode):
                    size, last_error, value = next(responses)
                    ctypes.set_last_error(last_error)
                    if value is not None:
                        buffer.value = value
                    return size

                kernel.GetFinalPathNameByHandleW.side_effect = final_name
                ctypes.set_last_error(open_error)
                with patch.object(ctypes, "WinDLL", return_value=kernel):
                    if error is None:
                        self.assertEqual(_canonical_volume_path(path), expected)
                    elif error == "too long":
                        with self.assertRaisesRegex(AggregateError, error):
                            _canonical_volume_path(path)
                    else:
                        with self.assertRaises(OSError) as raised:
                            _canonical_volume_path(path)
                        self.assertEqual(raised.exception.winerror, error)
                opened = [call.args[0] for call in kernel.CreateFileW.call_args_list]
                self.assertEqual(opened, [str(item) for item in (path, *path.parents)][:len(handles)])
                self.assertEqual([call.args[3] for call in kernel.GetFinalPathNameByHandleW.call_args_list], flags)
                self.assertEqual([call.args[0] for call in kernel.CloseHandle.call_args_list],
                                 [handle for handle in handles if handle != invalid])

    @unittest.skipUnless(os.name == "nt", "requires Windows path aliases")
    def test_export_rejects_existing_and_missing_daily_paths_through_aliases(self):
        import ctypes
        from ctypes import wintypes

        self.daily = self.root / "Long Daily Directory"
        self.daily.mkdir()
        self.set_concepts({"Alpha": {}})
        daily = self.write_daily("2026-11-23", "## Alpha\nfixture\n")
        before = daily.read_bytes()
        dos = self.root / "DOS"
        guid = self.root / "GUID"
        self.junction(dos, self.daily)
        self.junction(guid, volume_alias(self.daily))
        aliases = [self.daily, Path(str(self.daily).upper()), dos, guid]
        short_name = ctypes.WinDLL("kernel32", use_last_error=True).GetShortPathNameW
        short_name.argtypes = (wintypes.LPCWSTR, wintypes.LPWSTR, wintypes.DWORD)
        short_name.restype = wintypes.DWORD
        buffer = ctypes.create_unicode_buffer(32768)
        size = short_name(str(self.daily), buffer, len(buffer))
        if 0 < size < len(buffer) and Path(buffer.value) != self.daily:
            aliases.append(Path(buffer.value))
        for alias in aliases:
            for relative in (daily.relative_to(self.daily), Path("missing.md")):
                with self.subTest(alias=alias, relative=relative):
                    code, _, issues = self.command("reverse", "--concept=Alpha", f"--output={alias / relative}")
                    self.assertEqual(code, 4)
                    self.assertIn("Protected output", issues[0]["message"])
        self.assertEqual(daily.read_bytes(), before)
        self.assertFalse((self.daily / "missing.md").exists())

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID junctions")
    def test_guid_ancestor_chain_publish_links_and_protection(self):
        actual = self.root / "集約 実体"
        actual.mkdir()
        guid_alias = self.root / "GUID link"
        self.junction(guid_alias, volume_alias(actual))
        self.assertIn("Volume{", os.readlink(guid_alias))
        outer = self.root / "DOS link"
        self.junction(outer, guid_alias)
        self.aggregate = outer / "new" / "inner"
        self.set_concepts({"Alpha": {"category": "Work"}, "Beta": {"category": "Work"}})
        self.write_daily("2026-11-24", "## Beta\nfixture\n")
        daily = self.write_daily("2026-11-23", "## Alpha\n[asset](asset.txt)\n")
        asset = daily.with_name("asset.txt")
        asset.write_bytes(b"asset")
        original = daily.read_bytes(), self.config.read_bytes(), asset.read_bytes()
        self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 0)
        target = actual / "new" / "inner" / "Concept" / "Work" / "Alpha.md"
        content = target.read_text(encoding="utf-8")
        self.assertIn(relative_url(daily, target.parent), content)
        self.assertIn(relative_url(asset, target.parent), content)
        self.assertNotIn("file:", content)
        code, report, _ = self.command("reverse", "--concept=Alpha")
        self.assertEqual(code, 0)
        self.assertFalse(report["concepts"][0]["changed"])
        self.assertEqual(self.command("run")[0], 0)
        self.assertTrue((target.parent / "Beta.md").is_file())
        index = target.parent.parent / "index.md"
        self.assertIn("[Alpha](Work/Alpha.md)", index.read_text(encoding="utf-8"))
        self.assertEqual(self.command("reverse", "--concept=Alpha", f"--output={guid_alias / 'export.md'}")[0], 0)

        protected_alias = self.root / "daily alias"
        self.junction(protected_alias, volume_alias(self.daily))
        config_alias = self.root / "config alias"
        self.junction(config_alias, volume_alias(self.config.parent))
        for path in (protected_alias / "blocked.md", config_alias / "config.json",
                     config_alias / "config.template.json", guid_alias / "new" / "inner" / "blocked.md"):
            with self.subTest(path=path):
                code, _, issues = self.command("reverse", "--concept=Alpha", f"--output={path}")
                self.assertEqual(code, 4)
                self.assertIn("Protected output", issues[0]["message"])
        self.assertEqual((daily.read_bytes(), self.config.read_bytes(), asset.read_bytes()), original)
        self.assertFalse((self.daily / "blocked.md").exists())
        self.assertFalse(self.config.with_name("config.template.json").exists())

        self.set_concepts({"Alpha": {"category": "internal"}})
        internal = target.parent.parent / "internal"
        self.junction(internal, volume_alias(actual))
        code, _, issues = self.command("reverse", "--concept=Alpha")
        self.assertEqual(code, 4)
        self.assertIn("at or above", issues[0]["message"])

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID junctions")
    def test_mixed_guid_cycle_and_missing_target_are_rejected(self):
        first = self.root / "first"
        second = self.root / "second"
        self.junction(first, volume_alias(second))
        self.aggregate = first
        self.write_daily("2026-11-23", "## Alpha\nfixture\n")
        code, _, issues = self.command("reverse", "--concept=Alpha")
        self.assertEqual(code, 4)
        self.assertIn("destination is missing", issues[0]["message"])
        self.junction(second, first)
        code, _, issues = self.command("reverse", "--concept=Alpha")
        self.assertEqual(code, 4)
        self.assertIn("circular", issues[0]["message"])

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID paths")
    def test_guid_without_dos_name_keeps_index_links_relative(self):
        actual = self.root / "actual"
        actual.mkdir()
        self.junction(self.aggregate, volume_alias(actual))
        daily = self.write_daily("2026-11-23", "## Alpha\nfixture\n")
        self.set_concepts({"Alpha": {}})
        daily_alias = self.root / "daily alias"
        self.junction(daily_alias, volume_alias(self.daily))
        settings = self.root / "settings alias"
        self.junction(settings, volume_alias(self.config.parent))
        before = daily.read_bytes(), self.config.read_bytes()
        # The real GUID path is usable. Simulate only the absence of a DOS final name.
        with patch("mdh_db.aggregate_output._canonical_volume_path", side_effect=lambda path, **kwargs: path):
            code, _, issues = self.command("run")
            for protected in (daily_alias / "blocked.md", settings / "config.json",
                              settings / "config.template.json", actual / "blocked.md"):
                with self.subTest(protected=protected):
                    failure, _, diagnostics = self.command("reverse", "--concept=Alpha", f"--output={protected}")
                    self.assertEqual(failure, 4)
                    self.assertIn("Protected output", diagnostics[0]["message"])
        self.assertEqual((code, issues), (0, []))
        self.assertEqual((daily.read_bytes(), self.config.read_bytes()), before)
        self.assertFalse((actual / "blocked.md").exists())
        self.assertIn(daily.as_uri(), (actual / "Concept" / "未分類" / "Alpha.md").read_text(encoding="utf-8"))
        self.assertIn("[Alpha](未分類/Alpha.md)", (actual / "Concept" / "index.md").read_text(encoding="utf-8"))

    @unittest.skipUnless(os.name == "nt", "requires Windows GUID junctions")
    def test_guid_junction_retarget_before_publish_keeps_original(self):
        old = self.root / "old"
        new = self.root / "new"
        old.mkdir()
        new.mkdir()
        self.junction(self.aggregate, volume_alias(old))
        self.write_daily("2026-11-23", "## Alpha\nold\n")
        self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 0)
        original = (old / "Concept" / "未分類" / "Alpha.md").read_bytes()
        self.write_daily("2026-11-23", "## Alpha\nchanged\n")
        fsync = os.fsync

        def retarget(fd):
            fsync(fd)
            self.aggregate.rmdir()
            self.junction(self.aggregate, volume_alias(new))

        with patch("mdh_db.aggregate_output.os.fsync", side_effect=retarget):
            code, _, issues = self.command("reverse", "--concept=Alpha")
        self.assertEqual(code, 4)
        self.assertIn("Output directory changed", issues[0]["message"])
        self.assertEqual((old / "Concept" / "未分類" / "Alpha.md").read_bytes(), original)
        self.assertEqual(list((old / "Concept" / "未分類").iterdir()), [old / "Concept" / "未分類" / "Alpha.md"])
        self.assertFalse(list(new.iterdir()))

    @unittest.skipUnless(os.name == "nt", "requires Windows mutexes")
    def test_mutex_blocks_a_separate_process_for_same_output_path(self):
        script = """
import ctypes
from ctypes import wintypes
from pathlib import Path
import sys

sys.path.insert(0, sys.argv[1])
from mdh_db.aggregate_output import _writer

win_dll = ctypes.WinDLL

def observe_wait(*args, **kwargs):
    kernel = win_dll(*args, **kwargs)
    wait = kernel.WaitForSingleObject
    wait.argtypes = (wintypes.HANDLE, wintypes.DWORD)
    wait.restype = wintypes.DWORD

    def observed(handle, timeout):
        result = wait(handle, 0)
        if result == 258:  # WAIT_TIMEOUT: the kernel confirmed contention.
            Path(sys.argv[3]).touch()
            return wait(handle, timeout)
        return result

    kernel.WaitForSingleObject = observed
    return kernel

ctypes.WinDLL = observe_wait
with _writer(Path(sys.argv[2])):
    print("locked", flush=True)
"""
        package = str(Path(__file__).resolve().parents[3] / "40_scripts" / "py_scripts")
        dos = self.root / "lock.md"

        def command(path, marker):
            return [sys.executable, "-B", "-c", script, package, str(path), str(marker)]

        def assert_uncontended(path, label):
            marker = self.root / label
            result = subprocess.run(command(path, marker), capture_output=True, text=True, timeout=8)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "locked")
            self.assertFalse(marker.exists())

        assert_uncontended(dos, "control")
        key = sha256(str(dos).upper().encode("utf-8")).hexdigest()
        marker = self.root / "waited"
        child = None
        try:
            with output._windows_mutex(key, dos):
                child = subprocess.Popen(command(dos, marker), stdout=subprocess.PIPE,
                                         stderr=subprocess.PIPE, text=True)
                deadline = time.monotonic() + 8
                while not marker.exists():
                    if child.poll() is not None:
                        stdout, stderr = child.communicate(timeout=2)
                        self.fail(f"Child exited before contention ({child.returncode}): {stdout}{stderr}")
                    if time.monotonic() >= deadline:
                        child.kill()
                        stdout, stderr = child.communicate(timeout=5)
                        self.fail(f"Child did not report kernel contention: {stdout}{stderr}")
                    time.sleep(0.01)
                self.assertIsNone(child.poll())
            stdout, stderr = child.communicate(timeout=8)
            self.assertEqual(child.returncode, 0, stderr)
            self.assertEqual(stdout.strip(), "locked")
        finally:
            if child is not None:
                if child.poll() is None:
                    child.kill()
                child.communicate(timeout=5)

    def test_export_refuses_a_symbolic_link(self):
        self.write_daily("2026-11-23", "## Alpha\nbody\n")
        actual = self.root / "actual"
        actual.mkdir()
        alias = self.root / "alias"
        try:
            alias.symlink_to(actual, target_is_directory=True)
        except OSError as error:
            self.skipTest(f"Cannot create directory symlink: {error}")
        code, _, issues = self.command("reverse", "--concept=Alpha", f"--output={alias / 'file.md'}")
        self.assertEqual(code, 4)
        self.assertIn("Unsafe output path", issues[0]["message"])
        self.assertFalse(list(actual.iterdir()))

    @unittest.skipUnless(os.name == "nt", "requires Windows junctions")
    def test_junction_root_ancestor_index_export_and_path_lock(self):
        daily = self.write_daily("2026-11-23", "## Alpha\nbody\n")
        self.set_concepts({"Alpha": {}})
        actual = self.root / "物理 ルート"
        actual.mkdir()
        alias = self.root / "論理 ルート"
        self.junction(alias, actual)
        self.aggregate = alias / "集約"
        destination = actual / "集約" / "Concept" / "未分類" / "Alpha.md"
        with patch("mdh_db.aggregate_output._writer", wraps=_writer) as writer:
            self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 0)
            writer.assert_called_once_with(destination)
        self.assertIn(relative_url(daily, destination.parent), destination.read_text(encoding="utf-8"))
        self.aggregate = destination.parents[2]
        with patch("mdh_db.aggregate_output._writer", wraps=_writer) as writer:
            code, report, _ = self.command("reverse", "--concept=Alpha")
            self.assertEqual(code, 0)
            self.assertFalse(report["concepts"][0]["changed"])
            writer.assert_called_once_with(destination)
        self.aggregate = self.root / "集約 別名"
        self.junction(self.aggregate, destination.parents[2])
        self.assertEqual(self.command("run")[0], 0)
        index = destination.parent.parent / "index.md"
        before = index.read_bytes()
        self.assertIn("[Alpha](未分類/Alpha.md)".encode(), before)
        destination.write_text("manual", encoding="utf-8")
        self.set_concepts({"Alpha": {}, "Empty": {}})
        self.assertEqual(self.command("run")[0], 1)
        self.assertEqual(index.read_bytes(), before)
        self.assertEqual(destination.read_text(encoding="utf-8"), "manual")
        self.assertEqual(self.command("reverse", "--concept=Alpha", f"--output={alias / '報告 書.md'}")[0], 0)
        self.assertTrue((actual / "報告 書.md").is_file())

    @unittest.skipUnless(os.name == "nt", "requires Windows junctions")
    def test_internal_protected_broken_and_circular_junctions(self):
        daily = self.write_daily("2026-11-23", "## Alpha\nbody\n")
        self.aggregate.mkdir()
        inside = self.aggregate / "inside"
        inside.mkdir()
        outside = self.root / "outside"
        outside.mkdir()
        self.set_concepts({"Alpha": {"category": "alias"}})
        (self.aggregate / "Concept").mkdir()
        alias = self.aggregate / "Concept" / "alias"
        for actual in (inside, outside, self.daily):
            with self.subTest(actual=actual):
                self.junction(alias, actual)
                self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 4)
                self.assertFalse((actual / "Concept" / "未分類" / "Alpha.md").exists())
                alias.rmdir()
        for actual in (inside, self.daily):
            link = self.root / "protected"
            self.junction(link, actual)
            self.assertEqual(self.command("reverse", "--concept=Alpha", f"--output={link / 'file.md'}")[0], 4)
            link.rmdir()
        self.junction(self.root / "settings", self.config.parent)
        template = self.config.with_name("config.template.json")
        template.write_bytes(b"settings template")
        before = self.config.read_bytes()
        for protected in (self.config, template):
            code, _, issues = self.command("reverse", "--concept=Alpha",
                                           f"--output={self.root / 'settings' / protected.name}")
            self.assertEqual(code, 4)
            self.assertIn("Protected output", issues[0]["message"])
        self.assertEqual(self.config.read_bytes(), before)
        self.assertEqual(template.read_bytes(), b"settings template")
        self.junction(alias, outside)
        outside.rmdir()
        self.assertEqual(self.command("reverse", "--concept=Alpha", f"--output={alias / 'file.md'}")[0], 4)
        self.junction(outside, alias)
        self.assertEqual(self.command("reverse", "--concept=Alpha", f"--output={alias / 'file.md'}")[0], 4)
        self.assertTrue(daily.is_file())

    @unittest.skipUnless(os.name == "nt", "requires Windows junctions")
    def test_registration_and_retargeting_preserve_existing_files(self):
        self.write_daily("2026-11-23", "## Alpha\nbody\n")
        actual = self.root / "actual"
        other = self.root / "other"
        actual.mkdir()
        other.mkdir()
        self.junction(self.aggregate, actual)
        original_config = self.config
        self.config.rename(actual / "config.json")
        self.config = self.aggregate / "config.json"
        before = self.config.read_bytes()
        with self.assertRaises(AggregateError):
            self.command("reverse", "--concept=Alpha", "--register")
        self.assertEqual(self.config.read_bytes(), before)
        self.config = original_config
        self.config.write_bytes(before)
        self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 0)
        output = actual / "Concept" / "未分類" / "Alpha.md"
        before = output.read_bytes()
        self.write_daily("2026-11-23", "## Alpha\nnew body\n")
        flush = os.fsync

        def retarget(descriptor):
            flush(descriptor)
            self.aggregate.rmdir()
            self.junction(self.aggregate, other)

        with patch("mdh_db.aggregate_output.os.fsync", side_effect=retarget):
            self.assertEqual(self.command("reverse", "--concept=Alpha")[0], 4)
        self.assertEqual(output.read_bytes(), before)
        self.assertFalse(list(actual.glob(".mdh-*.tmp")))
        self.assertFalse(list(other.iterdir()))

    @unittest.skipUnless(os.name == "nt", "requires Windows junctions")
    def test_mdrun_keeps_initial_root_after_first_concept_is_published(self):
        self.write_daily("2026-11-23", "## Alpha\nfirst\n\n## Beta\nsecond\n")
        self.set_concepts({"Alpha": {}, "Beta": {}})
        actual = self.root / "actual"
        other = self.root / "other"
        actual.mkdir()
        other.mkdir()
        self.junction(self.aggregate, actual)
        self.assertEqual(self.command("run")[0], 0)
        index = (actual / "Concept" / "index.md").read_bytes()
        beta = (actual / "Concept" / "未分類" / "Beta.md").read_bytes()
        self.write_daily("2026-11-23", "## Alpha\nupdated first\n\n## Beta\nupdated second\n")

        def retarget_after_publish(path, *args, **kwargs):
            changed = publish(path, *args, **kwargs)
            self.assertEqual(path, actual / "Concept" / "未分類" / "Alpha.md")
            self.aggregate.rmdir()
            self.junction(self.aggregate, other)
            return changed

        with patch("mdh_db.aggregate_output.publish", side_effect=retarget_after_publish):
            code, report, issues = self.command("run")
        self.assertEqual(code, 1)
        self.assertTrue(report["concepts"][0]["changed"])
        self.assertEqual(issues[0]["code"], "CONCEPT_FAILED")
        self.assertEqual((actual / "Concept" / "index.md").read_bytes(), index)
        self.assertEqual((actual / "Concept" / "未分類" / "Beta.md").read_bytes(), beta)
        self.assertFalse(list(other.iterdir()))

    @unittest.skipUnless(os.name == "nt", "requires Windows junctions")
    def test_period_output_through_volume_junction_refuses_internal_junction(self):
        actual = self.root / "actual"
        actual.mkdir()
        self.junction(self.aggregate, volume_alias(actual))
        self.write_daily("2026-11-23", "## Alpha\nbody\n")
        from mdh_db.aggregate_cli import _execute_period

        def args(kind, period):
            return _arguments([kind, f"--period={period}", f"--config={self.config}",
                               f"--cwd={self.root}", f"--daily-root={self.daily}", f"--aggregate-root={self.aggregate}"])

        self.assertEqual(_execute_period(args("monthly", "2026-11"), {}), 0)
        self.assertTrue((actual / "Monthly" / "2026-11.md").is_file())
        self.junction(actual / "Weekly", self.daily)
        with self.assertRaises(AggregateError):
            _execute_period(args("weekly", "2026-11-23"), {})
        self.assertFalse((self.daily / "2026-11-23.md").exists())

    def test_publish_never_overwrites_new_destination_and_cleans_temporary(self):
        path = self.root / "report.md"
        content = generated_bytes("generated\n", "export", "A")
        real_publish = os.rename if os.name == "nt" else os.link

        def create_destination(source, destination):
            path.write_bytes(b"new external file")
            real_publish(source, destination)

        operation = "rename" if os.name == "nt" else "link"
        with patch(f"mdh_db.aggregate_output.os.{operation}", side_effect=create_destination):
            with self.assertRaises(FileExistsError):
                publish(path, content)
        self.assertEqual(path.read_bytes(), b"new external file")
        self.assertFalse(list(self.root.glob(".mdh-*.tmp")))

    def test_publish_rejects_parent_replacement_and_keeps_unrelated_temporary_name(self):
        directory = self.root / "output"
        directory.mkdir()
        moved = self.root / "moved"
        path = directory / "report.md"
        content = generated_bytes("generated\n", "export", "A")
        path.write_bytes(content)

        def replace_parent():
            directory.rename(moved)
            directory.mkdir()
            temporary = next(moved.glob(".mdh-*.tmp"))
            (directory / temporary.name).write_bytes(b"unrelated")

        @contextmanager
        def temporary_file(**kwargs):
            with NamedTemporaryFile(**kwargs) as handle:
                yield handle
            replace_parent()

        with patch("mdh_db.aggregate_output.NamedTemporaryFile", side_effect=temporary_file):
            with self.assertRaisesRegex(AggregateError, "directory changed"):
                publish(path, generated_bytes("updated\n", "export", "A"))
        self.assertEqual((moved / path.name).read_bytes(), content)
        self.assertFalse(path.exists())
        self.assertEqual(next(directory.glob(".mdh-*.tmp")).read_bytes(), b"unrelated")

    def test_reverse_updates_owned_output_without_identity(self):
        self.set_concepts({"Alpha": {}})
        self.write_daily("2026-11-23", "## Alpha\noriginal\n")
        args = ("reverse", "--concept=Alpha")
        self.assertEqual(self.command(*args)[0], 0)
        path = self.aggregate / "Concept" / "未分類" / "Alpha.md"
        original = path.read_bytes()
        self.write_daily("2026-11-23", "## Alpha\nchanged\n")
        inspect = output._inspect
        fstat = os.fstat

        def without_inode(info):
            return os.stat_result((*info[:1], 0, *info[2:]))

        def inspect_without_inode(candidate):
            info, linked = inspect(candidate)
            if candidate == path or candidate.suffix == ".tmp":
                info = without_inode(info)
            return info, linked

        with patch.object(output, "_inspect", side_effect=inspect_without_inode), \
                patch.object(os, "fstat", side_effect=lambda fd: without_inode(fstat(fd))):
            code, _, issues = self.command(*args)
        self.assertEqual((code, issues), (0, []))
        self.assertNotEqual(path.read_bytes(), original)
        self.assertIn(b"changed", path.read_bytes())
        self.assertEqual(list(path.parent.iterdir()), [path])

    @unittest.skipUnless(os.name == "nt", "requires Windows drive APIs")
    def test_remote_drive_classification_does_not_block_aggregation(self):
        import ctypes
        from ctypes import wintypes

        self.set_concepts({"Alpha": {}})
        self.write_daily("2026-11-23", "## Alpha\nfixture\n")
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        get_attributes = kernel.GetFileAttributesW
        get_attributes.argtypes = (wintypes.LPCWSTR,)
        get_attributes.restype = wintypes.DWORD

        def attributes(name):
            # Network providers can reject attribute queries on the volume root.
            self.assertNotEqual(Path(name), Path(name).parent)
            return get_attributes(name)

        kernel.GetFileAttributesW = Mock(side_effect=attributes)
        remote = Mock(return_value=4)
        kernel.GetDriveTypeW = remote
        output._windows_attributes.cache_clear()
        self.addCleanup(output._windows_attributes.cache_clear)
        with patch.object(ctypes, "WinDLL", return_value=kernel):
            self.assertEqual(self.command("run")[0], 0)
        remote.assert_not_called()
        self.assertTrue((self.aggregate / "Concept" / "未分類" / "Alpha.md").is_file())
        self.assertTrue((self.aggregate / "Concept" / "index.md").is_file())

    @unittest.skipUnless(os.name == "nt", "requires Windows UNC paths")
    def test_mapped_drive_can_resolve_to_an_internal_unc_path(self):
        mapped = Path(r"Z:\Reports")
        with patch.object(Path, "resolve", return_value=Path(r"\\?\UNC\server\share\Reports")):
            resolved = _resolve(mapped)
        self.assertEqual(resolved, Path(r"\\server\share\Reports"))
        _check_spelling(resolved, allow_unc=True)
        with self.assertRaises(AggregateError):
            _check_spelling(resolved)
        with self.assertRaises(AggregateError):
            _check_spelling(Path(r"\\.\C:\Reports"), allow_unc=True)

    def test_quicknotes_and_configured_todo_are_protected_even_with_generated_metadata(self):
        self.write_daily("2026-11-23", "## Alpha\nfixture\n")
        notes = self.root / "Notes"
        notes.mkdir()
        todo = self.root / "custom-todo.md"
        original = generated_bytes("original\n", "export", "Alpha")
        targets = [notes / "note.md", todo]
        if os.name == "nt":
            alias = self.root / "Notes alias"
            self.junction(alias, notes)
            targets.append(alias / "note.md")
        for target in targets:
            target.write_bytes(original)
            code, _, issues = self.command("reverse", "--concept=Alpha", f"--output={target}",
                                           f"--quicknotes-root={notes}", f"--todo-file={todo}")
            self.assertEqual(code, 4)
            self.assertIn("Protected output path", issues[0]["message"])
            self.assertEqual(target.read_bytes(), original)

    def test_reverse_keeps_replacement_when_temporary_inode_is_unavailable(self):
        self.set_concepts({"Alpha": {}})
        self.write_daily("2026-11-23", "## Alpha\noriginal\n")
        args = ("reverse", "--concept=Alpha")
        self.assertEqual(self.command(*args)[0], 0)
        path = self.aggregate / "Concept" / "未分類" / "Alpha.md"
        original = path.read_bytes()
        self.write_daily("2026-11-23", "## Alpha\nchanged\n")
        fstat = os.fstat
        inspect = output._inspect
        temporary = None

        @contextmanager
        def replace_after_close(**kwargs):
            nonlocal temporary
            with NamedTemporaryFile(**kwargs) as handle:
                temporary = Path(handle.name)
                try:
                    yield handle
                finally:
                    handle.close()
                    temporary.rename(self.aggregate / "displaced.tmp")
                    temporary.write_bytes(b"unrelated replacement")

        def zero_inode(info):
            return os.stat_result((*info[:1], 0, *info[2:]))

        def inspect_without_inode(candidate):
            info, linked = inspect(candidate)
            return (zero_inode(info) if candidate == temporary else info), linked

        for issue_at_creation in (True, False):
            with self.subTest(issue_at_creation=issue_at_creation):
                with patch.object(output, "NamedTemporaryFile", replace_after_close), patch.object(
                        output, "_inspect", side_effect=inspect_without_inode), patch.object(
                        output.os, "fstat", side_effect=lambda fd: zero_inode(fstat(fd)) if issue_at_creation else fstat(fd)):
                    if issue_at_creation:
                        with patch.object(output.os, "fsync", side_effect=OSError("injected write interruption")):
                            with self.assertLogs(output.__name__, level="WARNING") as logs:
                                code, _, issues = self.command(*args)
                        self.assertIn("injected write interruption", issues[0]["message"])
                        self.assertIn("Temporary output retained", logs.output[0])
                    else:
                        with self.assertLogs(output.__name__, level="WARNING") as logs:
                            code, _, issues = self.command(*args)
                        self.assertIn("Temporary output retained", logs.output[0])
                        self.assertIn("Output changed", issues[0]["message"])
                self.assertEqual(code, 4)
                self.assertEqual(path.read_bytes(), original)
                self.assertEqual(temporary.read_bytes(), b"unrelated replacement")
                self.assertTrue((self.aggregate / "displaced.tmp").is_file())
                temporary.unlink()
                (self.aggregate / "displaced.tmp").unlink()

    def test_reverse_creates_output_with_unidentifiable_existing_ancestor(self):
        self.write_daily("2026-11-23", "## Alpha\nfixture\n")
        ancestor = self.root / "existing"
        ancestor.mkdir()
        path = ancestor / "missing" / "report.md"
        inspect = output._inspect

        def inspect_without_inode(candidate):
            info, linked = inspect(candidate)
            if candidate == ancestor:
                info = os.stat_result((*info[:1], 0, *info[2:]))
            return info, linked

        with patch.object(output, "_inspect", side_effect=inspect_without_inode):
            code, _, issues = self.command("reverse", "--concept=Alpha", f"--output={path}")
        self.assertEqual((code, issues), (0, []))
        self.assertIn(b"fixture", path.read_bytes())

    def test_hard_link_and_temporary_write_failure_preserve_original(self):
        path = self.root / "report.md"
        content = generated_bytes("generated\n", "export", "A")
        updated = generated_bytes("updated\n", "export", "A")
        path.write_bytes(content)
        alias = self.root / "alias.md"
        os.link(path, alias)
        with self.assertRaisesRegex(AggregateError, "single regular file"):
            publish(path, updated)
        self.assertEqual(alias.read_bytes(), content)
        alias.unlink()
        with patch("mdh_db.aggregate_output.os.fsync", side_effect=OSError("flush failed")):
            with self.assertRaisesRegex(OSError, "flush failed"):
                publish(path, updated)
        self.assertEqual(path.read_bytes(), content)
        self.assertFalse(list(self.root.glob(".mdh-*.tmp")))

    @unittest.skipUnless(os.name == "nt", "requires Windows reparse attributes")
    def test_unknown_reparse_attributes_are_rejected_even_when_lstat_looks_normal(self):
        from stat import FILE_ATTRIBUTE_REPARSE_POINT
        from mdh_db.aggregate_output import _windows_attributes

        self.write_daily("2026-11-23", "## Alpha\nbody\n")
        directory = self.root / "unknown"
        directory.mkdir()
        attributes = _windows_attributes()

        def inspect(path):
            value = attributes(path)
            return value | FILE_ATTRIBUTE_REPARSE_POINT if path == directory else value

        with patch("mdh_db.aggregate_output._windows_attributes", return_value=inspect):
            code, _, issues = self.command("reverse", "--concept=Alpha", f"--output={directory / 'file.md'}")
        self.assertEqual(code, 4)
        self.assertIn("reparse point", issues[0]["message"])
        self.assertFalse(list(directory.iterdir()))
