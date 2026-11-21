-- `surface.paint` rewrites a panel's lines; a consumer that draws over them (the picker's picture grid) hooks
-- `pan.after_paint` to put it back in the SAME call, so no frame is drawn without it.

local surface = require("lvim-ui.surface")

describe("lvim-ui: surface.paint")

it("runs the panel's after_paint hook after the lines are written, and survives a hook that fails", function()
    local buf = vim.api.nvim_create_buf(false, true)
    local seen
    local pan = {
        buf = buf,
        after_paint = function(p)
            seen = vim.api.nvim_buf_get_lines(p.buf, 0, -1, false)
        end,
    }
    surface.paint(pan, { "facts", "more" }, {})
    eq({ "facts", "more" }, seen)
    pan.after_paint = function()
        error("a broken hook")
    end
    surface.paint(pan, { "again" }, {})
    eq({ "again" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    -- a panel without a hook paints as before
    pan.after_paint = nil
    surface.paint(pan, { "plain" }, {})
    eq({ "plain" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
end)
