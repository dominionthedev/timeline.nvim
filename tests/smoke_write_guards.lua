-- Writes that must not be mistaken for a save of the tracked file.
vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
tl.setup({})

local dir = "/tmp/timeline-test-write-guards"
h.fresh_project(dir)
local file = dir .. "/f.txt"
h.write_file(file, "v1")

local function commits()
  return #tl.current_timeline(file).commits
end

vim.api.nvim_buf_set_lines(0, 0, -1, false, { "exported, never saved here" })
vim.cmd("write " .. dir .. "/other.txt")
h.assert_eq(commits(), 1, "`:w otherfile` doesn't add a commit to this file")
vim.cmd("write")
h.assert_eq(commits(), 2, "a real save still does")

local prompted = false
vim.ui.input = function()
  prompted = true
end
tl.checkout("1")
vim.cmd("edit!")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "v3" })
vim.cmd("write")
h.assert_true(
  not prompted,
  "`:e!` abandons a detached checkout, so saving doesn't ask for a branch"
)
h.assert_eq(commits(), 3, "...and the save lands on the current branch")

h.finish()
