-- Newsstand: Parser Module
-- Async HTTP fetcher + XML parser that normalises RSS 2.0 and Atom feeds into
-- a flat article list.  For feeds that only publish summaries, full-text HTML
-- is fetched via the FiveFilters API when the article is first opened.
--
-- Public API:
--   Parser.fetchAll(feeds, on_success, on_error, on_progress, on_status)
--     feeds       – array of { name, url } from Config.getFeeds()
--     on_success  – function(articles, errors)
--     on_error    – function(message) called only when ALL feeds fail
--     on_progress – function(name, i, total) called before each feed fetch
--     on_status   – function(message) called with a raw status string
--
--   Parser.parse(raw_xml)
--     Returns (result, nil) on success or (nil, error_string) on failure.
--     result = { feed_title = string, articles = { {title, link, snippet,
--                                                   content, image_url}, ... } }

local Config     = require("modules/data/config")
local logger     = require("logger")
local NetworkMgr = require("ui/network/manager")
local util       = require("util")
local _          = require("gettext")

local Parser = {}

-- Session-level cache of full-text extraction results, keyed by article URL.
-- Prevents hitting the extractor twice for the same URL within one session
-- (e.g. the same article appearing in multiple feeds, or re-opening an article).
-- Only successful extractions are cached; failures are retried on next call.
local _session_ft_cache = {}

-- ── _fetchRaw ─────────────────────────────────────────────────────────────────
-- Synchronous HTTPS GET. Returns (body_string, nil) on success or
-- (nil, error_string) on failure.  Must be called from within a
-- NetworkMgr:runWhenOnline() closure.

local function _fetchRaw(url)
    local https      = require("ssl.https")
    local ltn12      = require("ltn12")
    local socketutil = require("socketutil")
    local sink = {}
    socketutil:set_timeout(
        socketutil.LARGE_BLOCK_TIMEOUT,
        socketutil.LARGE_TOTAL_TIMEOUT
    )

    local MAX_REDIRECTS = 5
    local current_url = url
    local ok, code, headers, status

    for _ = 1, MAX_REDIRECTS + 1 do
        sink = {}
        local a, b
        ok, code, a, b = https.request{
            url  = current_url,
            sink = ltn12.sink.table(sink),
        }
        socketutil:reset_timeout()

        -- lua-sec returns (ok, code, headers, status) on some builds and
        -- (ok, code, status_line, headers) on others.  Normalize so that
        -- `headers` is always the response table and `status` a string.
        if type(a) == "table" then
            headers, status = a, b
        else
            headers, status = b, a
        end
        headers = headers or {}

        if not ok then return nil, tostring(code) end
        if code == 200 then
            return table.concat(sink), nil
        end
        if code == 301 or code == 302 or code == 303
        or code == 307 or code == 308 then
            local location = headers and headers["location"]
            if location and location ~= "" then
                if location:match("^//") then location = "https:" .. location end
                current_url = location
            else
                return nil, "HTTP " .. tostring(code) .. " redirect with no Location"
            end
        else
            return nil, "HTTP " .. tostring(code) .. " – " .. tostring(status)
        end
    end

    return nil, "HTTP redirect limit exceeded"
end

-- ── Full-text helpers ─────────────────────────────────────────────────────────

-- Strip HTML tags and return the length of the remaining plain text.
local function _plainLength(html)
    if not html or html == "" then return 0 end
    local plain = html:gsub("<[^>]+>", ""):gsub("%s+", " ")
    return #(plain:match("^%s*(.-)%s*$") or "")
end

-- Return true when the HTML looks like a truncated summary – i.e. it ends with
-- a "Read full article / Read more / Continue reading" style link, which
-- publishers like Ars Technica inject to drive traffic back to their site.
local TRUNCATION_PATTERNS = {
    "read full article",
    "read the full article",
    "read more",
    "continue reading",
    "full story",
    "see full article",
}
local function _isTruncated(html)
    if not html or html == "" then return false end
    local lower = html:lower()
    for _, pat in ipairs(TRUNCATION_PATTERNS) do
        if lower:find(pat, 1, true) then return true end
    end
    return false
end

local function _needsFullText(art)
    return _plainLength(art.content) < 2000 or _isTruncated(art.content)
end

-- Extract a tag's inner content from an XML/HTML block.
-- Handles both CDATA-wrapped and plain text values.
-- Uses [%s%S] so the lazy match crosses newlines.
local function _extractXmlTag(block, tag)
    local value = block:match("<" .. tag .. "[^>]*>([%s%S]-)</" .. tag .. ">")
    if not value then return nil end
    value = value:match("^%s*(.-)%s*$")
    local cdata = value:match("^<!%[CDATA%[([%s%S]*)%]%]>$")
    return cdata or value
end

-- Remove unsafe HTML: block-level dangerous tags (script, iframe, …) and
-- inline event handlers / javascript: URLs.
local function _sanitizeHtml(html)
    if type(html) ~= "string" or html == "" then return html end
    for _, tag in ipairs({"script", "style", "iframe", "object", "embed", "noscript"}) do
        -- [%s%S]- crosses newlines inside block-tag content
        html = html:gsub("<" .. tag .. "[^>]*>[%s%S]-</" .. tag .. ">", "")
        html = html:gsub("<" .. tag .. "[^>]*/>", "")
    end
    -- Event handler attributes (onclick=, onload=, …)
    html = html:gsub("%s+on[%w_%-]+%s*=%s*\"[^\"]*\"", "")
    html = html:gsub("%s+on[%w_%-]+%s*=%s*'[^']*'", "")
    -- Neutralise javascript: href/src values
    html = html:gsub("(href%s*=%s*\")javascript:[^\"]*\"", "%1\"")
    html = html:gsub("(href%s*=%s*')javascript:[^']*'",    "%1'")
    html = html:gsub("(src%s*=%s*\")javascript:[^\"]*\"",  "%1\"")
    html = html:gsub("(src%s*=%s*')javascript:[^']*'",     "%1'")
    return html
end

-- ── Text helpers ─────────────────────────────────────────────────────────────

-- Encode a Unicode code point as a UTF-8 string.
local function utf8char(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(
            0xC0 + math.floor(cp / 0x40),
            0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(
            0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40,
            0x80 + cp % 0x40)
    elseif cp < 0x110000 then
        return string.char(
            0xF0 + math.floor(cp / 0x40000),
            0x80 + math.floor(cp / 0x1000) % 0x40,
            0x80 + math.floor(cp / 0x40) % 0x40,
            0x80 + cp % 0x40)
    end
    return ""
end

-- Decode HTML/XML numeric and named character entities.
local function decodeEntities(s)
    if not s or s == "" then return s end
    s = s:gsub("&#(%d+);", function(n)
        local cp = tonumber(n)
        return cp and cp >= 32 and utf8char(cp) or ""
    end)
    s = s:gsub("&#[xX](%x+);", function(h)
        local cp = tonumber(h, 16)
        return cp and cp >= 32 and utf8char(cp) or ""
    end)
    s = s:gsub("&nbsp;",  " ")
    s = s:gsub("&lt;",    "<")
    s = s:gsub("&gt;",    ">")
    s = s:gsub("&quot;",  '"')
    s = s:gsub("&apos;",  "'")
    s = s:gsub("&amp;",   "&")  -- must be last to avoid double-decoding
    return s
end

-- Convert HTML to plain text while preserving paragraph structure.
-- Block-level elements become blank lines; <br> becomes a single newline;
-- <li> items get a bullet prefix.  All remaining tags are stripped and
-- common HTML entities are decoded.
local function htmlToText(s)
    if not s or s == "" then return "" end
    -- Block-level elements → paragraph breaks
    s = s:gsub("<[hH][1-6][^>]*>",    "\n\n")   -- heading open
    s = s:gsub("</[hH][1-6]>",        "\n\n")   -- heading close
    s = s:gsub("<[pP][^>]*>",         "\n\n")   -- <p>
    s = s:gsub("</[pP]>",             "\n\n")   -- </p>
    s = s:gsub("<[dD][iI][vV][^>]*>", "\n\n")   -- <div>
    s = s:gsub("<[bB][rR]%s*/?>",     "\n")     -- <br> / <br/>
    s = s:gsub("<[lL][iI][^>]*>",     "\n\x95 ") -- <li>  (\x95 = bullet)
    -- Strip all remaining tags
    s = s:gsub("<[^>]+>", "")
    -- Decode HTML entities (numeric, hex, and named)
    s = decodeEntities(s)
    -- Normalise whitespace while preserving paragraph breaks
    s = s:gsub("[ \t\r]+", " ")    -- collapse horizontal whitespace
    s = s:gsub(" *\n *",    "\n")  -- trim spaces around newlines
    s = s:gsub("\n\n\n+",   "\n\n") -- at most one blank line between paragraphs
    s = s:match("^%s*(.-)%s*$")    -- trim leading/trailing whitespace
    return s
end

-- Safely coerce a feed XML value to a plain string.
-- Handles plain strings, reduced text values (v[1]), and <author><name>..</name></author>
-- tables (v.name).  Returns "" for anything that isn't a usable string.
local function toStr(v)
    if type(v) == "string" then return v end
    if type(v) == "table" then
        if type(v[1]) == "string" then return v[1] end
        if type(v.name) == "string" then return v.name end
        return ""
    end
    return tostring(v)
end

-- Extract article author from feed XML fields or full-text HTML.
-- Checks (in order): RSS <dc:creator>, <itunes:author>, <author>;
-- Atom <author><name>...</name></author> (raw.author = {name=...});
-- fallback: <meta name="author"> / <meta property="article:author"> in HTML.
local function _extractAuthor(raw, content_html)
    -- RSS <dc:creator>, <itunes:author>, <author> (usually plain text)
    if type(raw) == "table" then
        for _, key in ipairs({"dc:creator", "itunes:author", "author"}) do
            local v = raw[key]
            if v then
                local s = toStr(v)
                s = decodeEntities(s):gsub("%s+", " "):match("^%s*(.-)%s*$")
                if s ~= "" then
                    return s
                end
            end
        end
        -- Atom <author><name>...</name></author> -> raw.author = { name = "..." }
        -- (or an array of such tables when multiple authors)
        local a = raw.author
        if type(a) == "table" then
            local first = a[1] and a[1] or a
            local s = toStr(first)
            s = decodeEntities(s):gsub("%s+", " "):match("^%s*(.-)%s*$")
            if s ~= "" then
                return s
            end
        end
    end
    -- Fallback: <meta name="author" content="...">
    --         <meta property="article:author" content="...">
    if type(content_html) == "string" and content_html ~= "" then
        local m = content_html:match('<meta[^>]+name%s*=%s*["\']author["\'][^>]+content%s*=%s*["\']([^"\']+)["\']')
        if not m then
            m = content_html:match('<meta[^>]+property%s*=%s*["\']article:author["\'][^>]+content%s*=%s*["\']([^"\']+)["\']')
        end
        if m then
            return decodeEntities(m):gsub("%s+", " "):match("^%s*(.-)%s*$")
        end
    end
    return nil
end

-- Extract the domain/host from a URL for use as a fallback source name
-- (e.g. "theguardian.com" from "https://www.theguardian.com/article/...").
local function _extractDomain(url)
    if not url or url == "" then return nil end
    local host = url:match("^https?://([^/]+)")
    if not host then return nil end
    host = host:gsub("^www%.", "")
    return host ~= "" and host or nil
end

-- Extract the news provider / site name from full-page HTML meta tags.
-- Checks: og:site_name, then application-name.
local function _extractSource(content_html)
    if type(content_html) ~= "string" or content_html == "" then return nil end
    local m = content_html:match('<meta[^>]+property%s*=%s*["\']og:site_name["\'][^>]+content%s*=%s*["\']([^"\']+)["\']')
    if not m then
        m = content_html:match('<meta[^>]+name%s*=%s*["\']application-name["\'][^>]+content%s*=%s*["\']([^"\']+)["\']')
    end
    if m then
        return decodeEntities(m):gsub("%s+", " "):match("^%s*(.-)%s*$")
    end
    return nil
end

-- Extract the publication date from full-text HTML meta tags.
-- Checks: article:published_time, then date, then <time datetime="...">.
local function _extractDate(content_html)
    if type(content_html) ~= "string" or content_html == "" then return nil end
    local m = content_html:match('<meta[^>]+property%s*=%s*["\']article:published_time["\'][^>]+content%s*=%s*["\']([^"\']+)["\']')
    if not m then
        m = content_html:match('<meta[^>]+name%s*=%s*["\']date["\'][^>]+content%s*=%s*["\']([^"\']+)["\']')
    end
    if not m then
        m = content_html:match('<time[^>]+datetime%s*=%s*["\']([^"\']+)["\']')
    end
    if m then
        return decodeEntities(m):gsub("%s+", " "):match("^%s*(.-)%s*$")
    end
    return nil
end

-- Fetch the full-text HTML for a single article URL via the FiveFilters API.
-- FiveFilters returns a minimal RSS feed; we extract the first <item>'s
-- <description> as the full-text HTML.
-- Returns sanitized HTML and the page title, or nil on any failure
-- (keeps original content).
local function _fetchFullText(article_url, base_url)
    if not article_url or article_url == "" then return nil end

    -- Session dedup: if we already extracted this URL in this session,
    -- return the cached result instead of hitting the extractor again.
    local cached = _session_ft_cache[article_url]
    if cached then
        return cached.desc, cached.title
    end

    local encoded = util.urlEncode(article_url)
    if not encoded or encoded == "" then return nil end

    local ff_url = (base_url or "https://ftr.fivefilters.net/makefulltextfeed.php")
        .. "?step=3&fulltext=1&url=" .. encoded
        .. "&max=3&links=preserve&exc=1&submit=Create+Feed"

    local body, err = _fetchRaw(ff_url)
    if not body then
        logger.warn("Newsstand FiveFilters fetch failed:", err)
        return nil
    end
    if body:find("URL blocked", 1, true) then
        logger.warn("Newsstand FiveFilters URL blocked:", article_url)
        return nil
    end

    local item_block = body:match("<item[^>]*>([%s%S]-)</item>")
    if not item_block then return nil end

    local desc = _extractXmlTag(item_block, "description")
    if not desc or desc == "" then return nil end

    -- Extract the page title from the RSS item's <title> tag.
    local title = _extractXmlTag(item_block, "title")
    if title then
        title = decodeEntities(title):gsub("%s+", " "):match("^%s*(.-)%s*$")
    end

    -- XML-entity-decode the HTML payload when it isn't CDATA-wrapped
    desc = desc:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&")

    -- FiveFilters' own "unable to retrieve" placeholder
    if desc:lower():find("[unable to retrieve full-text content]", 1, true) then
        return nil
    end

    -- Remove the FiveFilters adblock-test footer paragraph
    desc = desc:gsub(
        "%s*<p>%s*<strong>%s*<a%s+href=\"https://blockads%.fivefilters%.org\">Adblock%s+test</a>"
        .. "%s*</strong>%s*<a%s+href=\"https://blockads%.fivefilters%.org/acceptable%.html\">"
        .. "%(Why%?%)</a>%s*</p>%s*",
        ""
    )

    desc = _sanitizeHtml(desc)
    if _plainLength(desc) < 100 then return nil end

    -- Cache successful extraction for session dedup.
    _session_ft_cache[article_url] = { desc = desc, title = title }
    return desc, title
end

-- ── On-demand full text ──────────────────────────────────────────────────────
-- True when the article still only has a short or truncated feed summary.
function Parser.needsFullText(art)
    return Config.getArticleSettings().fulltext_enabled
        and not art.ft_done
        and art.link ~= nil and art.link ~= ""
        and _needsFullText(art)
end

-- Fetch full text into `art` (modified in place).  Returns true on success.
-- On failure the summary is kept and the next open tries again.
-- When `force` is true, the extraction is attempted even if the user disabled
-- on-demand full text; used to open links tapped from within an article.
function Parser.ensureFullText(art, force)
    if not force and not Config.getArticleSettings().fulltext_enabled then return false end
    if not art.link or art.link == "" then return false end
    local full_html, page_title = _fetchFullText(art.link, Config.getArticleSettings().fulltext_url)
    if not full_html then return false end
    art.content   = full_html
    art.full_text = htmlToText(full_html)
    art.snippet   = art.full_text:gsub("\n+", " "):sub(1, 300)
    -- Extract the page title from the HTML so the reader's title bar shows
    -- the article name instead of a generic placeholder.  Prefer the RSS
    -- item <title> returned by the extractor; fall back to scanning the
    -- full-text HTML for a <title> tag.
    if not art.title or art.title == "" or art.title == _("Linked Article") then
        local t = page_title
        if not t or t == "" then
            t = full_html:match("<title[^>]*>([%s%S]-)</title>")
            if t then
                t = decodeEntities(t):gsub("%s+", " "):match("^%s*(.-)%s*$")
            end
        end
        if t and t ~= "" then
            art.title = t
        end
    end
    -- Populate source / author / date from the raw page HTML when they were
    -- not provided by the feed (e.g. for linked articles opened from within
    -- an article, which only have a URL at creation time).  FiveFilters only
    -- returns body content, so we fetch the raw page HTML separately to read
    -- its <head> meta tags.
    local need_meta = not art.source or art.source == ""
                   or not art.author or art.author == ""
                   or not art.date or art.date == ""
    local raw_html = nil
    if need_meta then
        raw_html = _fetchRaw(art.link)
    end
    if raw_html and raw_html ~= "" then
        if not art.source or art.source == "" then
            art.source = _extractSource(raw_html) or _extractDomain(art.link)
        end
        if not art.author or art.author == "" then
            art.author = _extractAuthor(nil, raw_html)
        end
        if not art.date or art.date == "" then
            art.date = _extractDate(raw_html)
        end
    else
        -- No raw HTML available (or not needed); fall back to domain for source.
        if not art.source or art.source == "" then
            art.source = _extractDomain(art.link)
        end
    end
    art.image_url = art.image_url
        or full_html:match('<img[^>]+src%s*=%s*"(https?://[^"]+)"')
        or full_html:match("<img[^>]+src%s*=%s*'(https?://[^']+)'")
    art.ft_done   = true
    return true
end

-- ── fetchAll ──────────────────────────────────────────────────────────────────
-- Fetch every feed in `feeds` sequentially (inside a single runWhenOnline
-- call so the WiFi dialog appears at most once) and combine all parsed
-- articles into a single flat list.  Full text is not downloaded here.
function Parser.fetchAll(feeds, on_success, on_error, on_progress, on_status, cached_by_link)
    local UIManager = require("ui/uimanager")

    -- Skip feeds the user has unchecked (not set to load).
    local active_feeds = {}
    for _, feed in ipairs(feeds) do
        if feed.include ~= false then
            table.insert(active_feeds, feed)
        else
            logger.dbg("Newsstand skipping unchecked feed:", feed.name)
        end
    end

    local function _doFetch()
        local all_articles = {}
        local errors       = {}

        -- ── Phase 1: fetch and parse every feed ──────────────────────────────
        for i, feed in ipairs(active_feeds) do
            if on_progress then on_progress(feed.name, i, #active_feeds) end
            -- Guard against a nil URL so one bad feed can't crash the whole batch
            if not feed.url or feed.url == "" then
                logger.warn("Newsstand feed has no URL:", feed.name)
                table.insert(errors, (feed.name or "unknown") .. ": no URL configured")
                if on_progress then on_progress(feed.name, i, #active_feeds) end
            else
                -- Ensure the URL has a scheme; stored URLs may omit it
                local url = feed.url:match("^https?://") and feed.url
                            or ("https://" .. feed.url)
                logger.info("Newsstand fetching:", url)

                -- Wrap fetch + parse in pcall so one feed's crash doesn't kill the batch.
                local ok, result_or_err, err_detail = pcall(function()
                    local raw_xml, fetch_err = _fetchRaw(url)
                    if not raw_xml then
                        return nil, fetch_err
                    end
                    local result, parse_err = Parser.parse(raw_xml)
                    if not result then
                        return nil, tostring(parse_err)
                    end
                    return result, nil
                end)
                if not ok then
                    -- pcall caught a Lua error (crash) inside the fetch/parse.
                    logger.warn("Newsstand fetch crashed for", feed.name, ":", tostring(result_or_err))
                    table.insert(errors, feed.name .. ": " .. tostring(result_or_err))
                elseif result_or_err == nil then
                    -- Fetch or parse returned an error; err_detail carries the message.
                    local msg = err_detail or "unknown error"
                    logger.warn("Newsstand feed failed for", feed.name, ":", msg)
                    table.insert(errors, feed.name .. ": " .. msg)
                else
                    local result = result_or_err
                    logger.info("Newsstand fetch OK:", feed.name)
                    -- Respect the configured per-feed limit
                    local limit = Config.getArticleSettings().items_per_feed
                    while #result.articles > limit do
                        table.remove(result.articles)
                    end
                    if #result.articles == 0 then
                        logger.warn("Newsstand feed returned 0 articles:", feed.name, url)
                    end
                    for _, article in ipairs(result.articles) do
                        article.source = feed.name
                        table.insert(all_articles, article)
                    end
                end
            end
        end

        -- ── Deduplicate articles across feeds ─────────────────────────────────
        -- The same article can appear in multiple feeds (e.g. the same news
        -- provider added twice).  Drop duplicates keyed by link URL; fall back
        -- to title when no link is available.  Keep the first occurrence.
        local seen    = {}
        local unique  = {}
        for _, art in ipairs(all_articles) do
            local key = art.link and art.link ~= "" and art.link
                or (art.title and art.title ~= "" and ("title:" .. art.title))
            if not key then
                -- No link and no title — keep it (can't dedupe).
                table.insert(unique, art)
            elseif not seen[key] then
                seen[key] = true
                table.insert(unique, art)
            else
                logger.dbg("Newsstand dropping duplicate:", art.title or art.link)
            end
        end
        all_articles = unique

        -- Full text is fetched when an article is opened (see
        -- Parser.ensureFullText).  Here we only restore text that was already
        -- extracted, so a refresh doesn't replace it with the feed summary.
        if Config.getArticleSettings().fulltext_enabled and cached_by_link then
            for _, art in ipairs(all_articles) do
                local cached = cached_by_link[art.link]
                if cached and (cached.ft_done
                    or (_needsFullText(art) and _plainLength(cached.content) >= 2000))
                then
                    art.content   = cached.content
                    art.full_text = cached.full_text
                    art.snippet   = cached.snippet
                    art.image_url = art.image_url or cached.image_url
                    art.ft_done   = true
                end
            end
        end

        if #all_articles == 0 and #errors > 0 then
            if on_error then on_error(table.concat(errors, "\n")) end
        else
            if on_success then on_success(all_articles, errors) end
        end
    end  -- _doFetch

    if NetworkMgr:isConnected() then
        -- Already online — skip runWhenOnline entirely so no popup appears.
        _doFetch()
    else
        -- WiFi is off — let NetworkMgr prompt the user to connect.
        -- Once connected, close the "Connected" InfoMessage (tag = "NetworkMgr")
        -- before starting the blocking fetch, otherwise it covers our progress.
        NetworkMgr:runWhenOnline(function()
            UIManager:nextTick(function()
                for i = #UIManager._window_stack, 1, -1 do
                    local w = UIManager._window_stack[i]
                    if w and w.widget and w.widget.tag == "NetworkMgr" then
                        UIManager:close(w.widget)
                        break
                    end
                end
                _doFetch()
            end)
        end)
    end
end

-- ── parse helpers ─────────────────────────────────────────────────────────────

-- Extract the src URL of the first  element found in an HTML string.
local function firstImageUrl(html)
    if not html then return nil end
    return html:match('<img[^>]+src%s*=%s*"(https?://[^"]+)"')
        or html:match("<img[^>]+src%s*=%s*'(https?://[^']+)'")
end

-- Upgrade a protocol-relative URL so it can be downloaded.
local function upgradeProtocolRelative(url)
    if url:match("^//") then return "https:" .. url end
    return url
end

-- Extract the best thumbnail URL for an item, preferring explicit media
-- namespace / enclosure declarations over scraping the HTML body.
local function extractThumbnailUrl(raw, content)
    -- <media:thumbnail url="..."/>
    local mt = raw["media:thumbnail"]
    if type(mt) == "table" and mt._attr and mt._attr.url then
        return mt._attr.url
    end
    -- <media:content url="..." medium="image"> or type="image/..."
    local mc = raw["media:content"]
    if type(mc) == "table" and mc._attr and mc._attr.url then
        local med  = mc._attr.medium or ""
        local mime = mc._attr.type   or ""
        if med == "image" or mime:match("^image/") then
            return mc._attr.url
        end
    end
    -- <enclosure url="..." type="image/..."/>  (RSS 2.0)
    local enc = raw.enclosure
    if type(enc) == "table" and enc._attr and enc._attr.url then
        if (enc._attr.type or ""):match("^image/") then
            return enc._attr.url
        end
    end
    -- Fall back to first remote  found in the HTML body
    local url = firstImageUrl(content)
    if url then return upgradeProtocolRelative(url) end
    -- Some publishers (e.g. The Globe and Mail) lazy-load cover images with
    -- data-src instead of src; use those as thumbnails too.
    url = content:match('<img[^>]+data%-src%s*=%s*"(https?://[^"]+)"')
        or content:match("<img[^>]+data%-src%s*=%s*'(https?://[^']+)'")
    return upgradeProtocolRelative(url or "")
end

-- Ensure a value that may be a table of items OR a single item is always
-- returned as an array.  simpleTreeHandler reduces 1-element vectors.
local function toArray(v)
    if type(v) ~= "table" then return {} end
    -- A vector has integer keys 1..n; a single reduced item has string keys.
    if v[1] ~= nil then return v end
    return { v }  -- wrap the single item so callers can always ipairs()
end

-- ── parse ─────────────────────────────────────────────────────────────────────
-- Convert a raw RSS 2.0 or Atom XML string into a normalised result table.
-- Returns (result_table, nil) on success, (nil, error_string) on failure.
function Parser.parse(raw_xml)
    local xmlParser     = require("modules/lib/xml").xmlParser
    local treeHandler   = require("modules/lib/handler").simpleTreeHandler

    -- Strip the UTF-8 BOM that some feeds prepend (xml.lua doesn't handle it)
    raw_xml = raw_xml:gsub("^\xef\xbb\xbf", "", 1)

    local handler = treeHandler()
    local ok, err = pcall(function()
        xmlParser(handler):parse(raw_xml)
    end)
    if not ok then
        logger.warn("Newsstand XML parse error:", err)
        return nil, tostring(err)
    end

    local tree = handler.root
    local feed_title, raw_items, is_atom

    -- ── Detect feed format ──────────────────────────────────────────────────
    if tree.rss and tree.rss.channel then
        local ch  = tree.rss.channel
        feed_title = toStr(ch.title)
        raw_items  = toArray(ch.item)
    elseif tree.feed then
        is_atom    = true
        feed_title = toStr(tree.feed.title)
        raw_items  = toArray(tree.feed.entry)
    else
        return nil, "Unrecognised feed format"
    end

    logger.info("Newsstand parsed feed:", feed_title, "items:", #raw_items)

    -- ── Normalise each item/entry ───────────────────────────────────────────
    local articles = {}
    for _, raw in ipairs(raw_items) do
        local title, link, content

        if is_atom then
            title   = toStr(raw.title)
            -- Atom <link> may be a single {_attr={href=…}} or an array of them
            -- when the entry has multiple <link> elements (e.g. alternate + self).
            if type(raw.link) == "table" then
                if raw.link._attr then
                    -- Single <link>
                    link = raw.link._attr.href or ""
                elseif raw.link[1] then
                    -- Multiple <link> elements: prefer rel="alternate"
                    link = ""
                    for _, l in ipairs(raw.link) do
                        if type(l) == "table" and l._attr then
                            if l._attr.rel == "alternate" or not l._attr.rel then
                                link = l._attr.href or ""
                                break
                            end
                        end
                    end
                    -- Fall back to first link if no alternate found
                    if link == "" and type(raw.link[1]) == "table"
                                  and raw.link[1]._attr then
                        link = raw.link[1]._attr.href or ""
                    end
                else
                    link = ""
                end
            else
                link = toStr(raw.link)
            end
            -- Atom full text may be in <content> or <summary>
            content = toStr(raw.content ~= nil and raw.content or raw.summary)
        else
            title   = toStr(raw.title)
            link    = toStr(raw.link)
            -- RSS full text is in <content:encoded>; fall back to <description>.
            -- Some publishers (e.g. The Globe and Mail) put only an image tag
            -- in content:encoded while the real article text lives in
            -- description.  When content:encoded has little or no plain text
            -- but description does, prefer description so the feed-list
            -- snippet isn't blank.
            local content_encoded = toStr(raw["content:encoded"])
            local description     = toStr(raw.description)
            if _plainLength(content_encoded) > _plainLength(description) then
                content = content_encoded
            else
                content = description
            end
        end

        -- Publication date: pubDate (RSS) or published/updated (Atom)
        local date = is_atom
            and toStr(raw.published or raw.updated or "")
            or  toStr(raw.pubDate or "")

        -- Decode HTML entities in the title (e.g. &#8217; → ')
        title = decodeEntities(title)
        -- Cap title length to prevent memory issues with malformed feeds.
        if #title > 500 then title = title:sub(1, 499) .. "…" end

        local plain = htmlToText(content)
        table.insert(articles, {
            title     = title,
            link      = link,
            author    = _extractAuthor(raw, content),
            date      = date,
            -- Snippet is flattened (newlines → spaces) for single-block card display
            snippet   = plain:gsub("\n+", " "):sub(1, 300),
            full_text = plain,    -- paragraph-aware plain text (fallback)
            content   = content,  -- raw HTML for the article reader
            image_url = extractThumbnailUrl(raw, content),
        })
    end

    return { feed_title = feed_title, articles = articles }, nil
end

-- Clear any cached full-text extraction for this URL so the next
-- _fetchFullText() hits the extractor again instead of returning the
-- session-cached result.  Used by "Re-fetch Article".
function Parser.clearSessionCache(url)
    if url then _session_ft_cache[url] = nil end
end

-- Clear the entire full-text extraction session cache (all URLs).
function Parser.clearFTCache()
    _session_ft_cache = {}
end

-- Force a fresh full-text extraction for `art`, bypassing both the
-- fulltext_enabled setting and the session cache.  Returns true on success,
-- false on failure (article keeps its current content).
function Parser.forceFullText(art)
    if not art.link or art.link == "" then return false end
    Parser.clearSessionCache(art.link)
    return Parser.ensureFullText(art, true)
end

return Parser
