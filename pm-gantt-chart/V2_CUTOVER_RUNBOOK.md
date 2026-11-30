# PM Gantt Chart: V1 to V2 Cutover Runbook

Take the running V1 instance on the non-prod VM to V2 without losing data, and know exactly how to go back.

| | |
|---|---|
| **Audience** | Anyone with SSH access to the non-prod VM. No prior knowledge of the project is assumed. |
| **Access needed** | SSH to `pm-tools-01.iad0` via Teleport (`tsh login` first), push access to the git repo, `sudo` only for lingering and Teleport config. |
| **Time** | About 1 hour to build and validate V2 side by side (no downtime). About 15 minutes for the cutover itself (short write freeze). |
| **Downtime** | None until Phase 7. During Phase 7, V1 is stopped for a few minutes. |
| **Related** | [NON_PROD_VM_MIGRATION.md](NON_PROD_VM_MIGRATION.md) covers the systemd unit, lingering and Teleport. This runbook points to it rather than repeating it. |

## How to read this document

- Work top to bottom. Every step has the command, the **Expected** result, and an **If not, STOP** note. If a result differs from Expected, stop and read the note. Do not continue on a guess.
- Phases 1 to 6 never change V1. You can abandon the upgrade at any point before Phase 7 by stopping V2, and V1 keeps running untouched.
- Steps marked **⚠ IRREVERSIBLE** cannot be undone without the backup.

## Progress checklist

- [ ] Phase 1: Prepare the release (laptop)
- [ ] Phase 2: Pre-flight on the V1 VM (read-only)
- [ ] Phase 3: Install V2 side by side
- [ ] Phase 4: Trial migration on a copy of the data
- [ ] Phase 5: Smoke test V2 on port 8766
- [ ] Phase 6: Run V2 as a service
- [ ] **Phase 7: Cutover (point of no return for writes made in V2)**
- [ ] Phase 8: Rollback (only if needed)
- [ ] Phase 9: Post-cutover validation and cleanup

---

## Phase 0: Background you need

### What changes in V2

- New **Releases**: each workspace has releases, and deliverables and key dates belong to a release.
- **Jira labels** on deliverables, with a label-sync that counts unlinked stories.
- A project **status** (default `active`) and a **created at** timestamp.
- Navigation revamp and many UX changes.
- Dashboard eyebrow reads **PM TOOL V2**.
- No new Python dependencies. `requirements.txt` is unchanged.
- Two optional `.env` settings: `JIRA_LABEL_PROJECT_KEY` (defaults to `SNA`) and `JIRA_EPIC_START_FIELD`.

### The four facts that drive this runbook

1. **The database migrates itself when V2 starts.** On startup the app runs `_ensure_v2_schema` (`app/main.py`), which adds the new tables and columns and backfills data. It is idempotent, but there is **no downgrade**. Starting V2 against a database is a one-way door for that database file.
2. **V1 and V2 must never share a database file.** V1 still runs on a migrated DB, but the rows it writes have no release, so V2 never sees them, and V1 deletes leave orphan release rows. So V2 gets its own directory and its own copy of `pm_tool.db`.
3. **The DB path is relative to the working directory** (`sqlite:///./pm_tool.db`). If V2 starts from the wrong directory, it silently creates a fresh DB and seeds example data, so it looks like all your data vanished. Always check that the DB file exists in the V2 directory before starting.
4. **Anything written to V1 after you copy the DB is not in V2.** That is why Phase 4 is a trial run on a copy and Phase 7 repeats the copy after a write freeze.

### Variables

Set these at the top of every SSH session on the VM. All commands below use them.

```bash
export V1_DIR=/home/jlazo/workspace/pm-tools/pm-gantt-chart
export V2_DIR=/home/jlazo/workspace/pm-tools/pm-gantt-chart-v2
export V1_SVC=pm-gantt-chart.service
export V2_SVC=pm-gantt-chart-v2.service
export V1_PORT=8765
export V2_PORT=8766          # side by side; becomes 8765 at cutover
export BACKUP_DIR=/home/jlazo/backups/pm-gantt-chart
export RELEASE_TAG=v2.0.0
mkdir -p "$BACKUP_DIR"
```

| Variable | Meaning | Confirm before starting |
|---|---|---|
| `V1_DIR`, `V1_SVC`, `V1_PORT` | The running V1 app, its systemd user service and port | Run Phase 2 and check that they match what is really running |
| `V2_DIR`, `V2_SVC`, `V2_PORT` | The new V2 app, service and temporary port | Port 8766 must be free (Phase 3) |
| `BACKUP_DIR` | Where database backups are kept | Must exist and have free space |
| `RELEASE_TAG` | Git tag that V2 is deployed from | Created in Phase 1 |

---

## Phase 1: Prepare the release (on your laptop)

Goal: a tagged commit that the VM can check out. The VM must deploy a named version, not whatever is on a branch.

Repo: `git@github.com:ns-jlazo/pm-tools.git`, app in `pm-gantt-chart/`. V2 lives on branch `SNA-43294_add-user-feedback`.

### 1.1 Confirm the dashboard label

```bash
cd pm-tools/pm-gantt-chart
grep -n "PM TOOL V2\|PM Tool v1" static/app.js
```

**Expected:** exactly one line, `<div className="eyebrow">PM TOOL V2</div>`, and no `PM Tool v1`.
**If not, STOP:** the label change has not been applied. Edit the eyebrow in `DashboardView` in `static/app.js`.

### 1.2 Run the test suite

```bash
.venv/bin/python -m pytest tests -q
```

**Expected:** all tests pass (128 at the time of writing, including `tests/test_migration.py`).
**If not, STOP:** do not release a failing build.

### 1.3 Check what will be committed

```bash
git status --short
```

Resolve each untracked or modified file deliberately:

- `static/app.js-e` is a stray `sed` backup. **Delete it**, and do not commit it.
- `NAVIGATION_REVAMP_PLAN.md` is a planning doc. Commit it or leave it out, as you choose.
- `.DS_Store` files should not be committed.
- `pm_tool.db` and `.env` must never be committed. Check `.gitignore`.

### 1.4 Commit, push, merge, tag

```bash
git add static/app.js V2_CUTOVER_RUNBOOK.md   # plus anything else you decided to include
git commit -m "PM Tool V2: dashboard label and cutover runbook"
git push origin SNA-43294_add-user-feedback
```

Open a pull request into `main` on GitHub and merge it. At the time of writing, `origin/main` is well behind this branch, so the PR contains the whole V2 change set. Then tag the merge commit:

```bash
git checkout main && git pull
git tag -a "$RELEASE_TAG" -m "PM Tool V2"
git push origin "$RELEASE_TAG"
```

(Set `RELEASE_TAG` in your laptop shell too, or type `v2.0.0`.)

**Expected:** `git ls-remote --tags origin v2.0.0` lists the tag.
**If not, STOP:** the VM cannot fetch a tag that is not pushed.

---

## Phase 2: Pre-flight on the V1 VM (read-only)

Goal: record exactly what V1 looks like now, so you can prove nothing was lost afterwards. **Nothing here changes anything.**

```bash
ssh pm-tools-01.iad0
# then set the variables from Phase 0
```

### 2.1 Record the code V1 runs

```bash
cd "$V1_DIR"
git rev-parse HEAD
git status --short
```

Write down the commit hash. **Expected:** `git status` prints nothing.
**If not, STOP:** the VM has uncommitted edits that V2 would not contain. Find out what they are (`git diff`) and decide whether to bring them into the release or drop them, before going on.

### 2.2 Record service state

```bash
systemctl --user status "$V1_SVC" --no-pager
systemctl --user cat "$V1_SVC"
ss -ltnp | grep -E ":($V1_PORT|$V2_PORT)\b"
```

**Expected:** V1 `active (running)`, and only port `8765` listening. Confirm the `WorkingDirectory` in the unit matches `$V1_DIR`.
**If not, STOP:** if `$V2_PORT` is already in use, pick another free port and update the variable everywhere. If V1 is not running, find out why before touching anything.

### 2.3 Record the data baseline

```bash
cd "$V1_DIR"
sqlite3 pm_tool.db "PRAGMA integrity_check;"
sqlite3 pm_tool.db ".tables"
sqlite3 pm_tool.db "
select 'projects',count(*) from projects;
select 'deliverables',count(*) from deliverables;
select 'milestones',count(*) from milestones;
select 'teams',count(*) from teams;
select 'jira_issues',count(*) from jira_issues;"
curl -sf "http://127.0.0.1:$V1_PORT/api/health"
```

**Write these numbers down.** They are the baseline for Phase 4 and Phase 7.
**Expected:** `ok`, the tables `deliverables`, `milestones`, `projects`, `teams`, `jira_issues` and the link tables, and a healthy response.
**If not, STOP:** if the integrity check is not `ok`, V1's own database is damaged. Do not proceed. Take a copy first (`cp -a pm_tool.db "$BACKUP_DIR/pm_tool.damaged.$(date +%Y%m%d-%H%M%S).db"`) and get help.

Note: if V1 has been upgraded partway before, `.tables` may already include `releases`. That is fine. The migration is idempotent.

---

## Phase 3: Install V2 side by side

Goal: a complete V2 install in its own directory. V1 is not touched.

### 3.1 Get the code

```bash
mkdir -p "$(dirname "$V2_DIR")"
git clone git@github.com:ns-jlazo/pm-tools.git /home/jlazo/workspace/pm-tools-v2-clone
```

The repo contains `pm-gantt-chart/` as a subdirectory. Move it to the V2 location at the tag:

```bash
cd /home/jlazo/workspace/pm-tools-v2-clone
git checkout "$RELEASE_TAG"
cp -a pm-gantt-chart "$V2_DIR"
ls "$V2_DIR"
```

**Expected:** `app  requirements.txt  static  tests ...` and **no** `pm_tool.db` yet.
**If not, STOP:** if a `pm_tool.db` is present, the repo contains a database file. Delete the copy in `$V2_DIR`, and tell the maintainer, because the repo must not carry a database.

If your VM checkout of V1 is the repo root rather than the `pm-gantt-chart` subdirectory (see `systemctl --user cat` output in 2.2), adjust the paths to match, but keep the V2 directory separate.

### 3.2 Create the environment and install dependencies

```bash
cd "$V2_DIR"
python3 -m venv .venv
. .venv/bin/activate
python -m pip install --upgrade pip
python -m pip install -r requirements.txt
```

**Expected:** installs `fastapi`, `uvicorn`, `sqlalchemy`, `pydantic`, `python-multipart` and `requests` with no errors.
**If not, STOP:** a failed install usually means missing `python3-venv`. Run `sudo apt-get install -y python3-venv` and retry.

### 3.3 Run the tests on the VM

```bash
python -m pip install pytest
python -m pytest tests -q
```

**Expected:** all tests pass.
**If not, STOP:** the VM's Python differs from the one you tested with. Report the failing test.

### 3.4 Copy the configuration

```bash
cp -p "$V1_DIR/.env" "$V2_DIR/.env"
chmod 600 "$V2_DIR/.env"
```

`.env` holds Jira credentials: do not paste it into chat or tickets. Review it:

```bash
sed -E 's/(TOKEN|PASSWORD)=.*/\1=<hidden>/' "$V2_DIR/.env"
```

Optional new settings (add only if you need them; see `.env.example`):

- `JIRA_LABEL_PROJECT_KEY=SNA`: the Jira project that "By label" story search uses. Defaults to `SNA`.
- `JIRA_EPIC_START_FIELD=customfield_XXXXX`: the custom field holding an epic's start date. Without it the quarter filter uses the epic's due date, then the story's due date.

**Expected:** `JIRA_URL`, `JIRA_EMAIL` and `JIRA_API_TOKEN` are present, unless you intentionally want Jira disabled for non-prod.

---

## Phase 4: Trial migration on a copy of the data

Goal: prove that V2 can migrate real V1 data cleanly, before it matters. This repeats at cutover on fresher data.

### 4.1 Copy the V1 database safely

`sqlite3 .backup` makes a consistent copy even while V1 is running.

```bash
BK="$BACKUP_DIR/pm_tool.v1-trial.$(date +%Y%m%d-%H%M%S).db"
sqlite3 "$V1_DIR/pm_tool.db" ".backup '$BK'"
sqlite3 "$BK" "PRAGMA integrity_check;"
```

**Expected:** `ok`.
**If not, STOP:** the backup is not usable. Do not continue.

### 4.2 Put the copy in the V2 directory

```bash
cp "$BK" "$V2_DIR/pm_tool.db"
chmod 660 "$V2_DIR/pm_tool.db"
ls -l "$V2_DIR/pm_tool.db"
```

This is the file V2 will migrate. The original V1 database and the backup in `$BACKUP_DIR` are not modified.

### 4.3 Run the migration offline

Running it by hand, with the app stopped, lets you read the result before any server starts.

```bash
cd "$V2_DIR"
. .venv/bin/activate
python -I -c "import sys; sys.path.insert(0,'.'); from app.main import _ensure_v2_schema; _ensure_v2_schema(); print('migrated')"
```

**Expected:** `migrated`, no traceback.
**If not, STOP:** copy the full traceback. Delete `$V2_DIR/pm_tool.db` (it is only a copy), and get help. V1 is unaffected.

### 4.4 Verify the result

```bash
cd "$V2_DIR"
sqlite3 pm_tool.db "
select 'projects',count(*) from projects;
select 'releases',count(*) from releases;
select 'deliverables',count(*) from deliverables;
select 'deliverables w/o release',count(*) from deliverables where release_id is null;
select 'key dates w/o release',count(*) from project_key_dates where release_id is null;
select 'milestones',count(*) from milestones;
select 'projects w/o created_at',count(*) from projects where created_at is null;
select 'orphan releases',count(*) from releases where project_id not in (select id from projects);"
sqlite3 pm_tool.db "select status,count(*) from projects group by status;"
sqlite3 pm_tool.db "PRAGMA integrity_check;"
```

Check against the Phase 2 baseline:

| Check | Must be |
|---|---|
| `projects`, `deliverables`, `milestones` | Equal to the Phase 2.3 numbers |
| `releases` | At least one per project (a V1 database gives exactly one "Release 1" per project) |
| `deliverables w/o release`, `key dates w/o release` | `0` |
| `projects w/o created_at` | `0` |
| `orphan releases` | `0` |
| project `status` | `active` for every project |
| `integrity_check` | `ok` |

Confirm the new columns exist:

```bash
for t in projects deliverables project_key_dates releases; do
  echo "$t:"; sqlite3 pm_tool.db "PRAGMA table_info($t);" | cut -d'|' -f2 | tr '\n' ' '; echo
done
```

**Expected:**
- `projects` includes `created_at` and `status`.
- `deliverables` includes `jira_label`, `jira_label_project_key`, `jira_label_from`, `jira_label_to`, `release_id`.
- `project_key_dates` includes `release_id`.
- `releases` has `id project_id name description release_date status`.

**If not, STOP:** a count mismatch means data was lost or duplicated. Do not proceed to cutover. Keep `$BK` and the failing `pm_tool.db` for diagnosis.

---

## Phase 5: Smoke test V2 on port 8766

Goal: see V2 working against the migrated copy while V1 keeps serving users.

### 5.1 Confirm the database is in place

```bash
cd "$V2_DIR"
test -s pm_tool.db && echo "db present" || echo "DB MISSING"
```

**If it says `DB MISSING`, STOP.** Starting the app now would create and seed an empty database (fact 3).

### 5.2 Start V2 in the foreground

```bash
cd "$V2_DIR"
. .venv/bin/activate
python -m uvicorn app.main:app --host 0.0.0.0 --port "$V2_PORT"
```

Leave it running and open a **second** SSH session (set the variables again).

### 5.3 Check the endpoints

```bash
curl -sf "http://127.0.0.1:$V2_PORT/api/health"
curl -s  "http://127.0.0.1:$V2_PORT/api/projects" | python3 -m json.tool | head -40
curl -s  "http://127.0.0.1:$V2_PORT/static/app.js" | grep -o "PM TOOL V2"
curl -s  "http://127.0.0.1:$V2_PORT/api/jira/health"
curl -sf "http://127.0.0.1:$V1_PORT/api/health"
```

**Expected:**
- Health returns a healthy response.
- `/api/projects` lists your projects, each with `status`, `created_at` and `total_releases` (at least 1).
- The static file contains `PM TOOL V2`.
- `/api/jira/health` returns `"configured": true` and `"authenticated": true` when `.env` has valid Jira settings. `"configured": false` means the Jira variables are missing, which is fine only if Jira is intentionally off.
- **V1 on 8765 still answers.** This proves the two instances coexist.

**If not, STOP:** read the foreground console output for the error. A project count lower than the baseline, or `Atlas API Expansion` / `Phoenix Retail Refresh` example projects appearing when you have none, means V2 started on the wrong or an empty database.

### 5.4 Look at it in a browser

Use the interim tunnel from `NON_PROD_VM_MIGRATION.md` §7.5, because the VM is only reachable through Teleport:

```bash
# on your laptop
ssh -L 8766:localhost:8766 pm-tools-01.iad0
# browse http://localhost:8766
```

Check: the dashboard eyebrow says **PM TOOL V2**, your projects are present, a project opens, its releases are listed, the Gantt chart renders, and deliverables and milestones look as they do in V1 (compare side by side with `http://localhost:8765` via a second tunnel if you like).

### 5.5 Stop the foreground process

Press `Ctrl+C` in the first session. Then clean up the trial data so that Phase 7 starts from a clean slate:

```bash
rm -f "$V2_DIR/pm_tool.db"
```

(It is a throwaway copy. The backup is kept in `$BACKUP_DIR`.)

---

## Phase 6: Run V2 as a service

Goal: V2 survives logout and reboot, on port 8766, still alongside V1. Do this so stakeholders can try V2 before cutover.

### 6.1 Restore a trial database

```bash
BK="$BACKUP_DIR/pm_tool.v1-trial.$(date +%Y%m%d-%H%M%S).db"
sqlite3 "$V1_DIR/pm_tool.db" ".backup '$BK'"
sqlite3 "$BK" "PRAGMA integrity_check;"
cp "$BK" "$V2_DIR/pm_tool.db"
chmod 660 "$V2_DIR/pm_tool.db"
```

**Expected:** `ok`. The service migrates this copy on first start.

### 6.2 Create the unit

```bash
mkdir -p ~/.config/systemd/user
cat > ~/.config/systemd/user/$V2_SVC <<EOF
[Unit]
Description=PM Gantt Chart FastAPI UI - V2 (Non-Prod)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$V2_DIR
ExecStart=$V2_DIR/.venv/bin/python -m uvicorn app.main:app --host 0.0.0.0 --port $V2_PORT
Restart=on-failure
RestartSec=3
KillSignal=SIGINT
TimeoutStopSec=20
Environment=PYTHONUNBUFFERED=1
StandardOutput=journal
StandardError=journal
SyslogIdentifier=pm-gantt-chart-v2

[Install]
WantedBy=default.target
EOF
```

The `WorkingDirectory` line is the critical one (fact 3). The shell expands `$V2_DIR` and `$V2_PORT` when it writes the file; confirm with `systemctl --user cat "$V2_SVC"`.

### 6.3 Start it

```bash
systemctl --user daemon-reload
systemctl --user enable --now "$V2_SVC"
systemctl --user status "$V2_SVC" --no-pager
curl -sf "http://127.0.0.1:$V2_PORT/api/health"
journalctl --user -u "$V2_SVC" -n 50 --no-pager
```

**Expected:** `active (running)`, healthy response, no errors in the journal.
**If not, STOP:** see the Appendix troubleshooting table. V1 is unaffected.

### 6.4 Lingering and access

Lingering lets the user service run without a login session. Check it first:

```bash
loginctl show-user jlazo | grep Linger
```

If `Linger=no`, run `sudo loginctl enable-linger jlazo`.

To give coworkers a URL for UAT, register V2 as a second Teleport application by following `NON_PROD_VM_MIGRATION.md` §7.2 (back up `/etc/teleport.yaml` first and arm the auto-revert, because Teleport is the only way into this VM). Use a name such as `pm-gantt-chart-v2-nonprod` and `uri: http://127.0.0.1:8766`. The app has no authentication of its own, so do not expose it any other way.

At this point V1 and V2 both run. You can stop here for a UAT period and carry on with Phase 7 when stakeholders approve.

---

## Phase 7: Cutover

> **⚠ POINT OF NO RETURN for data written to V2.** After this phase, V2 is the live system. Rolling back to V1 (Phase 8) discards anything people entered in V2 after the cutover.

Do this in a quiet window. Allow about 15 minutes.

### 7.1 Announce the write freeze

Tell users: "PM Tool is read-only from HH:MM until about HH:MM. Do not edit." V1 has no read-only mode, so this is by agreement. Anything saved in V1 after step 7.3 is **not** carried over.

### 7.2 Run the pre-cutover gate

Do not start unless all of these are true:

- [ ] Phase 4 and Phase 5 passed on a recent copy.
- [ ] UAT feedback has been handled (if you ran UAT).
- [ ] `$RELEASE_TAG` in `$V2_DIR` is the one you intend to release: `git -C /home/jlazo/workspace/pm-tools-v2-clone describe --tags`.
- [ ] You have the Phase 8 steps open and understand them.

### 7.3 Stop V1 (this starts the downtime)

```bash
systemctl --user stop "$V1_SVC"
systemctl --user is-active "$V1_SVC"
```

**Expected:** `inactive`. V1 no longer writes to its DB.

### 7.4 Take the final backup

```bash
FINAL="$BACKUP_DIR/pm_tool.pre-v2.$(date +%Y%m%d-%H%M%S).db"
sqlite3 "$V1_DIR/pm_tool.db" ".backup '$FINAL'"
sqlite3 "$FINAL" "PRAGMA integrity_check;"
cp -p "$V1_DIR/.env" "$BACKUP_DIR/.env.pre-v2" && chmod 600 "$BACKUP_DIR/.env.pre-v2"
echo "$FINAL"
```

**Expected:** `ok`. **Keep `$FINAL` indefinitely.** It is your guaranteed way back.
**If not, STOP:** run `systemctl --user start "$V1_SVC"` to restore service, then investigate. Nothing has changed.

Record the final baseline counts (same query as Phase 2.3, run against `$FINAL`):

```bash
sqlite3 "$FINAL" "
select 'projects',count(*) from projects;
select 'deliverables',count(*) from deliverables;
select 'milestones',count(*) from milestones;"
```

### 7.5 Load the final data into V2 and migrate it

```bash
systemctl --user stop "$V2_SVC"
cp "$FINAL" "$V2_DIR/pm_tool.db"
chmod 660 "$V2_DIR/pm_tool.db"
cd "$V2_DIR" && . .venv/bin/activate
python -I -c "import sys; sys.path.insert(0,'.'); from app.main import _ensure_v2_schema; _ensure_v2_schema(); print('migrated')"
```

Repeat the **Phase 4.4 verification**, comparing counts against the 7.4 numbers.
**If anything fails, STOP and go to Phase 8 (the pre-switch rollback: simply restart V1).**

### 7.6 Move V2 onto the live port

V1 owns port 8765. Because V1 is stopped, give V2 the live port and stop V1 starting again:

```bash
systemctl --user disable "$V1_SVC"          # V1 will not come back on reboot
sed -i "s/--port $V2_PORT/--port $V1_PORT/" ~/.config/systemd/user/$V2_SVC
systemctl --user daemon-reload
systemctl --user restart "$V2_SVC"
```

Alternative if users reach the app through Teleport: leave V2 on 8766 and change the Teleport app `uri` to `http://127.0.0.1:8766` (see `NON_PROD_VM_MIGRATION.md` §7.2, with the same backup and auto-revert precautions). Pick one approach and note it for rollback.

### 7.7 Verify V2 is live

```bash
systemctl --user status "$V2_SVC" --no-pager
ss -ltnp | grep 8765
curl -sf http://127.0.0.1:8765/api/health
curl -s  http://127.0.0.1:8765/static/app.js | grep -o "PM TOOL V2"
curl -s  http://127.0.0.1:8765/api/projects | python3 -c "import sys,json; print(len(json.load(sys.stdin)),'projects')"
```

**Expected:** V2 active, listening on 8765, healthy, label present, and the project count equals the baseline.
**If not, STOP and go to Phase 8.**

Then open the real URL in a browser from your laptop (not through your own tunnel), confirming the **PM TOOL V2** dashboard and your data.

### 7.8 End the freeze

Tell users the tool is open and has changed. Share the what's-changed list from the Appendix.

V1's directory (`$V1_DIR`), its database and its unit file are left in place, stopped and disabled.

---

## Phase 8: Rollback

Choose the case that matches where you are.

### 8.A Before Phase 7 (V2 is only running side by side)

V1 was never changed. Just stop V2:

```bash
systemctl --user disable --now "$V2_SVC"
```

If Teleport was changed for UAT, restore it from the backup made in `NON_PROD_VM_MIGRATION.md` §7.2. Nothing else is needed.

### 8.B During Phase 7, before step 7.6 (V1 is stopped, V2 not yet live)

```bash
systemctl --user start "$V1_SVC"
curl -sf http://127.0.0.1:8765/api/health
```

V1's database is untouched, because V2 only worked on copies. End the freeze and investigate calmly.

### 8.C After step 7.6 (V2 is live and has been used)

> **⚠ Data entered in V2 after cutover is lost** on rollback, because V1 cannot read it correctly. Tell users, and decide whether the problem can be fixed forward instead.

```bash
systemctl --user stop "$V2_SVC"
systemctl --user disable "$V2_SVC"
systemctl --user enable --now "$V1_SVC"
curl -sf http://127.0.0.1:8765/api/health
sqlite3 "$V1_DIR/pm_tool.db" "select count(*) from projects;"
```

If you changed the Teleport `uri`, set it back to `http://127.0.0.1:8765`.

V1 still has its original database (the one stopped at step 7.3), so it comes back with all data as of the freeze. If you need the V2-era data, copy it out first: `cp "$V2_DIR/pm_tool.db" "$BACKUP_DIR/pm_tool.v2-rollback.$(date +%Y%m%d-%H%M%S).db"`.

Only if `$V1_DIR/pm_tool.db` itself is damaged: stop V1, replace it with `$FINAL` (`cp "$FINAL" "$V1_DIR/pm_tool.db"`), then start V1.

---

## Phase 9: Post-cutover validation and cleanup

### 9.1 Validate in the browser (about 10 minutes)

- [ ] Dashboard shows **PM TOOL V2** and all expected projects.
- [ ] Open a project: releases listed, a release date is present, deliverables sit under the right release.
- [ ] Gantt chart renders, and the downloadable image works.
- [ ] Milestones, key dates, dependencies and teams are intact.
- [ ] Jira: panel health is green (`/api/jira/health` shows `configured` and `authenticated`), existing Jira links still show, and a label-based search works.
- [ ] Make a small edit, then `systemctl --user restart "$V2_SVC"`, then reload the page. The edit persists.
- [ ] After a VM reboot (if you can schedule one), V2 comes up by itself.

### 9.2 Watch window (1 to 2 weeks)

- Check `journalctl --user -u "$V2_SVC" --since "1 day ago" --no-pager | grep -i error` occasionally.
- Take a scheduled backup of the V2 database:
  ```bash
  sqlite3 "$V2_DIR/pm_tool.db" ".backup '$BACKUP_DIR/pm_tool.v2.$(date +%Y%m%d).db'"
  ```
- Keep `$FINAL` and the stopped V1 directory for the whole window.

### 9.3 Cleanup (after the watch window, with agreement)

- Delete the V1 directory and unit file: `rm ~/.config/systemd/user/$V1_SVC`, then `systemctl --user daemon-reload`.
- Delete the V2 clone `/home/jlazo/workspace/pm-tools-v2-clone`, if you no longer need it.
- Keep `$FINAL` for as long as your retention rules require.
- Update `NON_PROD_VM_MIGRATION.md` if the directory or service name changed.

---

## Appendix A: Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Dashboard empty, or shows only the example projects `Atlas API Expansion` and `Phoenix Retail Refresh` | V2 started from the wrong directory and created a fresh DB | Stop the service. Check `WorkingDirectory` with `systemctl --user cat`. Find strays with `find /home/jlazo -name pm_tool.db -ls`. Restore the right DB into `$V2_DIR`, then start. |
| Service fails immediately | Port already in use, or a missing dependency | `ss -ltnp \| grep <port>`, `journalctl --user -u <svc> -n 100 --no-pager`. Stop the conflicting process or change `--port`. |
| `Address already in use` at cutover | V1 is still running | `systemctl --user stop "$V1_SVC"`; confirm with `ss -ltnp \| grep 8765`. |
| `/api/jira/health` shows `configured: false` | `.env` missing or incomplete in `$V2_DIR` | Check `$V2_DIR/.env`, then restart the service. |
| Jira shows an authentication error | Token expired or wrong for non-prod | Replace `JIRA_API_TOKEN`, then restart. |
| Works with `curl` on the VM but not in the browser | Access path (Teleport), not the app | See `NON_PROD_VM_MIGRATION.md` §7.1. Do not add firewall rules. |
| Migration traceback in Phase 4.3 | Unexpected V1 schema | Keep the traceback and the DB copy, do not proceed, and ask the maintainer. V1 is unaffected. |
| Counts differ after migration | Data lost, or V1 written to after the copy | In Phase 4, re-copy and retry. At cutover, STOP and use Phase 8. |

## Appendix B: Command cheatsheet

```bash
systemctl --user status|start|stop|restart <svc> --no-pager
journalctl --user -u <svc> -n 100 --no-pager
ss -ltnp | grep 8765
sqlite3 <db> "PRAGMA integrity_check;"
sqlite3 <old.db> ".backup '<new.db>'"
curl -sf http://127.0.0.1:<port>/api/health
```

## Appendix C: What changed in V2 (for user communication)

- Each workspace now has **Releases**. Existing data was grouped into one release per workspace named "Release 1", which keeps its original release date.
- Deliverables can carry a **Jira label**, and the tool can count unlinked stories per label.
- Workspaces have a **status**, and record when they were created.
- Navigation and many usability details changed. The dashboard is labelled **PM TOOL V2**.
- Existing projects, teams, deliverables, milestones, dependencies and Jira links carry over.
