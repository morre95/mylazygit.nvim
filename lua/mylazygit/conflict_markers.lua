-- One marker grammar serves loaded previews and the write/stage boundary.
local M = {}
function M.parse(content, marker_size)
  if content:find("\0", 1, true) then
    return nil, "Binary conflict is unsupported; resolve externally and stage explicitly. File remains unresolved"
  end

  local lines = vim.split(content, "\n", { plain = true })
  lines[1] = lines[1]:gsub("^\239\187\191", "")
  local conflicts, chunks = {}, {}
  local current, section
  -- Git writes every marker at exactly the configured width, so a line that merely resembles
  -- one is content: a heading underlined with "=====", a ">>> " prompt, a "<<" operator.
  local function marker(line)
    local text = line:gsub("\r$", "")
    local kind = text:sub(1, 1)
    if kind ~= "<" and kind ~= "|" and kind ~= "=" and kind ~= ">" then return end
    local run, label = text:match("^(" .. kind .. "+)(.*)$")
    if #run ~= marker_size then
      -- The exception is "|" inside a conflict: read as content, a damaged ancestor marker
      -- would pass the base text off as part of our side. One or two characters remain
      -- ordinary operators while markers are wider.
      if not current or kind ~= "|" or #run < math.min(3, math.max(1, marker_size - 1)) then return end
    elseif kind == "=" and not current then
      -- Outside a conflict there is nothing to separate: this is an underline or a rule.
      return
    end
    return kind, #run, vim.trim(label), label == "" or label:match("^%s") ~= nil
  end
  local function malformed(i)
    return nil, "Malformed conflict markers at line " .. i .. "; file remains unresolved"
  end
  for i, line in ipairs(lines) do
    local kind, width, label, valid_label = marker(line)
    if kind then
      if not valid_label or width ~= marker_size then return malformed(i) end
      if not current then
        if kind ~= "<" then return malformed(i) end
        current = { ours = {}, ancestor = {}, theirs = {}, raw = {}, resolved = false, ours_label = label }
        section = "ours"
      else
        if kind == "|" and section == "ours" then
          section = "ancestor"
          current.ancestor_label = label
        elseif kind == "=" and (section == "ours" or section == "ancestor") and label == "" then
          section = "theirs"
        elseif kind == ">" and section == "theirs" then
          current.theirs_label = label
          table.insert(current.raw, line)
          table.insert(conflicts, current)
          table.insert(chunks, { type = "conflict", index = #conflicts })
          current, section = nil, nil
        else
          return malformed(i)
        end
      end
      if current then table.insert(current.raw, line) end
    elseif current then
      table.insert(current[section], line)
      table.insert(current.raw, line)
    elseif #chunks > 0 and chunks[#chunks].type == "text" then
      table.insert(chunks[#chunks].lines, line)
    else
      table.insert(chunks, { type = "text", lines = { line } })
    end
  end
  if current then return malformed(#lines) end

  return conflicts, chunks
end
return M
