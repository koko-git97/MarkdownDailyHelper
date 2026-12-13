from contextlib import closing
from datetime import date, timedelta
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parents[2] / "40_scripts" / "py_scripts"
FIXTURES = HERE / "fixtures"
sys.path[:0] = [str(SCRIPTS)]

import mdh_db.search as search_module
from mdh_db.aggregate import Concept
from mdh_db.parser import parse_daily
from mdh_db.search import Match, SearchHit, build_search_spans, insert_search_spans, search
from mdh_db.storage import (
    DatabaseIntegrityError, SchemaVersionError, create_database, open_database, transaction,
)

DAY = date(2026, 11, 22)
NOW = "2026-11-22T01:00:00+00:00"
HASH = "a" * 64
RAW = (FIXTURES / "search_groups.md").read_bytes()


class SearchTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "検索.sqlite"
        create_database(self.path, root_identity="artificial")

    def seed(self, day, raw=RAW, state="CURRENT"):
        filename = day.strftime("%Y/%Y-%m/%Y-%m-%d.md")
        with open_database(self.path, read_only=False) as db, transaction(db, write=True):
            daily_id = db.execute("""
                INSERT INTO daily(day, source_path, source_hash, indexed_at) VALUES (?, ?, ?, ?)
            """, (day.isoformat(), filename, HASH, NOW)).lastrowid
            db.execute("""
                INSERT INTO sync_file(source_path, day, status, snapshot_id, observed_hash, observed_at)
                VALUES (?, ?, ?, ?, ?, ?)
            """, (filename, day.isoformat(), state, daily_id, HASH, NOW))
            insert_search_spans(db, daily_id, build_search_spans(parse_daily(raw)))
            db.execute("UPDATE metadata SET last_full_success=?, last_attempt=?", (NOW, NOW))
        return daily_id

    def test_groups_terms_dates_and_match_positions(self):
        self.seed(DAY)
        def hit(kind, start, title, *matches):
            return SearchHit(DAY.isoformat(), "2026/2026-11/2026-11-22.md", kind, start,
                             title, "CURRENT", HASH, tuple(Match(*m, m[0]) for m in matches))

        joined = (hit("topic", 87, "閲覧室", ("図書", 94, 96, 9, 1), ("CSV", 97, 100, 9, 4)),)
        for query, expected in (
            ("図書 CSV", joined), ("図書\u3000CSV", joined), ("図書\u00a0CSV", joined),
            ("閲覧室", (
                hit("topic", 87, "閲覧室", ("閲覧室", 90, 93, 8, 4)),
                hit("topic", 121, "別の閲覧室", ("閲覧室", 126, 129, 10, 6)),
            )),
            ("前文専用語", (hit("preamble", 81, "", ("前文専用語", 81, 86, 7, 1)),)),
            ("参照直下語", (hit("daily_segment", 136, "参考", ("参照直下語", 141, 146, 13, 1)),)),
            ("場外記録語 場外詳細語", (hit("daily_segment", 147, "紙の資料",
                                    ("場外記録語", 155, 160, 15, 1), ("場外詳細語", 168, 173, 17, 1)),)),
            ("仕事 完了一号", (hit("completion", 276, "仕事", ("仕事", 296, 298, 25, 21),
                                  ("完了一号", 300, 304, 25, 25)),)),
            ("手入力予定", (hit("daily_segment", 174, "", ("手入力予定", 184, 189, 19, 1)),)),
            ("100%", (hit("topic", 87, "閲覧室", ("100%", 101, 105, 9, 8)),)),
            ("書誌_", (hit("topic", 87, "閲覧室", ("書誌_", 106, 109, 9, 13)),)),
            ("\\", (hit("topic", 87, "閲覧室", ("\\", 112, 113, 9, 19)),)),
            (r"C:\書誌_100%", (hit("topic", 87, "閲覧室", (r"C:\書誌_100%", 110, 120, 9, 17)),)),
            ("図書 分類専用語", ()), ("前文専用語 CSV", ()), ("参照直下語 場外記録語", ()),
            ("完了一号 完了二号", ()), ("自動予定除外", ()), ("2026-11-21.md", ()),
            ("検索除外メタデータ", ()), ("100_", ()),
        ):
            with self.subTest(query=query):
                self.assertEqual(search(self.path, query, after=DAY, before=DAY).hits, expected)
        self.assertFalse(search(self.path, "図書", before=date(2026, 11, 21)).hits)

    def test_topic_locations_preserve_stale_snapshot_and_distinguish_equal_headings(self):
        text = "# ✅ やったこと\n## Topic\nneedle other\n### Same\nneedle other\n### Same\nneedle other\n"
        parsed = parse_daily(text.encode())
        topic, = parsed.topics
        daily_id = self.seed(DAY, text.encode(), state="STALE")
        with open_database(self.path, read_only=False) as db, transaction(db, write=True):
            db.execute("INSERT INTO topic VALUES (?, ?, ?, ?)",
                       (daily_id, topic.span.start, topic.span.end, topic.heading.title))
            for section in topic.sections:
                db.execute("INSERT INTO section VALUES (?, ?, ?, ?, ?, ?, ?)",
                           (daily_id, topic.span.start, section.span.start, section.span.end,
                            section.heading.level, None, section.heading.title))

        legacy, = search(self.path, "needle other", include_stale=True).hits
        hit, = search(self.path, "needle other", include_stale=True, include_topic_locations=True).hits
        self.assertEqual(hit.topic_start_line, 2)
        self.assertIsNone(hit.start_line)
        self.assertEqual((hit.status, hit.snapshot_hash), ("STALE", HASH))
        self.assertEqual([(m.line, m.start, m.term) for m in hit.matches],
                         [(m.line, m.start, m.term) for m in legacy.matches])
        self.assertEqual(sorted((m.line, m.section_start, m.section_title, m.topic_direct) for m in hit.matches),
                         [(3, None, None, True)] * 2
                         + [(5, topic.sections[0].span.start, "Same", False)] * 2
                         + [(7, topic.sections[1].span.start, "Same", False)] * 2)

    def test_indexed_lines_are_complete_and_preserve_unicode_positions(self):
        raw = "# ✅ やったこと\r\n## Topic\r\n  🎯 日本語 needle  \r\n  🎯 日本語 needle  \r\n最終 needle".encode()
        self.seed(DAY, raw, state="STALE")
        hit, = search(self.path, "日本語 needle", include_stale=True, include_topic_locations=True).hits
        self.assertEqual([(row.line, row.text, row.source) for row in hit.lines],
                         [(3, "  🎯 日本語 needle  ", "index"), (4, "  🎯 日本語 needle  ", "index")])
        lines = {row.line: row.text for row in hit.lines}
        for match in hit.matches:
            if match.line in lines:
                self.assertEqual(lines[match.line][match.column - 1:][:len(match.excerpt)], match.excerpt)
        self.assertTrue(any(match.line == 5 and match.excerpt == "needle" for match in hit.matches))

    def test_spans_are_independent_and_preserve_multiline_code_and_literal_links(self):
        text = (
            "[← 2026-11-21](2026-11-21.md)\n\n[手書き](参考.md)\n\n"
            "# ✅ やったこと\n## 分割\n前側\n"
            "<!-- MDH:APPOINTMENTS:START -->\n自動予定\n<!-- MDH:APPOINTMENTS:END -->\n"
            "後側\n\n~~~md\nコード字\n別行字\n~~~\n"
        )
        raw = text.encode()
        self.seed(DAY, raw)
        daily = parse_daily(raw)
        topic = [span for span in build_search_spans(daily) if span.kind == "topic"]
        self.assertEqual(len(topic), 2)
        self.assertLess(topic[0].stop, topic[1].start)
        for span in topic:
            self.assertEqual(span.body, text[span.start:span.stop])
        self.assertFalse(search(self.path, "前側後側").hits)
        self.assertFalse(search(self.path, "自動予定").hits)
        self.assertFalse(search(self.path, "2026-11-21.md").hits)
        self.assertEqual(len(search(self.path, "手書き").hits), 1)
        self.assertEqual(len(search(self.path, "前側 後側 コード字 別行字").hits), 1)

    def test_condition_groups_use_snapshot_positions_and_aggregate_title_rules(self):
        raw = ("# ✅ やったこと\n前文\n## [ＤＥＶ] 索引\n検索語\n"
               "## [Dev] 別件\n索引 検索語\n## [未分類] その他\n検索語\n"
               "## 無指定\n検索語\n").encode()
        self.seed(DAY, raw)
        older = date(2026, 11, 21)
        self.seed(older, raw, state="STALE")
        concept = Concept("DB", ("索引",))

        filtered = search(self.path, "", type_filter="dev", concept=concept)
        self.assertEqual([(hit.title, hit.start_line, hit.matches) for hit in filtered.hits],
                         [("[ＤＥＶ] 索引", 3, ())])
        self.assertTrue(filtered.incomplete)
        self.assertEqual(len(search(self.path, "検索語", concept=concept).hits), 1)
        self.assertEqual([hit.title for hit in search(self.path, " ", type_filter="未分類").hits],
                         ["[未分類] その他", "無指定"])
        extracted = search(self.path, "", after=older, before=older, include_stale=True)
        self.assertEqual(len(extracted.hits), 5)
        self.assertTrue(all(hit.status == "STALE" and not hit.matches for hit in extracted.hits))
        self.assertFalse(search(self.path, "").hits)
        with self.assertRaises(ValueError):
            search(self.path, "", type_filter="　")

    def test_original_positions_recover_lf_and_bom_crlf_text(self):
        raw = (FIXTURES / "new_daily_crlf.md").read_bytes()
        lf = raw.decode("utf-8-sig").replace("\r\n", "\n").encode()
        self.seed(DAY, raw)
        self.seed(date(2026, 11, 21), lf)
        for hit, original, bom in zip(search(self.path, "絵文字📚").hits, (raw, lf), (3, 0), strict=True):
            text = original.decode("utf-8-sig")
            match, = hit.matches
            expected = text.index("絵文字📚")
            self.assertEqual((match.start, match.stop), (expected, expected + len(match.term)))
            start = bom + len(text[:match.start].encode())
            stop = bom + len(text[:match.stop].encode())
            self.assertEqual(original[start:stop].decode(), match.excerpt)
            self.assertEqual(match.line, text[:expected].count("\n") + 1)
            self.assertEqual(match.column, expected - text.rindex("\n", 0, expected))

    def test_related_evidence_boundaries_and_registered_spelling(self):
        text = (
            "# ✅ やったこと\r\n"
            "## [Dev] 設計記録 📚\r\nplain\r\n"
            "## [Dev] ＣＡＦÉ 計測 📚\r\nplain\r\n"
            "## [Dev] fan 計測\r\nplain\r\n"
            "## [Dev] fan fan\r\nplain\r\n"
            "## [Dev] fan_fan fanatic\r\n計測\r\n"
            "## [Dev] Fan 📚\r\n実行後に計測\r\n\r\n"
            "[Dev] fan 📚\r\n補記\r\n---\r\n計測\r\n"
            "## [計測] fan\r\nplain\r\n"
            "## [Dev] 無関係\r\nfan 計測\r\n"
            "## [Dev] fan 分割\r\n計\r\n"
            "<!-- MDH:APPOINTMENTS:START -->\r\n計測\r\n<!-- MDH:APPOINTMENTS:END -->\r\n"
            "測\r\n"
        )
        self.seed(DAY, b"\xef\xbb\xbf" + text.encode())
        dictionary = (Concept("設計記録", ("Straße Probe", "Ｃａｆé", "FAN", "計測")),)
        result = search(self.path, "ＳＴＲＡＳＳＥ ＰＲＯＢＥ", related_concepts=dictionary)
        self.assertFalse(result.hits)
        hits = result.related.hits
        self.assertEqual([h.title for h in hits], [
            "[Dev] 設計記録 📚", "[Dev] ＣＡＦÉ 計測 📚", "[Dev] fan 計測",
            "[Dev] Fan 📚", "[Dev] fan 📚\n補記",
        ])
        self.assertEqual([h.priority for h in hits], [2, 2, 2, 1, 1])
        self.assertEqual(hits[1].reasons[0].title_terms, ("Ｃａｆé", "計測"))
        for hit in hits:
            self.assertEqual(hit.reasons[0].trigger_terms, ("Straße Probe",))
            self.assertEqual(hit.start_line, text[:hit.group_start].count("\n") + 1)
        self.assertEqual(hits[-1].reasons[0].body_terms, ("計測",))
        self.assertEqual(hits[-1].snapshot_hash, HASH)

    def test_related_nested_terms_cannot_supply_two_independent_matches(self):
        text = ("# ✅ やったこと\n## 接続装置\n接続装置\n"
                "## 接続装置の接続\n本文\n")
        self.seed(DAY, text.encode())
        concepts = (Concept("設備事例", ("probe", "接続", "接続装置")),)
        hits = search(self.path, "probe", related_concepts=concepts).related.hits
        self.assertEqual([(hit.title, hit.priority) for hit in hits], [("接続装置の接続", 2)])

    def test_related_without_a_start_span_keeps_strong_evidence_and_skips_body_help(self):
        self.seed(DAY, "# ✅ やったこと\n## 強い題名\n証拠\n## 弱語\n証拠\n".encode())
        with open_database(self.path, read_only=False) as db, transaction(db, write=True):
            db.execute("""
                UPDATE search_document
                SET start = start + instr(body, char(10)), line = line + 1,
                    body = substr(body, instr(body, char(10)) + 1)
                WHERE kind = 'topic'
            """)
        vocabulary = (Concept("強い題名", ("probe", "証拠")), Concept("別の概念", ("probe", "弱語", "証拠")))
        hits = search(self.path, "probe", related_concepts=vocabulary).related.hits
        self.assertEqual([(hit.title, hit.start_line) for hit in hits], [("強い題名", None)])

    def test_related_explicit_concept_limits_activation_and_retains_filters(self):
        older = DAY - timedelta(days=1)
        current = "# ✅ やったこと\n## [Dev] 甲概念 乙概念\n本文\n## [Ops] 甲概念\n本文\n"
        self.seed(DAY, current.encode())
        self.seed(older, "# ✅ やったこと\n## [Dev] 甲概念\n本文\n".encode(), state="STALE")
        first = Concept("甲概念", ("probe",))
        second = Concept("乙概念", ("probe", "second"))
        concepts = (second, first)
        all_hits = search(self.path, "probe", related_concepts=concepts, type_filter="ＤＥＶ").related.hits
        self.assertEqual(len(all_hits), 1)
        self.assertEqual([r.concept for r in all_hits[0].reasons], ["乙概念", "甲概念"])
        limited = search(self.path, "probe", related_concepts=concepts, concept=first,
                         type_filter="Dev", include_stale=True)
        self.assertEqual([h.status for h in limited.related.hits], ["CURRENT", "STALE"])
        self.assertEqual([r.concept for r in limited.related.hits[0].reasons], ["甲概念"])
        self.assertFalse(search(self.path, "second", related_concepts=concepts, concept=first).related.hits)
        bounded = search(self.path, "probe", related_concepts=concepts, type_filter="Dev",
                         after=DAY, before=DAY, include_stale=True)
        self.assertEqual([hit.status for hit in bounded.related.hits], ["CURRENT"])

    def test_related_rank_and_exclusion_use_all_direct_hits(self):
        older = DAY - timedelta(days=1)
        self.seed(older, "# ✅ やったこと\n## 強い理由 古い\n証拠\n".encode())
        text = "# ✅ やったこと\n" + "".join(f"## 強い理由 D{i}\nprobe\n" for i in range(22))
        text += "## 弱語 新しい\n証拠\n"
        titles = [f"強い理由 R{i:02d}" for i in range(12)]
        text += "".join(f"## {title}\n本文\n" for title in titles)
        self.seed(DAY, text.encode())
        result = search(self.path, "probe", related_concepts=(Concept("強い理由", ("probe", "弱語", "証拠")),))
        self.assertEqual(len(result.hits), 22)
        self.assertEqual([hit.title for hit in result.related.hits], [*titles, "強い理由 古い", "弱語 新しい"])
        self.assertEqual(result.related.total_groups, 14)
        self.assertEqual(result.related.returned_groups, 14)
        self.assertEqual(result.related.omitted_groups, 0)

    def test_repeated_term_returns_first_position_on_each_matching_line(self):
        text = "# ✅ やったこと\r\n## 書誌\r\n図書 図書\r\n未一致\r\n👩‍🏫 図書\r\n"
        self.seed(DAY, b"\xef\xbb\xbf" + text.encode())
        hit, = search(self.path, "図書 図書").hits
        self.assertEqual([(m.line, m.column) for m in hit.matches], [(3, 1), (5, 5)])
        self.assertEqual([text[m.start:m.stop] for m in hit.matches], ["図書", "図書"])

    def test_status_filters_and_unmatched_coverage(self):
        self.seed(DAY)
        self.seed(date(2026, 11, 21), state="STALE")
        self.seed(date(2026, 11, 20), state="MISSING")
        with open_database(self.path, read_only=False) as db, transaction(db, write=True):
            db.executemany("""
                INSERT INTO sync_file(source_path, day, status, observed_at) VALUES (?, ?, ?, ?)
            """, [("bad.md", None, "INVALID", NOW), ("past.md", "2026-11-19", "INVALID", NOW),
                  ("deleted.md", "2026-11-18", "DELETED", NOW)])
        result = search(self.path, "図書")
        self.assertEqual([hit.status for hit in result.hits], ["CURRENT"])
        self.assertEqual(result.excluded, {"STALE": 1, "INVALID": 2, "MISSING": 1, "DELETED": 1})
        self.assertEqual(result.last_full_success, NOW)
        self.assertTrue(result.incomplete)
        result = search(self.path, "図書", include_stale=True, after=date(2026, 11, 21), before=DAY)
        self.assertEqual([hit.status for hit in result.hits], ["CURRENT", "STALE"])
        self.assertTrue(result.hits[1].from_last_good_snapshot)
        self.assertEqual(result.hits[1].snapshot_hash, HASH)
        self.assertEqual((result.stale_in_scope, result.undated_invalid), (1, 1))
        self.assertEqual(result.excluded, {"INVALID": 0, "MISSING": 0, "DELETED": 0})
        result = search(self.path, "\u3000", after=DAY)
        self.assertTrue(result.hits)
        self.assertTrue(all(hit.day == DAY.isoformat() and not hit.matches for hit in result.hits))
        self.assertEqual(result.undated_invalid, 1)
        self.assertTrue(result.incomplete)

    def test_no_success_and_failed_later_attempt_are_not_reported_as_complete(self):
        initial = search(self.path, "未登録")
        self.assertIsNone(initial.last_full_success)
        self.assertTrue(initial.incomplete)
        self.seed(DAY)
        with open_database(self.path, read_only=False) as db, transaction(db, write=True):
            db.execute("UPDATE metadata SET last_attempt='later'")
        result = search(self.path, "一致なし")
        self.assertEqual((result.hits, result.last_attempt, result.last_full_success), ((), "later", NOW))
        self.assertTrue(result.incomplete)

    def test_database_is_not_mutated_and_invalid_databases_fail(self):
        self.seed(DAY)
        before = self.path.read_bytes()
        for query in ("図書", "不存在", "  "):
            search(self.path, query)
        self.assertEqual(self.path.read_bytes(), before)
        missing = self.path.with_name("missing.sqlite")
        with self.assertRaises(sqlite3.OperationalError):
            search(missing, "")
        self.assertFalse(missing.exists())
        uninitialized = self.path.with_name("empty.sqlite")
        uninitialized.touch()
        with self.assertRaises(SchemaVersionError):
            search(uninitialized, "")
        corrupt = self.path.with_name("corrupt.sqlite")
        corrupt.write_bytes(b"invalid sqlite bytes")
        with self.assertRaises(sqlite3.DatabaseError):
            search(corrupt, "")
        with closing(sqlite3.connect(self.path)) as db:
            db.execute("PRAGMA user_version=2")
        with self.assertRaises(SchemaVersionError):
            search(self.path, "")

    def test_invalid_snapshot_metadata_is_rejected_even_for_blank_query(self):
        with open_database(self.path, read_only=False) as db, transaction(db, write=True):
            db.execute("DELETE FROM metadata")
        with self.assertRaises(DatabaseIntegrityError):
            search(self.path, "")

    def test_hits_and_coverage_share_snapshot_during_concurrent_commit(self):
        self.seed(DAY)
        original = search_module._matched_groups
        with open_database(self.path, read_only=False) as writer:
            writer.execute("PRAGMA journal_mode=WAL").fetchone()

            def commit_between_queries(*args, **kwargs):
                with transaction(writer, write=True):
                    writer.execute("UPDATE sync_file SET status='STALE'")
                return original(*args, **kwargs)

            with patch.object(search_module, "_matched_groups", side_effect=commit_between_queries):
                result = search(self.path, "図書", include_topic_locations=True)
            self.assertTrue(result.hits[0].lines)
            self.assertEqual([hit.status for hit in result.hits], ["CURRENT"])
            self.assertEqual(result.excluded["STALE"], 0)
            self.assertFalse(search(self.path, "図書").hits)
            self.assertEqual(search(self.path, "").excluded["STALE"], 1)

    def test_insert_requires_transaction_and_rolls_back_with_caller(self):
        daily_id = self.seed(DAY)
        with open_database(self.path, read_only=False) as db:
            count, = db.execute("SELECT COUNT(*) FROM search_document").fetchone()
            spans = tuple(build_search_spans(parse_daily(RAW)))
            with self.assertRaises(ValueError):
                insert_search_spans(db, daily_id, spans)
            with self.assertRaises(sqlite3.IntegrityError):
                with transaction(db, write=True):
                    db.execute("DELETE FROM search_document")
                    insert_search_spans(db, daily_id, (*spans, spans[0]))
            self.assertEqual(db.execute("SELECT COUNT(*) FROM search_document").fetchone(), (count,))
