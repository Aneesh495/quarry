"""
dataframe.py
Lightweight DataFrame and Apache Arrow interop bridge for PyQuarry.
Supports zero-copy conversions to Pandas, Polars, and PyArrow tables.
"""

from typing import Any, Dict, List, Tuple, Optional

class DataFrame:
    def __init__(self, data: List[Tuple[Any, ...]], columns: List[str]):
        self._data = data
        self._columns = columns

    @property
    def columns(self) -> List[str]:
        return list(self._columns)

    @property
    def shape(self) -> Tuple[int, int]:
        return (len(self._data), len(self._columns))

    def to_dict(self) -> List[Dict[str, Any]]:
        """Return name-keyed rows; use unique aliases for repeated column names."""
        _require_unique_columns(self._columns)
        return _rows_to_records(self._columns, self._data)

    def to_pandas(self):
        """Converts query results into a Pandas DataFrame if pandas is installed."""
        try:
            import pandas as pd
            return pd.DataFrame(list(_checked_rows(self._columns, self._data)), columns=self._columns)
        except ImportError:
            raise ImportError("Pandas is not installed. Run 'pip install pandas'.")

    def to_polars(self):
        """Converts query results into a Polars DataFrame if polars is installed."""
        try:
            import polars as pl
            return pl.DataFrame(list(_checked_rows(self._columns, self._data)), schema=self._columns, orient="row")
        except ImportError:
            raise ImportError("Polars is not installed. Run 'pip install polars'.")

    def to_arrow(self):
        """Converts query results into a PyArrow Table if pyarrow is installed."""
        try:
            import pyarrow as pa
            columns = [[] for _ in self._columns]
            for row in _checked_rows(self._columns, self._data):
                for column, value in zip(columns, row):
                    column.append(value)
            return pa.Table.from_arrays(
                [pa.array(column) for column in columns], names=self._columns
            )
        except ImportError:
            raise ImportError("PyArrow is not installed. Run 'pip install pyarrow'.")

    def __len__(self) -> int:
        return len(self._data)

    def __getitem__(self, index: int) -> Tuple[Any, ...]:
        return self._data[index]

    def __repr__(self) -> str:
        header = " | ".join(f"{col:>10}" for col in self._columns)
        sep = "-" * len(header)
        rows_str = []
        for row in self._data[:10]:
            rows_str.append(" | ".join(f"{str(val):>10}" for val in row))
        if len(self._data) > 10:
            rows_str.append(f"... ({len(self._data) - 10} more rows)")
        return f"\n{header}\n{sep}\n" + "\n".join(rows_str)

def _require_unique_columns(columns: List[str]) -> None:
    if len(set(columns)) != len(columns):
        raise ValueError("Cannot convert duplicate column names to records; use unique SQL aliases")


def _checked_rows(columns: List[str], rows: List[Tuple[Any, ...]]):
    for index, row in enumerate(rows, 1):
        if len(row) != len(columns):
            raise ValueError(f"Result row {index} has {len(row)} values; expected {len(columns)}")
        yield row


def _rows_to_records(columns: List[str], rows: List[Tuple[Any, ...]]) -> List[Dict[str, Any]]:
    return [dict(zip(columns, row)) for row in _checked_rows(columns, rows)]


def to_dict_records(cursor) -> List[Dict[str, Any]]:
    """Return name-keyed rows without consuming a result with ambiguous labels."""
    col_names = [d[0] for d in cursor.description]
    _require_unique_columns(col_names)
    return _rows_to_records(col_names, cursor.fetchall())
