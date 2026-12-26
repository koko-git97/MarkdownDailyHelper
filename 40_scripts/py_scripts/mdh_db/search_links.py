"""Extract resources from contiguous indexed Markdown; never fetch or launch them."""
from dataclasses import dataclass
from bisect import bisect_right
import os
import stat
from hashlib import sha256
from pathlib import Path
import re
from urllib.parse import unquote, urlsplit

from markdown_it import MarkdownIt
from markdown_it.rules_inline import link, image, autolink, escape, html_inline, entity
from markdown_it.rules_inline.text import text as text_rule
from markdown_it.rules_inline.emphasis import tokenize as emphasis_rule
from markdown_it.rules_inline.backticks import backtick

from .aggregate_markdown import _inline_offsets, _table_with_source_positions, _plain_text


@dataclass(frozen=True)
class Resource:
    resource_kind: str
    target: str
    label: str
    start: int
    stop: int
    line: int
    column: int
    section_start: int | None = None
    section_title: str | None = None


def kinds(values):
    result = tuple(dict.fromkeys(str(v).lower() for v in (values or ())))
    if any(v not in ('image', 'url') for v in result):
        raise ValueError('Kind must be Image or Url')
    return result


def web_url(target):
    if re.search(r'[\x00-\x20\x7f\\]', target):
        return False
    try:
        url = urlsplit(target)
        return url.scheme.lower() in ('http', 'https') and bool(url.hostname) and url.port != 0
    except ValueError:
        return False


def extract_links(text, *, start=0, line=1, column=1, selected=('image', 'url')):
    """Keep source offsets. Skip unsupported inline HTML and ambiguous positions."""
    selected = kinds(selected)
    if '![' not in text and 'http' not in text.lower():
        return ()
    parser = MarkdownIt('commonmark', {'store_labels': True}).enable('table')
    parser.block.ruler.at('table', _table_with_source_positions, {'alt': ['paragraph', 'reference']})
    env = {}
    blocks = parser.parse(text, env)
    rows = re.split(r'\r\n|\r|\n', text)
    offsets = [0, *(m.end() for m in re.finditer(r'\r\n|\r|\n', text))]
    result = []
    section = (None, None)
    for index, block in enumerate(blocks):
        if block.type == 'heading_open' and block.level == 0 and int(block.tag[1:]) <= 2:
            section = (None, None)
        if block.type == 'heading_open' and block.level == 0 and int(block.tag[1:]) >= 3:
            section = (start + offsets[block.map[0]], blocks[index + 1].content)
        if block.type != 'inline':
            continue
        # Inline HTML may delimit raw <code>/<a> contexts. Do not guess their scope.
        if any(t.type == 'html_inline' for t in block.children or []):
            continue
        spans = []
        inline_parser = MarkdownIt('commonmark', {'store_labels': True})
        # Retain source provenance instead of merging decoded text and searching it again.
        inline_parser.core.ruler.disable('text_join')
        inline_parser.inline.ruler2.disable('fragments_join')
        def observe(rule, name):
            def wrapped(state, silent):
                first = state.pos
                if not silent and state.src is block.content and state.pending:
                    pending = state.pushPending()
                    if state.src[first-len(pending.content):first] == pending.content:
                        pending.meta['source_positions'] = [(i, i+1) for i in range(first-len(pending.content), first)]
                count = len(state.tokens)
                matched = rule(state, silent)
                if matched and not silent and state.src is block.content:
                    stop = state.pos
                    if state.pending:
                        pending = state.pushPending()
                        if state.src[first:stop] == pending.content:
                            pending.meta['source_positions'] = [(i, i+1) for i in range(first, stop)]
                    cursor = first
                    for token in state.tokens[count:]:
                        if token.type == 'text_special' and token.markup == state.src[first:stop]:
                            token.meta['source_positions'] = [(first, stop)] * len(token.content)
                        elif token.type == 'text' and 'source_positions' not in token.meta and state.src.startswith(token.content, cursor):
                            token.meta['source_positions'] = [(i, i+1) for i in range(cursor, cursor+len(token.content))]
                            cursor += len(token.content)
                    if name in ('image', 'link_open'):
                        token = next((t for t in state.tokens[count:] if t.type == name), None)
                        if token and not token.meta.get('label'):
                            target = token.attrGet('src' if name == 'image' else 'href')
                            kind = 'image' if name == 'image' else 'url'
                            if kind == 'image' or web_url(target):
                                label = tuple(token.children or []) if kind == 'image' else tuple(state.tokens[count:])
                                spans.append((first, stop, kind, target, label))
                return matched
            return wrapped
        for name, rule, token_name in (('link', link, 'link_open'), ('image', image, 'image'),
                                      ('backticks', backtick, ''), ('autolink', autolink, 'link_open'),
                                      ('escape', escape, ''), ('html_inline', html_inline, ''),
                                      ('text', text_rule, ''), ('entity', entity, ''), ('emphasis', emphasis_rule, '')):
            inline_parser.inline.ruler.at(name, observe(rule, token_name))
        children = inline_parser.parseInline(block.content, dict(env))[0].children or []
        # Adjacent visible text is decoded by the existing parser, with each
        # character mapped back to its own original occurrence (including escapes).
        depth = 0
        run, source_positions = '', []
        def bare_urls():
            for match in re.finditer(r'https?://[^\s<>\x00-\x1f]+', run, re.I):
                target = match[0].rstrip('.,;!?。、「」：；！？，')
                pairs = {')': '(', ']': '[', '}': '{', '）': '（', '】': '【', '〉': '〈', '》': '《'}
                while target and target[-1] in pairs and target.count(target[-1]) > target.count(pairs[target[-1]]):
                    target = target[:-1].rstrip('.,;!?。、「」：；！？，')
                if web_url(target):
                    first = source_positions[match.start()][0]
                    stop = source_positions[match.start()+len(target)-1][1]
                    spans.append((first, stop, 'url', target, target))
        for child in children:
            mapped = child.meta.get('source_positions')
            if child.type in ('text', 'text_special') and child.content and depth == 0 and mapped:
                if source_positions and mapped[0][0] != source_positions[-1][1]:
                    bare_urls()
                    run, source_positions = '', []
                run += child.content
                source_positions.extend(mapped)
                continue
            bare_urls()
            run, source_positions = '', []
            if child.type == 'link_open':
                depth += 1
            elif child.type == 'link_close':
                depth -= 1
        bare_urls()
        positions = block.meta.get('table_positions') if 'table_positions' in block.meta else _inline_offsets(
            block.content, rows, offsets, *block.map)
        if positions is None:
            continue
        unique = {}
        for span in spans:
            key = span[0], span[2]
            if key not in unique or span[1] > unique[key][1]:
                unique[key] = span
        for first, stop, kind, target, label in sorted(unique.values()):
            if kind not in selected or stop > len(positions)-1 or stop <= first:
                continue
            a, b = positions[first], positions[stop-1]+1
            # Positions in escaped table cells may skip a backslash, which is still inside this span.
            row = bisect_right(offsets, a)-1
            col = a - offsets[row] + 1 + (column-1 if row == 0 else 0)
            display = _plain_text(label).strip() if not isinstance(label, str) else label
            result.append(Resource(kind, target, display, start+a, start+b, line+row, col, *section))
    return tuple(sorted(set(result), key=lambda item: (item.start, item.stop, item.resource_kind)))


def resolve_link(root, source, expected_hash, offset, stop, resource_kind, target):
    """Revalidate current source and resource; return an allowed launch target only."""
    from .quicknotes_search import _inspect, _snapshot
    root = Path(root)
    relative = Path(source)
    if relative.is_absolute() or not relative.parts or any(p in ('.', '..') or ':' in p for p in relative.parts):
        raise ValueError('Source must be inside the configured root')
    if any(re.search(r'[. ]$|[:<>"*?\x00-\x1f]|^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)', part, re.I) for part in relative.parts):
        raise ValueError('Invalid source path')
    if relative.suffix.lower() != '.md':
        raise ValueError('Source must be Markdown')
    chain = [(root, root.stat())]
    path = root
    for part in relative.parts[:-1]:
        path = path / part
        info, linked = _inspect(path)
        if linked or not path.is_dir():
            raise ValueError('Source path contains a link')
        chain.append((path, info))
    path = root / relative
    info, linked = _inspect(path)
    if linked:
        raise ValueError('Source path contains a link')
    raw = _snapshot(path, info, tuple(chain))
    if sha256(raw).hexdigest() != expected_hash:
        raise ValueError('Source changed; search again')
    from .parser import _read_source
    text = _read_source(raw).text
    resource = next((item for item in extract_links(text)
                     if (item.start, item.stop, item.resource_kind, item.target) ==
                     (offset, stop, resource_kind.lower(), target)), None)
    if resource is None:
        raise ValueError('Link cannot be verified; search again')
    if web_url(target):
        return target
    if resource.resource_kind != 'image':
        raise ValueError('Only HTTP(S) URLs and local images can be opened')
    url = urlsplit(target)
    if url.scheme or url.netloc or url.query or re.search(r'[\x00-\x1f\x7f]', unquote(url.path)):
        raise ValueError('Unsupported image path')
    local = unquote(url.path)
    if Path(local).is_absolute() or local.startswith(('\\', '/')) or ':' in local:
        raise ValueError('Image must be a relative local path')
    candidate = Path(os.path.abspath(path.parent / local))
    try:
        parts = candidate.relative_to(root.absolute()).parts
    except ValueError:
        raise ValueError('Image is outside the configured root') from None
    if candidate.suffix.lower() not in ('.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp', '.tif', '.tiff'):
        raise ValueError('Unsupported image extension')
    current = root
    for part in parts:
        current /= part
        _, linked = _inspect(current)
        if linked:
            raise ValueError('Image path contains a link')
    if any(re.search(r'[. ]$|[:<>"*?\x00-\x1f]', part) for part in parts):
        raise ValueError('Invalid image path')
    if not stat.S_ISREG(candidate.stat().st_mode):
        raise ValueError('Image is not a regular file')
    return str(candidate)
