-- Shared ordering for native scalar integer and IEEE floating paths.
-- Preserve integer precision; never use a floating conversion for integer keys.
local column = require("src.storage/column")
local types = require("src.types.type")

local ordering = {}

struct OrderKey {
    integer_value: int64,
    real_value: double,
    is_float: bool,
    is_unsigned: bool,
    is_null: bool
}

terra load_key(c: &column.ColumnVector, row: uint32): OrderKey
    var key : OrderKey
    var tid = c.data_type.type_id
    key.is_float = c.data_type:is_floating()
    key.is_unsigned = tid >= types.UINT8 and tid <= types.UINT64
    key.is_null = c:is_null(row)
    key.integer_value = 0
    key.real_value = 0.0
    if not key.is_null then
        if key.is_float then
            key.real_value = c:get_f64(row)
        elseif tid == types.UINT8 then
            key.integer_value = [int64](([&uint8](c.raw_data))[row])
        elseif tid == types.UINT16 then
            key.integer_value = [int64](([&uint16](c.raw_data))[row])
        elseif tid == types.UINT32 then
            key.integer_value = [int64](([&uint32](c.raw_data))[row])
        elseif tid == types.UINT64 then
            -- Same-width bit container; comparator restores unsigned interpretation.
            key.integer_value = [int64](([&uint64](c.raw_data))[row])
        elseif tid == types.INT8 then
            key.integer_value = [int64](([&int8](c.raw_data))[row])
        elseif tid == types.INT16 then
            key.integer_value = [int64](([&int16](c.raw_data))[row])
        elseif tid == types.INT32 or tid == types.DATE then
            key.integer_value = [int64](([&int32](c.raw_data))[row])
        elseif tid == types.BOOL then
            if ([&bool](c.raw_data))[row] then key.integer_value = 1 end
        else
            -- INT64 and TIMESTAMP use the original signed-width path.
            key.integer_value = c:get_i64(row)
        end
    end
    return key
end

-- NULL placement is separate from ascending/descending key direction.
-- NaNs are a stable peer group after all non-NaN floating values in
-- either direction; signed zeros are equal. A typed single column does
-- not mix integer and floating kinds.
terra before_or_equal(a: OrderKey, b: OrderKey, asc: bool, nulls_first: bool): bool
    if a.is_null and b.is_null then return true end
    if a.is_null ~= b.is_null then return a.is_null == nulls_first end
    if a.is_float ~= b.is_float then return not a.is_float end
    if a.is_unsigned ~= b.is_unsigned then return not a.is_unsigned end
    if a.is_unsigned then
        if asc then return [uint64](a.integer_value) <= [uint64](b.integer_value) end
        return [uint64](a.integer_value) >= [uint64](b.integer_value)
    end
    if a.is_float then
        var an = a.real_value ~= a.real_value
        var bn = b.real_value ~= b.real_value
        if an and bn then return true end
        if an ~= bn then return not an end
        if asc then return a.real_value <= b.real_value end
        return a.real_value >= b.real_value
    end
    if asc then return a.integer_value <= b.integer_value end
    return a.integer_value >= b.integer_value
end

terra same_peer(a: OrderKey, b: OrderKey): bool
    if a.is_null or b.is_null then return a.is_null and b.is_null end
    if a.is_float ~= b.is_float or a.is_unsigned ~= b.is_unsigned then return false end
    if a.is_float then
        return a.real_value == b.real_value or
            (a.real_value ~= a.real_value and b.real_value ~= b.real_value)
    end
    return a.integer_value == b.integer_value
end

ordering.OrderKey = OrderKey
ordering.load_key = load_key
ordering.before_or_equal = before_or_equal
ordering.same_peer = same_peer
return ordering
