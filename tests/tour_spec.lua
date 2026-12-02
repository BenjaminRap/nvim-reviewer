local fx = require("tests.fixture")

-- A fake Claude for a whole tour: it picks parts, comments them and writes a quiz.
local function fake(prompts)
  return function(prompt, opts, cb)
    prompts[opts.use] = prompt
    if opts.use == "overview" then
      return cb(nil, {
        parts = {
          { path = "src/app.ts", ranges = { { from = 2, to = 3, why = "b and c" }, { from = 3, to = 4, why = "d" } } },
          { path = "src/missing.ts", ranges = { { from = 1, to = 2 } } },
          { path = "./src/new.ts", ranges = { { from = 1, to = 9, why = "too long, cut to the file" } } },
        },
        summary = "Two small modules.", flows = { { name = "Values", description = "app.ts exports them." } },
        concepts = {}, risks = {},
        files = { { path = "src/app.ts", role = "the values", links = {} } },
        path = { { stage = "Values", why = "what is exported", files = { { path = "src/app.ts", why = "the constants" } } } },
      }, { cost = 0.5 })
    elseif opts.use == "comments" then
      return cb(nil, { files = {
        { path = "src/app.ts", summary = "The values.", changes = "Read b, c and d.", comments = { { block = "B1", text = "b is 20." } } },
        { path = "src/new.ts", summary = "Fresh values.", changes = "Two exports.", comments = { { block = "B1", text = "Exports." } } },
      } }, { cost = 0.1 })
    elseif opts.use == "quiz" then
      return cb(nil, { questions = {
        { level = 1, type = "single", prompt = "What is b?", code = "const b = 20", choices = { "2", "20" }, answer = { 1 },
          reference = "20", explanation = "line 2", refs = { { path = "src/app.ts", line = 2 } } },
        { level = 2, type = "single", prompt = "Bad ref", choices = { "a", "b" }, answer = { 0 }, refs = { { path = "src/nope.ts", line = 1 } } },
      } }, { cost = 0.2 })
    end
    cb("unexpected use " .. tostring(opts.use))
  end
end

describe("tour", function()
  local claude = require("reviewer.claude")
  local real = claude.run

  it("starts with no parts and offers to pick them", function()
    fx.review()
    local core = require("reviewer.core")
    local step = require("reviewer").start_tour("feature", "The values")
    expect(step.id).equal("tour:feature~the-values")
    expect(step.kind).equal("tour")
    expect(step.label).equal("tour of feature · The values")
    expect(#core.files()).equal(0, "no files before the parts are picked")
    expect(fx.shown()[1]).contains("no parts picked yet")
    local plan = require("reviewer.prepare").plan_text(require("reviewer.prepare").plan(step))
    expect(plan).contains("pick the parts to read")
    expect(plan).contains("quiz (1 call)")
  end)

  it("picks the parts, comments them and writes a quiz", function()
    local core, prepare, explain = require("reviewer.core"), require("reviewer.prepare"), require("reviewer.explain")
    local prompts = {}
    claude.run = fake(prompts)
    prepare.step(core.step, { confirmed = true })
    claude.run = real
    expect(prompts.overview).contains("guided reading of branch feature")
    expect(prompts.overview).contains("The reading focuses on: The values.")
    expect(prompts.comments).contains("selected for reading")
    expect(prompts.comments).contains("=== FILE src/app.ts (3 lines selected)")
    expect(prompts.quiz).contains("src/app.ts: 2-4")

    local sel = core.selection(core.project, core.step.id)
    expect(sel.commit).equal(vim.trim(fx.git({ "rev-parse", "origin/feature" }, fx.root)))
    expect(core.step.head_ref).equal(sel.commit, "pinned to the commit the parts were read at")
    local files = core.files()
    expect(#files).equal(2, "the missing file is dropped")
    expect({ files[1].path, files[1].add, files[1].ranges[1].from, files[1].ranges[1].to }).equal({ "src/app.ts", 3, 2, 4 })
    expect({ files[2].path, files[2].add }).equal({ "src/new.ts", 2 })
    expect(explain.overview(core.project, core.step).summary).equal("Two small modules.")
    expect(core.reading_path().stages[1].stage).equal("Values")

    local quiz = vim.json.decode(table.concat(vim.fn.readfile(core.quiz_file(core.step.id)), "\n"))
    expect(#quiz.questions).equal(1, "the question with a bad ref is dropped")
    expect(quiz.ref).equal(sel.commit)
  end)

  it("draws the picked parts in green, with their comments", function()
    local core, render = require("reviewer.core"), require("reviewer.render")
    require("reviewer.review").open_path(core.step, "src/app.ts")
    local ctx = core.buffers[vim.api.nvim_get_current_buf()]
    expect(#ctx.hunks).equal(1)
    expect({ ctx.hunks[1].new_start, ctx.hunks[1].new_count, #ctx.hunks[1].removed }).equal({ 2, 3, 0 })
    expect(ctx.hunks[1].label).equal("selected L2–4")
    local green, removed, comment = {}, false, false
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, render.ns, 0, -1, { details = true })) do
      if m[4].line_hl_group == "ReviewerAdd" then green[#green + 1] = m[2] + 1 end
      if m[4].virt_lines and m[4].priority == 10 then removed = true end
      if m[4].virt_lines and m[4].priority == 20 then comment = true end
    end
    table.sort(green)
    expect(green).equal({ 2, 3, 4 }, "only the selected lines are green")
    expect(removed).falsy("no removed lines in a tour")
    expect(comment).truthy("Claude's comment drawn")
    expect(require("reviewer.split").active()).falsy("no side by side in a tour")
  end)

  it("is continued from :Review and from the progress view", function()
    local core = require("reviewer.core")
    local id = core.step.id
    expect({ core.last(core.project) }).equal({ "tour", id })
    require("reviewer").start_review("main", "feature")
    expect(core.step.kind == "tour").falsy()
    require("reviewer").start_review(id)
    expect(core.step.kind).equal("tour")
    expect(#core.files()).equal(2, "the parts are kept")
  end)

  it("stays on its commit when the branch moves, and says so", function()
    local core = require("reviewer.core")
    local id = core.step.id
    local sel = core.selection(core.project, id)
    fx.git({ "checkout", "-q", "feature" }, fx.root)
    vim.fn.writefile({ "// moved", "const a = 1", "const b = 20", "const c = 3", "const d = 4", "export { a, b, c, d }" }, fx.root .. "/src/app.ts")
    fx.git({ "commit", "-q", "-am", "Moved app" }, fx.root)
    fx.git({ "push", "-q", "origin", "feature" }, fx.root)
    fx.git({ "checkout", "-q", "main" }, fx.root)
    local ui, said = require("reviewer.ui"), {}
    local notify = ui.notify
    ui.notify = function(msg) said[#said + 1] = msg end
    require("reviewer").start_review(id)
    ui.notify = notify
    expect(core.step.head_ref).equal(sel.commit)
    expect(table.concat(said, "\n")).contains("moved since its parts were picked")
    require("reviewer.review").open_path(core.step, "src/app.ts")
    local ctx = core.buffers[vim.api.nvim_get_current_buf()]
    expect(ctx.lines[2]).equal("const b = 20", "the file at the pinned commit")
  end)

  it("picks the parts again on the latest commit with :Review! prepare overview", function()
    local core, prepare = require("reviewer.core"), require("reviewer.prepare")
    claude.run = fake({})
    prepare.step(core.step, { confirmed = true, force = true, stages = { overview = true } })
    claude.run = real
    local latest = vim.trim(fx.git({ "rev-parse", "origin/feature" }, fx.root))
    expect(core.step.head_ref).equal(latest)
    expect(core.selection(core.project, core.step.id).commit).equal(latest)
  end)

  it("takes the branch checked out and the words after it as the focus", function()
    local init, core = require("reviewer"), require("reviewer.core")
    init.tour({ "auth", "flow" })
    expect(core.step.id).equal("tour:main~auth-flow")
    init.tour({ "feature" })
    expect(core.step.id).equal("tour:feature")
  end)
end)
