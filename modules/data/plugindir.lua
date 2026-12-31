-- Newsstand: resolve the folder this plugin lives in.
--
-- Settings, cache, images and the OPML feed list are stored in KOReader's
-- device-local data directory (DataStorage:getDataDir() .. "/newsstand-settings")
-- instead of inside the plugin folder, so each device keeps its own personal
-- feeds/settings/cache and nothing is uploaded to GitHub with plugin updates.
--
-- This file lives at  <plugin>/modules/data/plugindir.lua,
-- so we walk up three levels to reach the plugin root.
--
-- Public API:
--   Plugindir.PLUGIN_DIR   → absolute path to the newsstand.koplugin folder
--   Plugindir.BASE_DIR     → <data_dir>/newsstand-settings (device-local)

local debug = debug
local DataStorage = require("datastorage")

local function plugin_dir()
    local src = debug.getinfo(1, "S").source
    -- debug.getinfo prefixes the path with "@" on some builds; strip it.
    src = src:gsub("^@", "")
    if src == "" or src == "[C]" or src:match("^%[") then
        return ""
    end
    local dir = src
    for _ = 1, 3 do
        local up = dir:match("^(.*)[/\\][^/\\]*$")
        if not up or up == "" then
            break
        end
        dir = up
    end
    return dir
end

local PLUGIN_DIR = plugin_dir()

return {
    PLUGIN_DIR = PLUGIN_DIR,
    BASE_DIR   = DataStorage:getDataDir() .. "/newsstand-settings",
}
