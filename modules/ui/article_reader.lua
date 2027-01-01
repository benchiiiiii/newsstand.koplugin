-- Newsstand: Article Reader
-- Paged HTML article viewer.  Uses HtmlBoxWidget (KOReader's built-in HTML/CSS
-- engine) so paragraphs, bold, lists, and inline images all render correctly.
-- The HTML is laid out into pages, so the user swipes left/right to turn pages
-- and up/down to move between articles -- much like KOReader's own reader.
--
-- Layout mirrors KOReader's epub reader:
--   * top   : alt bar (title bar) with the article title, a clickable settings
--             icon (opens the font/size/spacing popup) and a close icon.
--             Tapping the title opens the article context menu.
--   * middle: the paginated article (HtmlBoxWidget).
--   * bottom: status bar with "Page X of Y" on the right above a full-width
--             progress bar, and the percent readout at the right edge.
--             Tapping the progress bar jumps to that location in the article.
--
-- Images referenced by remote URLs are downloaded on first open and cached
-- locally so they persist across sessions.  The resource directory is passed
-- to HtmlBoxWidget so the engine resolves the local filenames correctly.
--
-- Constructor fields:
--   article  table  { title, content, full_text, … } from Parser
--   articles optional full list for prev/next navigation
--   article_index position of `article` within `articles`
--   on_close callback when user exits the reader (not on navigate)

local Blitbuffer       = require("ffi/blitbuffer")
local Config           = require("modules/data/config")
local Device           = require("device")
local Event            = require("ui/event")
local FrameContainer   = require("ui/widget/container/framecontainer")
local Geom             = require("ui/geometry")
local GestureRange     = require("ui/gesturerange")
local HtmlBoxWidget    = require("ui/widget/htmlboxwidget")
local HorizontalGroup  = require("ui/widget/horizontalgroup")
local HorizontalSpan   = require("ui/widget/horizontalspan")
local Images           = require("modules/data/images")
local ImageViewer      = require("ui/widget/imageviewer")
local InputContainer   = require("ui/widget/container/inputcontainer")
local LineWidget       = require("ui/widget/linewidget")
local ButtonDialog     = require("ui/widget/buttondialog")
local Font             = require("ui/font")
local Icons            = require("modules/ui/icons")
local Notification     = require("ui/widget/notification")
local ProgressWidget   = require("ui/widget/progresswidget")
local QRMessage        = require("ui/widget/qrmessage")
local Size             = require("ui/size")
local TextWidget       = require("ui/widget/textwidget")
local TitleBar         = require("ui/widget/titlebar")
local NativeStatusBar  = require("modules/ui/native_status_bar")
local Translator       = require("ui/translator")
local UIManager        = require("ui/uimanager")
local VerticalGroup    = require("ui/widget/verticalgroup")
local logger           = require("logger")
local _                = require("gettext")

local Screen    = Device.screen
local IMAGE_DIR = Images.IMAGE_DIR

-- Escape the five XML/HTML special characters.
local function escapeHtml(s)
    local r = (s or "")
        :gsub("&",  "&amp;")
        :gsub("<",  "&lt;")
        :gsub(">",  "&gt;")
        :gsub('"',  "&quot;")
        :gsub("'",  "&#39;")
    return r
end

local Dates = require("modules/data/dates")
local formatDate = function(raw) return Dates.formatDate(raw) end

-- Estimate reading time from plain text (~200 wpm).  Returns "N min read"
-- or nil when the text is too short to be worth displaying.
local function readingTime(text)
    if not text or text == "" then return nil end
    local words = 0
    for _ in text:gmatch("%S+") do words = words + 1 end
    local mins = math.max(1, math.ceil(words / 200))
    return mins .. " min read"
end

-- Remove the first <h1/h2/h3> from html whose plain text matches title.
-- Feeds often include the article title as the first heading in the body,
-- which is redundant now that we inject our own <h1>.
local function stripLeadingTitle(html, title)
    if not title or title == "" then return html end
    local function norm(s)
        return s
            :gsub("<[^>]+>", "")
            :gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">")
            :gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&[^;]+;", "")
            :gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    end
    local title_norm = norm(title):lower()
    local result = html:gsub("<[hH][123][^>]*>([%s%S]-)</[hH][123]>",
        function(inner)
            if norm(inner):lower() == title_norm then return "" end
        end, 1)
    return result
end

-- ── CSS ───────────────────────────────────────────────────────────────────────
-- MuPDF does not DPI-scale CSS pt values, so we must scale font-size ourselves
-- via Screen:scaleBySize() to match KOReader's native font sizing.
-- line_spacing is stored as an integer x10 (15 = 1.5).
-- When the user picks a font file we load it via @font-face so MuPDF uses the
-- exact file rather than trying to match a family name.
local function makeCSS(prefs)
    local font_face_rule = ""
    local font_family    = "serif"
    if prefs.font_file and prefs.font_file ~= "" then
        font_face_rule = string.format(
            '@font-face { font-family: "UserFont"; src: url("%s"); }\n',
            prefs.font_file)
        font_family = '"UserFont", serif'
    end
    local scaled_size = Screen:scaleBySize(prefs.font_size)
    return font_face_rule .. string.format([[
@page { margin: 0; }
body {
    margin: 0 !important;
    padding: 0 1em !important;
    font-family: %s;
    font-size: %.1fpt;
    line-height: %.1f;
    text-align: justify;
}
.content             { margin: 0 1em 0 1em !important; padding-top: 0.5em !important; }
p                    { margin: 1em 0 !important; }
h1                  { font-weight: bold; margin: 0.2em 0 0.6em !important; }
h2, h3, h4, h5      { font-weight: bold; margin: 1.2em 0 0.6em !important; }
img                  { min-width: 40%% !important; max-width: 100%% !important; height: auto !important; display: block !important; margin: 1em auto !important; }
ol, ul               { margin: 0.8em 0 !important; padding: 0 2em !important; }
li                   { margin: 0.4em 0 !important; }
blockquote           { margin: 1em 1.5em !important; }
a                    { text-decoration: underline; }
.img-link             { display: block !important; text-align: center !important; text-decoration: none !important; }
	.meta                { font-size: 0.85em; margin: 0 0 0.2em !important; }
hr                   { border: none; border-top: 1px solid #999999 !important; margin: 1.2em 0 1.5em !important; }
figure               { text-align: center; margin: 1em 0 !important; }
]], font_family, scaled_size, prefs.line_spacing / 10)
end

-- ─────────────────────────────────────────────────────────────────────────────
local ArticleReader = InputContainer:extend{
    article       = nil,   -- populated by caller
    articles      = nil,   -- optional: full list for prev/next navigation
    article_index = 0,     -- position of `article` within `articles`
    on_close      = nil,   -- callback when user exits the reader (not on navigate)
    on_exit       = nil,   -- callback when user exits the plugin (fully closes feed view too)
    start_page    = 1,     -- page to open on (restored "remember my place" position)
    parent_article = nil,  -- article we came from (linked article): back returns to it
    parent_page   = 1,     -- page we were on when the linked article was opened
    _from_link    = false, -- set true when opened via _openLink(); back nav only for this case
    html_widget   = nil,   -- the HtmlBoxWidget that lays out pages
    page_label    = nil,   -- "Page X of Y" status text
    label_span    = nil,   -- spacer pushing the page label to the right edge
    label_row     = nil,   -- status bar row holding the page label
    progress_pct  = nil,   -- "N%" status text
    progress_bar  = nil,   -- progress bar widget in the status bar
    html_body     = nil,   -- cached HTML so we can rebuild on font changes
    html_css      = nil,   -- cached CSS so we can rebuild on font changes
    screen_w      = 0,
    screen_h      = 0,
    pct_max_w     = 0,   -- width of widest percent text ("100%"), for label alignment
    scroll_w      = 0,
    scroll_h      = 0,
}

function ArticleReader:init()
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    self.screen_w  = screen_w
    self.screen_h  = screen_h

    self.key_events = {
        Close = { { "Back" }, doc = "close article reader" },
    }

    -- Swipe left/right to turn pages, up/down to change articles.
    local full_range = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h }
    self.ges_events.Swipe = {
        GestureRange:new{ ges = "swipe", range = full_range },
    }

    -- Two-finger swipe right: close the reader and return to the feed view.
    self.ges_events.TwoFingerSwipe = {
        GestureRange:new{
            ges      = "two_finger_swipe",
            range    = full_range,
            direction = "east",
        },
    }

    -- Text selection gestures (propagated to HtmlBoxWidget)
    self.ges_events.HoldStartText = {
        GestureRange:new{ ges = "hold", range = full_range },
    }
    self.ges_events.HoldPanText = {
        GestureRange:new{ ges = "hold_pan", range = full_range },
    }
    self.ges_events.HoldReleaseText = {
        GestureRange:new{ ges = "hold_release", range = full_range },
    }

    self.prefs = Config.getReaderSettings()

    -- ── Native-style status bar (back | title | time + battery | close) ─
    -- Match feed view size: same buttons and touch target as the hamburger menu.
    local has_parent = self.parent_article ~= nil
    self.native_status_bar = NativeStatusBar:new{
        width         = screen_w,
        left_icon     = "chevron.left",
        left_callback = has_parent
            and function() self:_goBack() end
            or  function() self:onClose() end,
        title         = self.article.title or "",
        title_face    = Font:getFace("xx_smallinfofont"),
        button_size   = Screen:scaleBySize(28),
        button_pad    = Screen:scaleBySize(10),
    }
    local native_status_bar_h = self.native_status_bar:getHeight()
    local title_h = 0  -- title lives in the status bar; no separate title bar

    -- Tap the title area in the status bar to show the article context menu.
    -- The title sits between the back button (left) and the time (right).
    local left_button_w = Screen:scaleBySize(36)
    self.ges_events.TapTitle = {
        GestureRange:new{
            ges   = "tap",
            range = Geom:new{ x = left_button_w, y = 0, w = screen_w - left_button_w - 100, h = native_status_bar_h },
        },
    }

    -- ── Build HTML body & CSS ─────────────────────────────────────────────────
    local content_parts = {}

    -- Banner image rendered inside the HTML content
    local article_images_enabled = Config.getArticleSettings().article_images_enabled
    if article_images_enabled and self.article.image_path then
        local fname = self.article.image_path:match("([^/]+)$")
        if fname then
            table.insert(content_parts,
                '<a class="img-link" href="quickrss-img:' .. fname .. '">'
                .. '<img src="' .. fname .. '" style="width:100%">'
                .. '</a>')
        end
    end

    -- Title as H1
    table.insert(content_parts,
        '<h1>' .. escapeHtml(self.article.title) .. '</h1>')

    -- Meta line 1: "Source" (news provider on its own line)
    if self.article.source and self.article.source ~= "" then
        table.insert(content_parts,
            '<p class="meta">' .. escapeHtml(self.article.source) .. '</p>')
    end

    -- Meta line 2: "Author" (authors on their own line)
    if self.article.author and self.article.author ~= "" then
        table.insert(content_parts,
            '<p class="meta">' .. escapeHtml(self.article.author) .. '</p>')
    end

    -- Meta line 3: "Date | reading time"
    local meta3_parts = {}
    local fmt_date = formatDate(self.article.date)
    if fmt_date then
        table.insert(meta3_parts, escapeHtml(fmt_date))
    end
    local rt = readingTime(self.article.full_text)
    if rt then
        table.insert(meta3_parts, rt)
    end
    if #meta3_parts > 0 then
        table.insert(content_parts,
            '<p class="meta">' .. table.concat(meta3_parts, " | ") .. '</p>')
    end

    table.insert(content_parts, '<hr>')

    -- ── Body content ──────────────────────────────────────────────────────────
    -- Use raw HTML content; fall back to wrapping full_text if content is empty.
    local body = self.article.content or ""
    if body == "" then
        body = "<p>" .. (self.article.full_text or _("No content available.")) .. "</p>"
    end

    -- Remove any leading heading that duplicates the article title (we already
    -- render it as <h1> in the header above).
    body = stripLeadingTitle(body, self.article.title)

    -- Strip NYT "see more of our coverage" promotional boilerplate.
    -- Matches across newlines inside <p>, <div>, or <section> blocks.
    -- Both quantifiers are lazy so only the block containing the phrase is
    -- removed (a greedy trailing quantifier would eat the rest of the article).
    local function stripNytBoilerplate(html)
        for _, phrase in ipairs({"see more of our coverage", "See more of our coverage"}) do
            for _, tag in ipairs({"p", "div", "section"}) do
                html = html:gsub("<" .. tag .. "[^>]*>[%s%S]-" .. phrase .. "[%s%S]-</" .. tag .. ">", "")
            end
        end
        return html
    end
    body = stripNytBoilerplate(body)

    -- Strip "Article continues below" / "Story continues below" style promo
    -- placeholders that publishers drop into the article body.
    local function stripContinuesBoilerplate(html)
        for _, phrase in ipairs({
            "article continues below", "Article continues below",
            "story continues below", "Story continues below",
            "read more below", "Read more below",
            "content continues below", "Content continues below",
        }) do
            -- Only match <p> tags, not <div>/<section>. A <div> can wrap the
            -- entire article body, so matching it would strip the whole article.
            -- Boilerplate text lives in its own paragraph.
            html = html:gsub("<p[^>]*>[%s%S]-" .. phrase .. "[%s%S]-</p>", "")
        end
        return html
    end
    body = stripContinuesBoilerplate(body)

    -- Helper: escape Lua pattern special chars (used for class name matching).
    local function escPat(s)
        return s:gsub("([%(%)%.%%%+%-%*%?%[%^%$])", "%%%1")
    end

    -- Strip entire promotional/containment blocks by CSS class name.
    -- These blocks wrap newsletter signups, CRM/social/community promos,
    -- ad placeholders, topic tags, comment prompts, and "Most Popular"
    -- sections.  Stripping by class removes the whole container including
    -- all nested content, without risking the article body (which is plain
    -- <p> tags, not wrapped in these promo containers).
    -- Uses tag counting (not regex) so nested tags of the same type are
    -- handled correctly.
    local function stripContainerByClass(html, class_name)
        local escaped = escPat(class_name)
        local open_pat = '<(%w+)[^>]*class="[^"]*' .. escaped .. '[^"]*"[^>]*>'
        local pos = 1
        while true do
            local open_s, open_e, tag_name = html:find(open_pat, pos)
            if not open_s then break end
            -- Count open/close tags to find the matching close tag.
            local depth = 1
            local search = open_e + 1
            local close_e = nil
            while depth > 0 do
                local next_open_s, next_open_e = html:find('<' .. tag_name .. '[^>]', search)
                local next_close_s, next_close_e = html:find('</' .. tag_name .. '>', search)
                if not next_close_s then break end
                if next_open_s and next_open_s < next_close_s then
                    depth = depth + 1
                    search = next_open_e + 1
                else
                    depth = depth - 1
                    if depth == 0 then
                        close_e = next_close_e
                    else
                        search = next_close_e + 1
                    end
                end
            end
            if not close_e then break end
            html = html:sub(1, open_s - 1) .. html:sub(close_e + 1)
            pos = open_s
        end
        return html
    end

    -- Times of Israel + general publisher promo blocks to remove entirely
    body = stripContainerByClass(body, "newsletter-article")     -- newsletter signup
    body = stripContainerByClass(body, "crm-post-module")        -- CRM/social/community promo
    body = stripContainerByClass(body, "banner-placeholder")     -- ad placeholders
    body = stripContainerByClass(body, "article-topics")         -- topic tags at bottom
    body = stripContainerByClass(body, "before-conversation")    -- comment section prompt
    body = stripContainerByClass(body, "o-w-comments-wrap")      -- comments section
    -- Most Popular section (identified by id, not class)
    do
        local open_s, open_e = body:find('<(%w+)[^>]*id="most"[^>]*>')
        if open_s then
            local tag_name = body:match('^(%w+)', open_s + 1)
            local depth = 1
            local search = open_e + 1
            local close_e = nil
            while depth > 0 do
                local next_open_s, next_open_e = body:find('<' .. tag_name .. '[^>]', search)
                local next_close_s, next_close_e = body:find('</' .. tag_name .. '>', search)
                if not next_close_s then break end
                if next_open_s and next_open_s < next_close_s then
                    depth = depth + 1
                    search = next_open_e + 1
                else
                    depth = depth - 1
                    if depth == 0 then close_e = next_close_e else search = next_close_e + 1 end
                end
            end
            if close_e then
                body = body:sub(1, open_s - 1) .. body:sub(close_e + 1)
            end
        end
    end
    body = stripContinuesBoilerplate(body)

    -- Pick the best srcset candidate: the one with the largest width descriptor,
    -- falling back to the first descriptorless URL.  Returns "" when there is none.
    local function best_srcset_candidate(srcset)
        local best_url, best_w = "", 0
        for cand in (srcset or ""):gmatch("[^,]+") do
            local url = cand:match("^%s*([^%s]+)")
            if url then
                local w = tonumber(cand:match("(%d+)w%s*$"))
                if w then
                    if w > best_w then best_w, best_url = w, url end
                elseif best_w == 0 then
                    best_url = url
                end
            end
        end
        return best_url
    end

    -- Copy data-src to src for lazy-loaded images (e.g. The Globe and Mail).
    -- The Globe uses data-src instead of src for article cover images; without
    -- a src the  tag renders nothing, leaving only alt text like
    -- "open this photo in gallery".  Runs before constrainImages/localizeImages
    -- so the real URL flows through the normal download pipeline.
    -- Protocol-relative URLs (//...) are upgraded to https: so localizeImages
    -- can match and download them.
    local function fillDataSrc(html)
        html = html:gsub("<[Ii][Mm][Gg][^>]*>", function(tag)
            local ds = tag:match('data%-src%s*=%s*["\']([^"\']+)["\']')
            if not ds then
                -- No data-src: promote the best srcset / data-srcset candidate when
                -- src is missing, empty, a data: URI or protocol-relative, so
                -- responsive-image-only sites still show their pictures.
                local src = tag:match('[Ss][Rr][Cc]%s*=%s*["\']([^"\']*)["\']')
                if not src or src == "" or src:match('^data:') or src:match('^//') then
                    local ss = tag:match('data%-srcset%s*=%s*["\']([^"\']+)["\']')
                        or tag:match('[Ss][Rr][Cc][sS][Ee][Tt]%s*=%s*["\']([^"\']+)["\']')
                    if ss then ds = best_srcset_candidate(ss) end
                end
                if not ds then return tag end
            end
            -- If tag already has a real (non-empty, non-data:, non-//) src, leave it.
            local src = tag:match('[Ss][Rr][Cc]%s*=%s*["\']([^"\']*)["\']')
            if src and src ~= "" and not src:match('^data:') and not src:match('^//') then
                return tag
            end
            -- Upgrade protocol-relative URLs so they can be downloaded.
            if ds:match("^//") then ds = "https:" .. ds end
            -- Replace existing src (empty or placeholder) or add one.
            if tag:find('[Ss][Rr][Cc]%s*=') then
                tag = tag:gsub('([Ss][Rr][Cc]%s*=%s*)["\'][^"\']*["\']',
                    function(eq) return eq .. '"' .. ds .. '"' end, 1)
            else
                tag = tag:gsub("(/?)>$", function(close)
                    return ' src="' .. ds .. '"' .. close .. ">"
                end)
            end
            return tag
        end)
        return html
    end
    body = fillDataSrc(body)

    -- Upgrade any remaining protocol-relative src="//..." to https://...
    -- so localizeImages can match and download them.
    body = body:gsub('([Ss][Rr][Cc]%s*=%s*)"//([^"]+)"',
        function(eq, host) return eq .. '"https://' .. host .. '"' end)

    -- Helper: remove  tags whose src starts with base_url.
    -- Always uses prefix matching so query strings / variant suffixes are accepted.
    -- Images nested inside a <figure> (inline article photos, usually with a
    -- caption) are kept: stripping them would delete the article's inline photo
    -- along with its feed thumbnail, leaving caption text with no image.
    -- max: maximum replacements (nil = unlimited).
    local function stripImgByBase(html, base_url, max)
        local ep = escPat(base_url)
        local pats = {
            '<[Ii][Mm][Gg][^>]*[Ss][Rr][Cc]%s*=%s*"' .. ep .. '[^"]*"[^>]*/?>',
            "<[Ii][Mm][Gg][^>]*[Ss][Rr][Cc]%s*=%s*'" .. ep .. "[^']*'[^>]*/?>",
        }
        -- Gather every matching tag span, then decide per tag.
        local matches, limit, pos = {}, max or math.huge, 1
        for _, pat in ipairs(pats) do
            local s, e = html:find(pat)
            while s do
                matches[#matches + 1] = { s = s, e = e }
                s, e = html:find(pat, e + 1)
            end
        end
        table.sort(matches, function(a, b) return a.s < b.s end)

        local out, removed = {}, 0
        for _, m in ipairs(matches) do
            if removed >= limit then break end
            local before = html:sub(1, m.s - 1)
            local n_open  = select(2, before:gsub("<[Ff][Ii][Gg][Uu][Rr][Ee][%s/>][^>]*>", ""))
            local n_close = select(2, before:gsub("</[Ff][Ii][Gg][Uu][Rr][Ee]>", ""))
            out[#out + 1] = html:sub(pos, m.s - 1)
            if n_open > n_close then
                -- Inside a figure: keep the inline article image.
                out[#out + 1] = html:sub(m.s, m.e)
            else
                removed = removed + 1  -- strip standalone banner image
            end
            pos = m.e + 1
        end
        out[#out + 1] = html:sub(pos)
        return table.concat(out)
    end

    if article_images_enabled then
        -- Pass 1 (pre-localization): remove all size variants of the banner image.
        if self.article.image_url then
            local base = self.article.image_url:match("^([^?#]+)") or self.article.image_url
            local stem = base:match("^(.-)%-%d+x%d+%.[^./]+$")
                         or base:match("^(.+)%.[^./]+$")
            if stem and stem ~= "" then base = stem end
            body = stripImgByBase(body, base)  -- no limit: removes all size variants
        end

        -- Strip explicit width/height/style attrs so CSS max-width takes effect,
        -- then download remote images and rewrite src to local filenames.
        body = Images.constrainImages(body)
        if require("ui/network/manager"):isConnected() then
            body = Images.localizeImages(body)
        else
            -- Don't stall on downloads that can't succeed while offline.
            body = body:gsub("<[Ii][Mm][Gg][^>]-[Ss][Rr][Cc]%s*=%s*[\"']https?://[^>]*>", "")
        end

        -- Pass 2 (post-localization): strip by the local filename (safety net for
        -- any variant that survived Pass 1 after URL rewriting).
        if self.article.image_path then
            local fname = self.article.image_path:match("([^/]+)$")
            if fname then
                body = stripImgByBase(body, fname, 1)
            end
        end

        -- Wrap  tags in tappable links for full-screen preview.
        body = body:gsub('(<img[^>]*src%s*=%s*")([^"]+)("[^>]*/?>)',
            function(pre, src, post)
                return '<a class="img-link" href="quickrss-img:' .. src .. '">'
                    .. pre .. src .. post .. '</a>'
            end)
    else
        -- Images disabled: strip all  tags (and stray  tag closers)
        -- so they don't show as broken placeholders.
        body = body:gsub("<[Ii][Mm][Gg][^>]*/?>", "")
        body = body:gsub("</[Ii][Mm][Gg]%s*>", "")
    end

    self.html_body = '<div class="content">\n'
        .. table.concat(content_parts, "\n") .. "\n"
        .. body
        .. "\n</div>"
    self.html_css = makeCSS(self.prefs)

    -- ── Bottom status bar: page label above progress bar, percent at right ──
    local gap   = Screen:scaleBySize(4)   -- gap between label row and bar row
    local pct_w = Screen:scaleBySize(40)  -- room for "100%"
    local label_w = Screen:scaleBySize(150) -- room for "Page N of N"

    self.page_label = TextWidget:new{
        text = "",
        face = Font:getFace("cfont", 14),
    }

    self.progress_pct = TextWidget:new{
        text = "0%",
        face = Font:getFace("cfont", 14),
    }

    -- Progress bar spans nearly the full width; percent text sits at the right edge.
    local progress_bar = ProgressWidget:new{
        width  = screen_w - pct_w - gap,
        height = Screen:scaleBySize(7),
        percentage = 0,
        bordersize = Screen:scaleBySize(1),
        radius     = Screen:scaleBySize(2),
    }
    self.progress_bar = progress_bar

    -- Top row: page label pushed all the way to the right so that its right
    -- edge lines up with the percent readout on the row below.  The spacer
    -- width is recomputed whenever the label text changes
    -- (see _updatePageLabel).
    -- Reserved width for the percent column (same as pct_w below).  The page
    -- label's right edge is aligned with the percent readout's right edge, so
    -- we measure the widest percent text ("100%") once and use it as the
    -- alignment target.
    local pct_test = TextWidget:new{
        text = "100%",
        face = Font:getFace("cfont", 14),
    }
    self.pct_max_w = pct_test:getSize().w
    pct_test:free()

    self.label_span = HorizontalSpan:new{ width = screen_w - label_w }
    self.label_row = HorizontalGroup:new{
        align = "center",  -- vertically center label within its row
        self.label_span,
        self.page_label,
    }

    self.status_bar = VerticalGroup:new{
        align = "left",
        self.label_row,
        -- Bottom row: progress bar spanning most of the width, then percent
        HorizontalGroup:new{
            align = "center",  -- vertically center bar + percentage text (in line)
            progress_bar,
            HorizontalSpan:new{ width = gap },
            self.progress_pct,
        },
    }
    local status_h = self.status_bar:getSize().h + gap

    -- Tap the progress bar to jump to that location in the article (like KOReader).
    self.ges_events.TapStatus = {
        GestureRange:new{
            ges = "tap",
            range = Geom:new{ x = 0, y = screen_h - status_h,
                              w = screen_w, h = status_h },
        },
    }

    -- Tap on the left/right third of the content area to turn pages.
    local third = math.floor(screen_w / 3)
    local tap_h = screen_h - native_status_bar_h - status_h
    self.ges_events.TapLeft = {
        GestureRange:new{
            ges   = "tap",
            range = Geom:new{ x = 0, y = native_status_bar_h, w = third, h = tap_h },
        },
    }
    self.ges_events.TapRight = {
        GestureRange:new{
            ges   = "tap",
            range = Geom:new{ x = screen_w - third, y = native_status_bar_h, w = third, h = tap_h },
        },
    }

    -- Content height = screen minus status bar, separator line and status bar.
    self.scroll_w = screen_w
    self.scroll_h = screen_h - native_status_bar_h - status_h - Size.line.thin

    -- Edge swipes for frontlight brightness (left edge) and warmth (right edge),
    -- mirroring KOReader's native reader gesture zones.
    -- Ranges are always created so edge swipes can be detected; handlers check
    -- device capability and report if frontlight/natural light isn't available.
    local edge_w = Screen:scaleBySize(80)
    local edge_h = screen_h - native_status_bar_h - status_h
    local edge_y = native_status_bar_h
    self.ges_events.SwipeLeftEdge = {
        GestureRange:new{
            ges   = "swipe",
            range = Geom:new{ x = 0, y = edge_y, w = edge_w, h = edge_h },
        },
    }
    self.ges_events.SwipeRightEdge = {
        GestureRange:new{
            ges   = "swipe",
            range = Geom:new{ x = screen_w - edge_w, y = edge_y, w = edge_w, h = edge_h },
        },
    }

    -- ── Layout: native status bar → separator → paged HTML → separator → status bar ─
    self.layout_group = VerticalGroup:new{ align = "left", self.native_status_bar }
    table.insert(self.layout_group, LineWidget:new{ dimen = Geom:new{ w = screen_w, h = Size.line.thin } })
    self.html_idx = #self.layout_group + 1
    table.insert(self.layout_group, HtmlBoxWidget:new{
        dimen                   = Geom:new{ w = self.scroll_w, h = self.scroll_h },
        dialog                  = self,
        highlight_text_selection = true,
        html_link_tapped_callback = function(link)
            self:_onLinkTapped(link)
        end,
    })
    self:_applyContent()  -- set HTML/CSS, paginate (starts on page 1)

    -- "Remember my place": when reopening an article the user left mid-read,
    -- jump back to the page they were on.  Clamp to the valid page range.
    if self.start_page and self.start_page > 1 then
        local html = self.layout_group[self.html_idx]
        if html and html.page_count and html.page_count > 0 then
            local page = math.max(1, math.min(self.start_page, html.page_count))
            if page ~= html.page_number then
                html:setPageNumber(page)
                html:freeBb()
                html:_render()
            end
        end
    end
    self:_updatePageLabel()

    table.insert(self.layout_group, LineWidget:new{ dimen = Geom:new{ w = screen_w, h = Size.line.thin } })
    table.insert(self.layout_group, self.status_bar)

    self[1] = FrameContainer:new{
        width      = screen_w,
        height     = screen_h,
        padding    = 0,
        margin     = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        self.layout_group,
    }

    -- Start the native status bar time/battery updates (once per minute).
    self.native_status_bar:start(self)
end

function ArticleReader:_applyContent()
    local html = self.layout_group[self.html_idx] -- HtmlBoxWidget
    html:setContent(self.html_body, self.html_css,
                    Screen:scaleBySize(self.prefs.font_size),
                    false, nil, IMAGE_DIR)
    -- Start on the first page of the (newly laid out) document.
    html:setPageNumber(1)
    self:_updatePageLabel()
end

function ArticleReader:_pageLabelText()
    local html = self.layout_group[self.html_idx]
    if not html or not html.page_count then
        return ""
    end
    return string.format("Page %d of %d", html.page_number, html.page_count)
end

function ArticleReader:_updatePageLabel()
    local html = self.layout_group[self.html_idx]
    if self.progress_bar and html and html.page_count and html.page_count > 0 then
        local pct = html.page_number / html.page_count
        self.progress_bar:setPercentage(pct)
        self.progress_pct:setText(string.format("%.0f%%", pct * 100))
    end
    if self.page_label then
        self.page_label:setText(self:_pageLabelText())
        -- Align the page label's right edge with the percent readout's right
        -- edge (not the screen edge).  The percent column starts at
        -- screen_w - pct_w and the percent text sits inside it.
        if self.label_span then
            local label_w  = self.page_label:getSize().w
            local pct_w    = Screen:scaleBySize(40)
            local pct_act_w = self.progress_pct:getSize().w
            local target_right = self.screen_w - pct_w + pct_act_w
            self.label_span.width = math.max(0, target_right - label_w)
            self.label_row:resetLayout()
            self.status_bar:resetLayout()
        end
    end
end

-- Turn delta pages (+1 forward, -1 back) within the current article.
-- When hitting a boundary (first/last page), wrap to the previous/next
-- article in the list instead of stopping.
function ArticleReader:_turnPage(delta)
    local html = self.layout_group[self.html_idx]
    if not html then return end
    local new_page = html.page_number + delta
    if new_page < 1 then
        -- At first page going back: if from a linked article, return to parent;
        -- otherwise go to previous article in list.
        if self._from_link then
            self:_goBack()
            return
        end
        self:_navigateTo(self.article_index - 1)
        return
    end
    if new_page > html.page_count then
        -- At last page going forward: if from a linked article, return to parent;
        -- otherwise go to next article in list.
        if self._from_link then
            self:_goBack()
            return
        end
        self:_navigateTo(self.article_index + 1)
        return
    end
    html:setPageNumber(new_page)
    html:freeBb()
    html:_render()
    self:_updatePageLabel()
    UIManager:setDirty(self, function() return "partial", self.dimen end)
end

-- Move forward one page within the current article.  When on the last page,
-- continue with the next article in the list (if there is one).
function ArticleReader:_advancePage()
    local html = self.layout_group[self.html_idx]
    if not html then return end
    if html.page_number < html.page_count then
        self:_turnPage(1)
    else
        self:_navigateTo(self.article_index + 1)
    end
end

-- Move back one page within the current article.
function ArticleReader:_retreatPage()
    self:_turnPage(-1)
end

-- Close this reader and return to the feed view (or parent article if coming
-- from a linked article opener).  The _from_link flag is set by _openLink();
-- only when it is true do we navigate directly to the parent article.
function ArticleReader:_goBack()
    if self._from_link and self.parent_article then
      -- We came from a linked article opener; navigate directly to the parent.
      local parent_idx = nil
      if self.articles then
          for i, art in ipairs(self.articles) do
              if art == self.parent_article or art.link == self.parent_article.link then
                  parent_idx = i
                  break
              end
          end
      end
      if parent_idx then
          self:_navigateTo(parent_idx)
          -- Reset flag so subsequent back presses go to feed view, not loop.
          self._from_link = false
          return
      end
    end
    -- Normal close: return to feed view.  Clear parent tracking globals.
    _PARENT_ARTICLE_LINK = nil
    _PARENT_ARTICLE_PAGE = nil
    self:onClose()
end

-- Store everything needed to read `art` offline: full text (if the feed only
-- gave a summary), thumbnail and inline images.  Needs a network connection.
-- Returns false if full text was needed but could not be fetched.
function ArticleReader.download(art)
    local Parser   = require("modules/data/parser")
    local settings = Config.getArticleSettings()

    if Parser.needsFullText(art) and not Parser.ensureFullText(art) then
        return false
    end
    if settings.thumbnails_enabled and art.image_url and not art.image_path then
        local ok, fname = pcall(function()
            return Images.downloadImage(art.image_url)
        end)
        if ok and fname then art.image_path = IMAGE_DIR .. "/" .. fname end
    end
    -- Constrain images (strip width/height/style) so CSS controls layout, then
    -- localize remote images to local filenames before opening the reader so
    -- HtmlBoxWidget renders from disk instead of blocking on network loads.
    if settings.article_images_enabled and art.content then
        local ok = pcall(function()
            art.content = Images.localizeImages(Images.constrainImages(art.content))
            art.images_done = true
        end)
        if not ok then art.images_done = false end
    end
    collectgarbage("collect")
    return true
end

-- Show a reader for args.article, first fetching its full text if needed.
-- `before_show` (optional) runs just before the new reader appears.
function ArticleReader.open(args, before_show)
    local InfoMessage = require("ui/widget/infomessage")
    local ConfirmBox  = require("ui/widget/confirmbox")
    local NetworkMgr  = require("ui/network/manager")
    local Parser      = require("modules/data/parser")
    local art         = args.article
    local settings    = Config.getArticleSettings()

    local needs_ft = Parser.needsFullText(art)
    local online   = NetworkMgr:isConnected()

    local msg = InfoMessage:new{
        text = (needs_ft and online and _("Fetching full text: ") or _("Opening "))
            .. (art.title or ""),
    }
    UIManager:show(msg)
    UIManager:forceRePaint()

    UIManager:nextTick(function()
        local dns = settings.custom_dns and require("modules/lib/dns")
        if dns then dns.install() end

        local failed = false
        local ok, reader = pcall(function()
            if online then
                failed = not ArticleReader.download(art)
            end
            return ArticleReader:new(args)
        end)

        if dns then dns.uninstall() end
        UIManager:close(msg)
        if not ok then error(reader) end

        if before_show then before_show() end
        UIManager:show(reader)

        if needs_ft and (not online or failed) then
            local msg_txt = online and _("Full text unavailable, showing summary")
                or _("Offline, showing summary")
            if not online then
                UIManager:show(ConfirmBox:new{
                    text = msg_txt .. "\n\n" .. _("Turn on Wi-Fi and try again?"),
                    ok_text = _("Connect"),
                    ok_callback = function()
                        UIManager:show(InfoMessage:new{ text = _("Connecting to Wi-Fi…") })
                        NetworkMgr:enableWifi(function()
                            UIManager:close(reader)
                            ArticleReader.open(args, before_show)
                        end, true)
                    end,
                    cancel_text = _("Dismiss"),
                })
            else
                UIManager:show(Notification:new{
                    text = msg_txt,
                })
            end
        end
    end)
end

function ArticleReader:_openReaderSettings()
    local ReaderSettingsUI = require("modules/ui/reader_settings")
    UIManager:show(ReaderSettingsUI:new{
        on_change = function(prefs)
            self:_applyPrefs(prefs)
        end,
    })
end

function ArticleReader:onTapTitle()
    local ArticleMenu = require("modules/ui/article_menu")
    ArticleMenu.show(self.article, self.articles, function()
        self:onClose()
    end, function(prefs)
        self:_applyPrefs(prefs)
    end, function()
        -- Exit Plugin from article view: remember the reading position, then
        -- close the reader and fully exit by closing the feed view too.
        self._exitingPlugin = true
        self:onClose()
        if self.on_exit then self.on_exit() end
    end, false, function()
        -- Go to Feed View: close the reader to reveal the feed view underneath.
        self:onClose()
    end)
    return true
end

-- Long-press release on the HTML page: the user has selected a word (or
-- range).  HtmlBoxWidget tracks the selection in highlight_text; we read it
-- and open the copy/dictionary/wikipedia menu.  Returning true stops the
-- event from propagating further.
function ArticleReader:onHoldReleaseText(_, _, ges_ev)
    local html = self.layout_group[self.html_idx]
    if html and html.highlight_text and html.highlight_text ~= "" then
        self:_showTextMenu(html.highlight_text)
    end
    return true
end

-- Tap on the status bar: jump to a location in the article when the tap lands
-- on the progress bar (KOReader-style footer tap).
function ArticleReader:onTapStatus(_, ges_ev)
    local pb = self.progress_bar
    if not pb or not pb.dimen or not pb.dimen:contains(ges_ev.pos) then
        return true
    end
    local html = self.layout_group[self.html_idx]
    if not html or not html.page_count or html.page_count < 1 then
        return true
    end
    local pct = (ges_ev.pos.x - pb.dimen.x) / pb.dimen.w
    pct = math.max(0, math.min(1, pct))
    local page = math.floor(pct * html.page_count) + 1
    page = math.max(1, math.min(html.page_count, page))
    if page ~= html.page_number then
        html:setPageNumber(page)
        html:freeBb()
        html:_render()
        self:_updatePageLabel()
        UIManager:setDirty(self, function() return "partial", self.dimen end)
    end
    return true
end

function ArticleReader:_applyPrefs(prefs)
    self.prefs = prefs
    self.html_css = makeCSS(prefs)
    self.layout_group[self.html_idx] = HtmlBoxWidget:new{
        dimen                   = Geom:new{ w = self.scroll_w, h = self.scroll_h },
        dialog                  = self,
        highlight_text_selection = true,
        html_link_tapped_callback = function(link)
            self:_onLinkTapped(link)
        end,
    }
    self:_applyContent()
    self.layout_group:resetLayout()
    UIManager:setDirty(self, function() return "full", self.dimen end)
end

function ArticleReader:_onLinkTapped(link)
    if not link or not link.uri then return end

    local img_file = link.uri:match("^quickrss%-img:(.+)$")
    if img_file then
        local path = IMAGE_DIR .. "/" .. img_file
        UIManager:show(ImageViewer:new{
            file           = path,
            fullscreen     = true,
            with_title_bar = false,
        })
        return
    end

    if link.uri:match("^https?://") then
        self:_openLink(link.uri)
    end
end

-- Open an external link right in Newsstand via the full-text extractor.
-- The new article remembers where we came from so tapping its back icon
-- returns here, on the page we were reading.
function ArticleReader:_openLink(url)
    local html = self.layout_group[self.html_idx]
    local page = html and html.page_number or 1

    -- Build a minimal article record for the link target.
    -- Inherit source/author/date from the parent article so the info line
    -- shows News Provider on line 1, Author(s) on line 2, then date and time
    -- read on the second line, just like a regular article.
    local link_article = {
        title     = _("Linked Article"),
        link      = url,
        content   = "",
        full_text = "",
        source    = self.article.source,
        date      = self.article.date,
        author    = self.article.author,
    }
    -- Add to the articles list so saving persists (Cache.saveArticles saves
    -- the whole list). Without this, the saved flag and downloaded content
    -- would be lost when the reader closes.
    table.insert(self.articles, link_article)

    ArticleReader.open({
        article       = link_article,
        articles      = self.articles,
        -- link_article was just appended above, so its index is #self.articles
        article_index = #self.articles,
        on_close      = self.on_close,
        on_exit       = self.on_exit,  -- fully exit the plugin when "Exit Plugin" is chosen
        parent_article = self.article,
        parent_page   = page,
        _from_link    = true,
    }, function()
        self._navigating = true  -- suppress on_close callback
        UIManager:close(self)
    end)
end

function ArticleReader:_showTextMenu(text)
    if not text or text == "" then return end
    local dialog
    -- Truncate display title to keep the dialog tidy
    local display = text
    if #display > 80 then
        display = display:sub(1, 77) .. "…"
    end
    dialog = ButtonDialog:new{
        title = display,
        title_face = Font:getFace("cfont", 14),
        buttons = {
            {
                { text = Icons.COPY .. "  " .. _("Copy"), callback = function()
                    UIManager:close(dialog)
                    Device.input.setClipboardText(text)
                    UIManager:show(Notification:new{
                        text = _("Copied to clipboard"),
                    })
                end },
                { text = Icons.DICT .. "  " .. _("Dictionary"), callback = function()
                    UIManager:close(dialog)
                    self:_lookupText(text)
                end },
            },
            {
                { text = Icons.WIKIPEDIA .. "  " .. _("Wikipedia"), callback = function()
                    UIManager:close(dialog)
                    self:_lookupWikipedia(text)
                end },
                { text = Icons.SEARCH .. "  " .. _("Search in Web Browser"), callback = function()
                    UIManager:close(dialog)
                    -- Copy the selected text to the clipboard so it can be pasted
                    -- into the webbrowser plugin's search dialog.
                    Device.input.setClipboardText(text)
                    -- Open the webbrowser plugin's search dialog first so it is
                    -- ready for pasting, then show a centered notification telling
                    -- the user the text is copied.  The notification disappears on
                    -- tap (or after a short timeout) so the webbrowser dialog is
                    -- fully accessible for pasting and searching.
                    local ok, err = pcall(function()
                        UIManager:broadcastEvent(Event:new("ShowWebBrowser"))
                    end)
                    if not ok then
                        UIManager:show(Notification:new{
                            text = _("Web browser plugin not available"),
                        })
                    else
                        UIManager:show(Notification:new{
                            text = _("Selected text copied. Paste to search in Web Browser."),
                            timeout = 3,
                        })
                    end
                end },
            },
        },
    }
    UIManager:show(dialog)
end

-- Dispatch dictionary lookup to the active FileManager or ReaderUI instance.
function ArticleReader:_lookupText(text)
    local FileManager = require("apps/filemanager/filemanager")
    local ReaderUI = require("apps/reader/readerui")
    local ui = ReaderUI.instance or FileManager.instance
    if ui then
        ui:handleEvent(Event:new("LookupWord", text))
    else
        UIManager:show(Notification:new{
            text = _("No dictionary available"),
        })
    end
end

-- Look up a word on Wikipedia via KOReader's ReaderUI/FileManager instance.
-- The word passed in is already clean text from HtmlBoxWidget selection, so
-- we mark it as sane (is_sane = true) and request a search (not a full page).
-- Wikipedia lookups require an internet connection; check first so the user
-- gets a clear message instead of a silent stall when offline.
function ArticleReader:_lookupWikipedia(text)
    if not text or text == "" then return end

    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        UIManager:show(Notification:new{
            text = _("Wikipedia lookup requires an internet connection"),
        })
        return
    end

    local FileManager = require("apps/filemanager/filemanager")
    local ReaderUI = require("apps/reader/readerui")
    local ui = ReaderUI.instance or FileManager.instance
    if ui then
        ui:handleEvent(Event:new("LookupWikipedia", text, true, false))
    else
        UIManager:show(Notification:new{
            text = _("No Wikipedia lookup available"),
        })
    end
end

function ArticleReader:onClose()
    self.native_status_bar:stop()
    UIManager:close(self)
    -- Full e-ink flash so the feed list underneath redraws without ghosting.
    UIManager:setDirty(nil, "full")
    if not self._navigating then
        -- "Remember my place": only remember the position when the user exits
        -- the plugin while in an article (_exitingPlugin is set by the Exit
        -- Plugin action).  When the reader is closed to return to the feed
        -- view, clear any remembered position so exiting from the feed view
        -- does not recall an article on the next open.
        if self._exitingPlugin then
            local html = self.layout_group[self.html_idx]
            local page = html and html.page_number or 1
            if self.article and self.article.link and self.article.link ~= "" then
                Config.saveLastRead(self.article.link, self.article.title or "", page)
            end
        else
            Config.clearLastRead()
        end
        self._exitingPlugin = false
    end
    if self.on_close then
        self.on_close()
    end
end

-- Trigger a full e-ink flash on first display to clear ghosting.
function ArticleReader:onShow()
    UIManager:setDirty(self, function()
        return "full", self.dimen
    end)
end

function ArticleReader:onSwipe(_, ges_ev)
    local pos = ges_ev.pos
    local edge_w = Screen:scaleBySize(40)
    logger.dbg("Newsstand: onSwipe dir=%s pos=%s edge_w=%d screen_w=%d fl=%s nl=%s",
        ges_ev.direction,
        pos and string.format("(%d,%d)", pos.x, pos.y) or "nil",
        edge_w, self.screen_w,
        tostring(Device:hasFrontlight()), tostring(Device:hasNaturalLight()))

    -- Edge swipes are handled by onSwipeLeftEdge / onSwipeRightEdge.
    -- Skip vertical edge swipes here so they fall through to those handlers.
    -- Horizontal edge swipes still fall through to page-turn logic below.
    if pos then
        if pos.x < edge_w and Device:hasFrontlight()
           and (ges_ev.direction == "north" or ges_ev.direction == "south") then
            logger.dbg("Newsstand: onSwipe skipping left-edge vertical swipe (handled by onSwipeLeftEdge)")
            return false
        end
        if pos.x > self.screen_w - edge_w and Device:hasNaturalLight()
           and (ges_ev.direction == "north" or ges_ev.direction == "south") then
            logger.dbg("Newsstand: onSwipe skipping right-edge vertical swipe (handled by onSwipeRightEdge)")
            return false
        end
    end

    if ges_ev.direction == "west" then
        self:_turnPage(1)       -- swipe left → next page (→ next article on last page)
        return true
    elseif ges_ev.direction == "east" then
        self:_turnPage(-1)      -- swipe right → previous page (→ prev article on first page)
        return true
    elseif ges_ev.direction == "north" then
        -- swipe up → next article (or back to parent if from linked article)
        if self._from_link then self:_goBack() else self:_navigateTo(self.article_index + 1) end
        return true
    elseif ges_ev.direction == "south" then
        -- swipe down → previous article (or back to parent if from linked article)
        if self._from_link then self:_goBack() else self:_navigateTo(self.article_index - 1) end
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
-- Dispatched from ges_events.SwipeLeftEdge (ges="swipe", left-edge range).
function ArticleReader:onSwipeLeftEdge(_, ges_ev)
    if not Device:hasFrontlight() then return false end
    logger.dbg("Newsstand: onSwipeLeftEdge dir=%s", ges_ev.direction)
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
-- Dispatched from ges_events.SwipeRightEdge (ges="swipe", right-edge range).
function ArticleReader:onSwipeRightEdge(_, ges_ev)
    if not Device:hasNaturalLight() then return false end
    logger.dbg("Newsstand: onSwipeRightEdge dir=%s", ges_ev.direction)
    if ges_ev.direction == "north" then
        self:_adjustWarmth(10)
        return true
    elseif ges_ev.direction == "south" then
        self:_adjustWarmth(-10)
        return true
    end
    return false
end

-- Two-finger swipe right: close the reader and return to the feed view.
function ArticleReader:onTwoFingerSwipe(_, ges_ev)
    if ges_ev.direction ~= "east" then return false end
    self:onClose()
    return true
end

-- Adjust frontlight brightness by delta (positive = brighter).
-- Shows an OSD notification with the new level.
function ArticleReader:_adjustBrightness(delta)
    if not Device:hasFrontlight() then return end
    local powerd = Device:getPowerDevice()
    local cur = powerd:frontlightIntensity()
    local new_val = math.max(powerd.fl_min, math.min(powerd.fl_max, cur + delta))
    logger.dbg("Newsstand: _adjustBrightness delta=%d cur=%d new=%d fl_min=%d fl_max=%d",
        delta, cur, new_val, powerd.fl_min, powerd.fl_max)
    powerd:setIntensity(new_val)
    powerd:updateResumeFrontlightState()
    UIManager:show(Notification:new{
        text = string.format(_("Brightness: %d%%"), math.floor(new_val / powerd.fl_max * 100)),
    })
end

-- Adjust frontlight warmth by delta (positive = warmer).
-- Shows an OSD notification with the new level.
function ArticleReader:_adjustWarmth(delta)
    if not Device:hasNaturalLight() then return end
    local powerd = Device:getPowerDevice()
    local cur = powerd:frontlightWarmth()
    local new_val = math.max(0, math.min(100, cur + delta))
    logger.dbg("Newsstand: _adjustWarmth delta=%d cur=%d new=%d", delta, cur, new_val)
    powerd:setWarmth(new_val)
    UIManager:show(Notification:new{
        text = string.format(_("Warmth: %d%%"), new_val),
    })
end

-- Tap the left third of the screen to go back one page.
function ArticleReader:onTapLeft()
    self:_turnPage(-1)
    return true
end

-- Tap the right third of the screen to go forward one page
-- (→ next article when on the last page).
function ArticleReader:onTapRight()
    self:_turnPage(1)
    return true
end

-- Close the current reader and open the article at new_idx in the list.
-- When navigating past the last page of this article, continue on to the
-- next article; the reader we came from is remembered so tapping back in the
-- new reader returns here (and to the page we left off on).
function ArticleReader:_navigateTo(new_idx)
    if not self.articles
    or new_idx < 1 or new_idx > #self.articles then
        return
    end
    local target = self.articles[new_idx]
    target.read = true  -- mark on shared object; saved when user exits reader
    if self._opening then return end  -- ignore repeat swipes while fetching
    self._opening = true
    ArticleReader.open({
        article       = target,
        articles      = self.articles,
        article_index = new_idx,
        on_close      = self.on_close,  -- pass through
        parent_article = self.article,
        parent_page   = self.layout_group[self.html_idx].page_number,
    }, function()
        self._navigating = true  -- suppress on_close callback
        UIManager:close(self)
    end)
end

return ArticleReader
