-- Newsstand: Shared article context menu
-- Shows article info (title, source, date, link) and action buttons.
-- Used by both feed_view (long-press on card) and article_reader (tap title).
--
-- Usage:
--   ArticleMenu.show(article, articles, on_change)
--     article   – the article table
--     articles  – full articles list (for saving/deleting)
--     on_change – callback after any modification (toggle read, delete)

local ButtonDialog   = require("ui/widget/buttondialog")
local Cache          = require("modules/data/cache")
local Font           = require("ui/font")
local Icons          = require("modules/ui/icons")
local InfoMessage    = require("ui/widget/infomessage")
local logger         = require("logger")
local Notification   = require("ui/widget/notification")
local QRMessage      = require("ui/widget/qrmessage")
local TextBoxWidget  = require("ui/widget/textboxwidget")
local UIManager      = require("ui/uimanager")
local VerticalGroup  = require("ui/widget/verticalgroup")
local VerticalSpan   = require("ui/widget/verticalspan")
local _              = require("gettext")

local Screen = require("device").screen

local ArticleMenu = {}

local Dates = require("modules/data/dates")
local formatDate = function(raw) return Dates.formatDate(raw) end

-- Download a newly saved article for offline reading.
local function downloadSaved(article, articles, on_change)
    local NetworkMgr = require("ui/network/manager")
    local function notify(text)
        UIManager:show(Notification:new{ text = text })
    end
    if not NetworkMgr:isConnected() then
        notify(_("Saved. Offline: open it when online to download"))
        return
    end

    local InfoMessage = require("ui/widget/infomessage")
    local msg = InfoMessage:new{ text = _("Downloading for offline reading…") }
    UIManager:show(msg)
    UIManager:forceRePaint()

    UIManager:nextTick(function()
        local ArticleReader = require("modules/ui/article_reader")
        local dns = require("modules/data/config").getArticleSettings().custom_dns
            and require("modules/lib/dns")
        if dns then dns.install() end
        local ok, done = pcall(ArticleReader.download, article)
        if dns then dns.uninstall() end
        UIManager:close(msg)

        Cache.saveArticles(articles)
        if on_change then on_change() end

        notify(ok and done and _("Saved for offline reading")
            or _("Saved, but the download failed"))
    end)
end

function ArticleMenu.show(article, articles, on_change, on_settings_change, on_exit, from_feed_view, on_go_to_feed)
    local meta_parts = {}
    if article.source and article.source ~= "" then
        table.insert(meta_parts, article.source)
    end
    if article.author and article.author ~= "" then
        table.insert(meta_parts, article.author)
    end
    if article.date and article.date ~= "" then
        local d = formatDate(article.date)
        if d then
            table.insert(meta_parts, d)
        end
    end
    local dialog
    local buttons = {
        {{ text = Icons.FETCH .. "  " .. _("Re-fetch Article"), callback = function()
            UIManager:close(dialog)
            local NetworkMgr = require("ui/network/manager")
            if not NetworkMgr:isConnected() then
                UIManager:show(Notification:new{
                    text = _("Offline: cannot re-fetch"),
                })
                return
            end
            local InfoMessage = require("ui/widget/infomessage")
            local msg = InfoMessage:new{ text = _("Re-fetching article…") }
            UIManager:show(msg)
            UIManager:forceRePaint()
            UIManager:nextTick(function()
                local Parser = require("modules/data/parser")
                local ok = pcall(Parser.forceFullText, article)
                UIManager:close(msg)
                Cache.saveArticles(articles)
                if on_change then on_change() end
                UIManager:show(Notification:new{
                    text = ok and _("Article re-fetched") or _("Re-fetch failed"),
                })
            end)
        end }},
        {{ text = Icons.SAVE .. "  " .. (article.saved and _("Unsave Article") or _("Save Article")), callback = function()
            UIManager:close(dialog)
            article.saved = not article.saved
            Cache.saveArticles(articles)
            if on_change then on_change() end
            if article.saved then
                downloadSaved(article, articles, on_change)
            end
        end }},
        {{ text = Icons.BOOK .. "  " .. _("Open in Reader"), callback = function()
            UIManager:close(dialog)
            if not article.saved then
                UIManager:show(Notification:new{
                    text = _("Save the article first to open it in the reader"),
                })
                return
            end
            local Epub = require("modules/data/epub")
            Epub.openInReader(article)
        end }},
        {{ text = Icons.INFO .. "  " .. _("Show QR Code"), callback = function()
            UIManager:close(dialog)
            if article.link and article.link ~= "" then
                UIManager:show(QRMessage:new{
                    text   = article.link,
                    width  = Screen:getWidth(),
                    height = Screen:getHeight(),
                })
            end
        end }},
        {{ text = Icons.SETTINGS .. "  " .. _("Reader Settings"), callback = function()
            UIManager:close(dialog)
            local ReaderSettingsUI = require("modules/ui/reader_settings")
            UIManager:show(ReaderSettingsUI:new{
                on_change = on_settings_change,
            })
        end }},
        {{ text = Icons.EXIT .. "  " .. _("Exit Plugin"), callback = function()
            UIManager:close(dialog)
            if on_exit then on_exit() end
        end }},
    }
    -- "Go to Feed View" only makes sense from the article view,
    -- not when we're already in the feed view.
    if not from_feed_view then
        table.insert(buttons, {{
            text = Icons.FEEDS .. "  " .. _("Go to Feed View"),
            callback = function()
                UIManager:close(dialog)
                if on_go_to_feed then on_go_to_feed() end
            end
        }})
    end
    table.insert(buttons, {{
        text = Icons.BOOK .. "  " .. (article.read and _("Mark as Unread") or _("Mark as Read")),
        callback = function()
            UIManager:close(dialog)
            article.read = not article.read
            -- When marking as unread, drop the cached EPUB so it can be
            -- refetched later.  The article stays in the list.
            if not article.read then
                local Epub = require("modules/data/epub")
                Epub.remove(article)
            end
            Cache.saveArticles(articles)
            if on_change then on_change() end
        end
    }})

    dialog = ButtonDialog:new{
        title      = article.title,
        use_info_style = false,
        buttons    = buttons,
    }
    local extra = VerticalGroup:new{ align = "left" }
    if #meta_parts > 0 then
        table.insert(extra, TextBoxWidget:new{
            text      = table.concat(meta_parts, " · "),
            face      = Font:getFace("cfont", 14),
            width     = dialog.title_group_width,
            alignment = "left",
        })
    end
    if article.link and article.link ~= "" then
        if #meta_parts > 0 then
            table.insert(extra, VerticalSpan:new{ width = Screen:scaleBySize(8) })
        end
        table.insert(extra, TextBoxWidget:new{
            text      = article.link,
            face      = Font:getFace("cfont", 12),
            width     = dialog.title_group_width,
            alignment = "left",
        })
    end
    if #extra > 0 then
        dialog:addWidget(extra)
    end
    UIManager:show(dialog)
end

return ArticleMenu
