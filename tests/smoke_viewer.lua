-- The viewer's window behaviour: what a person sees and feels while a
-- diff is open, as opposed to smoke_view_scheme.lua's content checks.
vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
tl.setup({})

local function numbered(n, edit)
  local lines = {}
  for i = 1, n do
    lines[i] = "line " .. i
  end
  if edit then
    lines[edit] = "line " .. edit .. " changed"
  end
  return table.concat(lines, "\n")
end

local dir = "/tmp/timeline-test-viewer"
h.fresh_project(dir)
local file = dir .. "/f.txt"
h.write_file(file, numbered(200))
h.write_file(file, numbered(200, 100))
h.write_file(file, numbered(200, 150))

local file_win = vim.api.nvim_get_current_win()
local file_buf = vim.api.nvim_get_current_buf()
vim.wo.foldmethod = "manual"
vim.wo.scrollbind = false

local function wins()
  return #vim.api.nvim_list_wins()
end

tl.view("1")
local viewer_win = vim.api.nvim_get_current_win()
for name, win in pairs({ file = file_win, viewer = viewer_win }) do
  h.assert_true(vim.wo[win].scrollbind, name .. " window scrolls with its counterpart")
  h.assert_true(vim.wo[win].cursorbind, name .. " window moves its cursor with its counterpart")
  h.assert_eq(vim.wo[win].foldmethod, "diff", name .. " window folds unchanged text")
  h.assert_true(vim.wo[win].winbar ~= "", name .. " window says which version it shows")
end
h.assert_true(
  vim.api.nvim_win_get_position(viewer_win)[2] < vim.api.nvim_win_get_position(file_win)[2],
  "the old version is on the left, the working file on the right"
)
h.assert_true(not vim.bo.buflisted, "the viewer stays out of the buffer list")

-- Windows other plugins open meanwhile (which-key's float, a file explorer
-- split) must not be pulled into the diff. They inherit options from the
-- current window or the global values, so check from both sides of it.
local function assert_outside_diff(win, what)
  h.assert_true(not vim.wo[win].diff, what .. " isn't part of the diff")
  h.assert_true(not vim.wo[win].scrollbind, what .. " doesn't scroll with it")
end
for _, enter in ipairs({ true, false }) do
  local scratch = vim.api.nvim_create_buf(false, true)
  local float = vim.api.nvim_open_win(scratch, enter, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 10,
    height = 3,
    style = "minimal",
  })
  assert_outside_diff(float, "a float opened with enter=" .. tostring(enter))
  vim.api.nvim_win_close(float, true)
end
h.assert_true(not vim.go.diff, "diff mode never becomes the default for new windows")

-- A sidebar opening or closing beside the diff squeezes one pane; both
-- should share the change. A resize by hand is left alone.
local function widths()
  return vim.api.nvim_win_get_width(viewer_win), vim.api.nvim_win_get_width(file_win)
end
local function assert_balanced(msg)
  vim.cmd("redraw")
  vim.api.nvim_exec_autocmds("WinResized", {})
  vim.wait(30)
  local a, b = widths()
  h.assert_true(math.abs(a - b) <= 1, ("%s (%d/%d)"):format(msg, a, b))
end
vim.o.equalalways = false
vim.cmd("topleft 20vnew")
local side = vim.api.nvim_get_current_win()
assert_outside_diff(side, "a sidebar split")
assert_balanced("a sidebar opening keeps the panes even")
vim.api.nvim_win_close(side, true)
assert_balanced("...and so does it closing")
vim.api.nvim_set_current_win(viewer_win)
vim.api.nvim_win_set_width(viewer_win, 20)
vim.api.nvim_exec_autocmds("WinResized", {})
vim.wait(30)
h.assert_eq(widths(), 20, "resizing a pane by hand sticks")
vim.o.equalalways = true

-- Another commit reuses the split, including when asked for from inside
-- the viewer itself (where "the current file" is a timeline:// buffer).
tl.view("2")
h.assert_eq(wins(), 2, "viewing a second commit replaces the first instead of stacking splits")
h.assert_eq(
  vim.api.nvim_buf_get_lines(0, 99, 100, false)[1],
  "line 100 changed",
  "...with new content"
)
h.assert_true(vim.wo.diff and vim.wo[file_win].diff, "...and both windows still diffed")
local viewers = vim.tbl_filter(function(b)
  return vim.api.nvim_buf_get_name(b):match("^timeline://") ~= nil
end, vim.api.nvim_list_bufs())
h.assert_eq(#viewers, 1, "the replaced viewer buffer is wiped, not leaked")

vim.api.nvim_feedkeys("q", "x", false)
vim.wait(30)
h.assert_eq(wins(), 1, "q closes the viewer")
h.assert_true(not vim.wo[file_win].diff, "closing leaves diff mode")
h.assert_true(not vim.wo[file_win].scrollbind, "closing restores scrollbind")
h.assert_eq(vim.wo[file_win].foldmethod, "manual", "closing restores foldmethod")
h.assert_eq(vim.wo[file_win].winbar, "", "closing restores winbar")

-- Moving the file window on to another file ends the comparison.
tl.view("1")
vim.api.nvim_set_current_win(file_win)
vim.cmd("edit " .. dir .. "/unrelated.txt")
vim.wait(30)
h.assert_eq(wins(), 1, "editing another file in the diffed window closes the viewer")
h.assert_true(not vim.wo[file_win].diff, "...and that file isn't left in diff mode")

-- Closing the file's window must not strand a lone viewer.
vim.api.nvim_set_current_buf(file_buf)
vim.cmd("new")
vim.cmd("wincmd p")
tl.view("1")
vim.api.nvim_win_close(file_win, false)
vim.wait(30)
h.assert_eq(wins(), 1, "closing the diffed file's window closes the viewer too")

h.finish()
