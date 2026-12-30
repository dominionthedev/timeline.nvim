-- Several Neovims sharing one store must not lose each other's history.
vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
tl.setup({})

local dir = "/tmp/timeline-test-concurrency"
h.fresh_project(dir)

local WORKERS, SAVES = 6, 15

local worker = dir .. "/worker.lua"
vim.fn.writefile(
  vim.split(
    ([[
vim.opt.rtp:prepend(%q)
dofile(%q)
require("timeline").setup({})
local n = vim.env.TIMELINE_WORKER
local function save(name, i)
  vim.cmd("silent edit! " .. %q .. "/" .. name)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "worker " .. n .. " save " .. i })
  vim.cmd("silent write!")
end
for i = 1, %d do
  save("own" .. n .. ".txt", i)
  save("shared.txt", i)
end
vim.cmd("qa!")
]]):format(vim.fn.getcwd(), vim.fn.getcwd() .. "/tests/helpers.lua", dir, SAVES),
    "\n"
  ),
  worker
)

-- Not jobwait(): before Neovim 0.12 its timeout can run out far too early
-- when waiting for several jobs.
local function wait_all(exit_codes, count)
  vim.wait(20000, function()
    return vim.tbl_count(exit_codes) == count
  end, 10)
end

local exit_codes, output = {}, {}
local function collect(_, data)
  vim.list_extend(output, data)
end
for n = 1, WORKERS do
  vim.fn.jobstart(
    { vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile " .. worker, "-c", "cquit 1" },
    {
      env = { TIMELINE_WORKER = tostring(n) },
      on_stderr = collect,
      on_stdout = collect,
      on_exit = function(_, code)
        exit_codes[n] = code
      end,
    }
  )
end
wait_all(exit_codes, WORKERS)
for n = 1, WORKERS do
  h.assert_eq(exit_codes[n], 0, ("worker %d finished cleanly"):format(n))
end
h.assert_eq(vim.trim(table.concat(output, "\n")), "", "no worker reported an error")

for n = 1, WORKERS do
  local timeline = tl.current_timeline(("%s/own%d.txt"):format(dir, n))
  h.assert_eq(timeline and #timeline.commits, SAVES, ("every save of worker %d is kept"):format(n))
end

local shared = tl.current_timeline(dir .. "/shared.txt")
h.assert_eq(shared and #shared.commits, WORKERS * SAVES, "every save of the shared file is kept")
if shared then
  local chain = require("timeline.history").chain(shared.commits, shared.entry.branches.main.seq)
  h.assert_eq(#chain, WORKERS * SAVES, "...as one unbroken line of history")
end

-- Two projects opened for the first time at the same moment.
local paths = require("timeline.paths")
local registered_codes = {}
for n = 1, WORKERS do
  vim.fn.jobstart({
    vim.v.progpath,
    "--headless",
    "-u",
    "NONE",
    "-c",
    ("lua vim.opt.rtp:prepend(%q); dofile(%q); for i = 1, 10 do require('timeline.paths').store_dir('/tmp/tl-meta/%d/' .. i) end"):format(
      vim.fn.getcwd(),
      vim.fn.getcwd() .. "/tests/helpers.lua",
      n
    ),
    "-c",
    "qa!",
  }, {
    on_exit = function(_, code)
      registered_codes[n] = code
    end,
  })
end
wait_all(registered_codes, WORKERS)
local meta = h.read_json(paths.base_dir() .. "/meta.json")
local registered, dirnames, clashes = 0, {}, 0
for root, dirname in pairs(meta) do
  if root:match("^/tmp/tl%-meta/") then
    registered = registered + 1
  end
  clashes = clashes + (dirnames[dirname] and 1 or 0)
  dirnames[dirname] = true
end
h.assert_eq(registered, WORKERS * 10, "every project registered at once is remembered")
h.assert_eq(clashes, 0, "...each with a directory of its own")

-- Creating the same directories at the same moment. All workers wait for
-- a shared start time, since startup alone would spread them out.
local mkdir_codes = {}
vim.fn.delete("/tmp/tl-mkdir", "rf")
local start = os.time() + 1
for n = 1, WORKERS do
  vim.fn.jobstart({
    vim.v.progpath,
    "--headless",
    "-u",
    "NONE",
    "-c",
    ("lua vim.opt.rtp:prepend(%q); local fs = require('timeline.fs'); while os.time() < %d do end; for i = 1, 300 do fs.mkdir('/tmp/tl-mkdir/' .. i .. '/a/b/c') end"):format(
      vim.fn.getcwd(),
      start
    ),
    "-c",
    "lua if vim.v.errmsg ~= '' then vim.cmd('cquit 1') end",
    "-c",
    "qa!",
  }, {
    on_exit = function(_, code)
      mkdir_codes[n] = code
    end,
  })
end
wait_all(mkdir_codes, WORKERS)
for n = 1, WORKERS do
  h.assert_eq(mkdir_codes[n], 0, ("worker %d could create every directory"):format(n))
end
h.assert_eq(#vim.fn.glob("/tmp/tl-mkdir/*/a/b/c", true, true), 300, "...and they all exist")
vim.fn.delete("/tmp/tl-mkdir", "rf")

h.finish()
