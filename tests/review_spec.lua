local fx = require("tests.fixture")

describe("review", function()
  it("has one command, with subcommands and branch names to complete", function()
    fx.review()
    expect(vim.fn.exists(":Review")).equal(2)
    expect(vim.fn.exists(":ReviewQuiz")).equal(0, "no other command")
    local r = require("reviewer")
    local first = r.complete("", "Review ")
    expect(vim.tbl_contains(first, "quiz")).truthy("subcommand")
    expect(vim.tbl_contains(first, "feature")).truthy("branch")
    expect(r.complete("q", "Review q")).equal({ "quiz" })
    expect(r.complete("", "Review quiz ")).equal({ "list", "mistakes" })
    expect(vim.tbl_contains(r.complete("", "Review main "), "feature")).truthy("second branch")
    -- a subcommand runs; anything else is read as branches
    local called
    local orig = r.commands.split
    r.commands.split = function() called = true end
    vim.cmd("Review split")
    r.commands.split = orig
    expect(called).truthy("subcommand run")
  end)

  it("reads branch names on the remote", function()
    local step = fx.review()
    expect(step.id).equal("main..feature")
    expect(step.base_ref).equal("origin/main")
    expect(step.head_ref).equal("origin/feature")
  end)

  it("lists the changed files with their status", function()
    local by = {}
    for _, f in ipairs(require("reviewer.core").files()) do by[f.path] = f end
    expect(by["src/app.ts"].status).equal("M")
    expect({ by["src/app.ts"].add, by["src/app.ts"].del }).equal({ 3, 2 }, "app.ts +/-")
    expect(by["src/new.ts"].status).equal("A")
    expect(by["src/old.ts"].status).equal("D")
    expect(by["src/renamed.ts"].status).equal("R")
    expect(by["src/renamed.ts"].old).equal("src/name.ts")
    expect(by["package-lock.json"].generated).truthy("lockfile is generated")
  end)

  it("uses a hidden checkout when the branch is not checked out", function()
    local core, git = require("reviewer.core"), require("reviewer.git")
    local dir = git.step_dir(core.project, core.step, true)
    expect(dir).equal(core.project.worktree)
    expect(vim.uv.fs_stat(dir .. "/src/new.ts") ~= nil).truthy("file of the branch on disk")
  end)

  it("uses your own checkout when it is on the branch", function()
    fx.git({ "checkout", "-q", "--detach", "origin/feature" }, fx.root)
    local ok, err = pcall(function()
      require("reviewer.core").step = nil
      fx.review()
      local core, git = require("reviewer.core"), require("reviewer.git")
      expect(git.step_dir(core.project, core.step, true)).equal(core.project.root)
    end)
    fx.git({ "checkout", "-q", "main" }, fx.root)
    require("reviewer.core").step = nil
    fx.review()
    assert(ok, err)
  end)

  it("accepts an id instead of two names", function()
    local core = require("reviewer.core")
    expect(core.review(core.project, "main..feature").head_ref).equal("origin/feature")
  end)

  describe("base commit", function()
    local core, git = require("reviewer.core"), require("reviewer.git")
    local function paths()
      local t = {}
      for _, f in ipairs(core.files()) do t[#t + 1] = f.path end
      table.sort(t)
      return t
    end
    local function reopen(base, head)
      git.clear_cache()
      core.step = nil
      return require("reviewer").start_review(base or "main", head or "feature")
    end
    -- run fn with main moved, then put main back as it was
    local function with_main(fn)
      local old = vim.trim(fx.git({ "rev-parse", "origin/main" }, fx.root))
      local ok, err = pcall(fn, old)
      fx.git({ "checkout", "-q", "main" }, fx.root)
      fx.git({ "reset", "-q", "--hard", old }, fx.root)
      fx.git({ "push", "-q", "-f", "origin", "main" }, fx.root)
      reopen()
      assert(ok, err)
    end
    local function commit_on_main()
      vim.fn.writefile({ "# demo", "more" }, fx.root .. "/README.md")
      fx.git({ "commit", "-q", "-am", "Changed the readme" }, fx.root)
    end

    it("compares with the point where the branch left its base", function()
      local before = paths()
      with_main(function(old)
        commit_on_main()
        fx.git({ "push", "-q", "origin", "main" }, fx.root)
        local step = reopen()
        expect(step.base_commit).equal(old)
        expect(paths()).equal(before, "a later commit on main is not shown")
      end)
    end)

    it("keeps the base once the branch is merged with a merge commit", function()
      local before = paths()
      with_main(function(old)
        commit_on_main()
        fx.git({ "merge", "-q", "--no-ff", "-m", "Merged feature", "origin/feature" }, fx.root)
        fx.git({ "push", "-q", "origin", "main" }, fx.root)
        core.step = nil
        require("reviewer.state").get(core.project).reviews["main..feature"] = nil
        local step = reopen()
        expect(step.merged).truthy("merged")
        expect(step.base_commit).equal(old)
        expect(paths()).equal(before)
      end)
    end)

    it("keeps the saved base once the branch is merged by fast-forward", function()
      local before = paths()
      with_main(function(old)
        reopen()
        expect(require("reviewer.state").get(core.project).reviews["main..feature"].base_commit).equal(old, "saved")
        fx.git({ "merge", "-q", "--ff-only", "origin/feature" }, fx.root)
        fx.git({ "push", "-q", "origin", "main" }, fx.root)
        local step = reopen()
        expect(step.base_commit).equal(old)
        expect(paths()).equal(before)
      end)
    end)

    it("keeps working once the branch is deleted", function()
      local before = paths()
      local feature = vim.trim(fx.git({ "rev-parse", "origin/feature" }, fx.root))
      with_main(function()
        reopen()
        fx.git({ "merge", "-q", "--ff-only", "origin/feature" }, fx.root)
        fx.git({ "push", "-q", "origin", "main" }, fx.root)
        fx.git({ "push", "-q", "origin", "--delete", "feature" }, fx.root)
        fx.git({ "branch", "-q", "-D", "feature" }, fx.root)
        fx.git({ "fetch", "-q", "--prune", "origin" }, fx.root)
        local ok, err = pcall(function()
          local step = reopen()
          expect(step and step.head_ref).equal(feature)
          expect(paths()).equal(before)
        end)
        fx.git({ "branch", "-q", "feature", feature }, fx.root)
        fx.git({ "push", "-q", "origin", "feature" }, fx.root)
        assert(ok, err)
      end)
    end)

    it("warns when a merged branch has no known base", function()
      with_main(function()
        fx.git({ "merge", "-q", "--ff-only", "origin/feature" }, fx.root)
        fx.git({ "push", "-q", "origin", "main" }, fx.root)
        local messages, notify = {}, vim.notify
        vim.notify = function(m) messages[#messages + 1] = m end
        local ok, err = pcall(reopen, "main", "origin/feature")
        vim.notify = notify
        assert(ok, err)
        expect(paths()).equal({})
        expect(table.concat(messages, "\n")).contains("already in main")
      end)
    end)
  end)

  it("reports an unknown branch", function()
    local core = require("reviewer.core")
    local r, err = core.review(core.project, "main", "nope")
    expect(r).equal(nil)
    expect(err).contains("unknown branch")
  end)
end)
