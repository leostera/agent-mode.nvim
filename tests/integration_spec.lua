-- End-to-end tests of a request, with a scripted agent standing in for the
-- model (tests/fake_agent.lua, which calls the nvim-mcp server) and,
-- when installed, a real Lua language server.
--   nvim --headless -l tests/integration_spec.lua

-- semguard: -lua/no-debug-lib -- resolve test directory for harness module
package.path = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/?.lua;" .. package.path
local H = require("harness")
local agent_mode = require("agent_mode")

local stdin_file = vim.fn.tempname()
local results_file = vim.fn.tempname()

--- The tool calls the fake agent makes for `reply`: { summary?, actions }
--- in the shape of the actions it can take, or a string it says instead.
local function calls_for(reply, delay)
  local calls, text = {}, ""
  if delay and delay > 0 then
    calls[#calls + 1] = { sleep = delay }
  end
  if type(reply) == "string" then
    return calls, reply
  end
  local function call(name, arguments)
    arguments.context_id = "@ID@"
    calls[#calls + 1] = { name = name, arguments = arguments }
  end
  if reply.summary then
    call("set_status", { text = reply.summary })
  end
  for _, action in ipairs(reply.actions or {}) do
    if action.type == "edit" then
      call("edit", { edits = action.edits })
    elseif action.type == "lsp_rename" then
      call("lsp_rename", { new_name = action.new_name })
    elseif action.type == "code_action" then
      call("code_action", { id = action.id })
    elseif action.type == "message" then
      call("show_answer", { text = action.text })
    elseif action.type == "lua" then
      call("run_lua", { code = action.code })
    end
  end
  return calls, text
end

--- The command for the fake agent, which acts out `reply` after `delay`.
local function fake_command(request, reply, delay)
  local calls, text = calls_for(reply, delay)
  return {
    argv = { "nvim", "--clean", "--headless", "-l", H.root .. "/tests/fake_agent.lua" },
    stdin = request.system_prompt .. "\n---\n" .. request.prompt,
    env = {
      AGENT_MODE_FAKE_CALLS = vim.json.encode(calls),
      AGENT_MODE_FAKE_TEXT = text,
      AGENT_MODE_FAKE_MCP = vim.json.encode({ command = request.mcp.command, args = request.mcp.args }),
      AGENT_MODE_FAKE_STDIN = stdin_file,
      AGENT_MODE_FAKE_RESULTS = results_file,
    },
  }
end

--- Configure agent-mode to use the fake agent, which acts out `reply`
--- after `delay` seconds.
local function fake_agent(reply, delay, extra)
  agent_mode.setup(vim.tbl_extend("force", {
    keymap = false,
    code_action_timeout_ms = 3000,
    agent = function(request)
      return fake_command(request, reply, delay)
    end,
  }, extra or {}))
end

local function sent_prompt()
  return table.concat(vim.fn.readfile(stdin_file), "\n")
end

--- What the fake agent's tool calls returned, in order.
local function tool_results()
  return table.concat(vim.fn.readfile(results_file), "\n")
end

H.test("an edit reply updates the buffer in place", function()
  local buf = H.buffer({ "local foo = 1", "print(foo)" }, "lua")
  fake_agent({
    summary = "Renamed foo to presenter",
    actions = { { type = "edit", edits = {
      { start_line = 1, end_line = 2, text = "local presenter = 1\nprint(presenter)" },
    } } },
  })
  local err = H.run_agent("rename to presenter", { position = { row = 1, col = 6 } })
  H.eq(nil, err)
  H.eq({ "local presenter = 1", "print(presenter)" }, H.lines(buf))
  H.contains(sent_prompt(), "Instruction: rename to presenter")
  H.contains(sent_prompt(), "Word under cursor: foo")
  H.contains(sent_prompt(), "agent-mode")
end)

H.test("the prompt opens right below the cursor and <CR> sends it", function()
  local buf = H.buffer({ "local a = 1", "local b = 2", "local c = 3" }, "lua")
  fake_agent({ actions = { { type = "message", text = "ok" } } })
  agent_mode.configure({ keymap = "<F5>" })
  local code_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(code_win, { 2, 6 })

  -- Watch the prompt window as it opens.
  local input = require("agent_mode.input")
  local open = input.open
  local seen = {}
  input.open = function(opts, on_submit)
    local win = open(opts, on_submit)
    seen.win, seen.title = win, vim.api.nvim_win_get_config(win).title[1][1]
    seen.top = vim.api.nvim_win_get_position(win)[1]
    return win
  end
  local screen = vim.fn.screenpos(code_win, 2, 7)

  -- The key, then the question and <CR> in the prompt.
  H.type("<F5>", "Awhat is b?", "<CR>")
  input.open = open
  H.truthy(seen.win and seen.win ~= code_win, "a prompt window opened")
  H.eq(screen.row, seen.top, "its top border sits on the row below the cursor")
  H.contains(seen.title, "ask agent")
  H.truthy(vim.wait(500, function() return vim.api.nvim_get_current_win() == code_win end), "back in the code")
  vim.wait(50)
  H.eq({ 2, 6 }, vim.api.nvim_win_get_cursor(code_win), "the cursor did not move")
  H.truthy(vim.wait(5000, function()
    return #agent_mode.requests() == 0 and agent_mode.last and agent_mode.last.instruction == "what is b?"
  end, 20), "the request ran: " .. vim.inspect(agent_mode.last and agent_mode.last.instruction) .. " running=" .. #agent_mode.requests())
  H.contains(sent_prompt(), "Instruction: what is b?")
  H.contains(sent_prompt(), "Cursor: line 2")
  agent_mode.dismiss(true)
  H.eq({ "local a = 1", "local b = 2", "local c = 3" }, H.lines(buf))
end)

H.test("the prompt takes several lines: <C-j> breaks the line, the box grows, <CR> sends", function()
  local buf = H.buffer({ "local a = 1" }, "lua")
  fake_agent({ actions = { { type = "message", text = "ok" } } })
  agent_mode.configure({ keymap = "<F5>" })
  local code_win = vim.api.nvim_get_current_win()
  local input = require("agent_mode.input")
  -- One step: H.type leaves insert mode after each one.
  H.type("<F5>", "Afirst line<C-j>second line")
  local win = input.win()
  H.truthy(win, "the prompt is open")
  H.eq({ "first line", "second line" }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false))
  H.eq(2, vim.api.nvim_win_get_height(win), "the box grew to two rows")
  H.type("<CR>")
  H.truthy(vim.wait(5000, function()
    return #agent_mode.requests() == 0 and agent_mode.last and agent_mode.last.instruction == "first line\nsecond line"
  end, 20), "sent both lines: " .. vim.inspect(agent_mode.last and agent_mode.last.instruction))
  H.contains(sent_prompt(), "first line\nsecond line")
  H.truthy(vim.wait(500, function() return vim.api.nvim_get_current_win() == code_win end), "back in the code")
  H.contains(require("agent_mode.answer").list(buf)[1].lines[1], "first line …", "titled with the first line")
  agent_mode.dismiss(true)
end)

H.test("<Esc> in the prompt cancels without asking anything", function()
  H.buffer({ "x" })
  local code_win = vim.api.nvim_get_current_win()
  local before = agent_mode.last
  agent_mode.configure({ keymap = "<F5>" })
  H.type("<F5>", "Anever sent", "<Esc>")
  H.truthy(vim.wait(500, function() return vim.api.nvim_get_current_win() == code_win end), "back in the code")
  vim.wait(200)
  H.eq(before, agent_mode.last, "no request was made")
end)

H.test("the user's system prompt is appended to the protocol", function()
  H.buffer({ "x" })
  fake_agent({ actions = { { type = "message", text = "ok" } } })
  agent_mode.config.system_prompt = "Always use snake_case."
  H.eq(nil, H.run_agent("anything", { position = { row = 1, col = 0 } }))
  H.contains(sent_prompt(), "Additional instructions from the user:\nAlways use snake_case.")
end)

H.test("an edit whose lines changed meanwhile is not applied", function()
  local buf = H.buffer({ "local foo = 1" }, "lua")
  fake_agent({ actions = { { type = "edit", edits = { { start_line = 1, end_line = 1, text = "local bar = 1" } } } } }, 0.3)
  local done, result = false, nil
  agent_mode.run("rename to bar", {
    position = { row = 1, col = 6 },
    on_done = function(err)
      done, result = true, err
    end,
  })
  vim.api.nvim_buf_set_lines(buf, 0, -1, true, { "local foo = 2" })
  H.truthy(vim.wait(5000, function()
    return done
  end, 20))
  H.contains(result, "changed while the agent was working")
  H.eq({ "local foo = 2" }, H.lines(buf))
end)

--- Configure agent-mode with an agent that picks its reply and delay by the
--- instruction: replies[instruction] = { reply, delay }.
local function scripted_agent(replies, extra)
  agent_mode.setup(vim.tbl_extend("force", {
    keymap = false,
    code_action_timeout_ms = 3000,
    agent = function(request)
      local instruction = request.prompt:match("Instruction: ([^\n]*)")
      local script = replies[instruction]
      return fake_command(request, script[1], script[2])
    end,
  }, extra or {}))
end

--- Start requests without waiting; returns a table of results by instruction
--- and a function that waits for all of them.
local function start_all(list)
  local results, pending = {}, #list
  for _, item in ipairs(list) do
    agent_mode.run(item[1], {
      position = item[2],
      on_done = function(err)
        results[item[1]] = err or "ok"
        pending = pending - 1
      end,
    })
  end
  return results, function()
    H.truthy(vim.wait(10000, function()
      return pending == 0
    end, 20), "requests did not finish")
  end
end

H.test("requests run at once and each edit lands on its own line as lines move", function()
  local buf = H.buffer({ "local a = 1", "local b = 2", "local c = 3" }, "lua")
  scripted_agent({
    -- Finishes first and adds two lines above the other request's line.
    ["document a"] = { { actions = { { type = "edit", edits = {
      { start_line = 1, end_line = 0, text = "-- a is one\n-- really" },
    } } } }, 0.1 },
    -- Finishes later, written against the original line numbers.
    ["rename c"] = { { actions = { { type = "edit", edits = {
      { start_line = 3, end_line = 3, text = "local see = 3" },
    } } } }, 0.6 },
  })
  local results, wait = start_all({
    { "rename c", { row = 3, col = 6 } },
    { "document a", { row = 1, col = 6 } },
  })
  vim.wait(50)
  H.eq(2, #agent_mode.requests(), "both requests are running")
  wait()
  H.eq({ ["rename c"] = "ok", ["document a"] = "ok" }, results)
  H.eq({ "-- a is one", "-- really", "local a = 1", "local b = 2", "local see = 3" }, H.lines(buf))
end)

H.test("a question's answer shows inline below its line, and the dismiss key clears it", function()
  local buf = H.buffer({ "local a = 1", "local b = a + 1", "return b" }, "lua")
  local answer = require("agent_mode.answer")
  scripted_agent({
    ["what is b?"] = { { summary = "Explaining b", actions = { { type = "message", text = "b is a plus one, so 2." } } }, 0.2 },
    ["what is a?"] = { { actions = { { type = "message", text = "a is 1." } } }, 0.1 },
  })
  local results, wait = start_all({
    { "what is b?", { row = 2, col = 6 } },
    { "what is a?", { row = 1, col = 6 } },
  })
  wait()
  H.eq({ ["what is b?"] = "ok", ["what is a?"] = "ok" }, results)
  H.eq({ "local a = 1", "local b = a + 1", "return b" }, H.lines(buf), "answers do not touch the code")
  local shown = answer.list(buf)
  H.eq(2, #shown)
  H.eq(1, shown[1].row)
  H.contains(table.concat(shown[1].lines, "\n"), "a is 1.")
  H.contains(shown[2].lines[1], "agent: what is b?", "titled with the agent's name")
  H.contains(table.concat(shown[2].lines, "\n"), "b is a plus one, so 2.")

  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
  shown = answer.list(buf)
  H.eq(1, #shown)
  H.eq(1, shown[1].row)
  agent_mode.dismiss(true)
  H.eq(0, #answer.list(buf))
end)

H.test("set_status shows by the line while the agent works", function()
  H.buffer({ "local a = 1" }, "lua")
  agent_mode.setup({
    keymap = false,
    agent = function(request)
      local command = fake_command(request, { actions = { { type = "message", text = "ok" } } })
      local calls = vim.json.decode(command.env.AGENT_MODE_FAKE_CALLS)
      table.insert(calls, 1, { name = "set_status", arguments = { context_id = "@ID@", text = "Renaming a to alpha" } })
      table.insert(calls, 2, { sleep = 0.5 })
      command.env.AGENT_MODE_FAKE_CALLS = vim.json.encode(calls)
      return command
    end,
  })
  local seen = {}
  local done = false
  agent_mode.run("rename a to alpha", {
    position = { row = 1, col = 6 },
    on_done = function()
      done = true
    end,
  })
  vim.wait(8000, function()
    local request = agent_mode.requests()[1]
    if request then
      seen[request.spinner:status()] = true
    end
    return done
  end, 20)
  H.truthy(seen["Renaming a to alpha"], "status shown: " .. vim.inspect(seen))
  agent_mode.dismiss(true)
end)

H.test("an agent that only answers in words has its words shown inline", function()
  local buf = H.buffer({ "local foo = 1" }, "lua")
  fake_agent("foo is **one**.")
  H.eq(nil, H.run_agent("what is foo?", { position = { row = 1, col = 6 } }))
  H.eq({ "local foo = 1" }, H.lines(buf))
  H.contains(table.concat(require("agent_mode.answer").list(buf)[1].lines, "\n"), "foo is **one**.")
  agent_mode.dismiss(true)
end)

H.test("an agent that fails reports its stderr", function()
  H.buffer({ "x" })
  fake_agent("")
  vim.env.AGENT_MODE_FAKE_EXIT = "3"
  local err = H.run_agent("anything", { position = { row = 1, col = 0 } })
  vim.env.AGENT_MODE_FAKE_EXIT = nil
  H.contains(err, "exited with code 3")
end)

H.test("cancel stops a running request", function()
  local buf = H.buffer({ "local foo = 1" }, "lua")
  fake_agent({ actions = { { type = "edit", edits = { { start_line = 1, end_line = 1, text = "nope" } } } } }, 5)
  local done, result = false, nil
  agent_mode.run("anything", {
    position = { row = 1, col = 0 },
    on_done = function(err)
      done, result = true, err
    end,
  })
  vim.wait(200)
  agent_mode.cancel()
  H.truthy(vim.wait(3000, function()
    return done
  end, 20), "cancel did not stop the request")
  H.eq("cancelled", result)
  H.eq({ "local foo = 1" }, H.lines(buf))
end)

-- Delegating to an Axo Session ---------------------------------------------

--- A saved file holding `lines`, open in the current buffer, and agent-mode
--- configured to delegate to the fake axo CLI.
local function axo_session(lines, reply, stop_reason)
  local path = vim.fn.tempname() .. ".js"
  vim.fn.writefile(lines, path)
  vim.cmd("edit " .. path)
  vim.env.AGENT_MODE_FAKE_TRANSCRIPT = vim.fn.tempname()
  vim.fn.writefile({ '{"type":"session","id":"fake"}' }, vim.env.AGENT_MODE_FAKE_TRANSCRIPT)
  vim.env.AGENT_MODE_FAKE_STDIN = stdin_file
  vim.env.AGENT_MODE_FAKE_REPLY = reply or "Renamed message to presenter."
  vim.env.AGENT_MODE_FAKE_STOP = stop_reason
  vim.env.AGENT_MODE_FAKE_EDIT_FILE = path
  agent_mode.setup({ agent = "axo", keymap = false, axo = { cmd = H.root .. "/tests/fake_axo.sh", session = "fake" } })
  return vim.api.nvim_get_current_buf(), path
end

H.test("axo: the session's agent edits the file and the buffer reloads", function()
  local buf = axo_session({ "const message = 1;", "log(message);" })
  vim.env.AGENT_MODE_FAKE_EDIT_CONTENT = "const presenter = 1;\nlog(presenter);"
  -- An unsaved change is written before the agent sees the file.
  vim.api.nvim_buf_set_lines(buf, 1, 2, true, { "console.log(message);" })
  local err = H.run_agent("rename to presenter", { position = { row = 1, col = 7 } })
  H.eq(nil, err)
  H.contains(sent_prompt(), "Instruction: rename to presenter")
  H.contains(sent_prompt(), "File: " .. vim.api.nvim_buf_get_name(buf))
  H.contains(sent_prompt(), "Word under cursor: message")
  H.eq({ "const presenter = 1;", "log(presenter);" }, H.lines(buf))
  H.eq(false, vim.bo[buf].modified)
  H.eq("Renamed message to presenter.", agent_mode.last.stdout)
end)

H.test("axo: the buffer was saved before the prompt went out", function()
  local buf, path = axo_session({ "a" })
  vim.env.AGENT_MODE_FAKE_EDIT_FILE = ""
  vim.api.nvim_buf_set_lines(buf, 0, -1, true, { "unsaved" })
  H.eq(nil, H.run_agent("anything", { position = { row = 1, col = 0 } }))
  H.eq({ "unsaved" }, vim.fn.readfile(path))
end)

H.test("axo: a reply without edits is an answer, shown inline", function()
  local buf = axo_session({ "const message = 1;" }, "It holds the greeting.")
  vim.env.AGENT_MODE_FAKE_EDIT_FILE = ""
  H.eq(nil, H.run_agent("what is message for?", { position = { row = 1, col = 7 } }))
  local shown = require("agent_mode.answer").list(buf)
  H.eq(1, #shown)
  H.contains(shown[1].lines[1], "axo: what is message for?")
  H.contains(table.concat(shown[1].lines, "\n"), "It holds the greeting.")
  H.eq({ "const message = 1;" }, H.lines(buf))
  agent_mode.dismiss(true)
end)

H.test("axo: requests to the session go one at a time", function()
  axo_session({ "a", "b" }, "Answer.")
  vim.env.AGENT_MODE_FAKE_EDIT_FILE = ""
  local done = 0
  for row = 1, 2 do
    agent_mode.run("question " .. row, {
      position = { row = row, col = 0 },
      on_done = function()
        done = done + 1
      end,
    })
  end
  local statuses = vim.tbl_map(function(r)
    return r.spinner:status()
  end, agent_mode.requests())
  H.contains(statuses[2], "queued")
  H.truthy(vim.wait(10000, function()
    return done == 2
  end, 20))
  H.contains(sent_prompt(), "Instruction: question 2")
  agent_mode.dismiss(true)
end)

H.test("axo: an aborted turn is reported and nothing reloads", function()
  local buf = axo_session({ "a" }, "Operation aborted", "aborted")
  vim.env.AGENT_MODE_FAKE_EDIT_FILE = ""
  local err = H.run_agent("anything", { position = { row = 1, col = 0 } })
  H.contains(err, "stopped (aborted)")
  H.eq({ "a" }, H.lines(buf))
end)

H.test("axo: an unnamed buffer is refused", function()
  agent_mode.setup({ agent = "axo", keymap = false })
  H.buffer({ "x" })
  local messages = {}
  local notify = vim.notify
  vim.notify = function(message)
    messages[#messages + 1] = message
  end
  agent_mode.run("anything", { position = { row = 1, col = 0 } })
  vim.notify = notify
  H.contains(messages[1], "save the buffer")
end)

-- With a real language server -------------------------------------------------

local luals = vim.fn.exepath("lua-language-server")
if luals == "" then
  luals = vim.fn.stdpath("data") .. "/mason/bin/lua-language-server"
end

local function lsp_buffer()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/presenter.lua"
  vim.fn.writefile({
    "local function render(view)",
    "  return view.title",
    "end",
    "",
    "local view = { title = 'hi' }",
    "print(render(view))",
  }, path)
  vim.cmd("edit " .. path)
  local buf = vim.api.nvim_get_current_buf()
  local client_id = vim.lsp.start({ name = "lua_ls", cmd = { luals }, root_dir = dir })
  H.truthy(vim.wait(20000, function()
    local client = vim.lsp.get_client_by_id(client_id)
    return client and client.initialized
  end, 50), "lua-language-server did not start")
  -- Give the server a moment to index the file before asking it things.
  vim.wait(1500)
  return buf, client_id
end

if vim.fn.executable(luals) == 1 then
  H.test("lsp_rename renames through the language server", function()
    local buf, client_id = lsp_buffer()
    fake_agent({ actions = { { type = "lsp_rename", new_name = "presenter" } } })
    local err = H.run_agent("rename to presenter", { bufnr = buf, position = { row = 5, col = 6 } }, 20000)
    H.eq(nil, err)
    H.contains(sent_prompt(), "LSP rename: available")
    H.eq({
      "local function render(view)",
      "  return view.title",
      "end",
      "",
      "local presenter = { title = 'hi' }",
      "print(render(presenter))",
    }, H.lines(buf))
    vim.lsp.get_client_by_id(client_id):stop(true)
  end)

  H.test("code_action runs the action the agent picked from the list", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ "print(undefined_thing)" }, dir .. "/globals.lua")
    vim.cmd("edit " .. dir .. "/globals.lua")
    local buf = vim.api.nvim_get_current_buf()
    local client_id = vim.lsp.start({ name = "lua_ls", cmd = { luals }, root_dir = dir })
    H.truthy(vim.wait(20000, function()
      return #vim.diagnostic.get(buf) > 0
    end, 50), "lua-language-server reported no diagnostics")

    -- Find the action's id the way the agent would: by its title in the list.
    local listed
    require("agent_mode.lsp").code_actions(buf, { row = 1, col = 7 }, 3000, function(actions)
      listed = actions
    end)
    H.truthy(vim.wait(4000, function()
      return listed
    end))
    local pick
    for _, entry in ipairs(listed) do
      if entry.title:find("on this line", 1, true) then
        pick = entry.id
      end
    end
    H.truthy(pick, "no 'disable on this line' action offered")

    fake_agent({ actions = { { type = "code_action", id = pick } } })
    H.eq(nil, H.run_agent("silence this warning", { bufnr = buf, position = { row = 1, col = 7 } }, 20000))
    H.contains(sent_prompt(), "Code actions at the cursor:")
    H.eq({ "---@diagnostic disable-next-line: undefined-global", "print(undefined_thing)" }, H.lines(buf))
    vim.lsp.get_client_by_id(client_id):stop(true)
  end)
else
  io.stdout:write("skip lsp tests: lua-language-server not found\n")
end

--- An agent that answers each turn with the next of `replies`, and keeps
--- the prompts it was sent.
H.test("requests share one session and run one at a time", function()
  local buf = H.buffer({ "local a = 1", "local b = 2" }, "lua")
  local calls = {}
  agent_mode.setup({
    keymap = false,
    agent = function(request)
      calls[#calls + 1] = { session = request.session, at = vim.uv.hrtime(), prompt = request.prompt }
      local command = fake_command(request, { actions = { { type = "message", text = "ok" } } }, 0.3)
      command.session_id = request.session.id or "sess-1"
      return command
    end,
  })
  local done = 0
  for row = 1, 2 do
    agent_mode.run("q" .. row, { bufnr = buf, position = { row = row, col = 0 }, on_done = function() done = done + 1 end })
  end
  H.truthy(vim.wait(5000, function() return done == 2 end, 20))
  H.eq({ started = false }, calls[1].session, "the first request starts it")
  H.eq({ id = "sess-1", started = true }, calls[2].session, "the second continues it")
  H.contains(calls[1].prompt, "Requests from Neovim come in brief", "the first carries the intro")
  H.contains(calls[2].prompt, "Neovim request (context_id ", "the second comes in brief")
  H.truthy(not calls[2].prompt:find("Requests from Neovim come in brief", 1, true), "without the intro again")
  H.truthy((calls[2].at - calls[1].at) / 1e6 >= 300, "the second waited for the first")
  H.eq("sess-1", agent_mode.session().id)
  agent_mode.new_session()
  H.eq(nil, agent_mode.session())
  agent_mode.dismiss(true)
end)

H.test(":AgentMode config is a vim.ui.select menu that comes back after each change", function()
  agent_mode.setup({ keymap = false, agent = "pi", model = "m1", thinking = "high" })
  local select, input = vim.ui.select, vim.ui.input
  -- The vim.ui fallbacks, as without snacks.nvim.
  local snacks = package.loaded.snacks
  package.loaded.snacks, package.preload.snacks = nil, function()
    error("hidden for this test")
  end
  -- Each step picks the item whose text starts with the given string, from
  -- the menu with that prompt; then the menu reopens.
  local script = {
    { "agent-mode", "Agent" }, { "Agent", "claude" },
    { "agent-mode", "Model" }, { "Model for claude", "type a model" },
    { "agent-mode", "Thinking" }, { "Thinking", "max" },
    { "agent-mode", "Run Lua" }, { "Let the agent run Lua in Neovim", "off" },
    { "agent-mode", "Session   " },
    { "agent-mode", "Copy as Lua" }, -- copies and closes the menu
  }
  local menus = {}
  vim.ui.select = function(items, opts, on_choice)
    local step = table.remove(script, 1)
    H.eq(step[1], opts.prompt)
    local format = opts.format_item or tostring
    menus[#menus + 1] = vim.tbl_map(format, items)
    for _, item in ipairs(items) do
      if step[2] and vim.startswith(format(item), step[2]) then
        return on_choice(item)
      end
    end
    on_choice(nil)
  end
  vim.ui.input = function(_, on_confirm)
    on_confirm("opus")
  end
  agent_mode.open_config()
  H.truthy(vim.wait(2000, function() return #script == 0 end), "the menu did not come back after each change")
  vim.ui.select, vim.ui.input = select, input
  package.loaded.snacks, package.preload.snacks = snacks, nil
  H.contains(table.concat(menus[1], "\n"), "Agent            pi")
  H.eq("claude", agent_mode.config.agent)
  H.eq("opus", agent_mode.config.model)
  H.eq("max", agent_mode.config.thinking)
  H.eq(false, agent_mode.config.luamode)
  H.eq(false, agent_mode.config.session.enabled)
  H.eq('require("agent_mode").setup({\n  agent = "claude",\n  model = "opus",\n  thinking = "max",\n  luamode = false,\n  session = {\n    enabled = false\n  },\n})', vim.fn.getreg('"'))
end)

H.test("files the agent changed on disk are reloaded, unless they have unsaved changes", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local other, dirty = dir .. "/other.lua", dir .. "/dirty.lua"
  vim.fn.writefile({ "local old = 1" }, other)
  vim.fn.writefile({ "local a = 1" }, dirty)
  vim.cmd("edit " .. vim.fn.fnameescape(other))
  local other_buf = vim.api.nvim_get_current_buf()
  vim.cmd("edit " .. vim.fn.fnameescape(dirty))
  local dirty_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { "local mine = 1" })
  local here = H.buffer({ "x" }, "lua")
  -- The "agent" rewrites both files, then answers.
  local script = string.format(
    "sleep 1.1; echo 'local new = 2' > %s; echo 'local theirs = 2' > %s; echo done",
    other, dirty
  )
  agent_mode.setup({ keymap = false, session = { enabled = false }, agent = function()
    return { argv = { "sh", "-c", script }, stdin = "" }
  end })
  H.eq(nil, H.run_agent("change the other files", { bufnr = here, position = { row = 1, col = 0 } }))
  H.eq({ "local new = 2" }, H.lines(other_buf), "reloaded")
  H.eq({ "local mine = 1" }, H.lines(dirty_buf), "unsaved changes kept")
  agent_mode.dismiss(true)
  vim.cmd("bwipeout! " .. other_buf .. " " .. dirty_buf)
end)

H.test("an answer taller than the window shows what fits and how to read the rest", function()
  local buf = H.buffer({ "local a = 1" }, "lua")
  local long = {}
  for i = 1, 200 do
    long[i] = "line " .. i
  end
  fake_agent({ actions = { { type = "message", text = table.concat(long, "\n\n") } } })
  H.eq(nil, H.run_agent("explain", { position = { row = 1, col = 0 } }))
  local a = require("agent_mode.answer")
  local shown = a.list(buf)[1].lines
  H.truthy(#shown <= vim.api.nvim_win_get_height(0), "fits in the window: " .. #shown)
  H.contains(shown[#shown - 1], "more lines · <CR> on the line to read it all")
  -- <CR> opens all of it, in a window that scrolls.
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  local win = a.enter()
  H.eq(400, vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win)), "title + 399 lines")
  vim.api.nvim_win_close(win, true)
  agent_mode.dismiss(true)
end)

H.test("run_lua returns what the code returned to the agent", function()
  H.buffer({ "local a = 1" }, "lua")
  fake_agent({ actions = {
    { type = "lua", code = "return { line = ctx.row, n = 41 + 1 }" },
    { type = "message", text = "it is 42" },
  } }, 0, { luamode = "allow" })
  H.eq(nil, H.run_agent("what is it?", { position = { row = 1, col = 0 } }))
  H.contains(sent_prompt(), "Neovim: Neovim 0.")
  H.contains(tool_results(), "returned:\n{\n  line = 1,\n  n = 42\n}")
  agent_mode.dismiss(true)
end)

H.test("with luamode = confirm, declining tells the agent; with luamode off, it is not offered", function()
  H.buffer({ "local a = 1" }, "lua")
  local run_lua = require("agent_mode.run_lua")
  local confirm = run_lua.confirm
  run_lua.confirm = function(_, _, on_choice)
    vim.schedule(function() on_choice("skip") end)
  end
  fake_agent({ actions = {
    { type = "lua", code = "vim.g.ran = true" },
    { type = "message", text = "ok" },
  } }, 0, { luamode = "confirm" })
  H.eq(nil, H.run_agent("try", { position = { row = 1, col = 0 } }))
  run_lua.confirm = confirm
  H.eq(nil, vim.g.ran)
  H.contains(tool_results(), "the user declined to run this code")
  agent_mode.dismiss(true)

  local seen
  agent_mode.setup({ keymap = false, luamode = false, agent = function(request)
    seen = request.system_prompt
    return fake_command(request, { actions = { { type = "lua", code = "return 1" } } })
  end })
  H.run_agent("try", { position = { row = 1, col = 0 } })
  H.contains(tool_results(), "ERROR the user does not allow Lua")
  H.truthy(not seen:find("run_lua", 1, true), "Lua offered while off")
end)

H.test("an attached agent takes requests through wait_for_request, instead of a new one", function()
  local buf = H.buffer({ "local a = 1" }, "lua")
  local started = false
  agent_mode.setup({ keymap = false, agent = function()
    started = true
    error("no agent should start while one is attached")
  end })
  local mcp = { command = agent_mode.mcp_server, args = { "--server", vim.v.servername } }
  local exited = false
  vim.system({ "nvim", "--clean", "--headless", "-l", H.root .. "/tests/fake_agent.lua" }, {
    stdin = "",
    env = {
      AGENT_MODE_FAKE_MCP = vim.json.encode(mcp),
      AGENT_MODE_FAKE_RESULTS = results_file,
      AGENT_MODE_FAKE_CALLS = vim.json.encode({
        { name = "wait_for_request", arguments = { timeout_seconds = 20 } },
        { name = "show_answer", arguments = { context_id = "@ID@", text = "a is 1, from the attached agent." } },
        { name = "finish", arguments = { context_id = "@ID@" } },
      }),
    },
  }, function()
    exited = true
  end)
  H.truthy(vim.wait(10000, agent_mode.attached, 20), "the agent attached")
  H.eq(nil, H.run_agent("what is a?", { position = { row = 1, col = 6 } }))
  H.eq(false, started)
  H.contains(table.concat(require("agent_mode.answer").list(buf)[1].lines, "\n"), "from the attached agent")
  -- vim.wait, not :wait(): the agent's calls need Neovim's loop to answer.
  H.truthy(vim.wait(10000, function() return exited end, 20), "the agent finished")
  H.contains(tool_results(), "Instruction: what is a?")
  agent_mode.new_session()
  agent_mode.dismiss(true)
end)

H.test("the agent sees a few lines, asks for more, and can edit outside them", function()
  local lines = {}
  for i = 1, 50 do
    lines[i] = "local v" .. i .. " = " .. i
  end
  local buf = H.buffer(lines, "lua")
  agent_mode.setup({ keymap = false, agent = function(request)
    local command = fake_command(request, { actions = {} })
    command.env.AGENT_MODE_FAKE_CALLS = vim.json.encode({
      { name = "get_context", arguments = { context_id = "@ID@", start_line = 44, end_line = 45 } },
      { name = "edit", arguments = { context_id = "@ID@", edits = { { start_line = 45, end_line = 45, text = "local v45 = 'edited'" } } } },
    })
    return command
  end })
  H.eq(nil, H.run_agent("change v45", { position = { row = 10, col = 0 } }))
  H.contains(sent_prompt(), "Buffer, lines 8-12 of 50")
  H.truthy(not sent_prompt():find("local v20 =", 1, true), "the rest of the buffer is not sent")
  H.contains(tool_results(), "45 | local v45 = 45")
  H.eq("local v45 = 'edited'", H.lines(buf)[45])
end)

H.test("a paired agent (as pi-nvim pairs) takes requests until it goes away", function()
  local buf = H.buffer({ "local a = 1" }, "lua")
  agent_mode.setup({ keymap = false, agent = function()
    error("no agent should start while one is paired")
  end })
  -- One bridge for the whole pairing, as pi-nvim keeps one.
  local replies = {}
  local bridge = vim.system({ agent_mode.mcp_server, "--server", vim.v.servername }, {
    stdin = true,
    stdout = function(_, data)
      for line in (data or ""):gmatch("[^\n]+") do
        local ok, message = pcall(vim.json.decode, line)
        if ok and message.id then
          replies[message.id] = ((message.result or {}).content or {})[1]
        end
      end
    end,
  })
  local function send(id, method, params)
    bridge:write(vim.json.encode({ jsonrpc = "2.0", id = id, method = method, params = params }) .. "\n")
  end
  send(1, "initialize", {})
  send(2, "tools/call", { name = "pair", arguments = { agent = "pi (demo)" } })
  H.truthy(vim.wait(10000, function() return agent_mode.paired() ~= nil end, 20), "paired")
  H.eq("pi (demo)", agent_mode.paired().agent)
  send(3, "tools/call", { name = "wait_for_request", arguments = { timeout_seconds = 30 } })
  local done, err = false, nil
  agent_mode.run("what is a?", { position = { row = 1, col = 6 }, on_done = function(e) done, err = true, e end })
  H.truthy(vim.wait(10000, function() return replies[3] ~= nil end, 20), "the request reached the agent")
  local id = replies[3].text:match("context_id:? (%x+)")
  H.truthy(id, replies[3].text)
  -- The intro came once, with the pairing; the request is brief.
  H.contains(replies[2].text, "Requests from Neovim come in brief")
  H.eq("Neovim request (context_id " .. id .. ")\n[unnamed buffer]:1:7\n1 | local a = 1\n^ what is a?", replies[3].text)
  -- pi answered in words only; pi-nvim finishes with that reply.
  send(4, "tools/call", { name = "finish", arguments = { context_id = id, reply = "a is **1**." } })
  H.truthy(vim.wait(10000, function() return done end, 20), "the request finished")
  H.eq(nil, err)
  H.contains(table.concat(require("agent_mode.answer").list(buf)[1].lines, "\n"), "a is **1**.")
  H.contains(require("agent_mode.answer").list(buf)[1].lines[1], "pi: what is a?", "titled with the paired agent")
  -- pi quits: its bridge goes, and Neovim unpairs.
  bridge:kill(15)
  H.truthy(vim.wait(6000, function() return agent_mode.paired() == nil end, 50), "unpaired when the agent went away")
  agent_mode.dismiss(true)
end)

H.test("unpairing while a paired agent has a queued or active request finishes it instead of hanging", function()
  H.buffer({ "local a = 1" }, "lua")
  agent_mode.setup({ keymap = false, agent = function()
    error("no agent should start while one is paired")
  end })
  local replies = {}
  local bridge = vim.system({ agent_mode.mcp_server, "--server", vim.v.servername }, {
    stdin = true,
    stdout = function(_, data)
      for line in (data or ""):gmatch("[^\n]+") do
        local ok, message = pcall(vim.json.decode, line)
        if ok and message.id then
          replies[message.id] = ((message.result or {}).content or {})[1]
        end
      end
    end,
  })
  local function send(id, method, params)
    bridge:write(vim.json.encode({ jsonrpc = "2.0", id = id, method = method, params = params }) .. "\n")
  end
  send(1, "initialize", {})
  send(2, "tools/call", { name = "pair", arguments = { agent = "pi (demo)" } })
  H.truthy(vim.wait(10000, function() return agent_mode.paired() ~= nil end, 20), "paired")
  send(3, "tools/call", { name = "wait_for_request", arguments = { timeout_seconds = 30 } })
  -- Wait until the waiter is registered, then ask two requests: r1 goes in flight, r2 queues.
  vim.wait(200)
  local done1, err1, done2, err2 = false, nil, false, nil
  agent_mode.run("q1", { position = { row = 1, col = 0 }, on_done = function(e) done1, err1 = true, e end })
  H.truthy(vim.wait(10000, function() return replies[3] ~= nil end, 20), "q1 delivered")
  agent_mode.run("q2", { position = { row = 1, col = 0 }, on_done = function(e) done2, err2 = true, e end })
  -- Unpair over a second bridge while bridge 1 is still open (as pi-nvim /nvim off does).
  local unpair_done = false
  vim.system({ agent_mode.mcp_server, "--server", vim.v.servername }, {
    stdin = vim.json.encode({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} })
      .. "\n"
      .. vim.json.encode({ jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "unpair", arguments = {} } })
      .. "\n",
  }, function()
    unpair_done = true
  end)
  H.truthy(vim.wait(10000, function() return unpair_done and done1 and done2 end, 20), "both requests ended on unpair")
  H.eq(nil, agent_mode.paired())
  H.truthy(err1 and err2, "both ended with an error instead of hanging")
  bridge:kill(15)
end)

--- Build a Spock trace recorder for specs/request_lifecycle.spock (paired_lifecycle).
local function lifecycle_recorder()
  local req_atoms, agent_atoms = { "r1", "r2" }, { "a1", "a2" }
  local req_map, agent_map = {}, {}
  local req_count, agent_count = 0, 0
  local function map_req(id)
    if not id then
      return nil
    end
    if not req_map[id] then
      req_count = req_count + 1
      req_map[id] = req_atoms[req_count]
    end
    return req_map[id]
  end
  local function map_agent(ch)
    if not ch then
      return nil
    end
    if not agent_map[ch] then
      agent_count = agent_count + 1
      agent_map[ch] = agent_atoms[agent_count]
    end
    return agent_map[ch]
  end
  local function opt(v)
    return v and { Some = v } or "None"
  end
  local events = {
    {
      state = {
        session_active = "None",
        paired = "None",
        waiters = {},
        attached_request = "None",
        attached_agent = "None",
      },
    },
  }
  local function on_step(action, raw_args, s)
    local args = {}
    if action == "ask" or action == "start_next_in_session" or action == "finish_session" or action == "cancel" then
      args = { map_req(raw_args[1]) }
    elseif action == "pair" or action == "wait_for_request" or action == "disconnect_paired" then
      args = { map_agent(raw_args[1]) }
    elseif action == "deliver" or action == "finish_paired" then
      args = { map_agent(raw_args[1]), map_req(raw_args[2]) }
    end
    local ws = {}
    for _, ch in ipairs(s.waiters) do
      ws[#ws + 1] = map_agent(ch)
    end
    events[#events + 1] = {
      action = action,
      args = args,
      state = {
        session_active = opt(map_req(s.session_active)),
        paired = opt(map_agent(s.paired)),
        waiters = ws,
        attached_request = opt(map_req(s.attached_request)),
        attached_agent = opt(map_agent(s.attached_agent)),
      },
    }
  end
  return events, on_step
end

H.test("spock trace: paired request lifecycle conforms to specs/request_lifecycle.spock", function()
  if not H.spock_bin() then
    return
  end
  H.buffer({ "local a = 1" }, "lua")
  agent_mode.setup({
    keymap = false,
    agent = function()
      error("no agent should start while one is paired")
    end,
  })
  local events, on_step = lifecycle_recorder()
  agent_mode._set_trace(on_step)

  local replies = {}
  local bridge = vim.system({ agent_mode.mcp_server, "--server", vim.v.servername }, {
    stdin = true,
    stdout = function(_, data)
      for line in (data or ""):gmatch("[^\n]+") do
        local ok, message = pcall(vim.json.decode, line)
        if ok and message.id then
          replies[message.id] = ((message.result or {}).content or {})[1]
        end
      end
    end,
  })
  local function send(id, method, params)
    bridge:write(vim.json.encode({ jsonrpc = "2.0", id = id, method = method, params = params }) .. "\n")
  end

  send(1, "initialize", {})
  send(2, "tools/call", { name = "pair", arguments = { agent = "pi (trace)" } })
  H.truthy(vim.wait(10000, function() return agent_mode.paired() ~= nil end, 20), "paired")
  send(3, "tools/call", { name = "wait_for_request", arguments = { timeout_seconds = 30 } })
  H.truthy(vim.wait(5000, function() return #events >= 3 end, 20), "wait_for_request recorded")

  local done1 = false
  agent_mode.run("first", { position = { row = 1, col = 0 }, on_done = function() done1 = true end })
  H.truthy(vim.wait(10000, function() return replies[3] ~= nil end, 20), "first delivered")
  local id1 = replies[3].text:match("context_id:? (%x+)")
  send(4, "tools/call", { name = "finish", arguments = { context_id = id1, reply = "ok" } })
  H.truthy(vim.wait(10000, function() return done1 end, 20), "first finished")

  send(5, "tools/call", { name = "wait_for_request", arguments = { timeout_seconds = 30 } })
  H.truthy(vim.wait(5000, function() return #events >= 7 end, 20), "second wait recorded")
  local done2 = false
  agent_mode.run("second", { position = { row = 1, col = 0 }, on_done = function() done2 = true end })
  H.truthy(vim.wait(10000, function() return replies[5] ~= nil end, 20), "second delivered")

  local unpair_done = false
  vim.system({ agent_mode.mcp_server, "--server", vim.v.servername }, {
    stdin = vim.json.encode({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} })
      .. "\n"
      .. vim.json.encode({ jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "unpair", arguments = {} } })
      .. "\n",
  }, function()
    unpair_done = true
  end)
  H.truthy(vim.wait(10000, function() return unpair_done and done2 end, 20), "unpair settled second")

  agent_mode._set_trace(nil)
  bridge:kill(15)
  agent_mode.dismiss(true)

  H.check_spock_trace("specs/request_lifecycle.spock", "paired_lifecycle", events, {
    "--require-actions",
    "pair,wait_for_request,ask,deliver,finish_paired,unpair",
    "--max-stutters",
    "0",
  })
end)

H.test("spock trace: serialized session lifecycle conforms to specs/request_lifecycle.spock", function()
  if not H.spock_bin() then
    return
  end
  local buf = H.buffer({ "local a = 1", "local b = 2" }, "lua")
  agent_mode.setup({
    keymap = false,
    session = { enabled = true },
    agent = function(request)
      local command = fake_command(request, { actions = { { type = "message", text = "ok" } } }, 0.2)
      command.session_id = request.session.id or "sess-trace"
      return command
    end,
  })
  local events, on_step = lifecycle_recorder()
  agent_mode._set_trace(on_step)

  local done = 0
  for row = 1, 2 do
    agent_mode.run("q" .. row, {
      bufnr = buf,
      position = { row = row, col = 0 },
      on_done = function()
        done = done + 1
      end,
    })
  end
  H.truthy(vim.wait(10000, function() return done == 2 end, 20), "both session requests finished")
  agent_mode._set_trace(nil)
  agent_mode.new_session()
  agent_mode.dismiss(true)

  H.check_spock_trace("specs/request_lifecycle.spock", "paired_lifecycle", events, {
    "--require-actions",
    "ask,start_next_in_session,finish_session",
    "--max-stutters",
    "0",
  })
end)

H.run()
