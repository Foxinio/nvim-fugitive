-- :Telescope fugitive {log,refs,stash}

local function picker(name)
  return function(opts)
    return require("nvim-fugitive.integrations.telescope.pickers")[name](opts)
  end
end

local extension = {
  exports = {
    log = picker("log"),
    refs = picker("refs"),
    stash = picker("stash"),
    file_history = picker("file_history"),
    line_history = picker("line_history"),
    blame_line = picker("blame_line"),
    fugitive = picker("log"),
  },
}

return require("telescope").register_extension(extension)
