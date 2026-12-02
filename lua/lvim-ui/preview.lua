-- lvim-ui.preview: a `frame` center-panel provider that shows a file LOCATION by displaying the
-- file's REAL buffer in the panel window. Because it IS the buffer (not a copy), the preview is fully
-- EDITABLE and stays in two-way sync with the file for free: an edit made here lands in the file, and an
-- edit made in another window shows here. It swaps the buffer in, positions the cursor, and gives the
-- pane a file winbar. The diagnostic SIGNS are hidden here (`signcolumn = "no"`) — they belong to the
-- list panel; the preview stays a clean editable view.
--
-- MOVING FAST: loading a file into a buffer runs its BufRead / FileType work (filetype, treesitter, LSP
-- attach) — far too slow to do on every row while a key is held. So a file that is NOT already loaded is
-- first shown as a read-only SNAPSHOT (a bounded read of its lines, treesitter-highlighted, no autocmds),
-- and the real buffer replaces it once the selection settles (`settle_ms`), or at once when the preview is
-- entered to edit. A file already loaded is shown as its real buffer straight away.
--
-- Navigation out of the preview: the frame's panel/sector keys (`<C-h>`/`<C-l>` move panels, `<C-j>`/
-- `<C-k>` move header·center·footer) are bound on the file buffer ONLY while the preview window is
-- focused (added on WinEnter, removed on WinLeave) — a real buffer is shared, so a persistent map would
-- leak into every other window showing the file. They are normal-mode only, so text editing (and
-- insert-mode `<C-h>` = backspace) is untouched.
--
---@module "lvim-ui.preview"

local api = vim.api
local config = require("lvim-ui.config")
local iconlib = require("lvim-utils.icons")

local M = {}

-- A single shared BLANK scratch buffer shown when there is no location to preview (an empty filtered list)
-- — so the preview clears instead of keeping the previous file. Shared across previews (no per-open leak).
local shared_empty
local function empty_buffer()
    if not (shared_empty and api.nvim_buf_is_valid(shared_empty)) then
        shared_empty = api.nvim_create_buf(false, true)
        vim.bo[shared_empty].bufhidden = "hide"
    end
    return shared_empty
end

local NS = api.nvim_create_namespace("lvim-utils-preview-empty")

--- Paint `buf` as the "nothing to preview" placeholder: ONE full-width row styled like the file title bar
--- (the `LvimUiPeekEmpty` tint), so the empty state reads as a title bar with NO blank body beneath it. The
--- picker reuses this for its lines preview and the fzf backend, so the empty preview is IDENTICAL everywhere.
--- `ns` is the caller's extmark namespace (the caller wipes it when its own results render, so the title-bar
--- tint never bleeds onto a real preview line).
---@param buf integer
---@param ns integer
---@param message? string  the text (config.picker.empty_preview / opts.empty_preview; default "Nothing to preview")
function M.render_empty(buf, ns, message)
    if not (buf and api.nvim_buf_is_valid(buf)) then
        return
    end
    vim.bo[buf].modifiable = true
    pcall(api.nvim_buf_set_lines, buf, 0, -1, false, { " " .. (message or "Nothing to preview") })
    vim.bo[buf].modifiable = false
    -- the buffer shows the placeholder while its text is unchanged since (a reused buffer gets real content
    -- later): a host sizing its window to the content can tell it from a one-line file (`M.is_empty`)
    vim.b[buf].lvim_preview_empty = api.nvim_buf_get_changedtick(buf)
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    pcall(api.nvim_buf_set_extmark, buf, ns, 0, 0, { end_row = 1, hl_group = "LvimUiPeekEmpty", hl_eol = true })
end

--- Whether `buf` shows the "nothing to preview" placeholder (see `render_empty`).
---@param buf integer
---@return boolean
function M.is_empty(buf)
    return api.nvim_buf_is_valid(buf) and vim.b[buf].lvim_preview_empty == api.nvim_buf_get_changedtick(buf)
end

--- Highlight a SCRATCH preview buffer WITHOUT ever setting its `filetype`. Setting the filetype would fire the
--- FileType autocmds → lvim-ls / lvim-ts attach + the unified install prompt on every previewed file (and a
--- real LSP attach: spurious diagnostics, the autocmd cascade that pops the quickfix). So instead — exactly
--- like fzf-lua's previewer:
---   1. start the treesitter highlighter BY LANGUAGE (`vim.treesitter.start(buf, lang)`, never the filetype)
---      when the parser is installed → full treesitter colours, no FileType event, no offers, no LSP attach;
---   2. fall back to vim's regex `:syntax` (coarser) ONLY when no parser is installed.
--- The buffer is REUSED for each file scrolled past, so the previous file's highlighter is stopped first. (The
--- old reused-buffer treesitter heap-corruption — global `tostring` overwritten by the node one — is gone on
--- current Neovim; verified by stress test.) NOT for the editable real-file preview below — that IS the real
--- buffer and keeps its filetype + LSP + treesitter on purpose.
---@param buf integer
---@param ft string?  the source filetype; nil/"" clears highlighting
function M.set_syntax(buf, ft)
    if not (buf and api.nvim_buf_is_valid(buf)) then
        return
    end
    pcall(vim.treesitter.stop, buf) -- drop the previous file's highlighter (the buffer is reused per file)
    ft = (ft and ft ~= "") and ft or ""
    -- Rich path: treesitter keyed by LANGUAGE, so no `filetype` is set → no FileType autocmd → no install
    -- offers and no LSP. Only fires when the parser is actually installed (pcall fails cleanly otherwise).
    local lang = ft ~= "" and vim.treesitter.language.get_lang(ft) or nil
    if lang then
        vim.bo[buf].syntax = "" -- no regex syntax double-painting under the treesitter highlighter
        if pcall(vim.treesitter.start, buf, lang) then
            return
        end
    end
    -- Fallback: vim's regex `:syntax` (coarser) when no parser exists for the language — still no filetype.
    if vim.bo[buf].syntax ~= ft then
        pcall(api.nvim_set_option_value, "syntax", ft, { buf = buf })
    end
end

--- Render a previewed file into a panel using a FRESH scratch buffer each call, then swap it into the panel
--- window and wipe the previous one. Treesitter caches ONE parser per buffer (the first language), so a reused
--- buffer cannot switch languages as you scroll between file types — `start()` then fails ("No parser for …")
--- and the highlight silently degrades to regex `:syntax`. A new buffer per file sidesteps that entirely — the
--- same reason fzf-lua swaps its preview buffer. The preview panel is display-only (its navigation keymaps live
--- on the LIST buffer), so swapping its buffer is safe; window-local options are reapplied by the caller.
---@param pan table     the preview panel (`pan.win`, `pan.buf`); `pan.buf` is updated to the new buffer
---@param lines string[]
---@param ft string?
function M.render_file(pan, lines, ft)
    if not (pan and pan.win and api.nvim_win_is_valid(pan.win)) then
        return
    end
    local new = api.nvim_create_buf(false, true)
    vim.bo[new].bufhidden = "wipe"
    pcall(api.nvim_buf_set_lines, new, 0, -1, false, lines)
    vim.bo[new].modifiable = false
    M.set_syntax(new, ft)
    local old = pan.buf
    pcall(api.nvim_win_set_buf, pan.win, new)
    pan.buf = new
    if old and old ~= new and api.nvim_buf_is_valid(old) then
        pcall(api.nvim_buf_delete, old, { force = true })
    end
end

-- The frame nav keys bound on the focused preview buffer → the method/dir they drive on the frame.
local NAV = {
    { "<C-h>", "panel", -1 },
    { "<C-l>", "panel", 1 },
    { "<C-j>", "sector", 1 },
    { "<C-k>", "sector", -1 },
}

--- A filetype icon for `filename` from the configured icon_provider, resolved through lvim-utils.icons, and
--- the winbar group to paint it with: the bar's own `LvimUiPeekFileIcon` for a font glyph (colour discarded —
--- the winbar paints it), or — for an lvim-icons IMAGE, whose foreground is its image id — the image's group
--- on the bar's background. Empty string when the provider yields nothing.
---@param filename string
---@return string icon, string group
local function file_icon(filename)
    local r = iconlib.get(filename, { provider = config.icon_provider, color_mode = config.icon_color_mode })
    if not (r.glyph and r.glyph ~= "") then
        return "", "LvimUiPeekFileIcon"
    end
    return r.glyph, iconlib.on_bg(r, "LvimUiPeekFileIcon") or "LvimUiPeekFileIcon"
end

--- The bar over a previewed file, as a `winbar` value: filetype icon · name · directory. Public so a consumer
--- with a preview panel of its own wears the same bar as the finders.
---@param filename string
---@return string
function M.file_winbar(filename)
    local rel = vim.fn.fnamemodify(filename, ":~:.")
    local tail = vim.fn.fnamemodify(filename, ":t")
    local dir = vim.fn.fnamemodify(rel, ":h")
    local icon, icon_hl = file_icon(filename)
    local function esc(t)
        return (t:gsub("%%", "%%%%"))
    end
    local wb = "%#LvimUiPeekFileIcon# %#"
        .. icon_hl
        .. "#"
        .. icon
        .. "%#LvimUiPeekFileIcon# %#LvimUiPeekFile#"
        .. esc(tail)
        .. " "
    if dir ~= "." and dir ~= "" then
        wb = wb .. "%#LvimUiPeekFileBar# " .. esc(dir)
    end
    return wb .. "%#LvimUiPeekFileBar#%="
end

---@class LvimUiPreviewOpts
---@field item fun(): table|nil   returns the current location { filename, lnum, col, end_lnum?, end_col? }
---@field number? string          preview gutter: "none" | "normal" | "relative"
---@field empty? string           the "nothing to preview" placeholder text (default "Nothing to preview")
---@field settle_ms? integer      how long the selection must rest before a snapshot becomes the real buffer (default 150)
---@field matches? fun(): string?, boolean?  the search pattern to mark in the preview (+ whether it is a regex;
---                                 else a fixed string), smart-case like ripgrep; the location's own match
---                                 (`col`..`end_col`) is marked harder

--- Create a preview provider.
---@param opts LvimUiPreviewOpts
---@return table provider
function M.new(opts)
    opts = opts or {}
    local cur_file -- the file currently shown (the winbar is built only when it changes)
    local cur_winbar -- ... and the winbar text it got: put back whenever the window lost it (swapping the buffer in resets it)
    local frame -- the owning frame state (captured from pan.frame), so the nav keys can reach it
    local nav_buf -- the buffer the nav keys are currently bound on (nil = none)
    local augroup -- the WinEnter/WinLeave group that adds/removes the nav keys
    local augroup_win -- the preview window the current augroup watches
    ---@type table<integer, true>
    local owned_buffers = {}
    -- { file = <filename>, buf = <scratch> } while a snapshot is shown, else nil; and the two show functions
    -- (defined below, used by the WinEnter autocmd too)
    local snapshot, show_real, show_snapshot

    local function remove_nav()
        if nav_buf and api.nvim_buf_is_valid(nav_buf) then
            for _, m in ipairs(NAV) do
                pcall(vim.keymap.del, "n", m[1], { buffer = nav_buf })
            end
        end
        nav_buf = nil
    end

    local function add_nav(buf)
        if nav_buf == buf then
            return
        end
        remove_nav()
        for _, m in ipairs(NAV) do
            local method, dir = m[2], m[3]
            vim.keymap.set("n", m[1], function()
                if frame then
                    frame[method](dir)
                end
            end, { buffer = buf, nowait = true, silent = true })
        end
        nav_buf = buf
    end

    --- One-time: while the preview window is focused, bind the frame nav keys on its (real) buffer; drop
    --- them again the moment focus leaves, so the shared file buffer is never left mapped elsewhere.
    ---@param pan table
    local function ensure_autocmds(pan)
        if augroup and augroup_win == pan.win then
            return
        end
        remove_nav()
        if augroup then
            pcall(api.nvim_del_augroup_by_id, augroup)
        end
        augroup_win = pan.win
        augroup = api.nvim_create_augroup("LvimUiPreviewNav_" .. tostring(pan.win), { clear = true })
        api.nvim_create_autocmd("WinEnter", {
            group = augroup,
            callback = function()
                if api.nvim_win_is_valid(pan.win) and api.nvim_get_current_win() == pan.win then
                    -- entering to EDIT: a snapshot becomes the real buffer at once
                    local it = snapshot and opts.item and opts.item()
                    if it and it.filename == snapshot.file then
                        show_real(pan, it)
                    end
                    add_nav(api.nvim_win_get_buf(pan.win))
                end
            end,
        })
        api.nvim_create_autocmd("WinLeave", {
            group = augroup,
            callback = function()
                if api.nvim_get_current_win() == pan.win then
                    remove_nav()
                end
            end,
        })
    end

    --- The loaded buffer holding `filename`, if any.
    ---@param filename string
    ---@return integer?
    local function loaded_buf(filename)
        local full = vim.fn.fnamemodify(filename, ":p")
        for _, b in ipairs(api.nvim_list_bufs()) do
            if api.nvim_buf_is_loaded(b) and api.nvim_buf_get_name(b) == full then
                return b
            end
        end
    end

    local settle = vim.uv.new_timer()

    --- The file winbar and the window options, the same for the snapshot and the real buffer.
    ---@param pan table
    ---@param filename string
    local function style(pan, filename)
        if cur_file ~= filename then
            cur_file = filename
            cur_winbar = M.file_winbar(filename)
        end
        -- A snapshot of the file is swapped for its real buffer a moment later, and `nvim_win_set_buf` hands the window that buffer's own
        -- (empty) winbar: so the bar is asserted on EVERY call, not only when the file changes — else it is there for the first file and
        -- gone for the rest.
        if cur_winbar and vim.wo[pan.win].winbar ~= cur_winbar then
            vim.wo[pan.win].winbar = cur_winbar
        end
        local pn = opts.number or "normal"
        vim.wo[pan.win].number = pn == "normal" or pn == "relative"
        vim.wo[pan.win].relativenumber = pn == "relative"
        vim.wo[pan.win].signcolumn = "no" -- diagnostic signs live in the list panel, not here
        vim.wo[pan.win].foldcolumn = "0"
        -- no number column: the text still starts ONE cell in (as in lfz and lvc) — a window-local statuscolumn is PADDING (the
        -- preview's own background runs under it, in step with the block), not a margin. With numbers, `place` writes its own.
        if pn == "none" then
            vim.wo[pan.win].statuscolumn = " "
        end
        -- mark it a preview window so sticky-context plugins (treesitter-context) skip it — else the
        -- context header floats up out of this small pane over the statusline / the buffer above.
        -- Only ONE window may be the preview window (E590): with both the docked preview and the dynamic peek
        -- float around, the second one cannot take it — and the error must not stop the styling and the match
        -- marks after it.
        pcall(function()
            vim.wo[pan.win].previewwindow = true
        end)
        vim.wo[pan.win].cursorline = true
        -- The preview is the RIGHT panel of the multi-panel peek → NEUTRAL cursorline (a bg line over
        -- the real source), matching the list panel; never the popup-list yellow.
        -- Keep FloatBorder mapped to the tinted peek-border group (set by open_panel_win): swapping the
        -- file buffer in here re-sets winhighlight, so without this the content-border ring loses its tint
        -- and reads as borderless next to the list panel.
        -- (the group that was there stays: the peek float above the list is divided from it by the picker's red rule, `LvimUiPickerSeparator`)
        local border = (vim.wo[pan.win].winhighlight or ""):match("FloatBorder:([%w_]+)") or "LvimUiPeekBorder"
        vim.wo[pan.win].winhighlight = "Normal:LvimUiPeekNormal,CursorLine:LvimUiCursorLine,FloatBorder:" .. border
    end

    --- Drop this preview's match marks from `win`.
    ---@param win integer
    local function unmark(win)
        for _, id in ipairs(vim.w[win].lvim_preview_matches or {}) do
            pcall(vim.fn.matchdelete, id, win)
        end
        vim.w[win].lvim_preview_matches = nil
    end

    --- Mark the search matches in the preview WINDOW (`matchadd` — window-local, so unlike an extmark on the
    --- real buffer it never shows in another window of this file): every match of `opts.matches()`, and the
    --- location's own `col`..`end_col` harder.
    ---@param win integer
    ---@param it table
    local function mark(win, it)
        unmark(win)
        local ids = {}
        local pattern, regex = nil, false
        if opts.matches then
            pattern, regex = opts.matches()
        end
        if type(pattern) == "string" and pattern ~= "" then
            local case = pattern:find("%u") and "\\C" or "\\c" -- rg --smart-case
            local vpat = regex and (case .. pattern) or (case .. "\\V" .. vim.fn.escape(pattern, "\\"))
            local ok, id = pcall(vim.fn.matchadd, "LvimUiMsgAreaMatch", vpat, 250, -1, { window = win })
            if ok and id > 0 then
                ids[#ids + 1] = id
            end
        end
        local c0, c1 = it.col or 0, it.end_col or 0
        if it.lnum and c0 > 0 and c1 > c0 and (it.end_lnum or it.lnum) == it.lnum then
            local ok, id = pcall(vim.fn.matchaddpos, "LvimUiPeekTitle", { { it.lnum, c0, c1 - c0 } }, 260, -1, {
                window = win,
            })
            if ok and id > 0 then
                ids[#ids + 1] = id
            end
        end
        vim.w[win].lvim_preview_matches = ids
    end

    --- Put the cursor on the location (no extmark — a highlight on the real buffer would bleed into every
    --- other window showing this file).
    ---@param pan table
    ---@param it table
    local function place(pan, it)
        local buf = api.nvim_win_get_buf(pan.win)
        local lnum = math.min(it.lnum or 1, math.max(1, api.nvim_buf_line_count(buf)))
        pcall(api.nvim_win_set_cursor, pan.win, { lnum, math.max(0, (it.col or 1) - 1) })
        api.nvim_win_call(pan.win, function()
            vim.cmd("normal! zz")
        end)
        mark(pan.win, it)
        -- the location's LINE, as the native quickfix preview marks it: a 󰅂 before its number, in a WINDOW-local
        -- statuscolumn (a sign would go on the real buffer and show in every window of the file)
        local pn = opts.number or "normal"
        if pn ~= "none" then
            local num = pn == "relative" and "%{v:relnum ? v:relnum : v:lnum}" or "%{v:lnum}"
            -- on the ENTRY's line (not the cursor's): scrolling the preview (<C-d>/<C-u>) moves the cursor, and the
            -- marker must stay on the line the location points at
            local marker = it.lnum and ("%{% v:lnum == " .. it.lnum .. " ? '%#LvimUiPeekMarker#󰅂' : ' ' %}") or " "
            pcall(function()
                vim.wo[pan.win].statuscolumn = marker .. " %#LineNr#" .. num .. " "
            end)
        end
    end

    --- Show the REAL file buffer — editable, and bidirectionally in sync with the file (it is the buffer).
    --- Only swap when it actually changes (navigating rows of the same file just moves the cursor).
    --- `nvim_win_set_buf` (not `:edit`) avoids E37 on a modified buffer.
    ---@param pan table
    ---@param it table
    show_real = function(pan, it)
        settle:stop()
        snapshot = nil
        local pbuf = vim.fn.bufadd(it.filename)
        local was_loaded = api.nvim_buf_is_loaded(pbuf)
        vim.fn.bufload(pbuf)
        if not was_loaded then
            owned_buffers[pbuf] = true
        end
        if api.nvim_win_get_buf(pan.win) ~= pbuf then
            api.nvim_win_set_buf(pan.win, pbuf)
        end
        style(pan, it.filename)
        place(pan, it)
    end

    --- Show a read-only SNAPSHOT of a file that is not loaded: its first lines (enough to reach the location),
    --- treesitter-highlighted, without loading the file into a buffer. The real buffer replaces it when the
    --- selection rests for `settle_ms`.
    ---@param pan table
    ---@param it table
    show_snapshot = function(pan, it)
        if not (snapshot and snapshot.file == it.filename and api.nvim_win_get_buf(pan.win) == snapshot.buf) then
            local ok, lines = pcall(vim.fn.readfile, it.filename, "", math.max(500, (it.lnum or 1) + 200))
            local buf = api.nvim_create_buf(false, true)
            vim.bo[buf].bufhidden = "wipe" -- gone once the real buffer (or the next snapshot) takes the window
            pcall(api.nvim_buf_set_lines, buf, 0, -1, false, ok and lines or { "[unreadable]" })
            vim.bo[buf].modifiable = false
            M.set_syntax(buf, vim.filetype.match({ filename = it.filename }) or "")
            api.nvim_win_set_buf(pan.win, buf)
            snapshot = { file = it.filename, buf = buf }
        end
        style(pan, it.filename)
        place(pan, it)
        settle:stop()
        settle:start(
            opts.settle_ms or 150,
            0,
            vim.schedule_wrap(function()
                local now = opts.item and opts.item()
                if snapshot and now and now.filename == it.filename and api.nvim_win_is_valid(pan.win) then
                    show_real(pan, now)
                end
            end)
        )
    end

    return {
        item = opts.item, -- exposed so the dynamic peek float can read the focused location (lnum/col) directly
        -- Forget the shown file so the NEXT `update` re-asserts the winbar — used when the provider is
        -- re-rendered into a FRESH window (the dynamic peek float, recreated on each show), which has no winbar.
        reset = function()
            cur_file = nil
            cur_winbar = nil
            remove_nav()
            if augroup then
                pcall(api.nvim_del_augroup_by_id, augroup)
                augroup = nil
                augroup_win = nil
            end
        end,
        ---@param pan table?  the preview panel (its `win` is the frame's own preview window, closing anyway)
        on_close = function(pan)
            settle:stop()
            snapshot = nil
            remove_nav()
            if augroup then
                pcall(api.nvim_del_augroup_by_id, augroup)
                augroup = nil
                augroup_win = nil
            end
            for buf in pairs(owned_buffers) do
                if api.nvim_buf_is_valid(buf) and vim.bo[buf].modified == false then
                    -- The preview shows the REAL file buffer, so a file WE loaded may ALSO be open in a user's
                    -- split (trivially, from any non-trapping docked surface). Only wipe it when no window OTHER
                    -- than the frame's own preview window still shows it — else closing the surface would rip the
                    -- buffer out of the user's window (losing its view / jumplist).
                    local elsewhere = false
                    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
                        if not (pan and w == pan.win) then
                            elsewhere = true
                            break
                        end
                    end
                    if not elsewhere then
                        pcall(api.nvim_buf_delete, buf, { force = true })
                    end
                end
            end
            owned_buffers = {}
        end,
        update = function(pan, _)
            local it = opts.item and opts.item()
            if not (pan.win and api.nvim_win_is_valid(pan.win)) then
                return
            end
            -- No focused location (e.g. the filtered list is empty) → show the BLANK placeholder so the
            -- preview doesn't keep showing the previous file. Leave it alone if the user is editing it.
            if not (it and it.filename) then
                if api.nvim_get_current_win() ~= pan.win then
                    local eb = empty_buffer()
                    if api.nvim_win_get_buf(pan.win) ~= eb then
                        api.nvim_win_set_buf(pan.win, eb)
                    end
                    cur_file = nil
                    unmark(pan.win)
                    vim.wo[pan.win].winbar = "" -- a plain styled row (no winbar → no empty body row)
                    M.render_empty(eb, NS, opts.empty)
                end
                return
            end
            frame = pan.frame
            ensure_autocmds(pan)
            -- If the user is IN the preview (editing it), don't swap its buffer or move its cursor out from
            -- under them on a list-navigation / live-reload refresh — leave the edit alone.
            if api.nvim_get_current_win() == pan.win then
                return
            end
            if loaded_buf(it.filename) or vim.fn.filereadable(it.filename) == 0 then
                show_real(pan, it) -- already in memory (cheap), or nothing on disk to snapshot
            else
                show_snapshot(pan, it)
            end
        end,
    }
end

return M
