vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
local cleanup = require("timeline.cleanup")
local log = require("timeline.log")
local store_mod = require("timeline.store")

local notices = {}
vim.notify = function(msg)
  table.insert(notices, msg)
end
local function told(text)
  return (table.concat(notices, "\n")):find(text, 1, true) ~= nil
end
local prompts, answer = {}, nil
vim.ui.select = function(items, opts, on_choice)
  table.insert(prompts, opts.prompt)
  h.assert_eq(items[1], "Cancel", "the preselected answer is the harmless one")
  on_choice(items[answer and 2 or 1])
end

local dir = "/tmp/timeline-test-cleanup"
h.fresh_project(dir)
local store = h.store_dir(dir)

--- Is this text anywhere in the store, in any file?
local function stored(text)
  for _, path in ipairs(vim.fn.glob(store .. "/**/*", true, true)) do
    if vim.fn.isdirectory(path) == 0 then
      if table.concat(vim.fn.readfile(path), "\n"):find(text, 1, true) then
        return true
      end
    end
  end
  return false
end

-- Forget -------------------------------------------------------------------
tl.setup({ ignore = { "!.env", "!*.env" } })
local env = dir .. "/.env"
h.write_file(env, "PASSWORD=hunter1")
h.write_file(env, "PASSWORD=hunter2")
h.write_file(dir .. "/shared.txt", "same in both")
h.write_file(dir .. "/other.txt", "same in both")
h.write_file(dir .. "/other.txt", "other, changed")

-- A second log for the same file that the index no longer mentions, as
-- older versions could leave when two Neovims raced.
log.append(store, "lost", {
  seq = 1,
  hash = store_mod.put(store, "PASSWORD=hunter0"),
  path = env,
  branch = "main",
  timestamp = os.time(),
})

vim.cmd("edit " .. env)
vim.cmd("TimelineForget")
h.assert_true(stored("hunter2"), "declining the prompt erases nothing")
h.assert_true(prompts[1]:find(".env", 1, true), "the prompt names the file")

answer = true
vim.cmd("TimelineForget")
h.assert_true(not stored("hunter1") and not stored("hunter2"), "every version is erased")
h.assert_true(not stored("hunter0"), "...including history the index had lost")
h.assert_true(not stored(env), "...and every mention of the file")
h.assert_eq(vim.fn.readfile(env)[1], "PASSWORD=hunter2", "the file itself is untouched")

vim.cmd("TimelineForget! " .. dir .. "/shared.txt")
h.assert_true(tl.current_timeline(dir .. "/shared.txt") == nil, "a path can be given")
h.assert_true(stored("same in both"), "content another file's history needs is kept")
h.assert_eq(#tl.current_timeline(dir .. "/other.txt").commits, 2, "...and that history is intact")

notices = {}
vim.cmd("TimelineForget! " .. dir .. "/never-existed.txt")
h.assert_true(told("no history"), "forgetting an unknown file says so")

-- The buffer still works afterwards, even if it was showing an old version.
local f = dir .. "/f.txt"
h.write_file(f, "f one")
h.write_file(f, "f two")
tl.checkout("1")
vim.cmd("TimelineForget!")
h.assert_true(
  tl.has_unsaved_work(vim.api.nvim_get_current_buf()),
  "a checked-out version is unsaved work once it's erased"
)
local asked = false
vim.ui.input = function(_, cb)
  asked = true
  cb("unexpected")
end
vim.cmd("write")
h.assert_true(not asked, "saving after forgetting doesn't ask for a branch name")
h.assert_eq(
  #(tl.current_timeline(f) or { commits = {} }).commits,
  1,
  "saving after forgetting starts a new history"
)

-- Forget ignored -----------------------------------------------------------
local elsewhere = "/tmp/timeline-test-cleanup-2"
h.fresh_project(elsewhere)
h.write_file(env, "PASSWORD=hunter3")
h.write_file(elsewhere .. "/prod.env", "TOKEN=abc")
tl.setup({})
prompts, notices = {}, {}
vim.cmd("TimelineForgetIgnored")
h.assert_true(
  told(env) and told(elsewhere .. "/prod.env"),
  "lists what's about to go, in every project"
)
h.assert_true(not stored("hunter3"), "erases files that are ignored now")
store = h.store_dir(elsewhere)
h.assert_true(not stored("TOKEN"), "...in other projects too")
store = h.store_dir(dir)
h.assert_true(tl.current_timeline(f) ~= nil, "...and leaves the rest alone")
notices = {}
vim.cmd("TimelineForgetIgnored")
h.assert_true(told("nothing to forget"), "says so when there's nothing left")

-- Prune by count -----------------------------------------------------------
local p = dir .. "/p.txt"
for i = 1, 6 do
  h.write_file(p, "p version " .. i)
end
local first_commits = tl.current_timeline(p).commits
tl.branch_from_commit(first_commits[3], "side")
tl.checkout("main", true)
vim.cmd("edit! " .. p)

local function seqs(branch)
  local t = tl.current_timeline(p)
  return vim.tbl_map(function(c)
    return c.seq
  end, require("timeline.history").chain(t.commits, t.entry.branches[branch].seq))
end

vim.cmd("TimelinePrune! 2")
h.assert_eq(table.concat(seqs("main"), ","), "6,5", "keeps the newest versions of a branch")
h.assert_eq(table.concat(seqs("side"), ","), "3,2", "...and of every other branch")
h.assert_true(not stored("p version 1") and not stored("p version 4"), "the rest is off the disk")
h.assert_true(stored("p version 3"), "what's kept can still be read")
h.assert_true(told("freed"), "reports what it did")

h.write_file(p, "p version 7")
h.assert_eq(table.concat(seqs("main"), ","), "7,6,5", "history carries on after pruning")

-- Showing a version that gets pruned, then saving it.
tl.checkout("5")
vim.cmd("TimelinePrune! 1")
vim.ui.input = function(_, cb)
  cb("kept")
end
vim.cmd("write")
local kept = tl.current_timeline(p)
local tip = kept.commits[#kept.commits]
h.assert_eq(kept.entry.branches.kept.seq, tip.seq, "saving a pruned version records it again")
h.assert_eq(store_mod.get(store, tip.hash), "p version 5", "...with its content")
h.assert_true(
  not tl.branch_from_commit(first_commits[1], "gone"),
  "can't branch off a version that was pruned"
)

-- Prune by age -------------------------------------------------------------
local a = dir .. "/a.txt"
for i = 1, 4 do
  h.write_file(a, "a version " .. i)
end
local aged = tl.current_timeline(a)
for i, days in ipairs({ 90, 60, 40, 1 }) do
  aged.commits[i].timestamp = os.time() - days * 86400
end
log.write(store, aged.id, aged.commits)

vim.cmd("TimelinePrune! 50d")
h.assert_eq(#tl.current_timeline(a).commits, 2, "drops versions older than the given age")
aged = tl.current_timeline(a)
for _, c in ipairs(aged.commits) do
  c.timestamp = os.time() - 400 * 86400
end
log.write(store, aged.id, aged.commits)
vim.cmd("TimelinePrune! 30d")
h.assert_eq(#tl.current_timeline(a).commits, 1, "but never a branch's latest version")
h.assert_true(stored("a version 4"), "...which keeps its content")

-- Stashes are work that exists nowhere else.
vim.cmd("edit! " .. a)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "stashed work" })
tl.checkout("main", true)
h.write_file(a, "a version 4, edited")
h.write_file(a, "a version 4")
vim.cmd("TimelinePrune! 1")
h.assert_true(stored("stashed work"), "pruning keeps stashes")

answer = false
h.write_file(a, "a version 5")
vim.cmd("TimelinePrune 1")
h.assert_true(stored("a version 4"), "declining the prompt prunes nothing")
notices = {}
for _, bad in ipairs({ "0", "x", "3w", "-1" }) do
  vim.cmd("TimelinePrune! " .. bad)
end
h.assert_eq(#notices, 4, "a bad argument is refused each time")
h.assert_true(stored("a version 4"), "...and prunes nothing")

-- Nothing else in the store may be lost by collecting garbage twice.
local before = #vim.fn.glob(store .. "/objects/*/*", true, true)
cleanup.collect(store)
h.assert_eq(#vim.fn.glob(store .. "/objects/*/*", true, true), before, "nothing left to collect")

h.finish()
