-- paths.lua
--
-- Where a project's store lives on disk. Stores are NOT scattered one
-- per project directory (that was v1's approach) -- they all live under
-- a single Neovim-managed location, one subdirectory per project:
--
--   <stdpath("state")>/timeline/
--     meta.json              real_project_root -> dirname
--     <dirname>/
--       index.json
--       objects/<xx>/<hash>
--       log/<timeline_id>.jsonl
--
-- meta.json exists because two different projects can share a basename
-- ("~/work/api" and "~/side-projects/api" are both just "api") -- the
-- dirname on disk gets disambiguated when that happens, but meta.json
-- always knows which real path a given dirname actually belongs to, so
-- resolution is stable across sessions without ever renaming a dirname
-- once it's chosen.

local fs = require("timeline.fs")

local M = {}

--- The one place every store lives, regardless of project.
---@return string
function M.base_dir()
  return vim.fn.stdpath("state") .. "/timeline"
end

local function meta_path()
  return M.base_dir() .. "/meta.json"
end

local function load_meta()
  local path = meta_path()
  local raw = fs.read(path)
  if not raw then
    return {}
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    error("timeline.nvim: meta.json is corrupt at " .. path)
  end
  return decoded
end

--- Find the project root for a file: walk up looking for `.git`, falling
--- back to the file's own directory. Resolved to its real path
--- (symlinks followed) before use, so the same physical project opened
--- two different ways (direct vs. through a symlink) always maps to one
--- store, not two.
---@param file_path string absolute path to the file being tracked
---@return string real_project_root
function M.project_root(file_path)
  local dir = vim.fn.fnamemodify(file_path, ":h")
  local git_dir = vim.fs.find(".git", { path = dir, upward = true })[1]
  local root = git_dir and vim.fn.fnamemodify(git_dir, ":h") or dir
  return vim.loop.fs_realpath(root) or root
end

--- Choose a directory name for a project that has none yet.
local function choose_dirname(meta, real_project_root)
  local basename = vim.fn.fnamemodify(real_project_root, ":t")
  for _, taken in pairs(meta) do
    if taken == basename then
      -- Short hash of the real path keeps the disambiguated name stable
      -- and deterministic across sessions, without needing meta.json to
      -- already have this project in it.
      return basename .. "-" .. vim.fn.sha256(real_project_root):sub(1, 8)
    end
  end
  return basename
end

--- Resolve (creating if needed) the store directory for a project root,
--- disambiguating against meta.json if another, different project
--- already claimed the same basename.
---@param real_project_root string  must already be resolved via project_root()
---@return string store_dir  absolute path, e.g. ".../timeline/myproject"
function M.store_dir(real_project_root)
  -- Already registered -- use its existing dirname even if a same-named
  -- newcomer shows up later; the first claimant keeps the plain name.
  -- Entries never change, so this needs no lock.
  local dirname = load_meta()[real_project_root]

  if not dirname then
    fs.mkdir(M.base_dir())
    dirname = fs.with_lock(M.base_dir() .. "/meta.lock", function()
      -- Again: another Neovim may have registered something meanwhile.
      local meta = load_meta()
      if not meta[real_project_root] then
        meta[real_project_root] = choose_dirname(meta, real_project_root)
        fs.write(meta_path(), vim.json.encode(meta))
      end
      return meta[real_project_root]
    end)
  end

  return M.base_dir() .. "/" .. dirname
end

--- The store directory of every project there is history for.
---@return string[]
function M.all_store_dirs()
  local dirs = {}
  for _, dirname in pairs(load_meta()) do
    table.insert(dirs, M.base_dir() .. "/" .. dirname)
  end
  return dirs
end

return M
