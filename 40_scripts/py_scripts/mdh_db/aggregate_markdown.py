"""Rebase recognized Markdown destinations without reserializing Topic bodies."""

from collections import defaultdict
from html.parser import HTMLParser
import os
from pathlib import Path
import re
from urllib.parse import quote, unquote, urlsplit

from markdown_it import MarkdownIt
from markdown_it.rules_block import fence, table
from markdown_it.rules_inline import image, link

from .aggregate import UNCATEGORIZED, AggregateError, Entry, normalize, relative_url


def _destination_spans(content: str, env: dict):
    spans = []
    references = False
    parser = MarkdownIt("commonmark", {"store_labels": True})

    def observe(rule, rule_name):
        def wrapped(state, silent):
            nonlocal references
            start, token_start = state.pos, len(state.tokens)
            result = rule(state, silent)
            if not result or silent or state.src is not content:
                return result
            end = state.pos
            parsed = next((token for token in state.tokens[token_start:]
                           if token.type == rule_name), None)
            if parsed is None:
                return result
            if parsed.meta.get("label"):
                references = True
                return result
            label_start = start + (rule_name == "image")
            label_end = parser.helpers.parseLinkLabel(state, label_start, rule_name == "link_open")
            if label_end < 0 or state.src[label_end + 1:label_end + 2] != "(" or state.src[end - 1] != ")":
                return result
            first = label_end + 2
            while first < end and content[first] in " \t\n":
                first += 1
            parsed_target = parser.helpers.parseLinkDestination(content, first, end - 1)
            if parsed_target.ok and parsed_target.pos > first:
                spans.append((first, parsed_target.pos, parsed_target.str))
            return result
        return wrapped

    parser.inline.ruler.at("link", observe(link, "link_open"))
    parser.inline.ruler.at("image", observe(image, "image"))
    children = parser.parseInline(content, env)[0].children or []
    html = any(token.type == "html_inline" and re.search(r"\b(?:href|src)\s*=", token.content, re.I)
               for token in children)
    return spans, references or html


def _line_offsets(text: str) -> list[int]:
    return [0, *(match.end() for match in re.finditer(r"\n", text))]


def _inline_offsets(content: str, rows: list[str], offsets: list[int], first: int, stop: int) -> list[int] | None:
    positions = []
    cursor = first
    for line in content.split("\n"):
        while cursor < stop and line not in rows[cursor]:
            cursor += 1
        if cursor >= stop:
            return None
        # Match the inline text at a unique position in this source line.
        start = rows[cursor].find(line)
        if line and rows[cursor].find(line, start + 1) >= 0:
            return None
        absolute = offsets[cursor] + start
        positions.extend(range(absolute, absolute + len(line)))
        positions.append(offsets[cursor] + len(rows[cursor]))
        cursor += 1
    return positions


def _table_cells(state, row):
    start = state.bMarks[row] + state.tShift[row]
    raw = state.src[start:state.eMarks[row]]
    start += len(raw) - len(raw.lstrip())
    raw = raw.strip()
    separators = [-1, *(match.start() for match in re.finditer(r"(?<!\\)\|", raw)), len(raw)]
    for left, right in zip(separators, separators[1:]):
        if right == left + 1 and (left == -1 or right == len(raw)):
            continue  # The table rule removes empty outer cells.
        cell = raw[left + 1:right]
        first = start + left + 1 + len(cell) - len(cell.lstrip())
        cell = cell.strip()
        # The table rule removes the backslash from escaped pipes before inline parsing.
        chars = list(re.finditer(r"\\\||.", cell))
        yield ("".join(match[0][-1] for match in chars),
               [*(first + match.start() for match in chars), first + len(cell)])


def _table_with_source_positions(state, start, stop, silent):
    first_token = len(state.tokens)
    matched = table(state, start, stop, silent)
    if not matched or silent:
        return matched
    row = None
    for token in state.tokens[first_token:]:
        if token.type != "inline":
            continue
        if token.map[0] != row:
            row = token.map[0]
            cells = iter(_table_cells(state, row))
        content, positions = next(cells, ("", None))
        token.meta["table_positions"] = positions if content == token.content else None
    return matched


def _rebase(destination: str, source: Path, directory: Path, warn) -> str | None:
    if not destination or destination.startswith(("/", "\\")):
        return None
    try:
        # urlsplit silently strips some controls and leading spaces. Keep them as URI data.
        encoded = re.sub(r"[\x00-\x20\x7f]", lambda match: quote(match[0], safe=""), destination)
        url = urlsplit(encoded)
        if url.scheme or url.netloc:
            return None
        target = Path(os.path.abspath(source.parent / unquote(url.path))) if url.path else source
        if not target.exists():
            warn(f"Link target is missing: {destination}")
        result = relative_url(target, directory)
    except (OSError, ValueError) as error:
        warn(f"Link kept unchanged: {destination} ({error})")
        return None
    suffix = ""
    if "?" in encoded.split("#", 1)[0]:
        suffix += "?" + url.query
    if "#" in encoded:
        suffix += "#" + url.fragment
    # Markdown-it decoded the original escapes. Restore them without altering URI escapes.
    return result + re.sub(r"[\\()<>&]", lambda match: "\\" + match[0], suffix)


def topic_body(entry: Entry, directory: Path, warnings: list[str], env: dict) -> str:
    def warn(message):
        warnings.append(f"{entry.path}:{entry.topic.heading.span.line}: {message}")

    body = entry.source.text[entry.topic.heading.span.end:entry.topic.span.end]
    body = body.replace("\r\n", "\n").replace("\r", "\n")
    rows = body.split("\n")
    offsets = _line_offsets(body)
    edits = []
    parser = MarkdownIt("commonmark").enable("table")
    parser.block.ruler.at("table", _table_with_source_positions, {"alt": ["paragraph", "reference"]})
    for token in parser.parse(body, dict(env)):
        if token.type == "html_block" and re.search(r"\b(?:href|src)\s*=", token.content, re.I):
            warn("HTML link kept unchanged")
        if token.type != "inline":
            continue
        spans, unsupported = _destination_spans(token.content, env)
        if unsupported:
            warn("Reference or HTML link kept unchanged")
        if not spans:
            continue
        in_table = "table_positions" in token.meta
        positions = (token.meta["table_positions"] if in_table
                     else _inline_offsets(token.content, rows, offsets, *token.map))
        for start, stop, destination in spans:
            if positions is None or (not in_table and positions[stop - 1] - positions[start] != stop - start - 1):
                warn(f"Could not locate source link exactly: {destination}")
                continue
            replacement = _rebase(destination, entry.path, directory, warn)
            if replacement is not None:
                original = token.content[start:stop]
                if original.startswith("<"):
                    replacement = "<" + replacement + ">"
                if in_table:
                    replacement = replacement.replace("|", r"\|")
                end = positions[stop] if in_table else positions[stop - 1] + 1
                edits.append((positions[start], end, replacement))
    for start, stop, replacement in sorted(edits, reverse=True):
        body = body[:start] + replacement + body[stop:]
    return body.strip("\n")



def _plain_text(tokens):
    return "".join(
        _plain_text(token.children) if token.children else
        token.content if token.type in ("text", "text_special", "code_inline") else
        " " if token.type in ("softbreak", "hardbreak") else ""
        for token in tokens
    )


def _escape_label(text):
    return re.sub(r"([!-/:-@\[-`{-~])", r"\\\1", text)


class _AnchorAttributes(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = set()

    def handle_starttag(self, tag, attrs):
        self.ids.update(value.lower() for key, value in attrs if key in ("id", "name") and value)


def _occupied_ids(parser, markdown):
    html = _AnchorAttributes()
    slugs = set()
    tokens = parser.parse(markdown)
    for index, token in enumerate(tokens):
        if token.type == "heading_open":
            text = _plain_text(tokens[index + 1].children or []).lower().strip()
            # Keep Unicode letters, combining marks, digits, underscores and hyphens.
            slug = re.sub(r"[^\w\s\-\u0300-\u036f]", "", text)
            slug = re.sub(r"\s", "-", slug)
            slugs.add(slug)
            # Only ASCII IDs are generated here. Reserve the ASCII projection as well.
            slugs.add(slug.encode("ascii", errors="ignore").decode("ascii"))
        elif token.type == "html_block":
            html.feed(token.content)
        elif token.type == "inline":
            for child in token.children or []:
                if child.type == "html_inline":
                    html.feed(child.content)
    return html.ids | slugs


def _closing_fence(parser, body):
    def observe(state, start, end, silent):
        matched = fence(state, start, end, silent)
        if matched and not silent:
            token = state.tokens[-1]
            token.meta["implicit_close"] = token.content == state.getLines(
                start + 1, token.map[1], state.sCount[start], True)
        return matched

    parser.block.ruler.at("fence", observe, {"alt": ["paragraph", "reference", "blockquote", "list"]})
    tokens = parser.parse(body)
    if tokens and (last := tokens[-1]).type == "fence" and last.level == 0 and last.meta["implicit_close"]:
        return last.markup
    return ""


def _validate_navigation(parser, markdown, toc, anchors, headings, expected_toc):
    tokens = parser.parse(markdown)
    wanted = dict(zip([toc, *anchors], ["## 目次", *headings]))
    positions = []
    for index, token in enumerate(tokens):
        if token.type != "paragraph_open" or token.level != 0:
            continue
        children = tokens[index + 1].children or []
        if len(children) != 2 or any(child.type != "html_inline" for child in children):
            continue
        match = re.fullmatch(r'<a id="([a-z0-9-]+)" name="\1">', children[0].content)
        if match and match[1] in wanted and children[1].content == "</a>":
            heading = tokens[index + 3:index + 5]
            if (len(heading) != 2 or heading[0].type != "heading_open" or heading[0].tag != "h2"
                    or heading[0].level or heading[1].content != wanted[match[1]][3:]):
                raise AggregateError("Navigation anchor has no matching H2")
            positions.append((match[1], index))
    if [anchor for anchor, _ in positions] != list(wanted):
        raise AggregateError("Navigation anchors are missing, duplicated or out of order")

    def fragments(start, stop):
        return [href[1:] for token in tokens[start:stop] for child in token.children or []
                if child.type == "link_open" and (href := child.attrGet("href")) and href.startswith("#")]

    end = positions[1][1] if anchors else len(tokens)
    if fragments(positions[0][1], end) != expected_toc:
        raise AggregateError("Invalid table of contents links")
    for _, index in positions[1:]:
        # The backlink must be in the generated paragraph immediately after H2.
        if index + 6 >= len(tokens) or tokens[index + 6].type != "paragraph_open" or fragments(index + 6, index + 9) != [toc]:
            raise AggregateError("Invalid table of contents backlink")


def _compact_blank_lines(parser, body):
    """Reduce only empty gaps outside parsed blocks; retain uncertain source."""
    tokens = parser.parse(body)
    protected = set()
    for token in tokens:
        if token.map:
            protected.update(range(*token.map))
    rows = body.split("\n")
    kept = []
    for index, row in enumerate(rows):
        if row == "" and kept and kept[-1] == "" and index not in protected and index - 1 not in protected:
            continue
        kept.append(row)
    candidate = "\n".join(kept)
    def signature(items):
        return [(t.type, t.tag, t.nesting, t.level, t.content, t.markup, t.info,
                 t.hidden, t.attrs, signature(t.children or [])) for t in items]
    return candidate if signature(parser.parse(candidate)) == signature(tokens) else body


def render_topics(name: str, entries: list[Entry], directory: Path, warnings: list[str]) -> str:
    name = re.sub(r"(?:^|(?<=[ \t]))#+$", lambda match: "\\" + match[0], name.strip())
    parser = MarkdownIt("commonmark").enable("table")
    environments = {}
    topics = []
    groups = defaultdict(list)
    # Use the existing TOC group rule for both navigation and body order.
    for entry in sorted(entries, key=lambda entry: -entry.day.toordinal()):
        groups[normalize(entry.type or UNCATEGORIZED)].append(entry)
    ordered_groups = sorted(groups.values(), key=lambda rows: (-rows[0].day.toordinal(),
                                                              normalize(rows[0].type or UNCATEGORIZED)))
    entries = [entry for rows in ordered_groups for entry in rows]
    groups.clear()
    for index, entry in enumerate(entries, 1):
        def warn(message):
            warnings.append(f"{entry.path}:{entry.topic.heading.span.line}: {message}")

        if entry.path not in environments:
            env = {}
            parser.parse(entry.source.text, env)
            environments[entry.path] = env
        env = environments[entry.path]
        title = " ".join((entry.title or entry.topic.heading.title).splitlines())
        label_tokens = parser.parseInline(" ".join(entry.title.splitlines()), dict(env))[0].children or []
        display = " ".join(_plain_text(label_tokens).split()) or "（無題）"
        spans, unsupported = _destination_spans(title, env)
        if unsupported:
            warn("Reference or HTML link kept unchanged")
        for start, end, destination in sorted(spans, reverse=True):
            if (replacement := _rebase(destination, entry.path, directory, warn)) is not None:
                if title[start:end].startswith("<"):
                    replacement = "<" + replacement + ">"
                title = title[:start] + replacement + title[end:]
        title = re.sub(r"(?<=[ \t])#+$", lambda match: "\\" + match[0], title.rstrip())
        type_label = entry.type or UNCATEGORIZED
        heading = f"## [{_escape_label(type_label)}] {title}"
        body = _compact_blank_lines(parser, topic_body(entry, directory, warnings, env))
        if index < len(entries) and (closing := _closing_fence(parser, body)):
            body += "\n" + closing
            warn("Unclosed code fence closed in generated Markdown")
        topics.append((entry, heading, body))
        groups[normalize(type_label)].append((index, entry.day, type_label, display))

    occupied = _occupied_ids(parser, "\n\n".join(
        [f"# {name}", "## 目次", *(chunk for _, title, body in topics for chunk in (title, body))]))
    namespace = "mdh"
    version = 1
    while any(value.startswith(namespace + "-") for value in occupied):
        version += 1
        namespace = f"mdh{version}"
    toc = namespace + "-toc"
    anchors = [f"{namespace}-topic-{index}" for index in range(1, len(topics) + 1)]

    def anchor(id_):
        return f'<a id="{id_}" name="{id_}"></a>'

    period = "記録なし"
    if entries:
        oldest, newest = min(entry.day for entry in entries), max(entry.day for entry in entries)
        period = str(newest) if oldest == newest else f"{oldest} ～ {newest}"
    chunks = [f"# {name}", f"- Topic数：{len(topics)}件\n- 記録期間：{period}", anchor(toc), "## 目次"]
    expected_toc = []
    for rows in groups.values():
        lines = [f"**{_escape_label(rows[0][2])}（{len(rows)}件）**"]
        for index, day, _, display in rows:
            target = anchors[index - 1]
            lines.append(f"- [{_escape_label(display)}](#{target}) ({day})")
            expected_toc.append(target)
        chunks.append("\n".join(lines))
    if not topics:
        chunks.append("該当なし")
    previous_type = None
    for id_, (entry, heading, body) in zip(anchors, topics):
        current_type = normalize(entry.type or UNCATEGORIZED)
        if previous_type is not None and current_type != previous_type:
            chunks.append("---")
        previous_type = current_type
        chunks.extend((anchor(id_), heading,
                       f"{entry.day} ｜ [元の日報]({relative_url(entry.path, directory)}) ｜ [↑ 目次へ](#{toc})"))
        if body:
            chunks.append(body)
    markdown = "\n\n".join(chunks) + "\n"
    _validate_navigation(parser, markdown, toc, anchors, [heading for _, heading, _ in topics], expected_toc)
    return markdown
