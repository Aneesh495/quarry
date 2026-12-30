-- Quarry C Foreign Function Interface implementation
-- Provides standard C ABI symbols for dynamic linking with Python, C, C++, and Go.

local C = require("src.common.c").C
local alloc = require("src.common.alloc")
local types = require("src.types.type")
local chunk = require("src.storage/chunk")
local tbl = require("src.storage/table")
local cat = require("src.storage/catalog")
local token = require("src.parser/token")
local ast = require("src.parser/ast")
local parser = require("src.parser/parser")
local plan = require("src.optimizer/logical_plan")
local planner = require("src.optimizer/planner")
local rules = require("src.optimizer/rules")
local scan = require("src.operators/scan")
local filter = require("src.operators/filter")
local project = require("src.operators/project")
local limit = require("src.operators/limit")
local dist = require("src.vector/distance")
local sort = require("src.operators/sort")

local Table = tbl.Table
local Catalog = cat.Catalog
local DataChunk = chunk.DataChunk
local OrderedRow = sort.OrderedRow

local c_api = {}

struct quarry_db {
    catalog: Catalog,
    arena: alloc.Arena
}

struct quarry_stmt {
    db: &quarry_db,
    active_chunk: &DataChunk,
    current_row: uint32,
    total_rows: uint32,
    num_columns: uint32,
    is_completed: bool,
    row_order: &OrderedRow,
    order_offset: uint32,
    column_indices: uint32[64]
}

terra quarry_open(path: &int8) : &quarry_db
    var db = [&quarry_db](C.malloc(sizeof(quarry_db)))
    db.catalog:init()
    db.arena:init(65536)
    return db
end

terra quarry_close(db: &quarry_db)
    if db ~= nil then
        db.catalog:destroy()
        db.arena:destroy()
        C.free(db)
    end
end

terra quarry_exec(db: &quarry_db, sql: &int8) : int32
    if db == nil or sql == nil then return -1 end
    var p : parser.Parser
    p:init(sql, &(db.arena))
    var stmt = p:parse()
    if stmt == nil or p.has_error then return -1 end

    if stmt.stmt_type == ast.STMT_CREATE_TABLE then
        var ct = &(stmt.create_stmt)
        var col_names : (&int8)[32]
        for i = 0, ct.num_columns do
            col_names[i] = &(ct.column_names[i][0])
        end
        var t = db.catalog:create_table(&(ct.table_name[0]), ct.num_columns, &(col_names[0]), &(ct.column_types[0]))
        if t == nil then return -1 end
        return 0
    end

    return 0
end


-- The native prepared-statement ordered path is intentionally bounded to a
-- plain multi-chunk scan with direct projected columns. Do not silently
-- return an unordered or incomplete result for a query outside this scope.
terra bind_column(t: &Table, sel: &ast.SelectStmt, expr: &ast.ExprNode): int32
    if expr == nil or expr.expr_type ~= ast.EXPR_COLUMN_REF then return -1 end
    var qualifier = &(expr.table_name[0])
    if qualifier[0] ~= 0 and C.strcmp(qualifier, &(sel.from_table[0])) ~= 0 and
       C.strcmp(qualifier, &(sel.from_alias[0])) ~= 0 then return -1 end
    return t:find_column_index(&(expr.column_name[0]))
end

terra bind_ordered_statement(s: &quarry_stmt, t: &Table, sel: &ast.SelectStmt): bool
    if sel.has_join or sel.where_clause ~= nil or
       sel.num_group_by > 0 or sel.having_clause ~= nil then return false end
    if sel.num_order_by == 0 or sel.num_order_by > 16 or
       sel.num_projections == 0 or sel.num_projections > 32 then return false end

    var key_indices : uint32[16]
    for i=0,sel.num_order_by do
        var idx=bind_column(t,sel,sel.order_by[i])
        if idx < 0 then return false end
        var tid=t.columns[idx].data_type.type_id
        if not ((tid >= types.BOOL and tid <= types.DOUBLE) or
                tid == types.DATE or tid == types.TIMESTAMP) then return false end
        key_indices[i]=[uint32](idx)
    end
    var first=sel.projections[0]
    if sel.num_projections == 1 and first ~= nil and
       first.expr_type == ast.EXPR_COLUMN_REF and
       C.strcmp(&(first.column_name[0]),"*") == 0 and first.table_name[0] == 0 then
        s.num_columns=t.num_columns
    else
        s.num_columns=sel.num_projections
        for i=0,sel.num_projections do
            var idx=bind_column(t,sel,sel.projections[i])
            if idx < 0 then return false end
            s.column_indices[i]=[uint32](idx)
        end
    end

    -- Count selected rows from actual chunks, not the table's cached
    -- physical total. Empty morsels do not reset encounter order.
    var total : uint64=0
    for block=0,t.num_chunks do
        var c=t:get_chunk(block)
        if c == nil or c.num_rows > c.capacity or c.num_columns ~= t.num_columns then return false end
        total=total+[uint64](c.num_rows)
        if total > 0xFFFFFFFFULL then return false end
    end
    var n=[uint32](total)
    s.total_rows=n
    s.is_completed=n == 0
    if n == 0 then return true end
    s.row_order=[&OrderedRow](C.malloc(total*sizeof(OrderedRow)))
    if s.row_order == nil then return false end
    var cursor : uint64=0
    for block=0,t.num_chunks do
        var c=t:get_chunk(block)
        if c.has_selection and c.selection_vector == nil then return false end
        for i=0,c.num_rows do
            var physical=c:get_row_index(i)
            if physical >= c.capacity then return false end
            s.row_order[cursor].source=c
            s.row_order[cursor].physical=physical
            cursor=cursor+1
        end
    end
    if not sort.sort_ordered_rows(s.row_order,n,&(key_indices[0]),&(sel.order_asc[0]),
                                 &(sel.order_nulls_first[0]),sel.num_order_by) then return false end
    if sel.offset_val > 0 then
        if sel.offset_val >= [int64](n) then s.order_offset=n
        else s.order_offset=[uint32](sel.offset_val) end
    end
    s.total_rows=n-s.order_offset
    if sel.limit_val >= 0 and sel.limit_val < [int64](s.total_rows) then
        s.total_rows=[uint32](sel.limit_val)
    end
    if s.total_rows == 0 then s.is_completed=true end
    return true
end

terra statement_row(s: &quarry_stmt): OrderedRow
    var row=s.current_row-1
    if s.row_order ~= nil then return s.row_order[row+s.order_offset] end
    var ref : OrderedRow
    ref.source=s.active_chunk
    ref.physical=s.active_chunk:get_row_index(row)
    return ref
end

terra quarry_prepare(db: &quarry_db, sql: &int8) : &quarry_stmt
    if db == nil or sql == nil then return nil end

    var p : parser.Parser
    p:init(sql, &(db.arena))
    var stmt = p:parse()
    if stmt == nil or p.has_error then return nil end

    if stmt.stmt_type ~= ast.STMT_SELECT then return nil end
    if stmt.select_stmt.num_order_by > 0 and p.curr.token_type ~= token.TOKEN_EOF and
       p.curr.token_type ~= token.TOKEN_SEMICOLON then return nil end

    var pl : planner.Planner
    pl:init(&(db.catalog), &(db.arena))
    var l_root = pl:create_logical_plan(&(stmt.select_stmt))
    if l_root == nil then return nil end

    var optimized = rules.optimize_plan(l_root)

    var target_table = db.catalog:get_table(&(stmt.select_stmt.from_table[0]))
    if target_table == nil then return nil end

    var s = [&quarry_stmt](C.malloc(sizeof(quarry_stmt)))
    if s == nil then return nil end
    s.db = db
    s.row_order = nil
    s.order_offset = 0
    for i=0,target_table.num_columns do s.column_indices[i]=i end
    if target_table.num_chunks > 0 then
        s.active_chunk = target_table:get_chunk(0)
        s.total_rows = s.active_chunk.num_rows
        s.num_columns = s.active_chunk.num_columns
        s.is_completed = false
    else
        s.active_chunk = nil
        s.total_rows = 0
        s.num_columns = target_table.num_columns
        s.is_completed = true
    end
    s.current_row = 0
    if stmt.select_stmt.num_order_by > 0 and
       not bind_ordered_statement(s,target_table,&(stmt.select_stmt)) then
        if s.row_order ~= nil then C.free(s.row_order) end
        C.free(s)
        return nil
    end
    return s
end

terra quarry_step(stmt: &quarry_stmt) : int32
    if stmt == nil or stmt.is_completed then return 101 end -- QUARRY_DONE
    if stmt.current_row < stmt.total_rows then
        stmt.current_row = stmt.current_row + 1
        return 100 -- QUARRY_ROW
    else
        stmt.is_completed = true
        return 101 -- QUARRY_DONE
    end
end

terra quarry_column_count(stmt: &quarry_stmt) : int32
    if stmt == nil then return 0 end
    return [int32](stmt.num_columns)
end

terra quarry_column_int64(stmt: &quarry_stmt, col_idx: int32) : int64
    if stmt == nil or stmt.active_chunk == nil or stmt.current_row == 0 or stmt.is_completed or col_idx < 0 or [uint32](col_idx) >= stmt.num_columns then return 0 end
    var ref = statement_row(stmt)
    return ref.source.columns[stmt.column_indices[col_idx]]:get_i64(ref.physical)
end

terra quarry_column_double(stmt: &quarry_stmt, col_idx: int32) : double
    if stmt == nil or stmt.active_chunk == nil or stmt.current_row == 0 or stmt.is_completed or col_idx < 0 or [uint32](col_idx) >= stmt.num_columns then return 0.0 end
    var ref = statement_row(stmt)
    return ref.source.columns[stmt.column_indices[col_idx]]:get_f64(ref.physical)
end

terra quarry_column_text(stmt: &quarry_stmt, col_idx: int32) : &int8
    if stmt == nil or stmt.active_chunk == nil or stmt.current_row == 0 or stmt.is_completed or col_idx < 0 or [uint32](col_idx) >= stmt.num_columns then return "" end
    var ref = statement_row(stmt)
    return ref.source.columns[stmt.column_indices[col_idx]]:get_string(ref.physical)
end

terra quarry_column_is_null(stmt: &quarry_stmt, col_idx: int32) : int32
    if stmt == nil or stmt.active_chunk == nil or stmt.current_row == 0 or stmt.is_completed or col_idx < 0 or [uint32](col_idx) >= stmt.num_columns then return 1 end
    var ref = statement_row(stmt)
    if ref.source.columns[stmt.column_indices[col_idx]]:is_null(ref.physical) then
        return 1
    end
    return 0
end

terra quarry_finalize(stmt: &quarry_stmt)
    if stmt ~= nil then
        if stmt.row_order ~= nil then C.free(stmt.row_order) end
        C.free(stmt)
    end
end

terra quarry_vector_knn(db: &quarry_db, table_name: &int8, vec_col_idx: uint32, query_vec: &float, dim: uint32, k: uint32, out_ids: &uint32, out_dists: &float) : int32
    if db == nil or table_name == nil then return -1 end
    var target = db.catalog:get_table(table_name)
    if target == nil then return -1 end
    if target.num_chunks == 0 then return 0 end

    var c = target:get_chunk(0)
    var col_vec = c:get_column(vec_col_idx)
    if col_vec == nil then return -1 end

    var n = c.num_rows
    var count : uint32 = 0
    if k < n then count = k else count = n end

    for i = 0, count do
        var phys_idx = c:get_row_index(i)
        var v = col_vec:get_vector(phys_idx)
        out_ids[i] = phys_idx
        out_dists[i] = dist.cosine_dist(v, query_vec, dim)
    end

    return [int32](count)
end

c_api.quarry_open = quarry_open
c_api.quarry_close = quarry_close
c_api.quarry_exec = quarry_exec
c_api.quarry_prepare = quarry_prepare
c_api.quarry_step = quarry_step
c_api.quarry_column_count = quarry_column_count
c_api.quarry_column_int64 = quarry_column_int64
c_api.quarry_column_double = quarry_column_double
c_api.quarry_column_text = quarry_column_text
c_api.quarry_column_is_null = quarry_column_is_null
c_api.quarry_finalize = quarry_finalize
c_api.quarry_vector_knn = quarry_vector_knn

return c_api
