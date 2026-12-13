import json
from datetime import date
from hashlib import sha256
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

PACKAGE = Path(__file__).resolve().parents[3] / "40_scripts" / "py_scripts"
sys.path.insert(0, str(PACKAGE))

from mdh_db import aggregate_cli
from mdh_db.aggregate import read_concepts
from mdh_db.aggregate_output import generated_bytes
from mdh_db.period import collect_period, resolve_period
from mdh_db.period_markdown import render_period


class PeriodTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.daily = self.root / "Daily #"
        self.daily.mkdir()
        self.aggregate = self.root / "Aggregate"
        self.config = self.root / "config.json"
        self.settings = {"categories": {"未分類": {"concepts": {
            "Alpha": {"keywords": ["ｆｕｌｌ", " "]}, "Alias": {"keywords": ["ALPHA"]},
        }}}}
        self.config.write_text(json.dumps(self.settings), encoding="utf-8")
        self.today = date(2027, 1, 1)

    def write_daily(self, name, source):
        path = self.daily / name[:4] / name[:7] / f"{name}.md"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(source, encoding="utf-8")
        return path

    def args(self, kind, *options):
        return [kind, f"--config={self.config}", f"--daily-root={self.daily}",
                f"--aggregate-root={self.aggregate}", f"--cwd={self.root}", *options]

    def cli(self, kind, *options):
        process = subprocess.run(
            [sys.executable, "-B", "-X", "utf8", "-m", "mdh_db.aggregate_cli", *self.args(kind, *options)],
            cwd=PACKAGE, capture_output=True, check=False,
        )
        payload = json.loads(process.stdout)
        self.assertEqual((payload["contract_version"], payload["operation"], payload["exit_code"]),
                         (1, kind, process.returncode))
        return payload

    def test_calendar(self):
        self.assertEqual(resolve_period("monthly", None, False, self.today).key, "2027-01")
        self.assertEqual(resolve_period("monthly", None, True, self.today).key, "2026-12")
        self.assertEqual(resolve_period("monthly", "2028-02", False, self.today).end_exclusive, date(2028, 3, 1))
        self.assertEqual(resolve_period("weekly", "2027-01-03", False, self.today).key, "2026-12-28")
        self.assertEqual(resolve_period("weekly", None, True, self.today).key, "2026-12-21")
        for kind, value in (("monthly", "9999-12"), ("monthly", "２０２６-11"),
                            ("weekly", "2026-02-29"), ("weekly", "9999-12-31")):
            with self.subTest(kind=kind, value=value), self.assertRaises(ValueError):
                resolve_period(kind, value, False, self.today)
        with self.assertRaises(ValueError):
            resolve_period("weekly", None, True, date.min)

    def test_selection_counts_and_rendering(self):
        self.write_daily("2026-12-27", "invalid but out of the week")
        self.write_daily("2027-02-01", "invalid but outside the partitions")
        self.write_daily("2026-12-31", "# ✅ やったこと\n")
        self.write_daily("2027-01-02", """# Notes

[ref]: ./ref.md

## [review] **Alpha** | topic

## 📅 今日の予定

<!-- MDH:APPOINTMENTS:START -->
- 偽の予定
<!-- MDH:APPOINTMENTS:END -->

## [未分類] Alpha

> ## Quote

```
## Fence
```

- ## list

<div>
## HTML
</div>

# ✅ やったこと

## [Review] [Alpha][ref]

## done

ordinary

## done

- [TODO 2027-01-01] Work: completed
  - child
""")
        period = resolve_period("weekly", None, False, self.today)
        report = collect_period(self.daily, period, read_concepts(self.settings))
        self.assertEqual([row.day for row in report.days], [date(2027, 1, 2), date(2026, 12, 31)])
        self.assertEqual((report.topic_count, report.completion_count), (4, 1))
        self.assertEqual(report.types, (("review", 2), ("未分類", 2)))
        self.assertEqual([(row.name, count) for row, count in report.concepts], [("Alias", 3), ("Alpha", 3)])
        self.assertEqual(len(report.warnings), 1)
        body = render_period(report, self.aggregate / "Weekly")
        self.assertIn("# 2026-12-28〜2027-01-03 週次レポート", body)
        self.assertIn("- review｜Alpha \\| topic", body)
        self.assertIn("- review｜Alpha\n", body)
        self.assertIn("活動Topicなし", body)
        self.assertIn("/Daily%20%23/2027/2027-01/2027-01-02.md)", body)
        self.assertNotIn("ref.md", body)

    def test_legacy_worklog_and_structural_sections(self):
        self.write_daily("2026-12-30", """# Prior

## 📅 今日の予定

Manual plan

## ✅ やったこと

## Ordinary

# 📅 今日の予定

## Appointment under H1

# 🤖 自動入力

## Metadata

## done

- [TODO 2026-12-30] Work: Complete
""")
        period = resolve_period("weekly", None, False, self.today)
        report = collect_period(self.daily, period, [])
        self.assertEqual(report.days[0].activities, (("未分類", "📅 今日の予定"), ("未分類", "Ordinary")))
        self.assertEqual(report.completion_count, 1)
        self.assertIn("登録Conceptなし", render_period(report, self.aggregate / "Weekly"))

    def test_cli_saves_preserves_legacy_and_skips_same_bytes(self):
        source = self.write_daily("2026-11-23", "# ✅ やったこと\n\n## Alpha\n")
        legacy = self.aggregate / "Monthly" / "Other.md"
        legacy.parent.mkdir(parents=True)
        legacy.write_bytes(b"old concept")
        old_index = self.aggregate / "index.md"
        old_index.write_bytes(b"old index")
        old = (source.read_bytes(), self.config.read_bytes(), legacy.read_bytes(), old_index.read_bytes())
        for kind, value, key in (("monthly", "2026-11", "2026-11"), ("weekly", "2026-11-25", "2026-11-23")):
            arguments = (f"--period={value}", f"--expected-config-hash={sha256(old[1]).hexdigest()}")
            first = self.cli(kind, *arguments)
            self.assertEqual(first["exit_code"], 0, first)
            target = self.aggregate / kind.capitalize() / f"{key}.md"
            self.assertEqual(Path(first["result"]["path"]), target)
            self.assertEqual(first["result"]["recorded_days"], 1)
            self.assertTrue(first["result"]["changed"])
            previous = (target.stat().st_mtime_ns, target.read_bytes())
            second = self.cli(kind, *arguments)
            self.assertFalse(second["result"]["changed"])
            self.assertEqual((target.stat().st_mtime_ns, target.read_bytes()), previous)
        result = self.cli("run")
        self.assertEqual(result["exit_code"], 0, result)
        self.assertTrue((self.aggregate / "Concept" / "index.md").exists())
        self.assertTrue((self.aggregate / "Concept" / "未分類" / "Alpha.md").exists())
        self.assertEqual((source.read_bytes(), self.config.read_bytes(), legacy.read_bytes(), old_index.read_bytes()), old)

    def test_rejects_invalid_inputs_and_unsafe_existing_outputs(self):
        for options, diagnostic in [
            (("--period=2026-13",), "INVALID_INPUT"),
            (("--period=2026-11", "--previous"), "INVALID_ARGUMENT"),
            (("--expected-config-hash=" + "0" * 64,), "INVALID_INPUT"),
        ]:
            payload = self.cli("monthly", *options)
            self.assertEqual((payload["exit_code"], payload["result"]), (2, {"state": "failed"}))
            self.assertEqual(payload["diagnostics"][0]["code"], diagnostic)
        for name in ("Ｍｏｎｔｈｌｙ", "MONTHLY"):
            alias = self.aggregate / name
            alias.mkdir(parents=True)
            payload = self.cli("monthly", "--period=2026-11")
            self.assertEqual(payload["exit_code"], 4)
            self.assertIn("collides", payload["diagnostics"][0]["message"])
            alias.rmdir()
        target = self.aggregate / "Monthly" / "2026-11.md"
        target.parent.mkdir()
        for before in (b"manual", generated_bytes("old", "monthly", period="2026-10"),
                       generated_bytes("old", "aggregate", "2026-11")):
            target.write_bytes(before)
            self.assertEqual(self.cli("monthly", "--period=2026-11")["exit_code"], 4)
            self.assertEqual(target.read_bytes(), before)

    def test_invalid_daily_and_config_changes_preserve_existing_report(self):
        source = self.write_daily("2026-11-23", "# ✅ やったこと\n\n## Alpha\n")
        options = ("--period=2026-11",)
        payload = self.cli("monthly", *options)
        target = Path(payload["result"]["path"])
        before = target.read_bytes()
        source.write_text("invalid", encoding="utf-8")
        self.assertEqual(self.cli("monthly", *options)["exit_code"], 4)
        self.assertEqual(target.read_bytes(), before)
        source.write_text("# ✅ やったこと\n\n## Alpha updated\n", encoding="utf-8")
        config = self.config.read_bytes()
        for effect in ("change", "delete", "unreadable"):
            def interrupted(report, directory):
                if effect == "change":
                    self.config.write_bytes(config + b" ")
                elif effect == "delete":
                    self.config.unlink()
                return render_period(report, directory)
            report = {}
            args = aggregate_cli._arguments(self.args("monthly", *options))
            original_snapshot = aggregate_cli._config_snapshot

            def snapshot(path, expected):
                if effect == "unreadable" and expected is not None:
                    raise PermissionError("injected denial")
                return original_snapshot(path, expected)

            with patch("mdh_db.period_markdown.render_period", side_effect=interrupted), \
                    patch("mdh_db.aggregate_cli._config_snapshot", side_effect=snapshot):
                with self.assertRaises(aggregate_cli.ConfigChanged):
                    aggregate_cli._execute_period(args, report)
            self.assertEqual(target.read_bytes(), before)
            self.config.write_bytes(config)

        with patch("mdh_db.aggregate_output.os.fsync", side_effect=OSError("injected write failure")):
            with self.assertRaisesRegex(OSError, "injected write failure"):
                aggregate_cli._execute_period(args, {})
        self.assertEqual(target.read_bytes(), before)

    def test_candidate_read_errors_and_duplicate_paths_are_failures(self):
        source = self.write_daily("2026-12-30", "# ✅ やったこと\n")
        period = resolve_period("weekly", None, False, self.today)
        with patch("mdh_db.period.os.scandir", side_effect=PermissionError("root denied")):
            with self.assertRaisesRegex(PermissionError, "root denied"):
                collect_period(self.daily, period, [])
        with patch("mdh_db.period._candidates", return_value=iter((source, source))):
            with self.assertRaisesRegex(ValueError, "Duplicate Daily path"):
                collect_period(self.daily, period, [])
        with patch.object(Path, "read_bytes", side_effect=PermissionError("Daily denied")):
            with self.assertRaisesRegex(ValueError, "Daily denied"):
                collect_period(self.daily, period, [])

    def test_empty_missing_and_misplaced_inputs(self):
        payload = self.cli("monthly", "--today=2099-02-12")
        self.assertEqual(payload["exit_code"], 0)
        self.assertEqual(payload["result"]["topic_count"], 0)
        body = Path(payload["result"]["path"]).read_text(encoding="utf-8")
        for label in ("記録なし", "該当Topicなし", "該当Conceptなし"):
            self.assertIn(label, body)
        misplaced = self.daily / "2099" / "2099-02" / "nested" / "2099-02-12.md"
        misplaced.parent.mkdir(parents=True)
        misplaced.write_text("# ✅ やったこと\n", encoding="utf-8")
        self.assertEqual(self.cli("monthly", "--period=2099-02")["exit_code"], 4)
        self.daily = self.root / "missing"
        self.assertEqual(self.cli("monthly", "--period=2099-02")["exit_code"], 4)
