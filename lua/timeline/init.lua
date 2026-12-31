-- init.lua
--
-- Wires the pieces together:
--   BufFilePre/BufFilePost  -> unambiguous rename, no hash-scan needed
--   BufWritePost            -> correlation judgment + branch-aware commit
--   BufReadCmd (timeline://) -> read-only historical version, diffed
--
-- Design decisions this encodes (see project notes for the full reasoning):
--   * identity correlation is lazy, at write-time -- no filesystem watcher
--   * one commit per BufWritePost
--   * content-addressed storage, one store per project under
--     stdpath("state")/timeline (see timeline.paths for how a project's
--     store directory is resolved and disambiguated)
--   * branching = named tips, no merges (single-writer history)
--   * commit graph identity is a seq number, not content hash -- a
--     relink commit legitimately shares its parent's hash, so hash can't
--     double as graph identity (see history.lua)
--   * viewing a historical version (timeline://) never touches your
--     working buffer -- it opens a separate read-only split, diffed.
--     Checkout is the separate, riskier operation that loads a version
--     into your actual buffer.
--   * checkout never writes to disk on its own -- it only loads content
--     into the buffer; landing on a branch tip is a persisted decision,
--     landing on an interior commit is a transient "detached" state that
--     only becomes real history if you save, at which point you're
--     prompted to name a branch -- same "don't guess" principle as the
--     same-basename correlation prompt
--   * checkout refuses to clobber unsaved changes; forcing it stashes
--     the dirty content into the store first, never discards it silently
--   * hashing via vim.fn.sha256, no native dependency
--   * a deletion is discovered on the next related write, never witnessed

local store = require("timeline.store")
local index = require("timeline.index")
local cleanup = require("timeline.cleanup")
local correlate = require("timeline.correlate")
local log = require("timeline.log")
local paths = require("timeline.paths")
local viewer = require("timeline.viewer")

local filter = require("timeline.filter")

local M = {}

local DEFAULT_CONFIG = {
  -- Files to keep out of history, on top of filter.DEFAULTS.
  ignore = {},
  -- In bytes; larger files aren't recorded. false for no limit.
  max_file_size = 1024 * 1024,
}
M.config = vim.deepcopy(DEFAULT_CONFIG)

-- path -> the pattern it's ignored by, if any. Set by setup().
local ignored_by = filter.compile(filter.DEFAULTS)

-- bufnr -> true once told it's too big to record; once is enough.
local told_too_big = {}

-- Tracks in-flight renames: bufnr -> old absolute path, set on BufFilePre
-- and consumed on BufFilePost. Renames are resolved directly through this,
-- never through the hash-based correlation path, because Neovim hands us
-- the old and new names with zero ambiguity.
local pending_renames = {}

-- Tracks buffers currently viewing a non-tip commit via checkout().
-- bufnr -> { timeline_id, root, hash, seq }. Deliberately in-memory only
-- -- being "detached" is never persisted to index.json; it either
-- resolves into a real new branch on the next save, or is abandoned by
-- closing/editing the buffer away, in which case nothing was recorded.
local detached = {}

-- bufnr -> content hash that checkout() last loaded. Such a buffer is
-- 'modified', since it differs from the file, but until it's edited
-- there is no unsaved work in it: the store already has every byte.
local checked_out = {}

--- Tell listeners (the sidebar) that some timeline's history changed. An
--- event rather than a direct call because saves can finish much later,
--- once a branch-name or link prompt is answered.
local function announce_change()
  vim.api.nvim_exec_autocmds("User", { pattern = "TimelineChanged", modeline = false })
end

--- Change a project's index (see index.update), then tell listeners.
local function update_index(root, fn)
  local result = index.update(root, fn)
  if result ~= false then
    announce_change()
  end
  return result
end

local function resolve_root(file_path)
  return paths.store_dir(paths.project_root(file_path))
end
M.resolve_root = resolve_root

local function read_buffer_content(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return table.concat(lines, "\n")
end

local function set_buffer_content(bufnr, content)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(content, "\n"))
end

--- Does this buffer hold work that exists nowhere else?
---@param bufnr integer
---@return boolean
function M.has_unsaved_work(bufnr)
  if not vim.bo[bufnr].modified then
    return false
  end
  local hash = store.hash(read_buffer_content(bufnr))
  -- A checked-out version may have been pruned since.
  return hash ~= checked_out[bufnr]
    or not store.has(resolve_root(vim.api.nvim_buf_get_name(bufnr)), hash)
end

--- Put a stored version in the working buffer. Nothing is written to disk,
--- so unless the file already says the same, the buffer is left modified:
--- `:q` should warn that what's on screen hasn't been saved.
local function load_into_buffer(bufnr, content, hash)
  set_buffer_content(bufnr, content)
  checked_out[bufnr] = hash
  local ok, disk = pcall(vim.fn.readfile, vim.api.nvim_buf_get_name(bufnr))
  local on_disk = ok and table.concat(disk, "\n")
  if on_disk and vim.bo[bufnr].fileformat == "dos" then
    on_disk = (on_disk .. "\n"):gsub("\r\n", "\n"):sub(1, -2)
  end
  vim.bo[bufnr].modified = on_disk ~= content
end

--- Look up the timeline_id tracking a path, if any.
---@param root string
---@param file_path string
---@return string|nil id
---@return table<string,string>|nil paths
---@return table<string,TimelineEntry>|nil timelines
local function lookup_current(root, file_path)
  local file_paths, timelines = index.load(root)
  local id = index.lookup(file_paths, file_path)
  if not id then
    return nil, file_paths, timelines
  end
  return id, file_paths, timelines
end

--- Resolve a file down to {root, id, paths, timelines, entry, commits},
--- or nil if untracked. Defaults to the current buffer, but accepts an
--- explicit path -- sidebar.lua needs this because it resolves the
--- *tracked* file's timeline while keyboard focus is in the sidebar's
--- own window, where "the current buffer" would be the sidebar itself.
---@param file_path string|nil
---@return table|nil
function M.current_timeline(file_path)
  file_path = file_path or vim.api.nvim_buf_get_name(0)
  if file_path == "" then
    return nil
  end
  local root = resolve_root(file_path)
  local id, file_paths, timelines = lookup_current(root, file_path)
  if not id then
    return nil
  end
  return {
    root = root,
    id = id,
    paths = file_paths,
    timelines = timelines,
    entry = timelines[id],
    commits = log.read(root, id),
  }
end

--- Why there's no history to show for a file.
---@param file_path string|nil defaults to the current buffer
---@return string
function M.no_history_reason(file_path)
  file_path = file_path or vim.api.nvim_buf_get_name(0)
  local pattern = file_path ~= "" and ignored_by(file_path)
  if pattern then
    return ("not recorded: matches ignore pattern %q"):format(pattern)
  end
  return "no history for this file yet"
end

local function notify_no_history()
  vim.notify("timeline.nvim: " .. M.no_history_reason(), vim.log.levels.INFO)
end

--- Write a commit and make it the branch's tip. Only call this from inside
--- update_index().
local function append_commit(root, entry, id, branch, parent, file_path, content, hash)
  local seq = index.next_seq(entry, log.last_seq(root, id))
  store.put(root, content)
  log.append(root, id, {
    seq = seq,
    hash = hash,
    path = file_path,
    branch = branch,
    parent = parent,
    timestamp = os.time(),
  })
  index.set_branch_head(entry, branch, hash, seq)
  entry.last_hash = hash
end

--- Every ordinary save becomes a commit here, regardless of how the
--- caller arrived at `id` (already-tracked path, exact-hash relink, or a
--- freshly created timeline).
---@param root string
---@param timelines table<string, TimelineEntry>
---@param id string
---@param file_path string
---@param content string
---@param hash string
---@param is_relink boolean|nil  -- true for the recreation event itself
---   (exact-hash-match or a chosen "Link"): the tip hash is unchanged by
---   definition (that's why it matched), but the path is not, so this
---   must still be recorded even though content didn't move.
---@return boolean committed
local function commit_to_timeline(root, timelines, id, file_path, content, hash, is_relink)
  local entry = timelines[id]
  local branch = index.current_branch(entry)
  local tip = index.branch_head(entry, branch)

  if not is_relink and tip and tip.hash == hash then
    -- True no-op save: same path, same content as the current tip.
    return false
  end

  append_commit(root, entry, id, branch, tip and tip.seq, file_path, content, hash)
  return true
end

--- Resolve a detached checkout into real history: prompt for a branch
--- name, create it at the detached commit, then commit the buffer's
--- current content on top of it.
local function commit_detached(bufnr, file_path, content, hash)
  local d = detached[bufnr]
  vim.ui.input({
    prompt = ("timeline.nvim: you're editing from an old commit (%s). Name a new branch to save this as: "):format(
      d.hash:sub(1, 10)
    ),
  }, function(name)
    if not name or name == "" then
      vim.notify("timeline.nvim: save cancelled -- no branch name given", vim.log.levels.WARN)
      return
    end

    local created = update_index(d.root, function(_, timelines)
      local entry = timelines[d.timeline_id]
      if not index.create_branch(entry, name, d.hash, d.seq) then
        return false
      end
      -- Unchanged content needs no commit of its own, unless the version
      -- it came from has been pruned since.
      if hash ~= d.hash or not log.find(d.root, d.timeline_id, tostring(d.seq)) then
        append_commit(d.root, entry, d.timeline_id, name, d.seq, file_path, content, hash)
      end
      return true
    end)
    if not created then
      vim.notify(
        ("timeline.nvim: not recorded -- branch %q already exists. Save again to pick another name"):format(
          name
        ),
        vim.log.levels.WARN
      )
      return
    end

    detached[bufnr] = nil
    vim.notify(("timeline.nvim: saved to new branch %q"):format(name))
  end)
end

--- Handle a save: the core write-hook described in the design.
local function on_write(bufnr)
  local file_path = vim.api.nvim_buf_get_name(bufnr)
  if file_path == "" then
    return
  end

  if ignored_by(file_path) then
    return
  end
  local limit = M.config.max_file_size
  local size = vim.api.nvim_buf_get_offset(bufnr, vim.api.nvim_buf_line_count(bufnr))
  if limit and size > limit then
    if not told_too_big[bufnr] then
      told_too_big[bufnr] = true
      vim.notify(
        ("timeline.nvim: not recording %s: larger than max_file_size (%d bytes)"):format(
          vim.fn.fnamemodify(file_path, ":t"),
          limit
        ),
        vim.log.levels.WARN
      )
    end
    return
  end

  local content = read_buffer_content(bufnr)
  local root = resolve_root(file_path)
  local hash = store.hash(content)

  local d = detached[bufnr]
  if d and not select(2, index.load(d.root))[d.timeline_id] then
    -- Its history was erased, so there's nothing to branch off.
    detached[bufnr] = nil
  end
  if detached[bufnr] then
    commit_detached(bufnr, file_path, content, hash)
    return
  end

  local candidate
  update_index(root, function(file_paths, timelines)
    local id = index.lookup(file_paths, file_path)
    if id then
      return commit_to_timeline(root, timelines, id, file_path, content, hash)
    end

    local decision = correlate.decide(timelines, file_path, hash)
    if decision.kind == "candidate" then
      candidate = {
        id = decision.timeline_id,
        old_path = timelines[decision.timeline_id].last_known_path,
      }
      return false
    end

    local relinked = decision.kind == "exact_match"
    if relinked then
      id = decision.timeline_id
      index.relink(file_paths, timelines, id, file_path, hash)
    else
      id = index.create(file_paths, timelines, file_path, hash)
    end
    return commit_to_timeline(root, timelines, id, file_path, content, hash, relinked)
  end)

  if not candidate then
    return
  end
  vim.ui.select({ "Link", "Start new" }, {
    prompt = ("timeline.nvim: %s looks like it might continue %s (deleted earlier). Link them?"):format(
      vim.fn.fnamemodify(file_path, ":t"),
      candidate.old_path
    ),
  }, function(choice)
    update_index(root, function(file_paths, timelines)
      -- Another Neovim may have saved this file while the prompt was open.
      local id = index.lookup(file_paths, file_path)
      local link = not id and choice == "Link"
      if link then
        id = candidate.id
        index.relink(file_paths, timelines, id, file_path, hash)
      elseif not id then
        id = index.create(file_paths, timelines, file_path, hash)
      end
      return commit_to_timeline(root, timelines, id, file_path, content, hash, link)
    end)
  end)
end

--- Handle an unambiguous rename: Neovim tells us the old and new name
--- directly, so this bypasses correlate.lua entirely.
local function on_rename(bufnr, old_path)
  local new_path = vim.api.nvim_buf_get_name(bufnr)
  if old_path == "" or new_path == "" or old_path == new_path then
    return
  end

  update_index(resolve_root(old_path), function(file_paths, timelines)
    local id = index.lookup(file_paths, old_path)
    if not id then
      return false
    end
    index.relink(file_paths, timelines, id, new_path, timelines[id].last_hash)
    return true
  end)
end

--- Resolve a ref (branch name, seq, or hash prefix) against a timeline.
---@return Commit|nil commit
---@return string|nil err
---@return string|nil branch_name  set if ref was resolved as a branch name
local function resolve_ref(root, id, entry, ref)
  local tip = index.branch_head(entry, ref)
  if tip then
    local commit = log.find(root, id, tostring(tip.seq))
    return commit, nil, ref
  end

  local commit, err = log.find(root, id, ref)
  if err then
    return nil, err, nil
  end
  if not commit then
    return nil, ("no branch or commit matching %q"):format(ref), nil
  end
  return commit, nil, nil
end

--- :TimelineCheckout {branch-name|commit-ref}. Also called by
--- sidebar.lua for its checkout action.
---@param ref string
---@param force boolean|nil  bypass the unsaved-changes guard, stashing first
---@return boolean ok
function M.checkout(ref, force)
  local file_path = vim.api.nvim_buf_get_name(0)
  if file_path == "" then
    vim.notify("timeline.nvim: buffer has no file", vim.log.levels.WARN)
    return false
  end

  local root = resolve_root(file_path)
  local id, _, timelines = lookup_current(root, file_path)
  if not id then
    notify_no_history()
    return false
  end
  local entry = timelines[id]

  local commit, err, branch_name = resolve_ref(root, id, entry, ref)
  if err then
    vim.notify("timeline.nvim: " .. err, vim.log.levels.ERROR)
    return false
  end

  -- Does this commit happen to be some branch's tip, just addressed by
  -- seq/hash instead of by name? Then it's really a branch checkout.
  -- Prefer the current branch: a fresh branch shares its parent's tip.
  if not branch_name then
    local current = index.current_branch(entry)
    for name, branch_tip in pairs(entry.branches) do
      if branch_tip.seq == commit.seq and (not branch_name or name == current) then
        branch_name = name
      end
    end
  end

  -- Safety guard: never silently clobber unsaved edits. This is checked
  -- here, after resolving the ref (so a bad ref fails before we even ask
  -- about unsaved changes) but before anything about the buffer changes.
  local bufnr = vim.api.nvim_get_current_buf()
  local dirty_content = M.has_unsaved_work(bufnr) and read_buffer_content(bufnr)
  if dirty_content and not force then
    vim.notify(
      "timeline.nvim: buffer has unsaved changes -- save first, or force checkout (stashes your changes instead of losing them)",
      vim.log.levels.WARN
    )
    return false
  end

  local content = store.get(root, commit.hash)
  if not content then
    vim.notify(
      "timeline.nvim: commit content missing from store (corrupt store?)",
      vim.log.levels.ERROR
    )
    return false
  end

  if dirty_content or branch_name then
    update_index(root, function(_, timelines)
      local fresh = timelines[id]
      if dirty_content then
        local based_on = detached[bufnr] and detached[bufnr].seq
          or (index.branch_head(fresh, index.current_branch(fresh)) or {}).seq
        index.add_stash(fresh, store.put(root, dirty_content), based_on, file_path)
      end
      if branch_name then
        index.switch_branch(fresh, branch_name)
      end
    end)
  end
  if dirty_content then
    vim.notify(
      "timeline.nvim: stashed unsaved changes (see :TimelineStashes) before checkout",
      vim.log.levels.WARN
    )
  end

  load_into_buffer(bufnr, content, commit.hash)
  if branch_name then
    detached[bufnr] = nil
    vim.notify(("timeline.nvim: switched to branch %q"):format(branch_name))
    return true
  end

  detached[bufnr] = { timeline_id = id, root = root, hash = commit.hash, seq = commit.seq }
  vim.notify(
    ("timeline.nvim: viewing commit #%d %s (not a branch tip) -- saving will prompt for a new branch name"):format(
      commit.seq,
      commit.hash:sub(1, 10)
    )
  )
  return true
end

local function build_timeline_url(root, id, seq)
  return ("timeline://%s/%s/%d"):format(root, id, seq)
end

local function build_stash_url(root, id, n)
  return ("timeline://%s/%s/stash/%d"):format(root, id, n)
end

local function parse_timeline_url(name)
  local root, id, n = name:match("^timeline://(.+)/([^/]+)/stash/(%d+)$")
  if root then
    return root, id, nil, tonumber(n)
  end
  local seq
  root, id, seq = name:match("^timeline://(.+)/([^/]+)/(%d+)$")
  if root then
    return root, id, tonumber(seq), nil
  end
  return nil
end

local function describe_version(commit)
  return ("#%d  %s  %s"):format(
    commit.seq,
    os.date("%Y-%m-%d %H:%M", commit.timestamp),
    commit.hash:sub(1, 8)
  )
end

--- :TimelineShow {ref} -- open a read-only diffed view of a commit or
--- branch tip WITHOUT touching the current buffer. This is the safe
--- counterpart to checkout(): looking vs. loading.
---@param ref string
function M.view(ref)
  viewer.leave()
  local timeline = M.current_timeline()
  if not timeline then
    notify_no_history()
    return
  end

  local commit, err = resolve_ref(timeline.root, timeline.id, timeline.entry, ref)
  if err then
    vim.notify("timeline.nvim: " .. err, vim.log.levels.ERROR)
    return
  end

  if not store.has(timeline.root, commit.hash) then
    vim.notify(
      "timeline.nvim: commit content missing from store (corrupt store?)",
      vim.log.levels.ERROR
    )
    return
  end

  viewer.open(build_timeline_url(timeline.root, timeline.id, commit.seq), describe_version(commit))
end

--- :TimelineDiff {ref} -- what a version changed: a read-only diff of it
--- against the version before it. Your file isn't involved.
---@param ref string
function M.diff(ref)
  viewer.leave()
  local timeline = M.current_timeline()
  if not timeline then
    notify_no_history()
    return
  end

  local commit, err = resolve_ref(timeline.root, timeline.id, timeline.entry, ref)
  if err then
    vim.notify("timeline.nvim: " .. err, vim.log.levels.ERROR)
    return
  end
  if not commit.parent then
    vim.notify(("timeline.nvim: #%d is the first version"):format(commit.seq))
    return
  end
  local parent = log.find(timeline.root, timeline.id, tostring(commit.parent))
  if not parent then
    vim.notify(("timeline.nvim: the version before #%d was pruned"):format(commit.seq))
    return
  end
  if parent.hash == commit.hash then
    vim.notify(("timeline.nvim: #%d has the same content as #%d"):format(commit.seq, parent.seq))
    return
  end

  viewer.open(
    build_timeline_url(timeline.root, timeline.id, parent.seq),
    describe_version(parent),
    {
      url = build_timeline_url(timeline.root, timeline.id, commit.seq),
      title = describe_version(commit),
    }
  )
end

--- View a stash entry (1-based index, newest-first as listed by
--- :TimelineStashes) as a read-only diff, the same way a commit is
--- viewed -- recovering from a stash should be exactly as easy as
--- looking at any other historical version.
---@param n integer
function M.view_stash(n)
  viewer.leave()
  local timeline = M.current_timeline()
  if not timeline then
    notify_no_history()
    return
  end
  local stashes = index.list_stashes(timeline.entry)
  local stash = stashes[n]
  if not stash then
    vim.notify(("timeline.nvim: no stash #%d"):format(n), vim.log.levels.WARN)
    return
  end
  if not store.has(timeline.root, stash.hash) then
    vim.notify(
      "timeline.nvim: stash content missing from store (corrupt store?)",
      vim.log.levels.ERROR
    )
    return
  end
  local url = build_stash_url(timeline.root, timeline.id, n)
  viewer.open(url, ("stash #%d  %s"):format(n, os.date("%Y-%m-%d %H:%M", stash.timestamp)))
end

--- Create a branch and switch to it.
---@param name string
---@param commit Commit|nil where it starts; defaults to the current tip
---@return boolean ok
---@return string|nil err
local function branch_at(name, commit)
  local timeline = M.current_timeline()
  if not timeline then
    return false, M.no_history_reason()
  end
  local err
  update_index(timeline.root, function(_, timelines)
    local entry = timelines[timeline.id]
    local from = commit or index.branch_head(entry, index.current_branch(entry))
    if not from then
      err = "current branch has no commits yet -- save first"
    elseif not log.find(timeline.root, timeline.id, tostring(from.seq)) then
      err = ("version #%d no longer exists"):format(from.seq)
    elseif not index.create_branch(entry, name, from.hash, from.seq) then
      err = ("branch %q already exists"):format(name)
    end
    return err == nil
  end)
  return err == nil, err
end

--- :TimelineBranch {name} -- create a branch at the current tip and
--- switch to it.
---@param name string
function M.create_branch(name)
  local ok, err = branch_at(name)
  if not ok then
    vim.notify("timeline.nvim: " .. err, vim.log.levels.WARN)
    return
  end
  vim.notify(("timeline.nvim: created and switched to branch %q"):format(name))
end

--- Branch off an arbitrary commit (not necessarily the current tip).
--- What the sidebar's "branch from here" action calls.
---@param commit Commit
---@param name string
---@return boolean ok
---@return string|nil err
function M.branch_from_commit(commit, name)
  return branch_at(name, commit)
end

--- :TimelineBranches -- list branches for the current file's timeline.
function M.list_branches()
  local timeline = M.current_timeline()
  if not timeline then
    notify_no_history()
    return
  end

  local current = index.current_branch(timeline.entry)
  local lines = {}
  for name, tip in pairs(timeline.entry.branches) do
    table.insert(
      lines,
      ("  %s %s  #%d %s"):format(name == current and "*" or " ", name, tip.seq, tip.hash:sub(1, 10))
    )
  end
  table.sort(lines)
  vim.notify(table.concat(lines, "\n"))
end

--- :TimelineStashes -- list stashed unsaved-change snapshots created by
--- forced checkouts (see the safety guard in checkout() above).
function M.list_stashes()
  local timeline = M.current_timeline()
  if not timeline then
    notify_no_history()
    return
  end
  local stashes = index.list_stashes(timeline.entry)
  if #stashes == 0 then
    vim.notify("timeline.nvim: no stashes for this file")
    return
  end
  local lines = {}
  for i, stash in ipairs(stashes) do
    table.insert(
      lines,
      ("  #%d  %s  %s  (based on #%s)"):format(
        i,
        os.date("%Y-%m-%d %H:%M:%S", stash.timestamp),
        stash.hash:sub(1, 10),
        stash.based_on and tostring(stash.based_on) or "?"
      )
    )
  end
  vim.notify(table.concat(lines, "\n"))
end

--- Ask before deleting, unless told not to.
local function confirm_delete(prompt, skip, fn)
  if skip then
    fn()
    return
  end
  -- Cancel first: pickers preselect the first item, and a stray <CR>
  -- shouldn't delete anything. Prompts are short because pickers show them
  -- as a window title and cut off what doesn't fit.
  local delete = "Delete permanently"
  vim.ui.select({ "Cancel", delete }, { prompt = prompt }, function(choice)
    if choice == delete then
      fn()
    end
  end)
end

local function plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

local function format_size(bytes)
  if bytes < 1024 then
    return plural(bytes, "byte")
  end
  if bytes < 1024 * 1024 then
    return ("%.1f KiB"):format(bytes / 1024)
  end
  return ("%.1f MiB"):format(bytes / 1024 / 1024)
end

local function forget(files)
  -- The viewer may be showing one of the versions about to go.
  viewer.close()
  local freed = cleanup.forget(files)
  announce_change()
  return format_size(freed)
end

--- :TimelineForget[!] [path] -- erase everything recorded for a file. The
--- file itself isn't touched.
---@param path string|nil defaults to the current buffer's file
---@param force boolean|nil don't ask
function M.forget(path, force)
  if path and path ~= "" then
    path = vim.fn.fnamemodify(path, ":p")
  else
    viewer.leave()
    path = vim.api.nvim_buf_get_name(0)
  end
  local files = cleanup.find(function(recorded)
    return recorded == path
  end)
  if #files == 0 then
    vim.notify("timeline.nvim: no history for " .. (path ~= "" and path or "this buffer"))
    return
  end

  local versions = 0
  for _, file in ipairs(files) do
    versions = versions + file.count
  end
  local name = vim.fn.fnamemodify(path, ":~:.")
  confirm_delete(
    ("Erase %s (%s) from history?"):format(
      vim.fn.fnamemodify(path, ":t"),
      plural(versions, "version")
    ),
    force,
    function()
      local freed = forget(files)
      vim.notify(
        ("timeline.nvim: erased the history of %s, freed %s.%s"):format(
          name,
          freed,
          ignored_by(path) and "" or " New saves are still recorded: see `ignore` to stop that"
        )
      )
    end
  )
end

--- :TimelineForgetIgnored[!] -- erase everything recorded, in any project,
--- for files that are ignored now but weren't when they were saved.
---@param force boolean|nil don't ask
function M.forget_ignored(force)
  local files = cleanup.find(ignored_by)
  if #files == 0 then
    vim.notify("timeline.nvim: nothing to forget -- no ignored file has history")
    return
  end

  local lines = { "timeline.nvim: ignored files that have history:" }
  for _, file in ipairs(files) do
    table.insert(lines, ("  %s  (%s)"):format(file.path, plural(file.count, "version")))
  end
  vim.notify(table.concat(lines, "\n"))
  confirm_delete(
    ("Erase %s from history?"):format(plural(#files, "ignored file")),
    force,
    function()
      local freed = forget(files)
      vim.notify(
        ("timeline.nvim: erased the history of %s, freed %s"):format(
          plural(#files, "ignored file"),
          freed
        )
      )
    end
  )
end

--- :TimelinePrune[!] {count}|{days}d -- drop old versions of every file in
--- the current project.
---@param limit string
---@param force boolean|nil don't ask
function M.prune(limit, force)
  local count, unit = limit:match("^(%d+)(d?)$")
  count = tonumber(count)
  if not count or count < 1 then
    vim.notify(
      "timeline.nvim: expected how many versions to keep (20) or for how long (30d)",
      vim.log.levels.ERROR
    )
    return
  end
  local keep = unit == "d" and { since = os.time() - count * 24 * 60 * 60 } or { count = count }

  viewer.leave()
  local file_path = vim.api.nvim_buf_get_name(0)
  local project =
    paths.project_root(file_path ~= "" and file_path or vim.fn.getcwd() .. "/any file")
  local root = paths.store_dir(project)
  local plan = cleanup.prune(root, keep, true)
  if plan.versions == 0 then
    vim.notify("timeline.nvim: nothing to prune in " .. vim.fn.fnamemodify(project, ":~"))
    return
  end

  confirm_delete(
    ("Delete %s of %s in %s?"):format(
      plural(plan.versions, "old version"),
      plural(plan.files, "file"),
      vim.fn.fnamemodify(project, ":t")
    ),
    force,
    function()
      viewer.close()
      local done = cleanup.prune(root, keep)
      announce_change()
      vim.notify(
        ("timeline.nvim: deleted %s, freed %s"):format(
          plural(done.versions, "old version"),
          format_size(done.freed)
        )
      )
    end
  )
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", DEFAULT_CONFIG, opts or {})
  if type(M.config.ignore) ~= "table" then
    error("timeline.nvim: `ignore` must be a list of patterns")
  end
  if M.config.max_file_size and type(M.config.max_file_size) ~= "number" then
    error("timeline.nvim: `max_file_size` must be a number of bytes, or false")
  end
  ignored_by = filter.compile(vim.list_extend(vim.deepcopy(filter.DEFAULTS), M.config.ignore))
  told_too_big = {}

  -- Stores made by older versions were readable by other users.
  vim.loop.fs_chmod(paths.base_dir(), 448) -- 0700

  local group = vim.api.nvim_create_augroup("Timeline", { clear = true })

  vim.api.nvim_create_autocmd("BufFilePre", {
    group = group,
    callback = function(args)
      pending_renames[args.buf] = vim.api.nvim_buf_get_name(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd("BufFilePost", {
    group = group,
    callback = function(args)
      local old_path = pending_renames[args.buf]
      pending_renames[args.buf] = nil

      -- :saveas creates a shadow buffer that retains the *old* name so
      -- it still has a buffer identity after the visible buffer moves
      -- to the new name. That shadow buffer fires its own
      -- BufFilePre/Post pair, which looks like a second, reverse rename
      -- if handled naively. Only the buffer that is actually current
      -- performed a rename a person asked for.
      if old_path and args.buf == vim.api.nvim_get_current_buf() then
        on_rename(args.buf, old_path)
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(args)
      -- `:w otherfile` fires this too, with the current buffer but the
      -- other file's name. That isn't a save of this file.
      if args.match == vim.api.nvim_buf_get_name(args.buf) then
        -- The file is on disk by now. Trouble with its history shouldn't
        -- look like the save failed.
        local ok, err = pcall(on_write, args.buf)
        if not ok then
          vim.notify(
            ("timeline.nvim: this save wasn't added to history (the file itself is saved): %s"):format(
              err
            ),
            vim.log.levels.ERROR
          )
        end
      end
    end,
  })

  -- BufReadPost: `:e!` reloads the file from disk, which abandons a
  -- detached checkout just as surely as closing the buffer does.
  vim.api.nvim_create_autocmd({ "BufDelete", "BufReadPost" }, {
    group = group,
    callback = function(args)
      detached[args.buf] = nil
      checked_out[args.buf] = nil
      told_too_big[args.buf] = nil
    end,
  })

  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = "timeline://*",
    callback = function(args)
      local root, id, seq, stash_n = parse_timeline_url(args.match)
      if not root then
        vim.api.nvim_buf_set_lines(
          args.buf,
          0,
          -1,
          false,
          { "timeline.nvim: malformed timeline:// url" }
        )
        return
      end

      local content, filetype_hint
      if stash_n then
        local _, timelines = index.load(root)
        local entry = timelines[id]
        local stash = entry and index.list_stashes(entry)[stash_n]
        content = stash and store.get(root, stash.hash)
        filetype_hint = stash and vim.filetype.match({ filename = stash.path })
      else
        local commit = log.find(root, id, tostring(seq))
        content = commit and store.get(root, commit.hash)
        filetype_hint = commit and vim.filetype.match({ filename = commit.path })
      end

      vim.bo[args.buf].modifiable = true
      vim.bo[args.buf].readonly = false
      if content then
        set_buffer_content(args.buf, content)
      else
        set_buffer_content(args.buf, "timeline.nvim: content not found (corrupt store?)")
      end
      vim.bo[args.buf].buftype = "nofile"
      vim.bo[args.buf].swapfile = false
      -- Wiped, not hidden: stash urls are positional, so a kept buffer
      -- could show the wrong stash once a newer one is added.
      vim.bo[args.buf].bufhidden = "wipe"
      vim.bo[args.buf].modifiable = false
      vim.bo[args.buf].readonly = true
      if filetype_hint then
        vim.bo[args.buf].filetype = filetype_hint
      end
    end,
  })

  vim.api.nvim_create_user_command("TimelineLog", function()
    local timeline = M.current_timeline()
    if not timeline then
      notify_no_history()
      return
    end

    local lines = { ("timeline: %s (%d commits)"):format(timeline.id, #timeline.commits) }
    for _, commit in ipairs(timeline.commits) do
      table.insert(
        lines,
        ("  #%d %s  %s  [%s]"):format(
          commit.seq,
          os.date("%Y-%m-%d %H:%M:%S", commit.timestamp),
          commit.hash:sub(1, 10),
          commit.branch
        )
      )
    end
    vim.notify(table.concat(lines, "\n"))
  end, {})

  vim.api.nvim_create_user_command("TimelineCheckout", function(cmd_opts)
    M.checkout(cmd_opts.args, cmd_opts.bang)
  end, { nargs = 1, bang = true })

  vim.api.nvim_create_user_command("TimelineShow", function(cmd_opts)
    M.view(cmd_opts.args)
  end, { nargs = 1 })

  vim.api.nvim_create_user_command("TimelineDiff", function(cmd_opts)
    M.diff(cmd_opts.args)
  end, { nargs = 1 })

  vim.api.nvim_create_user_command("TimelineBranch", function(cmd_opts)
    M.create_branch(cmd_opts.args)
  end, { nargs = 1 })

  vim.api.nvim_create_user_command("TimelineBranches", function()
    M.list_branches()
  end, {})

  vim.api.nvim_create_user_command("TimelineStashes", function()
    M.list_stashes()
  end, {})

  vim.api.nvim_create_user_command("TimelineStashShow", function(cmd_opts)
    M.view_stash(tonumber(cmd_opts.args))
  end, { nargs = 1 })

  vim.api.nvim_create_user_command("TimelineForget", function(cmd_opts)
    M.forget(cmd_opts.args, cmd_opts.bang)
  end, { nargs = "?", bang = true, complete = "file" })

  vim.api.nvim_create_user_command("TimelineForgetIgnored", function(cmd_opts)
    M.forget_ignored(cmd_opts.bang)
  end, { bang = true })

  vim.api.nvim_create_user_command("TimelinePrune", function(cmd_opts)
    M.prune(cmd_opts.args, cmd_opts.bang)
  end, { nargs = 1, bang = true })

  vim.api.nvim_create_user_command("TimelineView", function()
    require("timeline.sidebar").toggle()
  end, {})
end

return M
