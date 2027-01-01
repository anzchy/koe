#!/usr/bin/env python3
"""Recompute the historical library schemas used by C8MigrationLadderTests.

Reads each version's table definitions from the commit that introduced it, runs
them in an in-memory SQLite and prints one SHA-256 per version, followed by the
checksum an upgraded library stores for that step. Read-only; it opens no library
and needs the full git history.
"""
import hashlib
import re
import sqlite3
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STORE = "apps/apple/KoeKit/Sources/KoeStore/"
VERSIONS = [
    ("c1.initial.v1", "44b84b7", "LibraryDatabase.swift"),
    ("c2.download-registration.v1", "6c37a76", "DownloadRegistrationHandoff.swift"),
    ("c5.retention-observations.v1", "b2f4bde", "RetentionObservationStorage.swift"),
    ("c4.task-journal.v1", "205ae23", "C4TaskJournalSchema.swift"),
]


def definitions(source):
    # No definition contains an inner semicolon. The migration ledger itself is
    # created with IF NOT EXISTS and is checked by its rows, not here.
    return re.findall(r"CREATE (?:TABLE|INDEX) (?!IF )[a-z0-9_]+[ (][^;]*;", source)


def stored_checksum(identifier, source):
    # A migration stores the SHA-256 of its exact text, indentation included.
    # Version 1 is created directly; the first upgrade stores its identifier's.
    if identifier.startswith("c1."):
        return hashlib.sha256(identifier.encode()).hexdigest()
    literals = []
    for match in re.finditer(r'"""\n(.*?)\n( *)"""|"(CREATE [^"\n]*)"', source, re.S):
        block, indent, line = match.groups()
        text = line or "\n".join(row.removeprefix(indent) for row in block.split("\n"))
        if text.startswith("CREATE "):
            literals.append(text)
    return hashlib.sha256("\n".join(literals).encode()).hexdigest()


def fingerprint(database):
    rows = database.execute(
        "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL"
        " AND name NOT LIKE 'sqlite_%' ORDER BY name").fetchall()
    text = "".join(name + "=" + re.sub(r"\s+", "", sql) + "\n" for name, sql in rows)
    return len(rows), hashlib.sha256(text.encode()).hexdigest()


def main():
    database, same = sqlite3.connect(":memory:"), True
    for identifier, commit, name in VERSIONS:
        old = subprocess.run(["git", "-C", str(ROOT), "show", commit + ":" + STORE + name],
                             check=True, capture_output=True, text=True).stdout
        found = definitions(old)
        unchanged = bool(found) and found == definitions((ROOT / STORE / name).read_text())
        same = same and unchanged
        for statement in found:
            database.execute(statement)
        count, digest = fingerprint(database)
        print(identifier, commit, "objects=%d" % count, "unchanged=%s" % str(unchanged).lower(), digest,
              stored_checksum(identifier, old))
    return 0 if same else 1


if __name__ == "__main__":
    raise SystemExit(main())
