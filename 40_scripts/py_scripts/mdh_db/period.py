"""Resolve periods and summarize the Daily Markdown they contain."""

from collections import Counter
from dataclasses import dataclass
from datetime import date, timedelta
from pathlib import Path
import os
import re
import stat

from .aggregate import (
    UNCATEGORIZED, AggregateError, Concept, Entry, concept_terms, is_link, normalize,
    split_type, validate_daily_path,
)
from .parser import AUTOMATION, Daily, Span, Topic, parse_daily


@dataclass(frozen=True)
class Period:
    kind: str
    key: str
    start: date
    end_exclusive: date


@dataclass(frozen=True)
class ActivityDay:
    day: date
    path: Path
    activities: tuple[tuple[str, str], ...]
    references: dict


@dataclass(frozen=True)
class PeriodReport:
    period: Period
    days: tuple[ActivityDay, ...]
    topic_count: int
    completion_count: int
    types: tuple[tuple[str, int], ...]
    concepts: tuple[tuple[Concept, int], ...]
    has_concepts: bool
    warnings: tuple[str, ...]
    entries: tuple[Entry, ...]


def _date(text: str) -> date:
    if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", text):
        raise ValueError("Expected an ASCII YYYY-MM-DD date")
    return date.fromisoformat(text)


def resolve_period(kind: str, period: str | None, previous: bool, today: date) -> Period:
    if period is not None and previous:
        raise ValueError("Period and Previous are mutually exclusive")
    try:
        if kind == "monthly":
            if period is not None:
                if not re.fullmatch(r"[0-9]{4}-[0-9]{2}", period):
                    raise ValueError("Expected an ASCII YYYY-MM period")
                today = _date(period + "-01")
            start = today.replace(day=1)
            if previous:
                start = (start - timedelta(days=1)).replace(day=1)
            end = (start.replace(day=28) + timedelta(days=4)).replace(day=1)
            return Period(kind, start.isoformat()[:7], start, end)
        if kind == "weekly":
            day = today if period is None else _date(period)
            start = day - timedelta(days=day.weekday() + (7 if previous else 0))
            return Period(kind, start.isoformat(), start, start + timedelta(days=7))
        raise ValueError(f"Unknown period kind: {kind}")
    except OverflowError as error:
        raise ValueError("Period is outside the supported calendar range") from error


def _partitions(root: Path, period: Period):
    last = period.end_exclusive - timedelta(days=1)
    months = dict.fromkeys((period.start.isoformat()[:7], last.isoformat()[:7]))
    # Open the root to distinguish a missing partition from an unreadable root.
    with os.scandir(root):
        pass
    readme = root / "README.md"
    try:
        info = readme.lstat()
    except FileNotFoundError:
        pass
    else:
        if is_link(info) or not stat.S_ISREG(info.st_mode):
            raise AggregateError("Daily README is not a regular file")

    for month in months:
        year = root / month[:4]
        partition = year / month
        try:
            for directory in (year, partition):
                info = directory.lstat()
                if is_link(info) or not stat.S_ISDIR(info.st_mode):
                    raise AggregateError(f"Invalid Daily partition: {directory}")
        except FileNotFoundError:
            # A missing partition is normal. Other access errors propagate.
            continue
        yield partition


def _scan_error(error):
    raise error


def _candidates(partition: Path):
    for directory, dirs, files in os.walk(partition, onerror=_scan_error, followlinks=False):
        base = Path(directory)
        dirs.sort()
        for name in dirs:
            path = base / name
            if path.suffix.lower() == ".md" or is_link(path.lstat()):
                raise AggregateError(f"Invalid directory in Daily partition: {path}")
        for name in sorted(files):
            if Path(name).suffix.lower() == ".md":
                yield base / name


def _activity(daily: Daily):
    headings = [heading for heading in daily.headings if heading.level <= 2]
    topic_positions = {topic.heading.span.start for topic in daily.topics}
    completion_positions = {completion.span.start for completion in daily.completions}
    appointments = daily.appointments
    schedule = "📅 今日の予定"
    parent = None
    for index, heading in enumerate(headings):
        if heading.level == 1:
            parent = heading.title
            continue
        if heading == daily.worklog or parent in (AUTOMATION, schedule):
            continue
        end = headings[index + 1].span.start if index + 1 < len(headings) else len(daily.source.text)
        if heading.title == schedule and appointments and heading.span.end <= appointments.start < appointments.end <= end:
            continue
        if (heading.title == "done" and heading.span.start not in topic_positions
                and daily.worklog_span.start <= heading.span.start < daily.worklog_span.end
                and any(heading.span.end <= offset < end for offset in completion_positions)):
            continue
        yield heading, end, split_type(heading.title)


def collect_period(root: Path, period: Period, concepts: list[Concept]) -> PeriodReport:
    paths = set()
    records = []
    for partition in _partitions(root, period):
        for path in _candidates(partition):
            relative = path.relative_to(root)
            try:
                day = validate_daily_path(path, relative, paths)
                if period.start <= day < period.end_exclusive:
                    records.append((day, path, parse_daily(path.read_bytes())))
            except (OSError, ValueError) as error:
                raise AggregateError(f"{relative.as_posix()}: {error}") from error

    types = Counter()
    labels = {}
    counts = Counter()
    terms = [(concept, concept_terms(concept)) for concept in concepts]
    days = []
    entries = []
    warnings = []
    completion_count = 0
    for day, path, daily in sorted(records, key=lambda record: record[0], reverse=True):
        activities = []
        for heading, end, (label, title) in _activity(daily):
            # Retain the exact selection/boundary from the existing activity pass.
            span = Span(heading.span.start, end, heading.span.line, heading.span.column)
            topic = Topic(heading, span, ())
            entries.append(Entry(path, day, daily.source, topic, label, title))
            label = label or UNCATEGORIZED
            key = normalize(label)
            labels.setdefault(key, UNCATEGORIZED if key == normalize(UNCATEGORIZED) else label)
            types[key] += 1
            normalized_title = normalize(title)
            for concept, keywords in terms:
                if any(term in normalized_title for term in keywords):
                    counts[concept] += 1
            activities.append((labels[key], title))
        days.append(ActivityDay(day, path, tuple(activities), daily.references))
        completion_count += len(daily.completions)
        for completion in daily.completions:
            if completion.date != day:
                warnings.append(
                    f"{path}:{completion.span.line}: Completion date {completion.date} differs from Daily date {day}"
                )

    ordered_types = tuple((labels[key], types[key]) for key in sorted(types, key=lambda key: (-types[key], key)))
    ordered_concepts = tuple(
        (concept, counts[concept]) for concept in sorted(
            counts, key=lambda concept: (-counts[concept], normalize(concept.category), normalize(concept.name))
        )
    )
    return PeriodReport(period, tuple(days), sum(types.values()), completion_count,
                        ordered_types, ordered_concepts, bool(concepts), tuple(warnings), tuple(entries))
