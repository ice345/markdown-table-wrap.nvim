local h = require("tests.helpers")

local table_lines = {
  "| A | B |",
  "| --- | --- |",
  "| one | two |",
}

local function new_markdown_buffer(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "markdown"
  return buf
end

local function delete_buffer(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

h.test("unsupported and auxiliary buffers never acquire per-Source configuration or timers", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = true })
  for _, auxiliary in ipairs({ false, true }) do
    h.with_buffer(table_lines, function(buf)
      vim.bo[buf].filetype = auxiliary and "markdown" or "lua"
      vim.b[buf].markdown_table_wrap_auxiliary = auxiliary
      plugin.get_buffer_config(buf)
      plugin.refresh_auto({ bufnr = buf, force = true })
      plugin.schedule_refresh({ bufnr = buf, force = true })
      vim.api.nvim_exec_autocmds("InsertEnter", { buffer = buf })
      vim.api.nvim_exec_autocmds("BufLeave", { buffer = buf })
      h.assert_eq("no auxiliary configuration", plugin.state.buffer_configs[buf], nil)
      h.assert_eq("no auxiliary timer", plugin.state.refresh_tokens[buf], nil)
      h.assert_eq("no auxiliary pause", plugin.state.paused_buffers[buf], nil)
    end)
  end
end)

h.test("public configuration queries from Reader and Float use Source overrides", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "reader" })
  h.with_buffer(table_lines, function(source)
    vim.bo[source].filetype = "markdown"
    plugin.state.buffer_modes[source] = "inline"
    plugin.state.auto_buffers[source] = true
    local view = plugin.reader_preview({ auto = true })
    h.assert_eq("Reader queries Source mode", plugin.get_preview_mode(view), "inline")
    h.assert_true("Reader queries Source auto policy", plugin.get_buffer_config(view).auto_preview)
    h.assert_eq("Reader not memoized separately", plugin.state.buffer_configs[view], nil)
    plugin.float_preview()
    h.assert_eq("Float queries Source mode", plugin.get_preview_mode(plugin.state.buf), "inline")
    h.assert_true("Float queries Source auto policy", plugin.get_buffer_config(plugin.state.buf).auto_preview)
    h.assert_eq("Float not memoized separately", plugin.state.buffer_configs[plugin.state.buf], nil)
    plugin.close_preview({ restore_origin = false })
  end)
end)

h.test("closing an inactive Source preview preserves its automatic reopen policy", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = true })
  h.with_buffer(table_lines, function(buf)
    vim.bo[buf].filetype = "markdown"
    h.assert_false("no preview to close", plugin.close_preview())
    h.assert_eq("Source remains unpaused", plugin.state.paused_buffers[buf], nil)
  end)
end)

h.test("unrelated automatic refresh cannot replace an explicit Float", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "inline" })
  local win = vim.api.nvim_get_current_win()
  h.with_buffer(table_lines, function(source)
    vim.bo[source].filetype = "markdown"
    plugin.float_preview()
    local float = plugin.state.win
    local other = new_markdown_buffer(table_lines)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_buf(win, other)
    plugin.refresh_auto({ force = true })
    h.assert_eq("Float ownership unchanged", plugin.state.float_source_bufnr, source)
    h.assert_true("explicit Float survives", vim.api.nvim_win_is_valid(float))
    plugin.close_preview({ restore_origin = false })
    delete_buffer(other)
  end)
end)

h.test("Inline skip signatures include gutters and reference definitions outside a table", function()
  local plugin = require("markdown-table-wrap")
  local render = require("markdown-table-wrap.render")
  plugin.setup({ auto_preview = true, preview_mode = "inline", render_all = false })
  h.with_buffer({ "| A | B |", "| - | - |", "| [label][ref] | two |", "", "[ref]: https://one.example" }, function(buf)
    vim.bo[buf].filetype = "markdown"
    vim.api.nvim_win_set_cursor(0, { 3, 2 })
    plugin.refresh_auto()
    local first = plugin.state.last_signature[buf]
    local original_width = render.text_area_width
    render.text_area_width = function()
      return 25
    end
    local ok, err = pcall(plugin.refresh_auto)
    render.text_area_width = original_width
    if not ok then
      error(err)
    end
    local narrow = plugin.state.last_signature[buf]
    h.assert_true("gutter width changes skip signature", first ~= narrow)
    vim.api.nvim_buf_set_lines(buf, 4, 5, false, { "[ref]: https://two.example" })
    plugin.refresh_auto()
    h.assert_true("outside definition invalidates projection", narrow ~= plugin.state.last_signature[buf])
    local schedules = 0
    local original_schedule = plugin.schedule_refresh
    plugin.schedule_refresh = function()
      schedules = schedules + 1
    end
    vim.api.nvim_exec_autocmds("OptionSet", { pattern = "signcolumn" })
    plugin.schedule_refresh = original_schedule
    h.assert_eq("gutter changes schedule refresh", schedules, 1)
  end)
end)

h.test("window scrolling does not schedule a table rebuild", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "inline" })

  h.with_buffer(table_lines, function(buf)
    vim.bo[buf].filetype = "markdown"
    local original_schedule = plugin.schedule_refresh
    local schedules = 0
    plugin.schedule_refresh = function()
      schedules = schedules + 1
    end
    local ok, err = pcall(function()
      vim.api.nvim_exec_autocmds("WinScrolled", { modeline = false })
      h.assert_eq("WinScrolled schedules no refresh", schedules, 0)
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf, modeline = false })
      h.assert_eq("text changes still schedule refresh", schedules, 1)
    end)
    plugin.schedule_refresh = original_schedule
    if not ok then
      error(err, 0)
    end
  end)
end)

h.test("immediate Source reopen cannot inherit Readers from a completed deletion", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false })
  local path = vim.fn.tempname() .. ".md"
  vim.fn.writefile(table_lines, path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local source = vim.api.nvim_get_current_buf()
  vim.bo[source].filetype = "markdown"
  local view = plugin.reader_preview()
  vim.cmd("bdelete " .. source)
  vim.fn.bufload(source)
  vim.wait(50)
  h.assert_false("old Reader no longer owns reopened Source", reader.is_reader(view))
  h.assert_false("old projection is disposed", vim.api.nvim_buf_is_valid(view))
  delete_buffer(source)
  vim.fn.delete(path)
end)

h.test("debounced refreshes are isolated by buffer and keep their scheduled target", function()
  local plugin = require("markdown-table-wrap")
  local inline = require("markdown-table-wrap.inline")

  plugin.setup({
    auto_preview = false,
    preview_mode = "inline",
    render_all = true,
    debounce_ms = 20,
  })

  local win_a = vim.api.nvim_get_current_win()
  local buf_a = new_markdown_buffer(table_lines)
  vim.api.nvim_win_set_buf(win_a, buf_a)
  vim.cmd("vsplit")
  local win_b = vim.api.nvim_get_current_win()
  local buf_b = new_markdown_buffer({
    "| C | D |",
    "| --- | --- |",
    "| three | four |",
  })
  vim.api.nvim_win_set_buf(win_b, buf_b)

  inline.clear(buf_a)
  inline.clear(buf_b)
  vim.api.nvim_set_current_win(win_a)
  plugin.schedule_refresh({ bufnr = buf_a, winid = win_a, force = true })
  vim.api.nvim_set_current_win(win_b)
  plugin.schedule_refresh({ bufnr = buf_b, winid = win_b, force = true })

  local refreshed = vim.wait(500, function()
    return inline.is_active(buf_a) and inline.is_active(buf_b)
  end, 10)

  h.assert_true("both buffer refreshes run", refreshed)
  h.assert_true("first buffer receives its own render", inline.is_active(buf_a))
  h.assert_true("second buffer receives its own render", inline.is_active(buf_b))
  h.assert_eq("deferred callbacks preserve the current window", vim.api.nvim_get_current_win(), win_b)
  h.assert_eq("deferred callbacks preserve the current buffer", vim.api.nvim_get_current_buf(), buf_b)

  inline.dispose(buf_a)
  inline.dispose(buf_b)
  if vim.api.nvim_win_is_valid(win_b) then
    vim.api.nvim_win_close(win_b, true)
  end
  delete_buffer(buf_a)
  delete_buffer(buf_b)
end)

h.test("repeated setup invalidates refreshes from the previous setup epoch", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "inline", debounce_ms = 20 })

  h.with_buffer(table_lines, function(buf)
    vim.bo[buf].filetype = "markdown"
    local original_refresh = plugin.refresh_auto
    local refresh_calls = 0
    plugin.refresh_auto = function()
      refresh_calls = refresh_calls + 1
    end

    plugin.schedule_refresh({ bufnr = buf, winid = vim.api.nvim_get_current_win() })
    plugin.setup({ auto_preview = false, preview_mode = "inline", debounce_ms = 20 })
    plugin.schedule_refresh({ bufnr = buf, winid = vim.api.nvim_get_current_win() })
    vim.wait(200, function()
      return refresh_calls >= 1
    end, 10)
    vim.wait(40)

    plugin.refresh_auto = original_refresh
    h.assert_eq("only the current setup epoch refreshes", refresh_calls, 1)
  end)
end)

h.test("scheduled refresh failures are contained and do not block later work", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "inline", debounce_ms = 0 })

  h.with_buffer(table_lines, function(buf)
    vim.bo[buf].filetype = "markdown"
    local original_refresh = plugin.refresh_auto
    local original_notify = vim.notify
    local failure_reported = false
    vim.notify = function(message)
      if tostring(message):find("scheduled refresh failed", 1, true) then
        failure_reported = true
      end
    end
    plugin.refresh_auto = function()
      error("forced scheduled refresh failure")
    end

    plugin.schedule_refresh({ bufnr = buf, winid = vim.api.nvim_get_current_win(), immediate = true })
    h.assert_true(
      "scheduled refresh error is reported",
      vim.wait(200, function()
        return failure_reported
      end, 5)
    )

    local later_calls = 0
    plugin.refresh_auto = function()
      later_calls = later_calls + 1
    end
    plugin.schedule_refresh({ bufnr = buf, winid = vim.api.nvim_get_current_win(), immediate = true })
    h.assert_true(
      "a later scheduled refresh still runs",
      vim.wait(200, function()
        return later_calls == 1
      end, 5)
    )

    plugin.refresh_auto = original_refresh
    vim.notify = original_notify
  end)
end)

h.test("interactive mode auto and viewport choices stay buffer local", function()
  local plugin = require("markdown-table-wrap")
  local inline = require("markdown-table-wrap.inline")

  plugin.setup({
    auto_preview = false,
    preview_mode = "reader",
    inline_viewport_scrolling = false,
    render_all = true,
    debounce_ms = 0,
  })

  local buf_a = new_markdown_buffer(table_lines)
  local buf_b = new_markdown_buffer(table_lines)
  vim.api.nvim_set_current_buf(buf_a)

  h.assert_true("inline can be enabled in first buffer", plugin.toggle_inline())
  h.assert_eq("first buffer switches to inline", plugin.get_preview_mode(buf_a), "inline")
  h.assert_eq("second buffer keeps reader default", plugin.get_preview_mode(buf_b), "reader")
  h.assert_eq("global preview mode stays immutable", plugin.config.preview_mode, "reader")
  h.assert_false("global auto default stays immutable", plugin.config.auto_preview)

  plugin.toggle_inline_viewport_scrolling()
  h.assert_true("first buffer enables viewport", plugin.get_buffer_config(buf_a).inline_viewport_scrolling)
  h.assert_false("second buffer keeps viewport default", plugin.get_buffer_config(buf_b).inline_viewport_scrolling)
  h.assert_false("global viewport default stays immutable", plugin.config.inline_viewport_scrolling)

  plugin.disable_auto_preview()
  vim.api.nvim_set_current_buf(buf_b)
  h.assert_true("inline can be enabled independently in second buffer", plugin.toggle_inline())
  plugin.disable_auto_preview()
  plugin.enable_auto_preview()

  h.assert_true("second buffer auto preview is enabled", plugin.get_buffer_config(buf_b).auto_preview)
  h.assert_false("first buffer auto preview remains disabled", plugin.get_buffer_config(buf_a).auto_preview)
  h.assert_eq("first buffer keeps its inline mode", plugin.get_preview_mode(buf_a), "inline")
  h.assert_true("first buffer keeps its viewport override", plugin.get_buffer_config(buf_a).inline_viewport_scrolling)
  h.assert_false("global auto default is still immutable", plugin.config.auto_preview)

  inline.dispose(buf_a)
  inline.dispose(buf_b)
  delete_buffer(buf_a)
  delete_buffer(buf_b)
end)

h.test("leaving an inline window or buffer restores its local options", function()
  local plugin = require("markdown-table-wrap")
  local inline = require("markdown-table-wrap.inline")

  plugin.setup({
    auto_preview = false,
    preview_mode = "inline",
    render_all = true,
    inline_wrap_scope = "always",
    debounce_ms = 0,
  })

  local win_a = vim.api.nvim_get_current_win()
  local buf_a = new_markdown_buffer(table_lines)
  vim.api.nvim_win_set_buf(win_a, buf_a)
  vim.cmd("vsplit")
  local win_b = vim.api.nvim_get_current_win()
  local buf_b = new_markdown_buffer({ "plain text" })
  vim.api.nvim_win_set_buf(win_b, buf_b)

  vim.wo[win_a].wrap = true
  vim.wo[win_a].conceallevel = 0
  vim.wo[win_a].concealcursor = ""
  vim.api.nvim_set_current_win(win_a)
  plugin.refresh_auto({ bufnr = buf_a, winid = win_a, force = true })

  h.assert_false("inline disables wrap", vim.wo[win_a].wrap)
  h.assert_eq("inline raises conceallevel", vim.wo[win_a].conceallevel, 2)
  h.assert_eq("inline sets concealcursor", vim.wo[win_a].concealcursor, "nvc")

  vim.api.nvim_set_current_win(win_b)
  h.assert_true("WinLeave restores wrap", vim.wo[win_a].wrap)
  h.assert_eq("WinLeave restores conceallevel", vim.wo[win_a].conceallevel, 0)
  h.assert_eq("WinLeave restores concealcursor", vim.wo[win_a].concealcursor, "")

  vim.api.nvim_set_current_win(win_a)
  h.assert_false("WinEnter reapplies inline wrap", vim.wo[win_a].wrap)
  vim.api.nvim_win_set_buf(win_a, buf_b)
  h.assert_true("BufLeave restores wrap", vim.wo[win_a].wrap)
  h.assert_eq("BufLeave restores conceallevel", vim.wo[win_a].conceallevel, 0)
  h.assert_eq("BufLeave restores concealcursor", vim.wo[win_a].concealcursor, "")

  inline.dispose(buf_a)
  if vim.api.nvim_win_is_valid(win_b) then
    vim.api.nvim_win_close(win_b, true)
  end
  delete_buffer(buf_a)
  delete_buffer(buf_b)
end)

h.test("BufWipeout disposes all per-buffer runtime state", function()
  local plugin = require("markdown-table-wrap")

  plugin.setup({
    auto_preview = false,
    preview_mode = "reader",
    render_all = true,
    debounce_ms = 30,
  })

  local buf = new_markdown_buffer(table_lines)
  vim.api.nvim_set_current_buf(buf)
  plugin.toggle_inline()
  plugin.toggle_inline_viewport_scrolling()
  plugin.pause_buffer(buf)
  plugin.schedule_refresh({ bufnr = buf, winid = vim.api.nvim_get_current_win(), force = true })
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.wait(80)

  for _, field in ipairs({
    "auto_buffers",
    "buffer_modes",
    "inline_viewports",
    "refresh_tokens",
    "paused_buffers",
    "last_signature",
    "visual_buffers",
    "gx_fallbacks",
    "gx_installed",
    "gx_callbacks",
  }) do
    h.assert_eq(field .. " is cleared for wiped buffer", (plugin.state[field] or {})[buf], nil)
  end
  h.assert_true("wiped buffer is invalid", not vim.api.nvim_buf_is_valid(buf))
  h.assert_true("wiped buffer is no longer the active inline buffer", plugin.state.inline_buf ~= buf)
end)

h.test("repeated setup resets inline viewport offsets", function()
  local plugin = require("markdown-table-wrap")
  local inline = require("markdown-table-wrap.inline")
  local opts = {
    auto_preview = false,
    preview_mode = "inline",
    render_all = true,
    inline_viewport_scrolling = true,
    min_col_width = 4,
    max_col_width = 6,
  }

  local function first_overlay(buf)
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, inline.namespace(), 0, -1, { details = true })) do
      local chunks = (mark[4] or {}).virt_text
      if mark[2] == 0 and chunks then
        local text_parts = {}
        for _, chunk in ipairs(chunks) do
          table.insert(text_parts, chunk[1])
        end
        return table.concat(text_parts)
      end
    end
    return nil
  end

  plugin.setup(opts)
  h.with_buffer({
    "| a header that wraps | B |",
    "| --- | --- |",
    "| a body value that wraps | other |",
  }, function(buf)
    vim.bo[buf].filetype = "markdown"
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    plugin.refresh_auto({ force = true })
    local initial = first_overlay(buf)

    h.assert_true("long table viewport can scroll", inline.scroll(buf, 1))
    local scrolled = first_overlay(buf)
    h.assert_true("viewport moves away from its initial row", scrolled ~= initial)

    plugin.setup(opts)
    plugin.refresh_auto({ force = true })
    h.assert_eq("setup starts viewport at the top again", first_overlay(buf), initial)
    inline.dispose(buf)
  end)
end)

h.test("repeated setup preserves per-buffer intent unless reset_state is explicit", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "reader" })

  h.with_buffer(table_lines, function(buf)
    vim.bo[buf].filetype = "markdown"
    plugin.state.paused_buffers[buf] = true
    plugin.state.auto_buffers[buf] = false
    plugin.state.buffer_modes[buf] = "inline"
    plugin.state.inline_viewports[buf] = true
    plugin.state.wide_viewports[buf] = { start_column = 3 }

    plugin.setup({ auto_preview = false, preview_mode = "reader" })
    h.assert_true("setup preserves an explicit pause", plugin.state.paused_buffers[buf])
    h.assert_false("setup preserves an auto-preview override", plugin.state.auto_buffers[buf])
    h.assert_eq("setup preserves the selected view mode", plugin.state.buffer_modes[buf], "inline")
    h.assert_true("setup preserves the inline viewport policy", plugin.state.inline_viewports[buf])
    h.assert_eq("setup preserves the wide viewport", plugin.state.wide_viewports[buf].start_column, 3)

    plugin.setup({ auto_preview = false, preview_mode = "reader", reset_state = true })
    for _, field in ipairs({
      "paused_buffers",
      "auto_buffers",
      "buffer_modes",
      "inline_viewports",
      "wide_viewports",
    }) do
      h.assert_eq("reset_state clears " .. field, plugin.state[field][buf], nil)
    end
  end)
end)

h.test("reader auto-open requires a table but explicit Reader still opens", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")

  plugin.setup({ debounce_ms = 0 })

  h.with_buffer({ "# Notes", "", "No table in this document." }, function(source_buf)
    vim.bo[source_buf].filetype = "markdown"
    plugin.state.paused_buffers[source_buf] = nil

    h.assert_eq("reader defaults to table-only auto-open", plugin.config.reader.auto_open, "has_table")
    plugin.refresh_auto()
    h.assert_eq("automatic refresh keeps no-table source visible", vim.api.nvim_get_current_buf(), source_buf)
    h.assert_false("automatic refresh does not create Reader", reader.is_reader(0))

    vim.cmd("MarkdownTableReader")
    local reader_buf = vim.api.nvim_get_current_buf()
    h.assert_true("explicit Reader command opens no-table document", reader.is_reader(reader_buf))
    plugin.close_reader()
    plugin.state.paused_buffers[source_buf] = nil

    plugin.setup({ debounce_ms = 0, reader = { auto_open = "always" } })
    plugin.refresh_auto()
    h.assert_true("always policy preserves automatic no-table Reader", reader.is_reader(0))
    plugin.disable_auto_preview()
    h.assert_eq("disabling from Reader returns to source", vim.api.nvim_get_current_buf(), source_buf)
    h.assert_false("disabling from Reader updates source auto state", plugin.get_buffer_config(source_buf).auto_preview)
  end)
end)

h.test("repeated setup reconfigures an open Reader", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false, reader = { wrap = true } })

  h.with_buffer(table_lines, function(source_buf)
    vim.bo[source_buf].filetype = "markdown"
    local reader_buf = plugin.reader_preview()
    h.assert_true("Reader opens before reconfiguration", reader.is_reader(reader_buf))
    h.assert_true("Reader starts with wrap enabled", vim.wo.wrap)

    plugin.setup({ auto_preview = false, reader = { wrap = false } })
    h.assert_true("Reader stays open across setup", reader.is_reader(0))
    h.assert_false("open Reader receives the new window options", vim.wo.wrap)
    plugin.close_reader()
  end)
end)

h.test("Reader scratch configuration failure cleans the partial buffer", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false, preview_mode = "reader" })

  h.with_buffer(table_lines, function(source_bufnr)
    vim.bo[source_bufnr].filetype = "markdown"
    local original_create_autocmd = vim.api.nvim_create_autocmd
    local original_notify = vim.notify
    vim.api.nvim_create_autocmd = function(event, opts)
      if
        (event == "BufWriteCmd" or (type(event) == "table" and vim.tbl_contains(event, "BufWriteCmd")))
        and opts.buffer
        and vim.b[opts.buffer].markdown_table_wrap_reader == true
      then
        error("forced Reader scratch configuration failure")
      end
      return original_create_autocmd(event, opts)
    end
    vim.notify = function() end

    local called, reader_bufnr = pcall(plugin.reader_preview)

    vim.api.nvim_create_autocmd = original_create_autocmd
    vim.notify = original_notify
    h.assert_true("Reader scratch configuration failure is contained", called)
    h.assert_eq("failed scratch configuration returns nil", reader_bufnr, nil)
    h.assert_eq("failed scratch configuration keeps Source current", vim.api.nvim_get_current_buf(), source_bufnr)
    h.assert_false("failed scratch configuration never acquires Source", reader.has_source_readers(source_bufnr))
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      h.assert_false(
        "failed scratch configuration leaves no partial buffer",
        vim.api.nvim_buf_is_valid(bufnr) and vim.b[bufnr].markdown_table_wrap_source == source_bufnr
      )
    end
  end)
end)

h.test("Reader open failure releases Source ownership and scratch state", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local cell_ops = require("markdown-table-wrap.cell_ops")
  plugin.setup({ auto_preview = false, preview_mode = "reader" })

  h.with_buffer(table_lines, function(source_bufnr)
    vim.bo[source_bufnr].filetype = "markdown"
    local original_bufhidden = vim.bo[source_bufnr].bufhidden
    local original_install = cell_ops.install
    local original_notify = vim.notify
    cell_ops.install = function()
      error("forced Reader mapping failure")
    end
    vim.notify = function() end

    local called, reader_bufnr = pcall(plugin.reader_preview)

    cell_ops.install = original_install
    vim.notify = original_notify
    h.assert_true("Reader open failure is contained", called)
    h.assert_eq("failed Reader open returns nil", reader_bufnr, nil)
    h.assert_eq("failed Reader open keeps Source current", vim.api.nvim_get_current_buf(), source_bufnr)
    h.assert_eq("failed Reader open restores Source bufhidden", vim.bo[source_bufnr].bufhidden, original_bufhidden)
    h.assert_false("failed Reader open releases Source ownership", reader.has_source_readers(source_bufnr))
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      h.assert_false(
        "failed Reader open leaves no dependent scratch buffer",
        vim.api.nvim_buf_is_valid(bufnr) and vim.b[bufnr].markdown_table_wrap_source == source_bufnr
      )
    end
  end)
end)

h.test("Reader finalization failure restores the Source window transaction", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({
    auto_preview = false,
    preview_mode = "reader",
    reader = { wrap = false, conceallevel = 3 },
  })

  h.with_buffer(table_lines, function(source_bufnr)
    vim.bo[source_bufnr].filetype = "markdown"
    local winid = vim.api.nvim_get_current_win()
    vim.wo[winid].wrap = true
    vim.wo[winid].conceallevel = 0
    local original_bufhidden = vim.bo[source_bufnr].bufhidden
    local original_sticky = reader.update_sticky_header
    local original_notify = vim.notify
    reader.update_sticky_header = function()
      error("forced Reader finalization failure")
    end
    vim.notify = function() end

    local called, reader_bufnr = pcall(plugin.reader_preview)

    reader.update_sticky_header = original_sticky
    vim.notify = original_notify
    h.assert_true("Reader finalization failure is contained", called)
    h.assert_eq("failed Reader finalization returns nil", reader_bufnr, nil)
    h.assert_eq("failed Reader finalization restores Source", vim.api.nvim_win_get_buf(winid), source_bufnr)
    h.assert_true("failed Reader finalization restores wrap", vim.wo[winid].wrap)
    h.assert_eq("failed Reader finalization restores conceallevel", vim.wo[winid].conceallevel, 0)
    h.assert_eq("failed Reader finalization restores bufhidden", vim.bo[source_bufnr].bufhidden, original_bufhidden)
    h.assert_false("failed Reader finalization releases ownership", reader.has_source_readers(source_bufnr))
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      h.assert_false(
        "failed Reader finalization deletes its scratch buffer",
        vim.api.nvim_buf_is_valid(bufnr) and vim.b[bufnr].markdown_table_wrap_source == source_bufnr
      )
    end
  end)
end)

h.test("Reader refresh failure rolls back projection text and metadata", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local theme = require("markdown-table-wrap.theme")
  plugin.setup({ auto_preview = false, preview_mode = "reader" })

  h.with_buffer(table_lines, function(source_bufnr)
    vim.bo[source_bufnr].filetype = "markdown"
    local reader_bufnr = plugin.reader_preview()
    local original_lines = vim.api.nvim_buf_get_lines(reader_bufnr, 0, -1, false)
    local original_tick = reader.get_state(reader_bufnr).source_changedtick
    vim.api.nvim_buf_set_lines(source_bufnr, 2, 3, false, { "| updated | changed |" })

    local original_ensure = theme.ensure
    local original_notify = vim.notify
    theme.ensure = function()
      error("forced Reader highlight failure")
    end
    vim.notify = function() end
    local called, refreshed = pcall(reader.refresh, reader_bufnr)
    theme.ensure = original_ensure
    vim.notify = original_notify

    h.assert_true("Reader refresh failure is contained", called)
    h.assert_false("failed Reader refresh reports false", refreshed)
    h.assert_false("failed Reader refresh restores non-modifiable", vim.bo[reader_bufnr].modifiable)
    h.assert_deep_eq(
      "failed Reader refresh restores the previous projection",
      vim.api.nvim_buf_get_lines(reader_bufnr, 0, -1, false),
      original_lines
    )
    h.assert_eq(
      "failed Reader refresh keeps the previous changedtick",
      reader.get_state(reader_bufnr).source_changedtick,
      original_tick
    )
    h.assert_true("Reader refresh recovers after the transient failure", reader.refresh(reader_bufnr))
    h.assert_true(
      "recovered Reader reflects current Source",
      table.concat(vim.api.nvim_buf_get_lines(reader_bufnr, 0, -1, false), "\n"):find("updated", 1, true) ~= nil
    )

    plugin.close_reader()
    plugin.state.paused_buffers[source_bufnr] = nil
  end)
end)

h.test("repeated setup closes an open floating preview", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "float" })

  h.with_buffer(table_lines, function(buf)
    vim.bo[buf].filetype = "markdown"
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    plugin.float_preview()
    local float_win = plugin.state.win
    local float_buf = plugin.state.buf
    h.assert_true("float opens before setup", vim.api.nvim_win_is_valid(float_win))

    plugin.setup({ auto_preview = false, preview_mode = "float" })
    h.assert_true("old float window is closed", not vim.api.nvim_win_is_valid(float_win))
    h.assert_true("old float buffer is deleted", not vim.api.nvim_buf_is_valid(float_buf))
    h.assert_eq("float window state is cleared", plugin.state.win, nil)
    h.assert_eq("float buffer state is cleared", plugin.state.buf, nil)
  end)
end)

h.test("native Reader buffer exits preserve unsaved Source state", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local original_hidden = vim.o.hidden

  plugin.setup({ auto_preview = false, preview_mode = "reader" })
  vim.o.hidden = false

  local function exercise(label, leave)
    local target_bufnr = vim.api.nvim_create_buf(true, false)
    local source_bufnr = vim.api.nvim_create_buf(true, false)
    vim.bo[target_bufnr].swapfile = false
    vim.bo[source_bufnr].swapfile = false
    vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { label .. " target" })
    vim.api.nvim_buf_set_lines(source_bufnr, 0, -1, false, table_lines)
    vim.bo[target_bufnr].modified = false
    vim.bo[source_bufnr].modified = false
    vim.bo[source_bufnr].filetype = "markdown"
    local source_bufhidden = vim.bo[source_bufnr].bufhidden

    vim.api.nvim_set_current_buf(target_bufnr)
    vim.api.nvim_set_current_buf(source_bufnr)
    vim.bo[source_bufnr].modified = true
    local reader_bufnr = plugin.reader_preview()
    h.assert_eq(label .. " Reader stays unlisted", vim.fn.buflisted(reader_bufnr), 0)

    local ok, err = pcall(leave, reader_bufnr)
    h.assert_true(label .. " command succeeds: " .. tostring(err), ok)
    vim.wait(100, function()
      return not vim.api.nvim_buf_is_valid(reader_bufnr)
    end, 5)

    h.assert_false(label .. " clears Reader state", reader.is_reader(reader_bufnr))
    h.assert_true(label .. " deletes disposable Reader", not vim.api.nvim_buf_is_valid(reader_bufnr))
    h.assert_true(label .. " preserves unsaved Source", vim.bo[source_bufnr].modified)
    h.assert_eq(label .. " restores Source bufhidden", vim.bo[source_bufnr].bufhidden, source_bufhidden)

    delete_buffer(source_bufnr)
    delete_buffer(target_bufnr)
  end

  exercise(":bnext", function()
    vim.cmd("bnext")
  end)
  exercise(":bprevious", function()
    vim.cmd("bprevious")
  end)
  exercise("CTRL-^", function()
    local key = vim.api.nvim_replace_termcodes("<C-^>", true, false, true)
    vim.api.nvim_feedkeys(key, "nx", false)
  end)
  exercise("Reader wipe", function(reader_bufnr)
    vim.api.nvim_buf_delete(reader_bufnr, { force = true })
  end)

  vim.o.hidden = original_hidden
end)

h.test("returning to a Source after native buffer navigation restores automatic Reader", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")

  plugin.setup({ auto_preview = true, preview_mode = "reader", debounce_ms = 0 })
  local source_bufnr = new_markdown_buffer(table_lines)
  local target_bufnr = vim.api.nvim_create_buf(true, false)
  vim.bo[target_bufnr].swapfile = false
  vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { "temporary target" })

  vim.api.nvim_set_current_buf(source_bufnr)
  local reader_bufnr = plugin.reader_preview()
  h.assert_true("automatic Reader starts active", reader.is_reader(reader_bufnr))

  vim.api.nvim_set_current_buf(target_bufnr)
  vim.wait(100, function()
    return not vim.api.nvim_buf_is_valid(reader_bufnr)
  end, 5)
  h.assert_eq("native navigation does not record an explicit pause", plugin.state.paused_buffers[source_bufnr], nil)

  vim.api.nvim_set_current_buf(source_bufnr)
  vim.wait(200, function()
    return reader.is_reader(vim.api.nvim_get_current_buf())
  end, 5)
  h.assert_true("BufWinEnter restores Reader", reader.is_reader(vim.api.nvim_get_current_buf()))

  plugin.close_reader()
  plugin.state.paused_buffers[source_bufnr] = nil
  delete_buffer(source_bufnr)
  delete_buffer(target_bufnr)
end)

h.test("native buffer navigation restores Reader cursor and viewport", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local original_scrolloff = vim.o.scrolloff
  local winid = vim.api.nvim_get_current_win()
  local original_height = vim.api.nvim_win_get_height(winid)

  plugin.setup({ auto_preview = true, preview_mode = "reader", debounce_ms = 0 })
  vim.o.scrolloff = 0
  vim.api.nvim_win_set_height(winid, 8)

  local lines = {}
  for index = 1, 40 do
    table.insert(lines, "Paragraph line " .. index)
  end
  vim.list_extend(lines, { "", "| A | B |", "| --- | --- |", "| one | two |" })

  local source_bufnr = new_markdown_buffer(lines)
  local target_bufnr = vim.api.nvim_create_buf(true, false)
  vim.bo[target_bufnr].swapfile = false
  vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { "temporary target" })

  vim.api.nvim_set_current_buf(source_bufnr)
  local old_reader = plugin.reader_preview()
  vim.fn.winrestview({ lnum = 25, col = 0, topline = 18, leftcol = 0 })
  local expected = vim.fn.winsaveview()

  vim.api.nvim_set_current_buf(target_bufnr)
  vim.wait(100, function()
    return not vim.api.nvim_buf_is_valid(old_reader)
  end, 5)
  h.assert_eq("native leave does not pause Reader policy", plugin.state.paused_buffers[source_bufnr], nil)

  vim.api.nvim_set_current_buf(source_bufnr)
  vim.wait(200, function()
    return reader.is_reader(vim.api.nvim_get_current_buf())
  end, 5)
  local restored = vim.fn.winsaveview()
  h.assert_eq("Reader cursor survives native buffer navigation", restored.lnum, expected.lnum)
  h.assert_eq("Reader topline survives native buffer navigation", restored.topline, expected.topline)

  plugin.close_reader()
  plugin.state.paused_buffers[source_bufnr] = nil
  vim.o.scrolloff = original_scrolloff
  if vim.api.nvim_win_is_valid(winid) then
    vim.api.nvim_win_set_height(winid, original_height)
  end
  delete_buffer(source_bufnr)
  delete_buffer(target_bufnr)
end)

h.test("Source horizontal movement invalidates a wrapped Reader snapshot", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local winid = vim.api.nvim_get_current_win()
  local original_width = vim.api.nvim_win_get_width(winid)
  local original_height = vim.api.nvim_win_get_height(winid)

  plugin.setup({
    auto_preview = true,
    preview_mode = "reader",
    debounce_ms = 40,
    max_width_ratio = 1,
    min_col_width = 4,
    max_col_width = 16,
  })

  local source_bufnr = new_markdown_buffer({
    "Before",
    "| Name | Description |",
    "| --- | --- |",
    "| Row | content that wraps across several rendered rows |",
    "After",
  })
  local target_bufnr = vim.api.nvim_create_buf(true, false)
  vim.bo[target_bufnr].swapfile = false
  vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { "temporary target" })
  vim.api.nvim_win_set_width(winid, 48)
  vim.api.nvim_win_set_height(winid, 6)

  vim.api.nvim_set_current_buf(source_bufnr)
  local old_reader = plugin.reader_preview()
  local built = reader._build(source_bufnr, plugin.get_buffer_config(source_bufnr))
  local first = built.source_to_reader[4]
  local wrapped = first
  for lnum = first + 1, #built.lines do
    if built.reader_to_source[lnum] ~= 4 then
      break
    end
    wrapped = lnum
  end
  h.assert_true("test row wraps onto multiple Reader lines", wrapped > first)
  vim.fn.winrestview({ lnum = wrapped, col = 0, topline = math.max(1, wrapped - 2), leftcol = 0 })

  h.assert_true("H/L-style leave succeeds", plugin.action("next_buffer"))
  h.assert_eq("H/L-style leave reaches target", vim.api.nvim_get_current_buf(), target_bufnr)
  h.assert_false("temporary Reader is disposed", reader.is_reader(old_reader))

  vim.api.nvim_set_current_buf(source_bufnr)
  vim.api.nvim_win_set_cursor(winid, { 4, 5 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = source_bufnr, modeline = false })
  vim.wait(250, function()
    return reader.is_reader(vim.api.nvim_get_current_buf())
  end, 5)
  h.assert_eq("reopened Reader follows the newly moved Source", vim.api.nvim_win_get_cursor(winid)[1], first)
  h.assert_true("stale wrapped offset is not replayed", vim.api.nvim_win_get_cursor(winid)[1] ~= wrapped)

  plugin.close_reader()
  plugin.state.paused_buffers[source_bufnr] = nil
  vim.api.nvim_win_set_width(winid, original_width)
  vim.api.nvim_win_set_height(winid, original_height)
  delete_buffer(source_bufnr)
  delete_buffer(target_bufnr)
end)

h.test("Source-only scrolling replaces rather than replays the old Reader viewport", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local winid = vim.api.nvim_get_current_win()
  local original_height = vim.api.nvim_win_get_height(winid)
  local original_scrolloff = vim.o.scrolloff
  plugin.setup({ auto_preview = true, preview_mode = "reader", debounce_ms = 40 })
  vim.o.scrolloff = 0
  vim.api.nvim_win_set_height(winid, 8)

  local lines = {}
  for index = 1, 40 do
    table.insert(lines, "Paragraph line " .. index)
  end
  vim.list_extend(lines, { "", "| A | B |", "| --- | --- |", "| one | two |" })
  local source_bufnr = new_markdown_buffer(lines)
  local target_bufnr = vim.api.nvim_create_buf(true, false)
  vim.bo[target_bufnr].swapfile = false
  vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { "temporary target" })

  vim.api.nvim_set_current_buf(source_bufnr)
  plugin.reader_preview()
  vim.fn.winrestview({ lnum = 25, col = 0, topline = 18, leftcol = 0 })
  plugin.action("next_buffer")
  vim.api.nvim_set_current_buf(source_bufnr)
  vim.fn.winrestview({ lnum = 25, col = 0, topline = 20, leftcol = 0 })
  vim.api.nvim_exec_autocmds("WinScrolled", { modeline = false })

  vim.wait(250, function()
    return reader.is_reader(vim.api.nvim_get_current_buf())
  end, 5)
  h.assert_eq("Reader uses the Source's newer topline", vim.fn.winsaveview().topline, 20)

  plugin.close_reader()
  plugin.state.paused_buffers[source_bufnr] = nil
  vim.o.scrolloff = original_scrolloff
  vim.api.nvim_win_set_height(winid, original_height)
  delete_buffer(source_bufnr)
  delete_buffer(target_bufnr)
end)

h.test("Source changes invalidate saved Reader view data", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local winid = vim.api.nvim_get_current_win()
  local original_height = vim.api.nvim_win_get_height(winid)
  local original_scrolloff = vim.o.scrolloff
  plugin.setup({ auto_preview = true, preview_mode = "reader", debounce_ms = 0 })
  vim.o.scrolloff = 0
  vim.api.nvim_win_set_height(winid, 8)

  local lines = {}
  for index = 1, 40 do
    table.insert(lines, "Paragraph line " .. index)
  end
  vim.list_extend(lines, { "", "| A | B |", "| --- | --- |", "| one | two |" })
  local source_bufnr = new_markdown_buffer(lines)
  local target_bufnr = vim.api.nvim_create_buf(true, false)
  vim.bo[target_bufnr].swapfile = false
  vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { "temporary target" })

  vim.api.nvim_set_current_buf(source_bufnr)
  local old_reader = plugin.reader_preview()
  vim.fn.winrestview({ lnum = 25, col = 0, topline = 18, leftcol = 0 })
  vim.api.nvim_set_current_buf(target_bufnr)
  vim.wait(100, function()
    return not vim.api.nvim_buf_is_valid(old_reader)
  end, 5)
  vim.api.nvim_buf_set_lines(source_bufnr, 0, 1, false, { "Changed paragraph line 1" })

  vim.api.nvim_set_current_buf(source_bufnr)
  vim.wait(200, function()
    return reader.is_reader(vim.api.nvim_get_current_buf())
  end, 5)
  h.assert_true("changed Source does not reuse old Reader cursor", vim.api.nvim_win_get_cursor(winid)[1] ~= 25)
  h.assert_true("changed Source does not reuse old Reader topline", vim.fn.winsaveview().topline ~= 18)

  plugin.close_reader()
  plugin.state.paused_buffers[source_bufnr] = nil
  vim.o.scrolloff = original_scrolloff
  vim.api.nvim_win_set_height(winid, original_height)
  delete_buffer(source_bufnr)
  delete_buffer(target_bufnr)
end)

h.test("Reader viewport snapshots are isolated per Source window", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local original_scrolloff = vim.o.scrolloff
  plugin.setup({ auto_preview = false, preview_mode = "reader", debounce_ms = 0 })
  vim.o.scrolloff = 0

  local lines = {}
  for index = 1, 40 do
    table.insert(lines, "Paragraph line " .. index)
  end
  vim.list_extend(lines, { "", "| A | B |", "| --- | --- |", "| one | two |" })
  local source_bufnr = new_markdown_buffer(lines)
  local target_bufnr = vim.api.nvim_create_buf(true, false)
  vim.bo[target_bufnr].swapfile = false
  vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { "temporary target" })

  local win_a = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win_a, source_bufnr)
  vim.cmd("vsplit")
  local win_b = vim.api.nvim_get_current_win()
  vim.api.nvim_win_call(win_b, function()
    vim.fn.winrestview({ lnum = 3, col = 0, topline = 1, leftcol = 0 })
  end)
  local expected_b = vim.api.nvim_win_call(win_b, function()
    return vim.fn.winsaveview()
  end)

  vim.api.nvim_set_current_win(win_a)
  local old_reader = plugin.reader_preview()
  plugin.enable_auto_preview()
  vim.api.nvim_win_call(win_a, function()
    vim.fn.winrestview({ lnum = 25, col = 0, topline = 18, leftcol = 0 })
  end)
  vim.api.nvim_win_set_buf(win_a, target_bufnr)
  vim.wait(100, function()
    return not vim.api.nvim_buf_is_valid(old_reader)
  end, 5)

  local unchanged_b = vim.api.nvim_win_call(win_b, function()
    return vim.fn.winsaveview()
  end)
  h.assert_eq("other Source window keeps its cursor", unchanged_b.lnum, expected_b.lnum)
  h.assert_eq("other Source window keeps its topline", unchanged_b.topline, expected_b.topline)

  vim.api.nvim_set_current_win(win_a)
  vim.api.nvim_win_set_buf(win_a, source_bufnr)
  vim.wait(200, function()
    return reader.is_reader(vim.api.nvim_win_get_buf(win_a))
  end, 5)
  local restored_a = vim.api.nvim_win_call(win_a, function()
    return vim.fn.winsaveview()
  end)
  h.assert_eq("Reader window restores its own cursor", restored_a.lnum, 25)
  h.assert_eq("Reader window restores its own topline", restored_a.topline, 18)

  vim.api.nvim_set_current_win(win_a)
  plugin.close_reader()
  plugin.state.paused_buffers[source_bufnr] = nil
  if vim.api.nvim_win_is_valid(win_b) then
    vim.api.nvim_win_close(win_b, true)
  end
  vim.o.scrolloff = original_scrolloff
  delete_buffer(source_bufnr)
  delete_buffer(target_bufnr)
end)

h.test("Inline preview preserves each window view across buffer switches", function()
  local plugin = require("markdown-table-wrap")
  local original_scrolloff = vim.o.scrolloff
  local winid = vim.api.nvim_get_current_win()
  local original_height = vim.api.nvim_win_get_height(winid)

  plugin.setup({ auto_preview = true, preview_mode = "inline", render_all = true, debounce_ms = 0 })
  vim.o.scrolloff = 0
  vim.api.nvim_win_set_height(winid, 8)
  local lines = {}
  for index = 1, 40 do
    table.insert(lines, "Paragraph line " .. index)
  end
  vim.list_extend(lines, { "", "| A | B |", "| --- | --- |", "| one | two |" })
  local source_bufnr = new_markdown_buffer(lines)
  local target_bufnr = vim.api.nvim_create_buf(true, false)
  vim.bo[target_bufnr].swapfile = false
  vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, { "temporary target" })

  vim.api.nvim_set_current_buf(source_bufnr)
  plugin.refresh_auto({ force = true })
  vim.fn.winrestview({ lnum = 25, col = 0, topline = 18, leftcol = 0 })
  local expected = vim.fn.winsaveview()
  vim.api.nvim_set_current_buf(target_bufnr)
  vim.api.nvim_set_current_buf(source_bufnr)
  vim.wait(100, function()
    local view = vim.fn.winsaveview()
    return view.lnum == expected.lnum and view.topline == expected.topline
  end, 5)
  local restored = vim.fn.winsaveview()
  h.assert_eq("Inline cursor survives buffer switch", restored.lnum, expected.lnum)
  h.assert_eq("Inline topline survives buffer switch", restored.topline, expected.topline)

  vim.o.scrolloff = original_scrolloff
  vim.api.nvim_win_set_height(winid, original_height)
  delete_buffer(source_bufnr)
  delete_buffer(target_bufnr)
end)

h.test("externally closed or orphaned Float state is cleared", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "float" })

  local function source_buffer()
    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.bo[bufnr].swapfile = false
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, table_lines)
    vim.bo[bufnr].filetype = "markdown"
    vim.bo[bufnr].modified = false
    return bufnr
  end

  local first_source = source_buffer()
  vim.api.nvim_set_current_buf(first_source)
  plugin.float_preview()
  local float_winid = plugin.state.win
  local float_bufnr = plugin.state.buf
  vim.api.nvim_win_close(float_winid, true)
  h.assert_eq("external Float close clears window state", plugin.state.win, nil)
  h.assert_eq("external Float close clears buffer state", plugin.state.buf, nil)
  h.assert_eq("external Float close clears Source identity", plugin.state.float_source_bufnr, nil)
  h.assert_true("external Float close wipes scratch buffer", not vim.api.nvim_buf_is_valid(float_bufnr))

  local second_source = source_buffer()
  vim.api.nvim_set_current_buf(second_source)
  plugin.float_preview()
  local orphan_winid = plugin.state.win
  local source_winid = plugin.state.float_source_winid
  local replacement = vim.api.nvim_create_buf(true, false)
  vim.bo[replacement].swapfile = false
  vim.api.nvim_win_set_buf(source_winid, replacement)
  vim.api.nvim_buf_delete(second_source, { force = true })
  h.assert_eq("wiping Float Source clears Source identity", plugin.state.float_source_bufnr, nil)
  h.assert_eq("wiping Float Source clears rendered state", plugin.state.float_rendered, nil)
  h.assert_true("wiping Float Source closes its Float", not vim.api.nvim_win_is_valid(orphan_winid))

  delete_buffer(first_source)
  delete_buffer(second_source)
  delete_buffer(replacement)
end)

h.test("Reader and Float scroll actions move the real viewport", function()
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "reader" })
  local winid = vim.api.nvim_get_current_win()
  local original_height = vim.api.nvim_win_get_height(winid)
  local original_scrolloff = vim.o.scrolloff
  vim.o.scrolloff = 0
  vim.api.nvim_win_set_height(winid, 8)

  local lines = {}
  for index = 1, 35 do
    table.insert(lines, "Paragraph line " .. index)
  end
  vim.list_extend(lines, { "", "| A | B |", "| --- | --- |", "| one | two |" })
  local source_bufnr = new_markdown_buffer(lines)
  vim.api.nvim_set_current_buf(source_bufnr)
  plugin.reader_preview()
  vim.fn.winrestview({ lnum = 12, col = 0, topline = 5, leftcol = 0 })
  local reader_topline = vim.fn.winsaveview().topline
  plugin.scroll_view(2)
  h.assert_true("Reader scroll-down changes topline", vim.fn.winsaveview().topline > reader_topline)
  plugin.close_reader()
  plugin.state.paused_buffers[source_bufnr] = nil

  local table_only = { "| A | B |", "| --- | --- |" }
  for index = 1, 30 do
    table.insert(table_only, string.format("| row %d | value %d |", index, index))
  end
  vim.api.nvim_buf_set_lines(source_bufnr, 0, -1, false, table_only)
  vim.bo[source_bufnr].modified = false
  vim.api.nvim_win_set_cursor(winid, { 3, 0 })
  plugin.float_preview()
  vim.fn.winrestview({ lnum = 12, col = 0, topline = 3, leftcol = 0 })
  local float_topline = vim.fn.winsaveview().topline
  plugin.scroll_view(2)
  h.assert_true("Float scroll-down changes topline", vim.fn.winsaveview().topline > float_topline)
  plugin.close_preview()
  plugin.state.paused_buffers[source_bufnr] = nil

  vim.o.scrolloff = original_scrolloff
  vim.api.nvim_win_set_height(winid, original_height)
  delete_buffer(source_bufnr)
end)

h.test("gx delegates ordinary text to the previous buffer-local mapping", function()
  local plugin = require("markdown-table-wrap")
  local fallback_calls = 0

  h.with_buffer({ "ordinary Markdown prose" }, function(buf)
    vim.bo[buf].filetype = "markdown"
    vim.keymap.set("n", "gx", function()
      fallback_calls = fallback_calls + 1
    end, { buffer = buf, silent = true, desc = "Lifecycle test gx fallback" })

    plugin.setup({ auto_preview = false, map_gx = true })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.cmd("normal gx")

    h.assert_eq("previous buffer-local gx mapping is called once", fallback_calls, 1)

    plugin.setup({ auto_preview = false, map_gx = false })
    vim.cmd("normal gx")
    h.assert_eq("disabling the proxy restores the previous mapping", fallback_calls, 2)
  end)
end)

h.test("gx proxy evaluates an existing string expression mapping", function()
  local plugin = require("markdown-table-wrap")
  local expression_calls = 0
  _G.__markdown_table_wrap_test_expr = function()
    expression_calls = expression_calls + 1
    return "<Ignore>"
  end

  h.with_buffer({ "ordinary Markdown prose" }, function(buf)
    vim.bo[buf].filetype = "markdown"
    vim.keymap.set("n", "gx", "v:lua.__markdown_table_wrap_test_expr()", {
      buffer = buf,
      expr = true,
      replace_keycodes = false,
      silent = true,
      desc = "Lifecycle string expr gx fallback",
    })

    plugin.setup({ auto_preview = false, map_gx = true })
    vim.cmd("normal gx")
    h.assert_eq("proxy evaluates the previous expression mapping", expression_calls, 1)

    plugin.setup({ auto_preview = false, map_gx = false })
    local restored = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("gx", "n", false, true)
    end)
    h.assert_true(
      "restored mapping preserves replace_keycodes when reported",
      restored.replace_keycodes == nil or restored.replace_keycodes == 0
    )
    vim.cmd("normal gx")
    h.assert_eq("restored expression mapping still evaluates", expression_calls, 2)
  end)

  _G.__markdown_table_wrap_test_expr = nil
end)

h.test("gx teardown preserves a later user mapping even with the same description", function()
  local plugin = require("markdown-table-wrap")
  local later_calls = 0

  h.with_buffer({ "ordinary Markdown prose" }, function(buf)
    vim.bo[buf].filetype = "markdown"
    plugin.setup({ auto_preview = false, map_gx = true })

    vim.keymap.set("n", "gx", function()
      later_calls = later_calls + 1
    end, { buffer = buf, desc = "Open Markdown table link" })

    plugin.setup({ auto_preview = false, map_gx = false })
    vim.cmd("normal gx")
    h.assert_eq("later user mapping is not mistaken for the proxy", later_calls, 1)
  end)
end)

h.test("wiping a Source cleans every dependent Reader", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false })

  local source_bufnr = new_markdown_buffer(table_lines)
  vim.api.nvim_set_current_buf(source_bufnr)
  local reader_bufnr = plugin.reader_preview()
  vim.api.nvim_buf_delete(source_bufnr, { force = true })
  vim.wait(100, function()
    return not vim.api.nvim_buf_is_valid(reader_bufnr)
  end, 5)
  h.assert_false("deleted Source removes Reader state", reader.is_reader(reader_bufnr))
  h.assert_false("deleted Source removes Reader buffer", vim.api.nvim_buf_is_valid(reader_bufnr))
end)

h.test("deleting a named Source removes Readers and queued refresh without closing windows", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  for _, command in ipairs({ "bdelete", "bwipeout", "bunload" }) do
    plugin.setup({ auto_preview = false, debounce_ms = 20 })
    local source = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(source, vim.fn.tempname() .. ".md")
    vim.api.nvim_buf_set_lines(source, 0, -1, false, table_lines)
    vim.bo[source].filetype = "markdown"
    vim.bo[source].modified = false
    vim.api.nvim_set_current_buf(source)
    local first_win = vim.api.nvim_get_current_win()
    local first_reader = plugin.reader_preview()
    vim.cmd("vsplit")
    local second_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_buf(source)
    local second_reader = plugin.reader_preview()
    plugin.schedule_refresh({ bufnr = source, force = true })
    vim.cmd(command .. " " .. source)
    vim.wait(100, function()
      return not vim.api.nvim_buf_is_valid(first_reader) and not vim.api.nvim_buf_is_valid(second_reader)
    end, 5)
    for _, view in ipairs({ first_reader, second_reader }) do
      h.assert_false(command .. " disposes Reader", vim.api.nvim_buf_is_valid(view))
      h.assert_false(command .. " releases Reader ownership", reader.is_reader(view))
    end
    h.assert_eq(command .. " cancels refresh", plugin.state.refresh_tokens[source], nil)
    h.assert_eq(command .. " clears source policy", plugin.state.buffer_configs[source], nil)
    h.assert_true(command .. " preserves first window", vim.api.nvim_win_is_valid(first_win))
    h.assert_true(command .. " preserves second window", vim.api.nvim_win_is_valid(second_win))
    vim.api.nvim_set_current_win(first_win)
    if vim.api.nvim_win_is_valid(second_win) then
      vim.api.nvim_win_close(second_win, true)
    end
    delete_buffer(source)
  end
end)

h.test("refused deletion and Source rename preserve Reader ownership and unsaved data", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false })
  local source = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(source, vim.fn.tempname() .. ".md")
  vim.api.nvim_buf_set_lines(source, 0, -1, false, table_lines)
  vim.bo[source].filetype = "markdown"
  vim.api.nvim_set_current_buf(source)
  local view = plugin.reader_preview()
  local ok = pcall(vim.cmd, "bdelete " .. source)
  h.assert_false("dirty Source deletion is refused", ok)
  vim.wait(30)
  h.assert_true("refusal preserves Reader", reader.is_reader(view))
  h.assert_true("refusal preserves modified Source", vim.bo[source].modified)
  h.assert_deep_eq("refusal preserves Source bytes", vim.api.nvim_buf_get_lines(source, 0, -1, false), table_lines)
  vim.api.nvim_buf_set_name(source, vim.fn.tempname() .. "-renamed.md")
  vim.wait(30)
  h.assert_true("rename is not deletion", reader.is_reader(view))
  plugin.close_reader()
  delete_buffer(source)
end)

local function open_named_source(lines)
  local path = vim.fn.tempname() .. ".md"
  vim.fn.writefile(lines, path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local source = vim.api.nvim_get_current_buf()
  vim.bo[source].filetype = "markdown"
  return source, path
end

local function listed_scratch(text)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
  vim.bo[buf].modified = false
  return buf
end

h.test("user deletion of the current Reader closes its unmodified Source and keeps the window", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  for _, label in ipairs({ ":bdelete", "buffer manager" }) do
    plugin.setup({ auto_preview = true, preview_mode = "reader", debounce_ms = 0 })
    local other = listed_scratch(label .. " other")
    vim.api.nvim_set_current_buf(other)
    local source, path = open_named_source(table_lines)
    local win = vim.api.nvim_get_current_win()
    local view = plugin.reader_preview()
    h.assert_true(label .. " Reader opened", reader.is_reader(view))

    if label == ":bdelete" then
      vim.cmd("bdelete")
    else
      -- Snacks/LazyVim bufdelete: show another buffer, then force-delete.
      vim.api.nvim_win_set_buf(win, source)
      vim.cmd("bdelete! " .. view)
    end
    vim.wait(200, function()
      return not vim.api.nvim_buf_is_loaded(source)
    end, 5)

    h.assert_false(label .. " unloads Source", vim.api.nvim_buf_is_loaded(source))
    h.assert_eq(label .. " unlists Source", vim.fn.buflisted(source), 0)
    h.assert_true(label .. " keeps the window", vim.api.nvim_win_is_valid(win))
    local shown = vim.api.nvim_win_get_buf(win)
    h.assert_true(label .. " shows another listed buffer", shown ~= source and vim.fn.buflisted(shown) == 1)
    h.assert_false(label .. " does not rebuild Reader", reader.is_reader(vim.api.nvim_win_get_buf(win)))
    delete_buffer(source)
    delete_buffer(other)
    vim.fn.delete(path)
  end
end)

h.test("user deletion of a Reader refuses to discard a modified Source", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = true, preview_mode = "reader", debounce_ms = 0 })
  local other = listed_scratch("other")
  vim.api.nvim_set_current_buf(other)
  local source, path = open_named_source(table_lines)
  vim.api.nvim_buf_set_lines(source, 2, 3, false, { "| unsaved | change |" })
  local expected = vim.api.nvim_buf_get_lines(source, 0, -1, false)
  local win = vim.api.nvim_get_current_win()
  local view = plugin.reader_preview()

  local plain_ok = pcall(vim.cmd, "bdelete")
  h.assert_false("native :bdelete refuses through the modified mirror", plain_ok)
  h.assert_true("refused :bdelete keeps Reader", reader.is_reader(view))

  vim.api.nvim_win_set_buf(win, source)
  vim.cmd("bdelete! " .. view)
  vim.wait(100, function()
    return not vim.api.nvim_buf_is_valid(view)
  end, 5)
  vim.wait(50)

  h.assert_true("modified Source stays loaded", vim.api.nvim_buf_is_loaded(source))
  h.assert_eq("modified Source stays listed", vim.fn.buflisted(source), 1)
  h.assert_true("modified flag is kept", vim.bo[source].modified)
  h.assert_deep_eq("unsaved bytes are kept", vim.api.nvim_buf_get_lines(source, 0, -1, false), expected)
  h.assert_eq("Source remains visible", vim.api.nvim_win_get_buf(win), source)
  h.assert_true("explicit close pauses Source", plugin.state.paused_buffers[source])
  delete_buffer(source)
  delete_buffer(other)
  vim.fn.delete(path)
end)

h.test("plugin-internal and unrelated Reader deletion never closes the Source", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false, preview_mode = "reader", debounce_ms = 0 })
  local other = listed_scratch("other")
  vim.api.nvim_set_current_buf(other)
  local source, path = open_named_source(table_lines)
  local win = vim.api.nvim_get_current_win()

  local function assert_source_alive(label)
    vim.wait(50)
    h.assert_true(label .. " keeps Source loaded", vim.api.nvim_buf_is_loaded(source))
    h.assert_eq(label .. " keeps Source listed", vim.fn.buflisted(source), 1)
  end

  local view = plugin.reader_preview()
  plugin.close_reader()
  h.assert_false("q deletes the Reader", vim.api.nvim_buf_is_valid(view))
  assert_source_alive("q")

  plugin.state.paused_buffers[source] = nil
  view = plugin.reader_preview()
  reader.refresh(view)
  plugin.setup({ auto_preview = false, preview_mode = "reader", debounce_ms = 0 })
  assert_source_alive("refresh and setup")
  vim.cmd("buffer " .. other)
  vim.wait(100, function()
    return not vim.api.nvim_buf_is_valid(view)
  end, 5)
  h.assert_false("native navigation disposes Reader", vim.api.nvim_buf_is_valid(view))
  assert_source_alive("native navigation")

  vim.api.nvim_win_set_buf(win, source)
  view = plugin.reader_preview()
  vim.cmd("vsplit")
  local unrelated = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(unrelated, other)
  vim.api.nvim_buf_delete(view, { force = true })
  assert_source_alive("deletion from an unrelated buffer")

  if vim.api.nvim_win_is_valid(unrelated) and #vim.api.nvim_list_wins() > 1 then
    vim.api.nvim_win_close(unrelated, true)
  end
  delete_buffer(source)
  delete_buffer(other)
  vim.fn.delete(path)
end)

h.test(":edit in a Reader re-renders it without closing the Source", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false, preview_mode = "reader", debounce_ms = 0 })
  local source, path = open_named_source(table_lines)
  local view = plugin.reader_preview()
  local rendered = vim.api.nvim_buf_get_lines(view, 0, -1, false)
  vim.cmd("edit")
  vim.wait(50)
  h.assert_true(":edit keeps Source loaded", vim.api.nvim_buf_is_loaded(source))
  h.assert_eq(":edit keeps Source listed", vim.fn.buflisted(source), 1)
  h.assert_true(":edit keeps Reader", reader.is_reader(view))
  h.assert_eq(":edit keeps Reader unlisted", vim.fn.buflisted(view), 0)
  h.assert_deep_eq(":edit restores rendered lines", vim.api.nvim_buf_get_lines(view, 0, -1, false), rendered)
  h.assert_eq(
    ":edit restores the table overlay",
    #vim.api.nvim_buf_get_extmarks(view, reader.namespace(), 0, -1, {}),
    #rendered
  )
  plugin.close_reader()
  delete_buffer(source)
  vim.fn.delete(path)
end)

h.test("background Source changes refresh a visible Reader and its modified mirror", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false, preview_mode = "reader", debounce_ms = 0 })
  -- A real (not nofile) buffer, so edits set 'modified'.
  local source = listed_scratch("")
  local path = vim.fn.tempname() .. ".md"
  vim.api.nvim_buf_set_name(source, path)
  vim.api.nvim_buf_set_lines(source, 0, -1, false, table_lines)
  vim.bo[source].filetype = "markdown"
  vim.bo[source].modified = false
  vim.api.nvim_set_current_buf(source)
  do
    local view = plugin.reader_preview()
    -- An LSP workspace edit or AI tool changes Source while Reader is current;
    -- no TextChanged is fired for a non-current buffer.
    vim.api.nvim_buf_set_lines(source, 2, 3, false, { "| background | edit |" })
    vim.wait(200, function()
      return table.concat(vim.api.nvim_buf_get_lines(view, 0, -1, false), "\n"):find("background", 1, true) ~= nil
    end, 5)
    h.assert_true(
      "Reader shows the background edit",
      table.concat(vim.api.nvim_buf_get_lines(view, 0, -1, false), "\n"):find("background", 1, true) ~= nil
    )
    h.assert_eq(
      "Reader records the current Source changedtick",
      reader.source_changedtick(view),
      vim.api.nvim_buf_get_changedtick(source)
    )
    h.assert_true("Reader mirrors modified Source", vim.bo[view].modified)
    -- :wall or an autosave plugin writes the hidden Source.
    vim.api.nvim_buf_call(source, function()
      vim.cmd("silent write")
    end)
    vim.wait(50, function()
      return not vim.bo[view].modified
    end, 5)
    h.assert_false("Reader mirrors a Source saved elsewhere", vim.bo[view].modified)
    plugin.close_reader()
  end
  delete_buffer(source)
  vim.fn.delete(path)
end)

h.test("Reader mirrors a modified flag change made without a text edit", function()
  -- Exercises the modified-flag autocmd alone: no line change reaches the
  -- Source watcher and nothing is written. Neovim 0.13 removed BufModifiedSet.
  local plugin = require("markdown-table-wrap")
  plugin.setup({ auto_preview = false, preview_mode = "reader", debounce_ms = 0 })
  local source = listed_scratch("")
  local path = vim.fn.tempname() .. ".md"
  vim.api.nvim_buf_set_name(source, path)
  vim.api.nvim_buf_set_lines(source, 0, -1, false, table_lines)
  vim.bo[source].filetype = "markdown"
  vim.bo[source].modified = false
  vim.api.nvim_set_current_buf(source)
  -- Before VimEnter neither OptionSet nor BufModifiedSet is fired automatically
  -- (this suite runs from -c), so emit the right one manually with the buffer
  -- current; BufModifiedSet on newer Neovim, OptionSet("modified") as fallback.
  local function set_modified(value)
    vim.bo[source].modified = value
    if vim.v.vim_did_enter == 0 then
      vim.api.nvim_buf_call(source, function()
        if vim.fn.exists("##BufModifiedSet") == 1 then
          vim.api.nvim_exec_autocmds("BufModifiedSet", { buffer = source, modeline = false })
        else
          vim.api.nvim_exec_autocmds("OptionSet", { pattern = "modified", modeline = false })
        end
      end)
    end
  end
  do
    local view = plugin.reader_preview()
    h.assert_false("Reader starts unmodified", vim.bo[view].modified)
    set_modified(true)
    h.assert_true("Reader mirrors a Source marked modified", vim.bo[view].modified)
    set_modified(false)
    h.assert_false("Reader mirrors a Source marked unmodified", vim.bo[view].modified)
    plugin.close_reader()
  end
  delete_buffer(source)
  vim.fn.delete(path)
end)

h.test("automatic preview never takes over floating windows owned by other plugins", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  local inline = require("markdown-table-wrap.inline")
  for _, mode in ipairs({ "reader", "inline" }) do
    plugin.setup({ auto_preview = true, preview_mode = mode, debounce_ms = 0 })
    local main = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Docs", "", table_lines[1], table_lines[2], table_lines[3] })
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].filetype = "markdown"
    local float = vim.api.nvim_open_win(buf, true, { relative = "editor", row = 1, col = 1, width = 40, height = 8 })
    plugin.refresh_auto({ bufnr = buf })
    plugin.schedule_refresh({ bufnr = buf, winid = float })
    vim.wait(50)
    h.assert_eq(mode .. " float keeps its buffer", vim.api.nvim_win_get_buf(float), buf)
    h.assert_false(mode .. " float is not a Reader", reader.is_reader(vim.api.nvim_win_get_buf(float)))
    h.assert_false(mode .. " float has no Inline overlay", inline.is_active(buf))
    h.assert_eq(mode .. " float buffer policy is untouched", vim.bo[buf].bufhidden, "wipe")
    vim.api.nvim_win_close(float, true)
    vim.api.nvim_set_current_win(main)
    h.assert_false(mode .. " float buffer is wiped with its window", vim.api.nvim_buf_is_valid(buf))
  end
end)

h.test("closing a Reader in one split leaves the other split's Reader intact", function()
  local plugin = require("markdown-table-wrap")
  local reader = require("markdown-table-wrap.reader")
  plugin.setup({ auto_preview = false, preview_mode = "reader", debounce_ms = 0 })
  h.with_buffer(table_lines, function(source)
    vim.bo[source].filetype = "markdown"
    local first = vim.api.nvim_get_current_win()
    vim.wo[first].conceallevel = 0
    local view = plugin.reader_preview()
    vim.cmd("split")
    local second = vim.api.nvim_get_current_win()
    h.assert_eq("split shows the same Reader", vim.api.nvim_win_get_buf(second), view)

    h.assert_true("q succeeds in the split", plugin.close_reader())
    h.assert_eq("q stays in the split", vim.api.nvim_get_current_win(), second)
    h.assert_eq("split returns to Source", vim.api.nvim_win_get_buf(second), source)
    h.assert_eq("split window options are restored", vim.wo[second].conceallevel, 0)
    h.assert_true("other split survives", vim.api.nvim_win_is_valid(first))
    h.assert_eq("other split keeps Reader", vim.api.nvim_win_get_buf(first), view)
    h.assert_true("Reader state survives", reader.is_reader(view))

    vim.api.nvim_set_current_win(first)
    h.assert_true("last Reader window closes", plugin.close_reader())
    h.assert_eq("last window returns to Source", vim.api.nvim_win_get_buf(first), source)
    h.assert_false("last close deletes the Reader", vim.api.nvim_buf_is_valid(view))
    vim.api.nvim_win_close(second, true)
  end)
end)
