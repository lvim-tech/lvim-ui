--- The scrollbar of a surface panel: a thumb in the blank ring column to the RIGHT of the panel's text (like the terminal lfz / lvc draw it), a
--- one-column float over the panel's own border cell. It shows only when there is more than the window shows, and it follows the panel: its content
--- re-painted (`M.paint`), its window moved (`place_panels`), scrolled (`WinScrolled`).
---
--- What is scrolled: by default the buffer (`line("w0")` over the line count). A panel that keeps its OWN window onto a longer list (the commander's
--- rows, a finder's matches — the buffer holds only what is visible) says so with `provider.scroll(pan) -> { off, total, rows? }`: the rows above
--- the first one shown, all the rows, and how many show (default: the window's height); `top` / `bottom` are the rows of the window that are
--- not the list (a winbar, a filter row, an info row): the thumb runs between them.
---
--- Switched on and off in `config.scrollbar` (`true` / `false`, or `{ list = bool, preview = bool }`) and per surface in `cfg.scrollbar` (same shapes).
---@module "lvim-ui.scrollbar"

local config = require("lvim-ui.config")
local hl = require("lvim-utils.highlight")

local api = vim.api
local M = {}

hl.bind(function(c)
    c = c or require("lvim-utils.colors")
    -- on the panel's shade (the ring has its bg): blend against it, never the editor's (a transparent theme's "NONE" cannot be blended)
    local base = c.bg_float or c.bg_dark
    return {
        LvimUiScrollThumb = { bg = hl.blend(c.blue, base, 0.5) },
        LvimUiScrollPreviewThumb = { bg = hl.blend(c.blue, base, 0.4) },
    }
end)

local ns = api.nvim_create_namespace("lvim_ui_scrollbar")
--- panel window → panel, for `WinScrolled`
local by_win = {}
local group

--- Is the scrollbar on for this panel? `surface` is the surface's `cfg.scrollbar`, else the global one; `role` is "list" or "preview".
---@param surface boolean|table|nil
---@param role "list"|"preview"
---@return boolean
function M.enabled(surface, role)
    local function pick(v)
        if type(v) == "table" then
            return v[role]
        end
        return v
    end
    local v = pick(surface)
    if v == nil then
        v = pick(config.scrollbar)
    end
    return v ~= false
end

---@param pan table
local function close_float(pan)
    local sb = pan.sb
    if sb and sb.win and api.nvim_win_is_valid(sb.win) then
        pcall(api.nvim_win_close, sb.win, true)
    end
    if sb then
        sb.win = nil
    end
end

--- The part of the panel that is scrolled: { off, total, rows }, or nil when it cannot be told.
---@param pan table
---@return { off: integer, total: integer, rows: integer, top: integer, bottom: integer }?
local function info(pan)
    local rows = api.nvim_win_get_height(pan.win)
    local p = pan.provider
    if p and p.scroll then
        local ok, r = pcall(p.scroll, pan)
        if ok and type(r) == "table" and r.total then
            local top, bottom = r.top or 0, r.bottom or 0
            return { off = r.off or 0, total = r.total, rows = r.rows or math.max(1, rows - top - bottom), top = top, bottom = bottom }
        end
        return nil
    end
    -- the buffer the window shows NOW: a panel that owns its window (the file preview) swaps the file's own buffer in
    local total = api.nvim_buf_line_count(api.nvim_win_get_buf(pan.win))
    local first = api.nvim_win_call(pan.win, function()
        return vim.fn.line("w0")
    end)
    -- a winbar is a row of the window that is not the text
    local bar = (vim.wo[pan.win].winbar or "") ~= "" and 1 or 0
    return { off = first - 1, total = total, rows = math.max(1, rows - bar), top = bar, bottom = 0 }
end

--- Put the thumb where the panel is now (create the float on first use, close it when everything shows).
---@param pan table
function M.update(pan)
    if not (pan and pan.sb_on and pan.win and api.nvim_win_is_valid(pan.win) and pan.buf and api.nvim_buf_is_valid(pan.buf)) then
        return close_float(pan or {})
    end
    local s = info(pan)
    local h = s and (api.nvim_win_get_height(pan.win) - s.top - s.bottom) or 0
    if not s or h < 1 or s.total <= s.rows then
        return close_float(pan)
    end
    pan.sb = pan.sb or {}
    local sb = pan.sb
    local pos = api.nvim_win_get_position(pan.win)
    local pc = api.nvim_win_get_config(pan.win)
    local ring = (pc.border and pc.border ~= "none") and 1 or 0
    if ring == 0 and not pan.sb_inside then
        -- no ring to the right of the text (a borderless panel): the cell there is not the panel's — no thumb
        -- (`sb_inside`: the panel asks for it in its last text column, the peek above a finder)
        return close_float(pan)
    end
    local cfg = {
        relative = "editor",
        -- `pos` is the window's border corner: the text starts one cell in (the ring), and the ring's right column is the one after the text
        row = pos[1] + ring + s.top,
        col = pos[2] + ring + api.nvim_win_get_width(pan.win) - ((ring == 0) and 1 or 0),
        width = 1,
        height = h,
        style = "minimal",
        focusable = false,
        zindex = (pc.zindex or 50) + 1,
        noautocmd = true,
    }
    if not (sb.buf and api.nvim_buf_is_valid(sb.buf)) then
        sb.buf = api.nvim_create_buf(false, true)
        vim.bo[sb.buf].bufhidden = "wipe"
    end
    -- the window: moved only when its place or size changed
    local place = table.concat({ cfg.row, cfg.col, cfg.height, cfg.zindex }, ":")
    if sb.win and api.nvim_win_is_valid(sb.win) then
        if sb.place ~= place then
            pcall(api.nvim_win_set_config, sb.win, cfg)
        end
    else
        sb.win = api.nvim_open_win(sb.buf, false, cfg)
        vim.wo[sb.win].winblend = 0
        vim.w[sb.win].lvim_frame = true -- managed UI: a "close all floats" helper leaves it alone
        sb.painted = nil
        sb.ring = nil
    end
    sb.place = place
    -- the ring's own colour behind the thumb: the panel's border group is the ring's
    local ring_group = (vim.wo[pan.win].winhighlight or ""):match("FloatBorder:([%w_]+)") or "LvimUiPeekBorder"
    if sb.ring ~= ring_group then
        vim.wo[sb.win].winhighlight = "Normal:" .. ring_group
        sb.ring = ring_group
    end
    local bar = math.max(1, math.min(h, math.floor(h * h / s.total)))
    local max_off = s.total - s.rows
    local at = math.min(h - bar, math.floor(math.min(s.off, max_off) * (h - bar) / max_off))
    local group_name = pan.id == "preview" and "LvimUiScrollPreviewThumb" or "LvimUiScrollThumb"
    -- the thumb: painted again only when its length, its place or its colour changed (a scroll that moves it by less than a cell paints nothing)
    local painted = table.concat({ h, at, bar, group_name }, ":")
    if sb.painted == painted then
        return
    end
    sb.painted = painted
    local lines = {}
    for i = 1, h do
        lines[i] = " "
    end
    api.nvim_buf_set_lines(sb.buf, 0, -1, false, lines)
    api.nvim_buf_clear_namespace(sb.buf, ns, 0, -1)
    for r = at, at + bar - 1 do
        api.nvim_buf_set_extmark(sb.buf, ns, r, 0, { end_row = r, end_col = 1, hl_group = group_name, priority = 100 })
    end
end

--- Begin following a panel's window (when it is opened).
---@param pan table
---@param on boolean
function M.attach(pan, on)
    pan.sb_on = on
    if not group then
        group = api.nvim_create_augroup("LvimUiScrollbar", { clear = true })
        -- a closed window is forgotten (`by_win` would keep its panel for ever)
        api.nvim_create_autocmd("WinClosed", {
            group = group,
            callback = function(ev)
                by_win[tonumber(ev.match)] = nil
            end,
        })
        api.nvim_create_autocmd("WinScrolled", {
            group = group,
            callback = function()
                for key in pairs(vim.v.event or {}) do
                    local p = by_win[tonumber(key)]
                    if p then
                        pcall(M.update, p)
                    end
                end
            end,
        })
    end
    if on and pan.win then
        by_win[pan.win] = pan
    end
end

--- Stop following a panel (its surface closes) and take the thumb away.
---@param pan table
function M.detach(pan)
    if pan.win then
        by_win[pan.win] = nil
    end
    close_float(pan)
    pan.sb_on = false
end

--- Hide the thumb without forgetting the panel (a parked preview).
---@param pan table
function M.hide(pan)
    close_float(pan)
end

return M
