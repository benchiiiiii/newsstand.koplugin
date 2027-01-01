-- Newsstand: shared date parsing + formatting.
--
-- Consolidates the date logic that used to live in four places
-- (feed_view.lua, article_item.lua, article_reader.lua, article_menu.lua).
--
-- Public API:
--   Dates.parseDate(raw)    → Unix timestamp or nil   (RSS pubDate / Atom ISO-8601 / date-only)
--   Dates.formatDate(raw[, long_iso])  → "DD Mon YYYY" when parseable, else raw unchanged

local MONTHS = {
    Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
    Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12,
}
local MONTHS_SHORT_REV = {
    [1] = "Jan", [2] = "Feb", [3] = "Mar", [4] = "Apr", [5] = "May", [6] = "Jun",
    [7] = "Jul", [8] = "Aug", [9] = "Sep", [10] = "Oct", [11] = "Nov", [12] = "Dec",
}

local Dates = {}

-- Parse an RSS pubDate ("Mon, 01 Mar 2026 12:00:00 +0000") or an Atom
-- ISO-8601 date ("2026-03-01T12:00:00Z" / "2026-03-01T12:00:00+00:00")
-- into a Unix timestamp (interpreted in the local time zone).
-- Returns nil for empty / unparseable input.
function Dates.parseDate(raw)
    if not raw or raw == "" then return nil end
    -- Atom ISO-8601 with time: "2026-03-01T12:00:00Z" / "...+00:00"
    local y, m, d, H, M, S = raw:match("(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
    if y then
        return os.time{ year = tonumber(y), month = tonumber(m), day = tonumber(d),
                        hour = tonumber(H), min = tonumber(M), sec = tonumber(S) }
    end
    -- RSS pubDate: "Mon, 01 Mar 2026 12:00:00 +0000"
    d, m, y, H, M, S = raw:match("(%d+)%s+(%a+)%s+(%d%d%d%d)%s+(%d%d):(%d%d):(%d%d)")
    if d and MONTHS[m] then
        return os.time{ year = tonumber(y), month = MONTHS[m], day = tonumber(d),
                        hour = tonumber(H), min = tonumber(M), sec = tonumber(S) }
    end
    -- Date-only fallback: "2026-03-01"
    y, m, d = raw:match("(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if y then
        return os.time{ year = tonumber(y), month = tonumber(m), day = tonumber(d),
                        hour = 0, min = 0, sec = 0 }
    end
    return nil
end

-- Format a date string as "DD Mon YYYY" (e.g. "03 Oct 2016") whenever
-- possible.  Pass long_iso = false to keep ISO date-only strings
-- ("2026-03-01") unchanged instead of expanding them.  Falls back to
-- returning `raw` as-is when nothing matches.
function Dates.formatDate(raw, long_iso)
    if not raw or raw == "" then return nil end
    -- RSS pubDate: "Mon, 03 Oct 2016 00:00:00 +0000" -> "03 Oct 2016"
    local d, m, y = raw:match("(%d+)%s+(%a+)%s+(%d%d%d%d)")
    if d and m then
        return string.format("%02d %s %s", tonumber(d), m, y)
    end
    -- Atom ISO-8601: "2016-10-03T00:00:00Z" -> "03 Oct 2016"
    y, m, d = raw:match("(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if y and m and d then
        if not long_iso then return raw end
        local mon = MONTHS_SHORT_REV[tonumber(m)]
        if mon then
            return string.format("%02d %s %s", tonumber(d), mon, y)
        end
    end
    return raw
end

return Dates
