"""Versioned JSON CLI for aggregate operations."""

from collections import defaultdict
from argparse import ArgumentTypeError, Namespace
from datetime import date
from hashlib import sha256
from importlib.metadata import version
import json
from pathlib import Path
import re
import sys

from .__main__ import Arguments, _absolute


class InputError(ValueError):
    pass


class ConfigChanged(ValueError):
    pass


def _config_hash(value):
    if not re.fullmatch(r"[0-9A-Fa-f]{64}", value):
        raise ArgumentTypeError("Expected Config hash must be 64 hexadecimal digits")
    return value.lower()


def _config_directory(path):
    """Bind the installed Config before reading. Custom CLI paths keep strict validation."""
    from .aggregate_output import OutputDirectory, _location

    root = path.parent.parent
    if path != root / "50_settings" / "config.json":
        return None
    directory = OutputDirectory(path.parent, root)
    if _location(directory.physical.parent) != _location(Path(__file__).parents[3]):
        return None
    return directory


def _publish_config(path, content, snapshot, directory):
    from .aggregate_output import publish

    if directory is None:
        return publish(path, content, expected=snapshot)

    target = directory.physical / path.name
    if path != directory.logical / "config.json":
        raise ConfigChanged("Configuration path changed before saving")
    # publish validates the physical file itself, including normalized Volume GUID paths.
    return publish(target, content, expected=snapshot, validate=directory.check)


def _config_snapshot(path, expected_hash):
    data = path.read_bytes()
    if expected_hash is not None and sha256(data).hexdigest() != expected_hash:
        raise ConfigChanged("Configuration changed; run the command again")
    return data


def _arguments(argv):
    parser = Arguments(add_help=False)
    commands = parser.add_subparsers(dest="operation", required=True)
    commands.add_parser("environment", add_help=False)
    for operation in ("reverse", "run", "monthly", "weekly", "knowledge", "startup"):
        command = commands.add_parser(operation, add_help=False)
        for key in ("config", "daily-root", "aggregate-root", "cwd"):
            command.add_argument(f"--{key}", type=_absolute, required=True)
        for key in ("quicknotes-root", "todo-file"):
            command.add_argument(f"--{key}", type=_absolute)
        if operation == "knowledge":
            command.add_argument("--request", required=True)
        elif operation in ("monthly", "weekly"):
            period = command.add_mutually_exclusive_group()
            period.add_argument("--period")
            period.add_argument("--previous", action="store_true")
            command.add_argument("--today")
        else:
            command.add_argument("--category")
        if operation == "startup":
            command.add_argument("--today", required=True)
        command.add_argument("--expected-config-hash", type=_config_hash)
        if operation == "reverse":
            command.add_argument("--concept", required=True)
            command.add_argument("--type")
            command.add_argument("--output", type=_absolute)
            command.add_argument("--register", action="store_true")
    return parser.parse_args(argv)


def _check_environment():
    if sys.version_info < (3, 10):
        raise RuntimeError("MDH aggregation requires Python 3.10+")
    for name, expected in (("markdown-it-py", "4.3.0"), ("mdurl", "0.1.2")):
        if version(name) != expected:
            raise RuntimeError(f"{name}=={expected} is required; see mdh_db/requirements.txt")
    import markdown_it
    import mdurl


def _target(path, args, root, *, export=False, validate_config=None):
    from .aggregate import AggregateError
    from .aggregate_output import (OutputDirectory, _check_spelling, _location, _physically_within, _resolve,
                                   assert_output_spelling, safe_path)

    _check_spelling(path)
    if not export:
        if isinstance(root, Exception):
            raise root
        if not path.is_relative_to(root.logical):
            raise AggregateError(f"Protected output path: {path}; use {root.logical}")
        root.check()
    directory = OutputDirectory(path.parent, path.parent if export else root.logical)
    candidate = directory.physical / path.name
    target = safe_path(candidate, allow_volume=True)

    def check_protection():
        config = args.config
        template = config.with_name("config.template.json")
        protected_roots = [args.daily_root]
        if args.quicknotes_root is not None:
            protected_roots.append(args.quicknotes_root)
        protected_files = [config, template]
        if args.todo_file is not None:
            protected_files.append(args.todo_file)
        aggregate = _resolve(args.aggregate_root) if export else root.physical
        if (any(path.is_relative_to(protected) for protected in protected_roots) or path in protected_files
                or path.is_relative_to(args.aggregate_root) == export
                or any(_physically_within(target, _resolve(protected)) for protected in protected_roots)
                or any(_location(target) == _location(_resolve(protected)) for protected in protected_files)
                or _physically_within(target, aggregate) == export):
            raise AggregateError(f"Protected output path: {path} -> {target}; "
                                 f"aggregate root: {aggregate}; choose an unprotected destination")

    def validate():
        if validate_config is not None:
            validate_config()
        if not export:
            root.check(bind=True)
        directory.check()
        if safe_path(candidate, allow_volume=True) != target:
            raise AggregateError(f"Output path changed: {path} -> {target}")
        check_protection()
        if not export:
            assert_output_spelling(path, root.logical)

    validate()
    return target, validate


def _index(items, directory):
    from .aggregate import normalize, relative_url

    groups = defaultdict(list)
    for concept, entries, path in items:
        groups[concept.category].append((concept, entries, path))
    chunks = ["# Concept index"]
    for category in sorted(groups, key=lambda name: (normalize(name or "未分類"), name)):
        rows = [f"## {_single_line(category) or '未分類'}"]
        for concept, entries, path in sorted(groups[category], key=lambda item: (
                -item[1][0].day.toordinal() if item[1] else 0, normalize(item[0].name), item[0].name)):
            label = re.sub(r"([\\\[\]])", r"\\\1", _single_line(concept.name))
            if entries:
                label = f"[{label}]({relative_url(path, directory)})"
            latest = entries[0].day if entries else "—"
            rows.append(f"- {label}（{len(entries)}件・{latest}）")
        chunks.append("\n".join(rows))
    return "\n\n".join(chunks) + "\n"


def _single_line(value):
    return " ".join(value.splitlines())


def _validate_config(path, expected_hash):
    try:
        _config_snapshot(path, expected_hash)
    except OSError as error:
        raise ConfigChanged(f"Cannot verify configuration before saving; run the command again: {error}") from error


def _execute_period(args, report, *, snapshot=None):
    from .aggregate import decode_config, read_concepts
    from .aggregate_output import OutputDirectory, generated_bytes, publish
    from .period import _date, collect_period, resolve_period
    from .period_markdown import render_period

    try:
        today = date.today() if args.today is None else _date(args.today)
        period = resolve_period(args.operation, args.period, args.previous, today)
    except ValueError as error:
        raise InputError(str(error)) from error
    try:
        if snapshot is None:
            snapshot = _config_snapshot(args.config, args.expected_config_hash)
        concepts = read_concepts(decode_config(snapshot.decode("utf-8-sig")))
    except (OSError, ValueError) as error:
        raise InputError(f"{args.config}: {error}") from error

    collected = collect_period(args.daily_root, period, concepts)
    root = OutputDirectory(args.aggregate_root, args.aggregate_root)
    path = args.aggregate_root / period.kind.capitalize() / f"{period.key}.md"
    expected_hash = sha256(snapshot).hexdigest()

    def validate_config():
        _validate_config(args.config, expected_hash)

    target, validate = _target(path, args, root, validate_config=validate_config)
    render_warnings = list(collected.warnings)
    body = render_period(collected, target.parent, render_warnings)
    changed = publish(target, generated_bytes(body, period.kind, period=period.key), validate=validate)
    report.update(
        period={"kind": period.kind, "key": period.key, "start": period.start.isoformat(),
                "end_exclusive": period.end_exclusive.isoformat()},
        recorded_days=len(collected.days), topic_count=collected.topic_count,
        completion_count=collected.completion_count, path=str(target), changed=changed,
        warnings=render_warnings,
    )
    return 0


def _execute(args, report, issues, *, snapshot=None):
    from .aggregate import (UNCATEGORIZED, AggregateError, Concept, collect_entries, conflicts, decode_config,
                            insert_concept, normalize, output_parts, read_categories, read_concepts, select_entries)
    from .aggregate_markdown import render_topics
    from .aggregate_output import OutputDirectory, generated_bytes, publish

    reverse = args.operation == "reverse"
    if reverse and (not args.concept.strip() or (args.type is not None and not args.type.strip())
                    or (args.register and (args.type is not None or args.output is not None))):
        raise InputError("Invalid Concept, Type or Register option combination")
    if reverse and args.category is not None and not args.register:
        raise InputError("--category requires --register")
    try:
        directory = _config_directory(args.config) if reverse and args.register else None
        if snapshot is None:
            snapshot = _config_snapshot(args.config, args.expected_config_hash)
        config_text = snapshot.decode("utf-8-sig")
        config = decode_config(config_text)
        registered = {normalize(concept.name): concept for concept in read_concepts(config)}
    except (OSError, ValueError) as error:
        raise InputError(f"{args.config}: {error}") from error
    selected_category = None
    if args.category is not None:
        categories = {normalize(name): name for name in read_categories(config)}
        selected_category = categories.get(normalize(args.category))
        if selected_category is None:
            raise InputError(f"Unknown Category {args.category!r}; choose a Category in config.json")
    if reverse:
        existing = registered.get(normalize(args.concept))
        category = existing.category if existing else UNCATEGORIZED
        if selected_category is not None:
            if existing and selected_category != existing.category:
                raise InputError(f"Concept {existing.name!r} belongs to {existing.category!r}; "
                                 "move it manually in config.json to change Category")
            category = selected_category
        requested = existing or Concept(args.concept, category=category)
        concepts = [requested]
        if args.register and existing is None:
            content = insert_concept(config_text, config, requested.name, category).encode("utf-8")
            if snapshot.startswith(b"\xef\xbb\xbf"):
                content = b"\xef\xbb\xbf" + content
            _publish_config(args.config, content, snapshot, directory)
            snapshot = content
            report["registered"] = True
    else:
        concepts = [concept for concept in registered.values()
                    if selected_category is None or concept.category == selected_category]

    export = reverse and args.output is not None
    preview = reverse and args.type is not None and not export
    root = None
    if not (preview or export):
        try:
            root = OutputDirectory(args.aggregate_root, args.aggregate_root)
        except (OSError, ValueError) as error:
            root = error
    entries = collect_entries(args.daily_root) if concepts else []
    candidates = list(registered.values())
    if reverse and not (preview or export) and existing is None:
        candidates.append(requested)
    parts = {}
    path_errors = {}
    if not (preview or export):
        for candidate in candidates:
            try:
                parts[candidate.name] = output_parts(candidate)
            except AggregateError as error:
                path_errors[candidate.name] = str(error)
        categories = {candidate.name: candidate.category for candidate in candidates}
        for name in conflicts(parts, categories):
            path_errors[name] = "Aggregate output path collides with another Concept, Category directory or reserved index.md"

    expected_hash = sha256(snapshot).hexdigest()

    def validate_config():
        _validate_config(args.config, expected_hash)

    successful = []
    for concept in concepts:
        try:
            if concept.name in path_errors:
                raise AggregateError(path_errors[concept.name])
            type_filter = args.type.strip() if reverse and args.type is not None else None
            selected = select_entries(entries, concept, type_filter)
            target = None
            if not preview:
                path = args.output if export else args.aggregate_root.joinpath("Concept", *parts[concept.name])
                target, validate = _target(path, args, root, export=export, validate_config=validate_config)
            changed = False
            if selected:
                directory = target.parent if target else args.cwd
                body = render_topics(_single_line(concept.name), selected, directory, report["warnings"])
                if preview:
                    report["markdown"] = body
                else:
                    kind = "export" if export else "aggregate"
                    changed = publish(target, generated_bytes(body, kind, concept.name, type_filter),
                                      validate=validate)
            successful.append((concept, selected, target))
            report["concepts"].append({"name": concept.name, "category": concept.category, "topics": len(selected),
                                       "path": str(target) if target and selected else None, "changed": changed})
        except (OSError, ValueError) as error:
            issues.append({"code": "CONCEPT_FAILED", "message": f"{concept.name}: {error}"})
            if isinstance(error, ConfigChanged):
                break
    if not reverse and selected_category is None and not issues:
        try:
            index, validate = _target(args.aggregate_root / "Concept" / "index.md", args, root, validate_config=validate_config)
            report["index_changed"] = publish(index, generated_bytes(_index(successful, index.parent), "index"),
                                              validate=validate)
        except (OSError, ValueError) as error:
            issues.append({"code": "INDEX_FAILED", "message": str(error)})
    return (1 if successful else 4) if issues else 0


def _knowledge(args, report):
    """GUI-only catalog and explicit open. Never accept an output path from a card."""
    from .aggregate import decode_config, read_concepts, output_parts
    from .aggregate_output import OutputDirectory, assert_owner, generated_bytes
    from .period import resolve_period

    if not args.expected_config_hash:
        raise InputError("Config snapshot required")
    request = json.loads(args.request)
    if not isinstance(request, dict):
        raise InputError("Invalid knowledge request")
    kind = request.get("kind")
    directory = _config_directory(args.config) if kind == "save" else None
    snapshot = _config_snapshot(args.config, args.expected_config_hash)
    config = decode_config(snapshot.decode("utf-8-sig"))
    concepts = read_concepts(config)
    if kind == "save":
        from .aggregate import edit_knowledge
        change = json.loads(request["edit"])
        if not isinstance(change, dict):
            raise InputError("Invalid edit")
        content = edit_knowledge(snapshot.decode("utf-8-sig"), change)
        raw = content.encode("utf-8-sig" if snapshot.startswith(b"\xef\xbb\xbf") else "utf-8")
        config = decode_config(content)
        report["changed"] = _publish_config(args.config, raw, snapshot, directory)
        report["hash"] = sha256(raw).hexdigest()
        kind = "catalog"
    if kind == "catalog":
        report["groups"] = [
            {"name": name, "items": [{"name": key, "keywords": value.get("keywords", [])}
                                    for key, value in group["concepts"].items()]}
            for name, group in config["categories"].items()
        ]
        return 0
    if kind == "concept":
        item = next((c for c in concepts if c.name == request.get("name")), None)
        if not item:
            raise InputError("Concept が見つかりません。")
        path = args.aggregate_root.joinpath("Concept", *output_parts(item))
        expected = generated_bytes("", "aggregate", item.name)
    elif kind == "all":
        path = args.aggregate_root / "Concept" / "index.md"
        expected = generated_bytes("", "index")
    elif kind in ("monthly", "weekly"):
        period = resolve_period(kind, request.get("period"), False, date.today())
        path = args.aggregate_root / kind.capitalize() / f"{period.key}.md"
        expected = generated_bytes("", kind, period=period.key)
    else:
        raise InputError("Unknown output kind")
    root = OutputDirectory(args.aggregate_root, args.aggregate_root)
    target, check = _target(path, args, root)
    if not target.is_file():
        raise InputError("生成済みファイルがありません。")
    assert_owner(target.read_bytes(), expected)
    check()
    _validate_config(args.config, args.expected_config_hash)
    report["path"] = str(path)
    return 0


def _execute_startup(args, report, issues):
    """Reuse manual generators in one process; retain every pre-save validation."""
    from .period import _date

    try:
        _date(args.today)
        snapshot = _config_snapshot(args.config, args.expected_config_hash)
    except (OSError, ValueError) as error:
        raise InputError(str(error)) from error
    report["outputs"] = []
    for operation, previous in (("run", False), ("weekly", False), ("weekly", True),
                                ("monthly", False), ("monthly", True)):
        options = Namespace(**(vars(args) | {"operation": operation, "period": None, "previous": previous}))
        item = {"operation": operation, "previous": previous, "warnings": [], "concepts": []}
        try:
            if operation == "run":
                code = _execute(options, item, issues, snapshot=snapshot)
            else:
                code = _execute_period(options, item, snapshot=snapshot)
            item["state"] = "success" if code == 0 else "failed"
        except (OSError, ValueError) as error:
            issues.append({"code": "AGGREGATE_FAILED", "message": f"{operation} (previous={previous}): {error}"})
            item["state"] = "failed"
        report["outputs"].append(item)
        report["warnings"].extend(item["warnings"])
        # A changed Config must stop the remaining outputs too.
        _validate_config(args.config, sha256(snapshot).hexdigest())
    return 1 if issues else 0


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    operation = argv[0] if argv else None
    period_operation = operation in ("monthly", "weekly")
    report = {} if period_operation else {"registered": False, "concepts": [], "warnings": [], "markdown": None, "index_changed": False}
    diagnostics = []
    try:
        args = _arguments(argv)
    except (OSError, ValueError) as error:
        code = 2
        diagnostics.append({"code": "INVALID_ARGUMENT", "message": str(error)})
    else:
        try:
            _check_environment()
        except Exception as error:
            code = 3
            diagnostics.append({"code": "PYTHON_ENVIRONMENT", "message": str(error)})
        else:
            try:
                if operation == "startup":
                    code = _execute_startup(args, report, diagnostics)
                elif operation == "knowledge":
                    code = _knowledge(args, report)
                elif period_operation:
                    code = _execute_period(args, report)
                else:
                    code = 0 if operation == "environment" else _execute(args, report, diagnostics)
            except InputError as error:
                code = 2
                diagnostics.append({"code": "INVALID_INPUT", "message": str(error)})
            except (OSError, ValueError) as error:
                code = 4
                diagnostics.append({"code": "AGGREGATE_FAILED", "message": str(error)})
    report["state"] = {0: "success", 1: "partial"}.get(code, "failed")
    payload = {"contract_version": 1, "operation": operation, "exit_code": code,
               "result": report, "diagnostics": diagnostics}
    sys.stdout.buffer.write((json.dumps(payload) + "\n").encode("utf-8"))
    return code


if __name__ == "__main__":
    raise SystemExit(main())
