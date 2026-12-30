-- Quarry physical vectorized sort operator
-- Stable bottom-up merge sorting of row indices using columnar keys.

local C = require("src.common.c").C
local alloc = require("src.common.alloc")
local types = require("src.types.type")
local chunk = require("src.storage/chunk")
local ordering = require("src.operators/order_key")

local DataChunk = chunk.DataChunk

local sort = {}

local SortKey = ordering.OrderKey

struct PhysicalSort {
    sort_col_idx: uint32,
    is_ascending: bool,
    nulls_first: bool,
    capacity: uint32,
    count: uint32,
    row_indices: &uint32,
    keys: &SortKey,
    comparison_count: uint64
}

terra PhysicalSort:init(capacity: uint32, sort_col: uint32, is_asc: bool)
    self.sort_col_idx = sort_col
    self.is_ascending = is_asc
    self.nulls_first = false
    self.capacity = capacity
    self.count = 0
    self.comparison_count = 0
    self.row_indices = [&uint32](alloc.aligned_alloc(capacity * sizeof(uint32), alloc.CACHE_LINE))
    self.keys = [&SortKey](alloc.aligned_alloc(capacity * sizeof(SortKey), alloc.CACHE_LINE))
end

terra PhysicalSort:destroy()
    if self.row_indices ~= nil then
        alloc.aligned_free(self.row_indices)
        self.row_indices = nil
    end
    if self.keys ~= nil then
        alloc.aligned_free(self.keys)
        self.keys = nil
    end
    self.count = 0
    self.capacity = 0
    self.comparison_count = 0
end

-- NULL placement is independent of numeric direction. All NULLs are peers;
-- no stale payload under the validity bitmap participates in comparison.
terra PhysicalSort:set_nulls_first(first: bool)
    self.nulls_first = first
end

terra PhysicalSort:before_or_equal(a: SortKey, b: SortKey): bool
    return ordering.before_or_equal(a, b, self.is_ascending, self.nulls_first)
end

-- Collect rows and sort keys from input chunk
terra PhysicalSort:sink(input_chunk: &DataChunk)
    var col_ptr = input_chunk:get_column(self.sort_col_idx)
    if col_ptr == nil then return end

    var n = input_chunk.num_rows
    for i = 0, n do
        if self.count >= self.capacity then break end
        var phys_idx = input_chunk:get_row_index(i)
        var k = ordering.load_key(col_ptr, phys_idx)
        self.row_indices[self.count] = phys_idx
        self.keys[self.count] = k
        self.count = self.count + 1
    end
end

-- Collect a caller-owned sequence of physical row indices without mutating
-- the input selection. Every row is already validated by the caller.
terra PhysicalSort:sink_indices(input_chunk: &DataChunk, indices: &uint32, n: uint32)
    var col_ptr = input_chunk:get_column(self.sort_col_idx)
    if col_ptr == nil then return end
    for i=0,n do
        if self.count >= self.capacity then break end
        var phys_idx = indices[i]
        self.row_indices[self.count] = phys_idx
        self.keys[self.count] = ordering.load_key(col_ptr, phys_idx)
        self.count = self.count + 1
    end
end

-- In-place insertion sort for small arrays or partitions
terra PhysicalSort:insertion_sort(low: uint32, high: uint32)
    for i = low + 1, high + 1 do
        var key_val = self.keys[i]
        var idx_val = self.row_indices[i]
        var j = [int32](i) - 1

        while j >= [int32](low) do
            self.comparison_count = self.comparison_count + 1
            if self:before_or_equal(self.keys[j], key_val) then break end

            self.keys[j + 1] = self.keys[j]
            self.row_indices[j + 1] = self.row_indices[j]
            j = j - 1
        end

        self.keys[j + 1] = key_val
        self.row_indices[j + 1] = idx_val
    end
end

-- Each pass merges adjacent runs in encounter order. Taking the left
-- element on equal keys preserves the input selection's order, even when
-- physical row indices are not monotonic.
terra PhysicalSort:execute_sort()
    self.comparison_count = 0
    if self.count <= 1 then return end

    var n = [uint64](self.count)
    var temp_keys = [&SortKey](alloc.aligned_alloc(n * sizeof(SortKey), alloc.CACHE_LINE))
    var temp_indices = [&uint32](alloc.aligned_alloc(n * sizeof(uint32), alloc.CACHE_LINE))
    if temp_keys == nil or temp_indices == nil then
        alloc.aligned_free(temp_keys)
        alloc.aligned_free(temp_indices)
        self:insertion_sort(0, self.count - 1)
        return
    end

    var src_keys = self.keys
    var src_indices = self.row_indices
    var dst_keys = temp_keys
    var dst_indices = temp_indices
    var width : uint64 = 1
    while width < n do
        var start : uint64 = 0
        while start < n do
            var mid = start + width
            if mid > n then mid = n end
            var stop = mid + width
            if stop > n then stop = n end
            var left = start
            var right = mid
            var out = start
            while out < stop do
                var take_left = false
                if right >= stop then
                    take_left = true
                elseif left < mid then
                    self.comparison_count = self.comparison_count + 1
                    take_left = self:before_or_equal(src_keys[left], src_keys[right])
                end
                var chosen = right
                if take_left then
                    chosen = left
                    left = left + 1
                else
                    right = right + 1
                end
                dst_keys[out] = src_keys[chosen]
                dst_indices[out] = src_indices[chosen]
                out = out + 1
            end
            start = stop
        end

        var swap_keys = src_keys
        src_keys = dst_keys
        dst_keys = swap_keys
        var swap_indices = src_indices
        src_indices = dst_indices
        dst_indices = swap_indices
        width = width * 2
    end

    if src_keys ~= self.keys then
        C.memcpy(self.keys, src_keys, n * sizeof(SortKey))
        C.memcpy(self.row_indices, src_indices, n * sizeof(uint32))
    end
    alloc.aligned_free(temp_keys)
    alloc.aligned_free(temp_indices)
end

-- Emits sorted selection vector onto chunk
terra PhysicalSort:emit_selection(target_chunk: &DataChunk)
    target_chunk:set_selection(self.row_indices, self.count)
end

-- Global ordered cursors carry a stable physical row identity across
-- morsels. The sort never modifies a source chunk's selection vector.
struct OrderedRow {
    source: &DataChunk,
    physical: uint32
}

struct KeyedRow {
    row: OrderedRow,
    key: SortKey
}

-- Stable least-significant-key passes share two scratch runs and load each
-- typed key once per row per pass. All row references have been validated
-- by the caller. Memory remains O(rows) independently of key count.
terra sort_ordered_rows(rows: &OrderedRow, count: uint32,
                        key_indices: &uint32, ascending: &bool,
                        nulls_first: &bool, num_keys: uint32): bool
    if count <= 1 then return true end
    var n=[uint64](count)
    var scratch_a=[&KeyedRow](alloc.aligned_alloc(n*sizeof(KeyedRow),alloc.CACHE_LINE))
    var scratch_b=[&KeyedRow](alloc.aligned_alloc(n*sizeof(KeyedRow),alloc.CACHE_LINE))
    if scratch_a == nil or scratch_b == nil then
        alloc.aligned_free(scratch_a); alloc.aligned_free(scratch_b)
        return false
    end
    var k=[int32](num_keys)-1
    while k >= 0 do
        for i=0,n do
            scratch_a[i].row=rows[i]
            scratch_a[i].key=ordering.load_key(&(rows[i].source.columns[key_indices[k]]),rows[i].physical)
        end
        var src=scratch_a
        var dst=scratch_b
        var width : uint64=1
        while width < n do
            var start : uint64=0
            while start < n do
                var mid=start+width
                if mid > n then mid=n end
                var stop=mid+width
                if stop > n then stop=n end
                var left=start
                var right=mid
                for out=start,stop do
                    var take_left=false
                    if right >= stop then take_left=true
                    elseif left < mid then
                        take_left=ordering.before_or_equal(src[left].key,src[right].key,
                            ascending[k],nulls_first[k])
                    end
                    if take_left then
                        dst[out]=src[left]; left=left+1
                    else
                        dst[out]=src[right]; right=right+1
                    end
                end
                start=stop
            end
            var swap=src
            src=dst; dst=swap
            width=width*2
        end
        for i=0,n do rows[i]=src[i].row end
        k=k-1
    end
    alloc.aligned_free(scratch_a); alloc.aligned_free(scratch_b)
    return true
end

sort.PhysicalSort = PhysicalSort
sort.OrderedRow = OrderedRow
sort.sort_ordered_rows = sort_ordered_rows
return sort
