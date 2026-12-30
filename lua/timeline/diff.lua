-- diff.lua
--
-- Wraps Neovim's built-in diff (libxdiff under the hood) so the UI
-- module doesn't need to know how a diff gets computed, and so the
-- formatting logic can be tested without touching nui or any window.

local M = {}

-- vim.diff was renamed vim.text.diff in Neovim 0.12, which deprecates the
-- old name; older versions only have the old one.
local vim_diff = vim.text and vim.text.diff or vim.diff

--- Unified diff between two versions of a file's content. Handles the
--- root-commit case (no parent) by treating it as a diff against empty
--- content, so the whole file shows as additions -- consistent with how
--- `git show` renders a repo's first commit.
---@param old_content string|nil  nil for the root commit (no parent)
---@param new_content string
---@return string unified_diff
function M.unified(old_content, new_content)
  local result = vim_diff(old_content or "", new_content, {
    result_type = "unified",
    ctxlen = 3,
  })
  -- The diff is "" when the inputs are identical -- surface that
  -- explicitly rather than showing a blank preview pane that looks broken.
  if result == "" then
    return "(no changes)"
  end
  return result
end

--- How many lines changed between two versions. A nil old_content is the
--- root commit, as in unified().
---@param old_content string|nil
---@param new_content string
---@return integer added
---@return integer removed
function M.stat(old_content, new_content)
  -- Contents are joined buffer lines with no final newline. Without one,
  -- appending a line would also count the previous last line as changed.
  local old = old_content and old_content .. "\n" or ""
  local added, removed = 0, 0
  for _, hunk in ipairs(vim_diff(old, new_content .. "\n", { result_type = "indices" })) do
    removed = removed + hunk[2]
    added = added + hunk[4]
  end
  return added, removed
end

return M
