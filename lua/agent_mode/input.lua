-- The instruction prompt, right below the cursor so you type next to the
-- code you are asking about. It is snacks.nvim's input (Snacks.input), made
-- multiline: <C-j> or <S-CR> starts a new line and the box grows with it,
-- <CR> sends. Moving to another window leaves it open with what you typed,
-- <Up> on the first line and <Down> on the last go through what you asked
-- before (cancelled prompts included), and asking again while one is open
-- goes back to it.

local M = {}

--- The box grows with what you type, up to this many rows.
local MAX_HEIGHT = 10

vim.api.nvim_set_hl(0, "AgentModeInput", { link = "SnacksInputNormal", default = true })
vim.api.nvim_set_hl(0, "AgentModeInputBorder", { link = "SnacksInputBorder", default = true })
vim.api.nvim_set_hl(0, "AgentModeInputTitle", { link = "SnacksInputTitle", default = true })

--- What agent-mode uses of the window Snacks.input returns.
--- @class agent_mode.SnacksWin
--- @field win integer
--- @field valid fun(self: agent_mode.SnacksWin): boolean
--- @field focus fun(self: agent_mode.SnacksWin)
--- @field buf integer

--- @type agent_mode.SnacksWin|nil
local open_win = nil

--- The prompt that is open, if any.
--- @return integer|nil
function M.win()
  if open_win and open_win:valid() then
    return open_win.win
  end
  return nil
end

local function set_text(self, text)
  local lines = vim.split(text or "", "\n", { plain = true })
  vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, lines)
  vim.api.nvim_win_set_cursor(self.win, { #lines, #lines[#lines] })
end

--- On the first (last) line, the entry before (after); else move a line.
local function make_browser(history, step)
  return function(self)
    local row, col = unpack(vim.api.nvim_win_get_cursor(self.win))
    local count = vim.api.nvim_buf_line_count(self.buf)
    if (step < 0 and row > 1) or (step > 0 and row < count) then
      local line = vim.api.nvim_buf_get_lines(self.buf, row + step - 1, row + step, false)[1] or ""
      return vim.api.nvim_win_set_cursor(self.win, { row + step, math.min(col, #line) })
    end
    set_text(self, (step < 0 and history:prev() or history:next()) or "")
  end
end

--- Rows the text takes in the box, wrapped lines included.
local function measure_height(buf, width)
  local rows = 0
  local text_width = math.max(width - 2, 1)
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    rows = rows + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / text_width))
  end
  return math.max(1, math.min(rows, MAX_HEIGHT))
end

local function attach_auto_resize(win, height)
  local function resize()
    if win:valid() then
      local rows = height(win)
      vim.api.nvim_win_set_height(win.win, rows)
      -- Growing keeps the old top line; when all of it fits, show it all.
      if rows < MAX_HEIGHT then
        vim.api.nvim_win_call(win.win, function()
          vim.fn.winrestview({ topline = 1 })
        end)
      end
    end
  end
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = win.buf, callback = resize })
  return resize
end

local function restore_cursor_after_close(origin, origin_cursor)
  -- Leaving insert mode lands after the window switch and would move the
  -- cursor one column left; put it back where it was.
  vim.schedule(function()
    if vim.api.nvim_win_is_valid(origin) and vim.api.nvim_get_current_win() == origin then
      pcall(vim.api.nvim_win_set_cursor, origin, origin_cursor)
    end
  end)
end

--- Open the prompt below the cursor of the current window. Calls
--- `on_submit(text)` with what was typed on <CR>, or nothing when cancelled
--- (<Esc> in normal mode, q, or <C-c>). When a prompt is already open, go
--- back to it instead.
--- @param opts { title: string, width: integer|nil }
--- @param on_submit fun(text: string|nil)
--- @return integer win
function M.open(opts, on_submit)
  local existing = M.win()
  if existing and open_win then
    open_win:focus()
    vim.cmd("startinsert!")
    return existing
  end
  local available = vim.api.nvim_win_get_width(0) - vim.fn.wincol() - 2
  local width = math.max(math.min(opts.width or 72, available), 30)
  local origin = vim.api.nvim_get_current_win()
  local origin_cursor = vim.api.nvim_win_get_cursor(origin)
  -- Snacks keeps the history for "input" in one store; this is a cursor of
  -- our own into it, since its <Up>/<Down> put an entry on a single line.
  local history = require("snacks.picker.util.history").new("input", {
    filter = function(value)
      return value ~= ""
    end,
  })
  local function height(self)
    return measure_height(self.buf, width)
  end
  -- An expression mapping's keys are not remapped: "<CR>" breaks the line
  -- instead of sending.
  local resize
  local function newline()
    vim.schedule(function()
      if resize then
        resize()
      end
    end)
    return "<CR>"
  end
  open_win = require("snacks").input({
    prompt = opts.title,
    icon = "",
    expand = false,
    win = {
      relative = "cursor",
      row = 1,
      col = 0,
      width = width,
      height = height,
      title_pos = "left",
      -- A plain buffer, not a prompt buffer: those hold one line.
      bo = { buftype = "nofile" },
      wo = {
        winhighlight = "NormalFloat:AgentModeInput,FloatBorder:AgentModeInputBorder,FloatTitle:AgentModeInputTitle",
        wrap = true,
      },
      keys = {
        i_newline = { "<C-j>", newline, mode = "i", expr = true },
        i_shift_cr = { "<S-CR>", newline, mode = "i", expr = true },
        i_up = { "<Up>", make_browser(history, -1), mode = { "i", "n" } },
        i_down = { "<Down>", make_browser(history, 1), mode = { "i", "n" } },
      },
    },
  }, function(text)
    open_win = nil
    restore_cursor_after_close(origin, origin_cursor)
    on_submit(text)
  end)
  -- The box follows the text: taller for each line, back down when deleted.
  -- (TextChangedI waits for typeahead; a new line resizes it at once.)
  resize = attach_auto_resize(open_win, height)
  -- Snacks starts insert mode a moment later; start it now, so keys typed
  -- right after the mapping (typeahead) land in the prompt.
  if vim.api.nvim_get_current_win() == open_win.win then
    vim.cmd("startinsert!")
  end
  return open_win.win
end

return M
