-- Near-duplicate chunks: exact all-pairs cosine over an index, grouped into clusters
local ffi = require("ffi")
local index = require("m2v.index")

local M = {}

-- dims scored before the Cauchy-Schwarz bound on the rest; model2vec vectors are PCA-ordered,
-- so the head carries most of the norm and the bound rejects most pairs early
local HEAD = 32

local function find_root(parent, i)
    while parent[i] ~= i do
        parent[i] = parent[parent[i]]
        i = parent[i]
    end
    return i
end

-- clusters of chunks linked by cosine >= threshold, over chunks of at least min_lines lines in
-- files keep(rel) accepts. Each cluster is { chunks = { { path, start, end } ... }, max = best pair
-- cosine }, 1-based inclusive lines, sorted by max then size.
function M.find(idx, threshold, min_lines, keep)
    local v, dim, ch = idx.vectors, idx.dim, idx.meta.chunks
    local head = math.min(HEAD, dim)
    local ids = {}
    for _, f in ipairs(idx.meta.files) do
        if f.count > 0 and (not keep or keep(f.path)) then
            for c = f.first, f.first + f.count - 1 do
                if ch[c * 3 + 3] - ch[c * 3 + 2] + 1 >= min_lines then
                    ids[#ids + 1] = c
                end
            end
        end
    end
    local tail = ffi.new("double[?]", #ids + 1)
    for a = 1, #ids do
        local base, s = ids[a] * dim, 0
        for j = head, dim - 1 do
            s = s + v[base + j] * v[base + j]
        end
        tail[a] = math.sqrt(s)
    end
    local parent, best = {}, {}
    for a = 1, #ids do
        local ca, ta = ids[a] * dim, tail[a]
        for b = a + 1, #ids do
            local cb, s = ids[b] * dim, 0
            for j = 0, head - 1 do
                s = s + v[ca + j] * v[cb + j]
            end
            if s + ta * tail[b] >= threshold then
                for j = head, dim - 1 do
                    s = s + v[ca + j] * v[cb + j]
                end
                if s >= threshold then
                    local x, y = ids[a], ids[b]
                    parent[x], parent[y] = parent[x] or x, parent[y] or y
                    local rx, ry = find_root(parent, x), find_root(parent, y)
                    local m = math.max(s, best[rx] or s, best[ry] or s)
                    if rx ~= ry then
                        parent[ry], best[ry] = rx, nil
                    end
                    best[rx] = m
                end
            end
        end
    end
    local groups = {}
    for c in pairs(parent) do
        local r = find_root(parent, c)
        groups[r] = groups[r] or { chunks = {}, max = best[r] }
        local path, s, e = index.chunk(idx, c)
        table.insert(groups[r].chunks, { path, s + 1, e + 1 })
    end
    local out = {}
    for _, g in pairs(groups) do
        table.sort(g.chunks, function(x, y)
            return x[1] < y[1] or x[1] == y[1] and x[2] < y[2]
        end)
        out[#out + 1] = g
    end
    table.sort(out, function(x, y)
        return x.max > y.max or x.max == y.max and #x.chunks > #y.chunks
    end)
    return out
end

return M
