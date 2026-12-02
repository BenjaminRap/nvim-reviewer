local fx = require("tests.fixture")

describe("quiz", function()
  it("keeps only questions whose references and snippets match the code", function()
    fx.review()
    local kept, dropped = require("reviewer.prepare").validate({
      { type = "single", prompt = "ok", choices = { "a", "b" }, answer = { 1 }, code = "const b = 20", refs = { { path = "src/app.ts", line = 2 } } },
      { type = "single", prompt = "bad line", choices = { "a", "b" }, answer = { 0 }, refs = { { path = "src/app.ts", line = 99 } } },
      { type = "open", prompt = "bad code", code = "const z = 9", refs = { { path = "src/app.ts", line = 1 } } },
      { type = "single", prompt = "bad answer", choices = { "a" }, answer = { 3 }, refs = { { path = "src/app.ts", line = 1 } } },
    }, "origin/feature", "t-q")
    expect(#kept).equal(1, "kept")
    expect(#dropped).equal(3, "dropped")
    expect(kept[1].id).equal("t-q01")
  end)

  it("grades choice questions and saves the attempts", function()
    local core, quiz, state = require("reviewer.core"), require("reviewer.quiz"), require("reviewer.state")
    local id = core.step.id
    vim.fn.mkdir(core.project.quiz_dir, "p")
    vim.fn.writefile({ vim.json.encode({ id = id, title = "t", ref = "origin/feature", questions = {
      { id = "x-q1", level = 1, type = "single", prompt = "one", choices = { "a", "b", "c" }, answer = { 1 }, refs = {} },
      { id = "x-q2", level = 1, type = "multi", prompt = "two", choices = { "a", "b", "c" }, answer = { 0, 2 }, refs = {} },
    } }) }, core.quiz_file(id))
    quiz.reload()
    quiz.open_question(id, "x-q1")
    quiz.toggle_choice(2)
    quiz.submit()
    expect(state.get(core.project).attempts["x-q1"].last.verdict).equal("correct")
    quiz.go(1)
    quiz.toggle_choice(1)
    quiz.submit()
    expect(state.get(core.project).attempts["x-q2"].last.verdict).equal("partial")
    quiz.close()
  end)

  it("picks choice d with d, and gives up only through the I don't know line", function()
    fx.review()
    local core, quiz, state = require("reviewer.core"), require("reviewer.quiz"), require("reviewer.state")
    local id = core.step.id
    vim.fn.writefile({ vim.json.encode({ id = id, title = "t", ref = "origin/feature", questions = {
      { id = "d-q1", level = 1, type = "single", prompt = "four", choices = { "a", "b", "c", "d" }, answer = { 3 }, refs = {} },
      { id = "d-q2", level = 1, type = "open", prompt = "why?", reference = "because", refs = {} },
    } }) }, core.quiz_file(id))
    quiz.reload()
    quiz.open_question(id, "d-q1")
    expect(vim.fn.maparg(" ", "n", false, true)).equal({}, "<Space> mapped")
    fx.press("d")
    expect(quiz.s.sel).equal({ [4] = true }, "picked")
    expect(state.get(core.project).attempts["d-q1"]).equal(nil, "given up on d")
    fx.press("?")
    expect(quiz.s.sel).equal({}, "choices cleared")
    fx.cursor_on("[x] ?. I don't know")
    fx.press("<CR>")
    expect(state.get(core.project).attempts["d-q1"].last.verdict).equal("wrong")
    fx.press("<CR>")
    fx.press("?")
    fx.press("<CR>")
    expect(state.get(core.project).attempts["d-q2"].last.verdict).equal("wrong")
    quiz.close()
  end)

  it("skips an open question answered skip without asking Claude", function()
    local core, quiz, state, ui, claude = require("reviewer.core"), require("reviewer.quiz"), require("reviewer.state"), require("reviewer.ui"), require("reviewer.claude")
    local id = core.step.id
    vim.fn.writefile({ vim.json.encode({ id = id, title = "t", ref = "origin/feature", questions = {
      { id = "s-q1", level = 1, type = "open", prompt = "why?", reference = "because", refs = {} },
      { id = "s-q2", level = 1, type = "open", prompt = "how?", reference = "like this", refs = {} },
    } }) }, core.quiz_file(id))
    quiz.reload()
    local input, run, called = ui.input, claude.run, false
    ui.input = function(_, cb) cb("skip") end
    claude.run = function() called = true end
    quiz.open_question(id, "s-q1")
    quiz.answer()
    ui.input, claude.run = input, run
    expect(called).equal(false, "Claude called")
    expect(state.get(core.project).attempts["s-q1"]).equal(nil, "attempt saved")
    expect(quiz.s.items[quiz.s.pos].id).equal("s-q2")
    quiz.close()
  end)

  it("shows the question above the answer box and sends only the answer", function()
    local core, quiz, config, claude = require("reviewer.core"), require("reviewer.quiz"), require("reviewer.config"), require("reviewer.claude")
    local id = core.step.id
    vim.fn.writefile({ vim.json.encode({ id = id, title = "t", ref = "origin/feature", questions = {
      { id = "h-q1", level = 1, type = "open", prompt = "Why is b 20?", code = "const b = 20", codeLang = "ts", reference = "because", refs = {} },
    } }) }, core.quiz_file(id))
    quiz.reload()
    local run, sent = claude.run, nil
    claude.run = function(prompt) sent = prompt end
    config.options.ai.grade_open_answers = true
    quiz.open_question(id, "h-q1")
    quiz.answer()
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    expect(lines[1]).equal("Why is b 20?")
    expect(lines[4]).equal("const b = 20")
    expect(lines[#lines]).equal("")
    vim.api.nvim_buf_set_lines(0, -2, -1, false, { "It was changed", "on purpose" })
    vim.cmd("stopinsert")
    fx.press("<CR>")
    claude.run = run
    expect(quiz.s.text).equal("It was changed\non purpose")
    expect(sent).contains('"""It was changed\non purpose"""')
    quiz.close()
  end)
end)
