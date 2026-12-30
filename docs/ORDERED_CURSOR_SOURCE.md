# Native ordered cursor source kit

This scoped source archive contains the Terra implementation of direct scalar
ordered statements, its parser, logical planner, shared-library entry points,
and independent synthetic acceptance. It is not a packaged HTTP server,
a complete database distribution, a general SQL planner, or an external sort.

On Linux with Terra 1.2.2, clang, Python 3, and the platform C development
libraries installed, build and verify from the extracted directory:

```sh
sha256sum -c MANIFEST.sha256
mkdir -p lib
terra scripts/build_libquarry.t
terra tests/test_parser.t
terra tests/test_optimizer.t
terra tests/test_sort.t
clang -O2 -Iinclude tests/test_ordered_abi.c -Llib -lquarry -o ordered-abi
LD_LIBRARY_PATH="$PWD/lib" ./ordered-abi
```

The native suite checks populated selected chunks, exact typed keys, stable
complete peers, empty chunks, independent cursors, and an independent literal
oracle for 4,101 rows across three real morsels. The linked C check covers
the exported empty-cursor and malformed-query boundary. It does not claim a
populated C-client fixture because row insertion is not currently an exported
C entry point. The older unordered scan path, unsupported ordered joins,
filters, aggregates, computed keys, and external sorting are outside scope.

Recreate the same source archive without relying on Git or timestamps:

```sh
python3 scripts/package-ordered-source.py /tmp/quarry-ordered-source.tar
```

The CI gate compares two independently produced archives, checks all hashes
after extraction, builds the library and executes the tests outside the checkout,
and recreates the archive from the relocated source.
