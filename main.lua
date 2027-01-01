-- Version: 261231-223348  (see _meta.lua for single source of truth)
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Icons = require("modules/ui/icons")
local _ = require("gettext")

local Newsstand = WidgetContainer:extend{
    name = "newsstand",
    is_doc_only = false,
}

function Newsstand:init()
    self.ui.menu:registerToMainMenu(self)
end

function Newsstand:addToMainMenu(menu_items)
    menu_items.newsstand = {
        text = _("Newsstand"),
        sorting_hint = "search",
        callback = function()
            local NewsstandUI = require("modules/ui/feed_view")
            UIManager:show(NewsstandUI:new{})
        end,
    }
end

return Newsstand
