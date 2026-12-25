"""
cursor.py
PEP 249 (Python Database API Specification v2.0) compliant cursor for Quarry.
Provides result iteration, batch fetching, and query execution metadata.
"""

from typing import Iterable, List, Tuple, Any, Optional

class Cursor:
    def __init__(self, db_handle: int, bindings: Any, on_close=None):
        self._db = db_handle
        self._bindings = bindings
        self._stmt = None
        self._closed = False
        self._on_close = on_close
        self.description = None
        self.rowcount = -1
        self.arraysize = 100

    def _ensure_open(self) -> None:
        if self._closed:
            raise RuntimeError("Quarry cursor is closed")

    def execute(self, sql: str, params: Optional[Tuple[Any, ...]] = None) -> "Cursor":
        """Executes a SQL statement, managing statement lifecycle and column metadata."""
        self._ensure_open()
        if params:
            raise NotImplementedError("Quarry SQL parameter binding is not supported")
        if self._stmt:
            self._bindings.lib.quarry_finalize(self._stmt)
            self._stmt = None
        self.description = None
        self.rowcount = -1

        sql_bytes = sql.encode("utf-8")
        stripped = sql.strip().upper()

        # Handle DDL statements directly via quarry_exec
        if any(stripped.startswith(kw) for kw in ("CREATE", "DROP", "ALTER", "INSERT", "COPY")):
            rc = self._bindings.lib.quarry_exec(self._db, sql_bytes)
            if rc != 0:
                raise RuntimeError(f"Quarry execution error (rc={rc})")
            self.description = None
            self.rowcount = 0
            return self

        stmt = self._bindings.lib.quarry_prepare(self._db, sql_bytes)
        if not stmt:
            raise RuntimeError(f"Quarry query preparation failed: {sql}")

        self._stmt = stmt
        col_count = self._bindings.lib.quarry_column_count(self._stmt)
        self.description = [(f"col_{i}", None, None, None, None, None, None) for i in range(col_count)]
        self.rowcount = -1
        return self

    def executemany(self, sql: str, seq_of_params: Iterable[Tuple[Any, ...]]) -> "Cursor":
        """Repeat an unparameterized statement; reject unsupported batch bindings."""
        self._ensure_open()
        # Validate rows as yielded: generators may reuse a mutable row.
        count = 0
        for params in seq_of_params:
            if params:
                raise NotImplementedError("Quarry SQL parameter binding is not supported")
            count += 1
        for _ in range(count):
            self.execute(sql)
        return self

    def fetchone(self) -> Optional[Tuple[Any, ...]]:
        """Fetches the next row of a query result set, returning a single tuple or None."""
        self._ensure_open()
        if not self._stmt or not self.description:
            return None

        rc = self._bindings.lib.quarry_step(self._stmt)
        if rc == 100:  # QUARRY_ROW
            col_count = len(self.description)
            row = []
            for i in range(col_count):
                if self._bindings.lib.quarry_column_is_null(self._stmt, i):
                    row.append(None)
                else:
                    val = self._bindings.lib.quarry_column_int64(self._stmt, i)
                    row.append(val)
            return tuple(row)
        elif rc == 101:  # QUARRY_DONE
            return None
        else:
            raise RuntimeError(f"Error during query step (rc={rc})")

    def fetchmany(self, size: Optional[int] = None) -> List[Tuple[Any, ...]]:
        """Fetches the next set of rows of a query result, returning a list of tuples."""
        self._ensure_open()
        if size is None:
            size = self.arraysize

        rows = []
        for _ in range(size):
            row = self.fetchone()
            if row is None:
                break
            rows.append(row)
        return rows

    def fetchall(self) -> List[Tuple[Any, ...]]:
        """Fetches all remaining rows of a query result set."""
        self._ensure_open()
        rows = []
        while True:
            row = self.fetchone()
            if row is None:
                break
            rows.append(row)
        return rows

    def close(self):
        """Closes the cursor and releases prepared statement resources."""
        if self._closed:
            return
        self._closed = True
        self.description = None
        self.rowcount = -1
        if self._stmt:
            self._bindings.lib.quarry_finalize(self._stmt)
            self._stmt = None
        if self._on_close is not None:
            on_close, self._on_close = self._on_close, None
            on_close(self)

    def __iter__(self):
        return self

    def __next__(self) -> Tuple[Any, ...]:
        row = self.fetchone()
        if row is None:
            raise StopIteration
        return row
