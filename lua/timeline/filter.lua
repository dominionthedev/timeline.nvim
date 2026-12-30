-- filter.lua
--
-- Which files are kept out of history. Everything recorded is copied into
-- the store, so files whose whole point is being secret are ignored
-- unless asked for.
--
-- Patterns are globs, as in autocommands. One without a slash is matched
-- against the file name, one with a slash against the whole path. The
-- last match wins, and a leading `!` means "do record this", so
-- user patterns, which come after these, can add to them or undo them.

local M = {}

M.DEFAULTS = {
  -- Environment files, but not the templates that document them
  ".env",
  ".env.*",
  "*.env",
  ".envrc",
  "!.env.example",
  "!.env.sample",
  "!.env.template",
  -- Credentials
  ".netrc",
  "_netrc",
  ".pgpass",
  ".npmrc",
  ".pypirc",
  ".git-credentials",
  "credentials",
  "credentials.json",
  "*.tfvars",
  "*.tfstate",
  "*.tfstate.*",
  -- Keys and encrypted files, which plugins decrypt into the buffer
  "id_rsa",
  "id_dsa",
  "id_ecdsa",
  "id_ed25519",
  "*.pem",
  "*.key",
  "*.p12",
  "*.pfx",
  "*.kdbx",
  "*.gpg",
  "*.asc",
  "*.age",
  -- Where password managers put a secret while you edit it
  "/dev/shm/*",
  "*/pass.?*/?*.txt",
  -- Commit messages, rebase todo lists
  "*/.git/*",
}

---@param patterns string[]
---@return fun(path: string): string|nil  the pattern a path is ignored by, if any
function M.compile(patterns)
  local rules = {}
  for _, pattern in ipairs(patterns) do
    local negated = pattern:sub(1, 1) == "!"
    local glob = negated and pattern:sub(2) or pattern
    table.insert(rules, {
      pattern = pattern,
      negated = negated,
      whole_path = glob:find("/", 1, true) ~= nil,
      regex = vim.regex([[\C]] .. vim.fn.glob2regpat(glob)),
    })
  end

  return function(path)
    path = vim.fs.normalize(path)
    local name = path:match("[^/]*$")
    for i = #rules, 1, -1 do
      local rule = rules[i]
      if rule.regex:match_str(rule.whole_path and path or name) then
        return not rule.negated and rule.pattern or nil
      end
    end
    return nil
  end
end

return M
