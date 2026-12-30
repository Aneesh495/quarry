#!/usr/bin/env python3
"""Deterministic scoped source archive for the native ordered cursor."""
import hashlib
import io
from pathlib import Path
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[1]
FILES = (
    "LICENSE",
    "README.md",
    "docs/ORDERED_CURSOR_SOURCE.md",
    "include/quarry.h",
    "scripts/build_libquarry.t",
    "scripts/package-ordered-source.py",
    "src/c_api/quarry_c.t",
    "src/common/alloc.t",
    "src/common/bits.t",
    "src/common/c.t",
    "src/common/hash.t",
    "src/common/simd.t",
    "src/common/status.t",
    "src/common/timer.t",
    "src/compression/bitpack.t",
    "src/compression/codec.t",
    "src/compression/delta_for.t",
    "src/compression/dict.t",
    "src/compression/rle.t",
    "src/execution/context.t",
    "src/execution/morsel.t",
    "src/execution/pipeline.t",
    "src/execution/thread_pool.t",
    "src/io/arrow.t",
    "src/io/binary.t",
    "src/io/csv.t",
    "src/jit/builder.t",
    "src/jit/expr_compiler.t",
    "src/jit/kernel_cache.t",
    "src/jit/pipeline_compiler.t",
    "src/operators/aggregate.t",
    "src/operators/filter.t",
    "src/operators/hash_join.t",
    "src/operators/limit.t",
    "src/operators/order_key.t",
    "src/operators/project.t",
    "src/operators/scan.t",
    "src/operators/sort.t",
    "src/operators/vector_knn.t",
    "src/operators/window.t",
    "src/optimizer/logical_plan.t",
    "src/optimizer/physical_plan.t",
    "src/optimizer/planner.t",
    "src/optimizer/rules.t",
    "src/parser/ast.t",
    "src/parser/lexer.t",
    "src/parser/parser.t",
    "src/parser/token.t",
    "src/storage/catalog.t",
    "src/storage/chunk.t",
    "src/storage/column.t",
    "src/storage/null_mask.t",
    "src/storage/table.t",
    "src/types/type.t",
    "src/types/value.t",
    "src/types/vector.t",
    "src/vector/distance.t",
    "src/vector/hnsw.t",
    "src/vector/hybrid.t",
    "src/vector/ivf.t",
    "tests/test_optimizer.t",
    "tests/test_ordered_abi.c",
    "tests/test_parser.t",
    "tests/test_sort.t",
)

def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: package-ordered-source.py OUTPUT.tar")
    entries = {name: (ROOT / name).read_bytes() for name in FILES}
    entries["MANIFEST.sha256"] = "".join(
        f"{hashlib.sha256(data).hexdigest()}  {name}\n"
        for name, data in sorted(entries.items())
    ).encode("ascii")
    output = Path(sys.argv[1])
    with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data in sorted(entries.items()):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o644
            info.mtime = info.uid = info.gid = 0
            archive.addfile(info, io.BytesIO(data))
    print(f"ordered-source files={len(entries)} bytes={output.stat().st_size} sha256={hashlib.sha256(output.read_bytes()).hexdigest()}")

if __name__ == "__main__":
    main()
