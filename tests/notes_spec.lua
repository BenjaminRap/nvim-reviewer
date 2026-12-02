local fx = require("tests.fixture")

local function note_marks()
  local out = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, require("reviewer.render").ns, 0, -1, { details = true })) do
    -- the note itself: a virtual line above its line, its text after the ✎
    for _, l in ipairs(m[4].virt_lines or {}) do
      for i, c in ipairs(l) do
        if c[2] == "ReviewerNote" and l[i + 1] then
          out[#out + 1] = { line = m[2] + 1, text = l[i + 1][1] }
          break
        end
      end
    end
  end
  return out
end

-- Write `text` in the note input that edit_here opened, then save it.
local function type_note(text)
  vim.cmd("stopinsert")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  fx.press("<CR>")
end

describe("notes", function()
  it("adds a note on a line and shows it there", function()
    fx.review()
    require("reviewer.review").open_path(require("reviewer.core").step, "src/app.ts")
    fx.cursor_on("const b = 20")
    require("reviewer.notes").edit_here()
    type_note("check 20.")
    local m = note_marks()
    expect(#m).equal(1, "one note")
    expect(m[1].line).equal(2)
    expect(m[1].text).equal("check 20.")
  end)

  it("edits the note under the cursor, and an empty note deletes it", function()
    fx.cursor_on("const b = 20")
    require("reviewer.notes").edit_here()
    expect(vim.api.nvim_get_current_line()).equal("check 20.", "the input holds the note")
    type_note("check 20 and 2.")
    expect(note_marks()[1].text).equal("check 20 and 2.")
    fx.cursor_on("const b = 20")
    require("reviewer.notes").edit_here()
    type_note("")
    expect(#note_marks()).equal(0, "deleted")
  end)

  it("stays on the line it was written on inside a changed block", function()
    fx.cursor_on("export { a, b, c, d }") -- second line of the block "const d = 4" / "export ..."
    require("reviewer.notes").edit_here()
    type_note("about d.")
    local m = note_marks()
    expect(#m).equal(1, "one note")
    expect(m[1].line).equal(5, "on its own line, not the top of the block")
    expect(m[1].text).equal("about d.")
    fx.cursor_on("const d = 4")
    require("reviewer.notes").edit_here()
    expect(vim.api.nvim_get_current_line()).equal("", "another line of the block starts a new note")
    vim.cmd("stopinsert")
    fx.press("q")
    fx.cursor_on("export { a, b, c, d }")
    require("reviewer.notes").edit_here()
    expect(vim.api.nvim_get_current_line()).equal("about d.", "the note is edited from its own line")
    type_note("")
    expect(#note_marks()).equal(0, "deleted")
  end)

  it("shows a long note in full with inline comments, never cut", function()
    fx.cursor_on("const c = 3")
    require("reviewer.notes").edit_here()
    type_note(string.rep("long words ", 40) .. "end.")
    local rows = 0
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, require("reviewer.render").ns, 0, -1, { details = true })) do
      for _, l in ipairs(m[4].virt_lines or {}) do
        for _, c in ipairs(l) do
          expect(c[1]:find("…", 1, true) == nil).truthy("not cut")
          if c[1]:find("long words", 1, true) then rows = rows + 1 end
        end
      end
    end
    expect(rows > 1).truthy("wrapped on several lines")
    fx.cursor_on("const c = 3")
    require("reviewer.notes").edit_here()
    type_note("")
  end)

  it("keeps the lines of a note saved on a whole block", function()
    local notes = require("reviewer.notes")
    expect({ notes.resolve({ line = 4, end_line = 5, code = "const d = 4" }, { "x", "y", "z", "const d = 4", "e" }) }).equal({ 4, 5 })
  end)

  it("follows its line when the code moves, and lists notes in the quickfix list", function()
    local notes = require("reviewer.notes")
    expect(notes.resolve({ line = 2, code = "b" }, { "x", "a", "b" })).equal(3)
    expect(notes.resolve({ line = 9, code = "gone" }, { "a", "b" })).equal(2)
    fx.cursor_on("const c = 3")
    notes.edit_here()
    type_note("check c")
    expect(notes.count("src/app.ts")).equal(1)
    notes.quickfix()
    local qf = vim.fn.getqflist()
    expect(#qf).equal(1)
    expect(qf[1].lnum).equal(3)
    expect(qf[1].text).equal("[note] check c")
    vim.cmd("cclose")
  end)

  it("makes questions and issues from a final ? and !, and marks them done", function()
    local notes = require("reviewer.notes")
    expect({ notes.parse("why?") }).equal({ "question", "why?" })
    expect({ notes.parse("fix this! ") }).equal({ "issue", "fix this!" })
    expect({ notes.parse("plain.") }).equal({ "note", "plain." })
    expect({ notes.parse("? at the start") }).equal({ "note", "? at the start" }, "only the end counts")
    fx.cursor_on("const a = 1")
    notes.edit_here()
    type_note("why 1?")
    fx.cursor_on("const d = 4")
    notes.edit_here()
    type_note("d is never used!")
    local all = notes.of_file("src/app.ts")
    local kinds = {}
    for _, n in ipairs(all) do kinds[n.text] = n.kind end
    expect(kinds["why 1?"]).equal("question")
    expect(kinds["d is never used!"]).equal("issue")
    notes.quickfix("open")
    expect(#vim.fn.getqflist()).equal(2, "the question and the issue, not the plain note")
    vim.cmd("cclose")
    fx.cursor_on("const d = 4")
    notes.toggle_done_here()
    notes.quickfix("open")
    expect(#vim.fn.getqflist()).equal(1, "the issue is done")
    expect(vim.fn.getqflist()[1].text).contains("[question] why 1?")
    vim.cmd("cclose")
  end)

  it("answers open questions in one call and shows the answer with the comment key", function()
    local notes, claude, render = require("reviewer.notes"), require("reviewer.claude"), require("reviewer.render")
    local real_run, real_select = claude.run, vim.ui.select
    local prompt
    vim.ui.select = function(items, _, cb) cb(items[1]) end
    claude.run = function(p, _, cb)
      prompt = p
      local id
      for _, n in ipairs(notes.of_file("src/app.ts")) do if n.kind == "question" then id = n.id end end
      cb(nil, { answers = { { id = id, answer = "Because the test expects 1." } } })
    end
    notes.answer()
    vim.wait(200, function() return prompt ~= nil end)
    claude.run, vim.ui.select = real_run, real_select
    expect(prompt).contains("why 1?")
    expect(prompt).contains("const a = 1", "the code around the question")
    fx.cursor_on("const a = 1")
    expect(render.hover(vim.api.nvim_get_current_buf())).truthy("float opened")
    local found
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        found = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), " ")
      end
    end
    render.close_hover()
    expect(found).contains("Because the test")
    expect(found).contains("expects 1.")
  end)

  it("shows a note as a sign with markers, and in full with the comment key", function()
    local render, config = require("reviewer.render"), require("reviewer.config")
    local buf = vim.api.nvim_get_current_buf()
    expect(#note_marks() > 0).truthy("inline: notes above their line")
    config.options.comments = "marker"
    render.draw(buf)
    expect(#note_marks()).equal(0, "markers: no note text in the file")
    local signs = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, render.ns, 0, -1, { details = true })) do
      if m[4].sign_text then signs[m[2] + 1] = vim.trim(m[4].sign_text) end
    end
    expect(signs[3]).equal("✎", "a plain note")
    expect(signs[1]).equal("?", "a question")
    fx.cursor_on("const c = 3")
    expect(render.hover(buf)).truthy("float opened for a plain note")
    local text
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), " ")
      end
    end
    expect(text).contains("Your note:** check c")
    render.close_hover()
    config.options.comments = "inline"
    render.draw(buf)
  end)

  it("shows a comment and a note on the same line in one sign", function()
    local render, config, explain = require("reviewer.render"), require("reviewer.config"), require("reviewer.explain")
    local buf = vim.api.nvim_get_current_buf()
    local ctx = require("reviewer.core").buffers[buf]
    local function block_with(line)
      for _, h in ipairs(ctx.hunks) do
        if h.new_count > 0 and line >= h.new_start and line < h.new_start + h.new_count then return h.id end
      end
    end
    local get = explain.get
    explain.get = function()
      return { comments = {
        { block = block_with(2), line = 2, text = "b changed." },
        { block = block_with(4), line = 4, text = "d is new." },
      } }
    end
    config.options.comments = "marker"
    render.draw(buf)
    local signs = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, render.ns, 0, -1, { details = true })) do
      if m[4].sign_text then
        local l = m[2] + 1
        signs[l] = signs[l] or {}
        table.insert(signs[l], vim.trim(m[4].sign_text))
      end
    end
    expect(vim.tbl_contains(signs[2], "✦")).truthy("a comment alone keeps its sign")
    expect(vim.tbl_contains(signs[4], "✦✓")).truthy("the comment and the done issue in one sign")
    expect(vim.tbl_contains(signs[4], "✦")).falsy("no second comment sign")
    expect(vim.tbl_contains(signs[3], "✎")).truthy("a note alone keeps its sign")
    explain.get = get
    config.options.comments = "inline"
    render.draw(buf)
  end)

  it("keeps the kind of a note written with the old ? prefix", function()
    local notes, core = require("reviewer.notes"), require("reviewer.core")
    local st = require("reviewer.state").get(core.project)
    local found = { id = "old1", path = "src/app.ts", line = 2, end_line = 2, code = "const b = 20", text = "is b used", kind = "question", at = "x" }
    table.insert(st.notes[core.step.id], found)
    require("reviewer.render").draw(vim.api.nvim_get_current_buf())
    fx.cursor_on("const b = 20")
    notes.edit_here()
    expect(vim.api.nvim_get_current_line()).equal("is b used?", "the mark is put back at the end")
    type_note(vim.api.nvim_get_current_line())
    expect(found.kind).equal("question")
    expect(found.text).equal("is b used?")
    for i, n in ipairs(st.notes[core.step.id]) do if n.id == "old1" then table.remove(st.notes[core.step.id], i) break end end
    require("reviewer.render").draw(vim.api.nvim_get_current_buf())
  end)

  it("exports issues and open questions as Markdown", function()
    local text = require("reviewer.notes").export()
    vim.cmd("tabclose")
    expect(text).contains("## Issues")
    expect(text).contains("- [x] `src/app.ts:4`: d is never used!")
    expect(text).contains("## Questions")
    expect(text).contains("`src/app.ts:1`: why 1?")
    expect(text:find("check c", 1, true) == nil).truthy("plain notes are left out")
  end)
end)
