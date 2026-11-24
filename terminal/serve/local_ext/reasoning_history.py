"""SQLite provenance store mapping translated reasoning display text back to exact English originals."""
from __future__ import annotations

import hashlib
import sqlite3
import threading
import time
from pathlib import Path


class ReasoningHistory:
    def __init__(self, path: Path):
        self.path = Path(path)
        self.lock = threading.Lock()
        self.conn = None
        self.closed = False

    @staticmethod
    def key(text: str) -> str:
        return hashlib.sha256(text.strip().encode("utf-8")).hexdigest()

    def _connection(self):
        if self.conn is None:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.conn = sqlite3.connect(self.path, timeout=5, check_same_thread=False)
            self.conn.execute("PRAGMA journal_mode=WAL")
            self.conn.execute(
                "CREATE TABLE IF NOT EXISTS originals "
                "(id INTEGER PRIMARY KEY, digest TEXT UNIQUE NOT NULL, original TEXT NOT NULL)"
            )
            for column in ("display TEXT", "t REAL"):
                try:
                    self.conn.execute(f"ALTER TABLE originals ADD COLUMN {column}")
                except sqlite3.OperationalError:
                    pass
        return self.conn

    def remember(self, original: str, display: str) -> None:
        if not original.strip() or original.strip() == display.strip():
            return
        with self.lock:
            if self.closed:
                return
            conn = self._connection()
            conn.execute(
                "INSERT OR REPLACE INTO originals (digest, original, display, t) VALUES (?, ?, ?, ?)",
                (self.key(display), original, display, time.time()),
            )
            conn.execute("DELETE FROM originals WHERE id NOT IN (SELECT id FROM originals ORDER BY id DESC LIMIT 1000)")
            conn.commit()

    def recent(self, n: int = 100) -> list[dict]:
        """Return newest translated segments as dicts for the embedded monitor."""
        with self.lock:
            if self.closed or not self.path.exists():
                return []
            try:
                rows = self._connection().execute(
                    "SELECT id, t, original, display FROM originals ORDER BY id DESC LIMIT ?",
                    (max(1, min(int(n), 1000)),),
                ).fetchall()
            except sqlite3.Error:
                return []
        return [{"id": i, "t": t, "original": o, "display": d} for i, t, o, d in rows]

    def restore(self, text: str) -> str:
        if not isinstance(text, str) or not self.path.exists():
            return text
        with self.lock:
            if self.closed:
                return text
            result = self._connection().execute(
                "SELECT original FROM originals WHERE digest = ?", (self.key(text),)
            ).fetchone()
            return result[0] if result else text

    def messages(self, messages: list[dict]) -> list[dict]:
        result = []
        for message in messages:
            if isinstance(message, dict) and message.get("role") == "assistant" and isinstance(
                message.get("reasoning_content"), str
            ):
                original = self.restore(message["reasoning_content"])
                if original != message["reasoning_content"]:
                    message = {**message, "reasoning_content": original}
            result.append(message)
        return result

    def close(self) -> None:
        with self.lock:
            self.closed = True
            if self.conn is not None:
                self.conn.close()
                self.conn = None
