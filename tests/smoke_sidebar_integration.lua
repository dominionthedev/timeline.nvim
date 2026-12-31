vim.opt.rtp:prepend(vim.fn.getcwd())
local h = dofile(vim.fn.getcwd() .. "/tests/helpers.lua")

local tl = require("timeline")
tl.setup({})
local sidebar = require("timeline.sidebar")

local function goto_line_containing(winid, pattern)
  local bufnr = vim.api.nvim_win_get_buf(winid)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i, line in ipairs(lines) do
    if line:find(pattern) then
      vim.api.nvim_win_set_cursor(winid, { i, 0 })
      return true
    end
  end
  return false
end

local function feed(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  vim.wait(30)
end

-- ===== Phase 1: view (<CR> on a commit) =====
do
  local dir = "/tmp/timeline-test-sidebar-view"
  h.fresh_project(dir)
  h.write_file(dir .. "/f.txt", "v1")
  h.write_file(dir .. "/f.txt", "v2")
  local file_bufnr = vim.api.nvim_get_current_buf()
  local win_count_before = #vim.api.nvim_list_wins()

  sidebar.open()
  local state = sidebar._state()
  h.assert_true(state ~= nil, "open() mounts the sidebar")

  h.assert_true(
    goto_line_containing(state.split.winid, "#1"),
    "the root commit's line is found in the tree"
  )
  vim.api.nvim_set_current_win(state.split.winid)
  feed("<CR>")

  h.assert_eq(
    #vim.api.nvim_list_wins(),
    win_count_before + 2,
    "sidebar + diff viewer are both open"
  )
  h.assert_eq(
    table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"),
    "v1",
    "<CR> on a commit opens a read-only view of it, not a destructive checkout"
  )
  h.assert_eq(
    table.concat(vim.api.nvim_buf_get_lines(file_bufnr, 0, -1, false), "\n"),
    "v2",
    "the working buffer is untouched by viewing"
  )

  sidebar.close()
  h.assert_true(sidebar._state() == nil, "close() clears sidebar state")
end

-- ===== Phase 2: branch off an arbitrary (non-tip) commit via 'b' =====
do
  local dir = "/tmp/timeline-test-sidebar-branch"
  h.fresh_project(dir)
  local store = h.store_dir(dir)
  h.write_file(dir .. "/f.txt", "v1")
  h.write_file(dir .. "/f.txt", "v2")

  local input_answer = "feature"
  vim.ui.input = function(_, on_confirm)
    on_confirm(input_answer)
  end

  sidebar.open()
  local state = sidebar._state()
  goto_line_containing(state.split.winid, "#1")
  vim.api.nvim_set_current_win(state.split.winid)
  feed("b")

  local idx = h.read_json(store .. "/index.json")
  local id = next(idx.timelines)
  h.assert_true(
    idx.timelines[id].branches["feature"] ~= nil,
    "'b' creates a new branch at the highlighted commit"
  )
  h.assert_eq(
    idx.timelines[id].branches["feature"].seq,
    1,
    "the new branch points at the commit that was highlighted, not the tip"
  )

  h.assert_true(
    goto_line_containing(state.split.winid, "feature") ~= false,
    "the sidebar refreshes and now shows the new branch"
  )

  sidebar.close()
end

-- ===== Phase 3: checkout ('c') with the unsaved-changes guard =====
do
  local dir = "/tmp/timeline-test-sidebar-checkout"
  h.fresh_project(dir)
  h.write_file(dir .. "/f.txt", "v1")
  h.write_file(dir .. "/f.txt", "v2")
  local file_bufnr = vim.api.nvim_get_current_buf()

  -- Dirty the buffer so the guard actually has something to catch.
  vim.api.nvim_buf_set_lines(file_bufnr, 0, -1, false, { "v2 unsaved edit" })

  local select_choice = "Stash unsaved changes and check out"
  vim.ui.select = function(_, _, on_choice)
    on_choice(select_choice)
  end

  sidebar.open()
  local state = sidebar._state()
  goto_line_containing(state.split.winid, "#1")
  vim.api.nvim_set_current_win(state.split.winid)
  feed("c")

  h.assert_eq(
    table.concat(vim.api.nvim_buf_get_lines(file_bufnr, 0, -1, false), "\n"),
    "v1",
    "'c' checks out into the working buffer after confirming the stash-and-proceed prompt"
  )
  h.assert_true(vim.bo[file_bufnr].modified, "...and marks it as differing from the file on disk")

  sidebar.close()
end

-- ===== Phase 4: toggle =====
do
  local dir = "/tmp/timeline-test-sidebar-toggle"
  h.fresh_project(dir)
  h.write_file(dir .. "/f.txt", "v1")

  h.assert_true(sidebar._state() == nil, "sidebar starts closed")
  sidebar.toggle()
  h.assert_true(sidebar._state() ~= nil, "toggle opens it when closed")
  sidebar.toggle()
  h.assert_true(sidebar._state() == nil, "toggle closes it when open")
end

-- ===== Phase 5: stays live, survives :q, previews without stealing focus =====
do
  local dir = "/tmp/timeline-test-sidebar-live"
  h.fresh_project(dir)
  h.write_file(dir .. "/f.txt", "v1")
  local file_win = vim.api.nvim_get_current_win()

  sidebar.open()
  local winid = sidebar._state().split.winid
  vim.api.nvim_set_current_win(file_win)
  h.write_file(dir .. "/f.txt", "v2\nand more")
  vim.wait(30)
  h.assert_true(goto_line_containing(winid, "#2"), "saving updates the open sidebar")
  h.assert_true(
    goto_line_containing(winid, "%+2 %-1"),
    "a commit shows how many lines it added and removed"
  )

  goto_line_containing(winid, "#1")
  vim.api.nvim_set_current_win(winid)
  feed("p")
  h.assert_eq(vim.api.nvim_get_current_win(), winid, "p previews and keeps focus in the sidebar")
  h.assert_true(vim.wo[file_win].diff, "...with the diff open")
  require("timeline.viewer").close()

  vim.api.nvim_win_close(winid, true)
  vim.wait(30)
  h.assert_true(sidebar._state() == nil, "closing the window with :q clears the sidebar state")
  sidebar.toggle()
  h.assert_true(sidebar._state() ~= nil, "...so the next toggle opens it again")
  sidebar.close()
end

-- After pruning, there's nothing to compare the oldest version with.
do
  local pruned = "/tmp/timeline-test-sidebar-pruned"
  h.fresh_project(pruned)
  for i = 1, 3 do
    h.write_file(pruned .. "/f.txt", ("line\n"):rep(i))
  end
  sidebar.close()
  sidebar.open()
  vim.cmd("wincmd p")
  vim.cmd("TimelinePrune! 2")
  local shown = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].filetype == "timeline-sidebar" then
      shown = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end
  end
  h.assert_eq(#shown, 3, "the sidebar drops pruned versions right away")
  h.assert_true(
    (shown[2] or ""):find("+1", 1, true),
    "a version with a predecessor shows its counts"
  )
  h.assert_true(
    not (shown[3] or "+"):find("+", 1, true),
    "one whose predecessor was pruned shows none"
  )
end

h.finish()
