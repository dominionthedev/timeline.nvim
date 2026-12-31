-- fs.lua
--
-- File access for the store. Several Neovims share one store, and any of
-- them can die at any moment, so:
--   * files are replaced atomically (write a temp file, rename it over),
--     so a reader sees the old content or the new, never half of either
--   * load-change-save cycles happen while holding a lock
--   * everything is private to the user: history can include content from
--     files nobody else is allowed to read

local uv = vim.uv or vim.loop

local M = {}

local PRIVATE_FILE = 384 -- 0600
local PRIVATE_DIR = 448 -- 0700

-- How long to wait for another Neovim to release a lock. It's held for
-- milliseconds, so running into this means something is wrong.
M.lock_timeout = 5000

-- A lock this old was abandoned, whatever its contents say. The process
-- check below normally notices much sooner, but can't when the pid has
-- been reused or belongs to another machine.
local LOCK_MAX_AGE = 30

--- Create a directory and its parents, if needed.
---@param dir string
function M.mkdir(dir)
  -- Before Neovim 0.12, mkdir() fails if another process creates any part
  -- of the path at the same moment. Trying again gets past that part.
  local ok, err
  for _ = 1, 10 do
    ok, err = pcall(vim.fn.mkdir, dir, "p", PRIVATE_DIR)
    if ok or vim.fn.isdirectory(dir) == 1 then
      return
    end
  end
  error(("timeline.nvim: could not create %s: %s"):format(dir, err))
end

--- Read a whole file.
---@param path string
---@return string|nil content nil if it doesn't exist
function M.read(path)
  local fd, err, code = uv.fs_open(path, "r", 0)
  if not fd then
    if code == "ENOENT" then
      return nil
    end
    error("timeline.nvim: " .. err)
  end
  -- Sized from the open file, not the path, which may since have been
  -- replaced by a longer one.
  local data
  data, err = uv.fs_read(fd, uv.fs_fstat(fd).size, 0)
  uv.fs_close(fd)
  return data or error("timeline.nvim: " .. err)
end

local function write_all(fd, data)
  local written, err = uv.fs_write(fd, data, -1)
  if written and written < #data then
    written, err = nil, "disk full"
  end
  if written then
    written, err = uv.fs_fsync(fd)
  end
  uv.fs_close(fd)
  return written ~= nil, err
end

--- Replace a file's content, all or nothing.
---@param path string
---@param data string
function M.write(path, data)
  local tmp = ("%s.%d.tmp"):format(path, uv.os_getpid())
  local fd, err = uv.fs_open(tmp, "w", PRIVATE_FILE)
  local ok = fd ~= nil
  if fd then
    ok, err = write_all(fd, data)
  end
  if ok then
    ok, err = uv.fs_rename(tmp, path)
  end
  if not ok then
    uv.fs_unlink(tmp)
    error(("timeline.nvim: could not write %s: %s"):format(path, err))
  end
end

--- Add a line to a file. If a crash cut the previous line short, start a
--- new one so that only the broken line is lost.
---@param path string
---@param line string
function M.append_line(path, line)
  local fd, err = uv.fs_open(path, "a+", PRIVATE_FILE)
  local ok = fd ~= nil
  if fd then
    local size = uv.fs_fstat(fd).size
    if size > 0 and uv.fs_read(fd, 1, size - 1) ~= "\n" then
      line = "\n" .. line
    end
    ok, err = write_all(fd, line .. "\n")
  end
  if not ok then
    error(("timeline.nvim: could not write %s: %s"):format(path, err))
  end
end

--- Every file under a directory, at any depth.
---@param dir string
---@return string[]
function M.files(dir)
  local found = {}
  for name, kind in vim.fs.dir(dir) do
    local path = dir .. "/" .. name
    if kind == "directory" then
      vim.list_extend(found, M.files(path))
    else
      table.insert(found, path)
    end
  end
  return found
end

--- Delete a file, if it's there.
---@param path string
---@return integer bytes its size
function M.remove(path)
  local stat = uv.fs_stat(path)
  if not stat then
    return 0
  end
  local ok, err = uv.fs_unlink(path)
  if not ok then
    error("timeline.nvim: could not delete: " .. err)
  end
  return stat.size
end

--- Create a file only if it doesn't exist: the atomic step locks rely on.
local function create_exclusive(path, data)
  local fd, err, code = uv.fs_open(path, "wx", PRIVATE_FILE)
  if not fd then
    if code == "EEXIST" then
      return false
    end
    error(("timeline.nvim: could not lock %s: %s"):format(path, err))
  end
  uv.fs_write(fd, data, 0)
  uv.fs_close(fd)
  return true
end

local function is_abandoned(path)
  local stat = uv.fs_stat(path)
  if not stat then
    return false
  end
  if os.time() - stat.mtime.sec > LOCK_MAX_AGE then
    return true
  end
  local pid, host = (M.read(path) or ""):match("^(%d+) (%S+)")
  if not pid or host ~= uv.os_gethostname() then
    return false
  end
  local _, _, code = uv.kill(tonumber(pid), 0)
  return code == "ESRCH"
end

--- Remove an abandoned lock. Two Neovims may notice at once, and the
--- slower one must not remove the lock the faster one just took, so
--- checking and removing happens under a lock of its own.
local function break_abandoned(path)
  local breaker = path .. ".break"
  if not is_abandoned(path) then
    return
  end
  if create_exclusive(breaker, "") then
    if is_abandoned(path) then
      uv.fs_unlink(path)
    end
    uv.fs_unlink(breaker)
  elseif is_abandoned(breaker) then
    uv.fs_unlink(breaker)
  end
end

--- Run fn while holding a lock that excludes every other Neovim. Don't
--- prompt or notify inside: others are waiting.
---@generic T
---@param path string lock file; its directory must exist
---@param fn fun(): T
---@return T
function M.with_lock(path, fn)
  local owner = ("%d %s"):format(uv.os_getpid(), uv.os_gethostname())
  local deadline = uv.hrtime() + M.lock_timeout * 1e6
  while not create_exclusive(path, owner) do
    if uv.hrtime() > deadline then
      error("timeline.nvim: another Neovim is holding " .. path, 0)
    end
    break_abandoned(path)
    uv.sleep(math.random(1, 10))
  end

  local ok, result = pcall(fn)
  uv.fs_unlink(path)
  if not ok then
    error(result, 0)
  end
  return result
end

return M
