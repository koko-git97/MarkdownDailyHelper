"""Render deterministic Monthly and Weekly Markdown reports."""

from datetime import timedelta
from pathlib import Path
import unicodedata

from .aggregate_markdown import _escape_label, render_topics
from .period import PeriodReport


def _label(text: str) -> str:
    text = "".join(" " if unicodedata.category(ch) in ("Cc", "Cf") else ch for ch in text)
    return _escape_label(" ".join(text.split()))


def render_period(report: PeriodReport, directory: Path, warnings: list[str] | None = None) -> str:
    period = report.period
    end = period.end_exclusive - timedelta(days=1)
    if period.kind == "monthly":
        heading = f"{period.start.year}年{period.start.month}月 月次レポート"
    else:
        heading = f"{period.start}〜{end} 週次レポート"
    warnings = [] if warnings is None else warnings
    markdown = render_topics(heading, list(report.entries), directory, warnings)
    blocks = [
        f"- 対象期間：{period.start}〜{end}\n- 記録日数：{len(report.days)}日"
        f"\n- 完了TODO数：{report.completion_count}件",
        "## Type別集計",
    ]
    if report.types:
        rows = ["| Type | 件数 |", "| --- | ---: |"]
        rows.extend(f"| {_label(label)} | {count} |" for label, count in report.types)
        blocks.append("\n".join(rows))
    else:
        blocks.append("該当Topicなし")
    blocks.extend(("## Concept別集計", "1件のTopicが複数のConceptに含まれる場合があります。"))
    if report.concepts:
        rows = ["| Category | Concept | 件数 |", "| --- | --- | ---: |"]
        rows.extend(f"| {_label(concept.category)} | {_label(concept.name)} | {count} |"
                    for concept, count in report.concepts)
        blocks.append("\n".join(rows))
    else:
        blocks.append("該当Conceptなし" if report.has_concepts else "登録Conceptなし")
    # Place existing period/statistics after the shared record summary, before TOC.
    boundary = markdown.index('\n\n<a id="')
    return markdown[:boundary] + "\n\n" + "\n\n".join(blocks) + markdown[boundary:]
