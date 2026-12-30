-- viewer.lua
--
-- Window mechanics for the read-only diff: one timeline:// buffer on the
-- left, the working file on the right. Knows nothing about timelines or
-- refs -- init.lua resolves those and hands over a url to load.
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
---@field file_buf integer      what file_win showed when the diff began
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

--- The working file's window, when `win` is the viewer comparing against
--- it. Lets "the current file" mean the obvious thing from inside a diff.
---@param win integer
---@return integer|nil
function M.file_win_for(win)
  if state and state.win == win and valid(state.file_win) then
    return state.file_win
  end
  return nil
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
        elseif vim.api.nvim_win_get_buf(s.file_win) ~= s.file_buf then
          M.close()
        end
      end)
    end,
  })
end

--- Show `url` diffed against the current window, and focus it.
---@param url string    timeline:// url; content comes from its BufReadCmd
---@param title string  what this version is, for the winbar
function M.open(url, title)
  local file_win = vim.api.nvim_get_current_win()
  local file_buf = vim.api.nvim_get_current_buf()

  if
    state and not (valid(state.win) and state.file_win == file_win and state.file_buf == file_buf)
  then
    M.close()
  end

  if not state then
    local file_winbar = vim.api.nvim_get_option_value("winbar", { win = file_win, scope = "local" })
    vim.cmd("leftabove vsplit")
    state = {
      win = vim.api.nvim_get_current_win(),
      file_win = file_win,
      file_buf = file_buf,
      file_winbar = file_winbar,
      group = vim.api.nvim_create_augroup("TimelineViewer", { clear = true }),
    }
  else
    -- Diff mode sticks to the window, so drop it before swapping buffers
    -- or the new one inherits the old one's folds and scroll offset.
    in_win(state.win, "diffoff")
  end

  local buf = vim.fn.bufadd(url)
  vim.bo[buf].buflisted = false
  vim.api.nvim_win_set_buf(state.win, buf)
  vim.keymap.set("n", "q", M.close, { buffer = buf, nowait = true, desc = "Close timeline diff" })

  set_winbar(state.win, label(title))
  set_winbar(
    file_win,
    label(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(file_buf), ":t") .. "  working file")
  )

  vim.api.nvim_set_current_win(state.win)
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
