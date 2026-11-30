#!/usr/bin/env bash
# Deploy a tagged release of pm-gantt-chart in place, without losing data.
#
#   backup -> stop -> second backup -> checkout tag -> install -> migrate
#   -> start -> health check -> data integrity check; any failure after the stop
#   rolls back to the previous commit AND the pre-deploy database.
#
# Usage: deploy.sh <version-tag>          e.g. deploy.sh v2.1.0
# Env (all optional):
#   APP_DIR     app checkout on this host (holds pm_tool.db and .env)
#   BACKUP_DIR  where DB backups are written
#   SERVICE     systemd user unit name
#   PORT        port the service listens on, for the health check
#   KEEP        number of backups to retain (default 20)
set -euo pipefail

VERSION="${1:?usage: deploy.sh <version-tag>}"
APP_DIR="${APP_DIR:-/home/jlazo/workspace/pm-tools/pm-gantt-chart}"
BACKUP_DIR="${BACKUP_DIR:-/home/jlazo/backups/pm-gantt-chart}"
SERVICE="${SERVICE:-pm-gantt-chart.service}"
PORT="${PORT:-8765}"
KEEP="${KEEP:-20}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SNAP="$HERE/db_snapshot.py"

[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad version: $VERSION" >&2; exit 1; }

DB="$APP_DIR/pm_tool.db"
PY="$APP_DIR/.venv/bin/python"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

summary() { [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && echo "$*" >> "$GITHUB_STEP_SUMMARY" || true; }
log() { echo "[deploy $VERSION] $*"; }

wait_healthy() {
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

# ---- Preflight: nothing below touches data until all of this passes -----------
[[ -s "$DB" ]] || { echo "ERROR: $DB missing or empty; refusing to deploy" >&2; exit 1; }
[[ -x "$PY" ]] || { echo "ERROR: venv python not found at $PY" >&2; exit 1; }
mkdir -p "$BACKUP_DIR"

cd "$APP_DIR"
[[ -z "$(git status --porcelain --untracked-files=no)" ]] \
  || { echo "ERROR: tracked local changes in $APP_DIR; refusing to deploy" >&2; exit 1; }
git fetch --tags --force origin
git rev-parse -q --verify "refs/tags/$VERSION^{commit}" >/dev/null \
  || { echo "ERROR: tag $VERSION not found" >&2; exit 1; }
PREV_REF="$(git rev-parse HEAD)"
log "current commit $PREV_REF"

# ---- 1. Online backup while the old version is still serving ------------------
PRE_BACKUP="$BACKUP_DIR/pm_tool-$TS-pre-$VERSION.db"
sqlite3 "$DB" ".backup '$PRE_BACKUP'"
[[ "$(sqlite3 "$PRE_BACKUP" 'PRAGMA integrity_check;')" == "ok" ]] \
  || { echo "ERROR: pre-deploy backup failed integrity_check" >&2; exit 1; }
log "backup written: $PRE_BACKUP"

# ---- 2. Stop, then take the backup we will restore from -----------------------
systemctl --user stop "$SERVICE"
RESTORE_BACKUP="$BACKUP_DIR/pm_tool-$TS-stopped-$VERSION.db"

rollback() {
  local rc=$?
  trap - ERR
  echo "!! deploy failed (exit $rc); rolling back" >&2
  systemctl --user stop "$SERVICE" || true
  (cd "$APP_DIR" && git checkout --detach "$PREV_REF" \
    && "$PY" -m pip install -q -r requirements.txt) || echo "!! code rollback failed" >&2
  if [[ -s "$RESTORE_BACKUP" ]]; then
    cp "$RESTORE_BACKUP" "$DB.restore.tmp" && mv "$DB.restore.tmp" "$DB"
    rm -f "$DB-wal" "$DB-shm" "$DB-journal"
    echo "!! database restored from $RESTORE_BACKUP" >&2
  fi
  systemctl --user start "$SERVICE" || true
  if wait_healthy; then
    echo "!! rolled back to $PREV_REF; service healthy again" >&2
    summary "### Release $VERSION FAILED - rolled back to \`$PREV_REF\`. DB backup: \`$RESTORE_BACKUP\`"
  else
    echo "!! ROLLED BACK BUT SERVICE NOT HEALTHY. Manual action needed. Backup: $RESTORE_BACKUP" >&2
    summary "### Release $VERSION FAILED and rollback is NOT healthy. DB backup: \`$RESTORE_BACKUP\`"
  fi
  exit "$rc"
}
trap rollback ERR

sqlite3 "$DB" ".backup '$RESTORE_BACKUP'"
[[ "$(sqlite3 "$RESTORE_BACKUP" 'PRAGMA integrity_check;')" == "ok" ]]
"$PY" -I "$SNAP" snapshot "$RESTORE_BACKUP" "$WORK/before.json"

# ---- 3. New code ---------------------------------------------------------------
git checkout --detach "$VERSION"
"$PY" -m pip install -q -r requirements.txt

# ---- 4. Migrate offline (cwd = APP_DIR so ./pm_tool.db is the real one) --------
"$PY" -I -c "
import sys
sys.path.insert(0, '$APP_DIR')
from app.main import _ensure_v2_schema
_ensure_v2_schema()
"
"$PY" -I "$SNAP" snapshot "$DB" "$WORK/after_migrate.json"
"$PY" -I "$SNAP" compare "$WORK/before.json" "$WORK/after_migrate.json"

# ---- 5. Start and verify -------------------------------------------------------
systemctl --user start "$SERVICE"
wait_healthy || { echo "ERROR: /api/health not ok after start" >&2; false; }
systemctl --user is-active --quiet "$SERVICE"

# Re-check after the app has started (startup also runs seed_data).
"$PY" -I "$SNAP" snapshot "$DB" "$WORK/after_start.json"
"$PY" -I "$SNAP" compare "$WORK/before.json" "$WORK/after_start.json" | tee "$WORK/compare.txt"

trap - ERR

# ---- 6. Retention: keep the newest $KEEP backups, never the ones just made ------
ls -1t "$BACKUP_DIR"/pm_tool-*.db 2>/dev/null | tail -n +"$((KEEP + 1))" \
  | { grep -v -e "$PRE_BACKUP" -e "$RESTORE_BACKUP" || true; } | xargs -r rm -f --

log "deployed $VERSION"
summary "### Release $VERSION deployed
- previous commit: \`$PREV_REF\`
- pre-deploy backup: \`$RESTORE_BACKUP\`
\`\`\`
$(cat "$WORK/compare.txt")
\`\`\`"
