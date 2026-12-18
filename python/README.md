# PyQuarry

PyQuarry provides Python connections, cursors and DataFrame exports for the
Quarry analytical database. Pandas, Polars and PyArrow integrations are
optional.

This wheel contains the Python SDK, not the native engine. To use it with a
database, build Quarry's shared library (`libquarry`) and follow the
[native-library and SDK setup](https://github.com/Aneesh495/quarry/blob/main/docs/PYTHON_SDK.md).
