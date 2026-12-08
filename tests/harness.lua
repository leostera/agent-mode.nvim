-- A tiny test harness: `test(name, fn)` registers a test, `run()` runs them
-- all and exits nonzero on failure. Run with `nvim --headless -l <file>`.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
for _, dep in ipairs({ vim.env.AGENT_MODE_SNACKS }) do
  if dep then
    vim.opt.rtp:append(dep)
  end
end
vim.cmd("runtime plugin/agent_mode.lua")

local H = { root = root }

vim.notify = function(message)
  io.stdout:write("     " .. message .. "\n")
end
local tests = {}

function H.test(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

function H.eq(expected, actual, message)
  if not vim.deep_equal(expected, actual) then
    error(
      string.format("%s\nexpected: %s\nactual:   %s", message or "not equal", vim.inspect(expected), vim.inspect(actual)),
      2
    )
  end
end

function H.truthy(value, message)
  if not value then
    error(message or "expected a truthy value", 2)
  end
end

function H.contains(haystack, needle, message)
  if not (haystack or ""):find(needle, 1, true) then
    error(string.format("%s\n%q not found in:\n%s", message or "missing text", needle, haystack), 2)
  end
end

--- A scratch buffer holding `lines`, made current.
function H.buffer(lines, filetype)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, true, lines)
  if filetype then
    vim.bo[buf].filetype = filetype
  end
  vim.api.nvim_set_current_buf(buf)
  return buf
end

--- Type each group of keys as a user would, letting Neovim run what it
--- scheduled in between. Each group ends in normal mode (feedkeys "x").
function H.type(...)
  for _, keys in ipairs({ ... }) do
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
    vim.wait(20)
  end
end

function H.lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, true)
end

--- Run agent_mode.run and wait for it to finish. Returns the error, if any.
function H.run_agent(instruction, opts, timeout_ms)
  local done, result = false, nil
  opts = vim.tbl_extend("force", opts or {}, {
    on_done = function(err)
      done, result = true, err
    end,
  })
  require("agent_mode").run(instruction, opts)
  H.truthy(vim.wait(timeout_ms or 10000, function()
    return done
  end, 20), "agent request did not finish in time")
  return result
end

--- Path to the spock binary if installed, or nil.
function H.spock_bin()
  if vim.fn.executable("spock") == 1 then
    return "spock"
  end
  local local_bin = vim.fn.expand("~/.local/bin/spock")
  if vim.fn.executable(local_bin) == 1 then
    return local_bin
  end
  return nil
end

--- Pipe a JSONL trace into `spock trace` and fail the test if the run does
--- not conform to `spec` / `model` (or fails coverage gates in `extra_args`).
function H.check_spock_trace(spec, model, events, extra_args)
  local spock = H.spock_bin()
  H.truthy(spock, "spock binary is required for trace conformance tests")
  local lines = {}
  for _, ev in ipairs(events) do
    lines[#lines + 1] = vim.json.encode(ev)
  end
  local argv = { spock, "trace", root .. "/" .. spec, "-", "--model", model }
  vim.list_extend(argv, extra_args or {})
  local res = vim.system(argv, { stdin = table.concat(lines, "\n") .. "\n", text = true }):wait()
  H.eq(
    0,
    res.code,
    string.format("spock trace failed (exit %d):\n%s\n%s", res.code, res.stdout or "", res.stderr or "")
  )
end

function H.run()
  local failed = 0
  for _, t in ipairs(tests) do
    local ok, err = xpcall(t.fn, debug.traceback)
    if ok then
      io.stdout:write("ok   " .. t.name .. "\n")
    else
      failed = failed + 1
      io.stdout:write("FAIL " .. t.name .. "\n" .. err .. "\n")
    end
  end
  io.stdout:write(string.format("\n%d passed, %d failed\n", #tests - failed, failed))
  os.exit(failed == 0 and 0 or 1)
end

return H
