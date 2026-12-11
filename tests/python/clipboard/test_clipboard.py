import ctypes
from pathlib import Path
import re
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "40_scripts" / "py_scripts"))

from mdh_clipboard import (
    CF_UNICODETEXT, ClipboardError, ClipboardSnapshot, InvalidInput,
    WindowsClipboard, convert_clipboard, decode_unicode_text, main,
    make_cf_html, render_markdown,
)


class ConversionTests(unittest.TestCase):
    def test_structure_and_task_scope(self):
        source = """# 日本語 😀

**太字** と ~~古い~~ 説明

| 項目 | 個数 | 状態 |
| :--- | ---: | :---: |
| **例** | 12 | [資料](https://example.invalid/doc) |
| A \\| B | | `コード` |

- [x] 親
  - [ ] 子
    - [X] **孫**
- [x]
- そのまま

[ ] 段落

- \\[x] エスケープ
- `[x] インラインコード`

```text
  - [x] コード
```
"""
        html = render_markdown(source)
        self.assertIn('<h1 style="margin:', html)
        self.assertIn("<strong>太字</strong>", html)
        self.assertIn("<s>古い</s>", html)
        self.assertIn("<table>", html)
        self.assertIn("A | B", html)
        self.assertIn('<td style="text-align:right"></td>', html)
        self.assertIn("https://example.invalid/doc", html)
        self.assertRegex(html, r"(?s)☑ 親.*<ul>.*☐ 子.*<ul>.*☑ <strong>孫</strong>")
        self.assertIn("<li>☑</li>", html)
        self.assertIn("[ ] 段落", html)
        self.assertIn("[x] エスケープ", html)
        self.assertIn("<code>[x] インラインコード</code>", html)
        self.assertIn("  - [x] コード", html)
        self.assertNotIn("&#x20;", html)

    def test_task_marker_at_a_line_break(self):
        for separator, rendered in (("  \n", "<br>\n"), ("\\\n", "<br>\n"), ("\n", "\n")):
            with self.subTest(separator=repr(separator)):
                source = "- [x]" + separator + "  next"
                self.assertIn(f"<li>☑{rendered}next</li>", render_markdown(source))
        self.assertIn('<a href="https://example.invalid/">x</a>',
                      render_markdown("- [x](https://example.invalid/)"))
        self.assertIn("<li>[x]next</li>", render_markdown("- [x]next"))

    def test_non_rendered_constructs_and_link_policy(self):
        html = render_markdown(
            '<script>人工データ</script>\n\n'
            '[web](https://example.invalid/doc) [rel](./folder/doc.md) '
            '[bad](javascript:alert%281%29) [share](//host/doc) '
            '[missing][ref] [mail](mailto:test%40example.invalid)\n\n'
            '![図](https://example.invalid/img)\n\n'
            '$x+y$\n\n```mermaid\ngraph LR\n```'
        )
        self.assertEqual(re.findall(r'href="([^"]+)"', html), ["https://example.invalid/doc"])
        for value in ("&lt;script&gt;", "./folder/doc.md", "javascript:", "//host/doc",
                      "[missing][ref]", "test%40example.invalid", "https://example.invalid/img",
                      "$x+y$", "graph LR"):
            self.assertIn(value, html)
        self.assertNotRegex(html, r"<(?:script|img)\b")

    def test_byte_offsets_and_lossless_unicode(self):
        source = "日本語 😀\r\n第二行\r\n"
        fragment = render_markdown(source)
        data = make_cf_html(fragment)
        offsets = {key.decode(): int(value) for key, value in re.findall(
            rb"^(StartHTML|EndHTML|StartFragment|EndFragment):(\d+)\r$", data, re.M
        )}
        self.assertEqual(data[offsets["StartFragment"]:offsets["EndFragment"]], fragment.encode())
        self.assertTrue(data[offsets["StartHTML"]:].startswith(b"<!DOCTYPE html>"))
        self.assertEqual(offsets["EndHTML"], len(data) - 1)
        self.assertEqual(data[-1:], b"\0")
        text = source.encode("utf-16-le") + b"\0\0" + b"\xff"
        self.assertEqual(decode_unicode_text(text), source)
        with self.assertRaises(ClipboardError):
            decode_unicode_text(b"x\0")

    def test_invalid_input_never_writes(self):
        clipboard = Mock()
        for source in ("", " \r\n", "人工\0データ", "\ud800"):
            with self.subTest(source=repr(source)):
                clipboard.read.return_value = ClipboardSnapshot(source, 42)
                with self.assertRaises((InvalidInput, UnicodeError)):
                    convert_clipboard(clipboard)
        clipboard.write.assert_not_called()

    def test_original_text_and_sequence_reach_writer(self):
        clipboard = Mock()
        snapshot = ClipboardSnapshot("# 日本 😀\r\n", 42)
        clipboard.read.return_value = snapshot
        clipboard.write.return_value = 0
        self.assertEqual(convert_clipboard(clipboard), 0)
        written_snapshot, html, text = clipboard.write.call_args.args
        self.assertEqual(written_snapshot, snapshot)
        self.assertIn("<h1".encode(), html)
        self.assertEqual(decode_unicode_text(text), snapshot.source)


class ClipboardTests(unittest.TestCase):
    def setUp(self):
        self.clipboard = WindowsClipboard.__new__(WindowsClipboard)
        self.user = self.clipboard.user = Mock()
        self.kernel = self.clipboard.kernel = Mock()
        self.user.GetClipboardSequenceNumber.return_value = 42
        self.user.RegisterClipboardFormatW.return_value = 49152
        self.user.CreateWindowExW.return_value = 30
        self.snapshot = ClipboardSnapshot("synthetic", 42)

    def test_read_snapshot_after_delayed_rendering(self):
        data = "日本 😀\r\n".encode("utf-16-le") + b"\0\0"
        buffer = ctypes.create_string_buffer(data)
        self.kernel.GlobalLock.return_value = ctypes.addressof(buffer)
        self.kernel.GlobalSize.return_value = len(data)

        def render_delayed(_):
            self.user.GetClipboardSequenceNumber.return_value = 43
            return 10

        self.user.GetClipboardData.side_effect = render_delayed
        self.assertEqual(self.clipboard.read(), ClipboardSnapshot("日本 😀\r\n", 43))
        self.user.CloseClipboard.assert_called_once()

    def test_no_text_does_not_request_data(self):
        self.user.IsClipboardFormatAvailable.return_value = 0
        with self.assertRaises(InvalidInput):
            self.clipboard.read()
        self.user.GetClipboardData.assert_not_called()
        self.user.CloseClipboard.assert_called_once()

    def write(self, allocations=(10, 20)):
        with patch.object(self.clipboard, "allocate", side_effect=allocations):
            return self.clipboard.write(self.snapshot, b"html", b"text")

    def test_registration_failure_requires_no_allocation_or_lock(self):
        self.user.RegisterClipboardFormatW.return_value = 0
        with patch.object(self.clipboard, "allocate") as allocate:
            with self.assertRaises(ClipboardError):
                self.clipboard.write(self.snapshot, b"html", b"text")
        allocate.assert_not_called()
        self.user.OpenClipboard.assert_not_called()
        self.user.SetClipboardData.assert_not_called()

    def test_window_failure_frees_buffers_without_opening(self):
        self.user.CreateWindowExW.return_value = 0
        with self.assertRaises(ClipboardError):
            self.write()
        self.user.OpenClipboard.assert_not_called()
        self.user.CloseClipboard.assert_not_called()
        self.user.SetClipboardData.assert_not_called()
        self.assertEqual([call.args for call in self.kernel.GlobalFree.call_args_list], [(10,), (20,)])

    def test_empty_failure_releases_lock_and_frees_buffers(self):
        self.user.EmptyClipboard.return_value = 0
        with self.assertRaises(ClipboardError):
            self.write()
        self.user.SetClipboardData.assert_not_called()
        self.user.CloseClipboard.assert_called_once()
        self.user.DestroyWindow.assert_called_once_with(30)
        self.assertEqual([call.args for call in self.kernel.GlobalFree.call_args_list], [(10,), (20,)])

    def test_changed_sequence_never_empties(self):
        self.user.GetClipboardSequenceNumber.return_value = 43
        with self.assertRaises(ClipboardError):
            self.write()
        self.user.EmptyClipboard.assert_not_called()
        self.assertEqual([call.args for call in self.kernel.GlobalFree.call_args_list], [(10,), (20,)])
        self.user.CloseClipboard.assert_called_once()
        self.user.DestroyWindow.assert_called_once_with(30)

    def test_busy_clipboard_never_empties(self):
        self.user.OpenClipboard.return_value = 0
        with self.assertRaises(ClipboardError):
            self.write()
        self.user.EmptyClipboard.assert_not_called()
        self.user.CloseClipboard.assert_not_called()

    def test_preflight_allocation_failure_never_opens(self):
        with self.assertRaises(ClipboardError):
            self.write((10, ClipboardError))
        self.user.OpenClipboard.assert_not_called()
        self.kernel.GlobalFree.assert_called_once_with(10)

    def test_partial_failure_keeps_text_and_frees_unused_handle(self):
        self.user.SetClipboardData.side_effect = [10, 0]
        self.assertEqual(self.write(), 1)
        self.assertEqual([call.args for call in self.user.SetClipboardData.call_args_list],
                         [(CF_UNICODETEXT, 10), (49152, 20)])
        self.kernel.GlobalFree.assert_called_once_with(20)

    def test_text_write_failure_frees_both_handles(self):
        self.user.SetClipboardData.return_value = 0
        with self.assertRaises(ClipboardError):
            self.write()
        self.user.SetClipboardData.assert_called_once_with(CF_UNICODETEXT, 10)
        self.assertEqual([call.args for call in self.kernel.GlobalFree.call_args_list], [(10,), (20,)])

    def test_success_transfers_ownership_of_both_formats(self):
        self.assertEqual(self.write(), 0)
        self.kernel.GlobalFree.assert_not_called()
        self.user.CloseClipboard.assert_called_once()

    def test_cli_never_logs_content_on_failure(self):
        with patch.object(sys, "argv", ["mdh_clipboard.py"]), patch.object(sys, "platform", "win32"):
            with patch("mdh_clipboard.WindowsClipboard", side_effect=ClipboardError("synthetic body")):
                with patch("builtins.print") as log:
                    self.assertEqual(main(), 4)
                    log.assert_not_called()


if __name__ == "__main__":
    unittest.main()
