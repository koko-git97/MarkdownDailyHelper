"""Body v2 evidence over Daily Topic titles and existing searchable spans."""

from dataclasses import dataclass
import re

from .aggregate import concept_terms, normalize, split_type
from .parser import EOL


@dataclass(frozen=True)
class RelatedReason:
    concept: str
    trigger_terms: tuple[str, ...]
    title_terms: tuple[str, ...]
    body_terms: tuple[str, ...]


@dataclass(frozen=True)
class RelatedHit:
    day: str
    path: str
    kind: str
    title: str
    group_start: int
    start_line: int | None
    status: str
    snapshot_hash: str
    priority: int
    reasons: tuple[RelatedReason, ...]


@dataclass(frozen=True)
class RelatedResult:
    total_groups: int
    returned_groups: int
    omitted_groups: int
    hits: tuple[RelatedHit, ...]
    active_concepts: tuple[str, ...]


def _pattern(term):
    literal = re.escape(term)
    if term.isascii() and term[0].isalnum() and term[-1].isalnum():
        return re.compile(r"(?<![a-z0-9_])" + literal + r"(?![a-z0-9_])")
    return re.compile(literal)


def _separated(matches):
    return any(left[0].end() <= right[-1].start() or right[0].end() <= left[-1].start()
               for index, left in enumerate(matches) for right in matches[index + 1:])


def _after_heading(body, title):
    # The index identifies an actual root H2 here. Confirm how much of its
    # opening span belongs to the heading, including Setext continuation lines.
    lines = EOL.split(body, maxsplit=1)
    if re.match(r"^ {0,3}##(?:[ \t]|$)", lines[0]):
        return lines[1] if len(lines) == 2 else ""
    title_lines = title.count("\n") + 1
    lines = EOL.split(body, maxsplit=title_lines + 1)
    if (len(lines) <= title_lines or
            "\n".join(lines[:title_lines]).strip() != title or
            not re.fullmatch(r" {0,3}-+[ \t]*", lines[title_lines])):
        return None
    return lines[title_lines + 1] if len(lines) > title_lines + 1 else ""


def find_related(db, query, words, concepts, candidates):
    tokens = {normalize(query), *(normalize(word) for word in words)}
    active = []
    for concept in sorted(concepts, key=lambda item: normalize(item.name)):
        vocabulary = concept_terms(concept)
        triggers = sorted(tokens & vocabulary)
        if not triggers:
            continue
        display = {}
        for term in (concept.name, *concept.keywords):
            display.setdefault(normalize(term), term)
        patterns = {term: _pattern(term) for term in sorted(vocabulary)}
        active.append((concept.name, tuple(display[term] for term in triggers), display, patterns))

    hits = []
    for candidate in candidates if active else ():
        title = normalize(split_type(candidate.title)[1])
        strong = []
        weak = []
        for name, triggers, display, patterns in active:
            matches = {term: positions for term, pattern in patterns.items()
                       if (positions := list(pattern.finditer(title)))}
            if not matches:
                continue
            title_terms = tuple(display[term] for term in matches)
            if normalize(name) in matches or _separated(list(matches.values())):
                strong.append(RelatedReason(name, triggers, title_terms, ()))
            else:
                distinct = {term: pattern for term, pattern in patterns.items()
                            if all(term not in found and found not in term for found in matches)}
                if distinct:
                    weak.append((name, triggers, title_terms, display, distinct))

        priority = 2
        if strong:
            reasons = strong
        elif weak:
            priority = 1
            spans = db.execute("""
                SELECT s.start, s.body FROM daily d JOIN searchable s USING (daily_id)
                WHERE d.source_path = ? AND s.kind = 'topic' AND s.group_start = ?
                ORDER BY s.start
            """, (candidate.path, candidate.group_start))
            first = spans.fetchone()
            if first is None or first[0] != candidate.group_start:
                continue
            body = _after_heading(first[1], candidate.title)
            if body is None:
                continue
            bodies = [normalize(body), *(normalize(span) for _, span in spans)]
            reasons = []
            for name, triggers, title_terms, display, patterns in weak:
                evidence = tuple(display[term] for term, pattern in patterns.items()
                                 if any(pattern.search(body) for body in bodies))
                if evidence:
                    reasons.append(RelatedReason(name, triggers, title_terms, evidence))
        else:
            continue
        if reasons:
            hits.append(RelatedHit(candidate.day, candidate.path, candidate.kind, candidate.title,
                                   candidate.group_start, candidate.start_line, candidate.status,
                                   candidate.snapshot_hash, priority, tuple(reasons)))

    hits.sort(key=lambda hit: (hit.group_start, hit.path))
    hits.sort(key=lambda hit: (hit.priority, hit.day), reverse=True)
    return RelatedResult(len(hits), len(hits), 0, tuple(hits), tuple(item[0] for item in active))
