-- Optional Snacks.nvim picker adapter for qaero.nvim (zero hard dependency).
local M = {}

function M.is_available()
  if type(_G.Snacks) == "table" and type(_G.Snacks.picker) == "table" and type(_G.Snacks.picker.select) == "function" then
    return true
  end
  local ok, snacks = pcall(require, "snacks")
  return ok and type(snacks) == "table" and type(snacks.picker) == "table" and type(snacks.picker.select) == "function"
end

function M.select(items, opts, on_choice)
  local snacks = _G.Snacks or require("snacks")
  local fmt_item = opts.format_item or function(it)
    return type(it) == "table" and tostring(it.label or it.title or it.name or "") or tostring(it)
  end
  local fmt_meta = opts.format_meta or function(it)
    return type(it) == "table" and tostring(it.meta or it.keymap or "") or ""
  end
  local fmt_cat = opts.format_category or function(it)
    return type(it) == "table" and tostring(it.category or "") or ""
  end

  snacks.picker.select(items, {
    prompt = opts.title or opts.prompt or "Qaero",
    snacks = {
      layout = { layout = { zindex = 80 } },
      win = {
        input = { zindex = 81 },
        list = { zindex = 80 },
      },
    },
    format_item = function(it)
      local cat = fmt_cat(it)
      local lbl = fmt_item(it)
      local meta = fmt_meta(it)
      local left = (cat ~= "") and (string.format("[%s] %s", cat, lbl)) or lbl
      return (meta ~= "") and (left .. "  (" .. meta .. ")") or left
    end,
  }, function(choice)
    if on_choice then
      on_choice(choice)
    end
  end)
end

return M
