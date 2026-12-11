local animation = require("nvim-fugitive.animation")

-- Only index.lock holds the animation: update() polls until it goes. Driven
-- by hand here so every branch runs whatever the timing (the other integration
-- tests reach these lines only when a lock outlives a refresh).
describe("animation held by index.lock", function()
  local git_dir
  before_each(function()
    animation.reset()
    git_dir = vim.fn.tempname()
    vim.fn.mkdir(git_dir, "p")
  end)
  after_each(function()
    animation.reset()
    vim.fn.delete(git_dir, "rf")
  end)

  it("starts, keeps one poll running while the lock stays, and ends", function()
    local events = {}
    local id = vim.api.nvim_create_autocmd("User", {
      pattern = { "FugitiveAnimationStart", "FugitiveAnimationEnd" },
      callback = function(ev)
        table.insert(events, ev.match)
      end,
    })
    vim.fn.writefile({}, git_dir .. "/index.lock")
    animation.update(git_dir)
    assert.same({ "FugitiveAnimationStart" }, events)
    local timer = animation._repos[git_dir].lock_check
    assert.is_true(timer:is_active())
    -- same state again: polls, but the running check is reused
    animation.update(git_dir)
    assert.equals(timer, animation._repos[git_dir].lock_check)
    assert.same({ "FugitiveAnimationStart" }, events)
    vim.fn.delete(git_dir .. "/index.lock")
    assert.is_true(vim.wait(5000, function()
      return #events == 2
    end, 10))
    assert.same({ "FugitiveAnimationStart", "FugitiveAnimationEnd" }, events)
    assert.is_false(animation.active(git_dir))
    vim.api.nvim_del_autocmd(id)
  end)
end)
