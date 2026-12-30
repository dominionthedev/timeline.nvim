-- cleanup.lua
--
-- Removing history. The rest of the plugin only ever adds to a store;
-- everything that takes something out is here. No UI: init.lua asks for
-- confirmation before calling any of it.
--
-- The order is always: first make the index stop referring to something,
-- then delete it. If Neovim dies in between, that leaves files nobody
-- refers to, which the next cleanup collects, never the other way round.

local fs = require("timeline.fs")
local history = require("timeline.history")
local index = require("timeline.index")
local log = require("timeline.log")
local paths = require("timeline.paths")

local M = {}

---@class RecordedFile
---@field root string    store dir its history is in
---@field id string      timeline_id
---@field path string
---@field count integer  number of versions

--- Find recorded files by path, in every project. Includes logs the index
--- doesn't mention, which older versions could leave behind when two
--- Neovims saved at once: their content is still on disk.
---@param matches fun(path: string): any
---@return RecordedFile[]
function M.find(matches)
  local found = {}
  for _, root in ipairs(paths.all_store_dirs()) do
    local _, timelines = index.load(root)
    for _, id in ipairs(log.ids(root)) do
      if not timelines[id] then
        timelines[id] = {}
      end
    end
    for id, entry in pairs(timelines) do
      local commits = log.read(root, id)
      local path = entry.last_known_path or (commits[#commits] or {}).path
      if path and matches(path) then
        table.insert(found, { root = root, id = id, path = path, count = #commits })
      end
    end
  end
  table.sort(found, function(a, b)
    return a.path < b.path
  end)
  return found
end

--- Delete stored content that no commit or stash refers to.
---@param root string
---@return integer bytes freed
function M.collect(root)
  return index.exclusive(root, function()
    local used = {}
    local _, timelines = index.load(root)
    for _, entry in pairs(timelines) do
      for _, stash in ipairs(entry.stashes or {}) do
        used[stash.hash] = true
      end
      for _, tip in pairs(entry.branches) do
        used[tip.hash] = true
      end
    end
    for _, id in ipairs(log.ids(root)) do
      for _, commit in ipairs(log.read(root, id)) do
        used[commit.hash] = true
      end
    end

    local freed = 0
    for _, path in ipairs(fs.files(root .. "/objects")) do
      if not used[vim.fs.basename(path)] then
        freed = freed + fs.remove(path)
      end
    end
    return freed
  end)
end

--- Erase everything recorded for these files.
---@param files RecordedFile[] from find()
---@return integer bytes freed
function M.forget(files)
  local by_root = {}
  for _, file in ipairs(files) do
    by_root[file.root] = by_root[file.root] or {}
    by_root[file.root][file.id] = true
  end

  local freed = 0
  for root, ids in pairs(by_root) do
    index.update(root, function(file_paths, timelines)
      for path, id in pairs(file_paths) do
        if ids[id] then
          file_paths[path] = nil
        end
      end
      for id in pairs(ids) do
        timelines[id] = nil
      end
    end)
    for id in pairs(ids) do
      log.remove(root, id)
    end
    freed = freed + M.collect(root)
  end
  return freed
end

--- What to keep of one timeline: on every branch, the newest `count`
--- versions, or those made since `since`. Always at least the latest.
---@param entry TimelineEntry
---@param commits Commit[]
---@param keep { count: integer|nil, since: integer|nil }
---@return Commit[] kept
local function select_kept(entry, commits, keep)
  local kept = {}
  for _, tip in pairs(entry.branches) do
    local chain = history.chain(commits, tip.seq)
    local last = keep.count or 1
    if keep.since then
      for i, commit in ipairs(chain) do
        if commit.timestamp >= keep.since then
          last = i
        end
      end
    end
    for i = 1, math.min(last, #chain) do
      kept[chain[i].seq] = true
    end
  end
  return vim.tbl_filter(function(commit)
    return kept[commit.seq]
  end, commits)
end

--- Drop old versions of every file in a project. Stashes are kept: they
--- hold work that was never saved anywhere else.
---@param root string
---@param keep { count: integer|nil, since: integer|nil }
---@param dry_run boolean|nil only count
---@return { versions: integer, files: integer, freed: integer }
function M.prune(root, keep, dry_run)
  local result = { versions = 0, files = 0, freed = 0 }
  index.exclusive(root, function()
    local _, timelines = index.load(root)
    for id, entry in pairs(timelines) do
      local commits = log.read(root, id)
      local kept = select_kept(entry, commits, keep)
      -- None kept means the log doesn't have what the index says it
      -- should. Better to leave a damaged history than to finish it off.
      if #kept > 0 and #kept < #commits then
        result.versions = result.versions + #commits - #kept
        result.files = result.files + 1
        if not dry_run then
          log.write(root, id, kept)
        end
      end
    end
  end)
  if not dry_run then
    result.freed = M.collect(root)
  end
  return result
end

return M
