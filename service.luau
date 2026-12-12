--!nonstrict
-- Claude Usage service. It finds the Claude Code CLI, makes sure it is logged
-- in, and polls the plan usage that Claude Code's /usage command shows. Bar
-- widgets only display the snapshot this singleton publishes, so a widget on
-- every monitor never fetches twice or opens two login terminals.

local USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
local TOKEN_URL = "https://platform.claude.com/v1/oauth/token"
-- Claude Code's public OAuth client id; its refresh tokens are bound to it.
local CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
local CLAUDE_CANDIDATES = {
  "~/.local/bin/claude",
  "~/.claude/local/claude",
  "~/.npm-global/bin/claude",
  "~/.bun/bin/claude",
  "/usr/local/bin/claude",
  "/usr/bin/claude",
}
local LOGIN_POLL_MS = 3000
local LOGIN_WAIT_SECONDS = 600
local TITLE = "Claude Usage"
-- The usage endpoint allows only a short burst per access token (about five
-- requests) and Claude Code's own /usage draws on the same budget. Its 429
-- carries a Retry-After, but noctalia.http does not expose headers, so back
-- off on our own: 5, 10, 20, then 30 minutes.
local BACKOFF_BASE_SECONDS = 300
local BACKOFF_MAX_SECONDS = 1800
local MANUAL_REFRESH_GAP_SECONDS = 60

local configDir = noctalia.getenv("CLAUDE_CONFIG_DIR")
if configDir == nil or configDir == "" then
  configDir = noctalia.expandPath("~/.claude")
end
local credentialsPath = configDir .. "/.credentials.json"
-- Claude Code holds this directory while it refreshes its own token.
local refreshLockPath = configDir .. "/.oauth_refresh.lock"

-- Claude Code caches its own /usage replies here.
local claudeJsonPath = noctalia.getenv("CLAUDE_CONFIG_DIR") and (configDir .. "/.claude.json")
  or noctalia.expandPath("~/.claude.json")
local claudeJsonMtime = 0

-- The snapshot is saved so a shell restart shows the last numbers and keeps
-- the backoff, instead of spending another request at once.
local dataDir = noctalia.pluginDataDir()
local snapshotPath = dataDir and (dataDir .. "/snapshot.json") or nil

local function loadSnapshot()
  local saved = snapshotPath and noctalia.readFile(snapshotPath)
  local decoded = type(saved) == "string" and noctalia.json.decode(saved) or nil
  if type(decoded) == "table" and type(decoded.windows) == "table" then
    decoded.status = #decoded.windows > 0 and "ok" or "loading"
    return decoded
  end
  return { status = "loading", windows = {} }
end

local snapshot = noctalia.state.get("snapshot") or loadSnapshot()
local claudePath = nil
local busy = false
local loginStartedAt = 0 -- os.time() when the login terminal opened; 0 when not waiting
local refresh

local function publish()
  snapshot.loginPending = loginStartedAt > 0
  noctalia.state.set("snapshot", snapshot)
  if snapshotPath then
    noctalia.writeFile(snapshotPath, noctalia.json.encode(snapshot))
  end
end

local function finish(status, message)
  busy = false
  snapshot.status = status
  snapshot.message = message or ""
  publish()
end

local function intervalMs()
  local minutes = math.floor(tonumber(noctalia.getConfig("refresh_minutes")) or 5)
  return math.max(1, math.min(60, minutes)) * 60000
end

local function shellQuote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function findClaude()
  if noctalia.commandExists("claude") then
    return "claude"
  end
  for _, candidate in ipairs(CLAUDE_CANDIDATES) do
    local path = noctalia.expandPath(candidate)
    if noctalia.fileExists(path) then
      return path
    end
  end
  return nil
end

local function readCredentials()
  local raw = noctalia.readFile(credentialsPath)
  if type(raw) ~= "string" then
    return nil
  end
  local data = noctalia.json.decode(raw)
  local oauth = type(data) == "table" and data.claudeAiOauth or nil
  if type(oauth) ~= "table" or type(oauth.accessToken) ~= "string" or oauth.accessToken == "" then
    return nil
  end
  return { raw = raw, oauth = oauth }
end

local function planLabel(oauth)
  local plan = tostring(oauth.subscriptionType or "")
  if plan == "" then
    return "Claude"
  end
  plan = plan:sub(1, 1):upper() .. plan:sub(2)
  local multiplier = tostring(oauth.rateLimitTier or ""):match("_(%d+x)$")
  if multiplier then
    return plan .. " " .. multiplier
  end
  return plan
end

-- "2026-12-09T07:50:00.058601+00:00" -> Unix seconds.
local function parseIsoUtc(text)
  if type(text) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s = text:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if y == nil then
    return nil
  end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  -- Days since 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant).
  if mo <= 2 then
    y = y - 1
  end
  local era = y // 400
  local yoe = y - era * 400
  local doy = (153 * ((mo + 9) % 12) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  local seconds = (era * 146097 + doe - 719468) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
  local sign, oh, om = text:match("([+-])(%d%d):(%d%d)$")
  if sign then
    local offset = tonumber(oh) * 3600 + tonumber(om) * 60
    seconds = sign == "+" and seconds - offset or seconds + offset
  end
  return seconds
end

local function windowLabel(kind, scope)
  if kind == "session" then
    return "Session (5h)"
  elseif kind == "weekly_all" then
    return "Weekly"
  elseif kind:sub(1, 6) == "weekly" and type(scope) == "string" and scope ~= "" then
    return "Weekly · " .. scope
  end
  return kind
end

-- Normalizes the usage reply into { kind, label, percent, resetsAt } rows. The
-- `limits` array lists every window the plan has; older replies only carry
-- five_hour and seven_day.
local function windowsFrom(usage)
  local windows = {}
  if type(usage.limits) == "table" and #usage.limits > 0 then
    for _, limit in ipairs(usage.limits) do
      if type(limit) == "table" and type(limit.kind) == "string" then
        table.insert(windows, {
          kind = limit.kind,
          label = windowLabel(limit.kind, limit.scope),
          percent = tonumber(limit.percent) or 0,
          resetsAt = parseIsoUtc(limit.resets_at) or 0,
        })
      end
    end
    return windows
  end
  for _, pair in ipairs({ { "session", "five_hour" }, { "weekly_all", "seven_day" } }) do
    local window = usage[pair[2]]
    if type(window) == "table" then
      table.insert(windows, {
        kind = pair[1],
        label = windowLabel(pair[1]),
        percent = math.floor((tonumber(window.utilization) or 0) + 0.5),
        resetsAt = parseIsoUtc(window.resets_at) or 0,
      })
    end
  end
  return windows
end

-- Replaces the token fields inside the claudeAiOauth object only, leaving
-- every other byte of the file (MCP tokens, key order) untouched. Returns nil
-- when the file does not have the expected shape.
local function updatedCredentialsText(raw, accessToken, refreshToken, expiresAtMs)
  local _, objectStart = raw:find('"claudeAiOauth"%s*:%s*{')
  if objectStart == nil then
    return nil
  end
  local objectEnd = raw:find("}", objectStart, true)
  if objectEnd == nil then
    return nil
  end
  local object = raw:sub(objectStart, objectEnd)
  local replacements = {
    { '"accessToken"%s*:%s*"[^"]*"', '"accessToken":"' .. accessToken .. '"' },
    { '"refreshToken"%s*:%s*"[^"]*"', '"refreshToken":"' .. refreshToken .. '"' },
    { '"expiresAt"%s*:%s*%d+', '"expiresAt":' .. string.format("%.0f", expiresAtMs) },
  }
  for _, replacement in ipairs(replacements) do
    local count
    object, count = object:gsub(replacement[1], function()
      return replacement[2]
    end)
    if count ~= 1 then
      return nil
    end
  end
  return raw:sub(1, objectStart - 1) .. object .. raw:sub(objectEnd + 1)
end

-- Calls back with (creds) on success, (nil, true) when the login is gone, or
-- (nil, false, message) when the refresh should simply be retried later.
local function refreshAccessToken(creds, callback)
  local refreshToken = creds.oauth.refreshToken
  if type(refreshToken) ~= "string" or refreshToken == "" then
    callback(nil, true)
    return
  end
  if noctalia.fileExists(refreshLockPath) then
    callback(nil, false, "Claude Code is refreshing its login; retrying soon")
    return
  end

  local body = noctalia.json.encode({
    grant_type = "refresh_token",
    refresh_token = refreshToken,
    client_id = CLIENT_ID,
  })
  local accepted = noctalia.http({
    url = TOKEN_URL,
    method = "POST",
    body = body,
    headers = { "Content-Type: application/json", "Accept: application/json" },
  }, function(res)
    local data = res.status == 200 and noctalia.json.decode(res.body or "") or nil
    if type(data) == "table" and type(data.access_token) == "string" and data.access_token ~= "" then
      -- The endpoint rotates the refresh token: the old one is now spent, so
      -- the new one must be stored or Claude Code itself gets logged out.
      local newRefresh = type(data.refresh_token) == "string" and data.refresh_token or refreshToken
      local expiresAtMs = (os.time() + (tonumber(data.expires_in) or 3600)) * 1000
      local latest = readCredentials() or creds
      local text = updatedCredentialsText(latest.raw, data.access_token, newRefresh, expiresAtMs)
      local tmpPath = credentialsPath .. ".claude-usage.tmp"
      if text == nil or not noctalia.writeFile(tmpPath, text) or not noctalia.renameFile(tmpPath, credentialsPath) then
        noctalia.removeFile(tmpPath)
        noctalia.log("claude-usage: refreshed the Claude token but could not save it to " .. credentialsPath)
        noctalia.notifyError(TITLE, "Refreshed the Claude login but could not save it. Run `claude auth login` if Claude Code asks you to log in.")
      end
      local oauth = {}
      for key, value in pairs(latest.oauth) do
        oauth[key] = value
      end
      oauth.accessToken = data.access_token
      oauth.refreshToken = newRefresh
      oauth.expiresAt = expiresAtMs
      callback({ raw = text or latest.raw, oauth = oauth })
    elseif res.status == 400 or res.status == 401 then
      -- Rejected grant. Claude Code may have rotated the token in the meantime.
      local fresh = readCredentials()
      if fresh ~= nil and fresh.oauth.refreshToken ~= refreshToken then
        callback(fresh)
      else
        callback(nil, true)
      end
    else
      callback(nil, false, "Could not refresh the Claude login (HTTP " .. tostring(res.status) .. ")")
    end
  end)
  if not accepted then
    callback(nil, false, "Network request was not accepted")
  end
end

local function startLogin()
  if claudePath == nil then
    return
  end
  local command = shellQuote(claudePath)
    .. " auth login || { echo; echo 'Login failed. Press Enter to close.'; read _; }"
  if noctalia.runInTerminal(command) then
    loginStartedAt = os.time()
    noctalia.setUpdateInterval(LOGIN_POLL_MS)
    publish()
  else
    noctalia.notifyError(TITLE, "Could not open a terminal. Run `claude auth login` yourself.")
  end
end

local function handleLoggedOut()
  local wasLoggedOut = snapshot.status == "logged_out"
  snapshot.windows = {}
  snapshot.plan = ""
  -- A new login gets a new token, and with it a fresh request budget.
  snapshot.updatedAt = 0
  snapshot.nextFetchAt = 0
  snapshot.rateLimitCount = 0
  snapshot.rateLimited = false
  finish("logged_out", "Claude Code is not logged in")
  if wasLoggedOut or loginStartedAt > 0 then
    return
  end
  if noctalia.getConfig("auto_login") ~= false and noctalia.state.get("auto_login_done") ~= true then
    -- Kept in plugin state so a script reload does not open a second terminal.
    noctalia.state.set("auto_login_done", true)
    startLogin()
  else
    noctalia.notify(TITLE, "Claude Code is not logged in.", {
      actions = { { id = "login", label = "Log in" } },
      onAction = "onNotificationAction",
    })
  end
end

-- No readable OAuth token: ask the CLI whether it is logged in some other way.
local function checkAuthStatus()
  local started = noctalia.runAsync({ claudePath, "auth", "status" }, function(result)
    local status = noctalia.json.decode(noctalia.string.trim(result and result.stdout or ""))
    if type(status) ~= "table" then
      finish("error", "`claude auth status` failed: " .. noctalia.string.trim(result and result.stderr or ""))
    elseif status.loggedIn ~= true then
      handleLoggedOut()
    elseif status.authMethod == "claude.ai" then
      finish("unsupported", "Claude Code is logged in, but its token is not in " .. credentialsPath)
    else
      finish("unsupported", "Claude Code uses " .. tostring(status.authMethod) .. "; plan usage needs a Claude subscription login")
    end
  end, 20000)
  if not started then
    finish("error", "Could not run " .. claudePath)
  end
end

local function fetchUsage(creds, allowRefresh)
  snapshot.lastRequestAt = os.time()
  local accepted = noctalia.http({
    url = USAGE_URL,
    headers = {
      "Authorization: Bearer " .. creds.oauth.accessToken,
      "anthropic-beta: oauth-2025-04-20",
      "Accept: application/json",
    },
  }, function(res)
    if res.status == 200 then
      local usage = noctalia.json.decode(res.body or "")
      if type(usage) ~= "table" then
        finish("error", "Anthropic sent a usage reply this widget cannot read")
        return
      end
      snapshot.windows = windowsFrom(usage)
      snapshot.updatedAt = os.time()
      snapshot.rateLimited = false
      snapshot.rateLimitCount = 0
      snapshot.nextFetchAt = 0
      finish("ok")
    elseif res.status == 401 and allowRefresh then
      refreshAccessToken(creds, function(fresh, loggedOut, message)
        if fresh ~= nil then
          fetchUsage(fresh, false)
        elseif loggedOut then
          handleLoggedOut()
        else
          finish("error", message)
        end
      end)
    elseif res.status == 401 then
      handleLoggedOut()
    elseif res.status == 429 then
      -- Keep showing the last numbers; retrying early only extends the limit.
      snapshot.rateLimitCount = (tonumber(snapshot.rateLimitCount) or 0) + 1
      local wait = math.min(BACKOFF_MAX_SECONDS, BACKOFF_BASE_SECONDS * 2 ^ (snapshot.rateLimitCount - 1))
      snapshot.nextFetchAt = os.time() + math.floor(wait)
      snapshot.rateLimited = true
      finish(#snapshot.windows > 0 and "ok" or "rate_limited", "Anthropic is rate limiting usage checks")
    elseif res.status == 0 then
      finish("error", "No connection to api.anthropic.com")
    else
      finish("error", "Usage request failed (HTTP " .. tostring(res.status) .. ")")
    end
  end)
  if not accepted then
    finish("error", "Network request was not accepted")
  end
end

-- Claude Code stores the reply of its own usage checks in ~/.claude.json.
-- Taking it when it is newer than ours costs no request.
local function adoptClaudeCodeCache(oauth)
  local info = noctalia.fileInfo(claudeJsonPath)
  if type(info) ~= "table" or info.mtime == claudeJsonMtime then
    return
  end
  claudeJsonMtime = info.mtime
  -- ~/.claude.json is hundreds of KB, and decoding it or pattern-searching all
  -- of it overruns the callback's CPU budget. Locate the cache with a plain
  -- search, cut it out with one anchored %b{} match, and decode only the
  -- small `limits` array inside it.
  local raw = noctalia.readFile(claudeJsonPath)
  local keyAt = type(raw) == "string" and raw:find('"cachedUsageUtilization"', 1, true) or nil
  local braceAt = keyAt and raw:find("{", keyAt, true) or nil
  local object = braceAt and raw:match("^%b{}", braceAt) or nil
  if object == nil then
    return
  end
  local account = object:match('"accountUuid"%s*:%s*"([^"]*)"')
  if oauth.accountUuid ~= nil and account ~= oauth.accountUuid then
    return
  end
  local fetchedAt = math.floor((tonumber(object:match('"fetchedAtMs"%s*:%s*(%d+)')) or 0) / 1000)
  if fetchedAt <= (tonumber(snapshot.updatedAt) or 0) then
    return
  end
  local limitsAt = object:find('"limits"', 1, true)
  local bracketAt = limitsAt and object:find("[", limitsAt, true) or nil
  local limitsText = bracketAt and object:match("^%b[]", bracketAt) or nil
  local limits = limitsText and noctalia.json.decode(limitsText) or nil
  if type(limits) ~= "table" then
    return
  end
  local windows = windowsFrom({ limits = limits })
  if #windows > 0 then
    snapshot.windows = windows
    snapshot.updatedAt = fetchedAt
    snapshot.rateLimited = false
  end
end

local function stopWaitingForLogin()
  if loginStartedAt > 0 then
    loginStartedAt = 0
    noctalia.setUpdateInterval(intervalMs())
  end
end

refresh = function(manual)
  if busy then
    return
  end
  claudePath = findClaude()
  if claudePath == nil then
    stopWaitingForLogin()
    snapshot.windows = {}
    finish("missing", "Claude Code CLI not found")
    return
  end

  -- busy is set only right before async work, so an aborted callback
  -- earlier in this function cannot leave the service stuck.
  local creds = readCredentials()
  if creds == nil then
    busy = true
    checkAuthStatus()
    return
  end
  stopWaitingForLogin()
  snapshot.plan = planLabel(creds.oauth)
  adoptClaudeCodeCache(creds.oauth)

  -- Spend a request only when the numbers are due and no backoff is running.
  local now = os.time()
  local hasData = #snapshot.windows > 0
  local maxAge = manual and MANUAL_REFRESH_GAP_SECONDS or (intervalMs() // 1000 - 30)
  local backingOff = now < (tonumber(snapshot.nextFetchAt) or 0)
  local dataFresh = hasData and now - (tonumber(snapshot.updatedAt) or 0) < maxAge
  local tooSoon = manual and now - (tonumber(snapshot.lastRequestAt) or 0) < MANUAL_REFRESH_GAP_SECONDS
  if backingOff or dataFresh or tooSoon then
    finish(hasData and "ok" or (backingOff and "rate_limited" or snapshot.status), snapshot.message)
    return
  end

  busy = true
  local expiresAt = (tonumber(creds.oauth.expiresAt) or 0) / 1000
  if expiresAt > 0 and expiresAt < os.time() + 60 then
    refreshAccessToken(creds, function(fresh, loggedOut, message)
      if fresh ~= nil then
        fetchUsage(fresh, false)
      elseif loggedOut then
        handleLoggedOut()
      else
        finish("error", message)
      end
    end)
  else
    fetchUsage(creds, true)
  end
end

-- Commands live in plugin state, which outlives a service reload; skip ones
-- sent before this runtime started so a reload never reopens a login terminal.
local startedAtMs = noctalia.nowMs()

local function runCommand(command)
  if type(command) ~= "table" or (tonumber(command.at) or 0) < startedAtMs then
    return
  end
  if command.action == "login" then
    claudePath = claudePath or findClaude()
    startLogin()
  elseif command.action == "refresh" then
    refresh(true)
  end
end

noctalia.state.watch("command", runCommand)
noctalia.setUpdateInterval(intervalMs())
refresh()

function update()
  if loginStartedAt > 0 then
    -- Waiting on the login terminal: watch only the credentials file.
    if readCredentials() ~= nil then
      refresh()
    elseif os.time() - loginStartedAt > LOGIN_WAIT_SECONDS then
      stopWaitingForLogin()
      publish()
    end
    return
  end
  refresh()
end

function onNotificationAction(id)
  if id == "login" then
    runCommand({ action = "login", at = noctalia.nowMs() })
  end
end

function onConfigChanged()
  if loginStartedAt == 0 then
    noctalia.setUpdateInterval(intervalMs())
  end
end

function onResume()
  refresh()
end

function onIpc(event)
  runCommand({ action = event, at = noctalia.nowMs() })
end
