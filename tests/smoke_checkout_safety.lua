vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
tl.setup({})
local index = require("timeline.index")

local dir = "/tmp/timeline-test-checkout-safety"
h.fresh_project(dir)
local store = h.store_dir(dir)

h.write_file(dir .. "/f.txt", "version one")
h.write_file(dir .. "/f.txt", "version two")

local idx = h.read_json(store .. "/index.json")
local id = idx.paths[dir .. "/f.txt"]

-- Make the buffer dirty without saving.
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "version two, unsaved edit" })
h.assert_true(vim.bo[0].modified, "buffer is now dirty")

-- Refused without force -- and nothing should be lost or changed on disk.
local ok = tl.checkout("1", false)
h.assert_true(not ok, "checkout refuses when the buffer has unsaved changes and isn't forced")
h.assert_eq(
  table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"),
  "version two, unsaved edit",
  "the unsaved edit is untouched by a refused checkout"
)

idx = h.read_json(store .. "/index.json")
h.assert_true(
  idx.timelines[id].stashes == nil,
  "no stash is created by a refused (non-forced) checkout"
)

-- Forced: the dirty content is stashed, THEN the checkout proceeds.
ok = tl.checkout("1", true)
h.assert_true(ok, "forced checkout proceeds despite unsaved changes")
h.assert_eq(
  table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"),
  "version one",
  "the buffer now shows the checked-out commit's content"
)
h.assert_true(vim.bo[0].modified, "the buffer is modified: it no longer matches the file on disk")
h.assert_true(
  not pcall(vim.cmd, "quit"),
  "...so :q warns instead of silently dropping the checkout"
)

idx = h.read_json(store .. "/index.json")
local stashes = idx.timelines[id].stashes
h.assert_eq(#stashes, 1, "the dirty content was stashed exactly once")

-- The stash is actually recoverable, not just recorded.
local stash_hash = stashes[1].hash
local blob_path = store .. "/objects/" .. stash_hash:sub(1, 2) .. "/" .. stash_hash
local f = assert(io.open(blob_path, "r"))
h.assert_eq(
  f:read("*a"),
  "version two, unsaved edit",
  "the stashed content is actually retrievable from the store"
)
f:close()

local function stash_count()
  return #(h.read_json(store .. "/index.json").timelines[id].stashes or {})
end

-- Modified, but not the user's work: nothing here needs protecting.
h.assert_true(tl.checkout("2", false), "an unedited checkout can be swapped for another version")
h.assert_eq(stash_count(), 1, "...without stashing what the store already has")
h.assert_true(not vim.bo[0].modified, "checking out what's on disk leaves the buffer unmodified")

-- Editing on top of a checkout is the user's work again.
tl.checkout("1", false)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "edited after checkout" })
h.assert_true(not tl.checkout("2", false), "edits made after a checkout are protected")
h.assert_true(tl.checkout("2", true), "forcing past them works")
h.assert_eq(stash_count(), 2, "forcing to a branch tip by number stashes once, not twice")

-- The common path end to end: check out, keep it, save it.
vim.ui.input = function(_, on_confirm)
  on_confirm("revived")
end
tl.checkout("1", false)
vim.cmd("write")
h.assert_eq(vim.fn.readfile(dir .. "/f.txt")[1], "version one", ":w puts the checkout on disk")
h.assert_true(not vim.bo[0].modified, "...and the buffer is clean again")
h.assert_true(
  h.read_json(store .. "/index.json").timelines[id].branches["revived"] ~= nil,
  "...on the branch that was asked for"
)

-- CRLF files: line endings aren't part of the buffer's text.
vim.cmd("edit " .. dir .. "/dos.txt")
vim.bo.fileformat = "dos"
h.write_file(dir .. "/dos.txt", "a\nb")
h.write_file(dir .. "/dos.txt", "a\nc")
tl.checkout("1", false)
h.assert_true(vim.bo[0].modified, "an older version of a CRLF file is modified")
tl.checkout("2", false)
h.assert_true(not vim.bo[0].modified, "the version on disk of a CRLF file is not")

h.finish()
