-- Newsstand: UI Module
-- Fullscreen article-list overlay. Fetches all configured feeds on open and
-- merges their articles into a single paginated list.
-- Tapping the settings icon (top-left) opens the feed management popup.

local Button          = require("ui/widget/button")
local ButtonDialog    = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local InfoMessage     = require("ui/widget/infomessage")
local Config          = require("modules/data/config")
local Icons           = require("modules/ui/icons")
local Device          = require("device")
local Event           = require("ui/event")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local InputDialog     = require("ui/widget/inputdialog")
local LineWidget      = require("ui/widget/linewidget")
local Cache           = require("modules/data/cache")
local lfs             = require("libs/libkoreader-lfs")
local Parser          = require("modules/data/parser")
local Size            = require("ui/size")
local T               = require("ffi/util").template
local TextBoxWidget   = require("ui/widget/textboxwidget")
local TextWidget      = require("ui/widget/textwidget")
local TitleBar        = require("ui/widget/titlebar")
local NativeStatusBar = require("modules/ui/native_status_bar")
local Notification    = require("ui/widget/notification")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local logger          = require("logger")
local _               = require("gettext")

local Dates = require("modules/data/dates")

-- Sort articles newest-first by parsed date.  Articles without a parseable
-- date keep their original (fetch) order, placed after all dated articles.
local function sortByDate(articles)
    -- Tag each article with its original index so dateless articles stay stable.
    for i, art in ipairs(articles) do
        art._sort_idx = i
        art._sort_ts  = Dates.parseDate(art.date)
    end
    table.sort(articles, function(a, b)
        if a._sort_ts and b._sort_ts then return a._sort_ts > b._sort_ts end
        if a._sort_ts and not b._sort_ts then return true end
        if not a._sort_ts and b._sort_ts then return false end
        return a._sort_idx < b._sort_idx
    end)
    -- Clean up temporary keys
    for _, art in ipairs(articles) do
        art._sort_idx = nil
        art._sort_ts  = nil
    end
end

-- Pull in the card widget and the geometry constants it computed
local ArticleItemModule = require("modules/ui/article_item")
local ArticleItem       = ArticleItemModule.ArticleItem
local ITEM_HEIGHT       = ArticleItemModule.ITEM_HEIGHT
local PAD               = ArticleItemModule.PAD

local Screen = Device.screen

-- Local plugin version (timestamp format).  Read from _meta.lua which is
-- the single source of truth for the plugin version.  _meta.lua lives at
-- the plugin root, which require() may not resolve, so we read it directly.
local LOCAL_VERSION = "unknown"
local LOCAL_RELEASE = "unknown"
local LOCAL_COMMIT  = "unknown"
do
    local info = debug.getinfo(1, "S")
    if info and info.source then
        local src = info.source:sub(2)  -- strip leading "@"
        local dir = src:match("^(.*)/[^/]*$") or ""  -- modules/ui
        dir = dir:match("^(.*)/[^/]*$") or ""         -- modules
        dir = dir:match("^(.*)/[^/]*$") or ""         -- newsstand.koplugin (plugin root)
        local f = io.open(dir .. "/_meta.lua", "r")
        if f then
            local content = f:read("*a")
            f:close()
            local v = content:match('version%s*=%s*"([^"]+)"')
            if v then LOCAL_VERSION = v end
            local r = content:match('release%s*=%s*"([^"]+)"')
            if r then LOCAL_RELEASE = r end
            local c = content:match('commit%s*=%s*"([^"]+)"')
            if c then LOCAL_COMMIT = c end
        end
    end
end

-- ─────────────────────────────────────────────────────────────────────────────
-- NewsstandUI: fullscreen overlay.
--
-- Structure (top → bottom):
--   NativeStatusBar (hamburger | "Newsstand" title | time + battery | close)
--   article_list  ← VerticalGroup rebuilt on every page turn
--   list_spacer   ← absorbs leftover pixels so footer stays at screen bottom
--   footer        (prev chevron | "Page N of M" | next chevron)
-- ─────────────────────────────────────────────────────────────────────────────
local NewsstandUI = InputContainer:extend{
    name           = "newsstand_ui",
    show_page      = 1,
    articles       = {},     -- all articles (unfiltered)
    filtered       = nil,    -- filtered subset, or nil when showing all
    filter_feeds  = nil,    -- nil = show all feeds, or table {[provider_name]=true} for specific providers
    filter_unread  = false,  -- when true, show only unread articles
    filter_saved   = false,  -- when true, show only saved articles
    search_text    = "",     -- current search string (filters article titles)
    search_active  = false,  -- whether the title search filter is active
}

function NewsstandUI:init()
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()

    -- Hardware buttons: Back closes, page-turn keys navigate pages.
    -- Each key must be its own sequence entry — Key:match() requires ALL
    -- keys in a single sequence to be pressed simultaneously.
    self.key_events = {
        Close    = { { "Back" }, doc = "close Newsstand" },
        NextPage = { { "RPgFwd" }, { "LPgFwd" }, doc = "next page" },
        PrevPage = { { "RPgBack" }, { "LPgBack" }, doc = "prev page" },
    }

    -- Swipe left/right to flip pages
    self.ges_events.Swipe = {
        GestureRange:new{
            ges   = "swipe",
            range = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() },
        },
    }

    -- ── Native-style status bar (hamburger | Newsstand title | time + battery | close) ──
    -- Slightly smaller icons than the reader view's back button.
    self.native_status_bar = NativeStatusBar:new{
        width         = screen_w,
        left_icon     = "appbar.menu",
        left_callback = function() self:_openMenu() end,
        title         = _(" Newsstand"),
        title_face    = Font:getFace("x_smalltfont", 20),
        right_icon    = "close",
        right_callback = function() self:onClose() end,
        button_size   = Screen:scaleBySize(28),
        button_pad    = Screen:scaleBySize(10),
    }
    local native_status_bar_h = self.native_status_bar:getHeight()
    self.native_status_bar_h  = native_status_bar_h
    self.screen_w             = screen_w
    self.screen_h             = screen_h
    local title_h = 0  -- no separate title bar; title lives in the status bar

    -- ── Top bar tap: show KOReader's main menu on blank areas of the top bar ─
    -- (like tapping the top of the screen in a book reader).  Existing
    -- clickable areas (hamburger, close, time, battery) are excluded below.
    self.ges_events.TapTopBar = {
        GestureRange:new{
            ges   = "tap",
            range = Geom:new{ x = 0, y = 0, w = screen_w, h = native_status_bar_h },
        },
    }

    -- ── Pagination footer ────────────────────────────────────────────────────
    self.search_button = Button:new{
        text       = Icons.SEARCH,
        callback   = function() self:_toggleSearch() end,
        bordersize = 0,
    }
    self.clear_button = Button:new{
        text       = Icons.CLEAR,
        callback   = function() self:_clearSearch() end,
        bordersize = 0,
    }
    self.filter_button = Button:new{
        text       = Icons.FILTER .. "  " .. _("All Feeds"),
        callback   = function() self:_openFilterDialog() end,
        bordersize = 0,
    }
    self.prev_button = Button:new{
        icon      = "chevron.left",
        callback  = function() self:prevPage() end,
        bordersize = 0,
    }
    self.next_button = Button:new{
        icon      = "chevron.right",
        callback  = function() self:nextPage() end,
        bordersize = 0,
    }
    self.page_label = Button:new{
        text       = _("Page – of –"),
        face       = Font:getFace("cfont", 16),
        bordersize = 0,
        callback   = function() self:_openPageJumpDialog() end,
    }

-- Small fetch status shown at top-left (right of hamburger menu) during
-- background fetches.  Empty when idle.
self.fetch_status = TextWidget:new{
    text = "",
    face = Font:getFace("cfont", 14),
}

    local btn_h = self.prev_button:getSize().h
    local footer_h = btn_h + PAD * 2

    -- Edge swipes for frontlight brightness (left edge) and warmth (right edge).
    -- Ranges are always created so edge swipes can be detected; handlers check
    -- device capability and report if frontlight/natural light isn't available.
    local edge_w = Screen:scaleBySize(80)
    local edge_h = screen_h - native_status_bar_h - title_h - footer_h
    local edge_y = native_status_bar_h + title_h
    self.ges_events.SwipeLeftEdge = {
        GestureRange:new{
            ges   = "swipe",
            range = Geom:new{ x = 0, y = edge_y, w = edge_w, h = edge_h },
        },
    }
    self.ges_events.SwipeRightEdge = {
        GestureRange:new{
            ges   = "swipe",
            range = Geom:new{ x = Screen:getWidth() - edge_w, y = edge_y, w = edge_w, h = edge_h },
        },
    }

    -- Fixed-width center area so the label stays centred regardless of text length.
    local max_label = TextWidget:new{
        text = T(_("Page %1 of %2"), 99, 99),
        face = Font:getFace("cfont", 16),
    }
    local label_area_w = max_label:getSize().w + PAD * 3
    max_label:free()

    self.page_nav = HorizontalGroup:new{
        align = "center",
        self.prev_button,
        CenterContainer:new{
            dimen = Geom:new{ w = label_area_w, h = btn_h },
            self.page_label,
        },
        self.next_button,
    }

    -- Footer: filter button left-aligned, page nav right-aligned.
    local filter_pad = PAD
    local nav_w = self.page_nav:getSize().w
    local filter_w = self.filter_button:getSize().w
    local search_w = self.search_button:getSize().w
    local status_w = self.fetch_status:getSize().w
    local spacer_w = math.max(0, screen_w - filter_w - search_w - status_w - nav_w - filter_pad - PAD)
    self.footer_group = HorizontalGroup:new{
        align = "center",
        HorizontalSpan:new{ width = filter_pad },
        self.filter_button,
        self.fetch_status,
        HorizontalSpan:new{ width = spacer_w },
        self.search_button,
        self.page_nav,
    }
    local footer = CenterContainer:new{
        dimen = Geom:new{ w = screen_w, h = footer_h },
        self.footer_group,
    }

    -- ── Article list area ────────────────────────────────────────────────────
    self.list_h         = screen_h - title_h - native_status_bar_h - footer_h
    self.items_per_page = math.max(1, math.floor(self.list_h / ITEM_HEIGHT))
    self.item_width     = screen_w

    -- Spacer height is recalculated on every page turn in _populateItems() so
    -- the footer is always flush with the screen bottom regardless of how many
    -- items appear on the current page (the last page is often a partial page).
    -- Initialise to a full-page height; _populateItems() will correct it.
    self.list_spacer = VerticalSpan:new{ width = 0 }

    -- Populated and cleared by _populateItems() on every page turn
    self.article_list = VerticalGroup:new{ align = "left" }

    -- ── Outer frame: white canvas covering the whole screen ──────────────────
    self.outer_group = VerticalGroup:new{
        align = "left",
        self.native_status_bar,
        LineWidget:new{ dimen = Geom:new{ w = screen_w, h = Size.line.thin } },
        self.article_list,
        self.list_spacer,
        footer,
    }
    self[1] = FrameContainer:new{
        width     = screen_w,
        height    = screen_h,
        padding   = 0,
        margin    = 0,
        bordersize = 0,
        background = require("ffi/blitbuffer").COLOR_WHITE,
        self.outer_group,
    }

    self:_loadFromCache()

    -- Restore saved feed view page from last session, clamped to valid range.
    local saved_page = Config.getLastFeedPage()
    if saved_page and saved_page > 1 then
        self.show_page = saved_page
    end

    local pages = math.max(1, math.ceil(#self.articles / self.items_per_page))
    if self.show_page > pages then
        self.show_page = pages
    end

    -- _loadFromCache() already called _populateItems() with show_page=1
    -- (via _applyFilter). Repopulate with the restored page.
    self:_populateItems()

    -- If the user exited while reading an article last time, return them to
    -- that same article and page ("remember my place").
    self:_restoreLastRead()

    -- Auto-fetch on the first open after 7am each day (background, non-blocking).
    -- The date is only recorded once the fetch actually succeeds
    -- (see _applyFetchResult), so a failed fetch is retried next open.
    local now = os.date("*t")
    if now and now.hour >= 7 then
        local today = os.date("%Y-%m-%d")
        local last = Config.getLastAutoFetch()
        if today ~= last and #Config.getFeeds() > 0 then
            -- Defer to next tick so the UI finishes painting first.
            UIManager:nextTick(function()
                if not self._closed then self:_fetch() end
            end)
        end
    end

    -- Start the native status bar time/battery updates (once per minute).
    self.native_status_bar:start(self)
end

-- Load articles from the on-disk cache and display them immediately.
-- Shows a prompt if the cache is empty.
function NewsstandUI:_loadFromCache()
    local max_age = Config.getArticleSettings().max_cache_age_days
    local articles = Cache.loadArticles(max_age)
    if #articles == 0 then
        self.articles = {}
        self:_showStatus(_("No articles yet.\nSwipe down to fetch."))
    else
        sortByDate(articles)
        self.articles = articles
        self:_applyFilter()
    end
end

-- "Remember my place": if the user exited the plugin while reading an
-- article, reopen that same article on the page they left off on.
-- Runs once per plugin open, on the initial cache load — not after
-- refetches, setting changes, or filter toggles within the same session.
function NewsstandUI:_restoreLastRead()
    if self._restored then return end
    self._restored = true

    local last = Config.getLastRead()
    if not last or not last.link or last.link == "" then return end
    if #self.articles == 0 then return end

    -- Find the saved article in the current (filtered) article list.
    local idx
    for i, art in ipairs(self.articles) do
        if art.link == last.link then idx = i; break end
    end
    if not idx then return end  -- article no longer in the cache

    local ArticleReader = require("modules/ui/article_reader")
    ArticleReader.open{
        article       = self.articles[idx],
        articles      = self.articles,
        article_index = idx,
        start_page    = last.page,
        on_close = function()
            -- Restore parent article position if coming from a linked article
            if _PARENT_ARTICLE_LINK and _PARENT_ARTICLE_PAGE then
                for i, art in ipairs(self.articles) do
                    if art.link == _PARENT_ARTICLE_LINK then
                        -- Parent article found; save state and repopulate
                        -- showing the parent article at the saved page
                        Cache.saveArticles(self.articles)
                        self:_populateItems()
                        -- The feed view now displays the parent article
                        -- The reader can be reopened at this article's position
                        _PARENT_ARTICLE_LINK = nil
                        _PARENT_ARTICLE_PAGE = nil
                        return
                    end
                end
            end
            Cache.saveArticles(self.articles)
            self:_populateItems()
        end,
    }
end

-- Fetch all configured feeds, save to cache, and repopulate the list.
-- Runs in a background subprocess so the UI stays responsive.  Fetch progress
-- is shown in the footer beside "All Feeds" instead of taking over the screen.
function NewsstandUI:_fetch()
    -- New content may change page count; clear saved page so we start at page 1.
    Config.clearLastFeedPage()

    -- Save downloaded thumbnail paths before the cache is reloaded below.
    if self._thumb_unsaved then
        self._thumb_unsaved = false
        Cache.saveArticles(self.articles)
    end
    self._thumb_failed = {}  -- retry failed thumbnails after a refresh

    -- Prevent concurrent fetches
    if self._fetching then return end
    self._fetching = true

    -- Show fetching status in the footer (non-blocking)
    self:_setFetchStatus(_("Fetching…"))

    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        -- WiFi is off — prompt the user to connect, then fetch.
        NetworkMgr:runWhenOnline(function()
            UIManager:nextTick(function()
                for i = #UIManager._window_stack, 1, -1 do
                    local w = UIManager._window_stack[i]
                    if w and w.widget and w.widget.tag == "NetworkMgr" then
                        UIManager:close(w.widget)
                        break
                    end
                end
                self:_startBackgroundFetch()
            end)
        end)
    else
        self:_startBackgroundFetch()
    end
end

-- Start the background-fetch subprocess and begin polling for completion.
function NewsstandUI:_startBackgroundFetch()
    local ffiutil = require("ffi/util")
    local tmpfile = os.tmpname()
    local progfile = tmpfile .. ".prog"
    os.remove(progfile)  -- remove stale progress from a previous fetch

    -- Count active (non-excluded) feeds for progress display.
    local total_feeds = 0
    for _, feed in ipairs(Config.getFeeds()) do
        if not feed.exclude then total_feeds = total_feeds + 1 end
    end

    local pid = ffiutil.runInSubProcess(function()
        local Parser      = require("modules/data/parser")
        local Config      = require("modules/data/config")
        local Cache       = require("modules/data/cache")
        local lfs         = require("libs/libkoreader-lfs")
        local logger      = require("logger")

        local dns_active = Config.getArticleSettings().custom_dns
        if dns_active then
            require("modules/lib/dns").install()
        end

        local feeds = Config.getFeeds()

        -- Build a lookup of previously cached articles so we can skip
        -- re-downloading thumbnails and re-extracting full text.
        local old_articles = Cache.loadArticles(999999)  -- ignore age
        local cached_by_link = {}
        for _, art in ipairs(old_articles) do
            if art.link and art.link ~= "" then
                cached_by_link[art.link] = art
            end
        end

        local result_articles = {}
        local result_errors   = {}
        local result_error    = nil

        local ok, err = pcall(function()
            Parser.fetchAll(feeds,
                function(articles, errors)
                    result_articles = articles
                    result_errors   = errors or {}
                end,
                function(ferr)
                    result_error = ferr
                end,
                function(feed_name, i, total)
                    local f = io.open(progfile, "w")
                    if f then
                        f:write(i .. "/" .. total_feeds)
                        f:close()
                    end
                end
            )
        end)
        if not ok then
            logger.warn("Newsstand background fetch crashed:", err)
            result_error = tostring(err)
        end

        if dns_active then
            require("modules/lib/dns").uninstall()
        end

        collectgarbage("collect")

        local img_settings = Config.getArticleSettings()

        -- Carry over image_path from cached articles so we don't
        -- re-download thumbnails that are already on disk.
        for _, art in ipairs(result_articles) do
            local cached = cached_by_link[art.link]
            if cached and cached.image_path
            and lfs.attributes(cached.image_path, "mode") == "file" then
                art.image_path = cached.image_path
            end
        end

        collectgarbage("collect")

        -- Thumbnails disabled: clear image_path so article_item
        -- doesn't render stale thumbnails.
        if not img_settings.thumbnails_enabled then
            for _, art in ipairs(result_articles) do
                art.image_path = nil
            end
        end

        collectgarbage("collect")

        -- Keep saved articles even after they drop out of their feed,
        -- and keep their downloaded copy if they're still in it.
        local present = {}
        for _, art in ipairs(result_articles) do
            present[art.link or ""] = art
        end
        for _, old in ipairs(old_articles) do
            if old.saved then
                local art = present[old.link or ""]
                if not art then
                    table.insert(result_articles, old)
                else
                    art.saved = true
                    art.read  = old.read
                end
            end
        end

        -- Keep the stored copy of anything already downloaded, so a
        -- refresh doesn't swap it back to remote image links.
        for _, art in ipairs(result_articles) do
            local old = cached_by_link[art.link]
            if old and (old.images_done or (old.saved and old.ft_done)) then
                art.content     = old.content
                art.full_text   = old.full_text
                art.snippet     = old.snippet
                art.ft_done     = old.ft_done
                art.images_done = old.images_done
            end
        end

        Cache.cleanOrphanedImages(result_articles)
        -- Only overwrite the cache when we actually got articles.  If every
        -- feed failed we keep the old cache so the user isn't left empty.
        if #result_articles > 0 then
            Cache.saveArticles(result_articles)
        end

        -- Write result summary to tmpfile for the main process to read.
        local errors_text = ""
        if result_error then
            errors_text = result_error
        elseif #result_errors > 0 then
            errors_text = table.concat(result_errors, "\n")
        end
        local f = io.open(tmpfile, "w")
        if f then
            f:write(tostring(#result_articles) .. "\n")
            f:write(errors_text)
            f:close()
        end
    end)

    if not pid then
        self._fetching = false
        if progfile then os.remove(progfile) end
        self:_setFetchStatus("")
        UIManager:show(Notification:new{
            text = _("Failed to start background fetch"),
        })
        return
    end

    self._fetch_pid      = pid
    self._fetch_tmpfile  = tmpfile
    self._fetch_progfile = progfile

    local function poll()
        if self._closed then
            self._fetching = false
            return
        end
        if ffiutil.isSubProcessDone(pid) then
            self:_applyFetchResult(pid)
            return
        end
        -- Report in-progress feed count (x/y) from the subprocess.
        local f = io.open(progfile, "r")
        if f then
            local prog = f:read("*a")
            f:close()
            if prog and prog ~= "" and total_feeds > 0 then
                self:_setFetchStatus(T(_("Fetching... %1 loaded"), prog))
            end
        end
        UIManager:scheduleIn(0.5, poll)
    end
    poll()
end

-- Called when the background-fetch subprocess finishes.  Reloads articles
-- from cache (which the subprocess already saved) and re-renders the list.
function NewsstandUI:_applyFetchResult(pid)
    local ffiutil = require("ffi/util")
    local tmpfile = self._fetch_tmpfile

    -- Reap the subprocess
    local function reap()
        if not ffiutil.isSubProcessDone(pid) then
            UIManager:scheduleIn(1, reap)
        end
    end
    reap()

    local article_count = 0
    local errors_text = ""
    local f = io.open(tmpfile, "r")
    if f then
        article_count = tonumber(f:read("*l")) or 0
        errors_text = f:read("*a") or ""
        f:close()
    end
    if tmpfile then
        os.remove(tmpfile)
    end

    local progfile = self._fetch_progfile
    self._fetch_pid   = nil
    self._fetch_tmpfile = nil
    self._fetch_progfile = nil
    self._fetching = false

    if progfile then os.remove(progfile) end

    self:_setFetchStatus("")

    if not self._closed then
        -- Record the auto-fetch date only when we actually got articles,
        -- so a failed fetch is retried on the next open instead of skipping a day.
        if article_count > 0 then
            Config.saveLastAutoFetch(os.date("%Y-%m-%d"))
        end
        self:_loadFromCache()

        -- If the fetch completed but the cache read returned empty, the disk
        -- write may not be visible yet, or the subprocess may have written the
        -- cache without updating the tmpfile count.  Retry immediately and then
        -- on a short schedule until we see the articles or run out of retries.
        if #self.articles == 0 then
            local retries = 0
            local function retryLoad()
                retries = retries + 1
                self:_loadFromCache()
                if #self.articles == 0 and retries < 30 then
                    UIManager:scheduleIn(0.5, retryLoad)
                end
            end
            -- Immediate first retry, then scheduled retries (up to ~15 seconds).
            retryLoad()
        end

        if errors_text and errors_text ~= "" then
            -- Parse individual failed feeds (format: "feedname: error message").
            -- Split on ": " (colon-space) so that Lua error paths like
            -- "/path/to/file.lua:45: message" don't get split in the middle.
            local failed_feeds = {}
            for line in errors_text:gmatch("[^\r\n]+") do
                local name, err = line:match("^([^:]+): (.+)$")
                if name then
                    table.insert(failed_feeds, {
                        name = name:match("^%s*(.-)%s*$"),
                        error = err:match("^%s*(.-)%s*$"),
                    })
                end
            end
            local fail_count = #failed_feeds

            local dialog
            local auto_armed = true
            local function close_dialog()
                auto_armed = false
                UIManager:close(dialog)
            end

            -- Build buttons: Dismiss + one Reload per failed feed (max 3 per row)
            local buttons = {}
            local row = {}
            table.insert(row, { text = _("Dismiss"), callback = close_dialog })
            for i, ff in ipairs(failed_feeds) do
                table.insert(row, { text = T(_("Reload %1"), ff.name), callback = function()
                    close_dialog()
                    self:_reloadSingleFeed(ff.name)
                end })
                if #row >= 3 then
                    table.insert(buttons, row)
                    row = {}
                end
            end
            if #row > 0 then
                table.insert(buttons, row)
            end

            dialog = ButtonDialog:new{
                title = T(_("%1 feed(s) failed to load"), fail_count),
                title_align = "left",
                buttons = buttons,
            }
            UIManager:show(dialog)
            -- Auto-dismiss after 3 seconds if no option is chosen.
            UIManager:scheduleIn(3, function()
                if auto_armed then close_dialog() end
            end)
        elseif article_count == 0 then
            self:_showStatus(_("No articles found.\nCheck your feeds."))
        end
    end
end

-- Reload a single failed feed (used from the failed-feeds dialog).
-- Fetches just that one feed in a subprocess, merges its articles into the
-- existing cache (replacing any articles from the same feed source), then
-- repopulates the list.
function NewsstandUI:_reloadSingleFeed(feed_name)
    -- New content may change page count; clear saved page so we start at page 1.
    Config.clearLastFeedPage()

    local feeds = Config.getFeeds()
    local target = nil
    for _, feed in ipairs(feeds) do
        if feed.name == feed_name then
            target = feed
            break
        end
    end
    if not target then
        UIManager:show(Notification:new{
            text = T(_("No feed named '%1' found."), feed_name),
        })
        return
    end

    self:_setFetchStatus(T(_("Reloading %1…"), feed_name))

    local ffiutil = require("ffi/util")
    local tmpfile = os.tmpname()

    local pid = ffiutil.runInSubProcess(function()
        local Parser = require("modules/data/parser")
        local Config = require("modules/data/config")
        local Cache  = require("modules/data/cache")
        local lfs    = require("libs/libkoreader-lfs")
        local logger = require("logger")

        local result_articles = {}
        local result_error = nil

        local ok, err = pcall(function()
            Parser.fetchAll({target},
                function(articles, errors)
                    result_articles = articles
                    if errors and #errors > 0 then
                        result_error = table.concat(errors, "\n")
                    end
                end,
                function(ferr)
                    result_error = ferr
                end
            )
        end)
        if not ok then
            logger.warn("Newsstand single-feed reload crashed:", err)
            result_error = tostring(err)
        end

        -- Merge: drop existing articles from this feed, add the fresh ones.
        local existing = Cache.loadArticles(999999)
        local kept = {}
        for _, art in ipairs(existing) do
            if art.source ~= feed_name then
                table.insert(kept, art)
            end
        end
        for _, art in ipairs(result_articles) do
            table.insert(kept, art)
        end

        if #kept > 0 then
            Cache.saveArticles(kept)
        end

        local f = io.open(tmpfile, "w")
        if f then
            f:write(tostring(#result_articles) .. "\n")
            f:write(result_error or "")
            f:close()
        end
    end)

    if not pid then
        self:_setFetchStatus("")
        UIManager:show(Notification:new{
            text = _("Failed to start reload"),
        })
        return
    end

    self._reload_pid      = pid
    self._reload_tmpfile  = tmpfile
    self._reload_feed_name = feed_name

    local function poll()
        if self._closed then return end
        if ffiutil.isSubProcessDone(pid) then
            self:_applySingleFeedResult(pid)
            return
        end
        UIManager:scheduleIn(0.5, poll)
    end
    poll()
end

-- Called when the single-feed reload subprocess finishes.
function NewsstandUI:_applySingleFeedResult(pid)
    local ffiutil = require("ffi/util")
    local tmpfile = self._reload_tmpfile
    local feed_name = self._reload_feed_name

    local article_count = 0
    local errors_text = ""
    local f = io.open(tmpfile, "r")
    if f then
        article_count = tonumber(f:read("*l")) or 0
        errors_text = f:read("*a") or ""
        f:close()
    end
    if tmpfile then os.remove(tmpfile) end

    self._reload_pid      = nil
    self._reload_tmpfile  = nil
    self._reload_feed_name = nil
    self:_setFetchStatus("")

    if not self._closed then
        self:_loadFromCache()

        -- If the fetch completed but the cache read returned empty, retry
        -- immediately and then on a short schedule until we see the articles
        -- or run out of retries.
        if #self.articles == 0 then
            local retries = 0
            local function retryLoad()
                retries = retries + 1
                self:_loadFromCache()
                if #self.articles == 0 and retries < 30 then
                    UIManager:scheduleIn(0.5, retryLoad)
                end
            end
            retryLoad()
        end

        if errors_text and errors_text ~= "" then
            UIManager:show(Notification:new{
                text = T(_("Reload of %1 failed: %2"), feed_name, errors_text),
            })
        elseif article_count == 0 then
            UIManager:show(Notification:new{
                text = T(_("No articles reloaded from %1"), feed_name),
            })
        end
    end
end

-- ── Background thumbnails ────────────────────────────────────────────────────
-- One forked process downloads one thumbnail at a time, for the current page
-- and then the next two.  The UI process only polls, so it stays responsive.
local POLL_SECONDS = 0.3

function NewsstandUI:_nextThumbnail()
    local function missing(art)
        return art.image_url and not self._thumb_failed[art.image_url]
            and not (art.image_path
                     and lfs.attributes(art.image_path, "mode") == "file")
    end

    -- The current page first, then the next two.
    local list  = self._shown_articles or {}
    local first = (self.show_page - 1) * self.items_per_page + 1
    local last  = math.min(first + 3 * self.items_per_page - 1, #list)
    for i = first, last do
        if missing(list[i]) then
            return list[i], i < first + self.items_per_page
        end
    end
end

function NewsstandUI:_startThumbnails()
    if not Config.getArticleSettings().thumbnails_enabled then return end
    self._thumb_failed = self._thumb_failed or {}
    if not self._thumb_tick then
        self._thumb_tick = function() self:_thumbnailStep() end
    end
    UIManager:unschedule(self._thumb_tick)
    UIManager:scheduleIn(POLL_SECONDS, self._thumb_tick)
end

function NewsstandUI:_thumbnailStep()
    if self._closed then return end
    local ffiutil = require("ffi/util")
    local Images  = require("modules/data/images")
    local function again()
        UIManager:scheduleIn(POLL_SECONDS, self._thumb_tick)
    end

    local job = self._thumb_job
    if job then
        if not ffiutil.isSubProcessDone(job.pid) then return again() end
        self._thumb_job = nil
        if lfs.attributes(job.path, "mode") == "file" then
            job.art.image_path = job.path
            self._thumb_unsaved = true
            -- Save periodically, in case KOReader exits part-way through.
            self._thumb_count = (self._thumb_count or 0) + 1
            if self._thumb_count % 10 == 0 then
                Cache.saveArticles(self.articles)
            end
            -- The page may have changed while this was downloading.
            local first = (self.show_page - 1) * self.items_per_page + 1
            for i = first, first + self.items_per_page - 1 do
                if self._shown_articles[i] == job.art then
                    self._thumb_redraw = true
                end
            end
        else
            self._thumb_failed[job.art.image_url] = true
        end
    end

    -- Wait while a reader, menu or dialog is covering the list.
    if UIManager:getTopmostVisibleWidget() ~= self then return again() end

    local art, visible = self:_nextThumbnail()

    -- Redraw once, when everything on the current page has arrived.
    if self._thumb_redraw and not visible then
        self._thumb_redraw = false
        self:_populateItems(true)  -- reschedules this step
        return
    end

    if not art then
        if self._thumb_unsaved then
            self._thumb_unsaved = false
            Cache.saveArticles(self.articles)
        end
        return
    end

    local path = Images.imagePath(art.image_url)
    if lfs.attributes(path, "mode") == "file" then  -- already on disk
        art.image_path = path
        self._thumb_unsaved = true
        if visible then self._thumb_redraw = true end
        return again()
    end

    -- Skip empty/malformed image URLs (would crash inside ssl.https).
    if not art.image_url or art.image_url == "" then return again() end

    if not require("ui/network/manager"):isConnected() then return end

    local url        = art.image_url
    local custom_dns = Config.getArticleSettings().custom_dns
    local pid = ffiutil.runInSubProcess(function()
        if custom_dns then require("modules/lib/dns").install() end
        Images.downloadImage(url)
    end)
    if not pid then return end
    self._thumb_job = { pid = pid, art = art, path = path }
    again()
end

function NewsstandUI:_stopThumbnails()
    if self._thumb_tick then UIManager:unschedule(self._thumb_tick) end
    self._thumb_redraw = false
    local job = self._thumb_job
    if not job then return end
    self._thumb_job = nil
    local ffiutil = require("ffi/util")
    ffiutil.terminateSubProcess(job.pid)
    local function reap()
        if not ffiutil.isSubProcessDone(job.pid) then
            UIManager:scheduleIn(1, reap)
        end
    end
    reap()
end

-- Show a centred status message (used for "Loading…" and error states).
-- Also disables the footer buttons since there are no pages to navigate.
function NewsstandUI:_showStatus(message)
    self:_stopThumbnails()  -- the list is about to be replaced
    self.article_list:clear()
    self.article_list:resetLayout()

    -- Use the full list area height so the placeholder is centred in the
    -- available space and the footer remains at the bottom of the screen.
    self.list_spacer.width = 0
    table.insert(self.article_list, CenterContainer:new{
        dimen = Geom:new{
            w = self.item_width,
            h = self.list_h,
        },
        TextBoxWidget:new{
            text      = message,
            face      = Font:getFace("cfont", 18),
            width     = self.item_width - Size.padding.large * 2,
            alignment = "center",
        },
    })

    self.page_label:setText("–")
    self.footer_group:resetLayout()
    self.prev_button:enableDisable(false)
    self.next_button:enableDisable(false)

    self.outer_group:resetLayout()

    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
end

-- Set the small fetch-status text shown in the footer beside "All Feeds".
-- Pass "" to clear it.
function NewsstandUI:_setFetchStatus(message)
    self.fetch_status:setText(message)
    self:_rebuildFooter()
    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
end

-- Show the hamburger dropdown menu.
function NewsstandUI:_openMenu()
    local dialog
    dialog = ButtonDialog:new{
        buttons = {
            -- Primary action: full-width fetch button
            {{ text = Icons.FETCH .. "  " .. _("Fetch Articles"), callback = function()
                UIManager:close(dialog)
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = _("Fetch articles from all feeds?\nThis may take a moment."),
                    ok_text = _("Fetch"),
                    ok_callback = function()
                        -- Defer to next tick so the ConfirmBox visually
                        -- closes before the blocking fetch begins.
                        UIManager:nextTick(function() self:_fetch() end)
                    end,
                })
            end }},
            -- Config actions: three buttons in one row
            {
                { text = Icons.FEEDS    .. "  " .. _("Feeds"),    callback = function()
                    UIManager:close(dialog)
                    self:_openFeedList()
                end },
                { text = Icons.SETTINGS .. "  " .. _("Settings"), callback = function()
                    UIManager:close(dialog)
                    self:_openSettings()
                end },
                { text = Icons.SETTINGS .. "  " .. _("Reader Settings"), callback = function()
                    UIManager:close(dialog)
                    local ReaderSettingsUI = require("modules/ui/reader_settings")
                    UIManager:show(ReaderSettingsUI:new{})
                end },
            },
            -- Destructive actions: three buttons in one row
            {
                { text = Icons.CLEAR .. "  " .. _("Delete Read"), callback = function()
                    UIManager:close(dialog)
                    self:_clearReadArticles()
                end },
                { text = Icons.CLEAR .. "  " .. _("Delete Saved"), callback = function()
                    UIManager:close(dialog)
                    self:_deleteSavedArticles()
                end },
                { text = Icons.CLEAR .. "  " .. _("Delete All Cache"), callback = function()
                    UIManager:close(dialog)
                    self:_clearCache()
                end },
            },
            {{ text = Icons.FETCH .. "  " .. _("Update Plugin"), callback = function()
                UIManager:close(dialog)
                self:_checkForUpdate()
            end }},
            {{ text = Icons.INFO .. "  " .. _("About"), callback = function()
                UIManager:close(dialog)
                self:_openAbout()
            end }},
        },
    }
    UIManager:show(dialog)
end

-- Wipe the article cache and images (no confirmation).
function NewsstandUI:_clearCache()
    local saved = Cache.clearCache()
    -- Clear full-text extraction cache so previously extracted articles
    -- are re-extracted from scratch on next open.
    local Parser = require("modules/data/parser")
    Parser.clearFTCache()
    -- Also clear the remote full-text extractor cache on the server.
    self:_clearRemoteFTECache()
    self.articles      = saved
    self.filtered      = nil
    self.filter_feeds  = nil
    self.filter_unread = false
    self.filter_saved  = false
    self.search_text   = ""
    self.search_active = false
    self.show_page     = 1
    self:_updateFilterButton()
    if #saved > 0 then
        self:_applyFilter()
    else
        self:_showStatus(_("Cache cleared.\nSwipe down to fetch."))
    end
end

-- Call the remote full-text extractor cache-clear endpoint.  The API key
-- is extracted from the configured fulltext_url (e.g.
-- https://host/API_Key/makefulltextfeed.php → key=API_Key).  Wrapped in
-- pcall so a network failure never crashes the plugin.
function NewsstandUI:_clearRemoteFTECache()
    local fulltext_url = Config.getArticleSettings().fulltext_url or ""
    local host, api_key = fulltext_url:match("^https?://([^/]+)/([^/]+)/makefulltextfeed%.php$")
    if not host or not api_key then
        logger.warn("Newsstand: could not extract API key from fulltext_url:", fulltext_url)
        return
    end
    local url = "https://" .. host .. "/cache-clear?key=" .. api_key

    local https   = require("ssl.https")
    local ltn12   = require("ltn12")
    local sink    = {}
    local ok, err = pcall(function()
        https.request{
            url  = url,
            sink = ltn12.sink.table(sink),
            method = "POST",
            source = ltn12.source.string(""),
        }
    end)
    if not ok then
        logger.warn("Newsstand: remote FTE cache clear failed:", err)
    end
end

-- Remove all read articles from the cache and remember their links so
-- they don't reappear on future fetches.
function NewsstandUI:_clearReadArticles()
    local read_count = 0
    for _, art in ipairs(self.articles) do
        if art.read and not art.saved then read_count = read_count + 1 end
    end
    if read_count == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No read articles to clear."),
        })
        return
    end

    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("Clear %1 read article(s)?\nThey won't reappear on future fetches."), read_count),
        ok_text = _("Clear"),
        ok_callback = function()
            -- Add read article links to the dismissed set (skip saved articles)
            local dismissed = Cache.loadDismissed()
            local kept = {}
            for _, art in ipairs(self.articles) do
                if art.read and not art.saved and art.link then
                    dismissed[art.link] = true
                    if art.image_path then os.remove(art.image_path) end
                else
                    table.insert(kept, art)
                end
            end
            Cache.saveDismissed(dismissed)
            self.articles = kept
            Cache.saveArticles(self.articles)
            Cache.cleanOrphanedImages(self.articles)
            self:_applyFilter()
        end,
    })
end

-- Remove all saved articles from the cache.
function NewsstandUI:_deleteSavedArticles()
    local saved_count = 0
    for _, art in ipairs(self.articles) do
        if art.saved then saved_count = saved_count + 1 end
    end
    if saved_count == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No saved articles to delete."),
        })
        return
    end

    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("Delete %1 saved article(s)?"), saved_count),
        ok_text = _("Delete"),
        ok_callback = function()
            local Epub = require("modules/data/epub")
            local kept = {}
            for _, art in ipairs(self.articles) do
                if art.saved then
                    if art.image_path then os.remove(art.image_path) end
                    Epub.remove(art)  -- drop the exported EPUB too, so nothing is orphaned
                else
                    table.insert(kept, art)
                end
            end
            self.articles = kept
            Cache.saveArticles(self.articles)
            Cache.cleanOrphanedImages(self.articles)
            self.filter_saved = false
            self:_updateFilterButton()
            self:_applyFilter()
        end,
    })
end

-- Open the settings popup.  When it closes, re-render the feed list so
-- toggling images takes effect immediately without a re-fetch.
function NewsstandUI:_openSettings()
    local SettingsUI = require("modules/ui/settings")
    UIManager:show(SettingsUI:new{
        on_close = function()
            if #self.articles > 0 then
                self:_populateItems()
            end
        end,
    })
end

-- Open the feed management popup.
function NewsstandUI:_openFeedList()
    local FeedListUI = require("modules/ui/feed_list")
    UIManager:show(FeedListUI:new{
        reload_callback = function() self:_loadFromCache() end,
    })
end

-- Show a brief about dialog.
function NewsstandUI:_openAbout()
    UIManager:show(InfoMessage:new{
        text = "Newsstand, by benchiiiiii\n\n"
            .. "Release: " .. LOCAL_RELEASE .. "\n"
            .. "Version #: " .. LOCAL_VERSION .. "\n\n"
            .. "A modified version of QuickRSS developed by qewer33",
    })
end

-- List of plugin files to auto-update (relative to plugin root).
local UPDATE_FILES = {
    "_meta.lua",
    "modules/data/config.lua",
    "modules/data/images.lua",
    "modules/data/opml.lua",
    "modules/data/parser.lua",
    "modules/data/plugindir.lua",
    "modules/ui/feed_list.lua",
    "modules/ui/feed_view.lua",
    "modules/ui/article_reader.lua",
    "modules/ui/article_menu.lua",
    "modules/ui/native_status_bar.lua",
}

local RAW_BASE_MAIN  = "https://raw.githubusercontent.com/benchiiiiii/newsstand.koplugin/main/"
local RAW_BASE_DEV   = "https://raw.githubusercontent.com/benchiiiiii/newsstand.koplugin/develop/"

-- Return the raw GitHub base URL for the configured update branch.
local function rawBaseFor(branch)
    if branch == "develop" then return RAW_BASE_DEV end
    return RAW_BASE_MAIN  -- default to main for "main" or anything else
end

-- Build the _meta.lua URL for the configured update branch.
local function metaUrlFor(branch)
    return rawBaseFor(branch) .. "_meta.lua"
end

-- Append a cache-busting query param so GitHub's raw CDN always serves
-- fresh content instead of a stale cached copy of _meta.lua / plugin files.
local function cachebust(url)
    return url .. "?t=" .. tostring(os.time())
end

-- Check GitHub for the latest version on the configured update branch and
-- offer to auto-update if a newer version exists.  Fetches remote _meta.lua
-- to read both the version string and the commit SHA.
function NewsstandUI:_checkForUpdate()
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        UIManager:show(Notification:new{
            text = _("Offline: cannot check for updates"),
        })
        return
    end

    local ffiutil = require("ffi/util")
    local tmpfile = os.tmpname()

    local msg = InfoMessage:new{ text = _("Checking for updates…") }
    UIManager:show(msg)
    UIManager:forceRePaint()

    local pid = ffiutil.runInSubProcess(function()
        local https = require("ssl.https")
        local ltn12 = require("ltn12")
        local socketutil = require("socketutil")
        local Config     = require("modules/data/config")
        local sink = {}
        socketutil:set_timeout(
            socketutil.LARGE_BLOCK_TIMEOUT,
            socketutil.LARGE_TOTAL_TIMEOUT
        )
        local branch = Config.getArticleSettings().update_branch or "main"
        -- Fetch remote _meta.lua to read both version and commit
        local url = cachebust(rawBaseFor(branch) .. "_meta.lua")
        local ok, code, _, status = https.request{
            url  = url,
            sink = ltn12.sink.table(sink),
        }
        socketutil:reset_timeout()

        local remote_version = ""
        local remote_commit = ""
        if ok and code == 200 then
            local body = table.concat(sink)
            remote_version = body:match('version%s*=%s*"([^"]+)"') or ""
            remote_commit  = body:match('commit%s*=%s*"([^"]+)"')  or ""
        end

        local f = io.open(tmpfile, "w")
        if f then
            f:write(remote_version .. "|" .. remote_commit)
            f:close()
        end
    end)
    if not pid then
        UIManager:close(msg)
        os.remove(tmpfile)
        UIManager:show(Notification:new{
            text = _("Failed to start update check"),
        })
        return
    end

    self._update_check_pid = pid
    self._update_check_tmpfile = tmpfile

    local function poll()
        if ffiutil.isSubProcessDone(pid) then
            UIManager:close(msg)
            self._update_check_pid = nil
            local f = io.open(tmpfile, "r")
            local data = f and f:read("*a") or ""
            if f then f:close() end
            os.remove(tmpfile)
            self._update_check_tmpfile = nil

            local remote_version, remote_commit = data:match("([^|]*)|(.*)")

            local version_changed = remote_version and remote_version ~= "" and remote_version ~= LOCAL_VERSION
            local commit_changed  = remote_commit  and remote_commit  ~= "" and remote_commit  ~= LOCAL_COMMIT
            if version_changed or commit_changed then
                local ConfirmBox = require("ui/widget/confirmbox")
                local dialog
                local function proceed()
                    UIManager:close(dialog)
                    self:_performUpdate()
                end
                local function dismiss()
                    UIManager:close(dialog)
                end
                local short_local  = LOCAL_COMMIT  and LOCAL_COMMIT:sub(1, 8)  or "unknown"
                local short_remote = remote_commit and remote_commit:sub(1, 8) or "unknown"
                dialog = ConfirmBox:new{
                    text = T(_("UPDATE AVAILABLE\nCurrent version: %1 (%2)\nUpdated version: %3 (%4)"), LOCAL_VERSION, short_local, remote_version, short_remote),
                    ok_text = _("Proceed"),
                    ok_callback = proceed,
                    cancel_text = _("Dismiss"),
                    cancel_callback = dismiss,
                }
                UIManager:show(dialog)
            else
                UIManager:show(Notification:new{
                    text = T(_("Newsstand is up to date (v%1)"), LOCAL_VERSION),
                })
            end
            return
        end
        UIManager:scheduleIn(0.5, poll)
    end
    poll()
end

-- Download the latest plugin files from GitHub and install them locally.
function NewsstandUI:_performUpdate(commit_sha)
    -- Determine plugin root directory from this file's location.
    local info = debug.getinfo(1, "S")
    local plugin_dir = ""
    if info and info.source then
        local src = info.source:sub(2)  -- strip leading "@"
        local dir = src:match("^(.*)/[^/]*$") or ""  -- modules/ui
        dir = dir:match("^(.*)/[^/]*$") or ""         -- modules
        dir = dir:match("^(.*)/[^/]*$") or ""         -- newsstand.koplugin (plugin root)
        plugin_dir = dir
    end

    local ffiutil = require("ffi/util")
    local tmpfile = os.tmpname()

    local msg = InfoMessage:new{ text = _("Downloading update…") }
    UIManager:show(msg)
    UIManager:forceRePaint()

    local plugin_dir_captured = plugin_dir

    local pid = ffiutil.runInSubProcess(function()
        local https = require("ssl.https")
        local ltn12 = require("ltn12")
        local socketutil = require("socketutil")
        local Config     = require("modules/data/config")

        local branch = Config.getArticleSettings().update_branch or "main"
        local raw_base = rawBaseFor(branch)

        local all_ok = true
        for _, rel_path in ipairs(UPDATE_FILES) do
            local sink = {}
            local url = cachebust(raw_base .. rel_path)
            local ok, code = https.request{
                url = url,
                sink = ltn12.sink.table(sink),
            }
            if ok and code == 200 then
                local content = table.concat(sink)
                local local_path = plugin_dir_captured .. "/" .. rel_path
                local f = io.open(local_path, "w")
                if f then
                    f:write(content)
                    f:close()
                else
                    all_ok = false
                end
            else
                all_ok = false
            end
        end

        local f = io.open(tmpfile, "w")
        if f then
            f:write(all_ok and "1" or "0")
            f:close()
        end
    end)
    if not pid then
        UIManager:close(msg)
        os.remove(tmpfile)
        UIManager:show(Notification:new{
            text = _("Failed to start update"),
        })
        return
    end

    self._update_check_pid = pid
    self._update_check_tmpfile = tmpfile

    local function poll()
        if ffiutil.isSubProcessDone(pid) then
            UIManager:close(msg)
            self._update_check_pid = nil
            local f = io.open(tmpfile, "r")
            local ok = f and f:read("*a") == "1" or false
            if f then f:close() end
            os.remove(tmpfile)
            self._update_check_tmpfile = nil

            if ok then
                -- Remember the new commit so we don't re-prompt next open.
                if commit_sha then Config.saveLastUpdateCommit(commit_sha) end
                -- Close the plugin UI so the new files take effect on next open.
                UIManager:close(self)
                -- Flush filesystem buffers so the newly written plugin files
                -- survive the restart (same as KOReader's own updaters).
                os.execute("sync")
                -- Restart KOReader automatically (same as KOReader's Exit menu).
                if Device:canRestart() then
                    UIManager:broadcastEvent(Event:new("Restart"))
                else
                    UIManager:show(Notification:new{
                        text = T(_("Plugin updated to v%1. Please restart KOReader to apply."), LOCAL_VERSION),
                    })
                end
            else
                UIManager:show(Notification:new{
                    text = _("Update failed"),
                })
            end
            return
        end
        UIManager:scheduleIn(0.5, poll)
    end
    poll()
end

-- Extract the provider name from a feed source name.
-- Feed names look like "Provider - Section" (e.g. "New York Times - Home").
-- Everything before the last " - " separator is the provider; feeds without
-- " - " are their own provider.
--   "New York Times - Home"  → "New York Times"
--   "BBC - World - News"     → "BBC - World"
--   "SoloFeed"               → "SoloFeed"
local function providerOf(source)
    if not source then return nil end
    local i = #source
    while i >= 3 do
        if source:sub(i - 2, i) == " - " then
            return source:sub(1, i - 3)
        end
        i = i - 1
    end
    return source
end

-- Title keywords that mark an article as sponsored / paid content.
-- Articles whose title contains any of these are excluded from the feed list.
local SPONSORED_KEYWORDS = {
    "sponsored", "advertisement", "advertising feature", "promoted",
    "paid post", "paid content", "brand content", "branded content",
    "sponsored content",
}

-- Return true when `art` looks like sponsored / paid content based on its title.
local function isSponsored(art)
    local title = (art.title or ""):lower()
    for _, kw in ipairs(SPONSORED_KEYWORDS) do
        if title:find(kw, 1, true) then
            return true
        end
    end
    return false
end

-- Apply the current feed + unread filters and rebuild the displayed list.
function NewsstandUI:_applyFilter(keep_page)
    local list = self.articles
    -- Saved always shows everything from all feeds — clears any per-feed selection.
    if self.filter_saved then
        self.filter_feeds = nil
    -- Per-feed filter applies regardless of unread/saved state.
    -- Unread keeps whatever per-feed selection is active (or all feeds if none).
    elseif self.filter_feeds then
        local by_feeds = {}
        for _, art in ipairs(list) do
            if self.filter_feeds[providerOf(art.source)] then
                table.insert(by_feeds, art)
            end
        end
        list = by_feeds
    end
    if self.filter_unread then
        local unread = {}
        for _, art in ipairs(list) do
            if not art.read then
                table.insert(unread, art)
            end
        end
        list = unread
    end
    if self.filter_saved then
        local saved = {}
        for _, art in ipairs(list) do
            if art.saved then
                table.insert(saved, art)
            end
        end
        list = saved
    end

    -- Search: filter articles by title substring match.
    if self.search_active and self.search_text and self.search_text ~= "" then
        local needle = self.search_text:lower()
        local matched = {}
        for _, art in ipairs(list) do
            local title = (art.title or ""):lower()
            if title:find(needle, 1, true) then
                table.insert(matched, art)
            end
        end
        list = matched
    end

    -- Always exclude sponsored / paid-content articles from the list.
    local unsponsored = {}
    for _, art in ipairs(list) do
        if not isSponsored(art) then
            table.insert(unsponsored, art)
        end
    end
    list = unsponsored

    self.filtered = (list ~= self.articles) and list or nil
    if not keep_page then
        self.show_page = 1
    end
    self:_populateItems()
end

-- Open a dialog to enter a search string for filtering article titles.
function NewsstandUI:_toggleSearch()
    local dialog
    dialog = InputDialog:new{
        title      = _("Search Titles"),
        input      = self.search_text,
        input_hint = _("Search article titles"),
        buttons    = {
            {
                {
                    text     = _("Cancel"),
                    id       = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text      = _("Clear"),
                    callback = function()
                        UIManager:close(dialog)
                        self.search_text = ""
                        self.search_active = false
                        self:_updateFilterButton()
                        self:_applyFilter()
                    end,
                },
                {
                    text      = _("Search"),
                    is_enter_default = true,
                    callback  = function()
                        local val = dialog:getInputText() or ""
                        self.search_text = val
                        self.search_active = (val ~= "")
                        self:_updateFilterButton()
                        self:_applyFilter()
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Clear the active search and repopulate the list.  Called from the footer's
-- clear button, which only appears when a search is active.
function NewsstandUI:_clearSearch()
    self.search_text = ""
    self.search_active = false
    self:_updateFilterButton()
    self:_applyFilter()
end

-- Open a dialog to pick feed filter (multi-select) and unread/saved toggles.
function NewsstandUI:_openFilterDialog()
    -- Collect unique providers from articles (e.g. "New York Times" for both
    -- "New York Times - Home" and "New York Times - World").
    local seen = {}
    local provider_names = {}
    for _, art in ipairs(self.articles) do
        local prov = providerOf(art.source)
        if prov and not seen[prov] then
            seen[prov] = true
            table.insert(provider_names, prov)
        end
    end
    table.sort(provider_names)

    local check = "\u{2611}"  -- ☑ checked
    local uncheck = "\u{2610}" -- ☐ unchecked
    local dialog
    local buttons = {
        -- Unread toggle
        {{ text = Icons.BOOK .. "  " .. (self.filter_unread
                and _("Showing Unread Only")
                or  _("Show Unread Only")),
           callback = function()
               UIManager:close(dialog)
               self.filter_unread = not self.filter_unread
               if self.filter_unread then self.filter_saved = false end
               self:_updateFilterButton()
               self:_applyFilter()
           end
        }},
        -- Saved toggle
        {{ text = Icons.SAVE .. "  " .. (self.filter_saved
                and _("Showing Saved Only")
                or  _("Show Saved Only")),
           callback = function()
               UIManager:close(dialog)
               self.filter_saved = not self.filter_saved
               if self.filter_saved then self.filter_unread = false end
               self:_updateFilterButton()
               self:_applyFilter()
           end
        }},
    }

    -- All Feeds button: clears per-feed selection and unread/saved filters.
    -- Checked when no per-feed filter is active (i.e. seeing all feeds).
    local all_feeds_active = self.filter_feeds == nil
    table.insert(buttons, {{
        text = (all_feeds_active and check or uncheck) .. "  " .. _("All Feeds"),
        callback = function()
            UIManager:close(dialog)
            self.filter_feeds = nil
            self.filter_unread = false
            self.filter_saved = false
            self:_updateFilterButton()
            self:_applyFilter()
        end
    }})

    -- Individual providers with checkboxes (two per row).  Toggling a provider
    -- when currently in "All Feeds" mode starts a new selection with just that
    -- provider.  Further toggles add/remove from the selection.
    local row = {}
    for _, name in ipairs(provider_names) do
        local selected = self.filter_feeds and self.filter_feeds[name]
        table.insert(row, {
            text = (selected and check or uncheck) .. "  " .. name,
            callback = function()
                UIManager:close(dialog)
                if self.filter_feeds == nil then
                    -- Transitioning from "all" to specific: start with just this one
                    self.filter_feeds = { [name] = true }
                else
                    -- Toggle: true → remove (nil), absent → true
                    if self.filter_feeds[name] then
                        self.filter_feeds[name] = nil
                    else
                        self.filter_feeds[name] = true
                    end
                    -- If no feeds selected (table is empty), go back to "all"
                    if next(self.filter_feeds) == nil then
                        self.filter_feeds = nil
                    end
                end
                self:_updateFilterButton()
                self:_applyFilter()
            end
        })
        if #row >= 2 then
            table.insert(buttons, row)
            row = {}
        end
    end
    if #row > 0 then
        table.insert(buttons, row)
    end

    -- Done button closes the dialog
    table.insert(buttons, {{ text = _("Done"), callback = function() UIManager:close(dialog) end }})

    dialog = ButtonDialog:new{
        title = _("Filter Feeds"),
        title_align = "left",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- Update the filter button text to reflect current feed + unread state.
function NewsstandUI:_updateFilterButton()
    local label = Icons.FILTER .. "  "
    -- Saved always shows all feeds, so per-feed selection is cleared.
    -- Unread keeps whatever per-feed selection is active.
    local show_feeds = not self.filter_saved and self.filter_feeds
    if show_feeds then
        -- Count and list selected feeds
        local count = 0
        local names = {}
        for name in pairs(self.filter_feeds) do
            count = count + 1
            table.insert(names, name)
        end
        table.sort(names)
        if count == 1 then
            label = label .. names[1]
        else
            label = label .. T(_("%1 feeds"), count)
        end
    else
        label = label .. _("All Feeds")
    end
    local filters = {}
    if self.search_active then table.insert(filters, _("Search")) end
    if self.filter_unread then table.insert(filters, _("Unread")) end
    if self.filter_saved  then table.insert(filters, _("Saved"))  end
    if #filters > 0 then
        label = label .. " (" .. table.concat(filters, ", ") .. ")"
    end
    self.filter_button:setText(label)
    self:_rebuildFooter()
    -- Notify the outer group to relayout so the footer picks up the new
    -- button widths (e.g. when "(Search)" is added/removed from the label).
    self.outer_group:resetLayout()
    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
end

-- Rebuild footer layout after filter button text changes.
function NewsstandUI:_rebuildFooter()
    local screen_w = Screen:getWidth()
    local filter_pad = PAD
    local nav_w = self.page_nav:getSize().w
    local filter_w = self.filter_button:getSize().w
    local search_w = self.search_button:getSize().w
    local status_w = self.fetch_status:getSize().w
    local clear_w = self.search_active and self.clear_button:getSize().w or 0
    local spacer_w = math.max(0, screen_w - filter_w - search_w - clear_w - status_w - nav_w - filter_pad - PAD)

    self.footer_group:clear()
    self.footer_group:resetLayout()
    table.insert(self.footer_group, HorizontalSpan:new{ width = filter_pad })
    table.insert(self.footer_group, self.filter_button)
    table.insert(self.footer_group, self.fetch_status)
    table.insert(self.footer_group, HorizontalSpan:new{ width = spacer_w })
    table.insert(self.footer_group, self.search_button)
    if self.search_active then
        table.insert(self.footer_group, self.clear_button)
    end
    table.insert(self.footer_group, self.page_nav)
end

-- Long-press context menu for a single article.
function NewsstandUI:_showArticleMenu(article)
    local ArticleMenu = require("modules/ui/article_menu")
    ArticleMenu.show(article, self.articles, function()
        self:_applyFilter(true)
    end, nil, function()
        self:onClose()
    end, true, nil)  -- from_feed_view: hide "Go to Feed View"; on_go_to_feed unused
end

-- Rebuild article_list for the current page and request a display refresh.
function NewsstandUI:_populateItems(thumbnails_only)
    local articles = self.filtered or self.articles
    local total    = #articles
    self._shown_articles = articles

    self.pages     = math.max(1, math.ceil(total / self.items_per_page))
    self.show_page = math.min(self.show_page, self.pages)

    -- Clear stale widgets and invalidate the cached layout size
    self.article_list:clear()
    self.article_list:resetLayout()

    -- Gap below the status bar so the first article isn't accidentally
    -- tapped when aiming for the hamburger menu (top-left of status bar).
    local top_gap = Screen:scaleBySize(15)
    table.insert(self.article_list, VerticalSpan:new{ width = top_gap })

    local start_idx   = (self.show_page - 1) * self.items_per_page + 1
    local end_idx     = math.min(start_idx + self.items_per_page - 1, total)
    local page_count  = end_idx - start_idx + 1
    local sep_h       = Size.line.thin
    local content_h   = page_count * ITEM_HEIGHT
                      + math.max(0, page_count - 1) * sep_h
    local remaining   = math.max(0, self.list_h - content_h)
    local gap_count   = math.max(1, page_count - 1)
    -- Cap the inter-article gap so articles don't drift far apart on tall
    -- screens; leftover space flows to the bottom spacer instead.
    local max_gap     = Screen:scaleBySize(8)
    local gap         = (page_count > 1) and math.min(math.floor(remaining / gap_count), max_gap) or 0
    local extra_px    = math.max(0, ((page_count > 1) and (remaining - gap * gap_count) or remaining) - top_gap)
    self.list_spacer.width = extra_px

    local art_settings = require("modules/data/config").getArticleSettings()
    for i = start_idx, end_idx do
        local item = ArticleItem:new{
            width        = self.item_width,
            height       = ITEM_HEIGHT,
            article      = articles[i],
            art_settings = art_settings,
            -- Tap opens the article.  If it's saved and an EPUB exists,
            -- open it in KOReader's regular reader (crengine); otherwise
            -- open it in the HTML reader.
            callback = function(article)
                if not article.read then
                    article.read = true
                    Cache.saveArticles(self.articles)
                    if self.filter_unread then
                        self:_applyFilter(true)
                    else
                        self:_populateItems()
                    end
                end
                if article.saved then
                    local Epub = require("modules/data/epub")
                    if Epub.exists(article) then
                        Epub.openInReader(article)
                        return
                    end
                end
                local ArticleReader = require("modules/ui/article_reader")
                ArticleReader.open{
                    article       = article,
                    articles      = articles,
                    article_index = i,
                    on_close      = function()
                        -- Restore parent article position if coming from a linked article
                        if _PARENT_ARTICLE_LINK and _PARENT_ARTICLE_PAGE then
                            for i, art in ipairs(self.articles) do
                                if art.link == _PARENT_ARTICLE_LINK then
                                    -- Parent article found; save state and repopulate
                                    -- showing the parent article at the saved page
                                    Cache.saveArticles(self.articles)
                                    self:_populateItems()
                                    _PARENT_ARTICLE_LINK = nil
                                    _PARENT_ARTICLE_PAGE = nil
                                    return
                                end
                            end
                        end
                        -- Merge any articles that exist only in the filtered
                        -- list (e.g. linked articles added via _openLink) into
                        -- the master list so they persist to disk. Without this,
                        -- Cache.saveArticles(self.articles) below would save the
                        -- master list and drop any linked articles that were
                        -- inserted into self.filtered but not self.articles.
                        if self.filtered then
                            for _, art in ipairs(self.filtered) do
                                local found = false
                                for _, ma in ipairs(self.articles) do
                                    if ma == art then found = true; break end
                                end
                                if not found then
                                    table.insert(self.articles, art)
                                end
                            end
                        end
                        Cache.saveArticles(self.articles)
                        if self.filter_unread then
                            self:_applyFilter(true)
                        else
                            self:_populateItems()
                        end
                    end,
                    -- Exit Plugin from article view: fully exit the plugin
                    -- by closing the feed view (which takes the reader with it).
                    on_exit = function()
                        self:onClose()
                    end,
                }
            end,
            hold_callback = function(article)
                self:_showArticleMenu(article)
            end,
        }
        table.insert(self.article_list, item)

        -- Dynamic-height separator between rows (omitted after the last item)
        if i < end_idx then
            local pad_top    = math.floor(gap / 2)
            local pad_bottom = gap - pad_top
            if pad_top > 0 then
                table.insert(self.article_list, VerticalSpan:new{ width = pad_top })
            end
            table.insert(self.article_list, LineWidget:new{
                background = require("ffi/blitbuffer").COLOR_LIGHT_GRAY,
                dimen      = Geom:new{ w = self.item_width, h = sep_h },
                style      = "solid",
            })
            if pad_bottom > 0 then
                table.insert(self.article_list, VerticalSpan:new{ width = pad_bottom })
            end
        end
    end

    -- Update footer controls
    self.page_label:setText(T(_("Page %1 of %2"), self.show_page, self.pages))
    self.footer_group:resetLayout()
    self.prev_button:enableDisable(self.show_page > 1)
    self.next_button:enableDisable(self.show_page < self.pages)

    self.outer_group:resetLayout()

    -- Full e-ink flash every 3 page turns to clear ghosting; fast partial
    -- update ("ui") on the others for snappy navigation.
    local refresh_mode = "ui"
    if not thumbnails_only then
        self._page_turn_count = (self._page_turn_count or 0) + 1
        if self._page_turn_count % 3 == 0 then refresh_mode = "full" end
    end
    UIManager:setDirty(self, function()
        return refresh_mode, self.dimen
    end)
    self:_startThumbnails()
end

-- Open a dialog to jump to a specific page.  Shows all page numbers as
-- tappable buttons (the current page is shown plain), arranged in rows of 5.
-- Auto-closes after a page is selected or "Done" is tapped.
function NewsstandUI:_openPageJumpDialog()
    local pages = self.pages or 1
    local current = self.show_page or 1

    local dialog
    local buttons = {
        -- Page adjustment buttons
        {
            { text = "-5", callback = function()
                UIManager:close(dialog)
                self.show_page = math.max(1, self.show_page - 5)
                self:_populateItems()
            end },
            { text = "-1", callback = function()
                UIManager:close(dialog)
                self.show_page = math.max(1, self.show_page - 1)
                self:_populateItems()
            end },
            { text = "+1", callback = function()
                UIManager:close(dialog)
                self.show_page = math.min(pages, self.show_page + 1)
                self:_populateItems()
            end },
            { text = "+5", callback = function()
                UIManager:close(dialog)
                self.show_page = math.min(pages, self.show_page + 5)
                self:_populateItems()
            end },
        },
        -- Current page: click to enter a custom page number
        {
            { text = T(_("Page %1 of %2"), current, pages), callback = function()
                UIManager:close(dialog)
                self:_enterCustomPage()
            end },
        },
        { { text = _("Done"), callback = function() UIManager:close(dialog) end } },
    }

    dialog = ButtonDialog:new{
        title     = T(_("Jump to Page"), current, pages),
        title_align = "left",
        buttons   = buttons,
    }
    UIManager:show(dialog)
end

-- Open an input dialog to jump directly to a specific page number.
function NewsstandUI:_enterCustomPage()
    local dialog
    dialog = InputDialog:new{
        title      = _("Jump to Page"),
        input      = tostring(self.show_page or 1),
        input_hint = _("Page number"),
        buttons    = {
            {
                { text = _("Cancel"), id = "close", callback = function()
                    UIManager:close(dialog)
                end },
                {
                    text      = _("Go"),
                    is_enter_default = true,
                    callback  = function()
                        local val = tonumber(dialog:getInputText() or "")
                        if val then
                            local pages = self.pages or 1
                            self.show_page = math.max(1, math.min(pages, val))
                            self:_populateItems()
                        end
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function NewsstandUI:nextPage()
    if self.show_page < self.pages then
        self.show_page = self.show_page + 1
        self:_populateItems()
        Config.saveLastFeedPage(self.show_page)
    end
end

function NewsstandUI:prevPage()
    if self.show_page > 1 then
        self.show_page = self.show_page - 1
        self:_populateItems()
        Config.saveLastFeedPage(self.show_page)
    end
end

function NewsstandUI:onSwipe(_, ges_ev)
    local pos = ges_ev.pos
    local edge_w = Screen:scaleBySize(80)
    logger.dbg("Newsstand: feed onSwipe dir=%s pos=%s edge_w=%d fl=%s nl=%s",
        ges_ev.direction,
        pos and string.format("(%d,%d)", pos.x, pos.y) or "nil",
        edge_w,
        tostring(Device:hasFrontlight()), tostring(Device:hasNaturalLight()))
    if pos then
        -- Skip vertical edge swipes here so they fall through to
        -- onSwipeLeftEdge / onSwipeRightEdge.
        if pos.x < edge_w and Device:hasFrontlight()
           and (ges_ev.direction == "north" or ges_ev.direction == "south") then
            logger.dbg("Newsstand: feed onSwipe skipping left-edge vertical swipe")
            return false
        end
        if pos.x > Screen:getWidth() - edge_w and Device:hasNaturalLight()
           and (ges_ev.direction == "north" or ges_ev.direction == "south") then
            logger.dbg("Newsstand: feed onSwipe skipping right-edge vertical swipe")
            return false
        end
    end

    if ges_ev.direction == "west" then
        self:nextPage()
        return true
    elseif ges_ev.direction == "east" then
        self:prevPage()
        return true
    elseif ges_ev.direction == "south" then
        -- Swipe down to fetch articles.
        self:_fetch()
        return true
    elseif ges_ev.direction == "northeast"
        or ges_ev.direction == "northwest"
        or ges_ev.direction == "southeast"
        or ges_ev.direction == "southwest" then
        UIManager:setDirty(nil, "full", nil, true)
        return false
    end
end

-- Left-edge vertical swipe: adjust frontlight brightness.
function NewsstandUI:onSwipeLeftEdge(_, ges_ev)
    if not Device:hasFrontlight() then return false end
    logger.dbg("Newsstand: feed onSwipeLeftEdge dir=%s", ges_ev.direction)
    if ges_ev.direction == "north" then
        self:_adjustBrightness(10)
        return true
    elseif ges_ev.direction == "south" then
        self:_adjustBrightness(-10)
        return true
    end
    return false
end

-- Right-edge vertical swipe: adjust frontlight warmth.
function NewsstandUI:onSwipeRightEdge(_, ges_ev)
    if not Device:hasNaturalLight() then return false end
    logger.dbg("Newsstand: feed onSwipeRightEdge dir=%s", ges_ev.direction)
    if ges_ev.direction == "north" then
        self:_adjustWarmth(10)
        return true
    elseif ges_ev.direction == "south" then
        self:_adjustWarmth(-10)
        return true
    end
    return false
end

-- Tap on the top bar: open KOReader's main menu (the "top shelf" menu that
-- appears when tapping the top of the screen in a book reader).  Bookshelf
-- registers its entries (Open Bookshelf, Settings, About, etc.) there via
-- addToMainMenu, so this shows bookshelf's options exactly as they appear
-- in bookshelf.  Existing clickable areas (hamburger menu on the left,
-- close button on the right) are excluded so they keep their own behavior.
--
-- UIManager:sendEvent only delivers a gesture to the TOPMOST widget
-- (Newsstand's), so FileManager underneath never sees the tap.  Forward it
-- to FM's own menu-open touch zone (the same zone KOReader uses when you tap
-- the top bar in the file browser / a book), exactly as
-- bookshelf.koplugin's GestureZones.tryFMZones does: walk FM's zones plus its
-- child modules' zones, match id:find("^filemanager_*") and the gesture
-- range, then call the zone's handler with the raw gesture.
--
-- No fallbacks (fm.handleEvent, fm.onMenuTap, UIManager:show(fm.menu)) and no
-- onCloseAllMenus hook: those are what made the menu take two taps to open and
-- left Newsstand's input dead after the menu closed.  FM owns its menu and
-- its open/close lifecycle; we just hand it the tap.
function NewsstandUI:onTapTopBar(widget, ges_ev)
    local pos = ges_ev.pos
    if not pos then return false end

    local button_size = Screen:scaleBySize(32)
    local pad = Screen:scaleBySize(10)
    local left_zone_w = button_size + pad      -- hamburger menu area
    local right_zone_w = button_size + pad     -- close button area

    -- Don't intercept taps on existing clickable areas.
    if pos.x < left_zone_w then
        return false  -- let the hamburger menu handle it
    end
    if pos.x > self.screen_w - right_zone_w then
        return false  -- let the close button handle it
    end

    -- Forward the tap to FileManager's menu-open zone so KOReader's main menu
    -- opens natively (bookshelf's entries show on it via addToMainMenu).
    local ok, FM = pcall(require, "apps/filemanager/filemanager")
    local fm = ok and FM and FM.instance
    if fm then
        local zone_lists = { fm._ordered_touch_zones }
        for _i, child in ipairs(fm) do
            if child ~= fm.file_chooser
               and type(child) == "table"
               and type(child._ordered_touch_zones) == "table" then
                zone_lists[#zone_lists + 1] = child._ordered_touch_zones
            end
        end
        for _i, zones in ipairs(zone_lists) do
            for _j, tzone in ipairs(zones) do
                local id = tzone.def and tzone.def.id
                if id and type(id) == "string" and id:find("^filemanager_")
                   and tzone.gs_range and tzone.gs_range:match(ges_ev)
                   and tzone.handler then
                    if tzone.handler(ges_ev) then return true end
                end
            end
        end
    end

    return false
end

-- Adjust frontlight brightness by delta (positive = brighter).
function NewsstandUI:_adjustBrightness(delta)
    if not Device:hasFrontlight() then return end
    local powerd = Device:getPowerDevice()
    local cur = powerd:frontlightIntensity()
    local new_val = math.max(powerd.fl_min, math.min(powerd.fl_max, cur + delta))
    logger.dbg("Newsstand: feed _adjustBrightness delta=%d cur=%d new=%d",
        delta, cur, new_val)
    powerd:setIntensity(new_val)
    powerd:updateResumeFrontlightState()
    local Notification = require("ui/widget/notification")
    UIManager:show(Notification:new{
        text = string.format(_("Brightness: %d%%"), math.floor(new_val / powerd.fl_max * 100)),
    })
end

-- Adjust frontlight warmth by delta (positive = warmer).
function NewsstandUI:_adjustWarmth(delta)
    if not Device:hasNaturalLight() then return end
    local powerd = Device:getPowerDevice()
    local cur = powerd:frontlightWarmth()
    local new_val = math.max(0, math.min(100, cur + delta))
    logger.dbg("Newsstand: feed _adjustWarmth delta=%d cur=%d new=%d",
        delta, cur, new_val)
    powerd:setWarmth(new_val)
    local Notification = require("ui/widget/notification")
    UIManager:show(Notification:new{
        text = string.format(_("Warmth: %d%%"), new_val),
    })
end

function NewsstandUI:onNextPage()
    self:nextPage()
    return true
end

function NewsstandUI:onPrevPage()
    self:prevPage()
    return true
end

function NewsstandUI:onClose()
    self.native_status_bar:stop()
    self._closed = true
    self:_stopThumbnails()
    if self._thumb_unsaved then Cache.saveArticles(self.articles) end
    -- Remember the feed view page so the user returns to it on next open.
    Config.saveLastFeedPage(self.show_page)
    UIManager:close(self)
    -- Full e-ink flash so the screen underneath redraws without ghosting.
    UIManager:setDirty(nil, "full")
end

return NewsstandUI
