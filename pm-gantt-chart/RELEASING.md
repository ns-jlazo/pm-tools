# Releasing pm-gantt-chart

Releases run from GitHub Actions (`.github/workflows/release-pm-gantt-chart.yml`) on a
repo-level self-hosted runner installed on the app VM. The database is SQLite
(`pm_tool.db`, gitignored, next to the code), so the release is built around not
losing it.

This assumes V2 is already live as `pm-gantt-chart.service`. The one-off V1 to V2 cutover
is in `V2_CUTOVER_RUNBOOK.md`.

## How to release
1. Bump `version=` in `FastAPI(...)` in `app/main.py` (the only version source) and merge to `main`.
2. Actions → "Release pm-gantt-chart" → Run workflow on `main`:
   - `version`: `v<same version>`
   - `dry_run`: leave **true** the first time. It validates, runs tests, and rehearses the migration on a copy of the live DB. It creates no tag and doesn't deploy.
3. Re-run with `dry_run: false`. After approval of the `production` environment it tags, creates the GitHub Release, and deploys.
   - `skip_deploy: true` stops after the tag and release.

## What protects the data
| Stage | Protection |
|---|---|
| rehearse-migration | Runs the new `_ensure_v2_schema()` twice on a `sqlite3 .backup` copy. Fails if any table or row disappears, or a column is lost. Refuses a missing or empty DB (which would trigger `drop_all`). |
| deploy | Online backup, stop the service, a second backup, migrate, start, health check, then row counts are re-compared. Backups go to `$BACKUP_DIR` (last 20 kept). |
| failure after stop | Automatic rollback: previous commit, DB restored from the post-stop backup, service restarted. |
| artifacts | Built from git only. `pm_tool.db` and `.env` are never in a release. |

`scripts/release/db_snapshot.py` has the table rename map (task → deliverable). If a future
migration renames or drops a table on purpose, update `RENAMES` there in the same PR.

## One-time setup
1. Repo → Settings → Environments → create `production`; add required reviewers.
2. Repo → Settings → Actions → Runners → New self-hosted runner. Install on the VM as `jlazo`
   with labels `self-hosted,linux,pm-gantt-chart`, and run it as a service.
3. `loginctl enable-linger jlazo` (so `systemctl --user` works from the runner).
4. The VM needs `sqlite3`, `python3` with `venv`, `git`, `curl`, `gh`.
5. Security: private repo only, no `pull_request` triggers, require approval for outside collaborators.
   The runner can read production data.

## Manual rollback / restore
```bash
systemctl --user stop pm-gantt-chart.service
cd /home/jlazo/workspace/pm-tools/pm-gantt-chart
git checkout --detach <previous-tag-or-sha> && .venv/bin/pip install -r requirements.txt
cp /home/jlazo/backups/pm-gantt-chart/<backup>.db pm_tool.db && rm -f pm_tool.db-wal pm_tool.db-shm
systemctl --user start pm-gantt-chart.service
curl -fsS localhost:8765/api/health
```
