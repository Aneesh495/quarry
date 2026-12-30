-- Quarry physical window operator
-- Computes ROW_NUMBER, RANK, and DENSE_RANK over sorted columnar chunks.

local C = require("src.common.c").C
local chunk = require("src.storage/chunk")
local ordering = require("src.operators/order_key")

local DataChunk = chunk.DataChunk

local win = {}

win.WIN_ROW_NUMBER = 1
win.WIN_RANK       = 2
win.WIN_DENSE_RANK = 3

struct PhysicalWindow {
    win_func: int32,
    order_col_idx: uint32,
    partition_col_idx: uint32,
    partitioned: bool,
    has_partition: bool,
    prev_partition: ordering.OrderKey,
    current_row: uint64,
    current_rank: uint64,
    current_dense_rank: uint64,
    prev_key: ordering.OrderKey,
    has_prev: bool
}

terra PhysicalWindow:init(func: int32, order_col: uint32)
    self.win_func = func
    self.order_col_idx = order_col
    self.partition_col_idx = 0
    self.partitioned = false
    self.has_partition = false
    self.current_row = 0
    self.current_rank = 1
    self.current_dense_rank = 1
    self.prev_key.integer_value = 0
    self.prev_key.real_value = 0.0
    self.prev_key.is_float = false
    self.prev_key.is_unsigned = false
    self.prev_key.is_null = false
    self.prev_partition = self.prev_key
    self.has_prev = false
end

-- The input stream must be grouped by the partition column and ordered
-- within each partition. State deliberately persists across morsel boundaries.
terra PhysicalWindow:init_partitioned(func: int32, order_col: uint32, partition_col: uint32)
    self:init(func, order_col)
    self.partitioned = true
    self.partition_col_idx = partition_col
end

-- Evaluates window function on input chunk and writes results into out_col_idx
terra PhysicalWindow:execute(c: &DataChunk, out_col_idx: uint32)
    var out_col = c:get_column(out_col_idx)
    var ord_col = c:get_column(self.order_col_idx)
    if out_col == nil or ord_col == nil then return end
    var part_col = c:get_column(self.partition_col_idx)
    if self.partitioned and part_col == nil then return end

    var n = c.num_rows

    for i = 0, n do
        var phys_idx = c:get_row_index(i)
        if self.partitioned then
            var part = ordering.load_key(part_col, phys_idx)
            if not self.has_partition or not ordering.same_peer(part, self.prev_partition) then
                self.current_row = 0
                self.current_rank = 1
                self.current_dense_rank = 1
                self.has_prev = false
                self.has_partition = true
            end
            self.prev_partition = part
        end
        var key = ordering.load_key(ord_col, phys_idx)
        self.current_row = self.current_row + 1

        if not self.has_prev then
            self.has_prev = true
            self.current_rank = 1
            self.current_dense_rank = 1
        elseif not ordering.same_peer(key, self.prev_key) then
            self.current_rank = self.current_row
            self.current_dense_rank = self.current_dense_rank + 1
        end
        self.prev_key = key

        if self.win_func == win.WIN_ROW_NUMBER then
            out_col:set_i64(phys_idx, [int64](self.current_row))
        elseif self.win_func == win.WIN_RANK then
            out_col:set_i64(phys_idx, [int64](self.current_rank))
        elseif self.win_func == win.WIN_DENSE_RANK then
            out_col:set_i64(phys_idx, [int64](self.current_dense_rank))
        end
    end
end

win.PhysicalWindow = PhysicalWindow
return win
