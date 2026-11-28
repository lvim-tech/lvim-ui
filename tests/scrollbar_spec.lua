-- The scrollbar of a surface panel: switched by `config.scrollbar` and a surface's own `cfg.scrollbar`, and a float one column wide in the ring
-- right of the panel, only while there is more than the window shows.

local sb = require("lvim-ui.scrollbar")
local config = require("lvim-ui.config")

describe("lvim-ui.scrollbar: on and off")

it("is on for both kinds of panel by default", function()
    eq(true, sb.enabled(nil, "list"))
    eq(true, sb.enabled(nil, "preview"))
end)

it("follows a surface's own setting, as a boolean or per kind", function()
    eq(false, sb.enabled(false, "list"))
    eq(true, sb.enabled(true, "preview"))
    eq(true, sb.enabled({ list = true, preview = false }, "list"))
    eq(false, sb.enabled({ list = true, preview = false }, "preview"))
    eq(true, sb.enabled({ preview = false }, "list"), "a kind it does not name keeps the global setting")
end)

it("follows the global setting where a surface says nothing", function()
    local saved = config.scrollbar
    config.scrollbar = { list = false, preview = true }
    eq(false, sb.enabled(nil, "list"))
    eq(true, sb.enabled(nil, "preview"))
    eq(true, sb.enabled(true, "list"), "the surface wins")
    config.scrollbar = saved
end)

describe("lvim-ui.scrollbar: the thumb")

local function panel(lines, height, provider)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local win = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 2, col = 2, width = 20, height = height, style = "minimal", border = { " ", " ", " ", " ", " ", " ", " ", " " } })
    return { buf = buf, win = win, provider = provider }
end

local function thumb_floats()
    local out = {}
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        local c = vim.api.nvim_win_get_config(w)
        if c.relative ~= "" and c.width == 1 and c.focusable == false then
            out[#out + 1] = c
        end
    end
    return out
end

it("shows when there is more than the window shows, in the ring right of the text, and goes when everything shows", function()
    local lines = {}
    for i = 1, 60 do
        lines[i] = "row " .. i
    end
    local pan = panel(lines, 10)
    sb.attach(pan, true)
    sb.update(pan)
    local f = thumb_floats()
    eq(1, #f)
    -- the text of a bordered float starts one cell in: its ring column is the one after the 20 text columns
    eq(2 + 1 + 20, f[1].col)
    eq(10, f[1].height)
    -- fewer rows than the window: nothing to scroll
    vim.api.nvim_buf_set_lines(pan.buf, 5, -1, false, {})
    sb.update(pan)
    eq(0, #thumb_floats())
    sb.detach(pan)
    vim.api.nvim_win_close(pan.win, true)
end)

it("asks a panel that keeps its own window for what it scrolls, and leaves room for its winbar and filter row", function()
    local pan = panel({ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" }, 10, {
        scroll = function()
            return { off = 90, total = 100, rows = 5, top = 2, bottom = 1 }
        end,
    })
    sb.attach(pan, true)
    sb.update(pan)
    local f = thumb_floats()
    eq(1, #f)
    eq(7, f[1].height, "the window's ten rows less the two above and the one below")
    eq(2 + 1 + 2, f[1].row, "under the two rows above the list")
    sb.detach(pan)
    vim.api.nvim_win_close(pan.win, true)
end)

it("is not made for a panel the surface switched it off for", function()
    local pan = panel({ "a", "b", "c" }, 2)
    sb.attach(pan, false)
    sb.update(pan)
    eq(0, #thumb_floats())
    vim.api.nvim_win_close(pan.win, true)
end)

describe("lvim-ui.scrollbar: an update that changes nothing paints nothing")

it("leaves the thumb's buffer alone when the thumb is where it was, and moves it when it moved", function()
    local lines = {}
    for i = 1, 200 do
        lines[i] = "row " .. i
    end
    local off = 0
    local pan = panel(lines, 10, {
        scroll = function()
            return { off = off, total = 200, rows = 10 }
        end,
    })
    sb.attach(pan, true)
    sb.update(pan)
    local buf = pan.sb.buf
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    for _ = 1, 100 do
        sb.update(pan)
    end
    eq(tick, vim.api.nvim_buf_get_changedtick(buf), "nothing was painted again")
    -- a scroll too small to move the thumb a cell: nothing painted either
    off = 1
    sb.update(pan)
    eq(tick, vim.api.nvim_buf_get_changedtick(buf), "less than a cell")
    -- a big one moves it
    off = 190
    sb.update(pan)
    truthy(vim.api.nvim_buf_get_changedtick(buf) ~= tick, "the thumb moved")
    local marks = vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("lvim_ui_scrollbar"), 0, -1, {})
    truthy(#marks >= 1 and marks[1][2] > 5, "it is at the bottom")
    sb.detach(pan)
end)
