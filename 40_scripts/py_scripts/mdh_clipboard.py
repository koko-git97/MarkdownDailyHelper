"""Convert copied Markdown to Windows Clipboard HTML and original Unicode text."""

import ctypes
import sys
from ctypes import wintypes
from typing import NamedTuple
from urllib.parse import urlsplit
import re


CF_UNICODETEXT = 13
GMEM_MOVEABLE = 0x0002
TASK_PREFIX = re.compile(r"^\[([ xX])\](?=[ \t\n]|\\\n|$)")
HTML_PREFIX = b'<!DOCTYPE html><html><head><meta charset="utf-8"></head><body><!--StartFragment-->'
HTML_SUFFIX = b"<!--EndFragment--></body></html>"
HTML_HEADER = (
    "Version:0.9\r\nStartHTML:{:010d}\r\nEndHTML:{:010d}\r\n"
    "StartFragment:{:010d}\r\nEndFragment:{:010d}\r\n"
)


class InvalidInput(ValueError):
    pass


class ClipboardError(OSError):
    pass


class ClipboardSnapshot(NamedTuple):
    source: str
    sequence: int


def format_task_items(state):
    for index, token in enumerate(state.tokens):
        if token.type != "inline" or index < 2 or not token.children:
            continue
        if (state.tokens[index - 2].type != "list_item_open"
                or state.tokens[index - 1].type != "paragraph_open"):
            continue
        task = TASK_PREFIX.match(token.content)
        first = token.children[0]
        if not task or first.type != "text" or not first.content.startswith(task[0]):
            continue
        mark = "☐" if task[1] == " " else "☑"
        # The inline parser removes spaces used to produce a hard break.
        suffix = first.content[task.end():].lstrip(" \t")
        followed_by_content = len(token.children) > 1 and token.children[1].type not in (
            "softbreak", "hardbreak",
        )
        first.content = mark + (" " if suffix or followed_by_content else "") + suffix


def is_web_link(target):
    if "\\" in target or any(char.isspace() or ord(char) < 32 for char in target):
        return False
    try:
        url = urlsplit(target)
        return url.scheme in ("http", "https") and bool(url.hostname)
    except ValueError:
        return False


def render_markdown(source):
    from markdown_it import MarkdownIt

    if not source.strip() or "\0" in source:
        raise InvalidInput

    parser = MarkdownIt("js-default")
    parser.core.ruler.after("inline", "mdh_task_items", format_task_items)

    def render_image(tokens, index, options, env):
        token = tokens[index]
        text = token.content or "画像"
        return parser.utils.escapeHtml(f"{text} ({token.attrGet('src')})")

    def open_link(tokens, index, options, env):
        href = tokens[index].attrGet("href")
        if is_web_link(href):
            return parser.renderer.renderToken(tokens, index, options, env)
        env["mdh_plain_link"] = href
        return "<span>"

    def close_link(tokens, index, options, env):
        # Markdown inline links cannot nest.
        href = env.pop("mdh_plain_link", None)
        if href is None:
            return "</a>"
        return f" ({parser.utils.escapeHtml(href)})</span>"

    def spaced_block(tokens, index, options, env):
        token = tokens[index]
        if not token.hidden:
            margin = "0.65em 0 0.25em" if token.type == "heading_open" else "0 0 0.6em"
            token.attrSet("style", f"margin:{margin}")
        return parser.renderer.renderToken(tokens, index, options, env)

    parser.renderer.rules.update(
        image=render_image, link_open=open_link, link_close=close_link,
        heading_open=spaced_block, paragraph_open=spaced_block,
    )
    return parser.render(source)


def make_cf_html(fragment):
    data = fragment.encode("utf-8")
    start_html = len(HTML_HEADER.format(0, 0, 0, 0))
    start_fragment = start_html + len(HTML_PREFIX)
    end_fragment = start_fragment + len(data)
    end_html = end_fragment + len(HTML_SUFFIX)
    header = HTML_HEADER.format(start_html, end_html, start_fragment, end_fragment)
    return header.encode("ascii") + HTML_PREFIX + data + HTML_SUFFIX + b"\0"


def decode_unicode_text(data):
    # Find the UTF-16 terminator without reading beyond the OS-supplied allocation.
    offset = data.find(b"\0\0")
    while offset != -1:
        if offset % 2 == 0:
            return data[:offset].decode("utf-16-le")
        offset = data.find(b"\0\0", offset + 1)
    raise ClipboardError


class WindowsClipboard:
    def __init__(self):
        user = self.user = ctypes.WinDLL("user32", use_last_error=True)
        kernel = self.kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        signatures = (
            (user.OpenClipboard, [wintypes.HWND], wintypes.BOOL),
            (user.CloseClipboard, [], wintypes.BOOL),
            (user.IsClipboardFormatAvailable, [wintypes.UINT], wintypes.BOOL),
            (user.GetClipboardData, [wintypes.UINT], wintypes.HANDLE),
            (user.GetClipboardSequenceNumber, [], wintypes.DWORD),
            (user.RegisterClipboardFormatW, [wintypes.LPCWSTR], wintypes.UINT),
            (user.EmptyClipboard, [], wintypes.BOOL),
            (user.SetClipboardData, [wintypes.UINT, wintypes.HANDLE], wintypes.HANDLE),
            (user.DestroyWindow, [wintypes.HWND], wintypes.BOOL),
            (user.CreateWindowExW, [
                wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
                ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, wintypes.LPVOID,
            ], wintypes.HWND),
            (kernel.GetModuleHandleW, [wintypes.LPCWSTR], wintypes.HMODULE),
            (kernel.GlobalAlloc, [wintypes.UINT, ctypes.c_size_t], wintypes.HGLOBAL),
            (kernel.GlobalLock, [wintypes.HGLOBAL], wintypes.LPVOID),
            (kernel.GlobalUnlock, [wintypes.HGLOBAL], wintypes.BOOL),
            (kernel.GlobalSize, [wintypes.HGLOBAL], ctypes.c_size_t),
            (kernel.GlobalFree, [wintypes.HGLOBAL], wintypes.HGLOBAL),
        )
        for function, arguments, result in signatures:
            function.argtypes = arguments
            function.restype = result

    def read(self):
        if not self.user.OpenClipboard(None):
            raise ClipboardError
        try:
            if not self.user.IsClipboardFormatAvailable(CF_UNICODETEXT):
                raise InvalidInput
            handle = self.user.GetClipboardData(CF_UNICODETEXT)
            size = self.kernel.GlobalSize(handle) if handle else 0
            if size < 2:
                raise ClipboardError
            pointer = self.kernel.GlobalLock(handle)
            if not pointer:
                raise ClipboardError
            try:
                source = decode_unicode_text(ctypes.string_at(pointer, size))
            finally:
                self.kernel.GlobalUnlock(handle)
            # Delayed rendering can change the sequence during GetClipboardData.
            sequence = self.user.GetClipboardSequenceNumber()
            if not sequence:
                raise ClipboardError
            return ClipboardSnapshot(source, sequence)
        finally:
            self.user.CloseClipboard()

    def allocate(self, data):
        handle = self.kernel.GlobalAlloc(GMEM_MOVEABLE, len(data))
        if not handle:
            raise ClipboardError
        try:
            pointer = self.kernel.GlobalLock(handle)
            if not pointer:
                raise ClipboardError
            try:
                ctypes.memmove(pointer, data, len(data))
            finally:
                self.kernel.GlobalUnlock(handle)
        except BaseException:
            self.kernel.GlobalFree(handle)
            raise
        return handle

    def write(self, snapshot, html, text):
        html_format = self.user.RegisterClipboardFormatW("HTML Format")
        if not html_format:
            raise ClipboardError

        owner = text_handle = html_handle = None
        try:
            text_handle = self.allocate(text)
            html_handle = self.allocate(html)
            owner = self.user.CreateWindowExW(
                0, "STATIC", None, 0, 0, 0, 0, 0,
                None, None, self.kernel.GetModuleHandleW(None), None,
            )
            if not owner or not self.user.OpenClipboard(owner):
                raise ClipboardError
            try:
                if self.user.GetClipboardSequenceNumber() != snapshot.sequence:
                    raise ClipboardError
                if not self.user.EmptyClipboard():
                    raise ClipboardError
                if not self.user.SetClipboardData(CF_UNICODETEXT, text_handle):
                    raise ClipboardError
                text_handle = None  # Windows owns the accepted allocation.
                if not self.user.SetClipboardData(html_format, html_handle):
                    return 1
                html_handle = None
                return 0
            finally:
                self.user.CloseClipboard()
        finally:
            if owner:
                self.user.DestroyWindow(owner)
            if text_handle is not None:
                self.kernel.GlobalFree(text_handle)
            if html_handle is not None:
                self.kernel.GlobalFree(html_handle)


def convert_clipboard(clipboard):
    snapshot = clipboard.read()
    html = make_cf_html(render_markdown(snapshot.source))
    text = snapshot.source.encode("utf-16-le") + b"\0\0"
    return clipboard.write(snapshot, html, text)


def main():
    if len(sys.argv) != 1:
        return 2
    if sys.platform != "win32" or sys.version_info < (3, 10):
        return 3
    try:
        import markdown_it  # Verify the dependency before accessing the Clipboard.
    except ImportError:
        return 3
    try:
        return convert_clipboard(WindowsClipboard())
    except (InvalidInput, UnicodeError):
        return 2
    except Exception:
        # Do not expose user text, HTML, or URI data in diagnostic output.
        return 4


if __name__ == "__main__":
    # Keep the internal status range separate from Python startup errors.
    sys.exit(10 + main())
