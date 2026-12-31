-- Newsstand: Native-style status bar (time + battery) at the top of the screen.
-- Mirrors KOReader's native alt status bar.
--
-- Usage:
--   local NativeStatusBar = require("modules/ui/native_status_bar")
--   local bar = NativeStatusBar:new{
--       width         = screen_w,
--       left_icon     = "appbar.menu",      -- optional icon on the left (hamburger / settings / back)
--       left_callback = function() ... end,
--       title         = "Newsstand",         -- optional title text (center area, truncated to fit)
--       title_face    = Font:getFace(...),  -- font for title
--       right_icon    = "close",            -- optional icon on the right (close / back arrow)
--       right_callback = function() ... end,
--   }
--   bar:start(parent_widget)          -- begin periodic time updates (once per minute)
--   bar:stop()                        -- stop updates when the view closes

local Device   = require("device")
local Font     = require("ui/font")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local IconButton = require("ui/widget/iconbutton")

local Screen = Device.screen

local NativeStatusBar = {}

function NativeStatusBar:new(args)
    args = args or {}
    local width = args.width or Screen:getWidth()

    local powerd = Device:getPowerDevice()
    local has_battery = Device:hasBattery()

    -- Battery icon (same glyphs KOReader's footer uses)
    local batt_icon = ""
    if has_battery and powerd then
        local capacity = powerd:getCapacity() or 0
        local is_charging = powerd:isCharging() or false
        local is_charged = powerd.isCharged and powerd:isCharged() or false
        batt_icon = powerd:getBatterySymbol(is_charged, is_charging, capacity)
    end

    -- Time string
    local time_str = os.date("%H:%M")

    -- Smaller font for time, battery, and title
    local small_face = Font:getFace("xx_smallinfofont")

    local time_widget = TextWidget:new{
        text = time_str,
        face = small_face,
    }

    -- Battery icon widget
    local batt_widget = TextWidget:new{
        text = batt_icon,
        face = small_face,
    }

    -- Button size (smaller than default DGENERIC_ICON_SIZE). Callers can pass
    -- args.button_size to override (e.g. feed view wants slightly smaller icons).
    local button_size = args.button_size or Screen:scaleBySize(32)
    local button_pad = args.button_pad or Screen:scaleBySize(2)

    -- Left button (hamburger / settings / back)
    local left_button
    if args.left_icon then
        left_button = IconButton:new{
            icon = args.left_icon,
            callback = args.left_callback,
            allow_flash = true,
            padding = button_pad,
            width = button_size,
            height = button_size,
        }
    end

    -- Right button (close / back arrow)
    local right_button
    if args.right_icon then
        right_button = IconButton:new{
            icon = args.right_icon,
            callback = args.right_callback,
            allow_flash = true,
            padding = button_pad,
            width = button_size,
            height = button_size,
        }
    end

    -- Measure fixed-size elements
    local time_w = time_widget:getSize().w
    local batt_w = batt_widget:getSize().w
    local gap = Screen:scaleBySize(4)
    local right_pad = Screen:scaleBySize(8)
    local left_w = left_button and left_button:getSize().w or 0
    local right_w = right_button and right_button:getSize().w or 0

    -- Reserve fixed space on the right for time + battery + close button + padding.
    local right_fixed_w = time_w + batt_w + gap + right_pad + right_w

    -- Space between left button and right-side group for the title to live in.
    local center_available = math.max(0, width - left_w - right_fixed_w)

    -- Title widget (center area, truncated to fit). Created first so we can
    -- measure its actual rendered width (after truncation) for the fillers below.
    local title_widget
    if args.title then
        title_widget = TextWidget:new{
            text = args.title,
            face = args.title_face or small_face,
            max_width = center_available,
        }
    end

    -- Two equal fillers centre the title between the left button and the
    -- right-side group (time + battery + right button).
    local title_actual_w = title_widget and title_widget:getSize().w or 0
    local remaining = math.max(0, center_available - title_actual_w)
    local filler_w = math.floor(remaining / 2)
    local filler_left = HorizontalSpan:new{ width = filler_w }
    local filler_right = HorizontalSpan:new{ width = filler_w }

    -- Lay out: left_button | filler_left | title | filler_right | time | gap | battery | right_button | pad
    local children = {}
    if left_button then
        table.insert(children, left_button)
    end
    table.insert(children, filler_left)
    if title_widget then
        table.insert(children, title_widget)
    end
    table.insert(children, filler_right)
    table.insert(children, time_widget)
    table.insert(children, HorizontalSpan:new{ width = gap })
    table.insert(children, batt_widget)
    if right_button then
        table.insert(children, right_button)
    end
    table.insert(children, HorizontalSpan:new{ width = right_pad })

    local group = HorizontalGroup:new{
        align = "center",
        unpack(children),
    }

    -- Store widget references and device state for use by _update/start/stop
    group._time_widget = time_widget
    group._batt_widget = batt_widget
    group._has_battery = has_battery
    group._powerd = powerd
    group._width = width
    group._gap = gap
    group._right_pad = right_pad
    group._filler_left = filler_left
    group._filler_right = filler_right
    group._left_button = left_button
    group._right_button = right_button
    group._title_widget = title_widget
    group._right_fixed_w = right_fixed_w
    group._left_w = left_w

    -- Attach NativeStatusBar methods without replacing the HorizontalGroup
    -- metatable (that would lose HorizontalGroup's getSize, resetLayout, etc.).
    group.getHeight = NativeStatusBar.getHeight
    group.start     = NativeStatusBar.start
    group._tick     = NativeStatusBar._tick
    group._update   = NativeStatusBar._update
    group._relayout = NativeStatusBar._relayout
    group.stop      = NativeStatusBar.stop

    return group
end

-- Height of the bar (for layout calculations in the parent view).
function NativeStatusBar:getHeight()
    local size = self:getSize()
    return size and size.h or 0
end

-- Start updating the time once per minute. `parent` is the top-level widget
-- (ArticleReader or NewsstandUI) to mark dirty on refresh.
function NativeStatusBar:start(parent)
    self._parent = parent
    if self._timer then return end
    self:_tick()
end

function NativeStatusBar:_tick()
    self:_update()
    local seconds_to_next_minute = 60 - tonumber(os.date("%S"))
    self._timer = UIManager:scheduleIn(seconds_to_next_minute, function()
        self:_tick()
    end)
end

function NativeStatusBar:_update()
    self._time_widget:setText(os.date("%H:%M"))
    if self._has_battery and self._powerd then
        local capacity = self._powerd:getCapacity() or 0
        local is_charging = self._powerd:isCharging() or false
        local is_charged = self._powerd.isCharged and self._powerd:isCharged() or false
        self._batt_widget:setText(self._powerd:getBatterySymbol(is_charged, is_charging, capacity))
    end
    -- Re-measure and relayout (text width can change, e.g. "9:5" → "10:0")
    self:_relayout()
    if self._parent then
        UIManager:setDirty(self._parent, "ui")
    else
        UIManager:setDirty(nil, "ui")
    end
end

function NativeStatusBar:_relayout()
    -- Recompute right-side fixed width (time may change width, e.g. "9:5" → "10:0")
    local time_w = self._time_widget:getSize().w
    local batt_w = self._batt_widget:getSize().w
    local gap = self._gap
    local right_pad = self._right_pad
    local left_w = self._left_button and self._left_button:getSize().w or 0
    local right_w = self._right_button and self._right_button:getSize().w or 0

    local right_fixed_w = time_w + batt_w + gap + right_pad + right_w
    local title_max_w = math.max(0, self._width - left_w - right_fixed_w)

    -- Re-apply max_width to title so it truncates if needed
    if self._title_widget then
        self._title_widget.max_width = title_max_w
    end

    -- Recompute both fillers to centre the title between left button and
    -- right-side group. Each filler takes half the remaining space.
    if self._filler_left and self._filler_right then
        local title_actual_w = self._title_widget and self._title_widget:getSize().w or 0
        local remaining = math.max(0, title_max_w - title_actual_w)
        local filler_w = math.floor(remaining / 2)
        self._filler_left.width = filler_w
        self._filler_right.width = filler_w
    end

    self:resetLayout()
end

function NativeStatusBar:stop()
    if self._timer then
        UIManager:unschedule(self._timer)
        self._timer = nil
    end
end

return NativeStatusBar
