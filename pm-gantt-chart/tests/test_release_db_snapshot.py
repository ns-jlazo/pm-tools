import importlib.util
import sqlite3
import tempfile
import unittest
from pathlib import Path

_SPEC = importlib.util.spec_from_file_location(
    "db_snapshot",
    Path(__file__).resolve().parent.parent / "scripts" / "release" / "db_snapshot.py",
)
db_snapshot = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(db_snapshot)


def snap(tables, integrity=("ok",)):
    return {
        "integrity": list(integrity),
        "tables": {n: {"rows": r, "columns": c} for n, (r, c) in tables.items()},
    }


class CompareTests(unittest.TestCase):
    def test_identical_passes(self):
        s = snap({"projects": (3, ["id", "name"])})
        self.assertEqual(db_snapshot.compare(s, s), [])

    def test_new_table_column_and_rows_allowed(self):
        before = snap({"projects": (3, ["id"])})
        after = snap({"projects": (4, ["id", "status"]), "releases": (3, ["id"])})
        self.assertEqual(db_snapshot.compare(before, after), [])

    def test_row_loss_fails(self):
        before = snap({"projects": (3, ["id"])})
        after = snap({"projects": (2, ["id"])})
        self.assertTrue(db_snapshot.compare(before, after))

    def test_missing_table_fails(self):
        before = snap({"projects": (3, ["id"]), "teams": (1, ["id"])})
        after = snap({"projects": (3, ["id"])})
        self.assertTrue(db_snapshot.compare(before, after))

    def test_lost_column_fails(self):
        before = snap({"projects": (3, ["id", "name"])})
        after = snap({"projects": (3, ["id"])})
        self.assertTrue(db_snapshot.compare(before, after))

    def test_renamed_table_allowed_but_not_with_row_loss(self):
        before = snap({"tasks": (5, ["id", "task_id"])})
        self.assertEqual(
            db_snapshot.compare(before, snap({"deliverables": (5, ["id", "x"])})), []
        )
        self.assertTrue(
            db_snapshot.compare(before, snap({"deliverables": (4, ["id"])}))
        )

    def test_bad_integrity_fails(self):
        s = snap({"projects": (1, ["id"])})
        self.assertTrue(db_snapshot.compare(s, snap({"projects": (1, ["id"])}, ["bad"])))

    def test_empty_before_fails(self):
        self.assertTrue(db_snapshot.compare(snap({}), snap({"projects": (1, ["id"])})))


class SnapshotTests(unittest.TestCase):
    def test_snapshot_counts_and_refuses_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.db"
            conn = sqlite3.connect(path)
            conn.execute("CREATE TABLE projects (id INTEGER, name TEXT)")
            conn.executemany("INSERT INTO projects VALUES (?, ?)", [(1, "a"), (2, "b")])
            conn.commit()
            conn.close()
            result = db_snapshot.snapshot(str(path))
            self.assertEqual(result["integrity"], ["ok"])
            self.assertEqual(result["tables"]["projects"]["rows"], 2)
            with self.assertRaises(SystemExit):
                db_snapshot.snapshot(str(Path(tmp) / "missing.db"))


if __name__ == "__main__":
    unittest.main()
