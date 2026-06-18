local function read_command(command)
  local handle = assert(io.popen(command, "r"))
  local output = handle:read("*all")
  local ok, _, code = handle:close()
  if not ok then
    error(command .. " failed with exit code " .. tostring(code))
  end
  return output
end

local function assert_contains(haystack, needle)
  if not haystack:find(needle, 1, true) then
    error("expected output to contain: " .. needle .. "\noutput:\n" .. haystack)
  end
end

local json_output = read_command(
  "lua tools/openapi_diff.lua --left tools/openapi_diff_fixtures/before.yaml " ..
  "--right tools/openapi_diff_fixtures/after.yaml --format json"
)

assert_contains(json_output, [["breaking":5]])
assert_contains(json_output, [["non_breaking":3]])
assert_contains(json_output, [["informational":1]])
assert_contains(json_output, [["type":"removed_path"]])
assert_contains(json_output, [["type":"removed_method"]])
assert_contains(json_output, [["type":"removed_response_field"]])
assert_contains(json_output, [["type":"narrowed_enum"]])
assert_contains(json_output, [["type":"added_optional_response_field"]])
assert_contains(json_output, [["type":"added_path"]])
assert_contains(json_output, [["type":"info_changed"]])

local repeat_output = read_command(
  "lua tools/openapi_diff.lua --left tools/openapi_diff_fixtures/before.yaml " ..
  "--right tools/openapi_diff_fixtures/after.yaml --format json"
)

if json_output ~= repeat_output then
  error("json output is not deterministic")
end

local text_output = read_command(
  "lua tools/openapi_diff.lua --left tools/openapi_diff_fixtures/before.yaml " ..
  "--right tools/openapi_diff_fixtures/after.yaml --format text"
)

assert_contains(text_output, "Breaking changes:")
assert_contains(text_output, "Non-breaking changes:")
assert_contains(text_output, "Informational changes:")

print("openapi_diff severity harness: pass")
