-- Newsstand: Image Cache Utilities
-- Downloads and caches remote images to disk. Provides helper functions to
-- rewrite remote <img src> URLs in HTML to local filenames, and to strip
-- publisher-injected width/height/style attributes so CSS can control layout.
--
-- Public API:
--   Images.IMAGE_DIR                    path to the image cache directory
--   Images.downloadImage(url)           → local filename (relative to IMAGE_DIR) or nil
--   Images.localizeImages(html)         → html with remote src rewritten to local filenames
--   Images.constrainImages(html)        → html with width/height/style stripped from

local DataStorage = require("datastorage")
local Plugindir   = require("modules/data/plugindir")
local lfs         = require("libs/libkoreader-lfs")
local logger      = require("logger")

local IMAGE_DIR = Plugindir.BASE_DIR .. "/images"
lfs.mkdir(IMAGE_DIR)  -- no-op if already exists

-- Non-cryptographic hash → stable 8-char hex filename prefix.
local function urlHash(url)
    local h = 5381
    for i = 1, #url do
        h = ((h * 33) + url:byte(i)) % 0x100000000
    end
    return string.format("%08x", h)
end

-- Best-effort extension extraction; defaults to "jpg".
local function guessExt(url)
    return url:match("%.(%a%a%a?%a?)%?")
        or url:match("%.(%a%a%a?%a?)$")
        or "jpg"
end

-- Decode HTML entities in a URL extracted from an src attribute.
local function decodeUrl(url)
    return url:gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">")
              :gsub("&quot;", '"'):gsub("&apos;", "'")
end

-- Validate that a URL is http/https (upgrading protocol-relative "//" URLs).
-- Returns the normalized URL, or nil if it can't be used for a network request.
local function validHttpUrl(url)
    if not url or url == "" then return nil end
    if not url:match("^https?://") then
        if url:match("^//") then url = "https:" .. url end
        if not url:match("^https?://") then return nil end
    end
    return url
end

-- ── Download backend ────────────────────────────────────────────────────────
local function downloadImageLuaSec(url, fpath)
    -- Guard against URLs LuaSocket can't parse (empty, nil, missing scheme,
    -- or a bad redirect target).  socket.url.parse errors inside ssl.https.
    if not url or url == "" then return false end
    if not url:match("^https?://") then
        if url:match("^//") then url = "https:" .. url end
        if not url:match("^https?://") then return false end
    end

    local https      = require("ssl.https")
    local ltn12      = require("ltn12")
    local socketutil = require("socketutil")

    local MAX_RETRIES = 2
    local sink, ok, code, headers

    for attempt = 1, MAX_RETRIES + 1 do
        local current_url = url
        local net_err = false
        for _ = 1, 3 do
            sink = {}
            socketutil:set_timeout(
                socketutil.LARGE_BLOCK_TIMEOUT,
                socketutil.LARGE_TOTAL_TIMEOUT
            )
            local req_ok, req_code, req_headers = false, nil, nil
            local pcall_ok = pcall(function()
                req_ok, req_code, req_headers = https.request{
                    url  = current_url,
                    sink = ltn12.sink.table(sink),
                }
            end)
            socketutil:reset_timeout()
            if not pcall_ok then
                net_err = true
                break
            end
            ok, code, headers = req_ok, req_code, req_headers

            if not ok then
                net_err = true
                break
            end
            if code == 301 or code == 302 or code == 303
            or code == 307 or code == 308 then
                local location = headers and headers["location"]
                if not location or location == "" then
                    logger.warn("Newsstand: redirect with no Location:", url, code)
                    return false
                end
                -- Fix protocol-relative redirect targets; reject anything
                -- LuaSocket can't parse (would crash inside ssl.https).
                if location:match("^//") then location = "https:" .. location end
                if not location:match("^https?://") then
                    logger.warn("Newsstand: can't follow redirect:", location)
                    return false
                end
                logger.dbg("Newsstand: image redirect", code, "→", location)
                current_url = location
            else
                break
            end
        end

        if net_err then
            if attempt <= MAX_RETRIES then
                logger.dbg("Newsstand: image retry", attempt, "for:", url, code)
                os.execute("sleep 1")
            else
                logger.warn("Newsstand: image download error:", url, code)
                return false
            end
        elseif code ~= 200 then
            logger.warn("Newsstand: image download failed:", url, "HTTP", code)
            return false
        else
            break  -- success
        end
    end

    local f = io.open(fpath .. ".part", "wb")
    if not f then return false end
    local write_ok, write_err = pcall(function()
        f:write(table.concat(sink))
    end)
    f:close()
    if not write_ok then
        os.remove(fpath .. ".part")
        logger.warn("Newsstand: image write failed:", fpath, write_err)
        return false
    end
    return os.rename(fpath .. ".part", fpath) and true or false
end

-- Where downloadImage(url) stores its file.
local function imagePath(url)
    url = decodeUrl(url)
    return IMAGE_DIR .. "/" .. urlHash(url) .. "." .. guessExt(url)
end

-- Like downloadImage but never makes a network request: returns the local
-- filename only if the image is already cached on disk, otherwise nil.
local function downloadImageCached(url)
    local fpath = imagePath(url)
    local f = io.open(fpath, "rb")
    if f then f:close(); return fpath:match("([^/]+)$") end
    return nil
end

-- ── Public download function ─────────────────────────────────────────────────
-- Download one image URL into IMAGE_DIR.  Returns the local filename (relative
-- to IMAGE_DIR) on success, or nil on failure.  Already-cached files are
-- returned immediately without a network request.
local function downloadImage(url)
    url = validHttpUrl(url)
    if not url then return nil end
    url = decodeUrl(url)

    local fpath = imagePath(url)

    -- Cache hit
    local f = io.open(fpath, "rb")
    if f then f:close(); return fpath:match("([^/]+)$") end

    local ok = downloadImageLuaSec(url, fpath)
    if ok then
        logger.dbg("Newsstand: cached image", fname, "from:", url)
        return fname
    else
        logger.warn("Newsstand: image download failed:", url)
        return nil
    end
end

-- Strip width/height/style attributes from  tags so CSS max-width can
-- take effect.  Publishers often embed explicit pixel dimensions that make
-- images overflow the viewport regardless of what the stylesheet says.
local function constrainImages(html)
    return html:gsub("(<[Ii][Mm][Gg]%s)([^>]*)(>)", function(open, attrs, close)
        attrs = attrs:gsub('%s*width%s*=%s*"[^"]*"', "")
        attrs = attrs:gsub("%s*width%s*=%s*'[^']*'", "")
        attrs = attrs:gsub('%s*height%s*=%s*"[^"]*"', "")
        attrs = attrs:gsub("%s*height%s*=%s*'[^']*'", "")
        attrs = attrs:gsub('%s*style%s*=%s*"[^"]*"', "")
        attrs = attrs:gsub("%s*style%s*=%s*'[^']*'", "")
        return open .. attrs .. close
    end)
end

-- Return the sorted list of unique local image filenames referenced by html.
-- After localizeImages() has run, src values are bare basenames (e.g.
-- "a1b2c3d4.jpg"); remote URLs contain "/" and are naturally excluded by the
-- negated character class, so they never appear here.
local function referencedFilenames(html)
    local files = {}
    for fname in html:gmatch('[Ss][Rr][Cc]%s*=%s*"([^"/]+)"') do files[fname] = true end
    for fname in html:gmatch("[Ss][Rr][Cc]%s*=%s*'([^'/]+)'") do files[fname] = true end
    local result = {}
    for fname in pairs(files) do table.insert(result, fname) end
    table.sort(result)
    return result
end

-- Rewrite every remote <img src="https?://..."> in html to a local filename
-- relative to IMAGE_DIR.  Handles both double- and single-quoted src values.
-- When `lazy` is true, only images already cached on disk are localized;
-- remote URLs are left untouched so no network request is made.
local function localizeImages(html, lazy)
    local downloader = lazy and downloadImageCached or downloadImage
    -- double-quoted src
    html = html:gsub('([Ss][Rr][Cc]%s*=%s*)"(https?://[^"]+)"', function(eq, url)
        local fname = downloader(url)
        return eq .. '"' .. (fname or url) .. '"'
    end)
    -- single-quoted src
    html = html:gsub("([Ss][Rr][Cc]%s*=%s*)'(https?://[^']+)'", function(eq, url)
        local fname = downloader(url)
        return eq .. "'" .. (fname or url) .. "'"
    end)
    return html
end

return {
    IMAGE_DIR           = IMAGE_DIR,
    downloadImage       = downloadImage,
    imagePath           = imagePath,
    localizeImages      = localizeImages,
    constrainImages     = constrainImages,
    referencedFilenames = referencedFilenames,
}
