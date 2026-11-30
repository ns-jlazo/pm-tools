#!/usr/bin/env bash
# Rehearse the schema migration of the NEW code against a COPY of the live DB.
# The live database is only read (sqlite3 .backup); it is never written.
#
# Usage: rehearse_migration.sh <live_db> <new_code_dir>
# Env:   PYTHON  interpreter with the app requirements installed (default python3)
set -euo pipefail

LIVE_DB="${1:?usage: rehearse_migration.sh <live_db> <new_code_dir>}"
CODE_DIR="$(cd "${2:?usage: rehearse_migration.sh <live_db> <new_code_dir>}" && pwd)"
PYTHON="${PYTHON:-python3}"
# The migration runs from a temp cwd, so a relative interpreter path must be made absolute.
if [[ "$PYTHON" == */* ]]; then PYTHON="$(cd "$(dirname "$PYTHON")" && pwd)/$(basename "$PYTHON")"; fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# app/main.py drops every table when `projects` is missing, so a wrong path or an
# empty file must stop the release here rather than "migrate" to an empty DB.
if [[ ! -s "$LIVE_DB" ]]; then
  echo "ERROR: live database missing or empty: $LIVE_DB" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

sqlite3 "$LIVE_DB" ".backup '$WORK/pm_tool.db'"
[[ "$(sqlite3 "$WORK/pm_tool.db" 'PRAGMA integrity_check;')" == "ok" ]] \
  || { echo "ERROR: copy of live DB failed integrity_check" >&2; exit 1; }
if [[ "$(sqlite3 "$WORK/pm_tool.db" "SELECT count(*) FROM sqlite_master WHERE name='projects';")" != "1" ]]; then
  echo "ERROR: live DB has no 'projects' table; migration would drop_all. Aborting." >&2
  exit 1
fi

"$PYTHON" -I "$HERE/db_snapshot.py" snapshot "$WORK/pm_tool.db" "$WORK/before.json"

migrate() {
  # cwd is the temp dir because the app opens sqlite:///./pm_tool.db.
  (cd "$WORK" && "$PYTHON" -I -c "
import sys
sys.path.insert(0, '$CODE_DIR')
from app.main import _ensure_v2_schema
_ensure_v2_schema()
")
}

echo "== migration run 1 (on copy) =="
migrate
"$PYTHON" -I "$HERE/db_snapshot.py" snapshot "$WORK/pm_tool.db" "$WORK/after1.json"
"$PYTHON" -I "$HERE/db_snapshot.py" compare "$WORK/before.json" "$WORK/after1.json"

echo "== migration run 2 (idempotency) =="
migrate
"$PYTHON" -I "$HERE/db_snapshot.py" snapshot "$WORK/pm_tool.db" "$WORK/after2.json"
"$PYTHON" -I "$HERE/db_snapshot.py" compare "$WORK/after1.json" "$WORK/after2.json"

echo "migration rehearsal passed"
