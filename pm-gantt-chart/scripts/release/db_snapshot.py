#!/usr/bin/env python3
"""Snapshot and compare a SQLite database, to prove a release lost no data.

    db_snapshot.py snapshot <db> <out.json>
    db_snapshot.py compare  <before.json> <after.json>

`snapshot` opens the DB read-only and records the integrity check, every
table's row count and its column names.

`compare` exits non-zero if, going from before to after:
  - the integrity check is not "ok",
  - a table that existed is gone (unless it was renamed, see RENAMES),
  - a table has fewer rows,
  - a column disappeared from a table that was not renamed.
New tables, new columns and new rows are allowed.

Stdlib only; run with `python3 -I` so nothing is imported from the cwd.
"""
from __future__ import annotations

import json
import sqlite3
import sys
from pathlib import Path

# Mirrors _TABLE_RENAMES in app/main.py (the task -> deliverable rename).
RENAMES = {
    "tasks": "deliverables",
    "task_dependencies": "deliverable_dependencies",
    "task_contributor_teams": "deliverable_contributor_teams",
    "task_jira_links": "deliverable_jira_links",
}


def snapshot(db_path: str) -> dict:
    path = Path(db_path)
    if not path.is_file() or path.stat().st_size == 0:
        raise SystemExit(f"refusing to snapshot missing or empty database: {path}")
    # mode=ro: a snapshot must never be able to modify the database.
    conn = sqlite3.connect(f"file:{path.resolve()}?mode=ro", uri=True)
    try:
        integrity = [r[0] for r in conn.execute("PRAGMA integrity_check")]
        names = [
            r[0]
            for r in conn.execute(
                "SELECT name FROM sqlite_master "
                "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            )
        ]
        tables = {}
        for name in names:
            quoted = '"' + name.replace('"', '""') + '"'
            count = conn.execute(f"SELECT COUNT(*) FROM {quoted}").fetchone()[0]
            columns = [r[1] for r in conn.execute(f"PRAGMA table_info({quoted})")]
            tables[name] = {"rows": count, "columns": columns}
    finally:
        conn.close()
    return {"integrity": integrity, "tables": tables}


def compare(before: dict, after: dict) -> list[str]:
    problems = []
    if after["integrity"] != ["ok"]:
        problems.append(f"integrity_check after: {after['integrity']}")
    if not before["tables"]:
        problems.append("before-snapshot has no tables; nothing to protect or compare")
    for name, old in before["tables"].items():
        target = name
        if name not in after["tables"] and RENAMES.get(name) in after["tables"]:
            target = RENAMES[name]
        new = after["tables"].get(target)
        if new is None:
            problems.append(f"table {name!r} is missing after the release")
            continue
        if new["rows"] < old["rows"]:
            problems.append(
                f"table {name!r}: rows dropped {old['rows']} -> {new['rows']}"
            )
        if target == name:
            gone = set(old["columns"]) - set(new["columns"])
            if gone:
                problems.append(f"table {name!r}: columns lost {sorted(gone)}")
    return problems


def _load(path: str) -> dict:
    return json.loads(Path(path).read_text())


def main(argv: list[str]) -> int:
    if len(argv) == 4 and argv[1] == "snapshot":
        Path(argv[3]).write_text(json.dumps(snapshot(argv[2]), indent=2))
        return 0
    if len(argv) == 4 and argv[1] == "compare":
        before, after = _load(argv[2]), _load(argv[3])
        problems = compare(before, after)
        for name, info in sorted(after["tables"].items()):
            print(f"{name}: {info['rows']} rows")
        if problems:
            print("DATA INTEGRITY CHECK FAILED:", file=sys.stderr)
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
            return 1
        print("data integrity check passed")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
