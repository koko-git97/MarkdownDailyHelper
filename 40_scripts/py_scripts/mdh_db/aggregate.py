"""Aggregate Topic snapshots directly from Daily Markdown."""

from collections import defaultdict
from copy import deepcopy
from dataclasses import dataclass
from datetime import date
import json
import os
from pathlib import Path
import re
import stat
import unicodedata
from urllib.parse import quote

from .parser import Source, Topic, parse_daily


UNCATEGORIZED = "未分類"


class AggregateError(ValueError):
    pass


@dataclass(frozen=True)
class Concept:
    name: str
    keywords: tuple[str, ...] = ()
    category: str = ""


@dataclass(frozen=True)
class Entry:
    path: Path
    day: date
    source: Source
    topic: Topic
    type: str | None
    title: str


def normalize(value: str) -> str:
    return unicodedata.normalize("NFKC", value).casefold()


def split_type(title: str) -> tuple[str | None, str]:
    prefix = re.match(r"^\[([^\[\]\r\n]*)\]", title)
    if prefix and (label := prefix[1].strip()):
        return label, title[prefix.end():].lstrip()
    return None, title


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise AggregateError(f"Duplicate JSON key {key!r}; remove the repeated property")
        result[key] = value
    return result


def _invalid_number(value):
    raise AggregateError(f"Invalid JSON number: {value}")


def decode_json(text: str):
    return json.loads(text, object_pairs_hook=_unique_object, parse_constant=_invalid_number)


@dataclass(frozen=True)
class _JsonNumber:
    literal: str


# Keep number tokens exact and distinct from JSON strings while validating a configuration.
_CONFIG_DECODER = json.JSONDecoder(
    object_pairs_hook=_unique_object, parse_constant=_invalid_number,
    parse_int=_JsonNumber, parse_float=_JsonNumber,
)
_JSON_WHITESPACE = re.compile(r"[ \t\r\n]*")


def decode_config(text: str):
    return _CONFIG_DECODER.decode(text)


def _member_offset(text: str, opening: int, name: str) -> int:
    pos = _JSON_WHITESPACE.match(text, opening + 1).end()
    while text[pos] != "}":
        key, after_key = _CONFIG_DECODER.raw_decode(text, pos)
        colon = _JSON_WHITESPACE.match(text, after_key).end()
        value = _JSON_WHITESPACE.match(text, colon + 1).end()
        if key == name:
            return value
        _, stop = _CONFIG_DECODER.raw_decode(text, value)
        separator = _JSON_WHITESPACE.match(text, stop).end()
        if text[separator] != ",":
            break
        pos = _JSON_WHITESPACE.match(text, separator + 1).end()
    raise AggregateError(f"Could not locate configuration member {name!r}")


def insert_concept(text: str, config: dict, name: str, category: str) -> str:
    """Insert only the new property into an already validated configuration."""
    opening = _JSON_WHITESPACE.match(text).end()
    for key in ("categories", category, "concepts"):
        opening = _member_offset(text, opening, key)

    member = f'{json.dumps(name, ensure_ascii=False)}: {{"keywords": []}}'
    start = opening + 1
    insert_at = _JSON_WHITESPACE.match(text, start).end()
    if text[insert_at] != "}":
        member += "," + (text[start:insert_at] or " ")
    updated = text[:insert_at] + member + text[insert_at:]
    expected = deepcopy(config)
    expected["categories"][category]["concepts"][name] = {"keywords": []}
    parsed = decode_config(updated)
    read_concepts(parsed)
    if parsed != expected:
        raise AggregateError("Registration would alter existing configuration")
    return updated


def edit_knowledge(text: str, change: dict) -> str:
    """Apply one dialog operation to a validated snapshot, replacing only categories."""
    config = decode_config(text)
    read_concepts(config)
    groups = config["categories"]
    action, kind = change.get("action"), change.get("kind")
    name, old = change.get("name"), change.get("old")
    if action not in ("add", "edit", "delete") or kind not in ("category", "concept"):
        raise AggregateError("不正な編集操作です。")
    if action != "delete" and (not isinstance(name, str) or not name.strip() or "\n" in name or "\r" in name):
        raise AggregateError("名前を1行で入力してください。")
    if kind == "category":
        source = destination = groups
        value = {"concepts": {}}
    else:
        category = change.get("category")
        origin = change.get("origin", category)
        if origin not in groups or category not in groups:
            raise AggregateError("所属Categoryを選択してください。")
        source = groups[origin]["concepts"]
        destination = groups[category]["concepts"]
        value = {"keywords": []}
    if action != "add":
        if old not in source:
            raise AggregateError("編集対象がありません。再読み込みしてください。")
        if kind == "category" and old == UNCATEGORIZED:
            raise AggregateError("未分類は変更・削除できません。")
        value = source[old]
        if action == "delete" and kind == "category" and value["concepts"]:
            raise AggregateError("空のCategoryだけ削除できます。")
        if action == "delete" or source is not destination or name != old:
            del source[old]
    if action != "delete":
        if name in destination and destination[name] is not value:
            raise AggregateError("同じ名前が既にあります。")
        if kind == "concept" and "keywords" in change:
            value["keywords"] = change["keywords"]
        destination[name] = value

    concepts = read_concepts(config)
    parts = {c.name: output_parts(c) for c in concepts}
    if conflicts(parts, {c.name: c.category for c in concepts}):
        raise AggregateError("集約ファイルの保存先が重複します。")
    start = _member_offset(text, _JSON_WHITESPACE.match(text).end(), "categories")
    original, end = _CONFIG_DECODER.raw_decode(text, start)
    if groups == original:
        return text
    newline = "\r\n" if "\r\n" in text else "\n"
    indent = re.match(r"[ \t]*", text[text.rfind("\n", 0, start) + 1:]).group()
    replacement = json.dumps(groups, ensure_ascii=False, indent=2, allow_nan=False,
                             default=lambda number: json.loads(number.literal))
    updated = text[:start] + replacement.replace("\n", newline + indent) + text[end:]
    if decode_config(updated) != config:
        raise AggregateError("対象外の設定値が変わるため保存を中止しました。")
    return updated


def read_categories(config: dict) -> list[str]:
    if not isinstance(config, dict):
        raise AggregateError("config.json must be a JSON object")
    if "concepts" in config:
        raise AggregateError("Move top-level concepts to categories.<Category>.concepts and remove the old key")
    categories = config.get("categories")
    if not isinstance(categories, dict):
        raise AggregateError('Set categories to a JSON object containing "未分類": {"concepts": {}}')
    if UNCATEGORIZED not in categories:
        raise AggregateError('Add the category "未分類": {"concepts": {}}')
    names = {}
    for category, value in categories.items():
        _check_name(category, names, "Category", "categories")
        location = f"categories[{category!r}]"
        if not isinstance(value, dict) or not isinstance(value.get("concepts"), dict):
            raise AggregateError(f"{location}: set concepts to a JSON object")
        if "categories" in value:
            raise AggregateError(f"{location}: move nested categories to the top-level categories object")
    return list(categories)


def _check_name(name: str, names: dict, kind: str, location: str) -> None:
    if not name.strip():
        raise AggregateError(f"{location}: rename the blank {kind} key")
    key = normalize(name)
    if key in names:
        raise AggregateError(f"{location}: rename {kind} {name!r}; it duplicates {names[key]} after NFKC + casefold")
    names[key] = f"{location}[{name!r}]"


def read_concepts(config: dict) -> list[Concept]:
    concepts = []
    names = {}
    for category in read_categories(config):
        location = f"categories[{category!r}].concepts"
        for name, value in config["categories"][category]["concepts"].items():
            _check_name(name, names, "Concept", location)
            path = f"{location}[{name!r}]"
            if not isinstance(value, dict):
                raise AggregateError(f"{path}: use a JSON object")
            keywords = value.get("keywords", [])
            if not isinstance(keywords, list) or not all(isinstance(item, str) for item in keywords):
                raise AggregateError(f"{path}.keywords: use an array of strings")
            concepts.append(Concept(name, tuple(keywords), category))
    return concepts


def is_link(info: os.stat_result) -> bool:
    return stat.S_ISLNK(info.st_mode) or bool(
        getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
    )


def validate_daily_path(path: Path, relative: Path, paths: set[str]) -> date:
    if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", path.stem):
        raise AggregateError("Invalid Daily filename")
    day = date.fromisoformat(path.stem)
    if relative.parts[:-1] != (path.stem[:4], path.stem[:7]):
        raise AggregateError("Invalid Daily directory hierarchy")
    key = normalize(relative.as_posix())
    if key in paths:
        raise AggregateError("Duplicate Daily path")
    paths.add(key)
    info = path.lstat()
    if is_link(info) or not stat.S_ISREG(info.st_mode):
        raise AggregateError("Daily input is not a regular file")
    return day


def collect_entries(root: Path) -> list[Entry]:
    """Validate every Markdown input before callers may publish any output."""
    if not root.is_dir():
        raise AggregateError(f"Daily root is not a directory: {root}")

    def on_error(error):
        raise error

    entries = []
    paths = set()
    for directory, dirs, files in os.walk(root, onerror=on_error, followlinks=False):
        base = Path(directory)
        for name in sorted(dirs):
            if is_link((base / name).lstat()):
                raise AggregateError(f"Linked directory in Daily root: {base / name}")
        dirs.sort()
        for name in sorted(files):
            path = base / name
            if path.suffix.lower() != ".md":
                continue
            if base == root and name == "README.md":
                info = path.lstat()
                if is_link(info) or not stat.S_ISREG(info.st_mode):
                    raise AggregateError("Daily README is not a regular file")
                continue
            relative = path.relative_to(root)
            try:
                day = validate_daily_path(path, relative, paths)
                daily = parse_daily(path.read_bytes())
            except (OSError, ValueError) as error:
                raise AggregateError(f"{relative.as_posix()}: {error}") from error
            entries.extend(Entry(path, day, daily.source, topic, *split_type(topic.heading.title))
                           for topic in daily.topics)
    return sorted(entries, key=lambda item: (-item.day.toordinal(), item.path.as_posix(), item.topic.span.start))


def concept_terms(concept: Concept) -> set[str]:
    return {normalize(term) for term in (concept.name, *concept.keywords) if term.strip()}


def title_matches_concept(title: str, terms: set[str]) -> bool:
    normalized_title = normalize(title)
    return any(term in normalized_title for term in terms)


def select_entries(entries: list[Entry], concept: Concept, type_filter: str | None = None) -> list[Entry]:
    terms = concept_terms(concept)
    return [
        entry for entry in entries
        if (type_filter is None or (entry.type is not None and normalize(entry.type) == normalize(type_filter)))
        and title_matches_concept(entry.title, terms)
    ]


_RESERVED = re.compile(r"(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9]|LPT[1-9])", re.I)


def filename_part(name: str, *, suffix: str = "") -> str:
    normalized = unicodedata.normalize("NFKC", name)
    candidate = "".join("_" if ch.isspace() or unicodedata.category(ch) == "Cc" or ch in '\\/:*?"<>|'
                        else ch for ch in normalized)
    candidate = re.sub(r"_+", "_", candidate).lstrip("_").rstrip("_. ")
    if not candidate:
        raise AggregateError(f"Invalid output name: {name!r}")
    if _RESERVED.fullmatch(candidate.split(".")[0].rstrip(" ")):
        candidate = "_" + candidate
    if len((candidate + suffix).encode("utf-16-le")) // 2 > 255:
        raise AggregateError(f"Output name exceeds 255 UTF-16 code units: {name!r}")
    return candidate + suffix


def output_parts(concept: Concept) -> tuple[str, ...]:
    return (filename_part(concept.category or UNCATEGORIZED), filename_part(concept.name, suffix=".md"))


def conflicts(outputs: dict[str, tuple[str, ...]], categories: dict[str, str]) -> set[str]:
    blocked = set()
    terminal = {("index.md",): [""]}
    directories = defaultdict(list)
    for name, parts in outputs.items():
        path = tuple(normalize(part) for part in parts)
        terminal.setdefault(path, []).append(name)
        if len(path) > 1:
            directories[path[0]].append(name)
    for names in directories.values():
        if len({categories[name] for name in names}) > 1:
            blocked.update(names)
    for parts, names in terminal.items():
        if len(names) > 1:
            blocked.update(names)
        parent = terminal.get(parts[:1]) if len(parts) > 1 else None
        if parent:
            blocked.update((*names, *parent))
    return blocked - {""}


def grouped_entries(entries: list[Entry]) -> list[list[Entry]]:
    groups = defaultdict(list)
    for entry in entries:
        groups[normalize(entry.type) if entry.type is not None else None].append(entry)
    return sorted(groups.values(), key=lambda group: (-group[0].day.toordinal(),
                                                       normalize(group[0].type or "未分類"), group[0].type or ""))


def relative_url(target: Path, directory: Path) -> str:
    if os.name == "nt" and target.drive and target.drive.lower() != directory.drive.lower():
        if directory.drive.lower().startswith("\\\\?\\volume{") and not target.drive.startswith("\\\\?\\"):
            from .aggregate_output import _canonical_volume_path

            try:
                canonical = _canonical_volume_path(target)
            except (OSError, AggregateError):
                pass
            else:
                if canonical.drive.lower() == directory.drive.lower():
                    target = canonical
        if target.drive.lower() != directory.drive.lower():
            if target.drive.startswith("\\\\?\\"):
                raise AggregateError(f"Cannot generate a file URI without a drive-letter target: {target}")
            return target.as_uri()
    path = Path(os.path.relpath(target, directory)).as_posix()
    return "".join(char if not char.isascii() and char.isprintable() else quote(char, safe="/")
                   for char in path)
