local ffi = require("ffi")
local index = require("m2v.index")

local M = {}

---@class m2v.Config
---@field model string Hugging Face model id
---@field max_tokens integer
---@field max_file_bytes integer
---@field chunk { max_lines: integer, target_lines: integer }
---@field root_markers string[]
---@field rrf_k number
---@field depth integer
---@field min_similarity number
---@field lexical { max_terms: integer, min_len: integer, max_count: integer, weight: number, k1: number, b: number }
---@field dupes { threshold: number, min_lines: integer }
---@field topics { k: integer }
---@field rebuild_delay_ms integer
---@field cache_size integer
---@field cache_ttl_ms integer
---@field workers integer
---@field picker? m2v.PickerConfig

---@class m2v.Hit
---@field root string
---@field path string absolute
---@field start integer 1-based, inclusive
---@field end integer 1-based, inclusive
---@field score number
---@field similarity? number cosine to the query, set when the semantic half ranked the chunk

---@class m2v.SearchOpts
---@field paths? string[]
---@field lexical? boolean

---@class m2v.SimilarOpts
---@field paths? string[]
---@field skip? { path: string, start: integer, end: integer }

---@class m2v.Job
---@field kill fun(self: m2v.Job, signal?: integer|string)

---@type m2v.Config
M.config = {
    model = "minishlab/potion-code-16M-v2",
    max_tokens = 512,
    max_file_bytes = 256 * 1024,
    chunk = { max_lines = 60, target_lines = 30 },
    root_markers = { ".git" },
    -- reciprocal rank fusion constant
    rrf_k = 10,
    -- candidates taken from each ranking before fusion
    depth = 100,
    -- semantic candidates below this cosine to the query are dropped before fusion
    min_similarity = 0,
    lexical = { max_terms = 16, min_len = 3, max_count = 1000, weight = 0.5, k1 = 1.2, b = 0.75 },
    -- near-duplicate report: chunk pairs at or above threshold cosine, chunks under min_lines skipped
    dupes = { threshold = 0.95, min_lines = 5 },
    -- topic map: number of topics; 0 picks sqrt(chunks / 2)
    topics = { k = 0 },
    rebuild_delay_ms = 2000,
    -- searches remembered per root, dropped on writes, reindex and after cache_ttl_ms; 0 disables
    cache_size = 32,
    -- bounds staleness from changes made outside the editor
    cache_ttl_ms = 60000,
    -- indexer processes for a full index; 1 embeds in the single indexer process
    workers = math.min(4, #vim.uv.cpu_info()),
}

local MODEL_FILES = { "tokenizer.json", "model.safetensors" }

-- words too common to help ripgrep rank anything
local STOPWORDS = {}
for w in
    ("the and for are but not you all any can her was one our out has have this that with from they will what when where which who how why into than then them there these those does did use uses used get set new"):gmatch(
        "%S+"
    )
do
    STOPWORDS[w] = true
end

local roots = {}
local model, model_dir, downloading
local script = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "indexer.lua")

local function has_files(dir)
    for _, f in ipairs(MODEL_FILES) do
        if not vim.uv.fs_stat(vim.fs.joinpath(dir, f)) then
            return false
        end
    end
    return true
end

local function find_model()
    local hub = vim.env.HF_HUB_CACHE or vim.fs.joinpath(vim.env.HF_HOME or vim.fn.expand("~/.cache/huggingface"), "hub")
    local snaps =
        vim.fn.glob(vim.fs.joinpath(hub, "models--" .. M.config.model:gsub("/", "--"), "snapshots", "*"), true, true)
    for _, dir in ipairs(snaps) do
        if has_files(dir) then
            return dir
        end
    end
    local own = vim.fs.joinpath(vim.fn.stdpath("cache"), "m2v", "models", (M.config.model:gsub("/", "--")))
    return has_files(own) and own or nil, own
end

-- model dir if already on disk, else nil and where it would be downloaded
---@return string? dir
---@return string? download
function M.model_dir()
    return find_model()
end

local function with_model_dir(cb)
    if model_dir then
        return cb(model_dir)
    end
    local found, own = find_model()
    if found then
        model_dir = found
        return cb(found)
    end
    if downloading then
        return table.insert(downloading, cb)
    end
    downloading = { cb }
    vim.fn.mkdir(own, "p")
    vim.notify("m2v: downloading " .. M.config.model, vim.log.levels.INFO)
    local left, failed = #MODEL_FILES, nil
    for _, f in ipairs(MODEL_FILES) do
        local url = ("https://huggingface.co/%s/resolve/main/%s"):format(M.config.model, f)
        local dest = vim.fs.joinpath(own, f)
        vim.system(
            { "curl", "-fsSL", "-o", dest .. ".part", url },
            {},
            vim.schedule_wrap(function(res)
                if res.code ~= 0 then
                    failed = (res.stderr or ""):gsub("%s+$", "")
                else
                    vim.uv.fs_rename(dest .. ".part", dest)
                end
                left = left - 1
                if left == 0 then
                    local waiting = downloading
                    downloading = nil
                    if failed then
                        return vim.notify("m2v: model download failed: " .. failed, vim.log.levels.ERROR)
                    end
                    model_dir = own
                    for _, w in ipairs(waiting) do
                        w(own)
                    end
                end
            end)
        )
    end
end

local function index_dir(root)
    local key = vim.fn.sha256(root .. "\0" .. M.config.model):sub(1, 16)
    return vim.fs.joinpath(vim.fn.stdpath("cache"), "m2v", "index", key)
end

local function progress(state, message, finish)
    local ok, fidget = pcall(require, "fidget.progress")
    if not ok then
        return
    end
    if not state.handle then
        state.handle = fidget.handle.create({ title = "Indexing", message = message, lsp_client = { name = "m2v" } })
    elseif finish then
        state.handle:finish(message)
        state.handle = nil
    else
        state.handle:report({ message = message })
    end
end

local function cache_clear(state)
    state.cache, state.lru = {}, {}
end

local function cache_get(state, key)
    local entry = state.cache[key]
    if not entry then
        return
    end
    table.remove(state.lru, vim.fn.index(state.lru, key) + 1)
    if vim.uv.now() - entry.at > M.config.cache_ttl_ms then
        state.cache[key] = nil
        return
    end
    table.insert(state.lru, key)
    return entry.hits
end

local function cache_put(state, key, hits)
    if M.config.cache_size <= 0 then
        return
    end
    if not state.cache[key] then
        table.insert(state.lru, key)
        if #state.lru > M.config.cache_size then
            state.cache[table.remove(state.lru, 1)] = nil
        end
    end
    state.cache[key] = { hits = hits, at = vim.uv.now() }
end

local function state_of(root)
    if not roots[root] then
        roots[root] = { dir = index_dir(root) }
        cache_clear(roots[root])
    end
    local state = roots[root]
    if not state.idx then
        state.idx = index.load(state.dir)
    end
    return state
end

--- Builds or refreshes the index of root in the background.
---@param root string
function M.build(root)
    local state = state_of(root)
    if state.job then
        state.dirty = true
        return
    end
    state.dirty = false
    state.job = true
    with_model_dir(function(dir)
        local opts = vim.json.encode({
            model = M.config.model,
            max_tokens = M.config.max_tokens,
            max_file_bytes = M.config.max_file_bytes,
            chunk = M.config.chunk,
            workers = M.config.workers,
        })
        local partial = ""
        progress(state, vim.fn.fnamemodify(root, ":~"))
        state.job = vim.system(
            { vim.v.progpath, "-l", script, root, state.dir, dir, opts },
            {
                stdout = vim.schedule_wrap(function(_, data)
                    local lines = vim.split(partial .. (data or ""), "\n", { plain = true })
                    partial = table.remove(lines)
                    local last = lines[#lines]
                    if last then
                        local done, total = last:match("(%d+) (%d+)")
                        progress(state, ("%s/%s files"):format(done, total))
                    end
                end),
            },
            vim.schedule_wrap(function(res)
                state.job = nil
                if res.code ~= 0 then
                    progress(state, "failed", true)
                    vim.notify("m2v: indexing failed\n" .. (res.stderr or ""), vim.log.levels.ERROR)
                    return
                end
                state.idx = index.load(state.dir)
                cache_clear(state)
                progress(state, ("%d chunks"):format(state.idx and state.idx.n or 0), true)
                if state.dirty then
                    M.build(root)
                end
            end)
        )
    end)
end

-- gitignore-style globs, like rg -g: without a slash a glob matches the file name, "!" excludes
local function path_filter(globs)
    local include, exclude = {}, {}
    for _, g in ipairs(globs) do
        local negated = g:sub(1, 1) == "!"
        g = negated and g:sub(2) or g
        table.insert(
            negated and exclude or include,
            { lpeg = vim.glob.to_lpeg((g:gsub("^/", ""))), base = not g:find("/") }
        )
    end
    local function any(list, rel)
        for _, m in ipairs(list) do
            if m.lpeg:match(m.base and vim.fs.basename(rel) or rel) then
                return true
            end
        end
        return false
    end
    return function(rel)
        return (#include == 0 or any(include, rel)) and not any(exclude, rel)
    end
end

-- first chunk and chunk count of every indexed file passing keep
local function chunk_ranges(idx, keep)
    local out = {}
    for _, f in ipairs(idx.meta.files) do
        if f.count > 0 and keep(f.path) then
            out[#out + 1] = { f.first, f.count }
        end
    end
    return out
end

local function semantic(idx, query, depth, ranges)
    if not model then
        model = require("m2v.model").load(model_dir, M.config.max_tokens)
    end
    local q = ffi.new("float[?]", model.dim)
    if idx.dim ~= model.dim or not model:embed(query, q) then
        return {}
    end
    local v, dim, top = idx.vectors, idx.dim, {}
    for _, range in ipairs(ranges or { { 0, idx.n } }) do
        for c = range[1], range[1] + range[2] - 1 do
            local s, base = 0, c * dim
            for j = 0, dim - 1 do
                s = s + v[base + j] * q[j]
            end
            if #top < depth or s > top[#top][2] then
                local lo, hi = 1, #top + 1
                while lo < hi do
                    local mid = math.floor((lo + hi) / 2)
                    if top[mid][2] >= s then
                        lo = mid + 1
                    else
                        hi = mid
                    end
                end
                table.insert(top, lo, { c, s })
                top[depth + 1] = nil
            end
        end
    end
    return top
end

local function terms(query)
    local opts, seen, out = M.config.lexical, {}, {}
    for w in query:gmatch("[%w_]+") do
        local lw = w:lower()
        if #w >= opts.min_len and not STOPWORDS[lw] and not seen[lw] then
            seen[lw] = true
            out[#out + 1] = w
        end
    end
    -- longer identifiers are rarer and more telling
    table.sort(out, function(a, b)
        return #a > #b
    end)
    return vim.list_slice(out, 1, opts.max_terms)
end

-- chunk holding a match line, or a window bucket when the file is not indexed
local function locate(idx, rel, row)
    local first, count = 0, 0
    if idx then
        first, count = index.file_chunks(idx, rel)
    end
    local lo, hi = first, first + count - 1
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        local _, s, e = index.chunk(idx, mid)
        if row < s then
            hi = mid - 1
        elseif row > e then
            lo = mid + 1
        else
            return mid
        end
    end
    return rel .. ":" .. math.floor(row / M.config.chunk.target_lines)
end

local function lexical(root, idx, query, opts, cb)
    local words = terms(query)
    if opts.lexical == false or #words == 0 or vim.fn.executable("rg") == 0 then
        return cb({})
    end
    -- one "path\0line:match" record per match
    local cmd = {
        "rg",
        "--only-matching",
        "--line-number",
        "--with-filename",
        "--no-heading",
        "--null",
        "--color=never",
        "-i",
        "-F",
        "--max-count",
        tostring(M.config.lexical.max_count),
    }
    for _, g in ipairs(opts.paths or {}) do
        vim.list_extend(cmd, { "-g", g })
    end
    for _, w in ipairs(words) do
        vim.list_extend(cmd, { "-e", w })
    end
    return vim.system(
        cmd,
        { cwd = root, text = true },
        vim.schedule_wrap(function(res)
            local hits, df = {}, {}
            for path, lnum, text in (res.stdout or ""):gmatch("([^%z\n]+)%z(%d+):([^\n]*)") do
                local rel, row, t = path:gsub("^%./", ""), tonumber(lnum) - 1, text:lower()
                local key = locate(idx, rel, row)
                local hit = hits[key] or { key = key, rel = rel, row = row, found = {} }
                hit.row = math.min(hit.row, row)
                hits[key] = hit
                if not hit.found[t] then
                    df[t] = (df[t] or 0) + 1
                end
                hit.found[t] = (hit.found[t] or 0) + 1
            end
            -- BM25 over chunks, chunk length in lines
            -- documents: indexed chunks plus the line buckets of matched files the index lacks
            local bm, n_docs, avg = M.config.lexical, idx and idx.n or 0, M.config.chunk.target_lines
            for key in pairs(hits) do
                if type(key) == "string" then
                    n_docs = n_docs + 1
                end
            end
            if idx then
                if not idx.avg_lines then
                    local ch, sum = idx.meta.chunks, 0
                    for c = 0, idx.n - 1 do
                        sum = sum + ch[c * 3 + 3] - ch[c * 3 + 2] + 1
                    end
                    idx.avg_lines = idx.n > 0 and sum / idx.n or avg
                end
                avg = idx.avg_lines
            end
            local ranked = {}
            for _, hit in pairs(hits) do
                local len = M.config.chunk.target_lines
                if type(hit.key) == "number" then
                    local _, s, e = index.chunk(idx, hit.key)
                    len = e - s + 1
                end
                local norm = bm.k1 * (1 - bm.b + bm.b * len / avg)
                hit.score = 0
                for t, tf in pairs(hit.found) do
                    local idf = math.log(1 + (n_docs - df[t] + 0.5) / (df[t] + 0.5))
                    hit.score = hit.score + idf * tf * (bm.k1 + 1) / (tf + norm)
                end
                ranked[#ranked + 1] = hit
            end
            table.sort(ranked, function(a, b)
                return a.score > b.score
            end)
            cb(vim.list_slice(ranked, 1, M.config.depth))
        end)
    )
end

---@param path string|integer file path or buffer
---@return string?
function M.root(path)
    return vim.fs.root(path, M.config.root_markers)
end

local function search_root(root, query, n, cb, opts)
    local state = state_of(root)
    if not state.checked then
        state.checked = true
        M.build(root)
    end
    local idx = state.idx
    local key = table.concat({ n, query, vim.json.encode(opts) }, "\0")
    local cached = cache_get(state, key)
    if cached then
        vim.schedule(function()
            cb(cached)
        end)
        return
    end
    return lexical(root, idx, query, opts, function(lex)
        local fused, keys = {}, {}
        local function add(key, rank, fill, weight)
            if not fused[key] then
                fused[key] = fill()
                fused[key].score = 0
                keys[#keys + 1] = key
            end
            fused[key].score = fused[key].score + (weight or 1) / (M.config.rrf_k + rank)
        end
        local function from_chunk(c)
            return function()
                local rel, s, e = index.chunk(idx, c)
                return { root = root, path = vim.fs.joinpath(root, rel), start = s + 1, ["end"] = e + 1 }
            end
        end
        if idx and model_dir then
            local ranges = opts.paths and #opts.paths > 0 and chunk_ranges(idx, path_filter(opts.paths)) or nil
            for rank, t in ipairs(semantic(idx, query, M.config.depth, ranges)) do
                if t[2] < M.config.min_similarity then
                    break
                end
                add(t[1], rank, from_chunk(t[1]))
                fused[t[1]].similarity = t[2]
            end
        end
        for rank, hit in ipairs(lex) do
            add(hit.key, rank, type(hit.key) == "number" and from_chunk(hit.key) or function()
                local s = hit.row - hit.row % M.config.chunk.target_lines
                return {
                    root = root,
                    path = vim.fs.joinpath(root, hit.rel),
                    start = s + 1,
                    ["end"] = s + M.config.chunk.target_lines,
                }
            end, M.config.lexical.weight)
        end
        local out = vim.tbl_map(function(k)
            return fused[k]
        end, keys)
        table.sort(out, function(a, b)
            return a.score > b.score
        end)
        out = vim.list_slice(out, 1, n)
        -- lexical-only results would outlive the index load
        if idx and model_dir then
            cache_put(state, key, out)
        end
        cb(out)
    end)
end

-- root is one project root or a list of them; hits from several roots are merged by score.
-- cb gets { root, path, start, end, score, similarity? } with 1-based inclusive lines, best first.
-- similarity is the cosine to the query for chunks the semantic half ranked.
-- opts.paths: gitignore-style globs limiting both halves ("*.lua", "lua/**", "!tests/**");
-- opts.lexical = false skips ripgrep.
-- Returns a handle with :kill() for the ripgrep half.
---@param root string|string[]
---@param query string
---@param n integer
---@param cb fun(hits: m2v.Hit[])
---@param opts? m2v.SearchOpts
---@return m2v.Job?
function M.search(root, query, n, cb, opts)
    opts = opts or {}
    if type(root) == "string" then
        return search_root(root, query, n, cb, opts)
    end
    local left, all, jobs = #root, {}, {}
    if left == 0 then
        return vim.schedule(function()
            cb({})
        end)
    end
    for i, r in ipairs(root) do
        jobs[i] = search_root(r, query, n, function(hits)
            vim.list_extend(all, hits)
            left = left - 1
            if left == 0 then
                table.sort(all, function(a, b)
                    return a.score > b.score
                end)
                cb(vim.list_slice(all, 1, n))
            end
        end, opts)
    end
    return {
        kill = function(_, signal)
            for _, job in pairs(jobs) do
                job:kill(signal)
            end
        end,
    }
end

-- 1-based inclusive lines of the indexed chunk holding the 1-based row of path, if any
---@param root string
---@param path string
---@param row integer
---@return integer? start
---@return integer? end
function M.chunk_at(root, path, row)
    local idx = state_of(root).idx
    local rel = idx and vim.fs.relpath(root, path)
    if not rel then
        return
    end
    local first, count = index.file_chunks(idx, rel)
    for c = first, first + count - 1 do
        local _, s, e = index.chunk(idx, c)
        if s + 1 <= row and row <= e + 1 then
            return s + 1, e + 1
        end
    end
end

-- Chunks most similar to text, semantic ranking only. root and opts.paths as for search;
-- opts.skip = { path, start, end } drops hits overlapping that range (the text's own chunk).
-- cb gets hits like search, with score = similarity.
---@param root string|string[]
---@param text string
---@param n integer
---@param cb fun(hits: m2v.Hit[])
---@param opts? m2v.SimilarOpts
function M.similar(root, text, n, cb, opts)
    opts = opts or {}
    local out, skip = {}, opts.skip
    for _, r in
        ipairs(type(root) == "string" and { root } or root --[[@as string[] ]])
    do
        local state = state_of(r)
        if not state.checked then
            state.checked = true
            M.build(r)
        end
        local idx = state.idx
        if idx and model_dir then
            local ranges = opts.paths and #opts.paths > 0 and chunk_ranges(idx, path_filter(opts.paths)) or nil
            -- depth, not n: the skipped range can cover several chunks
            for _, t in ipairs(semantic(idx, text, math.max(M.config.depth, 2 * n), ranges)) do
                if t[2] < M.config.min_similarity then
                    break
                end
                local rel, s, e = index.chunk(idx, t[1])
                local hit = {
                    root = r,
                    path = vim.fs.joinpath(r, rel),
                    start = s + 1,
                    ["end"] = e + 1,
                    score = t[2],
                    similarity = t[2],
                }
                if not (skip and skip.path == hit.path and hit.start <= skip["end"] and skip.start <= hit["end"]) then
                    out[#out + 1] = hit
                end
            end
        end
    end
    table.sort(out, function(a, b)
        return a.score > b.score
    end)
    vim.schedule(function()
        cb(vim.list_slice(out, 1, n))
    end)
end

---@class m2v.ReportOpts
---@field exclude? string[] Lua patterns of root-relative paths to leave out

-- runs an indexer.lua report mode over root's index in the background; cb gets its decoded output,
-- or nil while root has no index yet
local function report(mode, root, settings, cb, opts)
    local state = state_of(root)
    if not state.checked then
        state.checked = true
        M.build(root)
    end
    if not state.idx then
        return vim.schedule(function()
            cb(nil)
        end)
    end
    local args = vim.json.encode(vim.tbl_extend("force", settings, { exclude = opts and opts.exclude or {} }))
    return vim.system(
        { vim.v.progpath, "-l", script, "--" .. mode, root, state.dir, args },
        {},
        vim.schedule_wrap(function(res)
            if res.code ~= 0 then
                return vim.notify(("m2v: %s failed\n%s"):format(mode, res.stderr or ""), vim.log.levels.ERROR)
            end
            local out = vim.json.decode(res.stdout)
            for _, group in ipairs(out) do
                for _, chunk in ipairs(group.chunks) do
                    chunk[1] = vim.fs.joinpath(root, chunk[1])
                end
            end
            cb(out)
        end)
    )
end

-- Clusters of near-duplicate chunks in root's index, found by a background process.
-- cb gets { chunks = { { path, start, end } ... }, max } with absolute paths, 1-based inclusive
-- lines and max the best pair cosine, best first; nil while root has no index yet.
---@param root string
---@param cb fun(clusters: { chunks: [string, integer, integer][], max: number }[]?)
---@param opts? m2v.ReportOpts
---@return vim.SystemObj?
function M.dupes(root, cb, opts)
    return report(
        "dupes",
        root,
        { threshold = M.config.dupes.threshold, min_lines = M.config.dupes.min_lines },
        cb,
        opts
    )
end

-- Topics of root's index: chunks clustered by meaning, each labelled by its most distinctive
-- words, found by a background process. cb gets { label, chunks = { { path, start, end,
-- similarity, first line } ... } } largest first, chunks most central first; nil while root has
-- no index yet.
---@param root string
---@param cb fun(topics: { label: string, chunks: [string, integer, integer, number, string][] }[]?)
---@param opts? m2v.ReportOpts
---@return vim.SystemObj?
function M.topics(root, cb, opts)
    return report("topics", root, { k = M.config.topics.k }, cb, opts)
end

local timers = {}
vim.api.nvim_create_autocmd("BufWritePost", {
    group = vim.api.nvim_create_augroup("m2v", { clear = true }),
    callback = function(ev)
        local root = M.root(ev.buf)
        if not root or not roots[root] then
            return
        end
        cache_clear(roots[root])
        timers[root] = timers[root] or vim.uv.new_timer()
        timers[root]:start(
            M.config.rebuild_delay_ms,
            0,
            vim.schedule_wrap(function()
                M.build(root)
            end)
        )
    end,
})

local function validate(opts)
    for key, kind in pairs({
        model = "string",
        max_tokens = "number",
        max_file_bytes = "number",
        chunk = "table",
        root_markers = "table",
        rrf_k = "number",
        depth = "number",
        min_similarity = "number",
        lexical = "table",
        dupes = "table",
        topics = "table",
        rebuild_delay_ms = "number",
        cache_size = "number",
        cache_ttl_ms = "number",
        workers = "number",
        picker = "table",
    }) do
        vim.validate("m2v." .. key, opts[key], kind, true)
    end
    for _, section in ipairs({ "chunk", "lexical", "dupes", "topics" }) do
        for key, value in pairs(opts[section] or {}) do
            vim.validate(("m2v.%s.%s"):format(section, key), value, "number")
        end
    end
    local picker = opts.picker or {}
    for key, kind in pairs({ n = "number", roots = "table", min_live_words = "number", test_patterns = "table" }) do
        vim.validate("m2v.picker." .. key, picker[key], kind, true)
    end
    vim.validate("m2v.picker.ui", picker.ui, function(v)
        return v == nil or v == "auto" or v == "quickfix"
    end, '"auto" or "quickfix"')
end

local function configure(opts)
    validate(opts)
    M.config = vim.tbl_deep_extend("force", M.config, opts)
    -- not yet loaded: the picker merges M.config.picker itself on load
    local picker = package.loaded["m2v.picker"]
    if type(picker) == "table" then
        picker.config = vim.tbl_deep_extend("force", picker.config, opts.picker or {})
    end
end

configure(vim.g.m2v or {})

--- Merges opts over the defaults and vim.g.m2v. Optional: the plugin works without it.
---@param opts? table any subset of m2v.Config
function M.setup(opts)
    configure(opts or {})
end

return M
