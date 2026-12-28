-- `make large LARGE_REPO=<a full checkout of git.git>`: the scenario of
-- tests/large/scenario.lua on a repository of 4,600 files and 77,000 commits.
-- The steps build on each other, so they run in order on one clone.
local H = require("helpers")
local scenario = require("large.scenario")

describe("in a large repository", function()
  local source = assert(vim.env.LARGE_REPO, "LARGE_REPO is not set")
  H.reset_ui()
  local repo = scenario.prepare(source)

  for _, step in ipairs(scenario.steps) do
    it(step.name, function()
      step.run(repo)
      step.check(repo)
    end)
  end
end)
