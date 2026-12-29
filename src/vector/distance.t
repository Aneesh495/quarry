-- Quarry SIMD vector distance kernels
-- Hardware-accelerated Euclidean, Cosine, and Dot Product distance metrics.

local C = require("src.common.c").C

local dist = {}

dist.METRIC_L2_SQ   = 1
dist.METRIC_L2      = 2
dist.METRIC_COSINE  = 3
dist.METRIC_DOT     = 4
dist.METRIC_L1      = 5

-- A public float pointer only guarantees scalar alignment. Build
-- lanes from scalar reads so neither a query slice nor a packed row is
-- incorrectly promised to the compiler as vector-aligned.
local terra load4f(p: &float) : vector(float, 4)
    return vector(p[0], p[1], p[2], p[3])
end

-- Squared Euclidean distance with 4-wide SIMD unrolling
local terra l2_sq_fn(a: &float, b: &float, dim: uint32) : float
    var total : float = 0.0f
    var i : uint32 = 0

    while i + 4 <= dim do
        var va = load4f(&(a[i]))
        var vb = load4f(&(b[i]))
        var diff = va - vb
        var sq = diff * diff
        total = total + (sq[0] + sq[1] + sq[2] + sq[3])
        i = i + 4
    end

    while i < dim do
        var d = a[i] - b[i]
        total = total + (d * d)
        i = i + 1
    end

    return total
end

-- Euclidean distance (L2)
local terra l2_fn(a: &float, b: &float, dim: uint32) : float
    return C.sqrtf(l2_sq_fn(a, b, dim))
end

-- Dot product with 4-wide SIMD unrolling
local terra dot_fn(a: &float, b: &float, dim: uint32) : float
    var total : float = 0.0f
    var i : uint32 = 0

    while i + 4 <= dim do
        var va = load4f(&(a[i]))
        var vb = load4f(&(b[i]))
        var prod = va * vb
        total = total + (prod[0] + prod[1] + prod[2] + prod[3])
        i = i + 4
    end

    while i < dim do
        total = total + (a[i] * b[i])
        i = i + 1
    end

    return total
end

-- Cosine distance: widen each component before multiplication.
-- A finite float32 product and every uint32-sized sum fit in double,
-- including squares of subnormal float32 values. Do not classify tiny
-- nonzero vectors as zero, or reuse the float-returning dot kernel.
local terra cosine_dist_fn(a: &float, b: &float, dim: uint32) : float
    var dot_val : double = 0.0
    var sum_a : double = 0.0
    var sum_b : double = 0.0
    for i = 0, dim do
        var av = [double](a[i])
        var bv = [double](b[i])
        dot_val = dot_val + av * bv
        sum_a = sum_a + av * av
        sum_b = sum_b + bv * bv
    end
    if sum_a == 0.0 or sum_b == 0.0 then return 1.0f end
    var sim = dot_val / (C.sqrt(sum_a) * C.sqrt(sum_b))
    if sim > 1.0 then sim = 1.0 end
    if sim < -1.0 then sim = -1.0 end
    return [float](1.0 - sim)
end

-- Manhattan distance (L1)
local terra l1_fn(a: &float, b: &float, dim: uint32) : float
    var total : float = 0.0f
    for i = 0, dim do
        total = total + C.fabsf(a[i] - b[i])
    end
    return total
end

dist.l2_sq = l2_sq_fn
dist.l2 = l2_fn
dist.dot = dot_fn
dist.cosine_dist = cosine_dist_fn
dist.l1 = l1_fn

return dist
