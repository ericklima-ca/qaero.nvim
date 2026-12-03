-- Pure-Lua newline-delimited JSON-RPC frame assembler for Neovim jobstart stdout chunks.
local Framer = {}
Framer.__index = Framer

function Framer.new()
  return setmetatable({
    partial = "",
  }, Framer)
end

---Feed a Neovim jobstart `on_stdout` chunk array (`string[]`) and return complete trimmed lines.
---In Neovim jobstart:
---  - `chunks[1]` appends to the previous unfinished line.
---  - `chunks[2..#chunks-1]` are complete lines.
---  - `chunks[#chunks]` starts a new unfinished line (empty string when chunk ended with '\n').
---@param chunks string[]
---@return string[]
function Framer:push_chunks(chunks)
  if type(chunks) ~= "table" or #chunks == 0 then
    return {}
  end

  local lines = {}
  if #chunks == 1 then
    self.partial = self.partial .. chunks[1]
    return lines
  end

  local first = self.partial .. chunks[1]
  first = first:gsub("\r$", "")
  if first ~= "" then
    lines[#lines + 1] = first
  end

  for i = 2, #chunks - 1 do
    local line = chunks[i]:gsub("\r$", "")
    if line ~= "" then
      lines[#lines + 1] = line
    end
  end

  self.partial = chunks[#chunks] or ""
  return lines
end

---Flush any remaining buffered partial line (e.g., on EOF).
---@return string|nil
function Framer:flush()
  local rem = self.partial:gsub("\r$", "")
  self.partial = ""
  if rem == "" then
    return nil
  end
  return rem
end

return Framer
