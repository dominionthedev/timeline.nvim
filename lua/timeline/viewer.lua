-- viewer.lua
--
-- Window mechanics for the read-only diff: one timeline:// buffer on the
-- left, the working file on the right. Or another timeline:// buffer on
-- the right, which borrows the file's window until the diff is closed.
-- Knows nothing about timelines or refs -- init.lua resolves those and
-- hands over urls to load.
--
-- At most one viewer is open. Asking for another version swaps the buffer
-- in the existing split, because stacked viewers turn into an unreadable
-- N-way diff, and closing any one of them would break the rest.
--
-- Diff mode is entered with :diffthis / left with :diffoff, never by
-- setting 'diff' directly: the option alone only colours lines, while the
-- commands also bind scrolling and folds and restore both afterwards.
-- Worse, `vim.wo[win].diff = true` sets the global value as well, so every
-- window opened from then on (which-key, a file explorer) joins the diff.

local M = {}

---@class ViewerState
---@field win integer           the timeline:// window
---@field file_win integer      the working file's window
---@field right_buf integer     what file_win shows during the diff
---@field borrowed integer|nil the file's buffer, when right_buf isn't it
---@field file_winbar string    file_win's own winbar, restored on close
---@field total_width integer   both panes together, to notice outside resizes
---@field group integer         augroup watching both windows

---@type ViewerState|nil
local state = nil

local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function in_win(win, cmd)
  vim.api.nvim_win_call(win, function()
    vim.cmd(cmd)
  end)
end

local function set_winbar(win, text)
  vim.api.nvim_set_option_value("winbar", text, { win = win, scope = "local" })
end

local function label(text)
  return " " .. text:gsub("%%", "%%%%")
end

--- Go from inside a diff to the file it's about, so that "the current
--- file" means the obvious thing there. Does nothing elsewhere.
function M.leave()
  local win = vim.api.nvim_get_current_win()
  if not state or not valid(state.file_win) then
    return
  end
  if win == state.win or (state.borrowed and win == state.file_win) then
    local file_win = state.file_win
    M.give_back()
    vim.api.nvim_set_current_win(file_win)
  end
end

--- End a comparison that has taken the file's window. One that has the
--- file in it can stay.
function M.give_back()
  if state and state.borrowed then
    M.close()
  end
end

--- Show a buffer in a window, even if that hides unsaved work and
--- 'hidden' is off: we're the ones who will bring it back.
local function swap_buf(win, buf)
  in_win(win, "keepalt hide buffer " .. buf)
end

--- End the comparison and put the file's window back how it was.
function M.close()
  if not state then
    return
  end
  local s = state
  state = nil -- first: closing windows below re-triggers our autocmds
  pcall(vim.api.nvim_del_augroup_by_id, s.group)

  if valid(s.file_win) then
    in_win(s.file_win, "diffoff")
    set_winbar(s.file_win, s.file_winbar)
  end
  local borrowed = s.borrowed
  if borrowed and vim.api.nvim_buf_is_valid(borrowed) then
    local home = s.file_win
    if not valid(home) and valid(s.win) then
      -- The file's own window was closed; it gets the remaining one.
      home, s.win = s.win, nil
      in_win(home, "diffoff")
      set_winbar(home, s.file_winbar)
    end
    -- Unless something else was opened there meanwhile.
    if
      valid(home)
      and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(home)):match("^timeline://")
    then
      swap_buf(home, borrowed) -- Neovim remembers its scroll position
    end
  end
  if valid(s.win) then
    -- Fails only for the last window, which :q on the file can leave us as.
    if not pcall(vim.api.nvim_win_close, s.win, true) then
      in_win(s.win, "diffoff")
      set_winbar(s.win, "")
      vim.api.nvim_win_call(s.win, vim.cmd.enew)
    end
  end
end

local function pane_widths(s)
  return vim.api.nvim_win_get_width(s.win), vim.api.nvim_win_get_width(s.file_win)
end

--- Keep the panes even when something beside them opens or closes, which
--- Neovim otherwise takes entirely out of the nearest one. Moving the
--- divider by hand leaves the total unchanged, and is left alone.
local function rebalance(s)
  if not (valid(s.win) and valid(s.file_win)) then
    return
  end
  local viewer_width, file_width = pane_widths(s)
  local total = viewer_width + file_width
  if total ~= s.total_width then
    s.total_width = total
    vim.api.nvim_win_set_width(s.win, math.floor(total / 2))
  end
end

local function watch(s)
  -- Scheduled: these fire while Neovim is still mid-way through the window
  -- or buffer change that triggered them.
  local function close_soon()
    vim.schedule(function()
      if state == s then
        M.close()
      end
    end)
  end

  vim.api.nvim_create_autocmd("WinClosed", {
    group = s.group,
    callback = function(args)
      local win = tonumber(args.match)
      if win == s.win or win == s.file_win then
        close_soon()
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = s.group,
    callback = vim.schedule_wrap(function()
      if state == s then
        rebalance(s)
      end
    end),
  })
  -- Either window moving on to a different buffer ends the comparison.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = s.group,
    callback = function()
      vim.schedule(function()
        if state ~= s or not (valid(s.win) and valid(s.file_win)) then
          return
        end
        local viewer_name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(s.win))
        if not viewer_name:match("^timeline://") then
          -- The user repurposed the viewer's window; leave it to them.
          in_win(s.win, "diffoff")
          set_winbar(s.win, "")
          s.win = nil
          M.close()
        elseif vim.api.nvim_win_get_buf(s.file_win) ~= s.right_buf then
          M.close()
        end
      end)
    end,
  })
end

--- Load a timeline:// url; its content comes from the BufReadCmd.
local function load(url)
  local buf = vim.fn.bufadd(url)
  vim.bo[buf].buflisted = false
  return buf
end

local function map_close(buf)
  vim.keymap.set("n", "q", M.close, { buffer = buf, nowait = true, desc = "Close timeline diff" })
end

--- Show a version diffed against the file in the current window, and focus
--- it. Or, given a second version, that one against the first.
---@param url string
---@param title string  what this version is, for the winbar
---@param newer { url: string, title: string }|nil
function M.open(url, title, newer)
  M.give_back()
  local file_win = vim.api.nvim_get_current_win()
  local file_buf = vim.api.nvim_get_current_buf()

  if
    state
    and (
      newer or not (valid(state.win) and state.file_win == file_win and state.right_buf == file_buf)
    )
  then
    M.close()
  end

  if not state then
    local file_winbar = vim.api.nvim_get_option_value("winbar", { win = file_win, scope = "local" })
    vim.cmd("leftabove vsplit")
    state = {
      win = vim.api.nvim_get_current_win(),
      file_win = file_win,
      right_buf = file_buf,
      file_winbar = file_winbar,
      group = vim.api.nvim_create_augroup("TimelineViewer", { clear = true }),
    }
  else
    -- Diff mode sticks to the window, so drop it before swapping buffers
    -- or the new one inherits the old one's folds and scroll offset.
    in_win(state.win, "diffoff")
  end

  local buf = load(url)
  vim.api.nvim_win_set_buf(state.win, buf)
  map_close(buf)

  local right_title = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(file_buf), ":t")
    .. "  working file"
  if newer then
    state.borrowed = file_buf
    state.right_buf = load(newer.url)
    swap_buf(file_win, state.right_buf)
    map_close(state.right_buf)
    right_title = newer.title
  end

  set_winbar(state.win, label(title))
  set_winbar(file_win, label(right_title))

  vim.api.nvim_set_current_win(newer and file_win or state.win)
  in_win(file_win, "diffthis")
  in_win(state.win, "diffthis")
  vim.cmd("syncbind")

  -- Only now: everything above is us changing windows, not the user.
  vim.api.nvim_clear_autocmds({ group = state.group })
  local viewer_width, file_width = pane_widths(state)
  state.total_width = viewer_width + file_width
  watch(state)
end

return M
