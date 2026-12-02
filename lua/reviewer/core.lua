-- Session state shared by every module: the repository and the review (two
-- branches) being looked at, and which buffer shows which reviewed file.
-- A review is called a "step" in the code:
-- { id, label, base_branch, branch, base_ref, head_ref, base_commit, merged }.
local config = require("reviewer.config")
local state = require("reviewer.state")
local git = require("reviewer.git")
local ui = require("reviewer.ui")

local M = {
  project = nil, -- the repository's settings (config.repo)
  step = nil, -- the current review
  buffers = {}, -- bufnr -> ctx { project, step, file, path, hunks, dir }
  listeners = {}, -- callbacks run after any change worth redrawing
}

function M.on_change(fn) M.listeners[#M.listeners + 1] = fn end
function M.changed() for _, fn in ipairs(M.listeners) do pcall(fn) end end

-- Repository of the current directory.
function M.repo_here()
  local out = git.run({ "rev-parse", "--show-toplevel" }, vim.uv.cwd())
  if not out then return nil end
  local root = vim.trim(out)
  -- inside the hidden checkout, use the repository it belongs to
  local common = git.run({ "rev-parse", "--path-format=absolute", "--git-common-dir" }, root)
  if common then
    common = vim.fs.normalize(vim.trim(common))
    if vim.fs.basename(common) == ".git" then root = vim.fs.dirname(common) end
  end
  return config.repo(root)
end

-- `name` as given: <remote>/<name> when that ref exists, else the name itself.
function M.resolve(repo, name)
  if not name or name == "" then return nil end
  if name:sub(1, #repo.remote + 1) == repo.remote .. "/" and git.rev(repo, name) then return name end
  local remote = repo.remote .. "/" .. name
  if git.rev(repo, remote) then return remote end
  if git.rev(repo, name) then return name end
  return nil
end

-- A tour: a guided reading of a branch, with no diff. Claude picks the parts
-- to read; they are shown like added lines. Its id is "tour:<branch>" or
-- "tour:<branch>~<slug of the focus>" ("~" cannot be in a branch name).
function M.tour_id(branch, focus)
  local slug = (focus or ""):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""):sub(1, 30):gsub("%-+$", "")
  return "tour:" .. branch .. (slug ~= "" and ("~" .. slug) or "")
end

function M.is_tour(step) return step ~= nil and step.kind == "tour" end

local function tour_file(repo, id)
  return repo.data_dir .. "/reviews/" .. id:gsub("[^%w%-_.]", "_") .. "/tour.json"
end

-- The parts picked for a tour: { commit, focus, hash, at, files = { { path, ranges = { { from, to, why } } } } }, or nil.
function M.selection(repo, id)
  local fh = io.open(tour_file(repo, id), "r")
  if not fh then return nil end
  local text = fh:read("*a")
  fh:close()
  local ok, sel = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if ok and type(sel) == "table" and type(sel.files) == "table" then return sel end
end

function M.save_selection(repo, id, sel)
  sel.hash = vim.fn.sha256(vim.json.encode({ sel.commit, sel.files }))
  local path = tour_file(repo, id)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fh = io.open(path, "w")
  if not fh then return nil end
  fh:write(vim.json.encode(sel))
  fh:close()
  return sel
end

-- The review object of a tour. It stays on the commit its parts were picked
-- at, so the line ranges, comments and quiz keep matching the files.
function M.tour(repo, id)
  local branch = id:match("^tour:(.-)~") or id:match("^tour:(.*)$")
  if not branch or branch == "" then return nil, "not a tour: " .. id end
  local sel = M.selection(repo, id)
  local saved = (state.get(repo).reviews or {})[id] or {}
  local focus = (sel and sel.focus) or saved.focus
  local pinned = sel and sel.commit and git.rev(repo, sel.commit) and sel.commit or nil
  local head_ref = pinned or M.resolve(repo, branch) or (saved.head_commit and git.rev(repo, saved.head_commit) and saved.head_commit)
  if not head_ref then return nil, "unknown branch '" .. branch .. "' (run :Review fetch?)" end
  local label = "tour of " .. branch .. ((focus and focus ~= "") and (" · " .. vim.fn.strcharpart(focus, 0, 40)) or "")
  return { kind = "tour", id = id, label = label, branch = branch, head_ref = head_ref, focus = focus, pinned = pinned ~= nil }
end

-- Before picking the parts again: the tour follows its branch's latest commit.
function M.unpin_tour(step)
  local ref = M.resolve(M.project, step.branch)
  if ref then step.head_ref = ref end
  step.pinned, step._dir, step._hash = false, nil, nil
  git.clear_cache()
end

-- Review object from a pair of names ("main", "feature") or an id ("main..feature", "tour:main").
function M.review(repo, base, head)
  if base == "tour" and head then return M.tour(repo, head) end
  if head == nil and base and base:match("^tour:") then return M.tour(repo, base) end
  if head == nil and base and base:find("%.%.") then base, head = base:match("^(.-)%.%.(.*)$") end
  local id = tostring(base) .. ".." .. tostring(head)
  -- a branch deleted since (often after its merge): the commit saved last time
  local saved = (state.get(repo).reviews or {})[id] or {}
  local function ref(name, commit) return M.resolve(repo, name) or (commit and git.rev(repo, commit) and commit) end
  local base_ref, head_ref = ref(base, saved.base_commit), ref(head, saved.head_commit)
  if not base_ref then return nil, "unknown branch '" .. tostring(base) .. "' (run :Review fetch?)" end
  if not head_ref then return nil, "unknown branch '" .. tostring(head) .. "' (run :Review fetch?)" end
  local base_commit, merged = M.base_commit(repo, id, base_ref, head_ref)
  return { id = id, label = base .. " → " .. head, base_branch = base, branch = head, base_ref = base_ref, head_ref = head_ref,
    base_commit = base_commit, merged = merged }
end

-- The commit a review compares with: where the branch left its base. Once the
-- branch is merged into its base, that point is the branch itself and nothing
-- would be left, so the base it had before the merge is used instead: found
-- from the merge commit, else the one saved the last time the review was opened.
function M.base_commit(repo, id, base_ref, head_ref)
  local head = git.rev(repo, head_ref)
  local fork = git.merge_base(repo, base_ref, head_ref) or git.rev(repo, base_ref)
  if fork ~= head then return fork, false end
  local before = git.base_before_merge(repo, base_ref, head_ref)
  local from_merge = before and git.merge_base(repo, before, head_ref)
  if from_merge and from_merge ~= head then return from_merge, true end
  local saved = ((state.get(repo).reviews or {})[id] or {}).base_commit
  if saved and git.rev(repo, saved) and saved ~= head then return saved, true end
  return fork, true
end

-- Start (or switch to) a review in the repository of the current directory.
function M.start(base, head)
  local repo = M.repo_here()
  if not repo then
    ui.notify("not inside a git repository", vim.log.levels.ERROR)
    return nil
  end
  local review, err = M.review(repo, base, head)
  if not review then
    ui.notify(err, vim.log.levels.ERROR)
    return nil
  end
  local switching = M.step and M.step.id ~= review.id
  M.project, M.step = repo, review
  if switching then
    M.forget_buffers()
    require("reviewer.browser").wipe()
  end
  local st = state.get(repo)
  st.reviews = st.reviews or {}
  if review.kind == "tour" then
    st.ui.last = { base = "tour", head = review.id }
    local head_commit = git.rev(repo, review.head_ref)
    st.reviews[review.id] = { tour = true, branch = review.branch, focus = review.focus, at = state.now(), head_commit = head_commit }
    state.save(repo)
    local latest = git.rev(repo, M.resolve(repo, review.branch) or review.head_ref)
    if review.pinned and latest and latest ~= head_commit then
      ui.notify(("%s moved since its parts were picked: the tour stays on %s. :Review! prepare overview picks them again on the latest commit.")
        :format(review.branch, head_commit:sub(1, 8)), vim.log.levels.WARN)
    end
    return review
  end
  st.ui.last = { base = review.base_branch, head = review.branch }
  local head_commit = git.rev(repo, review.head_ref)
  local empty = review.base_commit == head_commit
  st.reviews[review.id] = { base = review.base_branch, head = review.branch, at = state.now(),
    base_commit = (not empty) and review.base_commit or nil, head_commit = head_commit }
  state.save(repo)
  if empty and review.merged then
    ui.notify(("%s is already in %s and its earlier base is unknown, so there is nothing to show. Review it from the commit %s was at before: :Review <commit> %s")
      :format(review.branch, review.base_branch, review.base_branch, review.branch), vim.log.levels.WARN)
  end
  return review
end

-- Drop the overlays of the previous review; reload files of the hidden checkout,
-- which is about to move to another commit.
function M.forget_buffers()
  local render = require("reviewer.render")
  for buf in pairs(M.buffers) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, render.ns, 0, -1)
      pcall(function() vim.bo[buf].modifiable = true ; vim.bo[buf].readonly = false end)
    end
  end
  M.buffers, M.current = {}, nil
end

-- Quiz file of a review id ("main..feature" -> quiz-main..feature.json).
function M.quiz_file(id)
  return M.project.quiz_dir .. "/quiz-" .. id:gsub("[^%w%-_.]", "_") .. ".json"
end

-- The last review of this repository, if any.
function M.last(repo)
  local l = state.get(repo).ui.last
  if l and l.base and l.head then return l.base, l.head end
end

function M.files(step)
  return git.changed_files(M.project, step or M.step)
end

-- Claude's reading path of a step (written with the overview), or nil:
-- { stages = { { stage, why, files = { { path, why } } } }, total = n,
--   pos = { [path] = { n = position in the path, stage = stage index, why = ... } } }
local path_cache = setmetatable({}, { __mode = "k" })
function M.reading_path(step)
  step = step or M.step
  if not (M.project and step) then return nil end
  local o = require("reviewer.explain").overview(M.project, step)
  if not (o and type(o.path) == "table" and #o.path > 0) then return nil end
  if path_cache[o] then return path_cache[o] end
  local rp, n = { stages = o.path, pos = {} }, 0
  for si, st in ipairs(o.path) do
    for _, pf in ipairs(st.files or {}) do
      n = n + 1
      rp.pos[pf.path] = { n = n, stage = si, why = pf.why }
    end
  end
  rp.total = n
  path_cache[o] = rp
  return rp
end

-- Reading-order group of a path for this project: the stage of Claude's
-- reading path when there is one, otherwise the configured groups (after the
-- stages, for files the path left out).
function M.group_of(file, step)
  if file.generated then return { label = "Generated files", order = 100099 } end
  local rp = M.reading_path(step)
  local p = rp and rp.pos[file.path]
  if p then return { label = ("%d · %s"):format(p.stage, rp.stages[p.stage].stage), order = p.stage } end
  local base = rp and 100000 or 0
  for _, g in ipairs(M.project.groups) do
    for _, pat in ipairs(g.patterns) do
      if file.path:find(pat) then return { label = g.label, order = base + g.order } end
    end
  end
  return { label = "Other", order = base + 98 }
end

-- Files of the review in display order, honouring the filters.
function M.ordered(step, opts)
  step = step or M.step
  opts = opts or {}
  local files = {}
  for _, f in ipairs(M.files(step)) do
    if not (opts.hide_generated and f.generated) then files[#files + 1] = f end
  end
  if (opts.order or "reading") == "reading" then
    local rp = M.reading_path(step)
    table.sort(files, function(a, b)
      local ga, gb = M.group_of(a, step), M.group_of(b, step)
      if ga.order ~= gb.order then return ga.order < gb.order end
      local pa, pb = rp and rp.pos[a.path], rp and rp.pos[b.path]
      if pa and pb then return pa.n < pb.n end
      return a.path < b.path
    end)
  else
    table.sort(files, function(a, b) return a.path < b.path end)
  end
  return files
end

function M.is_read(path, step) return state.is_read(M.project, (step or M.step).id, path) end

function M.reviewable(step)
  local n, read = 0, 0
  for _, f in ipairs(M.files(step)) do
    if not f.generated then
      n = n + 1
      if M.is_read(f.path, step) then read = read + 1 end
    end
  end
  return read, n
end

-- Everything needed to show and comment one file of a step.
function M.make_ctx(step, f)
  local diff = require("reviewer.diff")
  local dir, err = git.step_dir(M.project, step, true)
  if not dir then
    ui.notify(err or "no checkout for this review", vim.log.levels.WARN)
    return nil
  end
  local text = git.diff(M.project, step, f)
  local ctx = { project = M.project, step = step, file = f, dir = dir, hunks = diff.parse(text), hash = vim.fn.sha256(text) }
  if M.is_tour(step) then
    for _, h in ipairs(ctx.hunks) do
      h.label = ("selected L%d–%d"):format(h.new_start, h.new_start + h.new_count - 1)
    end
  end
  if f.status == "D" then
    ctx.deleted = true
    ctx.lines = {}
  else
    local fh = io.open(dir .. "/" .. f.path, "r")
    local content = fh and fh:read("*a") or ""
    if fh then fh:close() end
    ctx.lines = vim.split(content, "\n", { plain = true })
    if ctx.lines[#ctx.lines] == "" then ctx.lines[#ctx.lines] = nil end
  end
  return ctx
end

-- The reviewed file a path belongs to, if any (for buffers opened any way).
function M.locate(abs)
  if not M.project or not M.step then return nil end
  abs = vim.fs.normalize(abs)
  local dir = git.step_dir(M.project, M.step, false)
  if dir and abs:sub(1, #dir + 1) == dir .. "/" then
    local f = git.find_file(M.project, M.step, abs:sub(#dir + 2))
    if f then return M.step, f, dir end
  end
end

return M
