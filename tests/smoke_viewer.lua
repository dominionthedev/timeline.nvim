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
