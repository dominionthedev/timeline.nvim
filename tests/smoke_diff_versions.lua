-- :TimelineDiff / `d`: a version against the one before it. Your file
-- isn't part of that diff, so its window is borrowed; what matters most
-- here is that the file always comes back.
vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
local sidebar = require("timeline.sidebar")
tl.setup({})

local notices = {}
vim.notify = function(msg)
  table.insert(notices, msg)
end

local dir = "/tmp/timeline-test-diff-versions"
h.fresh_project(dir)
local file = dir .. "/f.txt"
local function numbered(edit)
  local lines = {}
  for i = 1, 200 do
    lines[i] = i == edit and "changed in this version" or ("line " .. i)
  end
  return table.concat(lines, "\n")
end
h.write_file(file, numbered())
h.write_file(file, numbered(50))
h.write_file(file, numbered(150))

local win = vim.api.nvim_get_current_win()
local buf = vim.api.nvim_get_current_buf()

local function settle()
  vim.wait(50)
end
local function reset()
  require("timeline.viewer").close()
  sidebar.close()
  vim.cmd("silent! only")
  vim.api.nvim_win_set_buf(0, buf)
  win = vim.api.nvim_get_current_win()
end
local function shown(w)
  return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w))
end
local function diffed()
  return vim.tbl_filter(function(w)
    return vim.wo[w].diff
  end, vim.api.nvim_list_wins())
end

-- Unsaved work, a scroll position and window options to come back to.
vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "unsaved edit" })
vim.wo[win].foldmethod = "indent"
vim.fn.winrestview({ topline = 120, lnum = 130, col = 3 })
local view = vim.fn.winsaveview()

vim.cmd("TimelineDiff 2")
settle()
local panes = diffed()
h.assert_eq(#panes, 2, "two panes are diffed")
h.assert_true(shown(panes[1]):match("/1$"), "the version before is on the left")
h.assert_true(shown(panes[2]):match("/2$"), "the version itself on the right")
h.assert_eq(vim.api.nvim_get_current_win(), panes[2], "focus is on the version asked for")
h.assert_true(
  vim.wo[panes[1]].winbar:find("#1", 1, true) and vim.wo[panes[2]].winbar:find("#2", 1, true),
  "both are labelled"
)
h.assert_true(not vim.bo.modifiable, "neither can be edited")

vim.cmd("normal q")
settle()
h.assert_eq(#vim.api.nvim_list_wins(), 1, "q closes the diff")
h.assert_eq(vim.api.nvim_get_current_buf(), buf, "...and the file is back")
h.assert_eq(vim.fn.winsaveview().topline, view.topline, "...scrolled where it was")
h.assert_eq(vim.fn.winsaveview().lnum, view.lnum, "...with the cursor where it was")
h.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], "unsaved edit", "...edits and all")
h.assert_true(vim.bo[buf].modified, "...still marked unsaved")
h.assert_true(not vim.wo.diff and not vim.wo.scrollbind, "...out of diff mode")
h.assert_eq(vim.wo.foldmethod, "indent", "...with its own folding")
h.assert_eq(vim.wo.winbar, "", "...and winbar")

-- 'nohidden' would refuse to put a buffer with unsaved work out of sight.
vim.o.hidden = false
vim.cmd("TimelineDiff 2")
h.assert_eq(#diffed(), 2, "works with 'nohidden' and unsaved work")
vim.cmd("normal q")
settle()
h.assert_eq(vim.api.nvim_get_current_buf(), buf, "...and the file is back")
vim.o.hidden = true

-- Closing either pane by hand.
for i, name in ipairs({ "left", "right" }) do
  reset()
  vim.fn.winrestview({ topline = 120, lnum = 130 })
  vim.cmd("TimelineDiff 3")
  vim.api.nvim_win_close(diffed()[i], true)
  settle()
  h.assert_eq(vim.fn.winsaveview().topline, 120, "closing the " .. name .. " pane keeps your place")
  h.assert_eq(#vim.api.nvim_list_wins(), 1, "closing the " .. name .. " pane ends the diff")
  h.assert_eq(vim.api.nvim_get_current_buf(), buf, "...and the file is back")
end

-- Opening some other file in a pane is the user's choice to keep.
reset()
vim.cmd("TimelineDiff 3")
vim.cmd("edit " .. dir .. "/elsewhere.txt")
settle()
h.assert_true(shown(0):match("elsewhere.txt$"), "a file opened in the pane stays")
h.assert_eq(#diffed(), 0, "...and the diff is over")

-- From one kind of diff to the other, and on to another version.
reset()
vim.cmd("TimelineDiff 2")
vim.cmd("TimelineDiff 3")
settle()
h.assert_eq(#vim.api.nvim_list_wins(), 2, "another version reuses the split")
h.assert_true(shown(diffed()[1]):match("/2$"), "...and shows that one's predecessor")
vim.cmd("TimelineShow 1")
settle()
h.assert_eq(shown(diffed()[2]), file, ":TimelineShow compares with the file again")
vim.cmd("TimelineDiff 2")
settle()
h.assert_eq(#diffed(), 2, "...and back")
reset()

-- In the sidebar.
sidebar.open()
local sidebar_win = vim.api.nvim_get_current_win()
local function press(line, key)
  vim.api.nvim_set_current_win(sidebar_win)
  vim.api.nvim_win_set_cursor(sidebar_win, { line, 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "x", false)
  settle()
end
press(2, "d")
h.assert_eq(#diffed(), 2, "d diffs the highlighted version")
h.assert_true(shown(diffed()[2]):match("/3$"), "...which is the newest one here")
h.assert_eq(#vim.api.nvim_list_wins(), 3, "the sidebar stays")
press(3, "d")
h.assert_true(shown(diffed()[2]):match("/2$"), "d on another version moves on to it")
h.assert_eq(#vim.api.nvim_list_wins(), 3, "...without adding windows")
press(3, "p")
h.assert_eq(shown(diffed()[2]), file, "p compares with the file again")
press(3, "d")
notices = {}
vim.ui.select = function(_, _, cb)
  cb("Stash")
end
press(2, "c")
h.assert_eq(vim.fn.bufwinid(buf) ~= -1, true, "c brings the file back before checking out")
h.assert_eq(#vim.api.nvim_list_wins(), 2, "...without an extra window")
reset()

-- Nothing to compare with.
notices = {}
vim.cmd("TimelineDiff 1")
h.assert_true((notices[1] or ""):find("first version", 1, true), "says so for the first version")
h.assert_eq(#vim.api.nvim_list_wins(), 1, "...and opens nothing")
vim.cmd("TimelinePrune! 1")
notices = {}
vim.cmd("TimelineDiff 3")
h.assert_true((notices[1] or ""):find("pruned", 1, true), "says so when it was pruned")

h.finish()
