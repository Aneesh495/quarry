-- Quarry high precision execution timer
-- Nanosecond resolution profiling using CLOCK_MONOTONIC.

local C = require("src.common.c").C

local timer = {}

-- POSIX specifies the clock name, not its numeric value. Linux clock 6 is
-- MONOTONIC_COARSE, which quantizes short profiling intervals.
local CLOCK_MONOTONIC
if jit.os == "OSX" then CLOCK_MONOTONIC = 6
elseif jit.os == "Linux" then CLOCK_MONOTONIC = 1
else error("unsupported monotonic clock platform: " .. jit.os) end

local terra clock_resolution_ns() : double
    var resolution : C.timespec
    if C.clock_getres(CLOCK_MONOTONIC, &resolution) ~= 0 then return -1.0 end
    return [double](resolution.tv_sec) * 1000000000.0 + [double](resolution.tv_nsec)
end

timer.clock_resolution_ns = clock_resolution_ns

struct Stopwatch {
    start_sec: int64,
    start_nsec: int64,
    stop_sec: int64,
    stop_nsec: int64,
    is_running: bool
}

terra Stopwatch:start()
    var ts : C.timespec
    C.clock_gettime(CLOCK_MONOTONIC, &ts)
    self.start_sec = ts.tv_sec
    self.start_nsec = ts.tv_nsec
    self.stop_sec = self.start_sec
    self.stop_nsec = self.start_nsec
    self.is_running = true
end

terra Stopwatch:stop()
    var ts : C.timespec
    C.clock_gettime(CLOCK_MONOTONIC, &ts)
    self.stop_sec = ts.tv_sec
    self.stop_nsec = ts.tv_nsec
    self.is_running = false
end

terra Stopwatch:elapsed_ns() : double
    var sec : double
    var nsec : double
    if self.is_running then
        var ts : C.timespec
        C.clock_gettime(CLOCK_MONOTONIC, &ts)
        sec = [double](ts.tv_sec - self.start_sec)
        nsec = [double](ts.tv_nsec - self.start_nsec)
    else
        sec = [double](self.stop_sec - self.start_sec)
        nsec = [double](self.stop_nsec - self.start_nsec)
    end
    return sec * 1000000000.0 + nsec
end

terra Stopwatch:elapsed_us() : double
    return self:elapsed_ns() / 1000.0
end

terra Stopwatch:elapsed_ms() : double
    return self:elapsed_ns() / 1000000.0
end

terra Stopwatch:elapsed_sec() : double
    return self:elapsed_ns() / 1000000000.0
end

timer.Stopwatch = Stopwatch
return timer
