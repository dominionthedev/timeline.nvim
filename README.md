# Timeline.nvim

Git-like history for individual files in Neovim, shown in a persistent
sidebar — the part vim's `undofile` can't do: a file's history survives
being deleted and recreated, because identity is tracked independently
of path.

![A version of cart.lua diffed against the one before it, with the file's history in the sidebar](assets/screenshot.png)

## The sidebar

`:TimelineView` opens a persistent sidebar. It stays open and
updates to show whatever file you're currently editing.

Branches are the top-level tree nodes; commits nest underneath,
newest first, each with the lines it added and removed. A commit shared by more than one branch (an ancestor
both descend from) appears once under each such branch -- that's the
same thing `git log <branch>` shows you per branch.

Keys:

```
<CR>   on a commit: open a read-only diff view of it in a split
       (see "Viewing vs. checkout" below) -- never touches your buffer
       on a branch: expand/collapse it
p      preview: same as <CR>, but focus stays in the sidebar, so you can
       step through versions
d      diff: what the highlighted commit changed, compared with the one
       before it
c      check out the highlighted commit into the file you're tracking
       (destructive into that buffer -- see the safety notes below)
b      branch off the highlighted commit, whether or not it's a tip
q      close the sidebar
```

## Viewing vs. checkout

- **View** (`<CR>` in the sidebar, or `:TimelineShow {ref}`) opens the
  historical content read-only in a `timeline://` buffer on the left,
  diffed against your file on the right (real diff mode: linked
  scrolling, folded unchanged text, `]c`/`[c`). Opening another version
  reuses the split; `q` closes it. **Your working buffer is never
  touched.**
- **Diff** (`d` in the sidebar, or `:TimelineDiff {ref}`) shows what that
  version changed, against the one before it. It borrows your file's
  window; `q` brings the file back as you left it, unsaved edits included.
- **Checkout** (`c` in the sidebar, or `:TimelineCheckout {ref}`) loads
  that version into your actual working buffer, so you can keep
  editing from there. This is the one that can affect your buffer.

Conflating these into one action was a real design mistake in an
earlier pass of this plugin -- they're different-risk operations and
now have different keys/commands on purpose.

## Checkout safety

Checkout refuses to run if your buffer has unsaved changes, unless you
force it (`:TimelineCheckout!`, or confirming the sidebar's prompt).
Forcing never silently discards your edit: the dirty content is
snapshotted into the store as a stash first. List stashes with
`:TimelineStashes`, and recover one exactly like viewing any other
historical version with `:TimelineStashShow {n}` (a read-only diff, not
an automatic re-application -- you decide what to carry over by hand).

Checkout never writes to disk, so the buffer is marked modified whenever
it differs from the file: `:q` warns you, and `:w` keeps the version. You
can still move from one checked-out version to another freely; only your
own edits count as unsaved changes.

Automatically re-applying a stash on top of a different version is a v2+ feature

## How it works

- Every save (`BufWritePost`) either appends a commit to the current
  file's timeline, or — if the path isn't already tracked — decides
  whether this is a brand new file or the continuation of one that was
  deleted. That decision is made lazily, at write-time, by comparing
  content hashes against orphaned timelines (ones whose last known path
  no longer exists). No filesystem watcher, no background daemon.
  - **Exact hash match** → linked automatically. No ambiguity.
  - **Same basename, no hash match** → you're prompted. Guessing here
    risks silently merging two unrelated files' history, which is
    worse than not linking at all.
  - **Neither** → treated as genuinely new.
- Renames done through Neovim itself (`:saveas`, `:file`, or anything
  using `nvim_buf_set_name`) are handled separately and directly —
  Neovim hands over the old and new name with zero ambiguity, so this
  never goes through the hash-guessing path at all.
- A deletion is _discovered_ on the next related write, not witnessed
  live. If you want a plugin that timestamps the exact moment of
  deletion, this isn't it — that requires a filesystem watcher, which
  was a deliberate scope cut for v1.
- Divergence and branching: if you check out an older commit that
  isn't any branch's current tip and then save, the buffer is in a
  transient "detached" state -- you're prompted to name a new branch
  before anything is committed. The branch you diverged _from_ is
  never rewritten or lost; it keeps its own forward history untouched
  while your new branch grows from the point you diverged at.
- Commit graph identity is a strictly increasing sequence number
  (`seq`), not content hash -- a relink commit legitimately has the
  same hash as its own parent, so hash alone can't be the graph's identity.

## Storage

```
<stdpath("state")>/timeline/
  meta.json                  real_project_root -> dirname
  <dirname>/
    index.json               current_path -> timeline_id, branches, stashes
    objects/<xx>/<hash>      content-addressed blobs, deduplicated
    log/<timeline_id>.jsonl  append-only commit records
```

One store directory per project, all living under Neovim's state dir.
A project's directory name matches its basename unless another,
genuinely different project already claimed that basename.
`meta.json` is what remembers which real path a given directory
actually belongs to, and a project's real path is
always used as the lookup key, so opening the same project two
different ways never creates two stores.

Several Neovims can save into one store at the same time: changes happen
under a lock, and files are replaced in one step, so a crash can't leave
one half-written. The store is readable only by you.

## Install (lazy.nvim)

```lua
{
  "dominionthedev/timeline.nvim",
  dependencies = { "MunifTanjim/nui.nvim" },
  config = function()
    require("timeline").setup({})
  end,
}
```

Options, with their defaults:

```lua
require("timeline").setup({
  ignore = {},                 -- files to keep out of history, see below
  max_file_size = 1024 * 1024, -- in bytes; false for no limit
})
```

### Ignored files

Every recorded save copies the file into the store, so files that usually
hold secrets are ignored out of the box: `.env` and friends, private keys,
credential files, encrypted files, password-manager temp files, and
anything under `.git/`. The full list is in
[`lua/timeline/filter.lua`](lua/timeline/filter.lua).

`ignore` adds to that list:

```lua
ignore = {
  "*.log",       -- no slash: matched against the file name
  "*/vendor/*",  -- with a slash: matched against the whole path
  "!.npmrc",     -- "!" records it after all, here undoing a default
}
```

The last matching pattern wins, so `"!*"` as the first one turns the
defaults off. Ignoring a file stops new saves from being recorded; it
doesn't delete history that's already there. `:TimelineForgetIgnored`
does that.

The sidebar is built directly on nui.nvim's `Split` and `Tree` -- not
wrapped around telescope, snacks.nvim, or any other picker/sidebar
plugin -- so it's the one real dependency.

## Commands

- `:TimelineView` — toggle the sidebar.
- `:TimelineShow {ref}` — view a branch or commit read-only, diffed.
  Never touches your buffer.
- `:TimelineDiff {ref}` — what a branch's latest version or a commit
  changed, against the version before it. Never touches your buffer.
- `:TimelineCheckout[!] {ref}` — load a branch or commit into the
  current buffer. `{ref}` accepts a branch name, a bare seq number
  (e.g. `7`), or a hash prefix. Refuses on unsaved changes unless `!`
  is given, in which case the dirty content is stashed first.
- `:TimelineBranch {name}` — create a branch at the current tip and
  switch to it.
- `:TimelineBranches` — list branches for the current file.
- `:TimelineStashes` / `:TimelineStashShow {n}` — list and view stashes
  created by forced checkouts.
- `:TimelinePrune[!] {limit}` — delete old versions of every file in the
  current project. `20` keeps the newest 20 on each branch, `30d` those
  from the last 30 days. A branch's latest version and your stashes are
  always kept.
- `:TimelineForget[!] [path]` — erase everything recorded for a file, by
  default the current one. The file itself isn't touched.
- `:TimelineForgetIgnored[!]` — the same for every file, in any project,
  that is ignored now but has history from before.
- `:TimelineLog` — print the raw commit log for the current file
  (mainly a debugging aid; the sidebar is the real way to browse).

Pruning and forgetting ask first, unless `!` is given, and can't
be undone.

Full details: `:help timeline.nvim`.

## Testing

```sh
git clone --depth 1 https://github.com/MunifTanjim/nui.nvim.git .deps/nui.nvim
scripts/test.sh                        # or: scripts/test.sh tests/smoke_diff.lua
```

Tests assert real behavior end to end, including ones that drive the
sidebar with actual keypresses (`smoke_sidebar_integration.lua`).
