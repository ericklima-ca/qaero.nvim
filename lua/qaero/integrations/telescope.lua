-- Optional Telescope.nvim picker adapter for qaero.nvim (zero hard dependency).
local M = {}

function M.is_available()
  local ok = pcall(require, "telescope.pickers")
  return ok
end

function M.select(items, opts, on_choice)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local fmt_item = opts.format_item or function(it)
    return type(it) == "table" and tostring(it.label or it.title or it.name or "") or tostring(it)
  end
  local fmt_meta = opts.format_meta or function(it)
    return type(it) == "table" and tostring(it.meta or it.keymap or "") or ""
  end
  local fmt_cat = opts.format_category or function(it)
    return type(it) == "table" and tostring(it.category or "") or ""
  end

  pickers.new({}, {
    prompt_title = opts.title or opts.prompt or "Qaero",
    finder = finders.new_table({
      results = items,
      entry_maker = function(it)
        local cat = fmt_cat(it)
        local lbl = fmt_item(it)
        local meta = fmt_meta(it)
        local display = (cat ~= "") and (string.format("%-11s %s", "[" .. cat .. "]", lbl)) or lbl
        if meta ~= "" then
          display = display .. "  · " .. meta
        end
        return {
          value = it,
          display = display,
          ordinal = cat .. " " .. lbl .. " " .. meta,
        }
      end,
    }),
    sorter = conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr)
      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if on_choice then
          on_choice(sel and sel.value or nil)
        end
      end)
      return true
    end,
  }):find()
end

return M
