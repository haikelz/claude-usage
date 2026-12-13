--!nonstrict
-- Claude Usage bar widget: shows the session and weekly percentages the
-- service publishes. Click logs in when needed, otherwise refreshes.

local snapshot = noctalia.state.get("snapshot") or { status = "loading", windows = {} }

local function formatDuration(seconds)
  if seconds <= 0 then
    return "now"
  end
  local days = seconds // 86400
  local hours = (seconds % 86400) // 3600
  local minutes = (seconds % 3600) // 60
  if days > 0 then
    return string.format("%dd %dh", days, hours)
  elseif hours > 0 then
    return string.format("%dh %dm", hours, minutes)
  end
  return string.format("%dm", math.max(1, minutes))
end

-- Breaks a message into lines of at most `width` characters at spaces, so
-- long service errors (which can include file paths) stay readable.
local function wrap(text, width)
  width = width or 36
  local lines, line = {}, ""
  for word in text:gmatch("%S+") do
    if line ~= "" and #line + 1 + #word > width then
      table.insert(lines, line)
      line = word
    else
      line = line == "" and word or (line .. " " .. word)
    end
  end
  table.insert(lines, line)
  return table.concat(lines, "\n")
end

local function colorFor(percent)
  if percent >= 90 then
    return "error"
  elseif percent >= 75 then
    return "tertiary"
  end
  return "on_surface"
end

-- Noctalia's glyph set is Tabler only and has no Claude mark, so the icon is an
-- image. setImage draws the file as-is and setGlyphColor does not recolor
-- images, so the starburst is re-tinted whenever the usage color changes.
local ICON_PATH = noctalia.pluginDir() and (noctalia.pluginDir() .. "/assets/claude.svg") or nil
local iconColor = nil

local function setIcon(role)
  if ICON_PATH == nil then
    barWidget.setGlyph("sparkles")
    return
  end
  local hex = noctalia.getColor(role) or "#ffffff"
  local dataDir = noctalia.pluginDataDir()
  if dataDir == nil then
    barWidget.setGlyph("sparkles")
    return
  end
  local tinted = dataDir .. "/claude.svg"
  if hex ~= iconColor then
    local template = noctalia.readFile(ICON_PATH)
    if type(template) == "string" and noctalia.writeFile(tinted, string.format(template, hex)) then
      iconColor = hex
    else
      barWidget.setGlyph("sparkles")
      return
    end
  end
  barWidget.setImage(tinted, false, 14)
end

local function render()
  local status = snapshot.status
  local windows = type(snapshot.windows) == "table" and snapshot.windows or {}

  if status == "ok" and #windows > 0 then
    local parts = {}
    local highest = 0
    local rows = { { key = "Plan", value = tostring(snapshot.plan or "Claude") } }
    local now = os.time()
    for _, window in ipairs(windows) do
      local percent = tonumber(window.percent) or 0
      highest = math.max(highest, percent)
      table.insert(parts, tostring(percent) .. "%")
      -- The tooltip elides long values, so each fact gets its own short row.
      table.insert(rows, { key = tostring(window.label), value = tostring(percent) .. "% used" })
      local resetsAt = tonumber(window.resetsAt) or 0
      if resetsAt > 0 then
        table.insert(rows, { key = "Resets in", value = formatDuration(resetsAt - now) })
      end
    end
    if (tonumber(snapshot.updatedAt) or 0) > 0 then
      table.insert(rows, { key = "Updated", value = noctalia.formatTime("%H:%M", snapshot.updatedAt) })
    end
    if snapshot.rateLimited and (tonumber(snapshot.nextFetchAt) or 0) > now then
      table.insert(rows, { key = "Rate limited", value = "yes" })
      table.insert(rows, { key = "Next check", value = noctalia.formatTime("%H:%M", snapshot.nextFetchAt) })
    end
    -- The image is the icon, so it carries the color instead of glyph color.
    barWidget.setText(table.concat(parts, " · "))
    barWidget.setColor(colorFor(highest))
    setIcon(colorFor(highest))
    barWidget.setTooltip(rows)
    return
  end

  barWidget.setColor("on_surface_variant")
  setIcon("on_surface_variant")
  if status == "loading" then
    barWidget.setText("…")
    barWidget.setTooltip("Claude Usage: loading")
  elseif status == "logged_out" then
    barWidget.setText(snapshot.loginPending and "Logging in…" or "Log in")
    barWidget.setTooltip(snapshot.loginPending
      and "Finish logging in\nin the terminal window"
      or "Claude Code is not logged in.\nClick to log in.")
  elseif status == "rate_limited" then
    barWidget.setText("…")
    barWidget.setTooltip({
      { key = "Rate limited", value = "yes" },
      { key = "Next check", value = noctalia.formatTime("%H:%M", tonumber(snapshot.nextFetchAt) or os.time()) },
    })
  elseif status == "missing" then
    barWidget.setText("No Claude")
    barWidget.setTooltip("Claude Code CLI not found.\nInstall it from claude.com/claude-code")
  else
    -- error or unsupported
    barWidget.setText("!")
    barWidget.setTooltip(wrap(tostring(snapshot.message or "Claude Usage error")) .. "\nClick to retry.")
  end
end

noctalia.state.watch("snapshot", function(value)
  if type(value) == "table" then
    snapshot = value
    render()
  end
end)

-- Keeps the reset countdowns in the tooltip current between fetches.
noctalia.setUpdateInterval(30000)
render()

function update()
  render()
end

function onClick()
  if snapshot.status == "logged_out" then
    noctalia.state.set("command", { action = "login", at = noctalia.nowMs() })
  else
    noctalia.state.set("command", { action = "refresh", at = noctalia.nowMs() })
  end
end

function onRightClick()
  noctalia.state.set("command", { action = "refresh", at = noctalia.nowMs() })
end
