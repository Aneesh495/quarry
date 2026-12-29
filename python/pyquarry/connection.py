import os
import sys
import ctypes
from typing import List, Tuple, Any, Optional
from pyquarry.cursor import Cursor

def _find_libquarry() -> str:
    configured = os.environ.get("PYQUARRY_LIBRARY")
    if configured is not None:
        if not os.path.isabs(configured):
            raise RuntimeError("PYQUARRY_LIBRARY must be an absolute path to libquarry")
        if not os.path.isfile(configured):
            raise RuntimeError(f"PYQUARRY_LIBRARY is not a file: {configured}")
        return configured

    # Look in ../../lib relative to this file
    base_dir = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    suffix = ".dylib" if sys.platform == "darwin" else ".so" if sys.platform.startswith("linux") else None
    if suffix is None:
        raise RuntimeError(f"Unsupported native Quarry platform: {sys.platform}; set PYQUARRY_LIBRARY explicitly")
    library_path = os.path.join(base_dir, "lib", "libquarry" + suffix)
    if os.path.isfile(library_path):
        return library_path
    raise RuntimeError(f"Could not locate libquarry shared library in {os.path.join(base_dir, 'lib')}; set PYQUARRY_LIBRARY to the absolute path of the built library")

class _QuarryBindings:
    def __init__(self):
        lib_path = _find_libquarry()
        self.lib = ctypes.CDLL(lib_path)

        # quarry_open(const char*) -> db*
        self.lib.quarry_open.argtypes = [ctypes.c_char_p]
        self.lib.quarry_open.restype = ctypes.c_void_p

        # quarry_close(db*)
        self.lib.quarry_close.argtypes = [ctypes.c_void_p]
        self.lib.quarry_close.restype = None

        # quarry_exec(db*, const char*) -> int
        self.lib.quarry_exec.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        self.lib.quarry_exec.restype = ctypes.c_int

        # quarry_prepare(db*, const char*) -> stmt*
        self.lib.quarry_prepare.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        self.lib.quarry_prepare.restype = ctypes.c_void_p

        # quarry_step(stmt*) -> int
        self.lib.quarry_step.argtypes = [ctypes.c_void_p]
        self.lib.quarry_step.restype = ctypes.c_int

        # quarry_column_count(stmt*) -> int
        self.lib.quarry_column_count.argtypes = [ctypes.c_void_p]
        self.lib.quarry_column_count.restype = ctypes.c_int

        # quarry_column_int64(stmt*, int) -> int64
        self.lib.quarry_column_int64.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.quarry_column_int64.restype = ctypes.c_int64

        # quarry_column_double(stmt*, int) -> double
        self.lib.quarry_column_double.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.quarry_column_double.restype = ctypes.c_double

        # quarry_column_text(stmt*, int) -> const char*
        self.lib.quarry_column_text.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.quarry_column_text.restype = ctypes.c_char_p

        # quarry_column_is_null(stmt*, int) -> int
        self.lib.quarry_column_is_null.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.quarry_column_is_null.restype = ctypes.c_int

        # quarry_finalize(stmt*)
        self.lib.quarry_finalize.argtypes = [ctypes.c_void_p]
        self.lib.quarry_finalize.restype = None

        # quarry_vector_knn
        self.lib.quarry_vector_knn.argtypes = [
            ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_float), ctypes.c_uint32, ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_float)
        ]
        self.lib.quarry_vector_knn.restype = ctypes.c_int

_BINDINGS = None
def _get_bindings() -> _QuarryBindings:
    global _BINDINGS
    if _BINDINGS is None:
        _BINDINGS = _QuarryBindings()
    return _BINDINGS

class Connection:
    def __init__(self, db_path: str = ":memory:"):
        self._bindings = _get_bindings()
        self._db = self._bindings.lib.quarry_open(db_path.encode("utf-8"))
        if not self._db:
            raise RuntimeError("Failed to open Quarry database instance")
        self._cursors = set()

    def _ensure_open(self) -> None:
        if not self._db:
            raise RuntimeError("Quarry connection is closed")

    def cursor(self) -> Cursor:
        self._ensure_open()
        cursor = Cursor(self._db, self._bindings, on_close=self._cursors.discard)
        self._cursors.add(cursor)
        return cursor

    def execute(self, sql: str) -> Cursor:
        cur = self.cursor()
        try:
            return cur.execute(sql)
        except BaseException:
            # The convenience API never returns this cursor on failure.
            cur.close()
            raise

    def vector_search(self, table: str, col_idx: int, query_vec: List[float], k: int) -> List[Tuple[int, float]]:
        self._ensure_open()
        dim = len(query_vec)
        q_arr = (ctypes.c_float * dim)(*query_vec)
        out_ids = (ctypes.c_uint32 * k)()
        out_dists = (ctypes.c_float * k)()

        rc = self._bindings.lib.quarry_vector_knn(
            self._db, table.encode("utf-8"), col_idx,
            q_arr, dim, k, out_ids, out_dists
        )
        if rc < 0:
            raise RuntimeError("Vector search failed")

        results = []
        for i in range(rc):
            results.append((int(out_ids[i]), float(out_dists[i])))
        return results

    def close(self):
        if self._db:
            # Statements belong to this connection and must retire first.
            for cursor in tuple(self._cursors):
                cursor.close()
            self._bindings.lib.quarry_close(self._db)
            self._db = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

def connect(database: str = ":memory:") -> Connection:
    return Connection(database)
