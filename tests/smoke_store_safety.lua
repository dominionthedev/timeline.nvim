-- What a crash, or another Neovim, may leave behind in the store.
vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
tl.setup({})
local fs = require("timeline.fs")
local uv = vim.uv or vim.loop

local dir = "/tmp/timeline-test-store-safety"
h.fresh_project(dir)
local store = h.store_dir(dir)
local file = dir .. "/f.txt"
local lock = store .. "/index.lock"

local notices = {}
vim.notify = function(msg)
  table.insert(notices, msg)
end

h.write_file(file, "one")
h.assert_true(not uv.fs_stat(lock), "the lock is released after a save")
h.assert_eq(#vim.fn.glob(store .. "/**/*.tmp", true, true), 0, "no temp files are left behind")

-- History can hold content from files only their owner may read.
local function mode(path)
  return ("%o"):format(uv.fs_stat(path).mode % 512)
end
h.assert_eq(mode(store .. "/index.json"), "600", "the index is private")
h.assert_eq(
  mode(vim.fn.glob(store .. "/objects/*/*", true, true)[1]),
  "600",
  "stored content is private"
)
h.assert_eq(mode(require("timeline.paths").base_dir()), "700", "so is the whole store")

-- A lock left by a Neovim that died.
local dead = vim.fn.jobstart({ "true" })
local dead_pid = vim.fn.jobpid(dead)
vim.fn.jobwait({ dead })
vim.fn.writefile({ dead_pid .. " " .. uv.os_gethostname() }, lock)
local started = uv.hrtime()
h.write_file(file, "two")
h.assert_eq(#tl.current_timeline(file).commits, 2, "a dead Neovim's lock doesn't stop saves")
h.assert_true((uv.hrtime() - started) / 1e9 < 1, "...or make them wait")

-- A lock held by one that's alive.
fs.lock_timeout = 200
vim.fn.writefile({ uv.os_getpid() .. " " .. uv.os_gethostname() }, lock)
h.write_file(file, "three")
h.assert_eq(#tl.current_timeline(file).commits, 2, "a live lock is respected")
h.assert_eq(vim.fn.readfile(file)[1], "three", "...the file itself is still saved")
h.assert_true(
  (notices[#notices] or ""):find("file itself is saved", 1, true),
  "...and the user is told history wasn't recorded"
)
vim.fn.delete(lock)

-- An error while holding the lock must not leave it held.
pcall(fs.with_lock, lock, function()
  error("boom")
end)
h.assert_true(not uv.fs_stat(lock), "an error releases the lock")

-- Killed halfway through appending to the log, before the index was saved.
h.write_file(file, "four")
local timeline = tl.current_timeline(file)
local log_file = ("%s/log/%s.jsonl"):format(store, timeline.id)
local f = assert(io.open(log_file, "a"))
f:write('{"seq":4,"hash":"abc')
f:close()
h.write_file(file, "five")
timeline = tl.current_timeline(file)
h.assert_eq(#timeline.commits, 4, "a torn log line doesn't swallow the next commit")

-- ...or after appending, so the log is ahead of the index.
f = assert(io.open(log_file, "a"))
local last = vim.deepcopy(timeline.commits[#timeline.commits])
last.seq = last.seq + 1
f:write(vim.json.encode(last) .. "\n")
f:close()
h.write_file(file, "six")
local seen, repeated = {}, false
for _, commit in ipairs(tl.current_timeline(file).commits) do
  repeated = repeated or seen[commit.seq]
  seen[commit.seq] = true
end
h.assert_true(not repeated, "a commit number is never used twice")

h.finish()
