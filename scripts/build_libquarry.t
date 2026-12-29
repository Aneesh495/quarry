-- Compiles Quarry C API functions into a shared dynamic library (libquarry.dylib / libquarry.so)

local c_api = require("src.c_api/quarry_c")

local exports = {
    quarry_open = c_api.quarry_open,
    quarry_close = c_api.quarry_close,
    quarry_exec = c_api.quarry_exec,
    quarry_prepare = c_api.quarry_prepare,
    quarry_step = c_api.quarry_step,
    quarry_column_count = c_api.quarry_column_count,
    quarry_column_int64 = c_api.quarry_column_int64,
    quarry_column_double = c_api.quarry_column_double,
    quarry_column_text = c_api.quarry_column_text,
    quarry_column_is_null = c_api.quarry_column_is_null,
    quarry_finalize = c_api.quarry_finalize,
    quarry_vector_knn = c_api.quarry_vector_knn
}

local suffix
if jit.os == "OSX" then suffix = ".dylib"
elseif jit.os == "Linux" then suffix = ".so"
else error("unsupported native library platform: " .. jit.os) end
local output = "lib/libquarry" .. suffix
print("Compiling " .. output .. " via terralib.saveobj...")
-- Terra's compiler does not automatically retain the math dependency on Linux.
local linker_args = jit.os == "Linux" and {"-lm", "-pthread", "-Wl,-z,defs"} or {}
terralib.saveobj(output, exports, linker_args)
print(output .. " successfully generated!")
