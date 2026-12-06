-- Relevance eval: nvim -l eval/run.lua [--set JSON] [--only a,b] [--out FILE]
-- Clones the pinned corpora of eval/corpora.json into eval/corpora/, indexes each through the plugin
-- under eval/.cache/<index options hash>, runs eval/queries/<corpus>.jsonl in fused, semantic-only
-- and lexical-only modes and prints MRR@10, Hit@1, Recall@10 and query latency.
-- --set merges a config table over the defaults (e.g. '{"rrf_k":30,"chunk":{"max_lines":40}}').
-- A hit is relevant when it overlaps a target range of the same file.
local here = vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2)))
local repo = vim.fs.dirname(here)
package.path = ("%s/lua/?.lua;%s/lua/?/init.lua;"):format(repo, repo) .. package.path

local args, i = { set = {}, only = nil, out = nil }, 1
while _G.arg[i] do
    local a, v = _G.arg[i], _G.arg[i + 1]
    if a == "--set" then
        args.set = vim.json.decode(v)
    elseif a == "--only" then
        args.only = {}
        for name in v:gmatch("[^,]+") do
            args.only[name] = true
        end
    elseif a == "--out" then
        args.out = v
    else
        error("unknown argument " .. a)
    end
    i = i + 2
end

local function read(path)
    local f = assert(io.open(path, "rb"))
    local data = f:read("*a")
    f:close()
    return data
end

local K = 10

-- the plugin reports index completion through fidget; a stub tells us when a build is done
local finished = {}
package.loaded["fidget.progress"] = {
    handle = {
        create = function(o)
            local root = o.message
            return {
                report = function() end,
                finish = function(_, msg)
                    finished[root] = msg
                end,
            }
        end,
    },
}

local m2v = require("m2v")
m2v.setup(vim.tbl_deep_extend("force", { cache_size = 0 }, args.set))
local c = m2v.config
-- indexes are reused by file stamp, so the key covers the code that produces vectors too
local sources = {}
for _, mod in ipairs({ "chunk", "index", "model", "tokenizer" }) do
    sources[#sources + 1] = read(vim.fs.joinpath(repo, "lua", "m2v", mod .. ".lua"))
end
local index_key = vim.fn
    .sha256(vim.json.encode({
        c.model,
        c.max_tokens,
        c.max_file_bytes,
        c.chunk.max_lines,
        c.chunk.target_lines,
        vim.fn.sha256(table.concat(sources)),
    }))
    :sub(1, 12)
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(here, ".cache", index_key)

local function sh(cmd, cwd)
    local res = vim.system(cmd, { cwd = cwd, text = true }):wait()
    assert(res.code == 0, table.concat(cmd, " ") .. "\n" .. (res.stderr or ""))
end

local function fetch(corpus)
    local dir = vim.fs.joinpath(here, "corpora", corpus.name)
    if not vim.uv.fs_stat(dir) then
        sh({ "git", "clone", "-q", "--filter=blob:none", corpus.url, dir })
    end
    sh({ "git", "-c", "advice.detachedHead=false", "checkout", "-q", corpus.commit }, dir)
    return dir
end

local function build(root)
    local t = vim.uv.hrtime()
    m2v.build(root)
    assert(
        vim.wait(3600 * 1000, function()
            return finished[vim.fn.fnamemodify(root, ":~")] ~= nil
        end, 100),
        "index build timed out"
    )
    return (vim.uv.hrtime() - t) / 1e9, finished[vim.fn.fnamemodify(root, ":~")]
end

local function search(root, q, opts)
    local hits
    local t = vim.uv.hrtime()
    m2v.search(root, q, K, function(h)
        hits = h
    end, opts)
    vim.wait(60000, function()
        return hits ~= nil
    end, 1)
    return hits, (vim.uv.hrtime() - t) / 1e6
end

local function judge(root, hits, targets)
    local covered, first = {}, nil
    for rank, h in ipairs(hits) do
        local rel = vim.fs.relpath(root, h.path)
        for ti, tg in ipairs(targets) do
            if rel == tg.path and h.start <= tg["end"] and tg.start <= h["end"] then
                first = first or rank
                covered[ti] = true
            end
        end
    end
    return first, vim.tbl_count(covered) / #targets
end

local MODES = {
    { name = "fused", opts = {} },
    { name = "semantic", opts = { lexical = false } },
    -- no cosine reaches 2, so the semantic half contributes nothing
    { name = "lexical", config = { min_similarity = 2 } },
}

local function percentile(xs, p)
    table.sort(xs)
    return xs[math.max(1, math.ceil(#xs * p))] or 0
end

local function new_acc()
    return { n = 0, rr = 0, hit1 = 0, recall = 0, ms = {} }
end

local function add(acc, first, recall, ms)
    acc.n = acc.n + 1
    acc.rr = acc.rr + (first and 1 / first or 0)
    acc.hit1 = acc.hit1 + (first == 1 and 1 or 0)
    acc.recall = acc.recall + recall
    acc.ms[#acc.ms + 1] = ms
end

local function row(label, acc)
    return ("%-22s %4d  %6.3f  %6.3f  %6.3f  %7.1f  %7.1f"):format(
        label,
        acc.n,
        acc.rr / acc.n,
        acc.hit1 / acc.n,
        acc.recall / acc.n,
        percentile(acc.ms, 0.5),
        percentile(acc.ms, 0.95)
    )
end

print(("config %s  index %s"):format(vim.json.encode(args.set), index_key))
print(("%-22s %4s  %6s  %6s  %6s  %7s  %7s"):format("", "n", "MRR@10", "Hit@1", "R@10", "p50 ms", "p95 ms"))
local totals, detail = {}, {}
for _, corpus in ipairs(vim.json.decode(read(vim.fs.joinpath(here, "corpora.json")))) do
    local qfile = vim.fs.joinpath(here, "queries", corpus.name .. ".jsonl")
    if (not args.only or args.only[corpus.name]) and vim.uv.fs_stat(qfile) then
        local root = fetch(corpus)
        local secs, msg = build(root)
        print(("%s: indexed in %.1f s (%s)"):format(corpus.name, secs, msg))
        local queries = {}
        for line in read(qfile):gmatch("[^\n]+") do
            queries[#queries + 1] = vim.json.decode(line)
        end
        for _, mode in ipairs(MODES) do
            m2v.setup(vim.tbl_deep_extend("force", { min_similarity = c.min_similarity }, mode.config or {}))
            local acc, by_kind = new_acc(), {}
            for _, q in ipairs(queries) do
                local hits, ms = search(root, q.q, mode.opts)
                local first, recall = judge(root, hits, q.targets)
                add(acc, first, recall, ms)
                by_kind[q.kind] = by_kind[q.kind] or new_acc()
                add(by_kind[q.kind], first, recall, ms)
                totals[mode.name] = totals[mode.name] or new_acc()
                add(totals[mode.name], first, recall, ms)
                detail[#detail + 1] = {
                    corpus = corpus.name,
                    mode = mode.name,
                    q = q.q,
                    kind = q.kind,
                    rank = first,
                    recall = recall,
                    ms = ms,
                }
            end
            print(row(("%s %s"):format(corpus.name, mode.name), acc))
            if mode.name == "fused" then
                for _, kind in ipairs({ "concept", "mixed", "ident" }) do
                    if by_kind[kind] then
                        print(row("  " .. kind, by_kind[kind]))
                    end
                end
            end
        end
    end
end
for _, mode in ipairs(MODES) do
    if totals[mode.name] then
        print(row("ALL " .. mode.name, totals[mode.name]))
    end
end
if args.out then
    local f = assert(io.open(args.out, "wb"))
    f:write(vim.json.encode({ config = args.set, results = detail }))
    f:close()
end
