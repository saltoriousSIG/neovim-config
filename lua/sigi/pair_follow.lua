-- Live pair-programming follower & async co-pilot companion for Neovim 0.10+
-- Watches repo edits from any coding agent, pulses only newly changed lines,
-- syncs Harpoon slots, provides an interactive batch/notes dashboard, supports
-- async line-level steering (queue + inline pins + clipboard/tmux), and runs a
-- separate non-blocking CLI explainer/Q&A sidekick without interrupting the agent.
local M = {}

local uv = vim.uv or vim.loop
local ns_flash = vim.api.nvim_create_namespace("sigi_pair_follow_flash")
local ns_steer = vim.api.nvim_create_namespace("sigi_pair_follow_steer")
local ns_hud = vim.api.nvim_create_namespace("sigi_pair_follow_hud")
local ns_ui = vim.api.nvim_create_namespace("sigi_pair_follow_ui")
local augroup = vim.api.nvim_create_augroup("SigiPairFollow", { clear = true })

local FLASH_MS = 2200
local DEBOUNCE_MS = 150
local MAX_BURST_WAIT_MS = 450
local POLL_MS = 1200
local PASS_IDLE_SEC = 35
local MAX_SNAPSHOT_BYTES = 512 * 1024

local IGNORE = {
  "^%.git/", "/%.git/", "^node_modules/", "/node_modules/",
  "^%.next/", "/%.next/", "^target/", "^%.harness%-runs/",
  "^dist/", "^build/", "^%.venv/", "^__pycache__/", "/__pycache__/",
  "^coverage/", "/coverage/", "^%.cache/", "/%.cache/",
  "%.lock$", "%.log$", "%.swp$", "%.swo$", "%.tmp$", "~$", "%.DS_Store$",
  "%.tsbuildinfo$", "%.pyc$", "%.sqlite3?$", "%.db%-wal$", "%.db%-shm$",
  "%.png$", "%.jpe?g$", "%.gif$", "%.webp$", "%.ico$", "%.pdf$",
  "%.zip$", "%.tar$", "%.gz$", "%.wasm$", "%.o$", "%.so$", "%.dylib$",
}

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local state = {
  active = false,
  paused = false,
  root = nil,
  prev_autochdir = nil,
  watcher = nil,
  debounce = nil,
  poll_timer = nil,
  poll_in_flight = false,
  pending_queue = {}, -- ordered deduped rel paths in current debounce window
  pending_set = {},
  pending_since = nil,
  file_mtimes = {}, -- rel -> "sec:nsec:size" signature for async safety-net poll
  ignore_cache = {}, -- rel -> boolean (cached git check-ignore)
  pass_num = 1,
  pass_head_sha = nil,
  last_agent_write_at = nil, -- os.time() of last agent write in current pass
  last_rel = nil, -- most recently touched file in current pass
  self_nav_until = 0, -- uv.now() ms to distinguish our own auto-jumps from manual user Harpoon flips
  user_nav_until = 0, -- uv.now() ms grace period when user manually flips buffers
  queued_jump = nil, -- latest rel path skipped while user was busy/paused
  hud_win = nil,
  hud_buf = nil,
  hud_info = nil, -- { badge, badge_hl, border_hl, text }
  panel_win = nil,
  panel_buf = nil,
  panel_items = {}, -- line -> item descriptor
  explain_win = nil,
  explain_buf = nil,
  explain_job = nil,
  explain_timer = nil,
  explain_ctx = nil,
  batch = {}, -- ordered list of { rel, added, removed, is_new, last_line, updated_at }
  batch_idx = {}, -- rel -> index in state.batch
  snapshots = {}, -- rel -> string (previous file text for incremental vim.diff)
  last_self_write = {}, -- rel -> uv.now() ms to ignore our own :w echoes
  flash_timers = {}, -- bufnr -> uv_timer
  notes = {}, -- list of { id, rel, l1, l2, text, snippet, status, created_at, hidden }
  steer_jobs = {}, -- rel -> { job, timer, note_id }
  steer_spin_frame = 1,
  cli = nil, -- persisted harness override ("claude" | "agy" | "codex")
  model = nil, -- persisted model override (nil = harness default)
  tmux_target = nil, -- { pane_id, label }
  review_rev = nil, -- active diffview rev range (e.g. "HEAD~1..HEAD") when opened via M.review
  nt_watcher = nil, -- standalone uv fs_event watcher keeping NERDTree in sync with disk
  nt_watcher_root = nil,
  nt_debounce = nil,
  nt_refresh_pending = false,
  nt_last_refresh_ms = 0,
}

-- ── Highlights (Catppuccin-friendly, high contrast over transparent Normal) ──

local function setup_highlights()
  local hl = vim.api.nvim_set_hl
  -- Live HUD & status badges
  hl(0, "PairFollowLiveBadge",   { fg = "#11111b", bg = "#a6e3a1", bold = true })
  hl(0, "PairFollowLiveBorder",  { fg = "#4f7a62", bg = "#1e1e2e" })
  hl(0, "PairFollowPauseBadge",  { fg = "#11111b", bg = "#f9e2af", bold = true })
  hl(0, "PairFollowPauseBorder", { fg = "#7d6d47", bg = "#1e1e2e" })
  hl(0, "PairFollowOffBadge",    { fg = "#bac2de", bg = "#313244", bold = true })
  hl(0, "PairFollowHudNormal",   { fg = "#cdd6f4", bg = "#1e1e2e" })
  hl(0, "PairFollowHudDim",      { fg = "#7f849c", bg = "#1e1e2e" })

  -- Buffer change flash & inline steer virtual text
  hl(0, "PairFollowFlash",       { bg = "#253732" })
  hl(0, "PairFollowFlashSign",   { fg = "#94e2d5", bold = true })
  hl(0, "PairFollowSteerQueued", { fg = "#cba6f7", italic = true })
  hl(0, "PairFollowSteerSent",   { fg = "#a6e3a1", italic = true })

  -- Cohesive floating menu chrome (Catppuccin Mocha Mantle/Surface)
  hl(0, "PairFollowFloatNormal", { fg = "#cdd6f4", bg = "#181825" })
  hl(0, "PairFollowFloatBorder", { fg = "#45475a", bg = "#181825" })
  hl(0, "PairFollowSteerBorder", { fg = "#7c65a6", bg = "#181825" })
  hl(0, "PairFollowBlueBorder",  { fg = "#5670a6", bg = "#181825" })
  hl(0, "PairFollowCursorLine",  { bg = "#25273a" })
  hl(0, "PairFollowDivider",     { fg = "#313244", bg = "#181825" })

  -- Title pills, section typography, keycaps & stats
  hl(0, "PairFollowHubTitle",    { fg = "#11111b", bg = "#89b4fa", bold = true })
  hl(0, "PairFollowSteerTitle",  { fg = "#11111b", bg = "#cba6f7", bold = true })
  hl(0, "PairFollowBlueTitle",   { fg = "#11111b", bg = "#89b4fa", bold = true })
  hl(0, "PairFollowTealTitle",   { fg = "#11111b", bg = "#94e2d5", bold = true })
  hl(0, "PairFollowTitleLoc",    { fg = "#cdd6f4", bg = "#26283b" })
  hl(0, "PairFollowCliPill",     { fg = "#94e2d5", bg = "#26283b", bold = true })
  hl(0, "PairFollowCountPill",   { fg = "#bac2de", bg = "#26283b", bold = true })
  hl(0, "PairFollowSection",     { fg = "#b4befe", bold = true })
  hl(0, "PairFollowRepo",        { fg = "#cdd6f4", bold = true })
  hl(0, "PairFollowDir",         { fg = "#89dceb", bold = true })
  hl(0, "PairFollowSlot",        { fg = "#f9e2af", bold = true })
  hl(0, "PairFollowStatAdd",     { fg = "#a6e3a1" })
  hl(0, "PairFollowStatDel",     { fg = "#f38ba8" })
  hl(0, "PairFollowNew",         { fg = "#94e2d5", bold = true })
  hl(0, "PairFollowKey",         { fg = "#cdd6f4", bg = "#181825", bold = true })
  hl(0, "PairFollowKeyAccent",   { fg = "#89b4fa", bold = true })
  hl(0, "PairFollowDim",         { fg = "#6c7086" })
  hl(0, "PairFollowFooterDim",   { fg = "#7f849c", bg = "#181825" })
  hl(0, "PairFollowFooterSep",   { fg = "#45475a", bg = "#181825" })

  -- Diffview theme matching the Catppuccin Mocha side-by-side mockup:
  -- Left pane (removed/old) = soft rose, Right pane (added/new) = soft green,
  -- Filler lines = subtle diagonal hatch, Brand-new (A) files = clean Normal (no full-file green haze).
  hl(0, "PairDiffFiller",              { fg = "#27293c", bg = "NONE" })
  hl(0, "PairDiffAddLine",             { bg = "#243430" })
  hl(0, "PairDiffAddText",             { bg = "#2f463d" })
  hl(0, "PairDiffDelLine",             { bg = "#362430" })
  hl(0, "PairDiffDelText",             { bg = "#4a2a38" })
  hl(0, "DiffviewNormal",              { fg = "#cdd6f4", bg = "#181825" })
  hl(0, "DiffviewEndOfBuffer",         { fg = "#181825", bg = "#181825" })
  hl(0, "DiffviewCursorLine",          { bg = "#25273a" })
  hl(0, "DiffviewFilePanelTitle",      { fg = "#b4befe", bold = true })
  hl(0, "DiffviewFilePanelCounter",    { fg = "#89b4fa", bold = true })
  hl(0, "DiffviewFilePanelRootPath",   { fg = "#6c7086" })
  hl(0, "DiffviewFilePanelSelected",   { fg = "#cdd6f4", bold = true })
  hl(0, "DiffviewFilePanelFileName",   { fg = "#bac2de" })
  hl(0, "DiffviewFilePanelPath",       { fg = "#6c7086" })
  hl(0, "DiffviewFilePanelInsertions", { fg = "#a6e3a1" })
  hl(0, "DiffviewFilePanelDeletions",  { fg = "#f38ba8" })
  hl(0, "DiffviewStatusAdded",         { fg = "#a6e3a1", bold = true })
  hl(0, "DiffviewStatusUntracked",     { fg = "#94e2d5", bold = true })
  hl(0, "DiffviewStatusModified",      { fg = "#f9e2af", bold = true })
  hl(0, "DiffviewStatusDeleted",       { fg = "#f38ba8", bold = true })
  hl(0, "PairDiffWinbar",              { fg = "#a6adc8", bg = "#181825" })
  hl(0, "PairDiffWinbarFile",          { fg = "#cdd6f4", bg = "#181825", bold = true })
  hl(0, "PairDiffWinbarRev",           { fg = "#89b4fa", bg = "#181825" })
  hl(0, "PairDiffWinbarNew",           { fg = "#94e2d5", bg = "#181825", bold = true })
  hl(0, "PairDiffWinbarDim",           { fg = "#6c7086", bg = "#181825" })
end

setup_highlights()

-- ── General Helpers ──────────────────────────────────────────────────────────

local function ignored(rel)
  if not rel or rel == "" then return true end
  rel = rel:gsub("\\", "/")
  for _, pat in ipairs(IGNORE) do
    if rel:match(pat) then return true end
  end
  return false
end

local function git_root()
  local cwd = vim.fn.getcwd()
  local out = vim.fn.systemlist({ "git", "-C", cwd, "rev-parse", "--show-toplevel" })
  if vim.v.shell_error == 0 and out[1] and out[1] ~= "" then return out[1] end
  return cwd
end

local function current_root()
  return state.root or git_root()
end

local function to_rel(abs_or_rel, root)
  root = root or current_root()
  if not abs_or_rel or abs_or_rel == "" then return nil end
  local norm_root = root:gsub("/+$", "") .. "/"
  local norm_path = abs_or_rel:gsub("\\", "/")
  if norm_path:sub(1, #norm_root) == norm_root then
    return norm_path:sub(#norm_root + 1)
  end
  if norm_path:sub(1, 1) ~= "/" then return norm_path end
  return vim.fn.fnamemodify(norm_path, ":.")
end

local function harpoon_mark()
  local ok, mark = pcall(require, "harpoon.mark")
  return ok and mark or nil
end

local function harpoon_slot(rel)
  local mark = harpoon_mark()
  if not mark or not mark.get_index_of then return nil end
  local ok, idx = pcall(mark.get_index_of, rel)
  if ok and type(idx) == "number" and idx > 0 then return idx end
  return nil
end

local function relative_age(ts)
  if not ts then return "" end
  local diff = math.max(0, os.time() - ts)
  if diff < 5 then return "just now" end
  if diff < 60 then return diff .. "s ago" end
  if diff < 3600 then return math.floor(diff / 60) .. "m ago" end
  return math.floor(diff / 3600) .. "h ago"
end

local function line_range_label(l1, l2)
  if not l2 or l2 <= l1 then return "L" .. tostring(l1) end
  return string.format("L%d-%d", l1, l2)
end

local function trim(s)
  return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function strip_ansi(s)
  return (s or ""):gsub("\27%[[0-9;?]*[ -/]*[@-~]", ""):gsub("\r", "")
end

local function truncate_chars(s, max_chars)
  s = s or ""
  if vim.fn.strchars(s) <= max_chars then return s end
  return vim.fn.strcharpart(s, 0, math.max(1, max_chars - 1)) .. "…"
end

local function float_dims(pref_w, pref_h, min_w, min_h)
  local avail_w = math.max(20, vim.o.columns - 4)
  local avail_h = math.max(6, vim.o.lines - 4)
  local w = math.min(pref_w, avail_w)
  if min_w then w = math.min(avail_w, math.max(min_w, w)) end
  local h = math.min(pref_h, avail_h)
  if min_h then h = math.min(avail_h, math.max(min_h, h)) end
  return w, h
end

-- Build a highlighted footer tuple guaranteed to fit within `max_w` display columns
local function build_footer(pairs, max_w)
  local budget = math.max(12, max_w - 2)
  local chunks = { { " ", "PairFollowFooterDim" } }
  local used = 2 -- leading + trailing space
  for i, pair in ipairs(pairs) do
    local key, label = pair[1], pair[2]
    local sep = i > 1 and " · " or ""
    local item_txt = sep .. key .. (label ~= "" and (" " .. label) or "")
    local item_w = vim.fn.strdisplaywidth(item_txt)
    if used + item_w > budget then break end
    if sep ~= "" then table.insert(chunks, { sep, "PairFollowFooterSep" }) end
    table.insert(chunks, { key, "PairFollowKey" })
    if label ~= "" then table.insert(chunks, { " " .. label, "PairFollowFooterDim" }) end
    used = used + item_w
  end
  table.insert(chunks, { " ", "PairFollowFooterDim" })
  return chunks
end

local function style_float(win, border_hl, opts)
  opts = opts or {}
  local wh = {
    "Normal:PairFollowFloatNormal",
    "FloatBorder:" .. (border_hl or "PairFollowFloatBorder"),
    "CursorLine:PairFollowCursorLine",
  }
  vim.wo[win].winhl = table.concat(wh, ",")
  vim.wo[win].signcolumn = "no"
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  if opts.pad_left then
    vim.wo[win].statuscolumn = " "
  end
end

local function is_binary_file(abs)
  local fd = uv.fs_open(abs, "r", 438)
  if not fd then return false end
  local chunk = uv.fs_read(fd, 1024, 0)
  uv.fs_close(fd)
  return chunk ~= nil and chunk:find("\0", 1, true) ~= nil
end

local function buf_text(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return nil end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local text = table.concat(lines, "\n") .. "\n"
  if #text > MAX_SNAPSHOT_BYTES then return nil end
  return text
end

local active_diffview -- forward declaration

local function is_tree_sidebar_buf(buf)
  local ft = vim.bo[buf].filetype or ""
  local name = vim.api.nvim_buf_get_name(buf)
  return ft == "nerdtree" or ft == "netrw" or ft == "NvimTree" or ft == "neo-tree"
    or name:find("NERD_tree_", 1, true) ~= nil
end

local function find_normal_win()
  local cur = vim.api.nvim_get_current_win()
  local cfg = vim.api.nvim_win_get_config(cur)
  local cbuf = vim.api.nvim_win_get_buf(cur)
  if (not cfg.relative or cfg.relative == "") and vim.bo[cbuf].buftype == "" and not is_tree_sidebar_buf(cbuf) then
    return cur
  end
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    local b = vim.api.nvim_win_get_buf(w)
    if (not c.relative or c.relative == "") and vim.bo[b].buftype == "" and not is_tree_sidebar_buf(b) then
      return w
    end
  end
  return nil
end

local function ensure_code_win()
  local win = find_normal_win()
  if win and vim.api.nvim_win_is_valid(win) then
    return win
  end
  -- If only NERDTree/netrw is open (e.g. launched via `nvim .`), open a clean code split beside it
  if is_tree_sidebar_buf(vim.api.nvim_get_current_buf()) then
    pcall(vim.cmd, "botright vnew")
    return vim.api.nvim_get_current_win()
  end
  return vim.api.nvim_get_current_win()
end

local function user_is_busy()
  local mode = vim.api.nvim_get_mode().mode or "n"
  if mode:sub(1, 1) ~= "n" then return true, "mode" end
  local win_cfg = vim.api.nvim_win_get_config(0)
  if win_cfg and win_cfg.relative and win_cfg.relative ~= "" then return true, "float" end
  if active_diffview and active_diffview() ~= nil then return true, "diffview" end
  local code_win = find_normal_win()
  if code_win and vim.api.nvim_win_is_valid(code_win) then
    if vim.bo[vim.api.nvim_win_get_buf(code_win)].modified then return true, "modified" end
    return false, nil
  end
  if is_tree_sidebar_buf(vim.api.nvim_get_current_buf()) then
    return false, nil
  end
  if vim.bo.buftype ~= "" then return true, "special" end
  if vim.bo.modified then return true, "modified" end
  return false, nil
end

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "PairFollow" })
end

-- ── High-Contrast Live Pill HUD ──────────────────────────────────────────────

local function close_hud()
  if state.hud_win and vim.api.nvim_win_is_valid(state.hud_win) then
    pcall(vim.api.nvim_win_close, state.hud_win, true)
  end
  state.hud_win = nil
end

local function is_git_ignored(root, rel)
  if ignored(rel) then return true end
  if state.ignore_cache[rel] ~= nil then return state.ignore_cache[rel] end
  vim.fn.system({ "git", "-C", root, "check-ignore", "-q", "--", rel })
  local res = (vim.v.shell_error == 0)
  state.ignore_cache[rel] = res
  return res
end

local function git_head_sha(root)
  local out = vim.fn.systemlist({ "git", "-C", root, "rev-parse", "--verify", "--quiet", "HEAD" })
  if vim.v.shell_error == 0 and out[1] and out[1] ~= "" then return out[1] end
  return nil
end

local function clear_harpoon_for_repo(root)
  root = (root or current_root()):gsub("/+$", "")
  pcall(vim.cmd, "silent! cd " .. vim.fn.fnameescape(root))
  local ok_h, harpoon = pcall(require, "harpoon")
  local mark = harpoon_mark()
  local prefix = root .. "/"

  -- Scrub any stale subdirectory keys (e.g. repo/cli) from harpoon.json on disk BEFORE
  -- harpoon.save() runs refresh_projects_b4update(), otherwise Harpoon restores them from disk.
  local hfile = vim.fn.stdpath("data") .. "/harpoon.json"
  if vim.fn.filereadable(hfile) == 1 then
    local ok_r, lines = pcall(vim.fn.readfile, hfile)
    if ok_r and #lines > 0 then
      local ok_d, data = pcall(vim.json.decode, table.concat(lines, "\n"))
      if ok_d and type(data) == "table" and type(data.projects) == "table" then
        local changed = false
        for proj_key, _ in pairs(data.projects) do
          local norm = tostring(proj_key):gsub("/+$", "")
          if norm:sub(1, #prefix) == prefix then
            data.projects[proj_key] = nil
            changed = true
          end
        end
        if changed then
          local ok_e, enc = pcall(vim.json.encode, data)
          if ok_e then pcall(vim.fn.writefile, { enc }, hfile) end
        end
      end
    end
  end

  if ok_h and type(_G.HarpoonConfig) == "table" and type(_G.HarpoonConfig.projects) == "table" then
    for proj_key, proj in pairs(_G.HarpoonConfig.projects) do
      local norm = tostring(proj_key):gsub("/+$", "")
      if norm == root then
        if type(proj) == "table" and type(proj.mark) == "table" then
          proj.mark.marks = {}
        end
      elseif norm:sub(1, #prefix) == prefix then
        _G.HarpoonConfig.projects[proj_key] = nil
      end
    end
  end
  if mark then pcall(mark.clear_all) end
  if ok_h and harpoon.save then pcall(harpoon.save) end
end

local function compact_age(ts)
  if not ts then return "" end
  local diff = math.max(0, os.time() - ts)
  if diff < 4 then return "now" end
  if diff < 60 then return diff .. "s" end
  if diff < 3600 then return math.floor(diff / 60) .. "m" end
  return math.floor(diff / 3600) .. "h"
end

local function render_hud(badge, detail, kind)
  if not state.active then
    close_hud()
    return
  end
  local is_pause = (kind == "pause" or state.paused)
  local badge_hl = is_pause and "PairFollowPauseBadge" or "PairFollowLiveBadge"
  local border_hl = is_pause and "PairFollowPauseBorder" or "PairFollowLiveBorder"
  local badge_str = " " .. badge .. " "
  local suffix = " · <Space>pt "
  local body = detail and (" " .. detail) or ""
  local hdr_full = badge_str .. body .. suffix

  local max_w = math.max(24, math.min(62, vim.o.columns - 6))
  local hdr_w = vim.fn.strdisplaywidth(hdr_full)
  if hdr_w > max_w then
    local room = math.max(4, max_w - vim.fn.strdisplaywidth(badge_str) - vim.fn.strdisplaywidth(suffix) - 1)
    body = " " .. vim.fn.strcharpart(trim(body), 0, room) .. "…"
    hdr_full = badge_str .. body .. suffix
    hdr_w = vim.fn.strdisplaywidth(hdr_full)
  end

  local lines = { hdr_full }
  local hls = {
    { 0, 0, #badge_str, badge_hl },
    { 0, #badge_str + #body, #hdr_full, "PairFollowHudDim" },
  }

  -- Show compact Live Pass Card rows underneath (up to 6 files) unless inside Diffview
  local in_dv = active_diffview and active_diffview() ~= nil
  if not in_dv and #state.batch > 0 then
    local shown = math.min(#state.batch, 6)
    -- Show most recent files first so the active file is always visible at the top
    local ordered = {}
    for idx, entry in ipairs(state.batch) do
      table.insert(ordered, { entry = entry, slot = harpoon_slot(entry.rel) or idx })
    end
    table.sort(ordered, function(a, b)
      if (a.entry.updated_at or 0) ~= (b.entry.updated_at or 0) then
        return (a.entry.updated_at or 0) > (b.entry.updated_at or 0)
      end
      return a.slot < b.slot
    end)

    for i = 1, shown do
      local item = ordered[i]
      local e = item.entry
      local is_cur = (e.rel == state.last_rel)
      local ptr = is_cur and " ▸ " or "   "
      local slot_txt = string.format("[%d]", item.slot)
      local age_txt = compact_age(e.updated_at)
      local stat_txt = e.is_new and "NEW"
        or ((e.added and e.added > 0 or e.removed and e.removed > 0)
          and string.format("+%d -%d", e.added or 0, e.removed or 0) or "")
      local right_meta = stat_txt ~= "" and (stat_txt .. " " .. age_txt) or age_txt
      local path_room = math.max(14, max_w - 3 - #slot_txt - 2 - #right_meta - 3)
      local disp_path = e.rel
      if vim.fn.strchars(disp_path) > path_room then
        disp_path = "…" .. vim.fn.strcharpart(disp_path, vim.fn.strchars(disp_path) - (path_room - 1))
      end
      local left = ptr .. slot_txt .. " " .. disp_path
      local gap = math.max(2, max_w - vim.fn.strdisplaywidth(left) - vim.fn.strdisplaywidth(right_meta) - 1)
      local row = left .. string.rep(" ", gap) .. right_meta .. " "
      table.insert(lines, row)
      local lidx = #lines - 1
      if is_cur then
        table.insert(hls, { lidx, 0, #ptr, "PairFollowStatAdd" })
      end
      table.insert(hls, { lidx, #ptr, #ptr + #slot_txt, "PairFollowSlot" })
      local path_start = #ptr + #slot_txt + 1
      table.insert(hls, { lidx, path_start, path_start + #disp_path, is_cur and "PairFollowRepo" or "PairFollowHudNormal" })
      local meta_start = #left + gap
      if stat_txt ~= "" then
        local shl = e.is_new and "PairFollowNew" or "PairFollowStatAdd"
        table.insert(hls, { lidx, meta_start, meta_start + #stat_txt, shl })
        table.insert(hls, { lidx, meta_start + #stat_txt, #row, "PairFollowHudDim" })
      else
        table.insert(hls, { lidx, meta_start, #row, "PairFollowHudDim" })
      end
    end

    if #state.batch > shown then
      local more = string.format("   … +%d more (<Space>pt)", #state.batch - shown)
      table.insert(lines, more)
      table.insert(hls, { #lines - 1, 0, #more, "PairFollowHudDim" })
    end
  end

  local width = hdr_w
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  width = math.min(max_w, math.max(16, width))

  if not state.hud_buf or not vim.api.nvim_buf_is_valid(state.hud_buf) then
    state.hud_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.hud_buf].bufhidden = "wipe"
    vim.bo[state.hud_buf].buftype = "nofile"
  end

  vim.api.nvim_buf_set_lines(state.hud_buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(state.hud_buf, ns_hud, 0, -1)
  for _, h in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, state.hud_buf, ns_hud, h[1], h[2], {
      end_col = h[3],
      hl_group = h[4],
    })
  end

  local cfg = {
    relative = "editor",
    anchor = "NE",
    row = 1,
    col = vim.o.columns - 2,
    width = width,
    height = #lines,
    style = "minimal",
    border = "rounded",
    focusable = false,
    zindex = 45,
  }
  if state.hud_win and vim.api.nvim_win_is_valid(state.hud_win) then
    pcall(vim.api.nvim_win_set_config, state.hud_win, cfg)
  else
    state.hud_win = vim.api.nvim_open_win(state.hud_buf, false, cfg)
  end
  if state.hud_win and vim.api.nvim_win_is_valid(state.hud_win) then
    vim.wo[state.hud_win].winhl = "Normal:PairFollowHudNormal,FloatBorder:" .. border_hl
  end
  state.hud_info = { badge = badge, detail = detail, kind = kind }
end

local function refresh_hud_idle(extra)
  if not state.active then
    close_hud()
    return
  end
  local repo = vim.fn.fnamemodify(current_root(), ":t")
  local count = #state.batch
  local pending_notes = 0
  for _, n in ipairs(state.notes) do
    if n.status == "queued" then pending_notes = pending_notes + 1 end
  end
  local applying_count = vim.tbl_count(state.steer_jobs)
  local parts = { repo, "pass #" .. tostring(state.pass_num) }
  if extra and extra ~= "" then
    table.insert(parts, extra)
  elseif count > 0 then
    table.insert(parts, string.format("%d %s", count, count == 1 and "file" or "files"))
  else
    table.insert(parts, "watching")
  end
  if applying_count > 0 then
    table.insert(parts, SPINNER[state.steer_spin_frame] .. " steering")
  elseif pending_notes > 0 then
    table.insert(parts, string.format("💬%d", pending_notes))
  end
  local badge = state.paused and "◐ PAUSED" or "● LIVE"
  render_hud(badge, table.concat(parts, " · "), state.paused and "pause" or "live")
end

-- ── Subtle ~2s Flash Highlighting + Git Diff Helpers ─────────────────────────

local function clear_flash_for_buf(buf)
  if state.flash_timers[buf] then
    pcall(function()
      state.flash_timers[buf]:stop()
      state.flash_timers[buf]:close()
    end)
    state.flash_timers[buf] = nil
  end
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, ns_flash, 0, -1)
  end
end

local function clear_all_flashes()
  for buf, _ in pairs(state.flash_timers) do
    clear_flash_for_buf(buf)
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns_flash, 0, -1)
    end
  end
end

local function flash_ranges(buf, ranges, is_first_new)
  clear_flash_for_buf(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return nil end
  local max_line = vim.api.nvim_buf_line_count(buf)
  if max_line == 0 then return nil end

  -- Never paint an entire new file green: pulse just the top few lines briefly.
  if is_first_new then
    local last = math.min(max_line, 6)
    for l = 0, last - 1 do
      vim.api.nvim_buf_set_extmark(buf, ns_flash, l, 0, {
        line_hl_group = "PairFollowFlash",
        sign_text = "▎",
        sign_hl_group = "PairFollowFlashSign",
        priority = 20,
      })
    end
    local t = uv.new_timer()
    state.flash_timers[buf] = t
    t:start(FLASH_MS, 0, vim.schedule_wrap(function()
      clear_flash_for_buf(buf)
    end))
    return 1
  end

  local first = nil
  local flashed = 0
  local MAX_FLASH_LINES = 60
  for _, r in ipairs(ranges or {}) do
    local s = math.max(1, math.min(r[1], max_line))
    local e = math.max(s, math.min(r[2], max_line))
    first = first or s
    for l = s - 1, e - 1 do
      if flashed >= MAX_FLASH_LINES then break end
      vim.api.nvim_buf_set_extmark(buf, ns_flash, l, 0, {
        line_hl_group = "PairFollowFlash",
        sign_text = "▎",
        sign_hl_group = "PairFollowFlashSign",
        priority = 20,
      })
      flashed = flashed + 1
    end
  end

  if flashed > 0 then
    local t = uv.new_timer()
    state.flash_timers[buf] = t
    t:start(FLASH_MS, 0, vim.schedule_wrap(function()
      clear_flash_for_buf(buf)
    end))
  end
  return first
end

local function git_file_stats(root, rel)
  vim.fn.systemlist({ "git", "-C", root, "ls-files", "--error-unmatch", "--", rel })
  if vim.v.shell_error ~= 0 then
    return nil, true, 0, 0
  end
  local diff = vim.fn.systemlist({ "git", "-C", root, "diff", "-U0", "--", rel })
  local ranges, added, removed = {}, 0, 0
  for _, line in ipairs(diff) do
    local s, c = line:match("^@@ %-%d+,?%d* %+(%d+),?(%d*) @@")
    if s then
      local start_l, count = tonumber(s), c == "" and 1 or tonumber(c)
      if count > 0 then
        table.insert(ranges, { start_l, start_l + count - 1 })
      else
        table.insert(ranges, { math.max(1, start_l), math.max(1, start_l) })
      end
    elseif line:sub(1, 1) == "+" and line:sub(1, 3) ~= "+++" then
      added = added + 1
    elseif line:sub(1, 1) == "-" and line:sub(1, 3) ~= "---" then
      removed = removed + 1
    end
  end
  return ranges, false, added, removed
end

local function incremental_ranges(old_text, new_text)
  if not old_text or not new_text or old_text == new_text then return nil end
  local ok, hunks = pcall(vim.diff, old_text, new_text, { result_type = "indices" })
  if not ok or type(hunks) ~= "table" or #hunks == 0 then return nil end
  local ranges = {}
  for _, h in ipairs(hunks) do
    local start_b, count_b = h[3], h[4]
    if count_b > 0 then
      table.insert(ranges, { start_b, start_b + count_b - 1 })
    else
      local anchor = math.max(1, start_b)
      table.insert(ranges, { anchor, anchor })
    end
  end
  return ranges
end

local function refresh_gitsigns()
  vim.schedule(function()
    local ok, gs = pcall(require, "gitsigns")
    if ok and gs and gs.refresh then pcall(gs.refresh) end
  end)
end

-- ── Batch & Harpoon Management ───────────────────────────────────────────────

local function upsert_batch(rel, info)
  local idx = state.batch_idx[rel]
  local entry
  if idx and state.batch[idx] then
    entry = state.batch[idx]
  else
    entry = { rel = rel, added = 0, removed = 0, is_new = false, last_line = 1, updated_at = os.time() }
    table.insert(state.batch, entry)
    state.batch_idx[rel] = #state.batch
    if state.root then pcall(vim.cmd, "cd " .. vim.fn.fnameescape(state.root)) end
    local mark = harpoon_mark()
    if mark then pcall(mark.add_file, rel) end
  end
  if info then
    if info.added ~= nil then entry.added = info.added end
    if info.removed ~= nil then entry.removed = info.removed end
    if info.is_new ~= nil then entry.is_new = info.is_new end
    if info.last_line ~= nil then entry.last_line = info.last_line end
  end
  entry.updated_at = os.time()
  state.last_rel = rel
  return harpoon_slot(rel) or state.batch_idx[rel], entry
end

-- ── Inline Steer Notes Persistence & Virtual Text ────────────────────────────

local function steer_paths(root)
  root = root or current_root()
  local git_dir = root .. "/.git"
  local st = uv.fs_stat(git_dir)
  if st and st.type == "directory" then
    return git_dir .. "/pair-steer.jsonl", git_dir .. "/pair-steer.md"
  end
  local base = vim.fn.stdpath("state") .. "/pair_follow"
  vim.fn.mkdir(base, "p")
  local key = vim.fn.fnamemodify(root, ":t"):gsub("[^%w_-]", "_")
  return base .. "/" .. key .. "-steer.jsonl", base .. "/" .. key .. "-steer.md"
end

local function format_steer_one_line(note)
  local loc = string.format("@%s:%s", note.rel, line_range_label(note.l1, note.l2))
  local clean = trim((note.text or ""):gsub("%s+", " "))
  return string.format("[Pair steer %s] %s", loc, clean)
end

local function format_steer_markdown(notes)
  local out = { "# Pair Steer Notes", "" }
  for i, n in ipairs(notes) do
    local tag = n.status == "sent" and "[sent]" or "[pending]"
    table.insert(out, string.format("%d. %s `@%s:%s` — %s", i, tag, n.rel, line_range_label(n.l1, n.l2), n.text))
    if n.snippet and n.snippet ~= "" then
      table.insert(out, "   ```")
      for _, sl in ipairs(vim.split(n.snippet, "\n", { plain = true })) do
        table.insert(out, "   " .. sl)
      end
      table.insert(out, "   ```")
    end
  end
  return table.concat(out, "\n") .. "\n"
end

local function persist_notes()
  local jsonl_path, md_path = steer_paths()
  local jlines = {}
  for _, n in ipairs(state.notes) do
    local ok, encoded = pcall(vim.json.encode, n)
    if ok then table.insert(jlines, encoded) end
  end
  pcall(vim.fn.writefile, jlines, jsonl_path)
  local md_lines = vim.split(format_steer_markdown(state.notes), "\n", { plain = true })
  pcall(vim.fn.writefile, md_lines, md_path)
end

local function load_notes_for_root(root)
  state.notes = {}
  local jsonl_path = steer_paths(root)
  if vim.fn.filereadable(jsonl_path) ~= 1 then return end
  local ok, lines = pcall(vim.fn.readfile, jsonl_path)
  if not ok then return end
  local dirty = false
  for _, line in ipairs(lines) do
    if trim(line) ~= "" then
      local dok, obj = pcall(vim.json.decode, line)
      if dok and type(obj) == "table" and obj.rel and obj.text then
        -- Any in-flight or completed live-steer note from a previous session should not stick inline
        if obj.status == "applying" then
          obj.status = "failed"
          obj.hidden = true
          dirty = true
        elseif (obj.status == "applied" or obj.status == "answered" or obj.status == "failed") and not obj.hidden then
          obj.hidden = true
          dirty = true
        end
        table.insert(state.notes, obj)
      end
    end
  end
  if dirty then persist_notes() end
end

local function render_steer_marks_for_buf(buf)
  buf = buf or 0
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.api.nvim_buf_clear_namespace(buf, ns_steer, 0, -1)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then return end
  local rel = to_rel(name)
  local max_line = vim.api.nvim_buf_line_count(buf)
  if max_line == 0 then return end

  for _, n in ipairs(state.notes) do
    if n.rel == rel and not n.hidden then
      local line_idx = math.max(0, math.min((n.l1 or 1) - 1, max_line - 1))
      local icon, hl
      if n.status == "applying" then
        icon = SPINNER[state.steer_spin_frame] .. " applying"
        hl = "PairFollowNew"
      elseif n.status == "applied" then
        icon = "✓ applied"
        hl = "PairFollowSteerSent"
      elseif n.status == "sent" then
        icon = "✓ sent"
        hl = "PairFollowSteerSent"
      elseif n.status == "failed" then
        icon = "✕ failed"
        hl = "PairFollowStatDel"
      else
        icon = "💬 steer"
        hl = "PairFollowSteerQueued"
      end
      local preview = truncate_chars(n.text:gsub("\n", " "), 56)
      vim.api.nvim_buf_set_extmark(buf, ns_steer, line_idx, 0, {
        virt_text = { { string.format("   %s: %s", icon, preview), hl } },
        virt_text_pos = "eol",
        priority = 30,
      })
    end
  end
end

local function render_steer_marks_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      render_steer_marks_for_buf(buf)
    end
  end
end

-- ── Tmux Async Delivery ──────────────────────────────────────────────────────

local function send_to_tmux_pane(pane_id, text, on_done)
  if vim.fn.executable("tmux") ~= 1 then
    if on_done then on_done(false, "tmux not found") end
    return
  end
  local clean = trim(text:gsub("\n+", " "))
  vim.system({ "tmux", "send-keys", "-t", pane_id, "-l", "--", clean }, {}, function(res)
    if res.code ~= 0 then
      vim.schedule(function()
        if on_done then on_done(false, trim(res.stderr or "tmux send-keys failed")) end
      end)
      return
    end
    vim.schedule(function()
      vim.defer_fn(function()
        vim.system({ "tmux", "send-keys", "-t", pane_id, "Enter" }, {}, function(res2)
          vim.schedule(function()
            if on_done then on_done(res2.code == 0, trim(res2.stderr or "")) end
          end)
        end)
      end, 80)
    end)
  end)
end

function M.pick_tmux_target(on_selected)
  if vim.fn.executable("tmux") ~= 1 then
    notify("tmux is not installed or not in PATH", vim.log.levels.WARN)
    return
  end
  local fmt = "#{pane_id}\t#{session_name}:#{window_index}.#{pane_index}\t#{pane_current_command}\t#{pane_current_path}"
  vim.system({ "tmux", "list-panes", "-a", "-F", fmt }, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        notify("No running tmux server found (start your agent in tmux to bind a pane)", vim.log.levels.WARN)
        return
      end
      local self_pane = vim.env.TMUX_PANE
      local choices = {}
      for _, line in ipairs(vim.split(res.stdout or "", "\n", { plain = true })) do
        if trim(line) ~= "" then
          local id, loc, cmd, path = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t(.*)$")
          if id and id ~= self_pane then
            local is_agent = cmd:lower():match("claude") or cmd:lower():match("codex")
              or cmd:lower():match("agy") or cmd:lower():match("node") or cmd:lower():match("aider")
            table.insert(choices, {
              pane_id = id,
              cmd = cmd,
              score = is_agent and 1 or 0,
              label = string.format("%s [%s] %s (%s)", is_agent and "★" or " ", id, cmd, vim.fn.fnamemodify(path, ":t") .. " @ " .. loc),
            })
          end
        end
      end
      table.sort(choices, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.pane_id < b.pane_id
      end)
      table.insert(choices, { pane_id = nil, cmd = "unbind", score = -1, label = "Unbind tmux target (use queue + clipboard only)" })

      local pbuf = vim.api.nvim_create_buf(false, true)
      vim.bo[pbuf].bufhidden = "wipe"
      vim.bo[pbuf].buftype = "nofile"

      local plines = { "" }
      local phls = {}
      local row_to_choice = {}
      for idx, ch in ipairs(choices) do
        local num = idx <= 9 and string.format("[%d]", idx) or "   "
        local icon = ch.score == 1 and "★" or (ch.pane_id and "•" or "✕")
        local text = string.format("  %s %s  %s", num, icon, ch.pane_id and (ch.pane_id .. "  " .. ch.cmd .. "  " .. ch.label:gsub("^.-%(", "(")) or ch.label)
        table.insert(plines, text)
        local lidx = #plines - 1
        row_to_choice[#plines] = ch
        table.insert(phls, { lidx, 2, 2 + #num, "PairFollowSlot" })
        local icon_col = 2 + #num + 1
        local icon_hl = ch.score == 1 and "PairFollowStatAdd" or (ch.pane_id and "PairFollowDim" or "PairFollowStatDel")
        table.insert(phls, { lidx, icon_col, icon_col + #icon, icon_hl })
      end
      table.insert(plines, "")

      vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, plines)
      vim.bo[pbuf].modifiable = false
      for _, h in ipairs(phls) do
        pcall(vim.api.nvim_buf_set_extmark, pbuf, ns_ui, h[1], h[2], { end_col = h[3], hl_group = h[4] })
      end

      local pw, ph = float_dims(74, #plines, 48, 5)
      local pwin = vim.api.nvim_open_win(pbuf, true, {
        relative = "editor",
        row = math.floor((vim.o.lines - ph) / 2),
        col = math.floor((vim.o.columns - pw) / 2),
        width = pw,
        height = ph,
        style = "minimal",
        border = "rounded",
        title = { { " ⇄ Bind Tmux Agent Pane ", "PairFollowTealTitle" } },
        title_pos = "left",
        footer = build_footer({ { "⏎", "bind" }, { "1-9", "pick" }, { "j/k", "move" }, { "q", "cancel" } }, pw),
        footer_pos = "center",
        zindex = 62,
      })
      style_float(pwin, "PairFollowFloatBorder")
      vim.wo[pwin].cursorline = true
      pcall(vim.api.nvim_win_set_cursor, pwin, { 2, 0 })

      local function close_picker()
        if vim.api.nvim_win_is_valid(pwin) then pcall(vim.api.nvim_win_close, pwin, true) end
      end

      local function select_choice(choice)
        close_picker()
        if not choice then return end
        if not choice.pane_id then
          state.tmux_target = nil
          notify("PairFollow: unbound tmux target (notes go to queue + clipboard)")
        else
          state.tmux_target = { pane_id = choice.pane_id, label = choice.cmd .. " " .. choice.pane_id }
          notify("PairFollow: bound steer target → " .. choice.cmd .. " " .. choice.pane_id)
        end
        refresh_hud_idle()
        if on_selected then on_selected(state.tmux_target) end
      end

      local mopts = { buffer = pbuf, silent = true, nowait = true }
      vim.keymap.set("n", "q", close_picker, mopts)
      vim.keymap.set("n", "<Esc>", close_picker, mopts)
      vim.keymap.set("n", "<CR>", function()
        local l = vim.api.nvim_win_get_cursor(pwin)[1]
        select_choice(row_to_choice[l])
      end, mopts)
      vim.keymap.set("n", "j", function()
        local l = vim.api.nvim_win_get_cursor(pwin)[1]
        pcall(vim.api.nvim_win_set_cursor, pwin, { math.min(#plines - 1, l + 1), 0 })
      end, mopts)
      vim.keymap.set("n", "k", function()
        local l = vim.api.nvim_win_get_cursor(pwin)[1]
        pcall(vim.api.nvim_win_set_cursor, pwin, { math.max(2, l - 1), 0 })
      end, mopts)
      for n = 1, math.min(9, #choices) do
        vim.keymap.set("n", tostring(n), function() select_choice(choices[n]) end, mopts)
      end
    end)
  end)
end

-- ── Core File Follower & Watcher ─────────────────────────────────────────────

local refresh_panel -- forward declaration

local function ts_symbol_context(buf)
  local ok, node = pcall(vim.treesitter.get_node, { bufnr = buf })
  if not ok or not node then return nil end
  local SYM_TYPES = {
    function_declaration = true,
    function_definition = true,
    function_item = true,
    local_function = true,
    method_definition = true,
    method_declaration = true,
    class_declaration = true,
    class_definition = true,
    interface_declaration = true,
    struct_item = true,
    impl_item = true,
    type_declaration = true,
    arrow_function = true,
    function_expression = true,
  }
  local chain = {}
  local cur = node
  local depth = 0
  while cur and depth < 32 do
    depth = depth + 1
    local t = cur:type()
    if SYM_TYPES[t] then
      local name_node = cur:field("name")[1]
      if not name_node and (t == "arrow_function" or t == "function_expression") then
        local p = cur:parent()
        if p and (p:type() == "variable_declarator" or p:type() == "pair" or p:type() == "assignment_expression") then
          name_node = p:field("name")[1] or p:field("key")[1] or p:field("left")[1]
        end
      end
      if name_node then
        local ok_txt, txt = pcall(vim.treesitter.get_node_text, name_node, buf)
        if ok_txt and txt and txt ~= "" then
          txt = trim(txt:gsub("\n.*", ""))
          if txt ~= "" and #chain < 2 then
            table.insert(chain, 1, txt)
          end
        end
      end
    end
    cur = cur:parent()
  end
  if #chain == 0 then return nil end
  return table.concat(chain, " › ")
end

local function update_code_winbar(win)
  win = win or vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) then return end
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg and cfg.relative and cfg.relative ~= "" then return end
  if active_diffview and active_diffview() ~= nil then return end
  local buf = vim.api.nvim_win_get_buf(win)
  if vim.bo[buf].buftype ~= "" or is_tree_sidebar_buf(buf) then return end

  if not state.active then
    if state.winbar_wins and state.winbar_wins[win] then
      vim.wo[win].winbar = ""
      state.winbar_wins[win] = nil
    end
    return
  end

  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then return end
  local root = current_root()
  local repo = vim.fn.fnamemodify(root, ":t")
  local rel = to_rel(name, root) or vim.fn.fnamemodify(name, ":t")
  local dir = vim.fn.fnamemodify(rel, ":h")
  local base = vim.fn.fnamemodify(rel, ":t")
  local esc = function(s) return (s or ""):gsub("%%", "%%%%") end

  local crumb = "%#PairDiffWinbarDim#  " .. esc(repo) .. " › "
  if dir and dir ~= "" and dir ~= "." then
    crumb = crumb .. esc(dir:gsub("/", " › ")) .. " › "
  end
  crumb = crumb .. "%#PairDiffWinbarFile#" .. esc(base)

  local sym = ts_symbol_context(buf)
  if sym then
    crumb = crumb .. "%#PairDiffWinbarDim#  ›  %#PairDiffWinbarRev#" .. esc(sym)
  end
  crumb = crumb .. "%#PairDiffWinbar#%="

  state.winbar_wins = state.winbar_wins or {}
  state.winbar_wins[win] = true
  vim.wo[win].winbar = crumb
end

local function clear_code_winbars()
  if not state.winbar_wins then return end
  for win, _ in pairs(state.winbar_wins) do
    if vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].buftype == "" and not is_tree_sidebar_buf(buf) then
        pcall(function() vim.wo[win].winbar = "" end)
      end
    end
  end
  state.winbar_wins = {}
end

local function find_nerdtree_win()
  local nt_name = vim.t.NERDTreeBufName
  if nt_name and nt_name ~= "" then
    local w = vim.fn.bufwinid(nt_name)
    if w and w ~= -1 and vim.api.nvim_win_is_valid(w) then return w end
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.bo[b].filetype == "nerdtree" or vim.api.nvim_buf_get_name(b):find("NERD_tree_", 1, true) ~= nil then
      return w
    end
  end
  return nil
end

local function refresh_nerdtree_silent(force)
  local nt_win = find_nerdtree_win()
  if not nt_win then
    state.nt_refresh_pending = false
    return false
  end
  if not force then
    local mode = vim.api.nvim_get_mode().mode or "n"
    local cur_cfg = vim.api.nvim_win_get_config(0)
    if mode:sub(1, 1) ~= "n" or (cur_cfg and cur_cfg.relative and cur_cfg.relative ~= "") then
      state.nt_refresh_pending = true
      return false
    end
    if (uv.now() - (state.nt_last_refresh_ms or 0)) < 300 then
      return false
    end
  end
  local ok = pcall(vim.api.nvim_win_call, nt_win, function()
    if vim.fn.exists("b:NERDTree") == 1 then
      local view = vim.fn.winsaveview()
      vim.cmd("silent! call b:NERDTree.root.refresh()")
      vim.cmd("silent! call b:NERDTree.render()")
      pcall(vim.fn.winrestview, view)
    end
  end)
  if ok then
    state.nt_last_refresh_ms = uv.now()
    state.nt_refresh_pending = false
  end
  return ok
end

local function schedule_nerdtree_refresh(delay_ms)
  if not find_nerdtree_win() then return end
  if not state.nt_debounce then
    state.nt_debounce = uv.new_timer()
  end
  state.nt_debounce:stop()
  state.nt_debounce:start(delay_ms or 350, 0, vim.schedule_wrap(function()
    refresh_nerdtree_silent(false)
  end))
end

local function stop_nerdtree_watcher()
  for _, h in ipairs({ state.nt_watcher, state.nt_debounce }) do
    if h then
      pcall(function()
        h:stop()
        h:close()
      end)
    end
  end
  state.nt_watcher = nil
  state.nt_watcher_root = nil
  state.nt_debounce = nil
end

local function ensure_nerdtree_watcher()
  local nt_win = find_nerdtree_win()
  if not nt_win then
    stop_nerdtree_watcher()
    return
  end
  local nt_root = nil
  pcall(vim.api.nvim_win_call, nt_win, function()
    if vim.fn.exists("b:NERDTree") == 1 then
      nt_root = vim.fn.eval("b:NERDTree.root.path.str()")
    end
  end)
  if not nt_root or nt_root == "" or vim.fn.isdirectory(nt_root) ~= 1 then return end
  if state.nt_watcher and state.nt_watcher_root == nt_root then return end

  stop_nerdtree_watcher()
  local w = uv.new_fs_event()
  if not w then return end
  local ok = pcall(w.start, w, nt_root, { recursive = true }, function(err, fname)
    if err or not fname then return end
    local rel = tostring(fname):gsub("\\", "/"):gsub("^/+", "")
    if ignored(rel) then return end
    vim.schedule(function()
      schedule_nerdtree_refresh(350)
    end)
  end)
  if ok then
    state.nt_watcher = w
    state.nt_watcher_root = nt_root
  else
    pcall(function() w:close() end)
  end
end

local function reveal_in_nerdtree(code_win)
  if vim.fn.exists(":NERDTreeFind") ~= 2 then return end
  local nt_win = find_nerdtree_win()
  if not nt_win then return end
  -- Refresh root first so brand-new files/folders created by an agent exist in NERDTree before revealing
  refresh_nerdtree_silent(true)
  state.self_nav_until = uv.now() + 500
  pcall(vim.cmd, "silent! NERDTreeFind")
  if code_win and vim.api.nvim_win_is_valid(code_win) then
    pcall(vim.api.nvim_set_current_win, code_win)
  end
end

local function stat_sig(st)
  if not st or not st.mtime then return nil end
  return string.format("%d:%d:%d", st.mtime.sec or 0, st.mtime.nsec or 0, st.size or 0)
end

local function maybe_start_new_pass()
  if not state.active or not state.root then return end
  local now_sec = os.time()
  local cur_head = git_head_sha(state.root)
  local head_changed = (state.pass_head_sha ~= nil and cur_head ~= nil and cur_head ~= state.pass_head_sha)
  local idle_elapsed = (state.last_agent_write_at ~= nil and (now_sec - state.last_agent_write_at) >= PASS_IDLE_SEC)

  if #state.batch > 0 and (head_changed or idle_elapsed) then
    state.pass_num = (state.pass_num or 1) + 1
    state.batch = {}
    state.batch_idx = {}
    state.last_rel = nil
    state.queued_jump = nil
    clear_harpoon_for_repo(state.root)
    local reason = head_changed and "new commit" or "new run"
    notify(string.format("● Pass #%d (%s) — cleared previous Harpoon slots", state.pass_num, reason))
  end
  state.pass_head_sha = cur_head or state.pass_head_sha
  state.last_agent_write_at = now_sec
end

local function follow_file(rel, should_jump)
  if not state.active or not state.root then return end
  if is_git_ignored(state.root, rel) then return end
  local abs = state.root .. "/" .. rel
  local stat = uv.fs_stat(abs)
  if not stat or stat.type ~= "file" then return end
  if is_binary_file(abs) then return end

  state.file_mtimes[rel] = stat_sig(stat)

  -- Only run synchronous git diff stats for the file we are jumping to (keeps big bursts instant)
  local git_ranges, is_new, added, removed = nil, nil, nil, nil
  if should_jump then
    git_ranges, is_new, added, removed = git_file_stats(state.root, rel)
  end
  local slot, entry = upsert_batch(rel, should_jump and {
    added = added,
    removed = removed,
    is_new = is_new,
  } or nil)

  if not should_jump then
    refresh_hud_idle()
    if refresh_panel then refresh_panel() end
    return
  end

  if state.paused then
    state.queued_jump = rel
    refresh_hud_idle("paused")
    if refresh_panel then refresh_panel() end
    return
  end

  -- Respect a brief grace period if user manually flipped buffers (e.g. <Space>1-9 in Harpoon)
  if uv.now() < (state.user_nav_until or 0) then
    state.queued_jump = rel
    refresh_hud_idle()
    if refresh_panel then refresh_panel() end
    return
  end

  local busy, reason = user_is_busy()
  if busy then
    if reason == "diffview" then
      local dv = active_diffview and active_diffview() or nil
      if dv and dv.update_files then pcall(dv.update_files, dv) end
      refresh_hud_idle("Diffview updated")
      if refresh_panel then refresh_panel() end
      return
    end
    state.queued_jump = rel
    local msg = reason == "modified"
      and ("unsaved edits · queued " .. vim.fn.fnamemodify(rel, ":t"))
      or nil
    if reason == "modified" then
      render_hud("✎ UNSAVED", msg, "pause")
    else
      refresh_hud_idle()
    end
    if refresh_panel then refresh_panel() end
    return
  end

  -- Ensure we open in a real code window (never stuck inside NERDTree after `nvim .`)
  state.self_nav_until = uv.now() + 500
  local target_win = ensure_code_win()
  if target_win and vim.api.nvim_win_is_valid(target_win) and target_win ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_set_current_win(target_win)
  end

  -- Snapshot before reload if currently loaded in any buffer
  local prev_text = state.snapshots[rel]
  local existing_buf = vim.fn.bufnr(abs)
  if not prev_text and existing_buf ~= -1 and vim.api.nvim_buf_is_loaded(existing_buf) then
    prev_text = buf_text(existing_buf)
  end

  vim.opt.autoread = true
  if vim.api.nvim_buf_get_name(0) == abs then
    pcall(vim.cmd, "silent! edit!")
  else
    pcall(vim.cmd, "silent! edit " .. vim.fn.fnameescape(abs))
  end

  local new_text = buf_text(0)
  local inc_ranges = incremental_ranges(prev_text, new_text)
  if new_text then state.snapshots[rel] = new_text end

  local is_first_new = is_new and (prev_text == nil)
  local ranges_to_flash = inc_ranges or git_ranges
  local target = flash_ranges(0, ranges_to_flash, is_first_new)
  if target then
    entry.last_line = target
    pcall(vim.api.nvim_win_set_cursor, 0, { target, 0 })
    pcall(vim.cmd, "normal! zz")
  end

  render_steer_marks_for_buf(0)
  refresh_gitsigns()

  local code_win = vim.api.nvim_get_current_win()
  update_code_winbar(code_win)
  reveal_in_nerdtree(code_win)

  refresh_hud_idle()
  if refresh_panel then refresh_panel() end
end

local poll_git_changes -- forward declaration

local function flush_files(files)
  if #files == 0 or not state.active or not state.root then return end
  -- Filter to real existing non-binary, non-gitignored files FIRST so junk/dirs never trigger
  -- a new pass or steal `should_jump` from actual code edits.
  local valid = {}
  local saw_dir = false
  for _, rel in ipairs(files) do
    local abs = state.root .. "/" .. rel
    local st = uv.fs_stat(abs)
    if st and st.type == "file" and not is_git_ignored(state.root, rel) and not is_binary_file(abs) then
      table.insert(valid, rel)
    elseif st and st.type == "directory" and not ignored(rel) then
      saw_dir = true
    end
  end
  if #valid > 0 then
    maybe_start_new_pass()
    for i, rel in ipairs(valid) do
      follow_file(rel, i == #valid)
    end
  end
  if saw_dir and poll_git_changes then
    poll_git_changes(false)
  end
  if #valid > 0 or saw_dir then
    schedule_nerdtree_refresh(300)
  end
end

local function flush_pending_queue()
  local queue = state.pending_queue
  state.pending_queue = {}
  state.pending_set = {}
  state.pending_since = nil
  flush_files(queue)
end

-- Async safety-net sweep: catches macOS FSEvents directory-coalesced writes & atomic renames
poll_git_changes = function(seed_only)
  if not state.active or not state.root or state.poll_in_flight then return end
  state.poll_in_flight = true
  local root = state.root
  vim.system({ "git", "--no-optional-locks", "-C", root, "status", "--porcelain", "-uall" }, { text = true }, function(res)
    vim.schedule(function()
      state.poll_in_flight = false
      if not state.active or state.root ~= root or res.code ~= 0 then return end
      local changed = {}
      for _, line in ipairs(vim.split(res.stdout or "", "\n", { plain = true })) do
        if #line >= 4 then
          local path = line:sub(4)
          -- Handle renames: "old -> new"
          local renamed = path:match(" %-> (.+)$")
          if renamed then path = renamed end
          if path:sub(1, 1) == '"' and path:sub(-1) == '"' then
            path = path:sub(2, -2):gsub('\\"', '"'):gsub("\\\\", "\\")
          end
          local rel = path:gsub("\\", "/")
          if not ignored(rel) then
            local abs = root .. "/" .. rel
            local st = uv.fs_stat(abs)
            if st and st.type == "file" then
              local sig = stat_sig(st)
              local prev_sig = state.file_mtimes[rel]
              if seed_only then
                state.file_mtimes[rel] = sig
              elseif sig ~= prev_sig then
                local self_ts = state.last_self_write[rel]
                if self_ts and (uv.now() - self_ts) < 900 then
                  state.file_mtimes[rel] = sig
                else
                  state.file_mtimes[rel] = sig
                  table.insert(changed, { rel = rel, mtime = (st.mtime.sec or 0) * 1e9 + (st.mtime.nsec or 0) })
                end
              end
            end
          end
        end
      end
      if #changed > 0 then
        -- Sort oldest -> newest so we record every file and jump to the most recently written one
        table.sort(changed, function(a, b) return a.mtime < b.mtime end)
        local rels = {}
        for _, c in ipairs(changed) do table.insert(rels, c.rel) end
        flush_files(rels)
      end
    end)
  end)
end

local function stop_watcher()
  for _, h in ipairs({ state.debounce, state.watcher, state.poll_timer }) do
    if h then
      pcall(function()
        h:stop()
        h:close()
      end)
    end
  end
  state.debounce, state.watcher, state.poll_timer = nil, nil, nil
  state.poll_in_flight = false
  state.pending_queue = {}
  state.pending_set = {}
  state.pending_since = nil
end

function M.start(root)
  stop_watcher()
  state.root = root or git_root()
  state.prev_autochdir = vim.o.autochdir
  vim.o.autochdir = false -- keeps Harpoon marks anchored to repo root
  pcall(vim.cmd, "cd " .. vim.fn.fnameescape(state.root))
  state.active = true
  state.paused = false
  state.queued_jump = nil
  state.file_mtimes = {}
  state.ignore_cache = {}
  state.batch = {}
  state.batch_idx = {}
  state.last_rel = nil
  state.pass_num = 1
  state.pass_head_sha = git_head_sha(state.root)
  state.last_agent_write_at = nil
  state.user_nav_until = 0
  state.self_nav_until = 0
  clear_harpoon_for_repo(state.root)
  vim.opt.autoread = true

  load_notes_for_root(state.root)
  render_steer_marks_all()

  -- Capture snapshot of the currently visible buffer so its very next agent edit diffs cleanly
  local cur_name = vim.api.nvim_buf_get_name(0)
  if cur_name ~= "" then
    local cur_rel = to_rel(cur_name, state.root)
    local txt = buf_text(0)
    if cur_rel and txt then state.snapshots[cur_rel] = txt end
  end

  local fs_ev, timer, poll = uv.new_fs_event(), uv.new_timer(), uv.new_timer()
  state.watcher, state.debounce, state.poll_timer = fs_ev, timer, poll
  local ok = pcall(fs_ev.start, fs_ev, state.root, { recursive = true }, function(err, fname)
    if err or not fname or not state.active then return end
    local rel = tostring(fname):gsub("\\", "/"):gsub("^/+", "")
    if ignored(rel) then return end
    local self_ts = state.last_self_write[rel]
    if self_ts and (uv.now() - self_ts) < 700 then return end
    if not state.pending_set[rel] then
      state.pending_set[rel] = true
      table.insert(state.pending_queue, rel)
    else
      -- Move most recently touched file to the end so we jump to the latest write
      for i, existing in ipairs(state.pending_queue) do
        if existing == rel then
          table.remove(state.pending_queue, i)
          break
        end
      end
      table.insert(state.pending_queue, rel)
    end
    local now = uv.now()
    if not state.pending_since then
      state.pending_since = now
      timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(flush_pending_queue))
    elseif (now - state.pending_since) < MAX_BURST_WAIT_MS then
      timer:stop()
      timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(flush_pending_queue))
    end
  end)

  if not ok then
    stop_watcher()
    state.active = false
    notify("PairFollow: fs_event failed on " .. state.root, vim.log.levels.ERROR)
    return
  end

  -- Seed current dirty mtimes and start lightweight async poll fallback for FSEvents coalesced bursts
  poll_git_changes(true)
  poll:start(POLL_MS, POLL_MS, vim.schedule_wrap(function()
    poll_git_changes(false)
  end))

  local repo = vim.fn.fnamemodify(state.root, ":t")
  update_code_winbar(vim.api.nvim_get_current_win())
  refresh_hud_idle("watching")
  notify(string.format("● PairFollow ON — %s  (<Space>pt hub · pa ask · pe explain · ps steer)", repo))
end

function M.stop()
  state.active = false
  state.paused = false
  stop_watcher()
  clear_all_flashes()
  clear_code_winbars()
  if state.prev_autochdir ~= nil then
    vim.o.autochdir = state.prev_autochdir
    state.prev_autochdir = nil
  end
  close_hud()
  if refresh_panel then refresh_panel() end
  notify("○ PairFollow OFF")
end

function M.toggle()
  if state.active then M.stop() else M.start() end
end

function M.toggle_pause()
  if not state.active then
    M.start()
    return
  end
  state.paused = not state.paused
  if state.paused then
    refresh_hud_idle("auto-jump paused")
    notify("◐ PairFollow PAUSED — still tracking files (press p in <Space>pt to resume)")
  else
    refresh_hud_idle("resumed")
    notify("● PairFollow RESUMED — auto-jump active")
    if state.queued_jump then
      local target = state.queued_jump
      state.queued_jump = nil
      follow_file(target, true)
    end
  end
  if refresh_panel then refresh_panel() end
end

function M.clear()
  state.batch = {}
  state.batch_idx = {}
  state.snapshots = {}
  state.ignore_cache = {}
  state.last_rel = nil
  state.last_agent_write_at = nil
  state.queued_jump = nil
  state.notes = {}
  persist_notes()
  clear_harpoon_for_repo(current_root())
  clear_all_flashes()
  render_steer_marks_all()
  if state.active then refresh_hud_idle("batch cleared") end
  if refresh_panel then refresh_panel() end
  notify("PairFollow: batch, Harpoon marks & steer notes cleared")
end

local function jump_to_entry(entry, override_line)
  if not entry or not entry.rel then return end
  local abs = current_root() .. "/" .. entry.rel
  local win = find_normal_win()
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
  end
  pcall(vim.cmd, "silent! edit " .. vim.fn.fnameescape(abs))
  local line = override_line or entry.last_line or 1
  local max_l = vim.api.nvim_buf_line_count(0)
  if max_l > 0 then
    pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, math.min(line, max_l)), 0 })
    pcall(vim.cmd, "normal! zz")
  end
  render_steer_marks_for_buf(0)
end

function M.nav_batch(delta)
  if #state.batch == 0 then
    notify("PairFollow: no files touched in this pass yet")
    return
  end
  local cur_rel = to_rel(vim.api.nvim_buf_get_name(0))
  local cur_idx = cur_rel and state.batch_idx[cur_rel] or nil
  local next_idx
  if not cur_idx then
    next_idx = delta > 0 and 1 or #state.batch
  else
    next_idx = ((cur_idx - 1 + delta) % #state.batch) + 1
  end
  jump_to_entry(state.batch[next_idx])
end

-- ── Async Line Steering (Floating Prompt + Queue + Inline Pin + Tmux/Clip) ───

active_diffview = function()
  local ok, lib = pcall(require, "diffview.lib")
  if not ok or not lib or not lib.get_current_view then return nil end
  local okv, view = pcall(lib.get_current_view)
  return okv and view or nil
end

local function resolve_buffer_location(buf, name)
  local dv = active_diffview()
  local in_diffview = dv ~= nil or name:sub(1, 11) == "diffview://"
  if name:sub(1, 11) == "diffview://" then
    if name:find("DiffviewFilePanel", 1, true) or name:find("DiffviewFileHistoryPanel", 1, true) then
      return nil
    end
    local root = (dv and dv.adapter and dv.adapter.ctx and dv.adapter.ctx.toplevel) or current_root()
    local rel = dv and dv.cur_entry and dv.cur_entry.path or nil
    if not rel then
      rel = name:match("^diffview://.-/%.git/[^/]+/(.+)$")
    end
    if not rel or rel == "null" then return nil end
    return {
      rel = rel,
      abs = root .. "/" .. rel,
      root = root,
      in_diffview = true,
    }
  end
  if name == "" then return nil end
  local root = (dv and dv.adapter and dv.adapter.ctx and dv.adapter.ctx.toplevel) or current_root()
  return {
    rel = to_rel(name, root),
    abs = name,
    root = root,
    in_diffview = in_diffview,
  }
end

local function capture_target_range(is_visual)
  local buf = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(buf)
  local loc = resolve_buffer_location(buf, name)
  if not loc or not loc.rel then
    notify("Open a file (or Diffview pane) first to steer or explain", vim.log.levels.WARN)
    return nil
  end
  local l1, l2
  if is_visual then
    local a = vim.fn.line("v")
    local b = vim.fn.line(".")
    l1, l2 = math.min(a, b), math.max(a, b)
    -- Exit visual mode cleanly before opening float
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    vim.api.nvim_feedkeys(esc, "nx", false)
  else
    l1 = vim.api.nvim_win_get_cursor(0)[1]
    l2 = l1
  end
  local max_l = vim.api.nvim_buf_line_count(buf)
  l1 = math.max(1, math.min(l1, max_l))
  l2 = math.max(l1, math.min(l2, max_l))
  local snippet_lines = vim.api.nvim_buf_get_lines(buf, l1 - 1, math.min(l2, l1 + 11), false)
  return {
    buf = buf,
    abs = loc.abs,
    rel = loc.rel,
    root = loc.root,
    ft = vim.bo[buf].filetype ~= "" and vim.bo[buf].filetype or (vim.filetype.match({ filename = loc.abs }) or ""),
    l1 = l1,
    l2 = l2,
    snippet = table.concat(snippet_lines, "\n"),
    in_diffview = loc.in_diffview,
  }
end

local function settings_path()
  local base = vim.fn.stdpath("state") .. "/pair_follow"
  vim.fn.mkdir(base, "p")
  return base .. "/settings.json"
end

local function load_settings()
  local path = settings_path()
  if vim.fn.filereadable(path) ~= 1 then return end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or #lines == 0 then return end
  local dok, obj = pcall(vim.json.decode, table.concat(lines, "\n"))
  if dok and type(obj) == "table" then
    if type(obj.cli) == "string" and obj.cli ~= "" then state.cli = obj.cli end
    if type(obj.model) == "string" and obj.model ~= "" then state.model = obj.model end
  end
end

local function save_settings()
  local ok, encoded = pcall(vim.json.encode, { cli = state.cli or "", model = state.model or "" })
  if ok then
    pcall(vim.fn.writefile, { encoded }, settings_path())
  end
end

load_settings()

local function detect_cli()
  local pref = vim.g.pair_follow_cli or state.cli
  local order = pref and { pref, "claude", "agy", "codex" } or { "claude", "agy", "codex" }
  for _, bin in ipairs(order) do
    if bin and bin ~= "" and vim.fn.executable(bin) == 1 then return bin end
  end
  return nil
end

local function active_model()
  local m = vim.g.pair_follow_model
  if type(m) == "string" and trim(m) ~= "" then return trim(m) end
  if type(state.model) == "string" and trim(state.model) ~= "" then return trim(state.model) end
  return nil
end

local function active_cli_label()
  local cli = detect_cli()
  if not cli then return "no cli" end
  local base_cli = vim.fn.fnamemodify(cli, ":t")
  local m = active_model()
  return m and (base_cli .. " · " .. m) or base_cli
end

local function prompt_custom_model(cli, on_selected)
  local width = float_dims(62, 1, 40, 1)
  local cbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[cbuf].bufhidden = "wipe"
  vim.bo[cbuf].buftype = "nofile"
  if state.cli == cli and state.model then
    vim.api.nvim_buf_set_lines(cbuf, 0, -1, false, { state.model })
  end

  local cwin = vim.api.nvim_open_win(cbuf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - 4) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = {
      { " ⚡ Custom Model ", "PairFollowTealTitle" },
      { " " .. cli .. " ", "PairFollowTitleLoc" },
    },
    title_pos = "left",
    footer = build_footer({ { "⏎", "set (blank = default)" }, { "Esc", "cancel" } }, width),
    footer_pos = "center",
    zindex = 65,
  })
  style_float(cwin, "PairFollowBlueBorder", { pad_left = true })

  local closed = false
  local function close_c()
    if closed then return end
    closed = true
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(cwin) then pcall(vim.api.nvim_win_close, cwin, true) end
  end

  local function submit_c()
    local lines = vim.api.nvim_buf_is_valid(cbuf) and vim.api.nvim_buf_get_lines(cbuf, 0, -1, false) or {}
    local val = trim(table.concat(lines, " "))
    close_c()
    state.cli = cli
    state.model = val ~= "" and val or nil
    save_settings()
    if refresh_panel then refresh_panel() end
    notify("⚡ Pair harness set → " .. active_cli_label())
    if on_selected then on_selected(state.cli, state.model) end
  end

  local mopts = { buffer = cbuf, silent = true, nowait = true }
  vim.keymap.set({ "i", "n" }, "<CR>", submit_c, mopts)
  vim.keymap.set({ "i", "n" }, "<Esc>", close_c, mopts)
  vim.keymap.set("n", "q", close_c, mopts)
  vim.cmd("startinsert!")
end

function M.pick_model(on_selected)
  local presets = {}
  if vim.fn.executable("claude") == 1 then
    table.insert(presets, { cli = "claude", model = nil,      desc = "Claude Code (default)" })
    table.insert(presets, { cli = "claude", model = "haiku",  desc = "Claude Code · haiku (fastest)" })
    table.insert(presets, { cli = "claude", model = "sonnet", desc = "Claude Code · sonnet (balanced)" })
    table.insert(presets, { cli = "claude", model = "opus",   desc = "Claude Code · opus (deepest)" })
  end
  if vim.fn.executable("agy") == 1 then
    table.insert(presets, { cli = "agy",    model = nil,      desc = "Antigravity CLI (default)" })
  end
  if vim.fn.executable("codex") == 1 then
    table.insert(presets, { cli = "codex",  model = nil,       desc = "Codex CLI (default)" })
    table.insert(presets, { cli = "codex",  model = "gpt-5.4", desc = "Codex CLI · gpt-5.4" })
    table.insert(presets, { cli = "codex",  model = "o4-mini", desc = "Codex CLI · o4-mini (fast)" })
  end
  if #presets == 0 then
    notify("No supported AI CLIs found on PATH (claude, agy, codex)", vim.log.levels.WARN)
    return
  end

  local cur_cli = detect_cli()
  local cur_model = active_model()

  local pbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[pbuf].bufhidden = "wipe"
  vim.bo[pbuf].buftype = "nofile"

  local plines = { "" }
  local phls = {}
  local row_to_preset = {}
  local initial_row = 2

  for idx, p in ipairs(presets) do
    local is_cur = (p.cli == cur_cli and p.model == cur_model)
    local num = idx <= 9 and string.format("[%d]", idx) or "   "
    local dot = is_cur and "●" or " "
    local tag = p.model and (p.cli .. " · " .. p.model) or p.cli
    local pad = string.rep(" ", math.max(2, 20 - vim.fn.strdisplaywidth(tag)))
    local line = string.format("  %s %s  %s%s%s", num, dot, tag, pad, p.desc)
    table.insert(plines, line)
    local lidx = #plines - 1
    row_to_preset[#plines] = p
    if is_cur then initial_row = #plines end
    table.insert(phls, { lidx, 2, 2 + #num, "PairFollowSlot" })
    local dot_col = 2 + #num + 1
    if is_cur then
      table.insert(phls, { lidx, dot_col, dot_col + #dot, "PairFollowStatAdd" })
    end
    local tag_col = dot_col + #dot + 2
    table.insert(phls, { lidx, tag_col, tag_col + #tag, is_cur and "PairFollowRepo" or "PairFollowKeyAccent" })
    table.insert(phls, { lidx, tag_col + #tag, #line, "PairFollowDim" })
  end
  table.insert(plines, "")

  vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, plines)
  vim.bo[pbuf].modifiable = false
  for _, h in ipairs(phls) do
    pcall(vim.api.nvim_buf_set_extmark, pbuf, ns_ui, h[1], h[2], { end_col = h[3], hl_group = h[4] })
  end

  local pw, ph = float_dims(72, #plines, 50, 6)
  local pwin = vim.api.nvim_open_win(pbuf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - ph) / 2),
    col = math.floor((vim.o.columns - pw) / 2),
    width = pw,
    height = ph,
    style = "minimal",
    border = "rounded",
    title = {
      { " ⚡ Harness & Model ", "PairFollowTealTitle" },
      { " " .. active_cli_label() .. " ", "PairFollowTitleLoc" },
    },
    title_pos = "left",
    footer = build_footer({ { "⏎", "select" }, { "1-9", "pick" }, { "c", "custom model" }, { "q", "cancel" } }, pw),
    footer_pos = "center",
    zindex = 62,
  })
  style_float(pwin, "PairFollowFloatBorder")
  vim.wo[pwin].cursorline = true
  pcall(vim.api.nvim_win_set_cursor, pwin, { initial_row, 0 })

  local function close_picker()
    if vim.api.nvim_win_is_valid(pwin) then pcall(vim.api.nvim_win_close, pwin, true) end
  end

  local function apply_choice(choice)
    close_picker()
    if not choice then return end
    state.cli = choice.cli
    state.model = choice.model
    save_settings()
    if refresh_panel then refresh_panel() end
    notify("⚡ Pair harness set → " .. active_cli_label())
    if on_selected then on_selected(state.cli, state.model) end
  end

  local mopts = { buffer = pbuf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close_picker, mopts)
  vim.keymap.set("n", "<Esc>", close_picker, mopts)
  vim.keymap.set("n", "<CR>", function()
    local l = vim.api.nvim_win_get_cursor(pwin)[1]
    apply_choice(row_to_preset[l])
  end, mopts)
  vim.keymap.set("n", "c", function()
    local l = vim.api.nvim_win_get_cursor(pwin)[1]
    local ch = row_to_preset[l] or presets[1]
    close_picker()
    prompt_custom_model(ch.cli, on_selected)
  end, mopts)
  vim.keymap.set("n", "j", function()
    local l = vim.api.nvim_win_get_cursor(pwin)[1]
    pcall(vim.api.nvim_win_set_cursor, pwin, { math.min(#plines - 1, l + 1), 0 })
  end, mopts)
  vim.keymap.set("n", "k", function()
    local l = vim.api.nvim_win_get_cursor(pwin)[1]
    pcall(vim.api.nvim_win_set_cursor, pwin, { math.max(2, l - 1), 0 })
  end, mopts)
  for n = 1, math.min(9, #presets) do
    vim.keymap.set("n", tostring(n), function() apply_choice(presets[n]) end, mopts)
  end
end

local show_sidekick_result_popup -- forward declaration

local function format_numbered_context(source_lines, l1, l2, radius)
  radius = radius or 35
  local max_l = #source_lines
  if max_l == 0 then return {} end
  local numbered = {}
  local c1 = math.max(1, l1 - radius)
  local c2 = math.min(max_l, l2 + radius)
  -- Include top-of-file imports/declarations when focus is further down the file
  if c1 > 30 then
    local top_end = math.min(25, c1 - 1)
    for ln = 1, top_end do
      table.insert(numbered, string.format("   %4d | %s", ln, source_lines[ln] or ""))
    end
    table.insert(numbered, "     ... | ...")
  end
  for ln = c1, c2 do
    local marker = (ln >= l1 and ln <= l2) and ">>" or "  "
    table.insert(numbered, string.format("%s %4d | %s", marker, ln, source_lines[ln] or ""))
  end
  return numbered
end

local function build_steer_edit_prompt(ctx, instruction)
  local source_lines = {}
  local real_buf = ctx.abs and vim.fn.bufnr(ctx.abs) or -1
  if real_buf ~= -1 and vim.api.nvim_buf_is_loaded(real_buf) then
    source_lines = vim.api.nvim_buf_get_lines(real_buf, 0, -1, false)
  elseif ctx.abs and vim.fn.filereadable(ctx.abs) == 1 then
    local ok, fl = pcall(vim.fn.readfile, ctx.abs)
    if ok and type(fl) == "table" then source_lines = fl end
  end
  local numbered = format_numbered_context(source_lines, ctx.l1, ctx.l2, 35)
  return table.concat({
    "Apply the user's live code-steering instruction directly to the file below.",
    "File path: " .. ctx.abs,
    string.format("Focus lines: %s:%s", ctx.rel, line_range_label(ctx.l1, ctx.l2)),
    "",
    "Instruction: " .. instruction,
    "",
    "Context (`>>` marks the target lines):",
    "```" .. (ctx.ft or ""),
    table.concat(numbered, "\n"),
    "```",
    "",
    "Rules:",
    "- Edit ONLY " .. ctx.abs .. " with the minimal change needed to satisfy the instruction.",
    "- Preserve formatting and surrounding code style.",
    "- You may use Read/Grep/Glob if you need to check definitions or conventions elsewhere in the repo.",
    "- Do NOT run shell commands, tests, or edit other files.",
    "- If the instruction is purely a question rather than an edit request, do NOT edit the file; answer concisely in Markdown instead.",
    "- Otherwise, reply with a single short sentence summarizing the edit made.",
  }, "\n")
end

local function sync_buffer_from_disk(abs, rel, after_lines, before_text, after_text)
  local inc_ranges = incremental_ranges(before_text, after_text)
  state.last_self_write[rel] = uv.now()
  state.snapshots[rel] = after_text

  local real_buf = vim.fn.bufnr(abs)
  if real_buf ~= -1 and vim.api.nvim_buf_is_loaded(real_buf) and not vim.bo[real_buf].modified then
    -- Apply via nvim_buf_set_lines so normal Vim `u` cleanly undoes the live steer edit
    local was_mod = vim.bo[real_buf].modifiable
    vim.bo[real_buf].modifiable = true
    pcall(vim.api.nvim_buf_set_lines, real_buf, 0, -1, false, after_lines)
    vim.bo[real_buf].modifiable = was_mod
    vim.api.nvim_buf_call(real_buf, function()
      pcall(vim.cmd, "silent! noautocmd write!")
    end)
    if inc_ranges then
      flash_ranges(real_buf, inc_ranges, false)
    end
  end

  refresh_gitsigns()
  local dv = active_diffview()
  if dv and dv.update_files then
    pcall(dv.update_files, dv)
  end
  return dv ~= nil and state.review_rev ~= nil
end

local function check_live_steer_ready(ctx)
  if not ctx.abs or vim.fn.filereadable(ctx.abs) ~= 1 then
    notify("Cannot live-edit " .. (ctx.rel or "file") .. " (file not readable on disk)", vim.log.levels.WARN)
    return "abort"
  end
  if state.steer_jobs[ctx.rel] then
    notify("A live steer is already applying on " .. ctx.rel .. " — wait for it to finish", vim.log.levels.WARN)
    return "abort"
  end
  local real_buf = vim.fn.bufnr(ctx.abs)
  if real_buf ~= -1 and vim.api.nvim_buf_is_loaded(real_buf) and vim.bo[real_buf].modified then
    notify("Save unsaved edits in " .. ctx.rel .. " (:w) first before live-steering", vim.log.levels.WARN)
    return "abort"
  end
  local cli = detect_cli()
  if not cli then
    notify("No local AI CLI found (claude / agy / codex) — falling back to queue", vim.log.levels.WARN)
    return "fallback"
  end
  return "ok", cli
end

local function apply_steer_live(ctx, note, cli)
  cli = cli or detect_cli()
  if not cli then return false end

  local ok_read, before_lines = pcall(vim.fn.readfile, ctx.abs)
  local before_text = (ok_read and type(before_lines) == "table")
    and (table.concat(before_lines, "\n") .. "\n") or ""

  note.status = "applying"
  persist_notes()
  render_steer_marks_all()
  if refresh_panel then refresh_panel() end

  local prompt = build_steer_edit_prompt(ctx, note.text)
  local root = ctx.root or current_root()
  local model = active_model()
  local cli_lbl = active_cli_label()
  local cmd, opts
  if cli == "claude" then
    cmd = {
      "claude", "-p", "--no-session-persistence",
      "--permission-mode", "acceptEdits",
      "--tools", "Edit,Read,Grep,Glob",
      "--allowedTools", "Edit,Read,Grep,Glob",
      "--effort", "low",
    }
    if model then vim.list_extend(cmd, { "--model", model }) end
    opts = { stdin = prompt, text = true, cwd = root, timeout = 90000 }
  elseif cli == "agy" then
    cmd = {
      "agy", "-p", "--disable-slash-commands",
      "--mode", "accept-edits",
      "--effort", "low",
      "--output-format", "text",
      "--print-timeout", "85s",
    }
    if model then vim.list_extend(cmd, { "--model", model }) end
    table.insert(cmd, prompt)
    opts = { text = true, cwd = root, timeout = 90000 }
  elseif cli == "codex" then
    cmd = { "codex", "exec", "--ephemeral", "--sandbox", "workspace-write", "--color", "never", "-C", root }
    if model then vim.list_extend(cmd, { "--model", model }) end
    table.insert(cmd, "-")
    opts = { stdin = prompt, text = true, cwd = root, timeout = 90000 }
  else
    cmd = { cli, ctx.abs, tostring(ctx.l1), tostring(ctx.l2) }
    opts = { stdin = prompt, text = true, cwd = root, timeout = 90000 }
  end

  local timer = uv.new_timer()
  local job_entry = { timer = timer, note_id = note.id }
  state.steer_jobs[ctx.rel] = job_entry

  timer:start(120, 120, vim.schedule_wrap(function()
    if not state.steer_jobs[ctx.rel] then return end
    state.steer_spin_frame = (state.steer_spin_frame % #SPINNER) + 1
    render_steer_marks_all()
    if state.active then refresh_hud_idle() end
  end))

  notify(string.format("⠋ Applying steer to %s:%s via %s…", ctx.rel, line_range_label(ctx.l1, ctx.l2), cli_lbl))

  job_entry.job = vim.system(cmd, opts, function(res)
    vim.schedule(function()
      if state.steer_jobs[ctx.rel] == job_entry then
        state.steer_jobs[ctx.rel] = nil
      end
      pcall(function()
        timer:stop()
        timer:close()
      end)

      local ok_after, after_lines = pcall(vim.fn.readfile, ctx.abs)
      local after_text = (ok_after and type(after_lines) == "table")
        and (table.concat(after_lines, "\n") .. "\n") or ""

      if res.code == 0 and after_text ~= "" and after_text ~= before_text then
        local in_commit_diffview = sync_buffer_from_disk(ctx.abs, ctx.rel, after_lines, before_text, after_text)
        note.status = "applied"
        persist_notes()
        render_steer_marks_all()
        if state.active then refresh_hud_idle() end
        if refresh_panel then refresh_panel() end
        if in_commit_diffview then
          notify(string.format("✓ Applied steer to working tree %s:%s (%s) — reopen <Space>pr to see working diff", ctx.rel, line_range_label(ctx.l1, ctx.l2), cli_lbl))
        else
          notify(string.format("✓ Applied steer to %s:%s (%s) — press u to undo", ctx.rel, line_range_label(ctx.l1, ctx.l2), cli_lbl))
        end
        vim.defer_fn(function()
          note.hidden = true
          persist_notes()
          render_steer_marks_all()
        end, 4500)
      elseif res.code == 0 then
        -- No file edit occurred (e.g. a question or clarification): clear inline mark and show reply cleanly
        note.status = "answered"
        note.hidden = true
        persist_notes()
        render_steer_marks_all()
        if state.active then refresh_hud_idle() end
        if refresh_panel then refresh_panel() end
        local reply = trim(strip_ansi(res.stdout or ""))
        if reply == "" then reply = "(No file changes were made.)" end
        if show_sidekick_result_popup then
          show_sidekick_result_popup(ctx, cli_lbl, "💬 Steer (no edit)", "**Steer:** " .. note.text, reply)
        else
          notify("Steer finished with no file change: " .. truncate_chars(reply:gsub("\n+", " "), 90), vim.log.levels.WARN)
        end
      else
        note.status = "failed"
        persist_notes()
        render_steer_marks_all()
        if state.active then refresh_hud_idle() end
        if refresh_panel then refresh_panel() end
        local timed_out = (res.code == 124)
        local raw_err = trim(strip_ansi((res.stderr or "") .. "\n" .. (res.stdout or "")))
        local err_msg = timed_out and "timed out after 90s"
          or (raw_err ~= "" and truncate_chars(raw_err:gsub("\n+", " "), 100) or ("exit " .. tostring(res.code)))
        notify("Live steer failed (" .. cli_lbl .. "): " .. err_msg, vim.log.levels.ERROR)
        if not timed_out and #raw_err > 90 and show_sidekick_result_popup then
          show_sidekick_result_popup(ctx, cli_lbl, "✕ Steer Failed", "**Steer:** " .. note.text, raw_err)
        end
        vim.defer_fn(function()
          note.hidden = true
          persist_notes()
          render_steer_marks_all()
        end, 6000)
      end
    end)
  end)

  return true
end

local function submit_steer_note(ctx, note_text, queue_only)
  note_text = trim(note_text)
  if note_text == "" then return end

  -- For live steer (<CR>), validate before creating a note so failed preconditions never leave a stuck mark
  local live_cli = nil
  if not queue_only then
    local readiness, cli = check_live_steer_ready(ctx)
    if readiness == "abort" then return end
    if readiness == "ok" then live_cli = cli end
  end

  local note = {
    id = tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999)),
    rel = ctx.rel,
    l1 = ctx.l1,
    l2 = ctx.l2,
    text = note_text,
    snippet = ctx.snippet,
    status = "queued",
    created_at = os.time(),
  }
  table.insert(state.notes, note)
  persist_notes()
  render_steer_marks_all()

  -- Default (<CR>): apply the steer live asynchronously via background CLI
  if not queue_only and live_cli then
    if apply_steer_live(ctx, note, live_cli) then return end
  end

  -- Secondary (<C-s>): send to bound tmux pane or queue + copy to clipboard
  local formatted = format_steer_one_line(note)
  if state.tmux_target then
    local pane = state.tmux_target.pane_id
    send_to_tmux_pane(pane, formatted, function(ok, err)
      if ok then
        note.status = "sent"
        persist_notes()
        render_steer_marks_all()
        refresh_hud_idle()
        if refresh_panel then refresh_panel() end
        notify("✓ Sent steer to tmux " .. pane .. ": " .. formatted)
      else
        vim.fn.setreg("+", formatted)
        notify("tmux send failed (" .. err .. ") — copied steer to clipboard & queued", vim.log.levels.WARN)
      end
    end)
  else
    vim.fn.setreg("+", formatted)
    refresh_hud_idle()
    if refresh_panel then refresh_panel() end
    notify("💬 Queued steer note & copied (" .. ctx.rel .. ":" .. line_range_label(ctx.l1, ctx.l2) .. ")")
  end
end

function M.steer(is_visual, preset_ctx)
  local ctx = preset_ctx or capture_target_range(is_visual)
  if not ctx then return end

  local cli = detect_cli()
  local apply_desc = cli and ("apply (" .. active_cli_label() .. ")") or "copy + queue"
  local alt_desc = state.tmux_target and ("tmux " .. state.tmux_target.pane_id) or "queue"
  local width = float_dims(74, 3, 48, 3)
  local ibuf = vim.api.nvim_create_buf(false, true)
  vim.bo[ibuf].bufhidden = "wipe"
  vim.bo[ibuf].buftype = "nofile"

  local loc = truncate_chars(ctx.rel .. ":" .. line_range_label(ctx.l1, ctx.l2), math.max(16, width - 16))
  local title = {
    { " 💬 Steer ", "PairFollowSteerTitle" },
    { " " .. loc .. " ", "PairFollowTitleLoc" },
  }
  local footer = build_footer({
    { "⏎", apply_desc },
    { "^s", alt_desc },
    { "^t", "tmux" },
    { "Esc", "cancel" },
  }, width)

  local iwin = vim.api.nvim_open_win(ibuf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - 6) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = 3,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "left",
    footer = footer,
    footer_pos = "center",
    zindex = 60,
  })
  style_float(iwin, "PairFollowSteerBorder", { pad_left = true })
  vim.wo[iwin].wrap = true

  local closed = false
  local function close_input()
    if closed then return end
    closed = true
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(iwin) then
      pcall(vim.api.nvim_win_close, iwin, true)
    end
  end

  local function finish(queue_only)
    local lines = vim.api.nvim_buf_is_valid(ibuf) and vim.api.nvim_buf_get_lines(ibuf, 0, -1, false) or {}
    local text = trim(table.concat(lines, " "))
    close_input()
    if text ~= "" then submit_steer_note(ctx, text, queue_only) end
  end

  local map_opts = { buffer = ibuf, silent = true, nowait = true }
  vim.keymap.set({ "i", "n" }, "<CR>", function() finish(false) end, map_opts)
  vim.keymap.set({ "i", "n" }, "<C-s>", function() finish(true) end, map_opts)
  vim.keymap.set({ "i", "n" }, "<C-t>", function()
    close_input()
    M.pick_tmux_target(function() M.steer(false, ctx) end)
  end, map_opts)
  vim.keymap.set("n", "<Esc>", close_input, map_opts)
  vim.keymap.set("n", "q", close_input, map_opts)
  vim.keymap.set("i", "<Esc>", close_input, map_opts)

  vim.cmd("startinsert")
end

function M.flush_steers()
  local pending = {}
  for _, n in ipairs(state.notes) do
    if n.status == "queued" then table.insert(pending, n) end
  end
  if #pending == 0 then
    notify("PairFollow: no pending steer notes")
    return
  end
  local lines = {}
  for _, n in ipairs(pending) do
    table.insert(lines, format_steer_one_line(n))
  end
  local combined = table.concat(lines, " | ")
  if state.tmux_target then
    local pane = state.tmux_target.pane_id
    send_to_tmux_pane(pane, combined, function(ok, err)
      if ok then
        for _, n in ipairs(pending) do n.status = "sent" end
        persist_notes()
        render_steer_marks_all()
        refresh_hud_idle()
        if refresh_panel then refresh_panel() end
        notify(string.format("✓ Sent %d steer note(s) to tmux %s", #pending, pane))
      else
        vim.fn.setreg("+", format_steer_markdown(pending))
        notify("tmux send failed (" .. err .. ") — copied notes to clipboard", vim.log.levels.WARN)
      end
    end)
  else
    vim.fn.setreg("+", format_steer_markdown(pending))
    notify(string.format("Copied %d pending steer note(s) to clipboard (press t in <Space>pt to bind tmux)", #pending))
  end
end

-- ── Async Sidekick Explainer & Ask (Non-blocking Read-Only CLI) ──────────────

local function stop_explain_job()
  if state.explain_timer then
    pcall(function()
      state.explain_timer:stop()
      state.explain_timer:close()
    end)
    state.explain_timer = nil
  end
  if state.explain_job then
    pcall(function() state.explain_job:kill("sigterm") end)
    state.explain_job = nil
  end
end

local function close_explain_win()
  stop_explain_job()
  if state.explain_win and vim.api.nvim_win_is_valid(state.explain_win) then
    pcall(vim.api.nvim_win_close, state.explain_win, true)
  end
  state.explain_win = nil
  state.explain_buf = nil
end

local function build_explain_prompt(ctx, question)
  local source_lines = {}
  if ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf) then
    source_lines = vim.api.nvim_buf_get_lines(ctx.buf, 0, -1, false)
  elseif ctx.abs and vim.fn.filereadable(ctx.abs) == 1 then
    local ok, file_lines = pcall(vim.fn.readfile, ctx.abs)
    if ok and type(file_lines) == "table" then source_lines = file_lines end
  end

  local numbered = format_numbered_context(source_lines, ctx.l1, ctx.l2, 35)

  local root = ctx.root or current_root()
  local diff_out
  if ctx.in_diffview and state.review_rev and state.review_rev ~= "" then
    diff_out = vim.fn.systemlist({ "git", "-C", root, "diff", "-U3", state.review_rev, "--", ctx.rel })
  else
    diff_out = vim.fn.systemlist({ "git", "-C", root, "diff", "-U3", "HEAD", "--", ctx.rel })
  end
  if vim.v.shell_error ~= 0 or #diff_out == 0 then
    diff_out = vim.fn.systemlist({ "git", "-C", root, "show", "-U3", "--format=", "HEAD", "--", ctx.rel })
  end

  local diff_block = ""
  if vim.v.shell_error == 0 and #diff_out > 0 then
    local trimmed = {}
    for i = 1, math.min(#diff_out, 100) do table.insert(trimmed, diff_out[i]) end
    diff_block = "\nGit diff for this file:\n```diff\n" .. table.concat(trimmed, "\n") .. "\n```\n"
  end

  local default_ask = ctx.in_diffview
    and "Explain why this change was made in the diff, what behavior changed vs before, and flag any subtle bug, edge case, or simplification you spot."
    or "Briefly explain what the marked lines (>>) do, why they fit this change, and flag any subtle bug/edge case if you spot one."

  local ask = question and trim(question) ~= ""
    and ("User question about the marked lines (>>):\n" .. question)
    or default_ask

  local parts = {
    "You are an async pair-programming code-review sidekick answering from Neovim while another agent works.",
    "Be concise, direct, and scannable (short bullet points, no fluff, plain Markdown).",
    "Only use read-only Read/Grep/Glob tools if the answer isn't visible in the snippet/diff (e.g. tracing where a symbol is defined or called). Cite exact file:line paths when referencing definitions.",
    "Never modify any files.",
    string.format("File: %s (%s), Focus: %s", ctx.rel, ctx.ft ~= "" and ctx.ft or "text", line_range_label(ctx.l1, ctx.l2)),
    "",
    ask,
  }
  if #numbered > 0 then
    table.insert(parts, "")
    table.insert(parts, "Surrounding code (`>>` marks the selected lines):")
    table.insert(parts, "```" .. ctx.ft)
    table.insert(parts, table.concat(numbered, "\n"))
    table.insert(parts, "```")
  end
  if diff_block ~= "" then
    table.insert(parts, diff_block)
  end
  return table.concat(parts, "\n")
end

local run_sidekick -- forward declaration

local function open_explain_popup(ctx, cli, title_prefix, no_spinner)
  close_explain_win()
  state.explain_ctx = ctx

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].filetype = "markdown"
  state.explain_buf = buf

  local w, h = float_dims(math.min(82, math.floor(vim.o.columns * 0.65)), math.min(24, math.floor(vim.o.lines * 0.55)), 48, 8)
  local loc = truncate_chars(ctx.rel .. ":" .. line_range_label(ctx.l1, ctx.l2), math.max(16, w - 28))
  local title = {
    { " " .. title_prefix .. " ", "PairFollowBlueTitle" },
    { " " .. loc .. " ", "PairFollowTitleLoc" },
    { " " .. cli .. " ", "PairFollowCliPill" },
  }
  local footer = build_footer({
    { "q", "close" },
    { "a", "ask" },
    { "s", "steer" },
    { "m", "model" },
    { "y", "copy" },
  }, w)

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - h) / 2),
    col = math.floor((vim.o.columns - w) / 2),
    width = w,
    height = h,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "left",
    footer = footer,
    footer_pos = "center",
    zindex = 55,
  })
  state.explain_win = win
  style_float(win, "PairFollowBlueBorder", { pad_left = true })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].conceallevel = 2

  local mopts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close_explain_win, mopts)
  vim.keymap.set("n", "<Esc>", close_explain_win, mopts)
  vim.keymap.set("n", "a", function()
    local saved_ctx = state.explain_ctx
    close_explain_win()
    if saved_ctx then M.ask(false, saved_ctx) end
  end, mopts)
  vim.keymap.set("n", "y", function()
    if vim.api.nvim_buf_is_valid(buf) then
      local txt = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      vim.fn.setreg("+", txt)
      notify("Copied explanation to clipboard")
    end
  end, mopts)
  vim.keymap.set("n", "s", function()
    local saved_ctx = state.explain_ctx
    close_explain_win()
    if saved_ctx then M.steer(false, saved_ctx) end
  end, mopts)
  vim.keymap.set("n", "m", function()
    local saved_ctx = state.explain_ctx
    close_explain_win()
    M.pick_model(function()
      if saved_ctx then run_sidekick(saved_ctx, nil) end
    end)
  end, mopts)

  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = stop_explain_job,
  })

  if no_spinner then return buf, win end

  -- Start live spinner while background CLI runs
  local frame = 1
  local timer = uv.new_timer()
  state.explain_timer = timer
  local function tick()
    if not state.explain_buf or not vim.api.nvim_buf_is_valid(state.explain_buf) then
      stop_explain_job()
      return
    end
    local icon = SPINNER[frame]
    frame = (frame % #SPINNER) + 1
    vim.bo[state.explain_buf].modifiable = true
    local l1 = string.format(" %s  Analyzing %s:%s via %s (async, read-only)…", icon, ctx.rel, line_range_label(ctx.l1, ctx.l2), cli)
    local l2 = "    Main coding agent is unaffected. Press q or <Esc> to cancel."
    vim.api.nvim_buf_set_lines(state.explain_buf, 0, -1, false, { "", l1, "", l2 })
    vim.api.nvim_buf_clear_namespace(state.explain_buf, ns_ui, 0, -1)
    pcall(vim.api.nvim_buf_set_extmark, state.explain_buf, ns_ui, 1, 1, { end_col = 1 + #icon, hl_group = "PairFollowNew" })
    pcall(vim.api.nvim_buf_set_extmark, state.explain_buf, ns_ui, 3, 0, { end_col = #l2, hl_group = "PairFollowDim" })
    vim.bo[state.explain_buf].modifiable = false
  end
  tick()
  timer:start(110, 110, vim.schedule_wrap(tick))
  return buf, win
end

show_sidekick_result_popup = function(ctx, cli_lbl, title_prefix, quote_header, body)
  local buf, win = open_explain_popup(ctx, cli_lbl, title_prefix, true)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
  local out_lines = { "" }
  if quote_header and trim(quote_header) ~= "" then
    table.insert(out_lines, "> " .. trim(quote_header))
    table.insert(out_lines, "")
  end
  for _, l in ipairs(vim.split(body or "", "\n", { plain = true })) do
    table.insert(out_lines, l)
  end
  table.insert(out_lines, "")
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out_lines)
  vim.bo[buf].modifiable = false
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
  end
end

run_sidekick = function(ctx, question)
  local cli = detect_cli()
  if not cli then
    notify("No local AI CLI found (install claude, agy, or codex, or set vim.g.pair_follow_cli)", vim.log.levels.ERROR)
    return
  end

  local root = ctx.root or current_root()
  local model = active_model()
  local cli_lbl = active_cli_label()
  local prompt = build_explain_prompt(ctx, question)
  open_explain_popup(ctx, cli_lbl, question and "? Ask" or "✦ Explain")

  local cmd, opts
  if cli == "claude" then
    cmd = {
      "claude", "-p", "--no-session-persistence",
      "--permission-mode", "dontAsk",
      "--tools", "Read,Grep,Glob",
      "--allowedTools", "Read,Grep,Glob",
      "--effort", "low",
    }
    if model then vim.list_extend(cmd, { "--model", model }) end
    opts = { stdin = prompt, text = true, cwd = root, timeout = 90000 }
  elseif cli == "codex" then
    cmd = { "codex", "exec", "--ephemeral", "--sandbox", "read-only", "--color", "never", "-C", root }
    if model then vim.list_extend(cmd, { "--model", model }) end
    table.insert(cmd, "-")
    opts = { stdin = prompt, text = true, cwd = root, timeout = 90000 }
  elseif cli == "agy" then
    cmd = {
      "agy", "-p", "--disable-slash-commands",
      "--mode", "plan",
      "--effort", "low",
      "--output-format", "text",
      "--print-timeout", "85s",
    }
    if model then vim.list_extend(cmd, { "--model", model }) end
    table.insert(cmd, prompt)
    opts = { text = true, cwd = root, timeout = 90000 }
  else
    cmd = { cli }
    opts = { stdin = prompt, text = true, cwd = root, timeout = 90000 }
  end

  state.explain_job = vim.system(cmd, opts, function(res)
    vim.schedule(function()
      if state.explain_timer then
        pcall(function()
          state.explain_timer:stop()
          state.explain_timer:close()
        end)
        state.explain_timer = nil
      end
      state.explain_job = nil
      if not state.explain_buf or not vim.api.nvim_buf_is_valid(state.explain_buf) then return end

      local raw = res.code == 0 and strip_ansi(res.stdout) or strip_ansi((res.stderr or "") .. "\n" .. (res.stdout or ""))
      raw = trim(raw)
      if raw == "" then
        raw = res.code == 0 and "(empty response)"
          or (res.code == 124 and "Timed out after 90s" or ("CLI exited with code " .. tostring(res.code)))
      end

      local out_lines = { "" }
      if question and trim(question) ~= "" then
        table.insert(out_lines, "> **Q:** " .. trim(question))
        table.insert(out_lines, "")
      end
      for _, l in ipairs(vim.split(raw, "\n", { plain = true })) do
        table.insert(out_lines, l)
      end
      table.insert(out_lines, "")

      vim.bo[state.explain_buf].modifiable = true
      vim.api.nvim_buf_set_lines(state.explain_buf, 0, -1, false, out_lines)
      vim.bo[state.explain_buf].modifiable = false
      if state.explain_win and vim.api.nvim_win_is_valid(state.explain_win) then
        pcall(vim.api.nvim_win_set_cursor, state.explain_win, { 1, 0 })
      end
    end)
  end)
end

function M.explain(is_visual)
  local ctx = capture_target_range(is_visual)
  if not ctx then return end
  run_sidekick(ctx, nil)
end

function M.ask(is_visual, preset_ctx)
  local ctx = preset_ctx or capture_target_range(is_visual)
  if not ctx then return end
  local width = float_dims(74, 3, 48, 3)
  local qbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[qbuf].bufhidden = "wipe"
  vim.bo[qbuf].buftype = "nofile"

  local cli_lbl = active_cli_label()
  local loc = truncate_chars(ctx.rel .. ":" .. line_range_label(ctx.l1, ctx.l2), math.max(16, width - #cli_lbl - 18))
  local qwin = vim.api.nvim_open_win(qbuf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - 6) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = 3,
    style = "minimal",
    border = "rounded",
    title = {
      { " ? Ask ", "PairFollowBlueTitle" },
      { " " .. loc .. " ", "PairFollowTitleLoc" },
      { " " .. cli_lbl .. " ", "PairFollowCliPill" },
    },
    title_pos = "left",
    footer = build_footer({ { "⏎", "ask (" .. cli_lbl .. ")" }, { "Esc", "cancel" } }, width),
    footer_pos = "center",
    zindex = 60,
  })
  style_float(qwin, "PairFollowBlueBorder", { pad_left = true })
  vim.wo[qwin].wrap = true

  local closed = false
  local function close_q()
    if closed then return end
    closed = true
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(qwin) then pcall(vim.api.nvim_win_close, qwin, true) end
  end

  local function submit_q()
    local lines = vim.api.nvim_buf_is_valid(qbuf) and vim.api.nvim_buf_get_lines(qbuf, 0, -1, false) or {}
    local q = trim(table.concat(lines, " "))
    close_q()
    if q ~= "" then run_sidekick(ctx, q) end
  end

  local mopts = { buffer = qbuf, silent = true, nowait = true }
  vim.keymap.set({ "i", "n" }, "<CR>", submit_q, mopts)
  vim.keymap.set({ "i", "n" }, "<Esc>", close_q, mopts)
  vim.keymap.set("n", "q", close_q, mopts)
  vim.cmd("startinsert")
end

-- ── Interactive Pair Dashboard (:Pair hub / <Space>pt) ───────────────────────

local function close_panel()
  if state.panel_win and vim.api.nvim_win_is_valid(state.panel_win) then
    pcall(vim.api.nvim_win_close, state.panel_win, true)
  end
  state.panel_win = nil
  state.panel_buf = nil
  state.panel_items = {}
end

local function build_panel_contents(inner_w)
  local root = current_root()
  local repo = vim.fn.fnamemodify(root, ":t")
  local lines = {}
  local hls = {} -- { line_idx (0-based), col_start, col_end, hl_group }
  local items = {}
  local selectable = {}

  local function push(text, line_hls, item)
    table.insert(lines, text)
    local lidx = #lines - 1
    if line_hls then
      for _, h in ipairs(line_hls) do
        table.insert(hls, { lidx, h[1], h[2], h[3] })
      end
    end
    if item then
      items[#lines] = item
      table.insert(selectable, #lines)
    end
  end

  local rule_w = math.max(20, (inner_w or 76) - 4)
  local divider = "  " .. string.rep("─", rule_w)

  -- Top padding
  push("")

  -- Status header: left badge + repo, right-aligned harness/model + tmux status
  local status_badge = not state.active and " ○ OFF " or (state.paused and " ◐ PAUSED " or " ● LIVE ")
  local status_hl = not state.active and "PairFollowOffBadge" or (state.paused and "PairFollowPauseBadge" or "PairFollowLiveBadge")
  local left_part = "  " .. status_badge .. "  " .. repo .. "/"
  local right_part = "⚡ " .. active_cli_label()
    .. (state.tmux_target and ("  ⇄ " .. state.tmux_target.pane_id) or "")
  local right_hl = "PairFollowNew"
  local gap = math.max(2, (inner_w or 76) - vim.fn.strdisplaywidth(left_part) - vim.fn.strdisplaywidth(right_part) - 2)
  local hdr = left_part .. string.rep(" ", gap) .. right_part
  push(hdr, {
    { 2, 2 + #status_badge, status_hl },
    { 2 + #status_badge + 2, #left_part, "PairFollowRepo" },
    { #left_part + gap, #hdr, right_hl },
  })
  push(divider, { { 0, #divider, "PairFollowDivider" } })
  push("")

  -- Section 1: Touched files
  local fcount = string.format(" %d ", #state.batch)
  local files_hdr = "  Files  " .. fcount
  push(files_hdr, {
    { 2, 7, "PairFollowSection" },
    { 9, 9 + #fcount, "PairFollowCountPill" },
  })

  if #state.batch == 0 then
    local empty_files = state.active
      and "    Waiting for agent edits…"
      or "    Follow is off — press f to start watching"
    push(empty_files, { { 0, #empty_files, "PairFollowDim" } })
  else
    local by_dir, dirs = {}, {}
    for idx, entry in ipairs(state.batch) do
      local dir = vim.fn.fnamemodify(entry.rel, ":h")
      if not by_dir[dir] then
        by_dir[dir] = {}
        table.insert(dirs, dir)
      end
      table.insert(by_dir[dir], {
        entry = entry,
        slot = harpoon_slot(entry.rel) or idx,
        name = vim.fn.fnamemodify(entry.rel, ":t"),
      })
    end
    table.sort(dirs)
    for _, d in ipairs(dirs) do
      local dline = "    " .. (d == "." and "./" or d .. "/")
      push(dline, { { 0, #dline, "PairFollowDir" } })
      for _, f in ipairs(by_dir[d]) do
        local slot_txt = string.format("[%d]", f.slot)
        local age_txt = relative_age(f.entry.updated_at)
        local prefix = "      " .. slot_txt .. " " .. f.name .. "  "
        if f.entry.is_new then
          local full = prefix .. "NEW  " .. age_txt
          push(full, {
            { 6, 6 + #slot_txt, "PairFollowSlot" },
            { #prefix, #prefix + 3, "PairFollowNew" },
            { #prefix + 3, #full, "PairFollowDim" },
          }, { kind = "file", entry = f.entry, slot = f.slot })
        else
          local add_txt = string.format("+%d", f.entry.added or 0)
          local del_txt = string.format("-%d", f.entry.removed or 0)
          local full = prefix .. add_txt .. " " .. del_txt .. "  " .. age_txt
          local del_start = #prefix + #add_txt + 1
          push(full, {
            { 6, 6 + #slot_txt, "PairFollowSlot" },
            { #prefix, #prefix + #add_txt, "PairFollowStatAdd" },
            { del_start, del_start + #del_txt, "PairFollowStatDel" },
            { del_start + #del_txt, #full, "PairFollowDim" },
          }, { kind = "file", entry = f.entry, slot = f.slot })
        end
      end
    end
  end

  push("")

  -- Section 2: Steer notes
  local ncount = string.format(" %d ", #state.notes)
  local notes_hdr = "  Steer Notes  " .. ncount
  push(notes_hdr, {
    { 2, 13, "PairFollowSection" },
    { 15, 15 + #ncount, "PairFollowCountPill" },
  })

  if #state.notes == 0 then
    local empty_notes = "    No notes yet — press <Space>ps on any line or selection"
    push(empty_notes, { { 0, #empty_notes, "PairFollowDim" } })
  else
    for i, n in ipairs(state.notes) do
      local icon = (n.status == "sent" or n.status == "applied") and "✓"
        or (n.status == "applying" and SPINNER[state.steer_spin_frame]
          or (n.status == "answered" and "?" or (n.status == "failed" and "✕" or "○")))
      local icon_hl = (n.status == "sent" or n.status == "applied") and "PairFollowSteerSent"
        or (n.status == "applying" and "PairFollowNew"
          or (n.status == "answered" and "PairFollowKeyAccent" or (n.status == "failed" and "PairFollowStatDel" or "PairFollowSteerQueued")))
      local loc = string.format("%s:%s", n.rel, line_range_label(n.l1, n.l2))
      local msg = truncate_chars(n.text:gsub("\n", " "), 40)
      local prefix = string.format("    %s %s  ", icon, loc)
      local full = prefix .. msg
      push(full, {
        { 4, 4 + #icon, icon_hl },
        { 4 + #icon + 1, #prefix, "PairFollowSlot" },
      }, { kind = "note", note = n, note_idx = i })
    end
  end

  push("")
  push(divider, { { 0, #divider, "PairFollowDivider" } })

  -- Highlighted 6-key reference strip (compact so it never clips)
  local strip_parts = {
    { "<Space>pp", " live  " },
    { "pt", " hub  " },
    { "pr", " review  " },
    { "pa", " ask  " },
    { "pe", " explain  " },
    { "ps", " steer" },
  }
  local hint = "  "
  local hint_hls = {}
  local col = 2
  for _, p in ipairs(strip_parts) do
    hint = hint .. p[1] .. p[2]
    table.insert(hint_hls, { col, col + #p[1], "PairFollowKeyAccent" })
    table.insert(hint_hls, { col + #p[1], col + #p[1] + #p[2], "PairFollowDim" })
    col = col + #p[1] + #p[2]
  end
  push(hint, hint_hls)

  -- Bottom padding
  push("")

  return lines, hls, items, selectable
end

local function panel_footer(w)
  return build_footer({
    { "⏎", "open" },
    { "r", "review" },
    { "m", "model" },
    { "p", "pause" },
    { "t", "tmux" },
    { "s", "send" },
    { "x", "del" },
    { "C", "clear" },
    { "q", "close" },
  }, w)
end

refresh_panel = function()
  if not state.panel_win or not vim.api.nvim_win_is_valid(state.panel_win) then return end
  if not state.panel_buf or not vim.api.nvim_buf_is_valid(state.panel_buf) then return end

  local cur_pos = vim.api.nvim_win_get_cursor(state.panel_win)
  local w = float_dims(86, 12, 54, 8)
  local lines, hls, items, selectable = build_panel_contents(w)
  local _, h = float_dims(86, #lines, 54, 8)
  state.panel_items = items

  vim.bo[state.panel_buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.panel_buf, 0, -1, false, lines)
  vim.bo[state.panel_buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(state.panel_buf, ns_ui, 0, -1)
  for _, hi in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, state.panel_buf, ns_ui, hi[1], hi[2], {
      end_col = hi[3],
      hl_group = hi[4],
    })
  end

  pcall(vim.api.nvim_win_set_config, state.panel_win, {
    relative = "editor",
    row = math.floor((vim.o.lines - h) / 2),
    col = math.floor((vim.o.columns - w) / 2),
    width = w,
    height = h,
    footer = panel_footer(w),
    footer_pos = "center",
  })
  vim.wo[state.panel_win].cursorline = (#selectable > 0)
  if #selectable > 0 then
    local target = items[cur_pos[1]] and cur_pos[1] or selectable[1]
    pcall(vim.api.nvim_win_set_cursor, state.panel_win, { target, 0 })
  else
    pcall(vim.api.nvim_win_set_cursor, state.panel_win, { #lines, 0 })
  end
end

function M.tree()
  if state.panel_win and vim.api.nvim_win_is_valid(state.panel_win) then
    close_panel()
    return
  end
  if #state.notes == 0 then load_notes_for_root(current_root()) end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buftype = "nofile"
  state.panel_buf = buf

  local w = float_dims(86, 12, 54, 8)
  local lines, hls, items, selectable = build_panel_contents(w)
  local _, h = float_dims(86, #lines, 54, 8)
  state.panel_items = items
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  for _, hi in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns_ui, hi[1], hi[2], {
      end_col = hi[3],
      hl_group = hi[4],
    })
  end

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - h) / 2),
    col = math.floor((vim.o.columns - w) / 2),
    width = w,
    height = h,
    style = "minimal",
    border = "rounded",
    title = { { " ● Pair Hub ", "PairFollowHubTitle" } },
    title_pos = "left",
    footer = panel_footer(w),
    footer_pos = "center",
    zindex = 52,
  })
  state.panel_win = win
  style_float(win, "PairFollowFloatBorder")
  vim.wo[win].cursorline = (#selectable > 0)

  if #selectable > 0 then
    pcall(vim.api.nvim_win_set_cursor, win, { selectable[1], 0 })
  else
    pcall(vim.api.nvim_win_set_cursor, win, { #lines, 0 })
  end

  local function move_selectable(delta)
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    local rows = {}
    for lnum, _ in pairs(state.panel_items) do table.insert(rows, lnum) end
    if #rows == 0 then return end
    table.sort(rows)
    if delta > 0 then
      for _, r in ipairs(rows) do
        if r > cur then
          pcall(vim.api.nvim_win_set_cursor, win, { r, 0 })
          return
        end
      end
      pcall(vim.api.nvim_win_set_cursor, win, { rows[1], 0 })
    else
      for i = #rows, 1, -1 do
        if rows[i] < cur then
          pcall(vim.api.nvim_win_set_cursor, win, { rows[i], 0 })
          return
        end
      end
      pcall(vim.api.nvim_win_set_cursor, win, { rows[#rows], 0 })
    end
  end

  local mopts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close_panel, mopts)
  vim.keymap.set("n", "<Esc>", close_panel, mopts)
  vim.keymap.set("n", "j", function() move_selectable(1) end, mopts)
  vim.keymap.set("n", "k", function() move_selectable(-1) end, mopts)
  vim.keymap.set("n", "<Down>", function() move_selectable(1) end, mopts)
  vim.keymap.set("n", "<Up>", function() move_selectable(-1) end, mopts)

  vim.keymap.set("n", "<CR>", function()
    local line = vim.api.nvim_win_get_cursor(win)[1]
    local item = state.panel_items[line]
    if not item then return end
    close_panel()
    if item.kind == "file" then
      jump_to_entry(item.entry)
    elseif item.kind == "note" then
      jump_to_entry({ rel = item.note.rel, last_line = item.note.l1 }, item.note.l1)
    end
  end, mopts)

  vim.keymap.set("n", "d", function()
    local line = vim.api.nvim_win_get_cursor(win)[1]
    local item = state.panel_items[line]
    if not item then return end
    close_panel()
    if item.kind == "file" then
      jump_to_entry(item.entry)
      M.diff()
    elseif item.kind == "note" then
      jump_to_entry({ rel = item.note.rel, last_line = item.note.l1 }, item.note.l1)
      M.diff()
    end
  end, mopts)

  vim.keymap.set("n", "p", function() M.toggle_pause() end, mopts)
  vim.keymap.set("n", "r", function()
    close_panel()
    M.review()
  end, mopts)
  vim.keymap.set("n", "m", function()
    close_panel()
    M.pick_model(function() M.tree() end)
  end, mopts)
  vim.keymap.set("n", "f", function() M.toggle() end, mopts)
  vim.keymap.set("n", "s", function() M.flush_steers() end, mopts)
  vim.keymap.set("n", "y", function()
    if #state.notes == 0 then
      notify("No steer notes to copy")
      return
    end
    vim.fn.setreg("+", format_steer_markdown(state.notes))
    notify("Copied all steer notes to clipboard")
  end, mopts)
  vim.keymap.set("n", "t", function()
    close_panel()
    M.pick_tmux_target(function() M.tree() end)
  end, mopts)

  vim.keymap.set("n", "x", function()
    local line = vim.api.nvim_win_get_cursor(win)[1]
    local item = state.panel_items[line]
    if not item then return end
    if item.kind == "note" then
      table.remove(state.notes, item.note_idx)
      persist_notes()
      render_steer_marks_all()
      refresh_hud_idle()
      refresh_panel()
    elseif item.kind == "file" then
      local rel = item.entry.rel
      local idx = state.batch_idx[rel]
      if idx then
        table.remove(state.batch, idx)
        state.batch_idx = {}
        for i, e in ipairs(state.batch) do state.batch_idx[e.rel] = i end
      end
      local mark = harpoon_mark()
      if mark and mark.rm_file then pcall(mark.rm_file, rel) end
      refresh_hud_idle()
      refresh_panel()
    end
  end, mopts)

  vim.keymap.set("n", "C", function()
    M.clear()
    refresh_panel()
  end, mopts)

  -- Quick number-key jumps 1..9 directly from the panel
  for n = 1, 9 do
    vim.keymap.set("n", tostring(n), function()
      for _, it in pairs(state.panel_items) do
        if it.kind == "file" and it.slot == n then
          close_panel()
          jump_to_entry(it.entry)
          return
        end
      end
      local ok, ui = pcall(require, "harpoon.ui")
      if ok then
        close_panel()
        pcall(ui.nav_file, n)
      end
    end, mopts)
  end
end

-- ── Code Review via diffview.nvim (:Pair review [ref] / <Space>pr) ──────────

local function setup_diffview()
  local ok, diffview = pcall(require, "diffview")
  if not ok then return end
  local has_devicons = pcall(require, "nvim-web-devicons")
  diffview.setup({
    enhanced_diff_hl = true,
    use_icons = has_devicons,
    show_help_hints = false,
    view = {
      default = {
        layout = "diff2_horizontal",
        disable_diagnostics = true,
        winbar_info = false,
      },
      file_history = {
        layout = "diff2_horizontal",
        disable_diagnostics = true,
        winbar_info = false,
      },
    },
    file_panel = {
      listing_style = "tree",
      win_config = {
        position = "left",
        width = 30,
        win_opts = {
          fillchars = "eob: ",
          statusline = " ",
          winbar = "%#PairDiffWinbarFile#  Files%#PairDiffWinbar#%=%#PairDiffWinbarDim#q close ",
        },
      },
    },
    hooks = {
      diff_buf_win_enter = function(bufnr, winid, ctx)
        if not vim.api.nvim_win_is_valid(winid) then return end
        local view = active_diffview()
        local entry = view and view.cur_entry
        local status = entry and entry.status or ""
        local is_new_file = (status == "A" or status == "?")
        local rel = (entry and entry.path) or vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t")
        local bname = vim.api.nvim_buf_get_name(bufnr)
        local is_null = bname:find("diffview://null", 1, true) ~= nil
        local is_left = ctx and ctx.symbol == "a"

        -- Subtle diagonal hatch for modified filler gaps; blank space on empty new-file left pane
        vim.wo[winid].fillchars = is_new_file and "diff: ,eob: " or "diff:╱,eob: "
        vim.wo[winid].number = not is_null
        vim.wo[winid].relativenumber = false
        vim.wo[winid].signcolumn = "no"
        vim.wo[winid].foldcolumn = "0"

        -- Brand-new (A/?) files: disable diff mode on the pane so there is zero green haze
        -- AND 100% untouched Treesitter syntax colors (DiffAdd:Normal overrides fg with white!).
        -- Modified (M) files: left pane = soft rose/red, right pane = soft green.
        if is_new_file then
          vim.wo[winid].diff = false
          vim.wo[winid].winhl = "CursorLine:PairFollowCursorLine"
        else
          vim.wo[winid].diff = true
          local line_hl = is_left and "PairDiffDelLine" or "PairDiffAddLine"
          local text_hl = is_left and "PairDiffDelText" or "PairDiffAddText"
          vim.wo[winid].winhl = table.concat({
            "DiffAdd:" .. line_hl,
            "DiffChange:" .. line_hl,
            "DiffDelete:PairDiffFiller",
            "DiffText:" .. text_hl,
            "CursorLine:PairFollowCursorLine",
          }, ",")
        end

        -- Clean mockup-style pane header (file path on left, rev label on right)
        local rev_lbl
        if is_null then
          rev_lbl = is_left and "(new file)" or "(deleted)"
        elseif is_left then
          rev_lbl = (state.review_rev and state.review_rev:match("^([^%.]+)")) or "HEAD"
        else
          rev_lbl = (state.review_rev and "HEAD") or "Working Tree"
        end
        local rev_hl = is_null and "PairDiffWinbarNew" or "PairDiffWinbarRev"
        vim.wo[winid].winbar = string.format(
          "%%#PairDiffWinbarFile#  %s%%#PairDiffWinbar#%%=%%#%s#%s ",
          rel:gsub("%%", "%%%%"),
          rev_hl,
          rev_lbl:gsub("%%", "%%%%")
        )

        -- Clean minimal statusline (hides raw diffview:// paths and fits comfortably in split)
        if is_left then
          vim.wo[winid].statusline = "%#PairDiffWinbar# "
        else
          vim.wo[winid].statusline = table.concat({
            "%#PairDiffWinbar# ",
            "%#PairDiffWinbarRev#<Space>pa%#PairDiffWinbarDim# ask ",
            "%#PairDiffWinbarRev#pe%#PairDiffWinbarDim# explain ",
            "%#PairDiffWinbarRev#ps%#PairDiffWinbarDim# steer ",
            "%#PairDiffWinbarRev#pr%#PairDiffWinbarDim# close",
            "%=",
            "%#PairDiffWinbar#%l:%c ",
          })
        end

        vim.schedule(setup_highlights)
      end,
    },
    keymaps = {
      file_panel = {
        { "n", "q", "<cmd>DiffviewClose<cr>", { desc = "Close Diffview" } },
      },
      file_history_panel = {
        { "n", "q", "<cmd>DiffviewClose<cr>", { desc = "Close Diffview" } },
      },
    },
  })
end

setup_diffview()

local function detect_base_branch(root)
  local sym = vim.fn.systemlist({ "git", "-C", root, "symbolic-ref", "--short", "refs/remotes/origin/HEAD" })
  if vim.v.shell_error == 0 and sym[1] and sym[1] ~= "" then
    return sym[1]:gsub("^origin/", "")
  end
  for _, cand in ipairs({ "main", "master" }) do
    vim.fn.systemlist({ "git", "-C", root, "rev-parse", "--verify", "--quiet", cand })
    if vim.v.shell_error == 0 then return cand end
  end
  return "HEAD"
end

function M.review(ref)
  if vim.fn.exists(":DiffviewOpen") ~= 2 then
    notify("diffview.nvim is not installed — run :PackerInstall and restart Neovim", vim.log.levels.WARN)
    return
  end

  local cur_view = active_diffview()
  if cur_view and (not ref or ref == "") then
    state.review_rev = nil
    vim.cmd("DiffviewClose")
    return
  elseif cur_view then
    vim.cmd("DiffviewClose")
  end

  local root = current_root()
  if #state.notes == 0 then load_notes_for_root(root) end

  if ref and trim(ref) ~= "" then
    local target = trim(ref)
    state.review_rev = target
    vim.cmd("DiffviewOpen " .. target)
    return
  end

  -- Auto-detect best diff target: working tree -> branch vs main/master -> last commit
  local status = vim.fn.systemlist({ "git", "-C", root, "status", "--porcelain" })
  if vim.v.shell_error == 0 and #status > 0 then
    state.review_rev = nil
    vim.cmd("DiffviewOpen")
    return
  end

  local base = detect_base_branch(root)
  if base ~= "HEAD" then
    local bdiff = vim.fn.systemlist({ "git", "-C", root, "diff", "--name-only", base .. "...HEAD" })
    if vim.v.shell_error == 0 and #bdiff > 0 then
      state.review_rev = base .. "...HEAD"
      vim.cmd("DiffviewOpen " .. state.review_rev)
      notify("PairReview: branch changes (" .. state.review_rev .. ")")
      return
    end
  end

  vim.fn.systemlist({ "git", "-C", root, "rev-parse", "--verify", "--quiet", "HEAD~1" })
  if vim.v.shell_error == 0 then
    state.review_rev = "HEAD~1..HEAD"
    vim.cmd("DiffviewOpen HEAD~1..HEAD")
    notify("PairReview: working tree clean — showing last commit (HEAD~1..HEAD)")
    return
  end

  state.review_rev = nil
  vim.cmd("DiffviewOpen")
end

-- ── Diff & Statusline Helpers ────────────────────────────────────────────────

function M.diff()
  if vim.fn.exists(":Gvdiffsplit") == 2 then vim.cmd("Gvdiffsplit") else vim.cmd("diffthis") end
end

-- Expose compact status string for any future statusline integration
function M.statusline()
  if not state.active then return "" end
  return (state.paused and "◐ PAIR PAUSED" or "● PAIR LIVE") .. string.format(" (%d)", #state.batch)
end

-- ── Autocmds ─────────────────────────────────────────────────────────────────

vim.api.nvim_create_autocmd("ColorScheme", {
  group = augroup,
  callback = setup_highlights,
})

vim.api.nvim_create_autocmd("VimResized", {
  group = augroup,
  callback = function()
    if state.active and state.hud_info then
      render_hud(state.hud_info.badge, state.hud_info.detail, state.hud_info.kind)
    end
  end,
})

vim.api.nvim_create_autocmd({ "BufEnter", "BufReadPost" }, {
  group = augroup,
  callback = function(ev)
    render_steer_marks_for_buf(ev.buf)
    if state.active then
      local name = vim.api.nvim_buf_get_name(ev.buf)
      local rel = to_rel(name)
      if rel and not state.snapshots[rel] then
        local txt = buf_text(ev.buf)
        if txt then state.snapshots[rel] = txt end
      end
      -- If user manually flipped to another code buffer (e.g. <Space>1-9 Harpoon) mid-pass, grant a 5s grace window
      if #state.batch > 0 and vim.bo[ev.buf].buftype == "" and not is_tree_sidebar_buf(ev.buf) and name ~= "" then
        if uv.now() > (state.self_nav_until or 0) and rel and rel ~= state.last_rel then
          state.user_nav_until = uv.now() + 5000
        end
      end
      update_code_winbar(vim.api.nvim_get_current_win())
    end
  end,
})

vim.api.nvim_create_autocmd("CursorMoved", {
  group = augroup,
  callback = function()
    if state.active then
      update_code_winbar(vim.api.nvim_get_current_win())
    end
  end,
})

vim.api.nvim_create_autocmd("BufWritePost", {
  group = augroup,
  callback = function(ev)
    if not state.active then return end
    local rel = to_rel(vim.api.nvim_buf_get_name(ev.buf))
    if not rel then return end
    state.last_self_write[rel] = uv.now()
    local txt = buf_text(ev.buf)
    if txt then state.snapshots[rel] = txt end
  end,
})

vim.api.nvim_create_autocmd("InsertEnter", {
  group = augroup,
  callback = function(ev)
    clear_flash_for_buf(ev.buf)
  end,
})

vim.api.nvim_create_autocmd({ "InsertLeave", "WinEnter" }, {
  group = augroup,
  callback = function()
    if state.nt_refresh_pending then
      vim.schedule(function() refresh_nerdtree_silent(false) end)
    end
    if not state.active or state.paused or not state.queued_jump then return end
    vim.schedule(function()
      if not state.active or state.paused or not state.queued_jump then return end
      local busy = user_is_busy()
      if not busy then
        local target = state.queued_jump
        state.queued_jump = nil
        follow_file(target, true)
      end
    end)
  end,
})

-- Keep NERDTree live-synced with newly created/deleted files & folders (even when PairFollow is OFF)
vim.api.nvim_create_autocmd("FileType", {
  group = augroup,
  pattern = "nerdtree",
  callback = function()
    vim.schedule(ensure_nerdtree_watcher)
  end,
})

vim.api.nvim_create_autocmd("FocusGained", {
  group = augroup,
  callback = function()
    if find_nerdtree_win() then
      ensure_nerdtree_watcher()
      schedule_nerdtree_refresh(100)
    end
  end,
})

vim.api.nvim_create_autocmd("WinClosed", {
  group = augroup,
  callback = function()
    if state.nt_watcher then
      vim.schedule(function()
        if not find_nerdtree_win() then
          stop_nerdtree_watcher()
        end
      end)
    end
  end,
})

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = augroup,
  callback = stop_nerdtree_watcher,
})

-- ── User Commands & Keymaps (6 core keys; everything else lives in <Space>pt) ─

local SUBCOMMANDS = {
  toggle  = function() M.toggle() end,
  pause   = function() M.toggle_pause() end,
  hub     = function() M.tree() end,
  review  = function() M.review() end,
  model   = function() M.pick_model() end,
  ask     = function() M.ask(false) end,
  explain = function() M.explain(false) end,
  steer   = function() M.steer(false) end,
  diff    = function() M.diff() end,
  tmux    = function() M.pick_tmux_target() end,
  clear   = function() M.clear() end,
}

vim.api.nvim_create_user_command("Pair", function(o)
  local raw = trim(o.args)
  if raw == "" then
    M.toggle()
    return
  end
  local cmd, rest = raw:match("^(%S+)%s*(.*)$")
  if cmd == "review" then
    M.review(rest ~= "" and rest or nil)
  elseif cmd == "model" and rest ~= "" then
    local cli_arg, model_arg = rest:match("^(%S+)%s*(.*)$")
    if cli_arg and vim.fn.executable(cli_arg) == 1 then
      state.cli = cli_arg
      state.model = model_arg ~= "" and model_arg or nil
      save_settings()
      if refresh_panel then refresh_panel() end
      notify("⚡ Pair harness set → " .. active_cli_label())
    else
      notify("CLI not found on PATH: " .. tostring(cli_arg), vim.log.levels.WARN)
    end
  elseif SUBCOMMANDS[cmd] then
    SUBCOMMANDS[cmd]()
  else
    M.start(raw)
  end
end, {
  nargs = "*",
  complete = function(lead)
    local keys = vim.tbl_keys(SUBCOMMANDS)
    table.sort(keys)
    return vim.tbl_filter(function(k) return k:find("^" .. vim.pesc(lead)) ~= nil end, keys)
  end,
})

vim.api.nvim_create_user_command("PairFollow", function(o)
  if o.args ~= "" then M.start(o.args) else M.toggle() end
end, { nargs = "?" })

-- Uses <leader>p* (leaves <leader>pf for Harpoon nav_prev and <leader>l* for CoC)
vim.keymap.set("n", "<leader>pp", M.toggle, { silent = true, desc = "Pair: Toggle live follow" })
vim.keymap.set("n", "<leader>pt", M.tree, { silent = true, desc = "Pair: Open hub (files, notes, actions)" })
vim.keymap.set("n", "<leader>pr", function() M.review() end, { silent = true, desc = "Pair: Review full diff" })
vim.keymap.set("n", "<leader>pa", function() M.ask(false) end, { silent = true, desc = "Pair: Ask about line (async AI)" })
vim.keymap.set("x", "<leader>pa", function() M.ask(true) end, { silent = true, desc = "Pair: Ask about selection (async AI)" })
vim.keymap.set("n", "<leader>pe", function() M.explain(false) end, { silent = true, desc = "Pair: Explain line (async AI)" })
vim.keymap.set("x", "<leader>pe", function() M.explain(true) end, { silent = true, desc = "Pair: Explain selection (async AI)" })
vim.keymap.set("n", "<leader>ps", function() M.steer(false) end, { silent = true, desc = "Pair: Steer line (live edit)" })
vim.keymap.set("x", "<leader>ps", function() M.steer(true) end, { silent = true, desc = "Pair: Steer selection (live edit)" })

return M
