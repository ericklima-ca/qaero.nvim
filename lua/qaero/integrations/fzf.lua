-- Optional fzf-lua picker adapter for qaero.nvim (zero hard dependency).
local M = {}

function M.is_available()
  local ok, fzf = pcall(require, "fzf-lua")
  return ok and type(fzf) == "table" and type(fzf.fzf_exec) == "function"
end

function M.select(items, opts, on_choice)
  local fzf = require("fzf-lua")
  local fmt_item = opts.format_item or function(it)
    return type(it) == "table" and tostring(it.label or it.title or it.name or "") or tostring(it)
  end
  local fmt_meta = opts.format_meta or function(it)
    return type(it) == "table" and tostring(it.meta or it.keymap or "") or ""
  end
  local fmt_cat = opts.format_category or function(it)
    return type(it) == "table" and tostring(it.category or "") or ""
  end

  local display_lines = {}
  local lookup = {}
  for idx, it in ipairs(items or {}) do
    local cat = fmt_cat(it)
    local lbl = fmt_item(it)
    local meta = fmt_meta(it)
    local line = string.format("%d\t%s%s%s", idx, cat ~= "" and ("[" .. cat .. "] ") or "", lbl, meta ~= "" and ("  (" .. meta .. ")") or "")
    display_lines[#display_lines + 1] = line
    lookup[line] = it
  end

  fzf.fzf_exec(display_lines, {
    prompt = (opts.title or opts.prompt or "Qaero") .. "> ",
    winopts = { zindex = 80 },
    fzf_opts = { ["--delimiter"] = "\t", ["--with-nth"] = "2.." },
    actions = {
      ["default"] = function(selected)
        local chosen = selected and selected[1] and lookup[selected[1]] or nil
        if on_choice then
          on_choice(chosen)
        end
      end,
    },
  })
end

return M
