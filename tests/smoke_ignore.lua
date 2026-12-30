vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
tl.setup({})

local dir = "/tmp/timeline-test-ignore"
h.fresh_project(dir)
local store = h.store_dir(dir)

local notices = {}
vim.notify = function(msg)
  table.insert(notices, msg)
end

local function save(name, content)
  vim.fn.mkdir(vim.fn.fnamemodify(dir .. "/" .. name, ":h"), "p")
  h.write_file(dir .. "/" .. name, content or ("content of " .. name))
  return tl.current_timeline(dir .. "/" .. name) ~= nil
end

for _, name in ipairs({
  ".env",
  ".env.production",
  "staging.env",
  "server.pem",
  "id_ed25519",
  ".git/COMMIT_EDITMSG",
  "sub dir/.netrc",
}) do
  h.assert_true(not save(name), name .. " is not recorded by default")
end
h.assert_eq(
  #vim.fn.glob(store .. "/objects/*/*", true, true),
  0,
  "no copy of their content reaches the store"
)
for _, name in ipairs({ "a.lua", ".env.example", "environment.ts", "keys.lua", ".gitignore" }) do
  h.assert_true(save(name), name .. " is recorded")
end
h.assert_eq(#notices, 0, "ignoring a file is silent")

-- Asking about an ignored file says why there's nothing to see.
vim.cmd("edit " .. dir .. "/.env")
vim.cmd("TimelineLog")
h.assert_true((notices[#notices] or ""):find("ignore", 1, true), "commands explain ignored files")

-- User patterns add to the defaults, and ! takes a file back out.
tl.setup({ ignore = { "*.log", "*/vendor/*", "!.netrc" } })
h.assert_true(not save("x.log"), "a pattern without a slash matches the file name")
h.assert_true(not save("vendor/deep/lib.lua"), "a pattern with a slash matches the whole path")
h.assert_true(save("vendored.lua"), "...and nothing that merely looks similar")
h.assert_true(not save("other/.env"), "the defaults still apply")
h.assert_true(save("sub dir/.netrc", "changed"), "! brings back a file the defaults ignore")
vim.o.ignorecase = true
h.assert_true(save("X.LOG"), "matching doesn't depend on 'ignorecase'")

-- Size limit.
notices = {}
tl.setup({ max_file_size = 100 })
h.assert_true(save("size.txt", ("x"):rep(50)), "a file under the limit is recorded")
save("size.txt", ("x"):rep(200))
save("size.txt", ("y"):rep(200))
h.assert_eq(#tl.current_timeline(dir .. "/size.txt").commits, 1, "one over the limit is not")
h.assert_eq(#notices, 1, "...and says so, once")
tl.setup({ max_file_size = false })
h.assert_true(save("big.txt", ("x"):rep(2 * 1024 * 1024)), "the limit can be turned off")

h.assert_true(not pcall(tl.setup, { ignore = "*.log" }), "a wrong type is rejected")

h.finish()
