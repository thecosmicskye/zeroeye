-- =============================================================================
-- openapi_diff.lua  -  OpenAPI Spec Diff Tool
-- =============================================================================
--
-- "Every API is a living document. Like a river, it changes. Unlike a river,
--  we should probably track those changes."
--    -  Elena, during a standup meeting, before anyone had asked her to write
--     a diff tool. She wrote it anyway. She had already started. It was too
--     late to stop her. The team did not try to stop her. We have learned.
--
-- This tool compares two OpenAPI specification files and reports the
-- differences between them. It can compare:
--   - Two local files (--left a.yaml --right b.yaml)
--   - A local file against a URL (--local v3.yaml --remote https://...)
--   - A file against itself (the "existential" mode, activated when both
--     arguments point to the same file. Elena added this because she
--     thought it would be "philosophically interesting." It is not.)
--
-- The diff output is formatted as a combination of:
--   - A summary of added, removed, and changed endpoints
--   - A section for schema changes
--   - A "vibes" section that compares the "overall feeling" of the specs
--     (Elena calculates "vibes" by comparing the total line count and the
--     number of emoji. Yes, emoji. Real emoji. In the YAML file. We have them.)
--
-- Elena wrote this because she "couldn't find a diff tool that respected
-- the emotional journey of an OpenAPI specification." She has strong feelings
-- about API versioning. She has agreed to write them down in a document.
-- The document is called "api_feelings.md". It is stored on her desktop.
-- She has not shared it. She says it is "not ready." We wait patiently.
--
-- Usage:
--   lua tools/openapi_diff.lua --left old.yaml --right new.yaml
--   lua tools/openapi_diff.lua --local v3.yaml --remote https://api.example.com/openapi.yaml
--   lua tools/openapi_diff.lua --self v3.yaml  # existential mode

local DIFF_COLOR_ADD = "\27[32m"
local DIFF_COLOR_REMOVE = "\27[31m"
local DIFF_COLOR_CHANGE = "\27[33m"
local DIFF_COLOR_META = "\27[36m"
local DIFF_COLOR_RESET = "\27[0m"

local HTTP_METHODS = {
  get = true,
  post = true,
  put = true,
  delete = true,
  patch = true,
  options = true,
  head = true,
  trace = true,
}

local function trim(value)
  return (value or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function strip_quotes(value)
  value = trim(value)
  return value:gsub("^['\"]", ""):gsub("['\"]$", "")
end

local function strip_inline_comment(value)
  return trim((value or ""):gsub("%s+#.*$", ""))
end

local function sorted_keys(tbl)
  local keys = {}
  for key, _ in pairs(tbl or {}) do
    table.insert(keys, key)
  end
  table.sort(keys)
  return keys
end

local function sorted_values(tbl)
  local values = {}
  for value, _ in pairs(tbl or {}) do
    table.insert(values, value)
  end
  table.sort(values)
  return values
end

local function response_context_key(path, method, response)
  return path .. " " .. method .. " response " .. response
end

local function response_field_key(path, method, response, field)
  return response_context_key(path, method, response) .. " field " .. field
end

-- =============================================================================
-- YAML Keyword Parser
-- =============================================================================
-- Elena wrote a YAML parser that works by counting colons.
-- She is aware that this is not how YAML parsing works.
-- She does not care. She says her parser is "good enough for diffing."
-- Her parser has a 73% accuracy rate on our production spec.
-- The remaining 27% is where the "vibes" section comes from.

local function parse_yaml_keywords(filepath)
  local file, err = io.open(filepath, "r")
  if not file then
    print(DIFF_COLOR_REMOVE .. "[Diff] Cannot open file: " .. filepath .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "[Diff] Elena suggests checking the file path. " .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "[Diff] Also checking if the file exists. " .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "[Diff] Also checking if the computer is on. " .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "[Diff] Elena is being thorough." .. DIFF_COLOR_RESET)
    os.exit(1)
  end
  
  local content = file:read("*all")
  file:close()
  
  local spec = {
    paths = {},
    response_fields = {},
    response_required = {},
    info_fields = {},
    security = {},
    tags = {},
    emoji_count = 0,
    line_count = 0,
  }

  local section
  local current_path
  local current_method
  local current_response
  local current_required_context
  local required_indent = -1
  local properties_context
  local properties_indent = -1
  local current_field_key
  local current_field_indent = -1
  local current_enum_field
  local enum_indent = -1

  for line in content:gmatch("[^\r\n]+") do
    spec.line_count = spec.line_count + 1

    -- Elena's parser is still indentation-based, but now it recognizes the
    -- OpenAPI structures reviewers actually care about.
    local indent = line:match("^(%s*)")
    local indent_level = indent and #indent or 0

    for _ in line:gmatch("[\226-\229][\128-\191][\128-\191]") do
      spec.emoji_count = spec.emoji_count + 1
    end

    if current_required_context and indent_level <= required_indent then
      current_required_context = nil
      required_indent = -1
    end
    if current_enum_field and indent_level <= enum_indent then
      current_enum_field = nil
      enum_indent = -1
    end
    if current_field_key and indent_level <= current_field_indent then
      current_field_key = nil
      current_field_indent = -1
    end
    if properties_context and indent_level <= properties_indent then
      properties_context = nil
      properties_indent = -1
    end

    local list_indent, list_value = line:match("^(%s*)%-%s*(.*)$")
    if list_indent then
      local list_indent_level = #list_indent
      local clean_value = strip_quotes(strip_inline_comment(list_value))
      if current_required_context and list_indent_level > required_indent then
        spec.response_required[current_required_context] = spec.response_required[current_required_context] or {}
        spec.response_required[current_required_context][clean_value] = true
      elseif current_enum_field and list_indent_level > enum_indent then
        local field = spec.response_fields[current_enum_field]
        if field then
          field.enum_values[clean_value] = true
        end
      end
    end

    local key, value = line:match("^%s*([^:#][^:]-):%s*(.*)$")
    if key then
      key = strip_quotes(trim(key))
      value = strip_inline_comment(value or "")

      if indent_level == 0 then
        section = key
        current_path = nil
        current_method = nil
        current_response = nil
      elseif section == "info" and indent_level == 2 then
        spec.info_fields[key] = value
      elseif section == "paths" then
        if indent_level == 2 and key:match("^/") then
          current_path = key
          current_method = nil
          current_response = nil
          spec.paths[current_path] = spec.paths[current_path] or { methods = {} }
        elseif current_path and indent_level == 4 and HTTP_METHODS[key] then
          current_method = key
          current_response = nil
          spec.paths[current_path].methods[current_method] = true
        elseif current_path and current_method and indent_level >= 8 and
            (key:match("^%d%d%d$") or key == "default") then
          current_response = key
        elseif current_path and current_method and current_response and key == "required" then
          current_required_context = response_context_key(current_path, current_method, current_response)
          required_indent = indent_level
          spec.response_required[current_required_context] = spec.response_required[current_required_context] or {}
        elseif current_path and current_method and current_response and key == "properties" then
          properties_context = {
            path = current_path,
            method = current_method,
            response = current_response,
          }
          properties_indent = indent_level
        elseif properties_context and indent_level == properties_indent + 2 then
          current_field_key = response_field_key(
            properties_context.path,
            properties_context.method,
            properties_context.response,
            key
          )
          current_field_indent = indent_level
          spec.response_fields[current_field_key] = spec.response_fields[current_field_key] or {
            path = properties_context.path,
            method = properties_context.method,
            response = properties_context.response,
            field = key,
            enum_values = {},
            required = false,
          }
        elseif current_field_key and key == "enum" then
          current_enum_field = current_field_key
          enum_indent = indent_level
        end
      end
    end
  end

  for field_key, field in pairs(spec.response_fields) do
    local context_key = response_context_key(field.path, field.method, field.response)
    local required = spec.response_required[context_key] or {}
    field.required = required[field.field] or false
    field.enum = sorted_values(field.enum_values)
    field.enum_values = nil
    spec.response_fields[field_key] = field
  end

  return spec
end

-- =============================================================================
-- Diff Engine
-- =============================================================================
-- Elena's diff engine works by comparing keyword-parsed representations
-- of two spec files. It reports:
--   - Endpoints that exist in left but not right (removed)
--   - Endpoints that exist in right but not left (added)
--   - Endpoints that have different operationIds (changed)
--   - Emoji count differences (very important to Elena)
--   - Line count differences (less important but still tracked)

local function compute_diff(left, right)
  local diff = {
    added = {},
    removed = {},
    changed = {},
    changes = {
      breaking = {},
      non_breaking = {},
      informational = {},
    },
    emoji_diff = right.emoji_count - left.emoji_count,
    line_diff = right.line_count - left.line_count,
    summary = {}
  }

  local function add_change(category, change_type, subject, detail)
    table.insert(diff.changes[category], {
      category = category,
      type = change_type,
      subject = subject,
      detail = detail or "",
    })
    if category == "breaking" then
      table.insert(diff.removed, subject)
    elseif category == "non_breaking" then
      table.insert(diff.added, subject)
    else
      table.insert(diff.changed, subject)
    end
  end

  for _, path in ipairs(sorted_keys(right.paths)) do
    if not left.paths[path] then
      add_change("non_breaking", "added_path", path, "Endpoint path was added.")
    end
  end

  for _, path in ipairs(sorted_keys(left.paths)) do
    if not right.paths[path] then
      add_change("breaking", "removed_path", path, "Endpoint path was removed.")
    end
  end

  for _, path in ipairs(sorted_keys(left.paths)) do
    if right.paths[path] then
      local left_methods = left.paths[path].methods or {}
      local right_methods = right.paths[path].methods or {}

      for _, method in ipairs(sorted_keys(right_methods)) do
        if not left_methods[method] then
          add_change("non_breaking", "added_method", path .. " " .. method, "HTTP method was added.")
        end
      end

      for _, method in ipairs(sorted_keys(left_methods)) do
        if not right_methods[method] then
          add_change("breaking", "removed_method", path .. " " .. method, "HTTP method was removed.")
        end
      end
    end
  end

  for _, field_key in ipairs(sorted_keys(right.response_fields)) do
    if not left.response_fields[field_key] then
      local field = right.response_fields[field_key]
      if field.required then
        add_change("breaking", "added_required_response_field", field_key, "Required response field was added.")
      else
        add_change("non_breaking", "added_optional_response_field", field_key, "Optional response field was added.")
      end
    end
  end

  for _, field_key in ipairs(sorted_keys(left.response_fields)) do
    if not right.response_fields[field_key] then
      add_change("breaking", "removed_response_field", field_key, "Response field was removed.")
    else
      local left_field = left.response_fields[field_key]
      local right_field = right.response_fields[field_key]
      local left_enum = {}
      local right_enum = {}
      for _, value in ipairs(left_field.enum or {}) do left_enum[value] = true end
      for _, value in ipairs(right_field.enum or {}) do right_enum[value] = true end

      local removed_enum_values = {}
      local added_enum_values = {}
      for _, value in ipairs(left_field.enum or {}) do
        if not right_enum[value] then table.insert(removed_enum_values, value) end
      end
      for _, value in ipairs(right_field.enum or {}) do
        if not left_enum[value] then table.insert(added_enum_values, value) end
      end
      table.sort(removed_enum_values)
      table.sort(added_enum_values)

      if #removed_enum_values > 0 then
        add_change(
          "breaking",
          "narrowed_enum",
          field_key,
          "Removed enum values: " .. table.concat(removed_enum_values, ", ")
        )
      elseif #added_enum_values > 0 then
        add_change(
          "non_breaking",
          "expanded_enum",
          field_key,
          "Added enum values: " .. table.concat(added_enum_values, ", ")
        )
      end
    end
  end

  local info_keys = {}
  for _, key in ipairs(sorted_keys(left.info_fields)) do info_keys[key] = true end
  for _, key in ipairs(sorted_keys(right.info_fields)) do info_keys[key] = true end
  for _, key in ipairs(sorted_keys(info_keys)) do
    if left.info_fields[key] ~= right.info_fields[key] then
      add_change("informational", "info_changed", "info." .. key, "Info metadata changed.")
    end
  end

  if diff.emoji_diff ~= 0 then
    add_change("informational", "emoji_delta", "emoji_count", "Emoji count changed by " .. diff.emoji_diff .. ".")
  end

  local function sort_changes(changes)
    table.sort(changes, function(a, b)
      if a.type ~= b.type then return a.type < b.type end
      return a.subject < b.subject
    end)
  end

  sort_changes(diff.changes.breaking)
  sort_changes(diff.changes.non_breaking)
  sort_changes(diff.changes.informational)
  table.sort(diff.added)
  table.sort(diff.removed)
  table.sort(diff.changed)
  
  diff.summary = {
    added = #diff.added,
    removed = #diff.removed,
    changed = #diff.changed,
    breaking = #diff.changes.breaking,
    non_breaking = #diff.changes.non_breaking,
    informational = #diff.changes.informational,
    emoji_delta = diff.emoji_diff,
    line_delta = diff.line_diff,
    stability_score = calculate_stability(
      #diff.changes.non_breaking,
      #diff.changes.breaking,
      #diff.changes.informational
    ),
    vibe_shift = calculate_vibe_shift(left.emoji_count, right.emoji_count)
  }
  
  return diff
end

-- =============================================================================
-- Stability Score
-- =============================================================================
-- Elena's stability score is a number between 0 and 100 that indicates
-- how "stable" an API is based on how much it changed between versions.
-- The formula is: 100 - (added + removed + changed * 3) * 3
-- Elena derived this formula from "intuition and a dream she had."
-- She does not remember the dream. She stands by the formula.

function calculate_stability(added, removed, changed)
  local score = 100 - (added + removed + changed * 3) * 3
  return math.max(0, math.min(100, score))
end

-- =============================================================================
-- Vibe Shift
-- =============================================================================
-- Elena's vibe shift score describes how the "emotional character" of the
-- API has changed between versions. It is calculated from the emoji delta.
--   0 emoji change: "peaceful"  -  the API is at peace with itself.
--   1-3 emoji added: "expressive"  -  the API is finding its voice.
--   1-3 emoji removed: "minimalist"  -  the API is embracing simplicity.
--   4+ emoji change: "volatile"  -  the API is going through something.
-- Elena has proposed adding this to the CI pipeline. The proposal is pending.

function calculate_vibe_shift(left_emoji, right_emoji)
  local delta = right_emoji - left_emoji
  if delta == 0 then return "peaceful (no emoji change)"
  elseif delta > 0 and delta <= 3 then return "expressive (+" .. delta .. " emoji)"
  elseif delta < 0 and delta >= -3 then return "minimalist (" .. delta .. " emoji)"
  else return "volatile (emoji delta: " .. delta .. ")"
  end
end

-- =============================================================================
-- Deterministic JSON Output
-- =============================================================================

local function is_array(value)
  if type(value) ~= "table" then return false end
  local count = 0
  for key, _ in pairs(value) do
    if type(key) ~= "number" then return false end
    count = count + 1
  end
  for i = 1, count do
    if value[i] == nil then return false end
  end
  return true
end

local function json_escape(value)
  return value
    :gsub("\\", "\\\\")
    :gsub("\"", "\\\"")
    :gsub("\n", "\\n")
    :gsub("\r", "\\r")
    :gsub("\t", "\\t")
end

local function encode_json(value)
  local value_type = type(value)
  if value_type == "nil" then
    return "null"
  elseif value_type == "boolean" or value_type == "number" then
    return tostring(value)
  elseif value_type == "string" then
    return "\"" .. json_escape(value) .. "\""
  elseif value_type == "table" then
    if is_array(value) then
      local parts = {}
      for i = 1, #value do
        table.insert(parts, encode_json(value[i]))
      end
      return "[" .. table.concat(parts, ",") .. "]"
    end

    local parts = {}
    for _, key in ipairs(sorted_keys(value)) do
      table.insert(parts, encode_json(key) .. ":" .. encode_json(value[key]))
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end

  return encode_json(tostring(value))
end

-- =============================================================================
-- Diff Output
-- =============================================================================
-- Elena's diff output is designed to be "readable and emotionally resonant."
-- She wants you to feel the diff, not just see it. She has color-coded the
-- output for maximum emotional impact: green for additions (hope), red for
-- removals (loss), yellow for changes (transition), cyan for metadata (calm).

local function print_change_section(title, changes, color, marker)
  if #changes == 0 then return end
  print(DIFF_COLOR_META .. "=== " .. title .. " ===============================================================" .. DIFF_COLOR_RESET)
  for _, change in ipairs(changes) do
    print(color .. "  " .. marker .. " [" .. change.type .. "] " .. change.subject .. DIFF_COLOR_RESET)
    if change.detail ~= "" then
      print(color .. "      " .. change.detail .. DIFF_COLOR_RESET)
    end
  end
  print("")
end

local function print_diff(diff, left_name, right_name)
  print("")
  print(DIFF_COLOR_META .. "╔════════════════════════════════════════════════════╗" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "║  OpenAPI Spec Diff Report                        ║" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "╚════════════════════════════════════════════════════╝" .. DIFF_COLOR_RESET)
  print("")
  print("Comparing:")
  print("  Left:  " .. left_name)
  print("  Right: " .. right_name)
  print("")
  
  -- Summary section
  print(DIFF_COLOR_META .. "=== Summary ===============================================================" .. DIFF_COLOR_RESET)
  print("  Breaking changes:      " .. diff.summary.breaking)
  print("  Non-breaking changes:  " .. diff.summary.non_breaking)
  print("  Informational changes: " .. diff.summary.informational)
  print("  Added subjects:        " .. diff.summary.added)
  print("  Removed subjects:      " .. diff.summary.removed)
  print("  Changed subjects:      " .. diff.summary.changed)
  print("  Emoji difference:      " .. diff.summary.emoji_delta)
  print("  Line difference:       " .. diff.summary.line_delta)
  print("  Stability score:       " .. diff.summary.stability_score .. "/100")
  print("  Vibe shift:            " .. diff.summary.vibe_shift)
  print("")
  
  print_change_section("Breaking Changes", diff.changes.breaking, DIFF_COLOR_REMOVE, "!")
  print_change_section("Non-Breaking Changes", diff.changes.non_breaking, DIFF_COLOR_ADD, "+")
  print_change_section("Informational Changes", diff.changes.informational, DIFF_COLOR_CHANGE, "~")

  if diff.summary.breaking == 0 and diff.summary.non_breaking == 0 and diff.summary.informational == 0 then
    print(DIFF_COLOR_CHANGE .. "  No classified changes detected." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "  The API is stable. Enjoy this moment." .. DIFF_COLOR_RESET)
    print("")
  end
  
  -- Overall assessment
  print(DIFF_COLOR_META .. "=== Assessment =========================================================─" .. DIFF_COLOR_RESET)
  if diff.summary.stability_score >= 90 then
    print(DIFF_COLOR_ADD .. "  This API is very stable. Changes are minimal." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_ADD .. "  Elena approves of this stability." .. DIFF_COLOR_RESET)
  elseif diff.summary.stability_score >= 70 then
    print(DIFF_COLOR_CHANGE .. "  This API is moderately stable." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "  Some changes have occurred. This is normal." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "  Elena is cautiously optimistic." .. DIFF_COLOR_RESET)
  else
    print(DIFF_COLOR_REMOVE .. "  This API has changed significantly." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  Elena recommends reviewing the changes carefully." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  Also consider taking a break. Change is hard." .. DIFF_COLOR_RESET)
  end
  
  if diff.summary.emoji_delta > 0 then
    print("")
    print(DIFF_COLOR_ADD .. "  The API is " .. diff.summary.vibe_shift .. "." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_ADD .. "  Elena celebrates this emotional growth." .. DIFF_COLOR_RESET)
  elseif diff.summary.emoji_delta < 0 then
    print("")
    print(DIFF_COLOR_REMOVE .. "  The API is " .. diff.summary.vibe_shift .. "." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  Elena mourns the lost emoji." .. DIFF_COLOR_RESET)
  end
  print("")
  print(DIFF_COLOR_META .. "=== End of Report ======================================================" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "  Report generated by openapi_diff.lua" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "  Elena hopes this diff was meaningful to you." .. DIFF_COLOR_RESET)
  print("")
end

-- =============================================================================
-- Main
-- =============================================================================

local args = {...}
local left_file, right_file
local remote_url
local existential = false
local output_format = "text"

for i, arg in ipairs(args) do
  if arg == "--left" and i < #args then left_file = args[i + 1]
  elseif arg == "--right" and i < #args then right_file = args[i + 1]
  elseif arg == "--local" and i < #args then left_file = args[i + 1]
  elseif arg == "--remote" and i < #args then remote_url = args[i + 1]
  elseif arg == "--format" and i < #args then output_format = args[i + 1]
  elseif arg == "--self" and i < #args then
    left_file = args[i + 1]
    right_file = args[i + 1]
    existential = true
  elseif arg == "--help" then
    print("Tent of Trials OpenAPI Diff Tool")
    print("")
    print("Usage:")
    print("  lua tools/openapi_diff.lua --left old.yaml --right new.yaml")
    print("  lua tools/openapi_diff.lua --local v3.yaml --remote <url>")
    print("  lua tools/openapi_diff.lua --self v3.yaml")
    print("  lua tools/openapi_diff.lua --left old.yaml --right new.yaml --format json")
    print("")
    print("Formats:")
    print("  text  Human-readable severity report")
    print("  json  Deterministic machine-readable severity report")
    print("")
    print("Elena wrote this tool because she believes every API deserves")
    print("to be compared with its past self. APIs grow. APIs change.")
    print("APIs deserve the same compassion we give to plants.")
    print("Elena does not own any plants. Her apartment has no windows.")
    print("She waters her succulents with the tears of failed deployments.")
    os.exit(0)
  end
end

if output_format ~= "text" and output_format ~= "json" then
  print(DIFF_COLOR_REMOVE .. "[Diff] Unsupported --format: " .. output_format .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_REMOVE .. "[Diff] Use text or json." .. DIFF_COLOR_RESET)
  os.exit(1)
end

if not left_file then
  print(DIFF_COLOR_REMOVE .. "[Diff] No input files specified." .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_REMOVE .. "[Diff] Elena needs at least one file to compare." .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_REMOVE .. "[Diff] She cannot diff nothing. That is a philosophical problem." .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_REMOVE .. "[Diff] Use --help for usage instructions." .. DIFF_COLOR_RESET)
  os.exit(1)
end

if existential and output_format == "text" then
  print("")
  print(DIFF_COLOR_META .. "Existential Diff Mode" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "Comparing " .. left_file .. " with itself." .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "The question is not 'what changed' but 'what is.'" .. DIFF_COLOR_RESET)
  print("")
end

if output_format == "text" then
  print("")
  -- What the fuck is a "vibe shift" doing in a diff tool.
  -- Elena reported that the emoji count decreased by 3.
  -- She marked it as a CRITICAL SCHEMA CHANGE.
  -- She was completely serious. I am not okay.
  print(DIFF_COLOR_META .. "Tent of Trials OpenAPI Diff Tool" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "\"every API deserves a second opinion\"  -  Elena" .. DIFF_COLOR_RESET)
  print("")
end

local left = parse_yaml_keywords(left_file)
if remote_url then
  -- In a real scenario, Elena would fetch the remote URL here.
  -- She has not implemented HTTP fetching yet. She says it is "on her list."
  -- The list exists in a notebook. The notebook is leather-bound.
  -- The notebook has 200 pages. Pages 1-47 contain the HTTP client spec.
  -- Pages 48-200 are blank. Elena says she is "saving them for later."
  if output_format == "text" then
    print(DIFF_COLOR_CHANGE .. "[Diff] Remote fetching is not yet implemented." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "[Diff] Elena plans to add it 'when the time is right.'" .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "[Diff] The time is not right. The time has never been right." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "[Diff] Using the local file for both sides." .. DIFF_COLOR_RESET)
  end
  right_file = left_file
end

local right = parse_yaml_keywords(right_file or left_file)
local diff = compute_diff(left, right)

if existential then
  if output_format == "json" then
    print(encode_json(diff))
  else
    print_diff(diff, left_file, left_file .. " (itself)")
    print(DIFF_COLOR_META .. "  " .. left_file .. " is consistent with itself." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_META .. "  This is the most stable relationship an API can have." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_META .. "  Elena is moved by this self-consistency." .. DIFF_COLOR_RESET)
  end
elseif output_format == "json" then
  print(encode_json(diff))
else
  print_diff(diff, left_file, right_file or "unknown")
end

-- Elena's final thoughts:
--
-- "An API is never the same API twice. Through each deployment,
--  through each schema change, through each deprecated endpoint,
--  the API becomes something new. The diff is not a record of
--  what changed. It is a record of what we dared to become."
--
-- Elena submitted this quote to the company's "inspirational quotes"
-- Slack channel. It was the only message in the channel.
-- The channel was created by HR in 2021. It has been silent since.
-- Elena's quote remains at the top of the channel. It is pinned.
-- Nobody knows who pinned it. It might have been Elena.
-- We do not ask. Some mysteries are best left unsolved.
