-- Topic map: spherical k-means over chunk vectors, topics labelled by their most distinctive words
local ffi = require("ffi")
local index = require("m2v.index")
local stop = require("m2v.stopwords").set

local M = {}

local ITERS = 25
local LABEL_WORDS = 4

-- identifiers split at camelCase and snake_case, lowercased, 3+ letters, stop words dropped,
-- once per chunk
local function words(text)
    local out = {}
    for w in text:gmatch("[%a_][%w_]*") do
        for part in w:gsub("(%l)(%u)", "%1 %2"):gsub("_", " "):gmatch("%S+") do
            part = part:lower()
            if #part >= 3 and not stop[part] then
                out[part] = true
            end
        end
    end
    return out
end

-- k-means++ seeding on cosine distance, fixed seed so a project always gets the same map
local function seed(v, dim, ids, k, C)
    math.randomseed(1)
    local n, d = #ids, {}
    local pick = ids[math.random(n)]
    for c = 0, k - 1 do
        ffi.copy(C + c * dim, v + pick * dim, dim * 4)
        if c == k - 1 then
            break
        end
        local total = 0
        for a = 1, n do
            local s, base, cb = 0, ids[a] * dim, c * dim
            for j = 0, dim - 1 do
                s = s + v[base + j] * C[cb + j]
            end
            d[a] = math.min(d[a] or math.huge, 1 - s)
            total = total + d[a]
        end
        local r = math.random() * total
        pick = ids[n]
        for a = 1, n do
            r = r - d[a]
            if r <= 0 then
                pick = ids[a]
                break
            end
        end
    end
end

-- topics of the chunks in files keep(rel) accepts, k of them (0: sqrt(n / 2)), read from root for
-- labels. Each topic is { label, chunks = { { path, start, end, similarity, first line } ... } } with
-- 1-based inclusive lines and similarity the cosine to the topic centroid; topics largest first,
-- chunks most central first. Files gone since indexing count as empty.
function M.find(idx, root, k, keep)
    local v, dim = idx.vectors, idx.dim
    local ids = {}
    for _, f in ipairs(idx.meta.files) do
        if f.count > 0 and (not keep or keep(f.path)) then
            for c = f.first, f.first + f.count - 1 do
                ids[#ids + 1] = c
            end
        end
    end
    local n = #ids
    if n == 0 then
        return {}
    end
    k = math.min(n, k > 0 and k or math.max(2, math.floor(math.sqrt(n / 2))))
    local C, sum = ffi.new("float[?]", k * dim), ffi.new("double[?]", k * dim)
    seed(v, dim, ids, k, C)
    local asg, sim = {}, {}
    for _ = 1, ITERS do
        local changed = false
        for a = 1, n do
            local base, best, arg = ids[a] * dim, -math.huge, 0
            for c = 0, k - 1 do
                local s, cb = 0, c * dim
                for j = 0, dim - 1 do
                    s = s + v[base + j] * C[cb + j]
                end
                if s > best then
                    best, arg = s, c
                end
            end
            changed = changed or asg[a] ~= arg
            asg[a], sim[a] = arg, best
        end
        if not changed then
            break
        end
        ffi.fill(sum, k * dim * 8)
        for a = 1, n do
            local base, cb = ids[a] * dim, asg[a] * dim
            for j = 0, dim - 1 do
                sum[cb + j] = sum[cb + j] + v[base + j]
            end
        end
        for c = 0, k - 1 do
            local norm, cb = 0, c * dim
            for j = 0, dim - 1 do
                norm = norm + sum[cb + j] * sum[cb + j]
            end
            if norm > 0 then
                norm = math.sqrt(norm)
                for j = 0, dim - 1 do
                    C[cb + j] = sum[cb + j] / norm
                end
            end
        end
    end

    local topics, df, lines = {}, {}, {}
    for a, c in ipairs(ids) do
        local rel, s, e = index.chunk(idx, c)
        if not lines[rel] then
            local ok, text = pcall(vim.fn.readfile, vim.fs.joinpath(root, rel))
            lines[rel] = ok and text or {}
        end
        local t = asg[a] + 1
        topics[t] = topics[t] or { chunks = {}, count = {} }
        table.insert(topics[t].chunks, { rel, s + 1, e + 1, sim[a], vim.trim(lines[rel][s + 1] or "") })
        for w in pairs(words(table.concat(lines[rel], "\n", s + 1, math.min(e + 1, #lines[rel])))) do
            df[w] = (df[w] or 0) + 1
            topics[t].count[w] = (topics[t].count[w] or 0) + 1
        end
    end
    local out = {}
    for _, t in pairs(topics) do
        -- share of the topic's chunks holding the word, weighted by how much that beats its corpus share
        local size, scored = #t.chunks, {}
        for w, x in pairs(t.count) do
            local p, q = x / size, df[w] / n
            if x >= 2 and p > q then
                scored[#scored + 1] = { w, p * math.log(p / q) }
            end
        end
        table.sort(scored, function(x, y)
            return x[2] > y[2]
        end)
        local label = {}
        for i = 1, math.min(LABEL_WORDS, #scored) do
            label[i] = scored[i][1]
        end
        table.sort(t.chunks, function(x, y)
            return x[4] > y[4]
        end)
        out[#out + 1] = { label = table.concat(label, " "), chunks = t.chunks }
    end
    table.sort(out, function(x, y)
        return #x.chunks > #y.chunks
    end)
    return out
end

return M
