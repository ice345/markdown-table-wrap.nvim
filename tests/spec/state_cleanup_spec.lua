local h = require("tests.helpers")

-- Every other table in plugin.state is treated as keyed by Source buffer. Add
-- a name here only when the new table is keyed by window.
local window_keyed = { diff_seen = true, window_suspend = true }

local function new_source()
  local source = vim.api.nvim_create_buf(true, false)
  vim.bo[source].swapfile = false
  vim.api.nvim_buf_set_name(source, vim.fn.tempname() .. ".md")
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {
    "| A | B |",
    "| --- | --- |",
    "| one | [two](https://example.com) |",
  })
  vim.bo[source].filetype = "markdown"
  vim.bo[source].modified = false
  vim.api.nvim_set_current_buf(source)
  vim.api.nvim_win_set_cursor(0, { 3, 2 })
  return source
end

local function force_delete(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end
end

-- Module-private tables, found through the upvalues of the plugin's functions
-- so that a new table is covered without being registered here.
local function private_tables()
  local seen, found = {}, {}
  local function visit(module, fn)
    if seen[fn] then
      return
    end
    seen[fn] = true
    if not debug.getinfo(fn, "S").source:find("markdown%-table%-wrap") then
      return
    end
    local index = 1
    while true do
      local name, value = debug.getupvalue(fn, index)
      if not name then
        return
      end
      if type(value) == "function" then
        visit(module, value)
      elseif type(value) == "table" and not seen[value] then
        seen[value] = true
        found[module .. ":" .. name] = value
      end
      index = index + 1
    end
  end
  for name, module in pairs(package.loaded) do
    if name:find("^markdown%-table%-wrap") and type(module) == "table" then
      for _, fn in pairs(module) do
        if type(fn) == "function" then
          visit(name:gsub("^markdown%-table%-wrap%.?", ""), fn)
        end
      end
    end
  end
  return found
end

local function private_owners(bufnr)
  local owners = {}
  for name, value in pairs(private_tables()) do
    -- A list index can equal a buffer number without referring to a buffer.
    if rawget(value, bufnr) ~= nil and not vim.islist(value) then
      owners[#owners + 1] = name
    end
  end
  table.sort(owners)
  return owners
end

for _, command in ipairs({ "bwipeout", "bdelete" }) do
  h.test(command .. " releases every Source-keyed table in plugin.state", function()
    local plugin = require("markdown-table-wrap")
    plugin.setup({ auto_preview = false, debounce_ms = 0 })
    local source = new_source()

    -- Leave Source first: the seeds are placeholders that BufLeave must not read.
    local other = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(other)

    -- Seed all tables, including ones added later that no workflow here uses.
    local seeded = {}
    for name, value in pairs(plugin.state) do
      if type(value) == "table" and not window_keyed[name] then
        value[source] = value[source] or true
        seeded[#seeded + 1] = name
      end
    end
    h.assert_true("Source-keyed tables were seeded", #seeded > 0)

    vim.cmd(command .. "! " .. source)
    vim.wait(50)
    local retained = {}
    for _, name in ipairs(seeded) do
      if plugin.state[name][source] ~= nil then
        retained[#retained + 1] = name
      end
    end
    table.sort(retained)
    h.assert_deep_eq(command .. " retains no plugin.state entry", retained, {})

    for _, name in ipairs(seeded) do
      plugin.state[name][source] = nil
    end
    force_delete(source)
    force_delete(other)
  end)

  -- Each view is still the one in use when its Source is deleted. `owner` is a
  -- table that must hold an entry first, so a broken discovery cannot pass.
  local views = {
    Inline = {
      owner = "inline:active_buffers",
      open = function(plugin, source)
        plugin.inline_preview()
        return source, source
      end,
    },
    Float = {
      owner = "render:float_states",
      open = function(plugin)
        local float = plugin.float_preview()
        return float, float
      end,
      leave = function(plugin)
        plugin.close_preview({ restore_origin = false })
      end,
    },
    Reader = {
      owner = "reader:states",
      open = function(plugin)
        local view = plugin.reader_preview()
        return view, view
      end,
    },
    ["Reader cell edit"] = {
      owner = "cell_ops:last_changes",
      open = function(plugin, source)
        local view = plugin.reader_preview()
        require("markdown-table-wrap.reader").focus_source_cell(view, 3, 1)
        require("markdown-table-wrap.cell_ops").delete(view, { register = "_" })
        return source, view
      end,
    },
  }
  for label, case in pairs(views) do
    h.test(("%s releases module-private state of %s"):format(command, label), function()
      local plugin = require("markdown-table-wrap")
      plugin.setup({ auto_preview = false, debounce_ms = 0 })
      local source = new_source()
      local owned_by, view = case.open(plugin, source)
      h.assert_true(label .. " ownership is visible", vim.tbl_contains(private_owners(owned_by), case.owner))

      if case.leave then
        case.leave(plugin)
      end
      vim.cmd(command .. "! " .. source)
      vim.wait(50)
      h.assert_deep_eq(("%s retains no Source entry after %s"):format(command, label), private_owners(source), {})
      h.assert_deep_eq(("%s retains no view entry after %s"):format(command, label), private_owners(view), {})
      force_delete(source)
    end)
  end
end
