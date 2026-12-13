"""Render deterministic Monthly and Weekly Markdown reports."""

from datetime import timedelta
from pathlib import Path
import unicodedata

from markdown_it import MarkdownIt

from .aggregate import relative_url
from .aggregate_markdown import _escape_label, _plain_text
from .period import PeriodReport


def _label(text: str) -> str:
    text = "".join(" " if unicodedata.category(ch) in ("Cc", "Cf") else ch for ch in text)
    return _escape_label(" ".join(text.split()))


def render_period(report: PeriodReport, directory: Path) -> str:
    period = report.period
    end = period.end_exclusive - timedelta(days=1)
    if period.kind == "monthly":
        heading = f"{period.start.year}年{period.start.month}月 月次レポート"
    else:
        heading = f"{period.start}〜{end} 週次レポート"
    blocks = [
        f"# {heading}",
        f"- 対象期間：{period.start}〜{end}\n- 記録日数：{len(report.days)}日"
        f"\n- Topic数：{report.topic_count}件\n- 完了TODO数：{report.completion_count}件",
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
    blocks.append("## 活動一覧")
    if not report.days:
        blocks.append("記録なし")
    parser = MarkdownIt("commonmark")
    for record in report.days:
        env = {"references": record.references}
        weekday = "月火水木金土日"[record.day.weekday()]
        blocks.extend((f"### {record.day}（{weekday}）", f"[元の日報]({relative_url(record.path, directory)})"))
        rows = []
        for kind, title in record.activities:
            tokens = parser.parseInline(" ".join(title.splitlines()), env)[0].children or []
            label = _label(_plain_text(tokens)) or "（無題）"
            rows.append(f"- {_label(kind)}｜{label}")
        blocks.append("\n".join(rows) if rows else "活動Topicなし")
    return "\n\n".join(blocks) + "\n"
