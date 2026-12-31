-- Newsstand: Article Cache
-- Persists the last-fetched article list to disk so the plugin opens
-- instantly without a network round-trip.
--
-- Public API:
--   Cache.loadArticles(max_age_days)    → articles table (empty if stale or missing)
--   Cache.saveArticles(articles)        persists articles + last_fetched_at timestamp
--   Cache.clearCache()                  wipes articles, timestamp, and all images
--   Cache.cleanOrphanedImages(articles) deletes cached images not in article list
--
-- All reads/writes go directly to disk via io.open/load, bypassing LuaSettings.
-- KOReader's LuaSettings caches settings objects by file path internally, so
-- going through it (even with _settings = nil) can return stale in-memory data
-- within the same KOReader session after the plugin has been closed and reopened.

local DataStorage = require("datastorage")
local Images      = require("modules/data/images")
local Plugindir   = require("modules/data/plugindir")
local lfs         = require("libs/libkoreader-lfs")
local logger      = require("logger")

local CACHE_FILE = Plugindir.BASE_DIR .. "/cache.lua"
local IMAGE_DIR  = Images.IMAGE_DIR

-- Serialize a Lua table to Lua source code that load() can parse.
-- Handles strings, numbers, booleans, nil, and nested tables.
local function serialize(value)
    local t = type(value)
    if t == "string" then
        return string.format("%q", value)
    elseif t == "number" or t == "boolean" then
        return tostring(value)
    elseif t == "nil" then
        return "nil"
    elseif t == "table" then
        local parts = {"{"}
        local first = true
        for k, v in pairs(value) do
            if not first then
                table.insert(parts, ",")
            end
            first = false
            local kstr
            if type(k) == "number" then
                kstr = "[" .. k .. "]"
            else
                kstr = "[" .. string.format("%q", k) .. "]"
            end
            table.insert(parts, kstr .. "=" .. serialize(v))
        end
        table.insert(parts, "}")
        return table.concat(parts)
    else
        -- functions, userdata, threads: serialise as nil
        return "nil"
    end
end

-- Ensure the parent directory of CACHE_FILE exists.
local function ensureCacheDir()
    local dir = CACHE_FILE:match("^(.*)[/\\][^/\\]*$")
    if dir and dir ~= "" then
        local ok, err = lfs.mkdir(dir)
        if not ok and not err:find("exist") then
            logger.warn("Newsstand: could not create cache dir:", dir, err)
        end
    end
end

-- Write a table directly to the cache file via io.open, bypassing
-- LuaSettings entirely.  Serialises to a string first so the original
-- cache file is never truncated if serialisation fails.
local function writeCacheFile(data)
    local ok, lua = pcall(serialize, data)
    if not ok then
        logger.warn("Newsstand: cache serialisation failed:", lua)
        return false
    end
    local content = "return " .. lua .. "\n"

    ensureCacheDir()

    local f = io.open(CACHE_FILE, "w")
    if not f then
        logger.warn("Newsstand: could not open cache file for writing:", CACHE_FILE)
        return false
    end
    local ok, writeErr = pcall(function()
        f:write(content)
        f:close()
    end)
    if not ok then
        logger.warn("Newsstand: failed to write cache file:", writeErr)
        return false
    end
    return true
end

local Cache = {}

-- Returns the cached article list, filtering out articles older than
-- max_age_days on a per-article basis.  Pass 0 or nil to skip age filtering.
-- Always reads fresh from disk via load() so the main process never serves
-- stale data after a background subprocess has written fresh articles to the
-- cache file.
function Cache.loadArticles(max_age_days)
    local all = {}
    local f = io.open(CACHE_FILE, "r")
    if f then
        local content = f:read("*a")
        f:close()
        if content and content ~= "" then
            local chunk, loadErr = load(content, CACHE_FILE, "t")
            if chunk then
                local ok, data = pcall(chunk)
                if ok and type(data) == "table" and data.articles then
                    all = data.articles
                end
            end
        end
    end
    if not max_age_days or max_age_days <= 0 then return all end

    local cutoff = os.time() - max_age_days * 86400
    local fresh  = {}
    for _, art in ipairs(all) do
        if art.saved or (art.fetched_at or 0) >= cutoff then
            table.insert(fresh, art)
        end
    end
    return fresh
end

-- Persists articles to disk.  Stamps any article that lacks a fetched_at
-- timestamp with the current time (new articles from this fetch cycle).
-- Writes directly to the cache file via io.open (not LuaSettings) so the
-- data is immediately visible to Cache.loadArticles() within the same
-- KOReader session, even after the plugin has been closed and reopened.
function Cache.saveArticles(articles)
    local now = os.time()
    for _, art in ipairs(articles) do
        if not art.fetched_at then
            art.fetched_at = now
        end
    end
    local ok = writeCacheFile({ articles = articles, last_fetched_at = now })
    if not ok then
        logger.warn("Newsstand: cache write failed, articles may not persist")
    end
end

-- Wipes the article cache and all cached images, preserving saved articles.
-- After this call loadArticles() returns only saved articles until the next fetch.
function Cache.clearCache()
    local all = { articles = {}, last_fetched_at = nil }
    local f = io.open(CACHE_FILE, "r")
    if f then
        local content = f:read("*a")
        f:close()
        if content and content ~= "" then
            local chunk, loadErr = load(content, CACHE_FILE, "t")
            if chunk then
                local ok, data = pcall(chunk)
                if ok and type(data) == "table" then
                    all = data
                end
            end
        end
    end

    local saved = {}
    if type(all.articles) == "table" then
        for _, art in ipairs(all.articles) do
            if art.saved then
                table.insert(saved, art)
            end
        end
    end

    writeCacheFile({ articles = #saved > 0 and saved or nil, last_fetched_at = nil })

    -- Build set of image files still needed by saved articles
    local keep = {}
    for _, art in ipairs(saved) do
        if art.image_path then
            local fname = art.image_path:match("([^/]+)$")
            if fname then keep[fname] = true end
        end
        if art.content then
            for _, fname in ipairs(Images.referencedFilenames(art.content)) do
                keep[fname] = true
            end
        end
    end

    local ok = lfs.attributes(IMAGE_DIR, "mode") == "directory"
    if not ok then return saved end
    for fname in lfs.dir(IMAGE_DIR) do
        if fname ~= "." and fname ~= ".." and not keep[fname] then
            local path = IMAGE_DIR .. "/" .. fname
            local removed, err = os.remove(path)
            if not removed then
                logger.warn("Newsstand: could not remove cached image:", path, err)
            end
        end
    end
    return saved
end

-- Returns the set of dismissed article links (articles the user deleted after
-- reading).  These are excluded from future fetches so they don't reappear.
function Cache.loadDismissed()
    local f = io.open(CACHE_FILE, "r")
    if f then
        local content = f:read("*a")
        f:close()
        if content and content ~= "" then
            local chunk, loadErr = load(content, CACHE_FILE, "t")
            if chunk then
                local ok, data = pcall(chunk)
                if ok and type(data) == "table" then
                    return data.dismissed or {}
                end
            end
        end
    end
    return {}
end

-- Persists the dismissed link set.
function Cache.saveDismissed(dismissed)
    local f = io.open(CACHE_FILE, "r")
    local existing = { articles = {}, last_fetched_at = nil, dismissed = {} }
    if f then
        local content = f:read("*a")
        f:close()
        if content and content ~= "" then
            local chunk, loadErr = load(content, CACHE_FILE, "t")
            if chunk then
                local ok, data = pcall(chunk)
                if ok and type(data) == "table" then
                    existing = data
                end
            end
        end
    end
    existing.dismissed = dismissed
    writeCacheFile(existing)
end

-- Deletes image files in IMAGE_DIR that are not referenced by any article.
-- Called after every fetch so the image cache doesn't grow unboundedly.
function Cache.cleanOrphanedImages(articles)
    -- Build a set of filenames still in use (thumbnails + inline images)
    local live = {}
    for _, art in ipairs(articles) do
        if art.image_path then
            local fname = art.image_path:match("([^/]+)$")
            if fname then live[fname] = true end
        end
        -- Inline images already localized into content HTML
        if art.content then
            for _, fname in ipairs(Images.referencedFilenames(art.content)) do
                live[fname] = true
            end
        end
    end

    -- Walk IMAGE_DIR and remove anything not in the live set
    local ok = lfs.attributes(IMAGE_DIR, "mode") == "directory"
    if not ok then return end

    for fname in lfs.dir(IMAGE_DIR) do
        if fname ~= "." and fname ~= ".." and not live[fname] then
            local path = IMAGE_DIR .. "/" .. fname
            local removed, err = os.remove(path)
            if removed then
                logger.dbg("Newsstand: removed orphan image:", fname)
            else
                logger.warn("Newsstand: could not remove orphan image:", path, err)
            end
        end
    end
end

return Cache
