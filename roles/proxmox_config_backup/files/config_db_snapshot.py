"""Consistent read-only snapshot of the pmxcfs database.

Usage: config_db_snapshot.py SOURCE DEST (run by pve-config-backup.sh).
Opens SOURCE read-only, copies it with sqlite3's online backup API
(Connection.backup), and checks the copy with PRAGMA integrity_check.
Python is used here because it ships sqlite3 on every Proxmox node; the role
must not install the sqlite3 CLI.
"""
import sqlite3
import sys

source, dest = sys.argv[1], sys.argv[2]
src = sqlite3.connect(f"file:{source}?mode=ro", uri=True, timeout=20)
dst = sqlite3.connect(dest)
with dst:
    src.backup(dst)
src.close()
result = dst.execute("PRAGMA integrity_check").fetchone()[0]
dst.close()
print(f"integrity_check: {result}")
sys.exit(0 if result == "ok" else 1)
