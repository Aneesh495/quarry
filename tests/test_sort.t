-- Test suite for Quarry physical sort and window operators

local C = require("src.common.c").C
local types = require("src.types.type")
local chunk = require("src.storage/chunk")
local sort = require("src.operators/sort")
local win = require("src.operators/window")

local DataChunk = chunk.DataChunk

terra run_sort_tests() : int
    C.printf("=== Running Quarry Sort and Window Tests ===\n")

    -- Setup chunk with unsorted integers: 50, 10, 40, 20, 30
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0] = types.make_type(types.INT64, 0)
    dt[1] = types.make_type(types.INT64, 0) -- window column
    c:init(2, &(dt[0]), 16)

    c.columns[0]:set_i64(0, 50)
    c.columns[0]:set_i64(1, 10)
    c.columns[0]:set_i64(2, 40)
    c.columns[0]:set_i64(3, 20)
    c.columns[0]:set_i64(4, 30)
    c.num_rows = 5

    -- Test 1: Ascending Sort
    var s_asc : sort.PhysicalSort
    s_asc:init(16, 0, true)
    s_asc:sink(&c)
    s_asc:execute_sort()
    s_asc:emit_selection(&c)

    if c.num_rows ~= 5 or not c.has_selection then
        C.printf("FAIL: sort selection not set\n")
        return 1
    end

    var expected_asc : int64[5]
    expected_asc[0] = 10; expected_asc[1] = 20; expected_asc[2] = 30; expected_asc[3] = 40; expected_asc[4] = 50
    for i = 0, 5 do
        var phys_idx = c:get_row_index(i)
        if c.columns[0]:get_i64(phys_idx) ~= expected_asc[i] then
            C.printf("FAIL: ascending sort mismatch at %u\n", i)
            return 1
        end
    end
    C.printf("PASS: PhysicalSort ascending order with selection vector indexing\n")

    -- Test 2: Window ROW_NUMBER() on sorted chunk
    var w_row : win.PhysicalWindow
    w_row:init(win.WIN_ROW_NUMBER, 0)
    w_row:execute(&c, 1)

    for i = 0, 5 do
        var phys_idx = c:get_row_index(i)
        if c.columns[1]:get_i64(phys_idx) ~= [int64](i + 1) then
            C.printf("FAIL: ROW_NUMBER mismatch at %u\n", i)
            return 1
        end
    end
    C.printf("PASS: PhysicalWindow ROW_NUMBER() over ordered stream\n")

    c:destroy()
    s_asc:destroy()

    C.printf("=== ALL SORT AND WINDOW TESTS PASSED (2/2) ===\n")
    return 0
end

-- The source selection is intentionally reversed. Equal keys must retain
-- that logical input order, not be sorted by physical index.
local terra check_merge_case(n: uint32, asc: bool, pattern: uint32): bool
    var c : DataChunk
    var dt : types.DataType[1]
    dt[0] = types.make_type(types.INT64, 0)
    c:init(1, &(dt[0]), 4097)
    var selection : uint32[4097]
    var seen : bool[4097]
    for i = 0, n do
        var k = [int64](i)
        if pattern == 1 then k = [int64](i % 17) - 8 end
        if pattern == 2 then k = 5 end
        c.columns[0]:set_i64(i, k)
        selection[i] = n - i - 1
        seen[i] = false
    end
    c:set_selection(&(selection[0]), n)

    var op : sort.PhysicalSort
    op:init(4097, 0, asc)
    op:sink(&c)
    op:execute_sort()
    op:emit_selection(&c)
    var ok = c.num_rows == n and c.has_selection
    var last_index : uint32 = 0
    var last_key : int64 = 0
    for i = 0, n do
        var index = c:get_row_index(i)
        if index >= n then
            ok = false
            break
        end
        if seen[index] then ok = false end
        seen[index] = true
        var key = c.columns[0]:get_i64(index)
        if i > 0 then
            if asc and last_key > key then ok = false end
            if not asc and last_key < key then ok = false end
            if last_key == key and last_index < index then ok = false end
        end
        last_key = key
        last_index = index
    end
    -- Check the actual native comparison count against n ceil(log2(n)).
    var levels : uint64 = 0
    var width : uint64 = 1
    while width < [uint64](n) do
        levels = levels + 1
        width = width * 2
    end
    if op.comparison_count > [uint64](n) * levels then ok = false end
    if n > 1 and op.comparison_count == 0 then ok = false end
    if n == 4097 and asc and pattern == 0 then
        C.printf("Reverse input, 4097 rows: %llu merge key comparisons\n", op.comparison_count)
    end
    op:destroy()
    c:destroy()
    return ok
end

local code = run_sort_tests()
if code ~= 0 then
    os.exit(1)
end

for _, n in ipairs({0, 1, 2, 3, 15, 16, 17, 63, 64, 65, 2047, 2048, 2049, 4097}) do
    for _, asc in ipairs({true, false}) do
        for pattern = 0, 2 do
            assert(check_merge_case(n, asc, pattern),
                "stable merge failure: n=" .. n .. " asc=" .. tostring(asc) .. " pattern=" .. pattern)
        end
    end
end
print("PASS: 84 native stable merge cases, including reverse selection, duplicate keys, odd runs and bounded comparison count")

-- Each null is a peer of every other null regardless of stale payload.
-- The zero-key peer group crosses a chunk boundary, as can happen when
-- a sorted stream is sliced into morsels before window evaluation.
local terra check_window_peers(fn: int32, payload_a: int64, payload_b: int64): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0] = types.make_type(types.INT64, 0)
    dt[1] = types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 8)
    var select_rows : uint32[3]
    select_rows[0] = 6; select_rows[1] = 1; select_rows[2] = 4
    var w : win.PhysicalWindow
    w:init(fn, 0)
    var expected : int64[6]
    if fn == win.WIN_RANK then
        expected[0]=1; expected[1]=1; expected[2]=3
        expected[3]=3; expected[4]=5; expected[5]=5
    elseif fn == win.WIN_DENSE_RANK then
        expected[0]=1; expected[1]=1; expected[2]=2
        expected[3]=2; expected[4]=3; expected[5]=3
    else
        for i = 0, 6 do expected[i] = [int64](i+1) end
    end

    c.columns[0]:set_i64(6, -2)
    c.columns[0]:set_i64(1, -2)
    c.columns[0]:set_i64(4, 0)
    c:set_selection(&(select_rows[0]), 3)
    w:execute(&c, 1)
    var ok = true
    for i = 0, 3 do
        if c.columns[1]:get_i64(select_rows[i]) ~= expected[i] then ok = false end
    end
    c:reset()
    c.columns[0]:set_i64(6, 0)
    c.columns[0]:set_i64(1, payload_a)
    c.columns[0]:set_null(1)
    c.columns[0]:set_i64(4, payload_b)
    c.columns[0]:set_null(4)
    c:set_selection(&(select_rows[0]), 3)
    w:execute(&c, 1)
    for i = 0, 3 do
        if c.columns[1]:get_i64(select_rows[i]) ~= expected[i+3] then ok = false end
    end
    c:destroy()
    return ok
end

for _, payloads in ipairs({{7,9}, {0,0}, {0,7}, {-2,-2}}) do
    assert(check_window_peers(win.WIN_ROW_NUMBER, payloads[1], payloads[2]), "ROW_NUMBER across selected chunks failed")
    assert(check_window_peers(win.WIN_RANK, payloads[1], payloads[2]), "RANK null peers across selected chunks failed")
    assert(check_window_peers(win.WIN_DENSE_RANK, payloads[1], payloads[2]), "DENSE_RANK null peers across selected chunks failed")
end

-- NULLS FIRST order, with zero stored below the null bitmap and
-- a genuine zero starting the next chunk. The null/valid boundary
-- must split peer groups despite identical underlying values.
local terra check_null_first(fn: int32): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0] = types.make_type(types.INT64, 0)
    dt[1] = types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 4)
    var w : win.PhysicalWindow
    w:init(fn, 0)
    c.columns[0]:set_i64(0, 0)
    c.columns[0]:set_null(0)
    c.columns[0]:set_i64(1, 7)
    c.columns[0]:set_null(1)
    c.num_rows = 2
    w:execute(&c, 1)
    var ok = c.columns[1]:get_i64(0) == 1
    if fn == win.WIN_ROW_NUMBER then
        ok = ok and c.columns[1]:get_i64(1) == 2
    else
        ok = ok and c.columns[1]:get_i64(1) == 1
    end
    c:reset()
    c.columns[0]:set_i64(0, 0)
    c.columns[0]:set_i64(1, 0)
    c.num_rows = 2
    w:execute(&c, 1)
    if fn == win.WIN_ROW_NUMBER then
        ok = ok and c.columns[1]:get_i64(0) == 3 and c.columns[1]:get_i64(1) == 4
    elseif fn == win.WIN_RANK then
        ok = ok and c.columns[1]:get_i64(0) == 3 and c.columns[1]:get_i64(1) == 3
    else
        ok = ok and c.columns[1]:get_i64(0) == 2 and c.columns[1]:get_i64(1) == 2
    end
    c:destroy()
    return ok
end
for _, fn in ipairs({win.WIN_ROW_NUMBER, win.WIN_RANK, win.WIN_DENSE_RANK}) do
    assert(check_null_first(fn), "NULLS FIRST peer-state failure")
end
print("PASS: 15 native window cases across selected chunks and NULLS FIRST/LAST streams")

-- NULLS LAST is independent of sort direction and the stale bytes below
-- the validity bitmap. Reversed selection makes NULL tie stability visible.
local terra check_null_sort(asc: bool, first: bool, insertion: bool): bool
    var c : DataChunk
    var dt : types.DataType[1]
    dt[0] = types.make_type(types.INT64, 0)
    c:init(1, &(dt[0]), 8)
    c.columns[0]:set_i64(0, -99); c.columns[0]:set_null(0)
    c.columns[0]:set_i64(1, 0)
    c.columns[0]:set_i64(2, 100); c.columns[0]:set_null(2)
    c.columns[0]:set_i64(3, -2)
    c.columns[0]:set_i64(4, 0); c.columns[0]:set_null(4)
    c.columns[0]:set_i64(5, 8)
    var sel : uint32[6]
    for i = 0, 6 do sel[i] = 5 - i end
    c:set_selection(&(sel[0]), 6)
    var op : sort.PhysicalSort
    op:init(8, 0, asc)
    if first then op:set_nulls_first(true) end
    op:sink(&c)
    if insertion then op:insertion_sort(0, 5) else op:execute_sort() end
    op:emit_selection(&c)
    var expected : uint32[6]
    var valid_start : uint32 = 0
    var null_start : uint32 = 3
    if first then valid_start = 3; null_start = 0 end
    if asc then
        expected[valid_start] = 3; expected[valid_start + 1] = 1; expected[valid_start + 2] = 5
    else
        expected[valid_start] = 5; expected[valid_start + 1] = 1; expected[valid_start + 2] = 3
    end
    expected[null_start] = 4; expected[null_start + 1] = 2; expected[null_start + 2] = 0
    var ok = c.num_rows == 6
    for i = 0, 6 do
        if c:get_row_index(i) ~= expected[i] then ok = false end
    end
    op:destroy()
    c:destroy()
    return ok
end

for _, asc in ipairs({true, false}) do
    for _, first in ipairs({true, false}) do
        for _, insertion in ipairs({true, false}) do
            assert(check_null_sort(asc, first, insertion),
                "semantic NULL ordering failed: asc=" .. tostring(asc) .. " first=" .. tostring(first) ..
                " insertion=" .. tostring(insertion))
        end
    end
end
print("PASS: eight native NULL order cases preserve selection order in merge and insertion paths")

-- Fractional keys must not be truncated into integer peer groups.
local terra check_fractional_sort(asc: bool, tid: int32, insertion: bool): bool
    var c : DataChunk
    var dt : types.DataType[1]
    dt[0] = types.make_type(tid, 0)
    c:init(1, &(dt[0]), 8)
    var values : double[6]
    values[0]=1.2; values[1]=-1.7; values[2]=1.1
    values[3]=-1.1; values[4]=0.0; values[5]=1.2
    for i = 0, 6 do
        if tid == types.FLOAT then c.columns[0]:set_f32(i, [float](values[i]))
        else c.columns[0]:set_f64(i, values[i]) end
    end
    var selection : uint32[6]
    for i = 0, 6 do selection[i] = 5 - i end
    c:set_selection(&(selection[0]), 6)
    var op : sort.PhysicalSort
    op:init(8, 0, asc)
    op:sink(&c)
    if insertion then op:insertion_sort(0, 5) else op:execute_sort() end
    op:emit_selection(&c)
    var expected : uint32[6]
    if asc then
        expected[0]=1; expected[1]=3; expected[2]=4; expected[3]=2; expected[4]=5; expected[5]=0
    else
        expected[0]=5; expected[1]=0; expected[2]=2; expected[3]=4; expected[4]=3; expected[5]=1
    end
    var ok = c.num_rows == 6
    for i = 0, 6 do
        if c:get_row_index(i) ~= expected[i] then ok = false end
    end
    op:destroy()
    c:destroy()
    return ok
end

local terra check_fractional_window(fn: int32, tid: int32): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0] = types.make_type(tid, 0)
    dt[1] = types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 8)
    var vals : double[4]
    vals[0]=1.1; vals[1]=1.9; vals[2]=1.9; vals[3]=2.0
    for i = 0, 4 do
        if tid == types.FLOAT then c.columns[0]:set_f32(i, [float](vals[i]))
        else c.columns[0]:set_f64(i, vals[i]) end
    end
    c.num_rows = 4
    var w : win.PhysicalWindow
    w:init(fn, 0)
    w:execute(&c, 1)
    var expected : int64[4]
    expected[0]=1; expected[1]=2; expected[2]=2
    if fn == win.WIN_RANK then expected[3]=4 else expected[3]=3 end
    var ok = true
    for i = 0, 4 do
        if c.columns[1]:get_i64(i) ~= expected[i] then ok = false end
    end
    c:destroy()
    return ok
end


for _, tid in ipairs({types.FLOAT, types.DOUBLE}) do
    for _, asc in ipairs({true, false}) do
        for _, insertion in ipairs({true, false}) do
            assert(check_fractional_sort(asc, tid, insertion), "fractional native sort mismatch")
        end
    end
    assert(check_fractional_window(win.WIN_RANK, tid), "fractional native rank mismatch")
    assert(check_fractional_window(win.WIN_DENSE_RANK, tid), "fractional native dense rank mismatch")
end

-- Test non-finite floating order and signed zero equality in the physical
-- sort rather than depending on the implementation's comparator directly.
local terra check_special_sort(asc: bool, first: bool, tid: int32): bool
    var c : DataChunk
    var dt : types.DataType[1]
    dt[0] = types.make_type(tid, 0)
    c:init(1, &(dt[0]), 8)
    var zero : double = 0.0
    var nan = zero / zero
    var inf = 1.0 / zero
    var values : double[8]
    values[0]=nan; values[1]=-inf; values[2]=-zero; values[3]=zero
    values[4]=inf; values[5]=nan; values[6]=99.0; values[7]=-1.0
    var selection : uint32[8]
    for i = 0, 8 do
        if tid == types.FLOAT then c.columns[0]:set_f32(i, [float](values[i]))
        else c.columns[0]:set_f64(i, values[i]) end
        selection[i] = 7 - i
    end
    c.columns[0]:set_null(6)
    c:set_selection(&(selection[0]), 8)
    var op : sort.PhysicalSort
    op:init(8, 0, asc)
    op:set_nulls_first(first)
    op:sink(&c)
    op:execute_sort()
    op:emit_selection(&c)

    var expected : uint32[8]
    var start : uint32 = 0
    var null_index : uint32 = 7
    if first then start = 1; null_index = 0 end
    if asc then
        expected[start]=1; expected[start+1]=7; expected[start+2]=3
        expected[start+3]=2; expected[start+4]=4
    else
        expected[start]=4; expected[start+1]=3; expected[start+2]=2
        expected[start+3]=7; expected[start+4]=1
    end
    expected[start+5]=5; expected[start+6]=0
    expected[null_index]=6
    var ok = c.num_rows == 8
    for i = 0, 8 do
        if c:get_row_index(i) ~= expected[i] then ok = false end
    end
    op:destroy()
    c:destroy()
    return ok
end

local terra check_special_window(fn: int32, tid: int32): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0] = types.make_type(tid, 0)
    dt[1] = types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 4)
    var zero : double = 0.0
    var nan = zero / zero
    var inf = 1.0 / zero
    var first : double[4]
    first[0]=-inf; first[1]=-zero; first[2]=zero; first[3]=inf
    var second : double[4]
    second[0]=nan; second[1]=nan; second[2]=9.0; second[3]=-9.0
    var expected : int64[8]
    expected[0]=1; expected[1]=2; expected[2]=2
    if fn == win.WIN_RANK then
        expected[3]=4; expected[4]=5; expected[5]=5; expected[6]=7; expected[7]=7
    else
        expected[3]=3; expected[4]=4; expected[5]=4; expected[6]=5; expected[7]=5
    end
    var w : win.PhysicalWindow
    w:init(fn, 0)
    var ok = true
    for i = 0, 4 do
        if tid == types.FLOAT then c.columns[0]:set_f32(i, [float](first[i]))
        else c.columns[0]:set_f64(i, first[i]) end
    end
    c.num_rows=4; w:execute(&c, 1)
    for i = 0, 4 do
        if c.columns[1]:get_i64(i) ~= expected[i] then ok=false end
    end
    c:reset()
    for i = 0, 4 do
        if tid == types.FLOAT then c.columns[0]:set_f32(i, [float](second[i]))
        else c.columns[0]:set_f64(i, second[i]) end
    end
    c.columns[0]:set_null(2); c.columns[0]:set_null(3)
    c.num_rows=4; w:execute(&c, 1)
    for i = 0, 4 do
        if c.columns[1]:get_i64(i) ~= expected[i+4] then ok=false end
    end
    c:destroy()
    return ok
end

for _, tid in ipairs({types.FLOAT, types.DOUBLE}) do
    for _, asc in ipairs({true, false}) do
        for _, first in ipairs({true, false}) do
            assert(check_special_sort(asc, first, tid), "floating special-value ordering mismatch")
        end
    end
    assert(check_special_window(win.WIN_RANK, tid), "floating special-value rank mismatch")
    assert(check_special_window(win.WIN_DENSE_RANK, tid), "floating special-value dense rank mismatch")
end

-- Adjacent integers above the binary64 exact-integer range must stay
-- distinct; typed floating support must not turn integer sort into f64 sort.
local terra check_large_integer_order(): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0]=types.make_type(types.INT64, 0)
    dt[1]=types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 8)
    var base : int64 = 9007199254740992LL
    c.columns[0]:set_i64(0, base+1)
    c.columns[0]:set_i64(1, base)
    c.columns[0]:set_i64(2, base+2)
    c.num_rows=3
    var op : sort.PhysicalSort
    op:init(8, 0, true); op:sink(&c); op:execute_sort(); op:emit_selection(&c)
    var w : win.PhysicalWindow
    w:init(win.WIN_RANK, 0); w:execute(&c, 1)
    var ok = c:get_row_index(0)==1 and c:get_row_index(1)==0 and c:get_row_index(2)==2 and
        c.columns[1]:get_i64(1)==1 and c.columns[1]:get_i64(0)==2 and c.columns[1]:get_i64(2)==3
    op:destroy(); c:destroy()
    return ok
end
assert(check_large_integer_order(), "signed integer precision above 2^53 was lost")
print("PASS: 25 typed native sort and window cases including fractional keys, NaN peers, nulls, infinities, signed zero and exact integers")


-- Stream groups 10,20,NULL over three selected chunks. Both the 20 group
-- and the NULL group cross a chunk boundary. Null partition payloads differ.
local terra check_partitioned_window(fn: int32, tid: int32): bool
    var c : DataChunk
    var dt : types.DataType[3]
    dt[0]=types.make_type(tid, 0)
    dt[1]=types.make_type(types.INT64, 0)
    dt[2]=types.make_type(types.INT64, 0)
    c:init(3, &(dt[0]), 8)

    var w : win.PhysicalWindow
    w:init_partitioned(fn, 1, 0)
    var selection : uint32[3]
    selection[0]=5; selection[1]=1; selection[2]=7
    var partition : int64[9]
    partition[0]=10; partition[1]=10; partition[2]=20
    partition[3]=20; partition[4]=20; partition[5]=99
    partition[6]=77; partition[7]=10; partition[8]=20
    var values : int64[9]
    values[0]=1; values[1]=1; values[2]=1
    values[3]=1; values[4]=2; values[5]=5
    values[6]=5; values[7]=6; values[8]=7
    var expected : int64[9]
    if fn == win.WIN_ROW_NUMBER then
        expected[0]=1; expected[1]=2; expected[2]=1
        expected[3]=2; expected[4]=3; expected[5]=1
        expected[6]=2; expected[7]=3; expected[8]=4
    elseif fn == win.WIN_RANK then
        expected[0]=1; expected[1]=1; expected[2]=1
        expected[3]=1; expected[4]=3; expected[5]=1
        expected[6]=1; expected[7]=3; expected[8]=4
    else
        expected[0]=1; expected[1]=1; expected[2]=1
        expected[3]=1; expected[4]=2; expected[5]=1
        expected[6]=1; expected[7]=2; expected[8]=3
    end
    var ok=true
    for block_idx = 0, 3 do
        c:reset()
        -- An empty morsel cannot reset the window state.
        w:execute(&c, 2)
        for i = 0, 3 do
            var logical = block_idx * 3 + i
            var physical = selection[i]
            if tid == types.DOUBLE then
                -- Distinct fractional partition keys would alias if truncated.
                c.columns[0]:set_f64(physical, 1.0 + [double](partition[logical]) / 100.0)
            else
                c.columns[0]:set_i64(physical, partition[logical])
            end
            if logical >= 5 then c.columns[0]:set_null(physical) end
            c.columns[1]:set_i64(physical, values[logical])
        end
        c:set_selection(&(selection[0]), 3)
        w:execute(&c, 2)
        for i = 0, 3 do
            if c.columns[2]:get_i64(selection[i]) ~= expected[block_idx*3+i] then ok=false end
        end
    end
    c:destroy()
    return ok
end

for _, tid in ipairs({types.INT64, types.DOUBLE}) do
    for _, fn in ipairs({win.WIN_ROW_NUMBER, win.WIN_RANK, win.WIN_DENSE_RANK}) do
        assert(check_partitioned_window(fn, tid),
            "partitioned native windows failed across selected chunks, tid=" .. tid .. " fn=" .. fn)
    end
end
print("PASS: six native partitioned-window cases over grouped selected chunks, fractional and NULL partition keys")


-- The UINT64 scalar order must respect the unsigned high bit instead of
-- reinterpreting it as a negative signed integer.
local terra check_unsigned_sort_rank(asc: bool, tid: int32): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0]=types.make_type(tid, 0)
    dt[1]=types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 8)
    var maximum : uint64 = 0xFFFFFFFFFFFFFFFFULL
    if tid == types.UINT8 then maximum=255ULL
    elseif tid == types.UINT16 then maximum=65535ULL
    elseif tid == types.UINT32 then maximum=4294967295ULL end
    var high = (maximum >> 1) + 1
    var values : uint64[6]
    values[0]=high; values[1]=0ULL; values[2]=maximum
    values[3]=high-1; values[4]=high; values[5]=99ULL
    for i = 0, 6 do
        if tid == types.UINT8 then ([&uint8](c.columns[0].raw_data))[i]=[uint8](values[i])
        elseif tid == types.UINT16 then ([&uint16](c.columns[0].raw_data))[i]=[uint16](values[i])
        elseif tid == types.UINT32 then ([&uint32](c.columns[0].raw_data))[i]=[uint32](values[i])
        else ([&uint64](c.columns[0].raw_data))[i]=values[i] end
    end
    c.columns[0]:set_null(5)
    var selection : uint32[6]
    for i = 0, 6 do selection[i]=5-i end
    c:set_selection(&(selection[0]), 6)
    var op : sort.PhysicalSort
    op:init(8, 0, asc); op:sink(&c); op:execute_sort(); op:emit_selection(&c)
    var w : win.PhysicalWindow
    w:init(win.WIN_RANK, 0); w:execute(&c, 1)
    var expected : uint32[6]
    var ranks : int64[6]
    if asc then
        expected[0]=1; expected[1]=3; expected[2]=4; expected[3]=0; expected[4]=2
        ranks[0]=1; ranks[1]=2; ranks[2]=3; ranks[3]=3; ranks[4]=5
    else
        expected[0]=2; expected[1]=4; expected[2]=0; expected[3]=3; expected[4]=1
        ranks[0]=1; ranks[1]=2; ranks[2]=2; ranks[3]=4; ranks[4]=5
    end
    expected[5]=5; ranks[5]=6
    var ok = c.num_rows == 6
    for i = 0, 6 do
        if c:get_row_index(i) ~= expected[i] or c.columns[1]:get_i64(expected[i]) ~= ranks[i] then
            ok=false
        end
    end
    op:destroy(); c:destroy()
    return ok
end


for _, tid in ipairs({types.UINT8,types.UINT16,types.UINT32,types.UINT64}) do
    for _, asc in ipairs({true,false}) do
        assert(check_unsigned_sort_rank(asc,tid), "unsigned native width order or peer mismatch")
    end
end

local terra check_signed_width(asc: bool, tid: int32): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0]=types.make_type(tid, 0)
    dt[1]=types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 8)
    var values : int64[5]
    values[0]=-5; values[1]=2; values[2]=0; values[3]=-5; values[4]=99
    var selection : uint32[5]
    for i = 0, 5 do
        if tid == types.INT8 then ([&int8](c.columns[0].raw_data))[i]=[int8](values[i])
        elseif tid == types.INT16 then ([&int16](c.columns[0].raw_data))[i]=[int16](values[i])
        elseif tid == types.INT32 or tid == types.DATE then ([&int32](c.columns[0].raw_data))[i]=[int32](values[i])
        else ([&int64](c.columns[0].raw_data))[i]=values[i] end
        selection[i]=4-i
    end
    c.columns[0]:set_null(4)
    c:set_selection(&(selection[0]), 5)
    var op : sort.PhysicalSort
    op:init(8,0,asc); op:sink(&c); op:execute_sort(); op:emit_selection(&c)
    var w : win.PhysicalWindow
    w:init(win.WIN_RANK,0); w:execute(&c,1)
    var expected : uint32[5]
    var ranks : int64[5]
    if asc then
        expected[0]=3; expected[1]=0; expected[2]=2; expected[3]=1
        ranks[0]=1; ranks[1]=1; ranks[2]=3; ranks[3]=4
    else
        expected[0]=1; expected[1]=2; expected[2]=3; expected[3]=0
        ranks[0]=1; ranks[1]=2; ranks[2]=3; ranks[3]=3
    end
    expected[4]=4; ranks[4]=5
    var ok=c.num_rows==5
    for i=0,5 do
        if c:get_row_index(i)~=expected[i] or c.columns[1]:get_i64(expected[i])~=ranks[i] then ok=false end
    end
    op:destroy(); c:destroy()
    return ok
end
for _, tid in ipairs({types.INT8,types.INT16,types.INT32,types.INT64,types.DATE,types.TIMESTAMP}) do
    for _, asc in ipairs({true,false}) do
        assert(check_signed_width(asc,tid), "signed native width order or peer mismatch")
    end
end

local terra check_boolean_width(asc: bool): bool
    var c : DataChunk
    var dt : types.DataType[2]
    dt[0]=types.make_type(types.BOOL, 0)
    dt[1]=types.make_type(types.INT64, 0)
    c:init(2, &(dt[0]), 8)
    c.columns[0]:set_bool(0,true); c.columns[0]:set_bool(1,false)
    c.columns[0]:set_bool(2,true); c.columns[0]:set_bool(3,false)
    c.columns[0]:set_bool(4,true); c.columns[0]:set_null(4)
    var selection : uint32[5]
    for i=0,5 do selection[i]=4-i end
    c:set_selection(&(selection[0]),5)
    var op : sort.PhysicalSort
    op:init(8,0,asc); op:sink(&c); op:execute_sort(); op:emit_selection(&c)
    var w : win.PhysicalWindow
    w:init(win.WIN_RANK,0); w:execute(&c,1)
    var expected : uint32[5]
    if asc then expected[0]=3; expected[1]=1; expected[2]=2; expected[3]=0
    else expected[0]=2; expected[1]=0; expected[2]=3; expected[3]=1 end
    expected[4]=4
    var ranks : int64[5]
    ranks[0]=1; ranks[1]=1; ranks[2]=3; ranks[3]=3; ranks[4]=5
    var ok=c.num_rows==5
    for i=0,5 do
        if c:get_row_index(i)~=expected[i] or c.columns[1]:get_i64(expected[i])~=ranks[i] then ok=false end
    end
    op:destroy(); c:destroy()
    return ok
end
assert(check_boolean_width(true) and check_boolean_width(false), "boolean native width order or peer mismatch")
print("PASS: 22 native scalar-width sort and rank cases covering signed, unsigned, boolean and temporal keys")

-- Exercise the real native statement ABI over a populated single morsel.
-- Interleaved prepared statements must not mutate the table selection.
local api = require("src.c_api/quarry_c")
local terra check_statement_order(): bool
    var db=api.quarry_open(":memory:")
    if db == nil then return false end
    if api.quarry_exec(db, "CREATE TABLE sample (id BIGINT, a BIGINT, b DOUBLE);") ~= 0 then
        api.quarry_close(db); return false
    end
    var t=db.catalog:get_table("sample")
    if t == nil then api.quarry_close(db); return false end
    var c=t:new_chunk()
    var av : int64[6]
    av[0]=2; av[1]=1; av[2]=1; av[3]=2; av[4]=1; av[5]=9
    var bv : double[6]
    bv[0]=1.1; bv[1]=2.1; bv[2]=2.2; bv[3]=3.0; bv[4]=2.2; bv[5]=9.0
    for i=0,6 do
        c.columns[0]:set_i64(i,[int64](i))
        c.columns[1]:set_i64(i,av[i])
        c.columns[2]:set_f64(i,bv[i])
    end
    c.columns[1]:set_null(5)
    c.num_rows=6
    t.total_rows=6
    var first=api.quarry_prepare(db,"SELECT * FROM sample ORDER BY a ASC, b DESC LIMIT 4 OFFSET 1;")
    var second=api.quarry_prepare(db,"SELECT id FROM sample ORDER BY b ASC;")
    var scan=api.quarry_prepare(db,"SELECT * FROM sample;")
    var ok=true
    if first == nil or second == nil or scan == nil then ok=false
    else
        var expected : int64[4]
        expected[0]=4; expected[1]=1; expected[2]=3; expected[3]=0
        var ascending : int64[6]
        ascending[0]=0; ascending[1]=1; ascending[2]=2
        ascending[3]=4; ascending[4]=3; ascending[5]=5
        for i=0,6 do
            if i < 4 then
                if api.quarry_step(first) ~= 100 or api.quarry_column_int64(first,0) ~= expected[i] then ok=false end
            end
            if api.quarry_step(second) ~= 100 or api.quarry_column_int64(second,0) ~= ascending[i] then ok=false end
            if api.quarry_step(scan) ~= 100 or api.quarry_column_int64(scan,0) ~= [int64](i) then ok=false end
        end
        if api.quarry_column_count(first) ~= 3 or api.quarry_column_count(second) ~= 1 then ok=false end
        if api.quarry_step(first) ~= 101 or api.quarry_step(second) ~= 101 or api.quarry_step(scan) ~= 101 then ok=false end
    end
    api.quarry_finalize(first); api.quarry_finalize(second); api.quarry_finalize(scan)
    if c.has_selection or c.num_rows ~= 6 then ok=false end
    var missing=api.quarry_prepare(db,"SELECT * FROM sample ORDER BY missing;")
    var unsupported=api.quarry_prepare(db,"SELECT * FROM sample WHERE a > 0 ORDER BY a;")
    var computed=api.quarry_prepare(db,"SELECT * FROM sample ORDER BY b + 1;")
    if missing ~= nil or unsupported ~= nil or computed ~= nil then ok=false end
    api.quarry_finalize(missing); api.quarry_finalize(unsupported); api.quarry_finalize(computed)
    c.columns[2]:set_null(1)
    var nullfirst=api.quarry_prepare(db,"SELECT id FROM sample ORDER BY a ASC NULLS FIRST, b DESC NULLS LAST;")
    var secondary=api.quarry_prepare(db,"SELECT id FROM sample ORDER BY a ASC NULLS LAST, b DESC NULLS FIRST;")
    var badnull=api.quarry_prepare(db,"SELECT id FROM sample ORDER BY a NULLS INVALID;")
    if nullfirst == nil or secondary == nil or badnull ~= nil then ok=false
    else
        var expected_first : int64[6]
        expected_first[0]=5; expected_first[1]=2; expected_first[2]=4
        expected_first[3]=1; expected_first[4]=3; expected_first[5]=0
        var expected_secondary : int64[6]
        expected_secondary[0]=1; expected_secondary[1]=2; expected_secondary[2]=4
        expected_secondary[3]=3; expected_secondary[4]=0; expected_secondary[5]=5
        for i=0,6 do
            if api.quarry_step(nullfirst) ~= 100 or api.quarry_column_int64(nullfirst,0) ~= expected_first[i] then ok=false end
            if api.quarry_step(secondary) ~= 100 or api.quarry_column_int64(secondary,0) ~= expected_secondary[i] then ok=false end
        end
    end
    api.quarry_finalize(nullfirst); api.quarry_finalize(secondary); api.quarry_finalize(badnull)
    var another=t:new_chunk()
    another.columns[0]:set_i64(0,6)
    another.columns[1]:set_i64(0,0)
    another.columns[2]:set_f64(0,0.1)
    another.num_rows=1
    t.total_rows=7
    var multi=api.quarry_prepare(db,"SELECT * FROM sample ORDER BY a;")
    if multi == nil then ok=false
    else
        var expected_multi : int64[7]
        expected_multi[0]=6; expected_multi[1]=1; expected_multi[2]=2
        expected_multi[3]=4; expected_multi[4]=0; expected_multi[5]=3; expected_multi[6]=5
        for i=0,7 do
            if api.quarry_step(multi) ~= 100 or api.quarry_column_int64(multi,0) ~= expected_multi[i] then ok=false end
        end
        if api.quarry_step(multi) ~= 101 then ok=false end
    end
    api.quarry_finalize(multi)
    api.quarry_close(db)
    return ok
end
assert(check_statement_order(), "native statement ORDER BY, projection, LIMIT or cursor isolation failed")
print("PASS: native prepared statements honor stable composite ORDER BY, LIMIT/OFFSET, projection and independent cursors")

-- The native ABI must retain a chunk identity for every ordered row. Use
-- different nonmonotonic physical selections, complete peer tuples across
-- chunks, empty chunks, integer precision above 2^53, NULL, and NaN.
local terra check_multichunk_order(): bool
    var db=api.quarry_open(":memory:")
    if db == nil then return false end
    if api.quarry_exec(db,"CREATE TABLE multi (id BIGINT, a BIGINT, b DOUBLE);") ~= 0 then
        api.quarry_close(db); return false
    end
    var t=db.catalog:get_table("multi")
    if t == nil then api.quarry_close(db); return false end
    var empty=t:new_chunk()
    var left=t:new_chunk()
    var middle=t:new_chunk()
    var right=t:new_chunk()
    var tail=t:new_chunk()
    var selection_a : uint32[4]
    selection_a[0]=5; selection_a[1]=1; selection_a[2]=7; selection_a[3]=2
    var selection_b : uint32[4]
    selection_b[0]=3; selection_b[1]=0; selection_b[2]=6; selection_b[3]=4
    var base : int64=9007199254740992LL
    var av : int64[8]
    av[0]=base+1; av[1]=base; av[2]=base; av[3]=base+1
    av[4]=base; av[5]=base+1; av[6]=base-1; av[7]=base+1
    var bv : double[8]
    var zero : double=0.0
    bv[0]=2.0; bv[1]=4.0; bv[2]=zero/zero; bv[3]=2.0
    bv[4]=4.0; bv[5]=0.0; bv[6]=-1.0; bv[7]=3.0
    for i=0,8 do
        var c=left
        var r=selection_a[i % 4]
        if i >= 4 then c=right; r=selection_b[i % 4] end
        c.columns[0]:set_i64(r,[int64](i))
        c.columns[1]:set_i64(r,av[i])
        c.columns[2]:set_f64(r,bv[i])
        if i == 6 then c.columns[1]:set_null(r) end
        if i == 5 then c.columns[2]:set_null(r) end
    end
    left:set_selection(&(selection_a[0]),4)
    right:set_selection(&(selection_b[0]),4)
    t.total_rows=8
    var a=api.quarry_prepare(db,"SELECT id, b, a FROM multi ORDER BY a ASC NULLS LAST, b DESC NULLS FIRST LIMIT 4 OFFSET 2;")
    var b=api.quarry_prepare(db,"SELECT id, a, b FROM multi ORDER BY a DESC NULLS FIRST, b ASC NULLS LAST;")
    var full=api.quarry_prepare(db,"SELECT id FROM multi ORDER BY a ASC NULLS LAST, b DESC NULLS FIRST;")
    var none=api.quarry_prepare(db,"SELECT id FROM multi ORDER BY a LIMIT 5 OFFSET 99;")
    var ok=true
    if a == nil or b == nil or full == nil or none == nil then ok=false
    else
        var first : int64[4]
        first[0]=2; first[1]=5; first[2]=7; first[3]=0
        var second : int64[8]
        second[0]=6; second[1]=0; second[2]=3; second[3]=7
        second[4]=5; second[5]=1; second[6]=4; second[7]=2
        var ascending : int64[8]
        ascending[0]=1; ascending[1]=4; ascending[2]=2; ascending[3]=5
        ascending[4]=7; ascending[5]=0; ascending[6]=3; ascending[7]=6
        if api.quarry_column_count(a) ~= 3 or api.quarry_column_count(full) ~= 1 or
           api.quarry_step(none) ~= 101 then ok=false end
        for i=0,8 do
            if i < 4 then
                if api.quarry_step(a) ~= 100 or api.quarry_column_int64(a,0) ~= first[i] or
                   api.quarry_column_int64(a,2) ~= av[first[i]] then ok=false end
                if first[i] == 5 then
                    if api.quarry_column_is_null(a,1) ~= 1 then ok=false end
                elseif first[i] == 2 then
                    var v=api.quarry_column_double(a,1)
                    if v == v or api.quarry_column_is_null(a,1) ~= 0 then ok=false end
                elseif api.quarry_column_double(a,1) ~= bv[first[i]] then ok=false end
            end
            if api.quarry_step(b) ~= 100 or api.quarry_column_int64(b,0) ~= second[i] then ok=false end
            if second[i] == 6 then
                if api.quarry_column_is_null(b,1) ~= 1 then ok=false end
            elseif api.quarry_column_int64(b,1) ~= av[second[i]] then ok=false end
            if api.quarry_step(full) ~= 100 or api.quarry_column_int64(full,0) ~= ascending[i] then ok=false end
        end
        if api.quarry_step(a) ~= 101 or api.quarry_step(b) ~= 101 or api.quarry_step(full) ~= 101 then ok=false end
    end
    api.quarry_finalize(a); api.quarry_finalize(b); api.quarry_finalize(full); api.quarry_finalize(none)
    if not left.has_selection or not right.has_selection or left.num_rows ~= 4 or right.num_rows ~= 4 or
       empty.num_rows ~= 0 or middle.num_rows ~= 0 or tail.num_rows ~= 0 then ok=false end
    for i=0,4 do
        if left:get_row_index(i) ~= selection_a[i] or right:get_row_index(i) ~= selection_b[i] then ok=false end
    end
    api.quarry_close(db)
    return ok
end
assert(check_multichunk_order(), "native multi-chunk ordered row references lost chunk identity, peers or cursor state")
print("PASS: global ordered native cursor over five chunks, empty morsels, selected peers, exact integer keys, NaN, NULL and offsets")

-- Full native morsel-boundary acceptance: 4,101 rows require three
-- real default-sized chunks. The oracle enumerates keys and original
-- identities directly, without sorting a copy using the engine.
local terra check_large_ordered_pages(): bool
    var db=api.quarry_open(":memory:")
    if db == nil then return false end
    if api.quarry_exec(db,"CREATE TABLE big (id BIGINT, a BIGINT, b BIGINT, payload VARCHAR);") ~= 0 then
        api.quarry_close(db); return false
    end
    var t=db.catalog:get_table("big")
    if t == nil then api.quarry_close(db); return false end
    for i=0,4101 do
        var c=t:get_or_create_active_chunk()
        var r=c.num_rows
        c.columns[0]:set_i64(r,[int64](i))
        c.columns[1]:set_i64(r,[int64]((i*17)%31))
        c.columns[2]:set_i64(r,[int64]((i*13)%7))
        if i%2 == 0 then c.columns[3]:set_string(r,"even")
        else c.columns[3]:set_string(r,"odd") end
        c.num_rows=r+1
        t.total_rows=t.total_rows+1
    end
    var full=api.quarry_prepare(db,"SELECT id, payload FROM big ORDER BY a ASC, b DESC;")
    var slice=api.quarry_prepare(db,"SELECT id FROM big ORDER BY a ASC, b DESC LIMIT 25 OFFSET 2040;")
    var suffix=api.quarry_prepare(db,"SELECT id FROM big ORDER BY a ASC, b DESC OFFSET 4093;")
    var zero=api.quarry_prepare(db,"SELECT id FROM big ORDER BY a LIMIT 0;")
    var beyond=api.quarry_prepare(db,"SELECT id FROM big ORDER BY a OFFSET 9223372036854775807;")
    var malformed=api.quarry_prepare(db,"SELECT id FROM big ORDER BY a LIMIT;")
    var overflow=api.quarry_prepare(db,"SELECT id FROM big ORDER BY a LIMIT 9223372036854775808;")
    var ok=t.num_chunks == 3
    if full == nil or slice == nil or suffix == nil or zero == nil or beyond == nil or malformed ~= nil or overflow ~= nil then ok=false
    else
        if api.quarry_step(zero) ~= 101 or api.quarry_step(beyond) ~= 101 then ok=false end
        var pos : uint32=0
        var checksum : int64=0
        for a=0,31 do
            for rev=0,7 do
                var b=6-rev
                for i=0,4101 do
                    if (i*17)%31 == a and (i*13)%7 == b then
                        if api.quarry_step(full) ~= 100 or api.quarry_column_int64(full,0) ~= [int64](i) then ok=false end
                        var actual=api.quarry_column_text(full,1)
                        if i%2 == 0 then
                            if C.strcmp(actual,"even") ~= 0 then ok=false end
                        else
                            if C.strcmp(actual,"odd") ~= 0 then ok=false end
                        end
                        if pos >= 2040 and pos < 2065 then
                            if api.quarry_step(slice) ~= 100 or api.quarry_column_int64(slice,0) ~= [int64](i) then ok=false end
                            checksum=checksum+[int64](i)
                        end
                        if pos >= 4093 then
                            if api.quarry_step(suffix) ~= 100 or api.quarry_column_int64(suffix,0) ~= [int64](i) then ok=false end
                        end
                        pos=pos+1
                    end
                end
            end
        end
        if pos ~= 4101 or checksum ~= 49571 or
           api.quarry_step(full) ~= 101 or api.quarry_step(slice) ~= 101 or api.quarry_step(suffix) ~= 101 then ok=false end
    end
    api.quarry_finalize(full); api.quarry_finalize(slice); api.quarry_finalize(suffix)
    api.quarry_finalize(zero); api.quarry_finalize(beyond); api.quarry_finalize(malformed); api.quarry_finalize(overflow)
    if t:get_chunk(0).has_selection or t:get_chunk(1).has_selection or t:get_chunk(2).has_selection then ok=false end
    api.quarry_close(db)
    return ok
end
assert(check_large_ordered_pages(), "native ordered pagination failed 4101-row literal oracle across three real chunks")
print("PASS: 4101 ordered text/integer rows, 25-row middle page, eight-row OFFSET-only suffix, zero and overflowing bounds")
