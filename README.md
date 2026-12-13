# Claude Usage

Shows your Claude plan usage in the Noctalia bar — the 5-hour session and the
weekly limit, as percentages, read from the same endpoint Claude Code's `/usage`
command uses. No need to open a terminal to check how much of your plan is left.

![Claude Usage in the bar](screenshots/bar.webp)

## Plugin

| Field   | Value                                   |
| ------- | --------------------------------------- |
| ID      | `haikelz/claude-usage`                  |
| Entries | Bar widget: `usage`; service: `service` |

## Requirements

Claude Code must be installed and logged in with a **Claude subscription**
(Pro, Max, or Team).

- **Claude Code CLI** — expected on `PATH` as `claude`. The service also looks in
  `~/.local/bin`, `~/.claude/local`, `~/.npm-global/bin`, `~/.bun/bin`,
  `/usr/local/bin`, and `/usr/bin`, because a compositor-launched bar often has a
  thinner `PATH` than an interactive shell.
- **A subscription login** — plan usage comes from OAuth credentials, so an
  API-key, Bedrock, or Vertex login has no plan windows to report. The widget
  says so instead of showing a wrong number.

No extra packages are required; the service uses Noctalia's built-in HTTP and
process APIs.

## Installation

### From a path source (local checkout)

Point a `path` source at this repository and enable the plugin once. Edits to
`.luau` files hot-reload automatically; manifest changes are picked up on the
next config reload.

```sh
noctalia msg plugins source add claude-usage-dev path ~/Projects/haikel/claude-usage-monitoring
noctalia msg plugins enable haikelz/claude-usage
```

The repository root is the plugin directory, so it is named `claude-usage` to
match the part of the id after the `/`. If you keep the checkout elsewhere, the
directory name must still be `claude-usage`.

### Add the widget to a bar

**Settings → Bar**, add **Claude Usage** to a bar section, and drag it where you
want it. Or add it by hand in `~/.local/state/noctalia/settings.toml`:

```toml
[widget.claude-usage]
type = "haikelz/claude-usage:usage"
```

### Validate without a running shell

Check the manifest and entry scripts, and cross-check that every declared
setting is actually read by the plugin code:

```sh
noctalia plugins lint .
```

### For plugin authors

Plugins are distributed from source repositories — one repo holds many plugins,
each in its own subdirectory matching the part of the id after the `/`. To
publish this plugin, it would live at `claude-usage/` in a source repo and be
submitted to
[community-plugins](https://github.com/noctalia-dev/community-plugins). That
requires a `thumbnail.webp` and a populated `catalog.toml` row in the source
repo; this repository ships the README and screenshot, not those two files.

## Usage

Once enabled, the bar shows one percentage per plan window, separated by ` · `:

```
✦ 56% · 58%
```

The first number is the **5-hour session** window, the second is the **weekly**
limit. The icon and text are colored by your highest window — `on_surface` below
75%, `tertiary` at 75–89%, and `error` at 90% and above — so an almost-spent plan
is obvious at a glance.

**Hover** the widget for a tooltip with the plan name, each window's percentage,
how long until each window resets, and when the numbers were last updated.

| Action       | Effect                                                |
| ------------ | ----------------------------------------------------- |
| Left click   | Refresh, or open a login terminal when logged out     |
| Right click  | Refresh                                               |

A manual refresh is rate-limited to once per minute so a few impatient clicks
cannot burn your request budget.

### Widget states

The widget explains itself instead of showing a stale or blank value:

| State         | Bar shows            | Meaning                                                      |
| ------------- | -------------------- | ------------------------------------------------------------ |
| `ok`          | `56% · 58%`          | Live usage.                                                  |
| `loading`     | `…`                  | First fetch has not finished yet.                            |
| `logged_out`  | `Log in`             | Claude Code is not logged in. Click to log in.               |
| `rate_limited`| `…`                  | Anthropic is rate limiting checks and nothing is cached yet. |
| `missing`     | `No Claude`          | The `claude` CLI was not found on `PATH`.                    |
| `error`       | `!`                  | Network or HTTP failure. Tooltip has the reason; click retries. |
| `unsupported` | `!`                  | Logged in some other way (API key, Bedrock, Vertex).          |

While a login terminal is open the widget shows `Logging in…` and waits up to
ten minutes for the credentials to appear.

## Settings

Settings are plugin-level (**Settings → Plugins → Claude Usage**):

| Setting           | Type   | Default | Description                                                                                                                       |
| ----------------- | ------ | ------- | --------------------------------------------------------------------------------------------------------------------------------- |
| `refresh_minutes` | `int`  | `5`     | How often to fetch plan usage from Anthropic, in minutes (1–60). Lower is more responsive and spends your rate-limit budget faster. |
| `auto_login`      | `bool` | `true`  | When Claude Code is not logged in, open a terminal with `claude auth login` once per session. When off, a notification offers a **Log in** button instead. |

## IPC

Force a refresh, or open a login terminal, without touching the widget:

```sh
noctalia msg plugin haikelz/claude-usage:service all refresh
noctalia msg plugin haikelz/claude-usage:service all login
```

## Notes

- **Network access.** The service calls two Anthropic endpoints: the usage
  endpoint (`api.anthropic.com/api/oauth/usage`) and the OAuth token endpoint
  (`platform.claude.com/v1/oauth/token`). Nothing else leaves your machine.
- **Files it reads and writes.** It reads `~/.claude/.credentials.json` (or
  `$CLAUDE_CONFIG_DIR/.credentials.json`) for the OAuth token, and
  `~/.claude.json` to reuse Claude Code's own cached usage replies. It writes a
  tinted copy of the icon and a snapshot to the plugin data directory
  (`~/.local/state/noctalia/plugins/data/haikelz/claude-usage/`), so a shell
  restart shows the last numbers immediately instead of spending a request.
- **It refreshes your login when needed.** When the access token is within 60
  seconds of expiry, or a request returns 401, the service performs an OAuth
  refresh using Claude Code's public client ID. Refresh tokens rotate, so the new
  token **must** be written back — otherwise Claude Code itself gets logged out.
  The write is atomic (temp file plus rename) and only replaces the three token
  fields inside `claudeAiOauth`, leaving every other byte of the file (MCP
  tokens, key order) untouched. It also respects Claude Code's
  `~/.claude/.oauth_refresh.lock`, so it never races Claude Code's own refresh.
- **Rate limits are shared with Claude Code.** The usage endpoint allows only a
  short burst per access token, and Claude Code's own `/usage` draws on the same
  budget. Because Noctalia's HTTP API does not expose response headers, the
  service cannot read `Retry-After`; it backs off on its own schedule instead —
  5, 10, 20, then 30 minutes — and keeps showing the last known numbers while it
  waits.
- **One service, many widgets.** All side effects live in the singleton service;
  widgets only render the snapshot it publishes. A widget on every monitor
  therefore never fetches twice or opens two login terminals.
- **No compositor-specific behavior** — works anywhere Noctalia's bar does.
