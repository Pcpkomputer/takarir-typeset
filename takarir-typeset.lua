--[[
  Takarir AI: Auto-Typeset
  Aegisub Automation 4 (Lua 5.1) Macro

  Extracts the active video frame and zoomed sign crop from a {\clip(m ...)}
  template line via ffmpeg/ffprobe, solves 2D/3D perspective geometry in pure
  Lua, queries agy CLI (or Gemini REST API fallback) for sign color, font,
  layout, and translation, and generates Layer 0 cover mask + Layer 1
  perspective-matched text lines.
]]

script_name = "Takarir AI: Auto-Typeset"
script_description = "Auto-typeset and translate in-video signs from a \\clip(m ...) template line using ffmpeg + AI vision"
script_author = "Takarir AI"
script_version = "1.0.0"

local IS_WINDOWS = package.config:sub(1, 1) == "\\"
local GEMINI_API_URL = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent"
local MAX_ATTEMPTS = 3

local TARGET_LANGUAGES = {
  "Indonesian",
  "English",
  "Keep Original (Clean + Restyle)",
}

local MODES = {
  "Cover Mask + Perspective Text",
  "Cover Mask Only (Layer 0)",
  "Perspective Text Only (No Mask)",
}

local GRADIENT_MODES = {
  "Auto",
  "Horizontal",
  "Vertical",
  "Off",
}

local MODELS = {
  "gemini-4-neon-low",
  "gemini-4-neon-medium",
  "gemini-4-carbon-low",
}

--------------------------------------------------------------------------------
-- Pure-Lua 5.1 JSON Encoder & Decoder
--------------------------------------------------------------------------------

local JSON_NULL = {}

local function json_is_array(t)
  local count = 0
  local max_idx = 0
  for k, _ in pairs(t) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false, 0
    end
    if k > max_idx then
      max_idx = k
    end
    count = count + 1
  end
  return count == max_idx, max_idx
end

local function json_escape_str(s)
  local out = { '"' }
  for i = 1, #s do
    local c = s:sub(i, i)
    local b = string.byte(c)
    if c == '"' then
      out[#out + 1] = '\\"'
    elseif c == "\\" then
      out[#out + 1] = "\\\\"
    elseif c == "\b" then
      out[#out + 1] = "\\b"
    elseif c == "\f" then
      out[#out + 1] = "\\f"
    elseif c == "\n" then
      out[#out + 1] = "\\n"
    elseif c == "\r" then
      out[#out + 1] = "\\r"
    elseif c == "\t" then
      out[#out + 1] = "\\t"
    elseif b < 32 then
      out[#out + 1] = string.format("\\u%04x", b)
    else
      out[#out + 1] = c
    end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

local function json_encode(val)
  if val == nil or val == JSON_NULL then
    return "null"
  end
  local t = type(val)
  if t == "boolean" then
    return val and "true" or "false"
  elseif t == "number" then
    if val ~= val or val == math.huge or val == -math.huge then
      error("Cannot encode non-finite number to JSON")
    end
    return tostring(val)
  elseif t == "string" then
    return json_escape_str(val)
  elseif t == "table" then
    local is_arr, max_idx = json_is_array(val)
    if is_arr then
      local parts = {}
      for i = 1, max_idx do
        parts[i] = json_encode(val[i])
      end
      return "[" .. table.concat(parts, ",") .. "]"
    else
      local parts = {}
      for k, v in pairs(val) do
        if type(k) ~= "string" then
          error("JSON object keys must be strings, got " .. type(k))
        end
        parts[#parts + 1] = json_escape_str(k) .. ":" .. json_encode(v)
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
  else
    error("Unsupported type for JSON encoding: " .. t)
  end
end

local function codepoint_to_utf8(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    local b1 = 0xC0 + math.floor(cp / 64)
    local b2 = 0x80 + (cp % 64)
    return string.char(b1, b2)
  elseif cp < 0x10000 then
    local b1 = 0xE0 + math.floor(cp / 4096)
    local b2 = 0x80 + (math.floor(cp / 64) % 64)
    local b3 = 0x80 + (cp % 64)
    return string.char(b1, b2, b3)
  elseif cp <= 0x10FFFF then
    local b1 = 0xF0 + math.floor(cp / 262144)
    local b2 = 0x80 + (math.floor(cp / 4096) % 64)
    local b3 = 0x80 + (math.floor(cp / 64) % 64)
    local b4 = 0x80 + (cp % 64)
    return string.char(b1, b2, b3, b4)
  end
  error("Invalid Unicode codepoint: " .. tostring(cp))
end

local function json_decode(str)
  if type(str) ~= "string" then
    error("JSON input must be a string")
  end

  local len = #str
  local pos = 1

  local function skip_ws()
    while pos <= len do
      local b = str:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13 then
        pos = pos + 1
      else
        break
      end
    end
  end

  local parse_value

  local function parse_string()
    pos = pos + 1
    local out = {}
    while pos <= len do
      local c = str:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == "\\" then
        pos = pos + 1
        if pos > len then
          error("Unterminated escape sequence in JSON string")
        end
        local esc = str:sub(pos, pos)
        if esc == '"' then
          out[#out + 1] = '"'
          pos = pos + 1
        elseif esc == "\\" then
          out[#out + 1] = "\\"
          pos = pos + 1
        elseif esc == "/" then
          out[#out + 1] = "/"
          pos = pos + 1
        elseif esc == "b" then
          out[#out + 1] = "\b"
          pos = pos + 1
        elseif esc == "f" then
          out[#out + 1] = "\f"
          pos = pos + 1
        elseif esc == "n" then
          out[#out + 1] = "\n"
          pos = pos + 1
        elseif esc == "r" then
          out[#out + 1] = "\r"
          pos = pos + 1
        elseif esc == "t" then
          out[#out + 1] = "\t"
          pos = pos + 1
        elseif esc == "u" then
          local hex = str:sub(pos + 1, pos + 4)
          if #hex < 4 or not hex:match("^[0-9a-fA-F]+$") then
            error("Invalid \\uXXXX escape at position " .. pos)
          end
          local cp = tonumber(hex, 16)
          pos = pos + 5
          if cp >= 0xD800 and cp <= 0xDBFF and str:sub(pos, pos + 1) == "\\u" then
            local hex2 = str:sub(pos + 2, pos + 5)
            if #hex2 == 4 and hex2:match("^[0-9a-fA-F]+$") then
              local cp2 = tonumber(hex2, 16)
              if cp2 >= 0xDC00 and cp2 <= 0xDFFF then
                cp = 0x10000 + (cp - 0xD800) * 1024 + (cp2 - 0xDC00)
                pos = pos + 6
              end
            end
          end
          out[#out + 1] = codepoint_to_utf8(cp)
        else
          error("Invalid escape character '\\" .. esc .. "' at position " .. pos)
        end
      else
        local b = string.byte(c)
        if b < 32 then
          error("Unescaped control character in JSON string at position " .. pos)
        end
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    error("Unterminated JSON string")
  end

  local function parse_number()
    local start = pos
    local num_str = str:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
    if not num_str or num_str == "" then
      error("Invalid JSON number at position " .. start)
    end
    local val = tonumber(num_str)
    if not val then
      error("Invalid JSON number '" .. num_str .. "' at position " .. start)
    end
    pos = pos + #num_str
    return val
  end

  local function parse_array()
    pos = pos + 1
    local arr = {}
    skip_ws()
    if pos <= len and str:sub(pos, pos) == "]" then
      pos = pos + 1
      return arr
    end
    while true do
      skip_ws()
      arr[#arr + 1] = parse_value()
      skip_ws()
      if pos > len then
        error("Unterminated JSON array")
      end
      local ch = str:sub(pos, pos)
      if ch == "]" then
        pos = pos + 1
        return arr
      elseif ch == "," then
        pos = pos + 1
      else
        error("Expected ',' or ']' in JSON array at position " .. pos)
      end
    end
  end

  local function parse_object()
    pos = pos + 1
    local obj = {}
    skip_ws()
    if pos <= len and str:sub(pos, pos) == "}" then
      pos = pos + 1
      return obj
    end
    while true do
      skip_ws()
      if pos > len or str:sub(pos, pos) ~= '"' then
        error("Expected string key in JSON object at position " .. pos)
      end
      local key = parse_string()
      skip_ws()
      if pos > len or str:sub(pos, pos) ~= ":" then
        error("Expected ':' after key in JSON object at position " .. pos)
      end
      pos = pos + 1
      skip_ws()
      local val = parse_value()
      if val ~= JSON_NULL then
        obj[key] = val
      end
      skip_ws()
      if pos > len then
        error("Unterminated JSON object")
      end
      local ch = str:sub(pos, pos)
      if ch == "}" then
        pos = pos + 1
        return obj
      elseif ch == "," then
        pos = pos + 1
      else
        error("Expected ',' or '}' in JSON object at position " .. pos)
      end
    end
  end

  parse_value = function()
    skip_ws()
    if pos > len then
      error("Unexpected end of JSON input")
    end
    local ch = str:sub(pos, pos)
    if ch == '"' then
      return parse_string()
    elseif ch == "{" then
      return parse_object()
    elseif ch == "[" then
      return parse_array()
    elseif ch == "t" and str:sub(pos, pos + 3) == "true" then
      pos = pos + 4
      return true
    elseif ch == "f" and str:sub(pos, pos + 4) == "false" then
      pos = pos + 5
      return false
    elseif ch == "n" and str:sub(pos, pos + 3) == "null" then
      pos = pos + 4
      return JSON_NULL
    elseif ch == "-" or (ch >= "0" and ch <= "9") then
      return parse_number()
    else
      error("Unexpected character '" .. ch .. "' at position " .. pos)
    end
  end

  local result = parse_value()
  skip_ws()
  if pos <= len then
    error("Trailing characters after JSON value at position " .. pos)
  end
  return result
end

--------------------------------------------------------------------------------
-- Pure-Lua 5.1 Base64 Encoder
--------------------------------------------------------------------------------

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(data)
  local out = {}
  local len = #data
  for i = 1, len, 3 do
    local b1 = data:byte(i)
    local b2 = (i + 1 <= len) and data:byte(i + 1) or 0
    local b3 = (i + 2 <= len) and data:byte(i + 2) or 0

    local n = b1 * 65536 + b2 * 256 + b3
    local c1 = math.floor(n / 262144) % 64 + 1
    local c2 = math.floor(n / 4096) % 64 + 1
    local c3 = math.floor(n / 64) % 64 + 1
    local c4 = (n % 64) + 1

    out[#out + 1] = B64_CHARS:sub(c1, c1)
    out[#out + 1] = B64_CHARS:sub(c2, c2)
    out[#out + 1] = (i + 1 <= len) and B64_CHARS:sub(c3, c3) or "="
    out[#out + 1] = (i + 2 <= len) and B64_CHARS:sub(c4, c4) or "="
  end
  return table.concat(out)
end

--------------------------------------------------------------------------------
-- Cross-Platform Shell, Temp File & CLI Discovery Helpers
--------------------------------------------------------------------------------

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function win_quote(s)
  return '"' .. tostring(s):gsub('"', '\\"') .. '"'
end

local function cmd_quote(s)
  if IS_WINDOWS then
    return win_quote(s)
  end
  return shell_quote(s)
end

local function ps_single_quote(s)
  return "'" .. tostring(s):gsub("'", "''") .. "'"
end

local function make_temp_file()
  local tmp = os.tmpname()
  if IS_WINDOWS and tmp:sub(1, 1) == "\\" then
    local temp_dir = os.getenv("TEMP") or os.getenv("TMP") or ""
    if temp_dir ~= "" then
      temp_dir = temp_dir:gsub("\\+$", "")
      tmp = temp_dir .. tmp
    end
  end
  return tmp
end

local function dirname(path)
  if IS_WINDOWS then
    return path:match("^(.*)[\\/][^\\/]+$") or "."
  end
  return path:match("^(.*)/[^/]+$") or "."
end

local function read_file_all(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  return content
end

local function write_file_all(path, content)
  local f, err = io.open(path, "wb")
  if not f then
    error("Failed to open temp file '" .. path .. "': " .. tostring(err))
  end
  f:write(content)
  f:close()
end

local function exec_capture(cmd)
  local out_path = make_temp_file()
  local err_path = make_temp_file()
  local full_cmd = cmd .. " > " .. cmd_quote(out_path) .. " 2> " .. cmd_quote(err_path)
  local rc = os.execute(full_cmd)
  local ok = (rc == true or rc == 0)
  local stdout = read_file_all(out_path) or ""
  local stderr = read_file_all(err_path) or ""
  os.remove(out_path)
  os.remove(err_path)
  return ok, stdout, stderr, rc
end

local function is_executable(path)
  if not path or path == "" then
    return false
  end
  if IS_WINDOWS then
    local f = io.open(path, "rb")
    if f then
      f:close()
      return true
    end
    return false
  end
  local rc = os.execute("test -x " .. shell_quote(path))
  return rc == true or rc == 0
end

local function find_cli(name)
  local which_cmd = IS_WINDOWS and ("where " .. name) or ("which " .. name)
  local ok, out = exec_capture(which_cmd)
  if ok then
    for line in out:gmatch("[^\r\n]+") do
      local p = trim(line)
      if p ~= "" and is_executable(p) then
        return p
      end
    end
  end

  local candidates = {}
  if IS_WINDOWS then
    local local_appdata = os.getenv("LOCALAPPDATA") or ""
    local appdata = os.getenv("APPDATA") or ""
    local userprofile = os.getenv("USERPROFILE") or ""
    if local_appdata ~= "" then
      candidates[#candidates + 1] = local_appdata .. "\\Programs\\" .. name .. "\\" .. name .. ".exe"
      candidates[#candidates + 1] = local_appdata .. "\\" .. name .. "\\" .. name .. ".exe"
      candidates[#candidates + 1] = local_appdata .. "\\Microsoft\\WinGet\\Links\\" .. name .. ".exe"
    end
    if appdata ~= "" then
      candidates[#candidates + 1] = appdata .. "\\npm\\" .. name .. ".cmd"
    end
    if userprofile ~= "" then
      candidates[#candidates + 1] = userprofile .. "\\.local\\bin\\" .. name .. ".exe"
      candidates[#candidates + 1] = userprofile .. "\\.local\\bin\\" .. name .. ".cmd"
    end
    if name == "ffmpeg" or name == "ffprobe" then
      candidates[#candidates + 1] = "C:\\ffmpeg\\bin\\" .. name .. ".exe"
      candidates[#candidates + 1] = "C:\\Program Files\\ffmpeg\\bin\\" .. name .. ".exe"
    end
  else
    local home = os.getenv("HOME") or ""
    candidates[#candidates + 1] = "/opt/homebrew/bin/" .. name
    candidates[#candidates + 1] = "/usr/local/bin/" .. name
    candidates[#candidates + 1] = "/usr/bin/" .. name
    if home ~= "" then
      candidates[#candidates + 1] = home .. "/.local/bin/" .. name
      candidates[#candidates + 1] = home .. "/.npm-global/bin/" .. name
    end
  end

  for _, path in ipairs(candidates) do
    if is_executable(path) then
      return path
    end
  end

  return nil
end

--------------------------------------------------------------------------------
-- Deterministic Perspective & Mask Math (Pure Lua)
--------------------------------------------------------------------------------

local function dist2d(a, b)
  local dx = b.x - a.x
  local dy = b.y - a.y
  return math.sqrt(dx * dx + dy * dy)
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function round_fmt(v, decimals)
  local fmt = "%." .. tostring(decimals or 2) .. "f"
  local s = string.format(fmt, v)
  s = s:gsub("(%..-)0+$", "%1"):gsub("%.$", "")
  if s == "-0" then s = "0" end
  return s
end

local function intersect_lines(p1, p2, p3, p4)
  local denom = (p1.x - p2.x) * (p3.y - p4.y) - (p1.y - p2.y) * (p3.x - p4.x)
  if math.abs(denom) < 1e-5 then
    return nil
  end
  local a = p1.x * p2.y - p1.y * p2.x
  local b = p3.x * p4.y - p3.y * p4.x
  local ix = (a * (p3.x - p4.x) - (p1.x - p2.x) * b) / denom
  local iy = (a * (p3.y - p4.y) - (p1.y - p2.y) * b) / denom
  return { x = ix, y = iy }
end

local function parse_clip_vertices(text)
  local clip_body = text:match("\\clip%(%s*(m%s+[^%)]+)%)")
  if not clip_body then
    -- Support optional scale argument \clip(1, m ...)
    clip_body = text:match("\\clip%(%s*%d+%s*,%s*(m%s+[^%)]+)%)")
  end
  if not clip_body then
    return nil, nil
  end

  local original_path = trim(clip_body)
  local vertices = {}
  for x_str, y_str in original_path:gmatch("([%-]?%d+%.?%d*)%s+([%-]?%d+%.?%d*)") do
    local x = tonumber(x_str)
    local y = tonumber(y_str)
    if x and y then
      vertices[#vertices + 1] = { x = x, y = y }
    end
  end

  if #vertices < 3 then
    return nil, nil
  end
  return original_path, vertices
end

local function normalize_quad(vertices)
  local pts

  if #vertices == 3 then
    -- Degenerate 3-point input: synthesize 4th corner as parallelogram
    local p1, p2, p3 = vertices[1], vertices[2], vertices[3]
    pts = { p1, p2, p3, { x = p1.x + (p3.x - p2.x), y = p1.y + (p3.y - p2.y) } }
  elseif #vertices > 4 then
    -- Reduce N > 4 polygon to 4 primary bounding corners
    local c_tl, c_tr, c_br, c_bl
    local min_sum, max_sum = math.huge, -math.huge
    local min_diff, max_diff = math.huge, -math.huge
    for _, v in ipairs(vertices) do
      local s = v.x + v.y
      local d = v.x - v.y
      if s < min_sum then min_sum = s; c_tl = v end
      if s > max_sum then max_sum = s; c_br = v end
      if d > max_diff then max_diff = d; c_tr = v end
      if d < min_diff then min_diff = d; c_bl = v end
    end
    pts = { c_tl, c_tr, c_br, c_bl }
  else
    pts = { vertices[1], vertices[2], vertices[3], vertices[4] }
  end

  -- Canonicalize 4-point quad into [TL, TR, BR, BL] by sorting x ascending (y tie-break)
  table.sort(pts, function(a, b)
    if a.x ~= b.x then
      return a.x < b.x
    end
    return a.y < b.y
  end)

  local tl, bl
  if pts[1].y <= pts[2].y then
    tl, bl = pts[1], pts[2]
  else
    tl, bl = pts[2], pts[1]
  end

  local tr, br
  if pts[3].y <= pts[4].y then
    tr, br = pts[3], pts[4]
  else
    tr, br = pts[4], pts[3]
  end

  return { tl, tr, br, bl }
end

local SCREEN_Z = 312.5

local function vec3(x, y, z)
  return { x = x, y = y, z = z or 0 }
end

local function v_add(a, b)
  return { x = a.x + b.x, y = a.y + b.y, z = a.z + b.z }
end

local function v_sub(a, b)
  return { x = a.x - b.x, y = a.y - b.y, z = a.z - b.z }
end

local function v_mul(a, s)
  return { x = a.x * s, y = a.y * s, z = a.z * s }
end

local function v_len(a)
  return math.sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
end

local function v_dist(a, b)
  return v_len(v_sub(a, b))
end

local function v_dot(a, b)
  return a.x * b.x + a.y * b.y + a.z * b.z
end

local function v_cross(a, b)
  return {
    x = a.y * b.z - a.z * b.y,
    y = a.z * b.x - a.x * b.z,
    z = a.x * b.y - a.y * b.x,
  }
end

local function v_rot_x(p, a)
  local c, s = math.cos(a), math.sin(a)
  return { x = p.x, y = p.y * c - p.z * s, z = p.y * s + p.z * c }
end

local function v_rot_y(p, a)
  local c, s = math.cos(a), math.sin(a)
  return { x = p.x * c + p.z * s, y = p.y, z = -p.x * s + p.z * c }
end

local function v_rot_z(p, a)
  local c, s = math.cos(a), math.sin(a)
  return { x = p.x * c - p.y * s, y = p.x * s + p.y * c, z = p.z }
end

local function intersect_3d_2d(l1, l2)
  local p1, p2 = l1[1], l1[2]
  local p3, p4 = l2[1], l2[2]
  local denom = (p1.x - p2.x) * (p3.y - p4.y) - (p1.y - p2.y) * (p3.x - p4.x)
  if math.abs(denom) < 1e-8 then
    return nil
  end
  local a = p1.x * p2.y - p1.y * p2.x
  local b = p3.x * p4.y - p3.y * p4.x
  local ix = (a * (p3.x - p4.x) - (p1.x - p2.x) * b) / denom
  local iy = (a * (p3.y - p4.y) - (p1.y - p2.y) * b) / denom
  return vec3(ix, iy, SCREEN_Z)
end

local function scale_to_vanish(r0, r1, vp)
  local dx = r1.x - vp.x
  local dy = r1.y - vp.y
  if math.abs(dx) >= math.abs(dy) then
    if math.abs(dx) < 1e-8 then return 1 end
    return (r0.x - vp.x) / dx
  else
    if math.abs(dy) < 1e-8 then return 1 end
    return (r0.y - vp.y) / dy
  end
end

local function unrot(coord_in, org, diag, get_rot)
  local rays = {}
  for i = 1, 4 do
    rays[i] = vec3(coord_in[i].x - org.x, coord_in[i].y - org.y, SCREEN_Z)
  end

  local center = intersect_3d_2d({ rays[1], rays[3] }, { rays[2], rays[4] })
  if not center then
    return nil
  end

  local vp1 = intersect_3d_2d({ rays[1], rays[2] }, { rays[4], rays[3] })
  local vp2 = intersect_3d_2d({ rays[1], rays[4] }, { rays[2], rays[3] })

  local a = rays[1]
  local b, c, d
  if vp1 and vp2 then
    local tb = scale_to_vanish(rays[1], rays[2], vp1)
    local td = scale_to_vanish(rays[1], rays[4], vp2)
    b = v_mul(rays[2], tb)
    d = v_mul(rays[4], td)
    c = v_sub(v_add(b, d), a)
  elseif vp1 then
    local tb = scale_to_vanish(rays[1], rays[2], vp1)
    b = v_mul(rays[2], tb)
    d = rays[4]
    c = v_sub(v_add(b, d), a)
  elseif vp2 then
    local td = scale_to_vanish(rays[1], rays[4], vp2)
    d = v_mul(rays[4], td)
    b = rays[2]
    c = v_sub(v_add(b, d), a)
  else
    b = rays[2]
    c = rays[3]
    d = rays[4]
  end

  local m = vec3((a.x + c.x) / 2, (a.y + c.y) / 2, (a.z + c.z) / 2)
  if math.abs(m.z) < 1e-8 then
    return nil
  end
  local r = center.z / m.z
  a = v_mul(a, r)
  b = v_mul(b, r)
  c = v_mul(c, r)
  d = v_mul(d, r)

  local dac = v_dist(a, c)
  local dbd = v_dist(b, d)
  if dac + dbd < 1e-8 then
    return nil
  end
  local diag_diff = (dac - dbd) / (dac + dbd)
  if not get_rot then
    return { diag_diff = diag_diff, center = center }
  end

  local n = v_cross(v_sub(b, a), v_sub(c, a))
  local n0 = v_cross(v_sub(rays[2], rays[1]), v_sub(rays[3], rays[1]))
  if math.abs(n.z) < 1e-8 then
    return nil
  end

  local fry_rad = -math.atan(n.x / n.z)
  local fry = math.deg(fry_rad)
  local rot_n = v_rot_y(n, fry_rad)
  if math.abs(rot_n.z) < 1e-8 then
    return nil
  end

  local frx_rad = math.atan(rot_n.y / rot_n.z)
  if n0.z < 0 then
    frx_rad = frx_rad + math.pi
  end
  local frx = -math.deg(-frx_rad)

  local ab_unrot = v_rot_x(v_rot_y(v_sub(b, a), fry_rad), frx_rad)
  local ad_unrot = v_rot_x(v_rot_y(v_sub(d, a), fry_rad), frx_rad)
  local frz_rad = -math.atan2(ab_unrot.y, ab_unrot.x)
  local frz = math.deg(frz_rad)
  ad_unrot = v_rot_z(ad_unrot, frz_rad)

  local fax = 0
  if math.abs(ad_unrot.y) > 1e-8 then
    fax = ad_unrot.x / ad_unrot.y
    if math.abs(fax) <= 0.01 then
      fax = 0
    end
  end

  return {
    diag_diff = diag_diff,
    frx = frx,
    fry = fry,
    frz = frz,
    fax = fax,
    center = center,
  }
end

local function zero_on_ray(coord_in, base, dir)
  local function eval(t)
    local res = unrot(coord_in, { x = base.x + t * dir.x, y = base.y + t * dir.y }, true, false)
    return res and res.diag_diff or nil
  end

  local t0, t1 = -3000, 3000
  local f0, f1 = eval(t0), eval(t1)
  if not f0 or not f1 then
    return nil
  end
  if f0 * f1 > 0 then
    t0, t1 = -600, 600
    f0, f1 = eval(t0), eval(t1)
    if not f0 or not f1 or f0 * f1 > 0 then
      return nil
    end
  end

  for _ = 1, 40 do
    local tm = (t0 + t1) / 2
    local fm = eval(tm)
    if not fm then
      return nil
    end
    if f0 * fm <= 0 then
      t1 = tm
      f1 = fm
    else
      t0 = tm
      f0 = fm
    end
  end

  local t = (t0 + t1) / 2
  return { x = base.x + t * dir.x, y = base.y + t * dir.y }
end

local function find_ex(coord_in, t_center)
  local best = nil
  local best_dist = math.huge
  for i = 0, 99 do
    local ang = (i / 100) * math.pi
    local dir = { x = math.cos(ang), y = math.sin(ang) }
    local p = zero_on_ray(coord_in, t_center, dir)
    if p and math.abs(p.x) < 1e7 and math.abs(p.y) < 1e7 then
      local d = dist2d(p, t_center)
      if d < best_dist then
        best_dist = d
        best = p
      end
    end
  end
  return best
end

local function invert_3d_pos(tx, ty, org, frz, frx, fry, f)
  f = f or SCREEN_Z
  local rz = -math.rad(frz)
  local rx = -math.rad(frx)
  local ry = -math.rad(fry)

  local cos_z, sin_z = math.cos(rz), math.sin(rz)
  local cos_y, sin_y = math.cos(ry), math.sin(ry)
  local cos_x, sin_x = math.cos(rx), math.sin(rx)

  -- Column 1 of Rz(rz): (cos_z, sin_z, 0)
  -- Apply Ry(ry)
  local c1x = cos_z * cos_y
  local c1y = sin_z
  local c1z = -cos_z * sin_y
  -- Apply Rx(rx)
  local m00 = c1x
  local m10 = c1y * cos_x - c1z * sin_x
  local m20 = c1y * sin_x + c1z * cos_x

  -- Column 2 of Rz(rz): (-sin_z, cos_z, 0)
  -- Apply Ry(ry)
  local c2x = -sin_z * cos_y
  local c2y = cos_z
  local c2z = sin_z * sin_y
  -- Apply Rx(rx)
  local m01 = c2x
  local m11 = c2y * cos_x - c2z * sin_x
  local m21 = c2y * sin_x + c2z * cos_x

  local tx_rel = tx - org.x
  local ty_rel = ty - org.y

  local a11 = m00 * f - tx_rel * m20
  local a12 = m01 * f - tx_rel * m21
  local b1 = tx_rel * f

  local a21 = m10 * f - ty_rel * m20
  local a22 = m11 * f - ty_rel * m21
  local b2 = ty_rel * f

  local det = a11 * a22 - a12 * a21
  if math.abs(det) < 1e-6 then
    -- Fallback to 2D frz inverse
    local theta = math.rad(frz)
    local ct, st = math.cos(theta), math.sin(theta)
    return org.x + tx_rel * ct - ty_rel * st, org.y + tx_rel * st + ty_rel * ct
  end

  local dx = (b1 * a22 - a12 * b2) / det
  local dy = (a11 * b2 - b1 * a21) / det
  return org.x + dx, org.y + dy
end

local function perspective_solver(vertices, play_res_x, play_res_y)
  local quad = normalize_quad(vertices)
  local tl, tr, br, bl = quad[1], quad[2], quad[3], quad[4]

  local t_center = {
    x = (tl.x + tr.x + br.x + bl.x) / 4,
    y = (tl.y + tr.y + br.y + bl.y) / 4,
  }

  local best_org = find_ex(quad, t_center)
  local solved = best_org and unrot(quad, best_org, true, true) or nil

  local org = best_org
  if not solved then
    org = intersect_lines(tl, br, tr, bl) or t_center
    solved = unrot(quad, org, true, true)
  end

  local frz, fax, frx, fry
  if solved then
    frz = solved.frz
    fax = solved.fax
    frx = solved.frx
    fry = solved.fry
  else
    -- Flat 2D fallback
    local mid_l = { x = (tl.x + bl.x) / 2, y = (tl.y + bl.y) / 2 }
    local mid_r = { x = (tr.x + br.x) / 2, y = (tr.y + br.y) / 2 }
    local mid_t = { x = (tl.x + tr.x) / 2, y = (tl.y + tr.y) / 2 }
    local mid_b = { x = (bl.x + br.x) / 2, y = (bl.y + br.y) / 2 }
    local horiz_ang = math.atan2(mid_r.y - mid_l.y, mid_r.x - mid_l.x)
    local vert_ang = math.atan2(mid_b.y - mid_t.y, mid_b.x - mid_t.x)
    local corner_angle = vert_ang - horiz_ang
    while corner_angle <= -math.pi do corner_angle = corner_angle + 2 * math.pi end
    while corner_angle > math.pi do corner_angle = corner_angle - 2 * math.pi end
    frz = -math.deg(horiz_ang)
    fax = math.tan(math.pi / 2 - corner_angle)
    if math.abs(fax) < 1e-4 then fax = 0 end
    frx = 0
    fry = 0
  end

  local w = (dist2d(tl, tr) + dist2d(bl, br)) / 2
  local h = (dist2d(tl, bl) + dist2d(tr, br)) / 2

  -- Unrotated 3D quad in plane coordinates
  local tl_ux, tl_uy = invert_3d_pos(tl.x, tl.y, org, frz, frx, fry, SCREEN_Z)
  local tr_ux, tr_uy = invert_3d_pos(tr.x, tr.y, org, frz, frx, fry, SCREEN_Z)
  local br_ux, br_uy = invert_3d_pos(br.x, br.y, org, frz, frx, fry, SCREEN_Z)
  local bl_ux, bl_uy = invert_3d_pos(bl.x, bl.y, org, frz, frx, fry, SCREEN_Z)

  local tl_u = { x = tl_ux, y = tl_uy }
  local tr_u = { x = tr_ux, y = tr_uy }
  local br_u = { x = br_ux, y = br_uy }
  local bl_u = { x = bl_ux, y = bl_uy }

  local unrot_w = (dist2d(tl_u, tr_u) + dist2d(bl_u, br_u)) / 2
  local unrot_h = (dist2d(tl_u, bl_u) + dist2d(tr_u, br_u)) / 2
  local unrot_quad = { tl = tl_u, tr = tr_u, br = br_u, bl = bl_u }

  local max_wh = math.max(w, h)
  if not unrot_w or not unrot_h or unrot_w <= 0 or unrot_h <= 0
    or unrot_w ~= unrot_w or unrot_h ~= unrot_h
    or unrot_w > 8 * max_wh or unrot_h > 8 * max_wh then
    unrot_w = w
    unrot_h = h
    unrot_quad = nil
  end

  -- Bounding box of original polygon
  local min_x, min_y = math.huge, math.huge
  local max_x, max_y = -math.huge, -math.huge
  for _, v in ipairs(vertices) do
    if v.x < min_x then min_x = v.x end
    if v.y < min_y then min_y = v.y end
    if v.x > max_x then max_x = v.x end
    if v.y > max_y then max_y = v.y end
  end

  return {
    tl = tl,
    tr = tr,
    br = br,
    bl = bl,
    org = org,
    frz = frz,
    fax = fax,
    frx = frx,
    fry = fry,
    w = w,
    h = h,
    unrot_w = unrot_w,
    unrot_h = unrot_h,
    unrot_quad = unrot_quad,
    f = SCREEN_Z,
    bbox = { min_x = min_x, min_y = min_y, max_x = max_x, max_y = max_y },
  }
end

local function bilinear_quad(quad, u, v)
  u = clamp(tonumber(u) or 0, 0, 1)
  v = clamp(tonumber(v) or 0, 0, 1)
  local w_tl = (1 - u) * (1 - v)
  local w_tr = u * (1 - v)
  local w_br = u * v
  local w_bl = (1 - u) * v
  return {
    x = w_tl * quad.tl.x + w_tr * quad.tr.x + w_br * quad.br.x + w_bl * quad.bl.x,
    y = w_tl * quad.tl.y + w_tr * quad.tr.y + w_br * quad.br.y + w_bl * quad.bl.y,
  }
end

--------------------------------------------------------------------------------
-- Video & Frame Extraction (ffprobe / ffmpeg)
--------------------------------------------------------------------------------

local function get_video_dimensions(ffprobe_path, video_file)
  local cmd = cmd_quote(ffprobe_path)
    .. " -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "
    .. cmd_quote(video_file)
  local ok, stdout, stderr, rc = exec_capture(cmd)
  if not ok then
    error("ffprobe failed: " .. (trim(stderr) ~= "" and trim(stderr) or ("exit code " .. tostring(rc))))
  end
  local w_str, h_str = stdout:match("(%d+)x(%d+)")
  local vw = tonumber(w_str)
  local vh = tonumber(h_str)
  if not vw or not vh or vw <= 0 or vh <= 0 then
    error("Could not parse video dimensions from ffprobe output: " .. trim(stdout))
  end
  return vw, vh
end

local function extract_frames(ffmpeg_path, video_file, ts_sec, crop_box, full_png, crop_png)
  local ts_str = string.format("%.3f", ts_sec)

  local full_cmd = cmd_quote(ffmpeg_path)
    .. " -y -ss " .. ts_str
    .. " -i " .. cmd_quote(video_file)
    .. " -frames:v 1 " .. cmd_quote(full_png)
  local ok1, _, err1, rc1 = exec_capture(full_cmd)
  if not ok1 then
    error("ffmpeg full-frame extraction failed: " .. (trim(err1) ~= "" and trim(err1) or ("exit code " .. tostring(rc1))))
  end

  local vf = string.format("crop=%d:%d:%d:%d", crop_box.w, crop_box.h, crop_box.x, crop_box.y)
  local crop_cmd = cmd_quote(ffmpeg_path)
    .. " -y -ss " .. ts_str
    .. " -i " .. cmd_quote(video_file)
    .. " -frames:v 1 -vf " .. cmd_quote(vf)
    .. " " .. cmd_quote(crop_png)
  local ok2, _, err2, rc2 = exec_capture(crop_cmd)
  if not ok2 then
    error("ffmpeg crop extraction failed: " .. (trim(err2) ~= "" and trim(err2) or ("exit code " .. tostring(rc2))))
  end
end

--------------------------------------------------------------------------------
-- Multimodal AI Prompt, Invocation & Validation
--------------------------------------------------------------------------------

local function build_typeset_prompt(params)
  local g = params.geom
  local lang_instruction
  if params.target_lang == "Indonesian" then
    lang_instruction = "Translate all visible sign text into natural, concise Indonesian."
  elseif params.target_lang == "English" then
    lang_instruction = "Translate all visible sign text into natural, concise English."
  else
    lang_instruction = "Keep the original sign text verbatim (clean OCR only, no translation)."
  end

  local lines = {
    "You are an expert anime/media ASS (Advanced SubStation Alpha) typesetter.",
    "Inspect the two attached PNG images:",
    "1. Zoomed sign crop: " .. params.crop_png,
    "2. Full video frame: " .. params.full_png,
    "",
    "Canvas & Perspective Geometry:",
    string.format("- PlayRes: %dx%d", params.play_res_x, params.play_res_y),
    string.format("- Quad corners [TL, TR, BR, BL]: [(%.1f, %.1f), (%.1f, %.1f), (%.1f, %.1f), (%.1f, %.1f)]",
      g.tl.x, g.tl.y, g.tr.x, g.tr.y, g.br.x, g.br.y, g.bl.x, g.bl.y),
    string.format("- Projected sign size W x H: %.1f x %.1f px", g.w, g.h),
    string.format("- Precomputed ASS angles: \\frz%s \\fax%s \\frx%s \\fry%s",
      round_fmt(g.frz, 2), round_fmt(g.fax, 4), round_fmt(g.frx, 2), round_fmt(g.fry, 2)),
    "",
    "Task:",
    "- Mode: " .. params.mode,
    "- " .. lang_instruction,
    "- Sample the sign's clean background color inside the masked area as an ASS BGR hex color (&HBBGGRR&, e.g. &HF3F3F3&) for \"mask_color_bgr\".",
    "- Inspect the sign surface for any real visible lighting/color gradient (e.g. overhead lighting shading a plaque from bright top to darker bottom). Only if a visible gradient exists, also output:",
    "  - \"mask_gradient_end_bgr\": ASS BGR hex (&HBBGGRR&) at the bottom/right end of the mask (or \"\" if flat)",
    "  - \"mask_gradient_dir\": \"vertical\" (top-to-bottom), \"horizontal\" (left-to-right), or \"none\"",
    "- Closely inspect the sign's Japanese/original typography & styling in the zoomed crop image and replicate its visual style for each distinct text block (or [] if Mode is \"Cover Mask Only (Layer 0)\"):",
    "  - \"text\": string (use \\N for multi-line breaks matching the sign layout; wrap long translated sentences with \\N so they fit inside the sign's width W without overflowing horizontally)",
    "  - \"font_style\": one of \"sans\", \"sans_rounded\", \"serif\", \"condensed\", \"heavy_display\", \"handwritten\", \"mono\" (Japanese Gothic -> \"sans\", Maru-Gothic / rounded hiragana -> \"sans_rounded\", Mincho / book -> \"serif\", narrow tall lettering -> \"condensed\", thick poster/impact -> \"heavy_display\", brush/pen/chalk/marker -> \"handwritten\", digital/LED/receipt -> \"mono\")",
    "  - \"font_name\": optional specific font name (or \"\" to let font_style pick the best OS font)",
    "  - \"bold\": boolean, \"italic\": boolean",
    "  - \"color_bgr\": primary text color as ASS BGR hex (&HBBGGRR&, e.g. &H111111&)",
    "  - \"gradient_end_color_bgr\": optional ASS BGR hex (&HBBGGRR&) if the text itself has a visible color/lighting gradient (or \"\" if flat)",
    "  - \"gradient_dir\": \"vertical\", \"horizontal\", or \"none\" (only set when a real visible gradient exists on the text)",
    "  - \"border_size\": number (0 if no outline, otherwise outline thickness in script px, e.g. 1.5, 3.0)",
    "  - \"border_color_bgr\": ASS BGR hex (&HBBGGRR&) for outline color when border_size > 0",
    "  - \"shadow_x\": number (0 if no drop shadow; horizontal directional offset in script px)",
    "  - \"shadow_y\": number (0 if no drop shadow; vertical directional offset in script px)",
    "  - \"shadow_color_bgr\": ASS BGR hex (&HBBGGRR&, default \"&H000000&\")",
    "  - \"shadow_alpha\": ASS alpha hex (\"&H00&\"..\"&HFF&\", e.g. \"&H50&\" for soft shadow, \"&H00&\" for hard shadow)",
    "  - \"shadow_blur\": number (blur radius of the drop shadow, e.g. 0 for crisp shadow or 2.5 for soft diffused drop shadow)",
    "  - \"letter_spacing\": number (\\fsp, 0 normal, clamped [-3, 12])",
    "  - \"blur\": number (text edge softness matching video focus, default 0.6, clamped [0.2, 5.0])",
    "  - \"rel_x\": normalized horizontal anchor [0.0..1.0] along TL->TR (maps to libASS \\an7 top-left of the font's ascender/line-height box, NOT visual cap-height)",
    "  - \"rel_y\": normalized vertical anchor [0.0..1.0] along TL->BL (maps to libASS \\an7 top-left of the font's ascender/line-height box; for single-line or top-aligned text inside a tight mask, hug the top edge at 0.00 to 0.06)",
    "  - \"height_ratio\": block height relative to quad H (e.g. 0.35 for a block occupying 35% of quad H). When there are multiple vertically stacked blocks, the sum of their height_ratio values must not exceed 0.85 so blocks fit cleanly without overlapping.",
    "",
    "Strict output rules:",
    "- Output ONLY a raw JSON object with the exact shape:",
    "  {\"mask_color_bgr\": \"&HF3F3F3&\", \"mask_gradient_end_bgr\": \"\", \"mask_gradient_dir\": \"none\", \"blocks\": [{\"text\": string, \"font_style\": string, \"font_name\": string, \"bold\": boolean, \"italic\": boolean, \"color_bgr\": string, \"gradient_end_color_bgr\": \"\", \"gradient_dir\": \"none\", \"border_size\": number, \"border_color_bgr\": string, \"shadow_x\": number, \"shadow_y\": number, \"shadow_color_bgr\": string, \"shadow_alpha\": string, \"shadow_blur\": number, \"letter_spacing\": number, \"blur\": number, \"rel_x\": number, \"rel_y\": number, \"height_ratio\": number}]}",
    "- Do NOT wrap in markdown code fences (no ```json or ```) and do NOT add any commentary.",
  }
  return table.concat(lines, "\n")
end

local function run_cli_capture(cli_name, cmd)
  local ok, stdout, stderr, rc = exec_capture(cmd)
  if not ok then
    local detail = trim(stderr) ~= "" and trim(stderr) or trim(stdout)
    if detail == "" then
      detail = "exit code " .. tostring(rc)
    end
    error(cli_name .. " failed: " .. detail)
  end
  local res = trim(stdout)
  if res == "" then
    error(cli_name .. " returned an empty response")
  end
  return res
end

local function call_agy_multimodal(agy_path, model, prompt, temp_dir)
  local prompt_file = make_temp_file()
  write_file_all(prompt_file, prompt)

  local ok_call, res = pcall(function()
    if IS_WINDOWS then
      local ps_script = table.concat({
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8",
        "$prompt = [System.IO.File]::ReadAllText(" .. ps_single_quote(prompt_file) .. ", [System.Text.Encoding]::UTF8)",
        "& " .. ps_single_quote(agy_path)
          .. " --model " .. ps_single_quote(model)
          .. " --add-dir " .. ps_single_quote(temp_dir)
          .. " -p $prompt --output-format text --disable-slash-commands",
      }, "; ")
      local cmd = "powershell -NoProfile -ExecutionPolicy Bypass -Command " .. win_quote(ps_script)
      return run_cli_capture("agy", cmd)
    else
      local cmd = shell_quote(agy_path)
        .. " --model " .. shell_quote(model)
        .. " --add-dir " .. shell_quote(temp_dir)
        .. " -p \"$(cat " .. shell_quote(prompt_file) .. ")\""
        .. " --output-format text --disable-slash-commands"
      return run_cli_capture("agy", cmd)
    end
  end)
  os.remove(prompt_file)
  if not ok_call then
    error(res)
  end
  return res
end

local function call_gemini_api_multimodal(api_key, prompt, crop_png, full_png)
  local crop_bytes = read_file_all(crop_png)
  local full_bytes = read_file_all(full_png)
  if not crop_bytes or not full_bytes then
    error("Failed to read extracted PNG files for Gemini API")
  end

  local payload_obj = {
    contents = {
      {
        parts = {
          { text = prompt },
          {
            inline_data = {
              mime_type = "image/png",
              data = base64_encode(crop_bytes),
            },
          },
          {
            inline_data = {
              mime_type = "image/png",
              data = base64_encode(full_bytes),
            },
          },
        },
      },
    },
    generationConfig = {
      responseMimeType = "application/json",
    },
  }

  local payload_file = make_temp_file()
  write_file_all(payload_file, json_encode(payload_obj))

  local curl_bin = IS_WINDOWS and "curl.exe" or "curl"
  local url = GEMINI_API_URL .. "?key=" .. api_key
  local cmd = curl_bin
    .. " -sS -w " .. cmd_quote("\\n%{http_code}")
    .. " -X POST -H " .. cmd_quote("Content-Type: application/json")
    .. " -d " .. cmd_quote("@" .. payload_file)
    .. " " .. cmd_quote(url)

  local ok, stdout, stderr, rc = exec_capture(cmd)
  os.remove(payload_file)

  if not ok then
    error("curl failed: " .. (trim(stderr) ~= "" and trim(stderr) or ("exit code " .. tostring(rc))))
  end

  local body, status_str = stdout:match("^(.*)\n(%d%d%d)%s*$")
  if not body then
    error("Unexpected response from Gemini API")
  end
  local status = tonumber(status_str) or 0
  if status < 200 or status >= 300 then
    error("Gemini API HTTP " .. tostring(status) .. ": " .. trim(body))
  end

  local decoded = json_decode(body)
  local text = decoded
    and decoded.candidates
    and decoded.candidates[1]
    and decoded.candidates[1].content
    and decoded.candidates[1].content.parts
    and decoded.candidates[1].content.parts[1]
    and decoded.candidates[1].content.parts[1].text

  if type(text) ~= "string" or trim(text) == "" then
    error("Gemini API returned an empty response")
  end
  return trim(text)
end

local function parse_json_object(raw_text)
  local cleaned = trim(raw_text)
  local inner = cleaned:match("^```[jJ][sS][oO][nN]?%s*\n?(.-)\n?```%s*$")
    or cleaned:match("^```%s*\n?(.-)\n?```%s*$")
  if inner then
    cleaned = trim(inner)
  end

  local ok, parsed = pcall(json_decode, cleaned)
  if ok and type(parsed) == "table" then
    return parsed
  end

  local first_brace = cleaned:find("{", 1, true)
  local last_brace = cleaned:match(".*()%}", 1)
  if first_brace and last_brace and last_brace > first_brace then
    local slice = cleaned:sub(first_brace, last_brace)
    local ok2, parsed2 = pcall(json_decode, slice)
    if ok2 and type(parsed2) == "table" then
      return parsed2
    end
  end

  error("Model response is not valid JSON object")
end

local FONT_MAP_MACOS = {
  sans = "Helvetica Neue",
  sans_rounded = "Arial Rounded MT Bold",
  serif = "Georgia",
  condensed = "DIN Condensed",
  heavy_display = "Impact",
  handwritten = "Marker Felt",
  mono = "Menlo",
}

local FONT_MAP_WINDOWS = {
  sans = "Segoe UI",
  sans_rounded = "Arial Rounded MT Bold",
  serif = "Georgia",
  condensed = "Arial Narrow",
  heavy_display = "Impact",
  handwritten = "Segoe Print",
  mono = "Consolas",
}

local KNOWN_FONTS = {
  ["helvetica neue"] = "Helvetica Neue",
  ["segoe ui"] = "Segoe UI",
  ["arial rounded mt bold"] = "Arial Rounded MT Bold",
  ["georgia"] = "Georgia",
  ["din condensed"] = "DIN Condensed",
  ["arial narrow"] = "Arial Narrow",
  ["impact"] = "Impact",
  ["marker felt"] = "Marker Felt",
  ["segoe print"] = "Segoe Print",
  ["menlo"] = "Menlo",
  ["consolas"] = "Consolas",
  ["verdana"] = "Verdana",
  ["trebuchet ms"] = "Trebuchet MS",
  ["times new roman"] = "Times New Roman",
  ["courier new"] = "Courier New",
  ["comic sans ms"] = "Comic Sans MS",
  ["tahoma"] = "Tahoma",
  ["calibri"] = "Calibri",
  ["futura"] = "Futura",
  ["avenir"] = "Avenir",
  ["palatino"] = "Palatino",
  ["rounded mplus 1c"] = "Rounded Mplus 1c",
}

local GOOGLE_FONTS_BASE = "https://raw.githubusercontent.com/google/fonts/main/"

local GOOGLE_FONTS_CATALOG = {
  sans = {
    font_name = "Lato",
    files = {
      { file = "Lato-Regular.ttf", path = "ofl/lato/Lato-Regular.ttf" },
      { file = "Lato-Bold.ttf", path = "ofl/lato/Lato-Bold.ttf" },
    },
  },
  sans_rounded = {
    font_name = "Rounded Mplus 1c",
    files = {
      { file = "MPLUSRounded1c-Regular.ttf", path = "ofl/mplusrounded1c/MPLUSRounded1c-Regular.ttf" },
      { file = "MPLUSRounded1c-Bold.ttf", path = "ofl/mplusrounded1c/MPLUSRounded1c-Bold.ttf" },
    },
  },
  serif = {
    font_name = "PT Serif",
    files = {
      { file = "PT_Serif-Web-Regular.ttf", path = "ofl/ptserif/PT_Serif-Web-Regular.ttf" },
      { file = "PT_Serif-Web-Bold.ttf", path = "ofl/ptserif/PT_Serif-Web-Bold.ttf" },
    },
  },
  condensed = {
    font_name = "Bebas Neue",
    files = {
      { file = "BebasNeue-Regular.ttf", path = "ofl/bebasneue/BebasNeue-Regular.ttf" },
    },
  },
  heavy_display = {
    font_name = "Anton",
    files = {
      { file = "Anton-Regular.ttf", path = "ofl/anton/Anton-Regular.ttf" },
    },
  },
  handwritten = {
    font_name = "Patrick Hand",
    files = {
      { file = "PatrickHand-Regular.ttf", path = "ofl/patrickhand/PatrickHand-Regular.ttf" },
    },
  },
  mono = {
    font_name = "Share Tech Mono",
    files = {
      { file = "ShareTechMono-Regular.ttf", path = "ofl/sharetechmono/ShareTechMono-Regular.ttf" },
    },
  },
}

local function non_empty_file_exists(path)
  if not path or path == "" then
    return false
  end
  local f = io.open(path, "rb")
  if not f then
    return false
  end
  local size = f:seek("end") or 0
  f:close()
  return size > 0
end

local function dir_exists(path)
  if not path or path == "" then
    return false
  end
  if IS_WINDOWS then
    local rc = os.execute("if exist " .. win_quote(path .. "\\") .. " (exit 0) else (exit 1)")
    return rc == true or rc == 0
  end
  local rc = os.execute("test -d " .. shell_quote(path))
  return rc == true or rc == 0
end

local function ensure_dir(dir)
  if not dir or dir == "" then
    return false
  end
  if IS_WINDOWS then
    local rc = os.execute("if not exist " .. win_quote(dir) .. " mkdir " .. win_quote(dir))
    return rc == true or rc == 0
  end
  local rc = os.execute("mkdir -p " .. shell_quote(dir))
  return rc == true or rc == 0
end

local function get_os_fonts_dirs()
  if IS_WINDOWS then
    local local_appdata = os.getenv("LOCALAPPDATA") or ""
    local user_dir = local_appdata ~= "" and (local_appdata .. "\\Microsoft\\Windows\\Fonts") or ""
    return user_dir, { "C:\\Windows\\Fonts" }
  end
  local home = os.getenv("HOME") or ""
  if dir_exists("/Library/Fonts") then
    -- macOS
    local user_dir = home ~= "" and (home .. "/Library/Fonts") or ""
    return user_dir, { "/Library/Fonts" }
  end
  -- Linux
  local user_dir = home ~= "" and (home .. "/.local/share/fonts") or ""
  return user_dir, { "/usr/share/fonts", "/usr/local/share/fonts" }
end

local function u16be(data, pos)
  local b1, b2 = data:byte(pos, pos + 1)
  if not b1 or not b2 then return 0 end
  return b1 * 256 + b2
end

local function u32be(data, pos)
  local b1, b2, b3, b4 = data:byte(pos, pos + 3)
  if not b1 or not b2 or not b3 or not b4 then return 0 end
  return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

local function decode_ttf_name_bytes(data, s_pos, len, pid)
  if s_pos < 1 or len <= 0 or s_pos + len - 1 > #data then
    return nil
  end
  local out = {}
  if pid == 3 or pid == 0 then
    for p = s_pos, s_pos + len - 2, 2 do
      local cp = u16be(data, p)
      if cp >= 32 then
        local ok_u, utf8 = pcall(codepoint_to_utf8, cp)
        if ok_u and utf8 then
          out[#out + 1] = utf8
        end
      end
    end
  elseif pid == 1 then
    for p = s_pos, s_pos + len - 1 do
      local b = data:byte(p)
      if b and b >= 32 then
        out[#out + 1] = string.char(b)
      end
    end
  else
    return nil
  end
  local res = trim(table.concat(out))
  if res == "" then return nil end
  return res
end

local function read_ttf_family_name(ttf_path)
  local ok, result = pcall(function()
    local data = read_file_all(ttf_path)
    if type(data) ~= "string" or #data < 12 then
      return nil
    end

    local num_tables = u16be(data, 5)
    local name_off = nil
    for i = 0, num_tables - 1 do
      local rec = 13 + i * 16
      if rec + 15 > #data then break end
      if data:sub(rec, rec + 3) == "name" then
        name_off = u32be(data, rec + 8)
        break
      end
    end

    if not name_off or name_off + 6 > #data then
      return nil
    end

    local count = u16be(data, name_off + 3)
    local str_storage = name_off + u16be(data, name_off + 5)

    local best_1_3, best_1_1, best_1_0, best_16_3, best_16_1
    for i = 0, count - 1 do
      local r = (name_off + 7) + i * 12
      if r + 11 > #data then break end
      local pid = u16be(data, r)
      local nid = u16be(data, r + 6)
      local len = u16be(data, r + 8)
      local off = u16be(data, r + 10)
      if nid == 1 or nid == 16 then
        local s_pos = str_storage + off + 1
        local decoded = decode_ttf_name_bytes(data, s_pos, len, pid)
        if decoded then
          if nid == 1 and pid == 3 and not best_1_3 then best_1_3 = decoded
          elseif nid == 1 and pid == 1 and not best_1_1 then best_1_1 = decoded
          elseif nid == 1 and pid == 0 and not best_1_0 then best_1_0 = decoded
          elseif nid == 16 and pid == 3 and not best_16_3 then best_16_3 = decoded
          elseif nid == 16 and pid == 1 and not best_16_1 then best_16_1 = decoded
          end
        end
      end
    end

    return best_1_3 or best_1_1 or best_1_0 or best_16_3 or best_16_1
  end)

  if not ok then
    return nil
  end
  return result
end

local function ensure_google_font(font_style, script_dir)
  local style_key = trim(font_style or ""):lower()
  local entry = GOOGLE_FONTS_CATALOG[style_key] or GOOGLE_FONTS_CATALOG.sans
  if not entry then
    return nil, {}, nil, nil
  end

  local user_fonts_dir, sys_fonts_dirs = get_os_fonts_dirs()
  if not user_fonts_dir or user_fonts_dir == "" then
    return nil, {}, nil, nil
  end

  local sep = IS_WINDOWS and "\\" or "/"
  local curl_bin = IS_WINDOWS and "curl.exe" or "curl"
  local downloaded_files = {}
  local exported_dir = nil
  local resolved_ttf_path = nil
  local all_ok = true

  for _, fentry in ipairs(entry.files) do
    local installed_path = nil
    local user_dest = user_fonts_dir .. sep .. fentry.file

    if non_empty_file_exists(user_dest) then
      installed_path = user_dest
    else
      for _, sys_dir in ipairs(sys_fonts_dirs) do
        local sys_dest = sys_dir .. sep .. fentry.file
        if non_empty_file_exists(sys_dest) then
          installed_path = sys_dest
          break
        end
      end
    end

    if not installed_path then
      ensure_dir(user_fonts_dir)
      local url = GOOGLE_FONTS_BASE .. fentry.path
      local cmd = curl_bin .. " -fsSL -o " .. cmd_quote(user_dest) .. " " .. cmd_quote(url)
      local ok = exec_capture(cmd)
      if ok and non_empty_file_exists(user_dest) then
        installed_path = user_dest
        downloaded_files[#downloaded_files + 1] = fentry.file
      else
        os.remove(user_dest)
        all_ok = false
      end
    end

    if installed_path and not resolved_ttf_path then
      resolved_ttf_path = installed_path
    end

    if installed_path and script_dir and script_dir ~= "" and script_dir ~= "?script" then
      local fonts_export_dir = script_dir:gsub("[\\/]+$", "") .. sep .. "fonts"
      ensure_dir(fonts_export_dir)
      local export_dest = fonts_export_dir .. sep .. fentry.file
      if not non_empty_file_exists(export_dest) then
        local bytes = read_file_all(installed_path)
        if bytes and #bytes > 0 then
          local ok_copy = pcall(write_file_all, export_dest, bytes)
          if ok_copy then
            exported_dir = fonts_export_dir
          end
        end
      else
        exported_dir = fonts_export_dir
      end
    end
  end

  if not IS_WINDOWS and #downloaded_files > 0 then
    local fc_cache = find_cli("fc-cache")
    if fc_cache then
      exec_capture(cmd_quote(fc_cache) .. " -f")
    end
  end

  if not all_ok then
    return nil, {}, user_fonts_dir, exported_dir
  end

  local ttf_family = resolved_ttf_path and read_ttf_family_name(resolved_ttf_path) or nil
  local final_font_name = (ttf_family and ttf_family ~= "") and ttf_family or entry.font_name
  return final_font_name, downloaded_files, user_fonts_dir, exported_dir
end

local function resolve_font_name(font_style, suggested_font)
  local sug = trim(suggested_font or "")
  local sug_lower = sug:lower()
  if sug ~= "" and sug_lower ~= "arial" and KNOWN_FONTS[sug_lower] then
    return KNOWN_FONTS[sug_lower]
  end

  local style_key = trim(font_style or ""):lower()
  local map = IS_WINDOWS and FONT_MAP_WINDOWS or FONT_MAP_MACOS
  return map[style_key] or map.sans
end

local function normalize_ass_color(c, fallback)
  local s = trim(tostring(c or "")):upper()
  local hex = s:match("^&?H?([0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F])&?$")
  if hex then
    return "&H" .. hex .. "&"
  end
  return fallback
end

local function normalize_ass_alpha(a, fallback)
  local s = trim(tostring(a or "")):upper()
  local hex = s:match("^&?H?([0-9A-F][0-9A-F])&?$")
  if hex then
    return "&H" .. hex .. "&"
  end
  return fallback
end

local function parse_bgr(bgr_str)
  local s = trim(tostring(bgr_str or "")):upper()
  local bb, gg, rr = s:match("^&?H?([0-9A-F][0-9A-F])([0-9A-F][0-9A-F])([0-9A-F][0-9A-F])&?$")
  if not bb then
    return nil
  end
  return tonumber(rr, 16), tonumber(gg, 16), tonumber(bb, 16)
end

local function format_bgr(r, g, b)
  local cr = math.floor(clamp(r or 0, 0, 255) + 0.5)
  local cg = math.floor(clamp(g or 0, 0, 255) + 0.5)
  local cb = math.floor(clamp(b or 0, 0, 255) + 0.5)
  return string.format("&H%02X%02X%02X&", cb, cg, cr)
end

local function color_max_diff(bgr1, bgr2)
  local r1, g1, b1 = parse_bgr(bgr1)
  local r2, g2, b2 = parse_bgr(bgr2)
  if not r1 or not r2 then
    return 0
  end
  return math.max(math.abs(r1 - r2), math.abs(g1 - g2), math.abs(b1 - b2))
end

local function lerp_bgr(bgr1, bgr2, t)
  local r1, g1, b1 = parse_bgr(bgr1)
  local r2, g2, b2 = parse_bgr(bgr2)
  if not r1 or not r2 then
    return bgr1
  end
  local u = clamp(t or 0, 0, 1)
  return format_bgr(r1 + (r2 - r1) * u, g1 + (g2 - g1) * u, b1 + (b2 - b1) * u)
end

local function normalize_grad_dir(d)
  local s = trim(tostring(d or "")):lower()
  if s == "vertical" or s == "horizontal" then
    return s
  end
  return "none"
end

local function build_gradient_clips(bbox, dir, strip_px, outer_pad)
  local step_px = math.floor(clamp(tonumber(strip_px) or 6, 2, 30) + 0.5)
  local pad = tonumber(outer_pad) or 8
  local x1 = math.floor(bbox.min_x - pad)
  local y1 = math.floor(bbox.min_y - pad)
  local x2 = math.ceil(bbox.max_x + pad)
  local y2 = math.ceil(bbox.max_y + pad)

  local is_vert = (dir == "vertical")
  local span_start = is_vert and math.floor(bbox.min_y) or math.floor(bbox.min_x)
  local span_end = is_vert and math.ceil(bbox.max_y) or math.ceil(bbox.max_x)
  local span_len = math.max(2, span_end - span_start)
  local num_strips = math.max(2, math.min(120, math.ceil(span_len / step_px)))

  local clips = {}
  for j = 1, num_strips do
    local t = (j - 1) / (num_strips - 1)
    local edge_prev = (j == 1)
      and (is_vert and y1 or x1)
      or math.floor(span_start + (j - 1) * span_len / num_strips + 0.5)
    local edge_next = (j == num_strips)
      and (is_vert and y2 or x2)
      or math.floor(span_start + j * span_len / num_strips + 0.5)

    local cx1, cy1, cx2, cy2
    if is_vert then
      cx1, cy1, cx2, cy2 = x1, edge_prev, x2, edge_next
    else
      cx1, cy1, cx2, cy2 = edge_prev, y1, edge_next, y2
    end
    clips[j] = {
      clip_tag = string.format("\\clip(%d,%d,%d,%d)", cx1, cy1, cx2, cy2),
      t = t,
    }
  end
  return clips
end

local function median_num(arr)
  local copy = {}
  for i = 1, #arr do
    copy[i] = arr[i]
  end
  table.sort(copy)
  local n = #copy
  if n == 0 then return 0 end
  if n % 2 == 1 then
    return copy[math.floor(n / 2) + 1]
  end
  return (copy[n / 2] + copy[n / 2 + 1]) / 2
end

local function lerp_rgb_stops(stops, t)
  if not stops or #stops == 0 then
    return "&HF3F3F3&"
  end
  if #stops == 1 then
    return format_bgr(stops[1].r, stops[1].g, stops[1].b)
  end
  local u = clamp(t or 0, 0, 1)
  local pos = u * (#stops - 1)
  local idx = math.min(#stops - 1, math.floor(pos) + 1)
  local frac = pos - (idx - 1)
  local s1 = stops[idx]
  local s2 = stops[idx + 1]
  return format_bgr(
    s1.r + (s2.r - s1.r) * frac,
    s1.g + (s2.g - s1.g) * frac,
    s1.b + (s2.b - s1.b) * frac
  )
end

local function max_stops_span(stops)
  local max_d = 0
  for i = 1, #stops do
    for j = i + 1, #stops do
      local d = math.max(
        math.abs(stops[i].r - stops[j].r),
        math.abs(stops[i].g - stops[j].g),
        math.abs(stops[i].b - stops[j].b)
      )
      if d > max_d then max_d = d end
    end
  end
  return max_d
end

local function sample_mask_gradient(ffmpeg_path, full_png, geom, play_res_x, play_res_y, gradient_mode)
  local raw_tmp = make_temp_file()
  os.remove(raw_tmp)
  local raw_path = raw_tmp .. ".rgb"

  local ok_read, raw_bytes = pcall(function()
    local cmd = cmd_quote(ffmpeg_path)
      .. " -v error -y -i " .. cmd_quote(full_png)
      .. " -vf scale=256:144 -f rawvideo -pix_fmt rgb24 "
      .. cmd_quote(raw_path)
    local ok = exec_capture(cmd)
    if not ok then
      error("ffmpeg rawvideo scale failed")
    end
    return read_file_all(raw_path)
  end)
  os.remove(raw_path)

  if not ok_read or type(raw_bytes) ~= "string" or #raw_bytes < 256 * 144 * 3 then
    error("Failed to sample 256x144 RGB24 pixels from video frame")
  end

  local function sample_rgb(nx, ny)
    local px = math.floor(clamp(nx, 0, 1) * 255 + 0.5)
    local py = math.floor(clamp(ny, 0, 1) * 143 + 0.5)
    local off = (py * 256 + px) * 3 + 1
    local r, g, b = raw_bytes:byte(off, off + 2)
    return r or 0, g or 0, b or 0
  end

  local tl = { x = geom.tl.x / play_res_x, y = geom.tl.y / play_res_y }
  local tr = { x = geom.tr.x / play_res_x, y = geom.tr.y / play_res_y }
  local br = { x = geom.br.x / play_res_x, y = geom.br.y / play_res_y }
  local bl = { x = geom.bl.x / play_res_x, y = geom.bl.y / play_res_y }

  local function bilerp_uv(u, v)
    local w_tl = (1 - u) * (1 - v)
    local w_tr = u * (1 - v)
    local w_br = u * v
    local w_bl = (1 - u) * v
    return w_tl * tl.x + w_tr * tr.x + w_br * br.x + w_bl * bl.x,
           w_tl * tl.y + w_tr * tr.y + w_br * br.y + w_bl * bl.y
  end

  -- Sample 15x15 grid inside [TL, TR, BR, BL]
  local samples = {}
  local hist = {}
  for iu = 0, 14 do
    local u = 0.05 + (iu / 14) * 0.90
    for iv = 0, 14 do
      local v = 0.05 + (iv / 14) * 0.90
      local nx, ny = bilerp_uv(u, v)
      local r, g, b = sample_rgb(nx, ny)
      local luma = 0.299 * r + 0.587 * g + 0.114 * b
      local bin = math.floor(luma / 12)
      hist[bin] = (hist[bin] or 0) + 1
      samples[#samples + 1] = { nx = nx, ny = ny, r = r, g = g, b = b, luma = luma }
    end
  end

  -- Mode bin in 12-unit luma histogram to filter out ink/text/borders
  local best_bin, best_cnt = 0, -1
  for bin, cnt in pairs(hist) do
    if cnt > best_cnt then
      best_cnt = cnt
      best_bin = bin
    end
  end
  local mode_luma = best_bin * 12 + 6

  local bg = {}
  for _, s in ipairs(samples) do
    if math.abs(s.luma - mode_luma) <= 45 then
      bg[#bg + 1] = s
    end
  end
  if #bg < 15 then
    bg = samples
  end

  local bg_r, bg_g, bg_b = {}, {}, {}
  local sum_x, sum_y, sum_l = 0, 0, 0
  local min_x, max_x = math.huge, -math.huge
  local min_y, max_y = math.huge, -math.huge
  for i, s in ipairs(bg) do
    bg_r[i] = s.r
    bg_g[i] = s.g
    bg_b[i] = s.b
    sum_x = sum_x + s.nx
    sum_y = sum_y + s.ny
    sum_l = sum_l + s.luma
    if s.nx < min_x then min_x = s.nx end
    if s.nx > max_x then max_x = s.nx end
    if s.ny < min_y then min_y = s.ny end
    if s.ny > max_y then max_y = s.ny end
  end

  local flat_rgb = { r = median_num(bg_r), g = median_num(bg_g), b = median_num(bg_b) }
  local flat_bgr = format_bgr(flat_rgb.r, flat_rgb.g, flat_rgb.b)

  if gradient_mode == "Off" then
    return {
      dir = "none",
      stops = nil,
      span = 0,
      flat_bgr = flat_bgr,
      flat_rgb = flat_rgb,
    }
  end

  -- 2D plane regression L = a*nx + b*ny + c on bg
  local n_bg = #bg
  local mean_x, mean_y, mean_l = sum_x / n_bg, sum_y / n_bg, sum_l / n_bg
  local sxx, syy, sxy, sxl, syl = 0, 0, 0, 0, 0
  for _, s in ipairs(bg) do
    local dx = s.nx - mean_x
    local dy = s.ny - mean_y
    local dl = s.luma - mean_l
    sxx = sxx + dx * dx
    syy = syy + dy * dy
    sxy = sxy + dx * dy
    sxl = sxl + dx * dl
    syl = syl + dy * dl
  end

  local det = sxx * syy - sxy * sxy
  local dH, dV = nil, nil
  if math.abs(det) > 1e-12 then
    local a = (syy * sxl - sxy * syl) / det
    local b = (sxx * syl - sxy * sxl) / det
    dH = math.abs(a * (max_x - min_x))
    dV = math.abs(b * (max_y - min_y))
  end

  -- Bucket bg into 5 equal screen-X and screen-Y buckets
  local function build_buckets(is_horiz)
    local lo = is_horiz and min_x or min_y
    local hi = is_horiz and max_x or max_y
    local span_coord = hi - lo
    local buckets = {}
    for k = 1, 5 do
      buckets[k] = { r = {}, g = {}, b = {} }
    end
    for _, s in ipairs(bg) do
      local coord = is_horiz and s.nx or s.ny
      local frac = (span_coord > 1e-9) and ((coord - lo) / span_coord) or 0.5
      local b_idx = math.max(1, math.min(5, math.floor(frac * 5) + 1))
      local bk = buckets[b_idx]
      bk.r[#bk.r + 1] = s.r
      bk.g[#bk.g + 1] = s.g
      bk.b[#bk.b + 1] = s.b
    end
    local stops = {}
    for k = 1, 5 do
      local bk = buckets[k]
      if #bk.r > 0 then
        stops[k] = { r = median_num(bk.r), g = median_num(bk.g), b = median_num(bk.b) }
      else
        stops[k] = { r = flat_rgb.r, g = flat_rgb.g, b = flat_rgb.b }
      end
    end
    return stops
  end

  local h_stops = build_buckets(true)
  local v_stops = build_buckets(false)
  local h_span = max_stops_span(h_stops)
  local v_span = max_stops_span(v_stops)

  if gradient_mode == "Horizontal" then
    if h_span < 4 then
      return { dir = "none", stops = nil, span = h_span, flat_bgr = flat_bgr, flat_rgb = flat_rgb }
    end
    return { dir = "horizontal", stops = h_stops, span = h_span, flat_bgr = flat_bgr, flat_rgb = flat_rgb }
  elseif gradient_mode == "Vertical" then
    if v_span < 4 then
      return { dir = "none", stops = nil, span = v_span, flat_bgr = flat_bgr, flat_rgb = flat_rgb }
    end
    return { dir = "vertical", stops = v_stops, span = v_span, flat_bgr = flat_bgr, flat_rgb = flat_rgb }
  end

  -- Auto mode
  local chosen
  if dH and dV then
    chosen = (dH >= dV) and "horizontal" or "vertical"
  else
    chosen = (h_span >= v_span) and "horizontal" or "vertical"
  end

  local chosen_stops = (chosen == "horizontal") and h_stops or v_stops
  local chosen_span = (chosen == "horizontal") and h_span or v_span
  local chosen_d = (chosen == "horizontal") and (dH or 0) or (dV or 0)

  if math.max(chosen_span, chosen_d) >= 6 then
    return {
      dir = chosen,
      stops = chosen_stops,
      span = chosen_span,
      flat_bgr = flat_bgr,
      flat_rgb = flat_rgb,
    }
  end

  return {
    dir = "none",
    stops = nil,
    span = chosen_span,
    flat_bgr = flat_bgr,
    flat_rgb = flat_rgb,
  }
end

local function validate_typeset_response(parsed, mode)
  if type(parsed) ~= "table" then
    error("Parsed response is not a JSON object")
  end
  local mask_color = normalize_ass_color(parsed.mask_color_bgr, "&HF3F3F3&")
  local mask_grad_end = normalize_ass_color(parsed.mask_gradient_end_bgr, nil)
  local mask_grad_dir = normalize_grad_dir(parsed.mask_gradient_dir)
  local blocks = parsed.blocks
  if mode == "Cover Mask Only (Layer 0)" then
    blocks = blocks or {}
  elseif type(blocks) ~= "table" then
    error("Missing 'blocks' array in AI response")
  end

  local out_blocks = {}
  if mode ~= "Cover Mask Only (Layer 0)" then
    for i = 1, #blocks do
      local b = blocks[i]
      if type(b) ~= "table" or type(b.text) ~= "string" then
        error("Invalid block at index " .. tostring(i))
      end
      out_blocks[#out_blocks + 1] = {
        text = b.text,
        color_bgr = normalize_ass_color(b.color_bgr, "&H111111&"),
        gradient_end_color_bgr = normalize_ass_color(b.gradient_end_color_bgr, nil),
        gradient_dir = normalize_grad_dir(b.gradient_dir),
        font_style = trim(b.font_style or ""):lower(),
        font_name = trim(b.font_name or ""),
        bold = (b.bold == true),
        italic = (b.italic == true),
        border_size = clamp(tonumber(b.border_size) or 0, 0, 20),
        border_color_bgr = normalize_ass_color(b.border_color_bgr, "&H000000&"),
        shadow_x = clamp(tonumber(b.shadow_x) or 0, -30, 30),
        shadow_y = clamp(tonumber(b.shadow_y) or 0, -30, 30),
        shadow_color_bgr = normalize_ass_color(b.shadow_color_bgr, "&H000000&"),
        shadow_alpha = normalize_ass_alpha(b.shadow_alpha, "&H00&"),
        shadow_blur = clamp(tonumber(b.shadow_blur) or 0, 0, 20),
        letter_spacing = clamp(tonumber(b.letter_spacing) or 0, -3, 12),
        blur = clamp(tonumber(b.blur) or 0.6, 0.2, 5.0),
        rel_x = tonumber(b.rel_x) or 0.1,
        rel_y = tonumber(b.rel_y) or 0.1,
        height_ratio = tonumber(b.height_ratio) or 0.35,
      }
    end
  end

  return {
    mask_color_bgr = mask_color,
    mask_gradient_end_bgr = mask_grad_end,
    mask_gradient_dir = mask_grad_dir,
    blocks = out_blocks,
  }
end

local function request_ai_typeset(agy_path, model, api_key, prompt, crop_png, full_png)
  local temp_dir = dirname(crop_png)
  local last_err = "Unknown error"

  for _ = 1, MAX_ATTEMPTS do
    local ok, res = pcall(function()
      local errors = {}
      if agy_path then
        local ok_agy, raw_agy = pcall(call_agy_multimodal, agy_path, model, prompt, temp_dir)
        if ok_agy then
          return raw_agy
        end
        errors[#errors + 1] = tostring(raw_agy)
      else
        errors[#errors + 1] = "agy binary not found"
      end

      if api_key ~= "" then
        local ok_api, raw_api = pcall(call_gemini_api_multimodal, api_key, prompt, crop_png, full_png)
        if ok_api then
          return raw_api
        end
        errors[#errors + 1] = tostring(raw_api)
      end

      error(table.concat(errors, " | "))
    end)

    if ok then
      return res
    end
    last_err = tostring(res)
  end

  error("AI typeset request failed after " .. MAX_ATTEMPTS .. " attempts: " .. last_err)
end

--------------------------------------------------------------------------------
-- Aegisub Macro Entry Point
--------------------------------------------------------------------------------

local function show_message(msg)
  aegisub.dialog.display({
    { class = "label", label = msg, x = 0, y = 0, width = 1, height = 1 },
  }, { "OK" })
end

local function read_play_res(subtitles)
  local rx, ry = 1280, 720
  for i = 1, #subtitles do
    local line = subtitles[i]
    if line.class == "info" then
      local k = (line.key or ""):lower()
      if k == "playresx" then
        local v = tonumber(line.value)
        if v and v > 0 then rx = v end
      elseif k == "playresy" then
        local v = tonumber(line.value)
        if v and v > 0 then ry = v end
      end
    elseif line.class == "dialogue" then
      break
    end
  end
  return rx, ry
end

local function is_absolute_path(p)
  if p == "" then return false end
  if p:sub(1, 1) == "/" or p:sub(1, 1) == "\\" then
    return true
  end
  if p:match("^[A-Za-z]:[\\/]") then
    return true
  end
  return false
end

local function resolve_video_file(subtitles, props)
  local video_file = trim(props and props.video_file or "")
  if video_file == "" then
    for i = 1, #subtitles do
      local line = subtitles[i]
      if line.class == "info" and (line.key or ""):lower() == "video file" then
        local v = trim(line.value or "")
        if v ~= "" then
          video_file = v
          break
        end
      end
    end
  end

  if video_file ~= "" and not is_absolute_path(video_file) and aegisub.decode_path then
    local ok, script_dir = pcall(aegisub.decode_path, "?script")
    if ok and type(script_dir) == "string" then
      script_dir = trim(script_dir)
      if script_dir ~= "" and script_dir ~= "?script" then
        local sep = IS_WINDOWS and "\\" or "/"
        script_dir = script_dir:gsub("[\\/]+$", "")
        video_file = script_dir .. sep .. video_file
      end
    end
  end

  return video_file
end

local function measure_block_at_fs100(subtitles, orig_line, font_name, bold, lines_arr)
  local style_name = (orig_line and orig_line.style) or "Default"
  local style_tbl = nil
  for i = 1, #subtitles do
    local l = subtitles[i]
    if l.class == "style" and (l.name or "") == style_name then
      style_tbl = {}
      for k, v in pairs(l) do
        style_tbl[k] = v
      end
      break
    elseif l.class == "dialogue" then
      break
    end
  end

  if not style_tbl then
    style_tbl = {
      class = "style",
      name = style_name,
      italic = false,
      underline = false,
      strikeout = false,
      angle = 0,
      borderstyle = 1,
      margin_l = 0,
      margin_r = 0,
      margin_t = 0,
      margin_b = 0,
      encoding = 1,
    }
  end

  style_tbl.fontname = font_name
  style_tbl.fontsize = 100
  style_tbl.bold = bold
  style_tbl.scale_x = 100
  style_tbl.scale_y = 100
  style_tbl.spacing = 0
  style_tbl.outline = 0
  style_tbl.shadow = 0
  style_tbl.align = 7

  if type(aegisub.text_extents) == "function" then
    local max_w = 0
    local max_h = 0
    local all_ok = true
    for _, line_text in ipairs(lines_arr) do
      local ok, w, h = pcall(aegisub.text_extents, style_tbl, line_text)
      if ok and type(w) == "number" and type(h) == "number" then
        if w > max_w then max_w = w end
        if h > max_h then max_h = h end
      else
        all_ok = false
        break
      end
    end
    if all_ok and max_w > 0 then
      return max_w, (max_h > 0 and max_h or 100)
    end
  end

  -- Proportional fallback when aegisub.text_extents is unavailable
  local bold_mul = bold and 1.08 or 1.0
  local max_w100 = 0
  for _, line_text in ipairs(lines_arr) do
    local sum_w = 0
    for ch in line_text:gmatch("[^\128-\191][\128-\191]*") do
      if ch:match("^[ilI1%.,:;'|! ]$") then
        sum_w = sum_w + 0.28
      elseif ch == "M" or ch == "W" or ch == "@" or ch == "#" or ch == "●" then
        sum_w = sum_w + 0.85
      else
        sum_w = sum_w + 0.48
      end
    end
    local w100 = sum_w * bold_mul * 100
    if w100 > max_w100 then
      max_w100 = w100
    end
  end
  return math.max(10, max_w100), 100
end

local function run_auto_typeset(subtitles, selected_lines, active_line)
  local props = aegisub.project_properties()
  local initial_video_file = resolve_video_file(subtitles, props)

  local target_idx = (selected_lines and selected_lines[1]) or active_line
  if not target_idx or not subtitles[target_idx] then
    show_message("Please select or activate a dialogue line containing {\\clip(m ...)}.")
    return
  end

  local orig_line = subtitles[target_idx]
  if orig_line.class ~= "dialogue" then
    show_message("The selected line is not a dialogue line.")
    return
  end

  local clip_path, vertices = parse_clip_vertices(orig_line.text or "")
  if not clip_path or not vertices then
    show_message("Selected line does not contain a valid {\\clip(m ...)} polygon with at least 3 vertices.")
    return
  end

  local ffmpeg_path = find_cli("ffmpeg")
  local ffprobe_path = find_cli("ffprobe")
  if not ffmpeg_path or not ffprobe_path then
    show_message("ffmpeg and ffprobe are required on PATH (or standard install locations) for Takarir AI: Auto-Typeset.")
    return
  end

  local agy_path = find_cli("agy")
  local env_api_key = os.getenv("GEMINI_API_KEY") or ""
  local can_browse = type(aegisub.dialog.open) == "function"
  local buttons = can_browse and { "Auto-Typeset", "Browse Video...", "Cancel" } or { "Auto-Typeset", "Cancel" }

  local state = {
    video_file = initial_video_file,
    target_lang = TARGET_LANGUAGES[1],
    mode = MODES[1],
    model = MODELS[1],
    mask_blur = 1.4,
    auto_style = true,
    download_fonts = true,
    gradient_mode = GRADIENT_MODES[1],
    gradient_strip = 6,
    api_key = env_api_key,
  }

  local btn, res
  while true do
    local dialog = {
      {
        class = "label",
        label = "Backend: " .. (agy_path and ("agy (" .. agy_path .. ")") or "agy not found (will use GEMINI_API_KEY if provided)"),
        x = 0, y = 0, width = 2, height = 1,
      },
      { class = "label", label = "Video File:", x = 0, y = 1, width = 1, height = 1 },
      { class = "edit", name = "video_file", value = state.video_file, x = 1, y = 1, width = 1, height = 1 },
      { class = "label", label = "Target Language:", x = 0, y = 2, width = 1, height = 1 },
      { class = "dropdown", name = "target_lang", items = TARGET_LANGUAGES, value = state.target_lang, x = 1, y = 2, width = 1, height = 1 },
      { class = "label", label = "Mode:", x = 0, y = 3, width = 1, height = 1 },
      { class = "dropdown", name = "mode", items = MODES, value = state.mode, x = 1, y = 3, width = 1, height = 1 },
      { class = "label", label = "Model (agy):", x = 0, y = 4, width = 1, height = 1 },
      { class = "dropdown", name = "model", items = MODELS, value = state.model, x = 1, y = 4, width = 1, height = 1 },
      { class = "label", label = "Mask Edge Blur:", x = 0, y = 5, width = 1, height = 1 },
      { class = "floatedit", name = "mask_blur", value = state.mask_blur, min = 0.0, max = 20.0, step = 0.1, x = 1, y = 5, width = 1, height = 1 },
      { class = "checkbox", name = "auto_style", label = "Auto-match font, outline & shadow", value = state.auto_style, x = 0, y = 6, width = 2, height = 1 },
      { class = "checkbox", name = "download_fonts", label = "Auto-download Google Fonts (install + fonts/)", value = state.download_fonts, x = 0, y = 7, width = 2, height = 1 },
      { class = "label", label = "Gradient:", x = 0, y = 8, width = 1, height = 1 },
      { class = "dropdown", name = "gradient_mode", items = GRADIENT_MODES, value = state.gradient_mode, x = 1, y = 8, width = 1, height = 1 },
      { class = "label", label = "Gradient strip (px):", x = 0, y = 9, width = 1, height = 1 },
      { class = "intedit", name = "gradient_strip", value = state.gradient_strip, min = 2, max = 30, x = 1, y = 9, width = 1, height = 1 },
      { class = "label", label = "GEMINI_API_KEY (optional fallback):", x = 0, y = 10, width = 1, height = 1 },
      { class = "edit", name = "api_key", value = state.api_key, x = 1, y = 10, width = 1, height = 1 },
    }

    btn, res = aegisub.dialog.display(dialog, buttons)
    if not btn or btn == "Cancel" then
      return
    end

    state.video_file = trim(res.video_file or "")
    state.target_lang = res.target_lang or state.target_lang
    state.mode = res.mode or state.mode
    state.model = res.model or state.model
    state.mask_blur = tonumber(res.mask_blur) or state.mask_blur
    state.auto_style = (res.auto_style ~= false)
    state.download_fonts = (res.download_fonts ~= false)
    state.gradient_mode = res.gradient_mode or state.gradient_mode
    state.gradient_strip = math.floor(clamp(tonumber(res.gradient_strip) or state.gradient_strip, 2, 30) + 0.5)
    state.api_key = res.api_key or state.api_key

    if btn == "Browse Video..." and can_browse then
      local chosen = aegisub.dialog.open(
        "Select Video File",
        "",
        "",
        "Video files (*.mkv;*.mp4;*.avi;*.mov;*.webm)|*.mkv;*.mp4;*.avi;*.mov;*.webm|All files (*.*)|*.*",
        false,
        true
      )
      if chosen and trim(chosen) ~= "" then
        state.video_file = trim(chosen)
      end
    elseif btn == "Auto-Typeset" then
      break
    end
  end

  local video_file = state.video_file
  if video_file == "" then
    show_message("No video file specified. Please load a video in Aegisub or select one via Browse Video...")
    return
  end

  local api_key = trim(res.api_key or "")
  if not agy_path and api_key == "" then
    show_message("Cannot run: `agy` CLI was not found and no GEMINI_API_KEY was provided.")
    return
  end

  local play_res_x, play_res_y = read_play_res(subtitles)
  local geom = perspective_solver(vertices, play_res_x, play_res_y)
  local frame_pos = (props and props.video_position)
    or (aegisub.frame_from_ms and orig_line.start_time and aegisub.frame_from_ms(orig_line.start_time))
    or 0
  local ts_sec = math.max(0, (aegisub.ms_from_frame(frame_pos) or 0) / 1000.0)

  if aegisub.progress.title then
    aegisub.progress.title(script_name)
  end
  aegisub.progress.task("Extracting video frame and sign crop...")
  aegisub.progress.set(15)

  local base_full = make_temp_file()
  local base_crop = make_temp_file()
  os.remove(base_full)
  os.remove(base_crop)
  local full_png = base_full .. "_full.png"
  local crop_png = base_crop .. "_crop.png"

  local ok_run, result_or_err = pcall(function()
    local video_w, video_h = get_video_dimensions(ffprobe_path, video_file)
    local sx = video_w / play_res_x
    local sy = video_h / play_res_y

    local vx1 = math.max(0, math.floor(geom.bbox.min_x * sx) - 48)
    local vy1 = math.max(0, math.floor(geom.bbox.min_y * sy) - 48)
    local vx2 = math.min(video_w, math.ceil(geom.bbox.max_x * sx) + 48)
    local vy2 = math.min(video_h, math.ceil(geom.bbox.max_y * sy) + 48)
    local crop_box = {
      x = vx1,
      y = vy1,
      w = math.max(1, vx2 - vx1),
      h = math.max(1, vy2 - vy1),
    }

    extract_frames(ffmpeg_path, video_file, ts_sec, crop_box, full_png, crop_png)

    if aegisub.progress.is_cancelled() then
      return nil
    end

    local gradient_mode = res.gradient_mode or GRADIENT_MODES[1]
    local ok_pg, pg_res = pcall(sample_mask_gradient, ffmpeg_path, full_png, geom, play_res_x, play_res_y, gradient_mode)
    local pixel_grad = ok_pg and pg_res or nil

    aegisub.progress.task("Analyzing sign with AI vision...")
    aegisub.progress.set(50)

    local prompt = build_typeset_prompt({
      crop_png = crop_png,
      full_png = full_png,
      play_res_x = play_res_x,
      play_res_y = play_res_y,
      geom = geom,
      target_lang = res.target_lang or TARGET_LANGUAGES[1],
      mode = res.mode or MODES[1],
    })

    local raw = request_ai_typeset(
      agy_path,
      res.model or MODELS[1],
      api_key,
      prompt,
      crop_png,
      full_png
    )
    local parsed = parse_json_object(raw)
    return {
      ai = validate_typeset_response(parsed, res.mode or MODES[1]),
      pixel_grad = pixel_grad,
    }
  end)

  os.remove(full_png)
  os.remove(crop_png)

  if not ok_run then
    show_message("Auto-Typeset failed:\n\n" .. tostring(result_or_err))
    return
  end
  if not result_or_err then
    return -- cancelled
  end

  aegisub.progress.set(90)

  local mode = res.mode or MODES[1]
  local mask_blur = tonumber(res.mask_blur) or 1.4
  local ai_data = result_or_err.ai
  local pixel_grad = result_or_err.pixel_grad

  -- Comment out original \clip template line
  orig_line.comment = true
  subtitles[target_idx] = orig_line

  local insert_offset = 1
  local function make_base_line()
    return {
      class = "dialogue",
      comment = false,
      layer = 0,
      start_time = orig_line.start_time,
      end_time = orig_line.end_time,
      style = orig_line.style or "Default",
      actor = orig_line.actor or "",
      margin_l = orig_line.margin_l or 0,
      margin_r = orig_line.margin_r or 0,
      margin_t = orig_line.margin_t or 0,
      margin_b = orig_line.margin_b or 0,
      effect = orig_line.effect or "",
      text = "",
    }
  end

  local gradient_mode = res.gradient_mode or GRADIENT_MODES[1]
  local auto_gradient = (gradient_mode ~= "Off")
  local gradient_strip = math.floor(clamp(tonumber(res.gradient_strip) or 6, 2, 30) + 0.5)

  if mode == "Cover Mask + Perspective Text" or mode == "Cover Mask Only (Layer 0)" then
    local mask_pad = math.ceil(mask_blur * 3) + 4
    if auto_gradient and pixel_grad and pixel_grad.dir ~= "none" and pixel_grad.stops then
      local clips = build_gradient_clips(geom.bbox, pixel_grad.dir, gradient_strip, mask_pad)
      for _, strip in ipairs(clips) do
        local mask_line = make_base_line()
        mask_line.layer = 0
        mask_line.text = string.format(
          "{\\an7\\pos(0,0)\\bord0\\shad0\\blur%s\\c%s%s\\p1}%s{\\p0}",
          round_fmt(mask_blur, 2),
          lerp_rgb_stops(pixel_grad.stops, strip.t),
          strip.clip_tag,
          clip_path
        )
        subtitles.insert(target_idx + insert_offset, mask_line)
        insert_offset = insert_offset + 1
      end
    elseif auto_gradient and pixel_grad and pixel_grad.dir == "none" and pixel_grad.flat_bgr then
      local mask_line = make_base_line()
      mask_line.layer = 0
      mask_line.text = string.format(
        "{\\an7\\pos(0,0)\\bord0\\shad0\\blur%s\\c%s\\p1}%s{\\p0}",
        round_fmt(mask_blur, 2),
        pixel_grad.flat_bgr,
        clip_path
      )
      subtitles.insert(target_idx + insert_offset, mask_line)
      insert_offset = insert_offset + 1
    else
      local use_ai_mask_grad = auto_gradient
        and (ai_data.mask_gradient_dir == "vertical" or ai_data.mask_gradient_dir == "horizontal")
        and ai_data.mask_gradient_end_bgr ~= nil
        and color_max_diff(ai_data.mask_color_bgr, ai_data.mask_gradient_end_bgr) >= 8

      if use_ai_mask_grad then
        local clips = build_gradient_clips(geom.bbox, ai_data.mask_gradient_dir, gradient_strip, mask_pad)
        for _, strip in ipairs(clips) do
          local mask_line = make_base_line()
          mask_line.layer = 0
          mask_line.text = string.format(
            "{\\an7\\pos(0,0)\\bord0\\shad0\\blur%s\\c%s%s\\p1}%s{\\p0}",
            round_fmt(mask_blur, 2),
            lerp_bgr(ai_data.mask_color_bgr, ai_data.mask_gradient_end_bgr, strip.t),
            strip.clip_tag,
            clip_path
          )
          subtitles.insert(target_idx + insert_offset, mask_line)
          insert_offset = insert_offset + 1
        end
      else
        local mask_line = make_base_line()
        mask_line.layer = 0
        mask_line.text = string.format(
          "{\\an7\\pos(0,0)\\bord0\\shad0\\blur%s\\c%s\\p1}%s{\\p0}",
          round_fmt(mask_blur, 2),
          ai_data.mask_color_bgr,
          clip_path
        )
        subtitles.insert(target_idx + insert_offset, mask_line)
        insert_offset = insert_offset + 1
      end
    end
  end

  local all_downloaded_fonts = {}
  local downloaded_fonts_dir = nil
  local downloaded_export_dir = nil

  if mode == "Cover Mask + Perspective Text" or mode == "Perspective Text Only (No Mask)" then
    local ox = round_fmt(geom.org.x, 1)
    local oy = round_fmt(geom.org.y, 1)
    local frz_s = round_fmt(geom.frz, 2)
    local fax_s = round_fmt(geom.fax, 4)
    local frx_s = round_fmt(geom.frx, 2)
    local fry_s = round_fmt(geom.fry, 2)

    local num_blocks = #ai_data.blocks
    local plane_w = geom.unrot_w or geom.w
    local plane_h = geom.unrot_h or geom.h
    local auto_style = (res.auto_style ~= false)
    local download_fonts = (res.download_fonts ~= false)
    local plane_scale = (geom.unrot_h and geom.h > 0) and (geom.unrot_h / geom.h) or 1.0

    local script_dir = nil
    if aegisub.decode_path then
      local ok_sd, sd = pcall(aegisub.decode_path, "?script")
      if ok_sd and type(sd) == "string" then
        sd = trim(sd)
        if sd ~= "" and sd ~= "?script" then
          script_dir = sd
        end
      end
    end

    for _, block in ipairs(ai_data.blocks) do
      local lines_arr = {}
      local search_start = 1
      while true do
        local s_pos, e_pos = block.text:find("\\N", search_start, true)
        local seg
        if s_pos then
          seg = block.text:sub(search_start, s_pos - 1)
          search_start = e_pos + 1
        else
          seg = block.text:sub(search_start)
        end
        lines_arr[#lines_arr + 1] = seg
        if not s_pos then
          break
        end
      end

      local num_lines = math.max(1, #lines_arr)
      local eff_height_ratio = num_blocks > 1 and math.min(block.height_ratio, 0.75) or block.height_ratio
      local rel_x = clamp(block.rel_x, 0, 1)
      local rel_y = clamp(block.rel_y, 0, 1)

      local font_name = "Arial"
      if auto_style then
        local gfont = nil
        if download_fonts then
          local dl_list, udir, edir
          gfont, dl_list, udir, edir = ensure_google_font(block.font_style, script_dir)
          if dl_list and #dl_list > 0 then
            for _, fn in ipairs(dl_list) do
              all_downloaded_fonts[#all_downloaded_fonts + 1] = fn
            end
            downloaded_fonts_dir = udir or downloaded_fonts_dir
            downloaded_export_dir = edir or downloaded_export_dir
          end
        end
        font_name = gfont or resolve_font_name(block.font_style, block.font_name)
      end

      local max_w100, line_h100 = measure_block_at_fs100(subtitles, orig_line, font_name, block.bold, lines_arr)
      local avail_uh = eff_height_ratio * plane_h
      local avail_uw = math.max(20, plane_w * math.max(0.2, 1.0 - rel_x - 0.04))
      local fs_by_h = avail_uh / (num_lines * (line_h100 / 100))
      local fs_by_w = avail_uw / math.max(0.1, max_w100 / 100)

      local fs, fscx
      if fs_by_w >= fs_by_h then
        fs = fs_by_h
        fscx = 100
      elseif (fs_by_w / fs_by_h) >= 0.72 then
        fs = fs_by_h
        fscx = math.floor(clamp(100 * fs_by_w / fs_by_h, 72, 100) + 0.5)
      else
        fscx = 75
        fs = fs_by_w / 0.75
      end
      fs = math.floor(clamp(fs, 8, plane_h * 0.95) + 0.5)
      local fscx_tag = (fscx < 100) and string.format("\\fscx%d", fscx) or ""

      -- Compensate for libASS \an7 ascender padding only when rel_y >= 0.06 so text never crosses the top border
      local effective_v = rel_y
      if rel_y >= 0.06 then
        effective_v = math.max(0.02, rel_y - (0.15 * fs / math.max(1, plane_h)))
      end

      local final_px, final_py
      if geom.unrot_quad then
        local pos_u = bilinear_quad(geom.unrot_quad, rel_x, effective_v)
        final_px, final_py = pos_u.x, pos_u.y
      else
        local pos = bilinear_quad(geom, rel_x, effective_v)
        final_px, final_py = invert_3d_pos(pos.x, pos.y, geom.org, geom.frz, geom.frx, geom.fry, SCREEN_Z)
      end

      local bold_val = block.bold and 1 or 0
      if auto_style then
        local bord = clamp(block.border_size * plane_scale, 0, 20)
        local sx = block.shadow_x * plane_scale
        local sy = block.shadow_y * plane_scale
        local fsp = clamp(block.letter_spacing * plane_scale, -3 * plane_scale, 12 * plane_scale)
        local text_blur = block.blur

        local italic_tag = block.italic and "\\i1" or ""
        local fsp_tag = (math.abs(fsp) >= 0.2) and string.format("\\fsp%s", round_fmt(fsp, 2)) or ""
        local bord_tag = (bord > 0.1)
          and string.format("\\bord%s\\3c%s", round_fmt(bord, 2), block.border_color_bgr)
          or "\\bord0"
        local has_shadow = (math.abs(sx) > 0.2 or math.abs(sy) > 0.2)
        local use_ai_text_grad = auto_gradient
          and (block.gradient_dir == "vertical" or block.gradient_dir == "horizontal")
          and block.gradient_end_color_bgr ~= nil
          and color_max_diff(block.color_bgr, block.gradient_end_color_bgr) >= 6

        local use_pixel_text_grad = (not use_ai_text_grad)
          and auto_gradient
          and pixel_grad
          and pixel_grad.dir ~= "none"
          and pixel_grad.span >= 8
          and pixel_grad.stops
          and pixel_grad.flat_rgb

        local fg_layer = 1
        local shad_tag = "\\shad0"
        if has_shadow and block.shadow_blur > text_blur + 0.4 then
          -- Duplicate soft-shadow layer on Layer 1 beneath Layer 2 sharp foreground text
          local shadow_bord_tag = (bord > 0.1)
            and string.format("\\bord%s\\3c%s", round_fmt(bord, 2), block.shadow_color_bgr)
            or "\\bord0"
          local shadow_line = make_base_line()
          shadow_line.layer = 1
          shadow_line.text = string.format(
            "{\\an7\\fn%s\\fs%d%s\\b%d%s%s%s\\shad0\\blur%s\\c%s\\alpha%s\\org(%s,%s)\\pos(%s,%s)\\frz%s\\fax%s\\frx%s\\fry%s}%s",
            font_name, fs, fscx_tag, bold_val, italic_tag, fsp_tag, shadow_bord_tag,
            round_fmt(block.shadow_blur, 2),
            block.shadow_color_bgr,
            block.shadow_alpha,
            ox, oy,
            round_fmt(final_px + sx, 1), round_fmt(final_py + sy, 1),
            frz_s, fax_s, frx_s, fry_s,
            block.text
          )
          subtitles.insert(target_idx + insert_offset, shadow_line)
          insert_offset = insert_offset + 1
          fg_layer = 2
        elseif has_shadow then
          shad_tag = string.format("\\xshad%s\\yshad%s\\4c%s\\4a%s",
            round_fmt(sx, 2), round_fmt(sy, 2), block.shadow_color_bgr, block.shadow_alpha)
        end

        if use_ai_text_grad then
          local text_pad = math.ceil((text_blur + bord) * 3) + 6
          local text_clips = build_gradient_clips(geom.bbox, block.gradient_dir, gradient_strip, text_pad)
          for _, strip in ipairs(text_clips) do
            local text_line = make_base_line()
            text_line.layer = fg_layer
            text_line.text = string.format(
              "{\\an7\\fn%s\\fs%d%s\\b%d%s%s%s%s\\blur%s\\c%s%s\\org(%s,%s)\\pos(%s,%s)\\frz%s\\fax%s\\frx%s\\fry%s}%s",
              font_name, fs, fscx_tag, bold_val, italic_tag, fsp_tag, bord_tag, shad_tag,
              round_fmt(text_blur, 2),
              lerp_bgr(block.color_bgr, block.gradient_end_color_bgr, strip.t),
              strip.clip_tag,
              ox, oy,
              round_fmt(final_px, 1), round_fmt(final_py, 1),
              frz_s, fax_s, frx_s, fry_s,
              block.text
            )
            subtitles.insert(target_idx + insert_offset, text_line)
            insert_offset = insert_offset + 1
          end
        elseif use_pixel_text_grad then
          local br, bg, bb = parse_bgr(block.color_bgr)
          local text_stops = {}
          if br then
            for si, st in ipairs(pixel_grad.stops) do
              text_stops[si] = {
                r = clamp(br + (st.r - pixel_grad.flat_rgb.r) * 0.6, 0, 255),
                g = clamp(bg + (st.g - pixel_grad.flat_rgb.g) * 0.6, 0, 255),
                b = clamp(bb + (st.b - pixel_grad.flat_rgb.b) * 0.6, 0, 255),
              }
            end
          end
          local text_pad = math.ceil((text_blur + bord) * 3) + 6
          local text_clips = build_gradient_clips(geom.bbox, pixel_grad.dir, gradient_strip, text_pad)
          for _, strip in ipairs(text_clips) do
            local text_line = make_base_line()
            text_line.layer = fg_layer
            text_line.text = string.format(
              "{\\an7\\fn%s\\fs%d%s\\b%d%s%s%s%s\\blur%s\\c%s%s\\org(%s,%s)\\pos(%s,%s)\\frz%s\\fax%s\\frx%s\\fry%s}%s",
              font_name, fs, fscx_tag, bold_val, italic_tag, fsp_tag, bord_tag, shad_tag,
              round_fmt(text_blur, 2),
              (#text_stops > 0) and lerp_rgb_stops(text_stops, strip.t) or block.color_bgr,
              strip.clip_tag,
              ox, oy,
              round_fmt(final_px, 1), round_fmt(final_py, 1),
              frz_s, fax_s, frx_s, fry_s,
              block.text
            )
            subtitles.insert(target_idx + insert_offset, text_line)
            insert_offset = insert_offset + 1
          end
        else
          local text_line = make_base_line()
          text_line.layer = fg_layer
          text_line.text = string.format(
            "{\\an7\\fn%s\\fs%d%s\\b%d%s%s%s%s\\blur%s\\c%s\\org(%s,%s)\\pos(%s,%s)\\frz%s\\fax%s\\frx%s\\fry%s}%s",
            font_name, fs, fscx_tag, bold_val, italic_tag, fsp_tag, bord_tag, shad_tag,
            round_fmt(text_blur, 2),
            block.color_bgr,
            ox, oy,
            round_fmt(final_px, 1), round_fmt(final_py, 1),
            frz_s, fax_s, frx_s, fry_s,
            block.text
          )
          subtitles.insert(target_idx + insert_offset, text_line)
          insert_offset = insert_offset + 1
        end
      else
        local text_line = make_base_line()
        text_line.layer = 1
        text_line.text = string.format(
          "{\\an7\\fn%s\\fs%d%s\\b%d\\bord0\\shad0\\blur0.6\\c%s\\org(%s,%s)\\pos(%s,%s)\\frz%s\\fax%s\\frx%s\\fry%s}%s",
          font_name, fs, fscx_tag, bold_val,
          block.color_bgr,
          ox, oy,
          round_fmt(final_px, 1), round_fmt(final_py, 1),
          frz_s, fax_s, frx_s, fry_s,
          block.text
        )
        subtitles.insert(target_idx + insert_offset, text_line)
        insert_offset = insert_offset + 1
      end
    end
  end

  aegisub.progress.set(100)
  aegisub.set_undo_point(script_name)

  if #all_downloaded_fonts > 0 then
    local msg_lines = {
      "Downloaded Google Fonts:",
      "  " .. table.concat(all_downloaded_fonts, ", "),
      "",
      "Saved to user Fonts folder:",
      "  " .. tostring(downloaded_fonts_dir or ""),
    }
    if downloaded_export_dir then
      msg_lines[#msg_lines + 1] = "Copied for MKV muxing to:"
      msg_lines[#msg_lines + 1] = "  " .. downloaded_export_dir
    end
    msg_lines[#msg_lines + 1] = ""
    msg_lines[#msg_lines + 1] = "Tip: Restart Aegisub once if the new font does not render immediately"
      .. (IS_WINDOWS and " (or right-click the .ttf -> Install if needed)." or ".")
    show_message(table.concat(msg_lines, "\n"))
  end
end

aegisub.register_macro(script_name, script_description, run_auto_typeset)
