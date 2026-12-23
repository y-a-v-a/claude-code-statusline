# Claude Code Status Line

A custom status line script for [Claude Code](https://docs.anthropic.com/en/docs/claude-code).

![Claude Code status line](Claude-Code-status-line.png)

## What it shows

**Line 1:** Model name with effort level, version, working directory, git branch (or `@` plus the short commit hash when HEAD is detached) with staged/modified counts and added/removed lines

**Line 2:** Color-coded context usage bar, token counts, prompt cache countdown, session cost (API only), subscription usage left (5h/7d, each shown only when Claude Code reports it), daily budget, duration, current date/time

### Daily budget

Spreads what is left of your weekly (7d) limit evenly over the calendar days until it resets, and shows how much of today's share you have left. A fresh week gives 100 / 7 ≈ 14.3% per day; spend nothing on the first day and every following day gets 100 / 6 ≈ 16.7%.

- `📅 9.1% left of 14.3%` — today's budget is 14.3% of the weekly limit, 9.1% of it is still unspent (green, yellow at ≤25% of today's budget)
- `📅 2.0% over of 14.3%` — you used more than today's share (red); the remaining days get a little less

The weekly percentage at the start of the day is stored in `~/.claude/statusline-day-budget`, because Claude Code only passes the current value. That snapshot is taken the first time the status line renders on a given day, so usage earlier that day (for example on claude.ai) counts as previous days. It needs a Pro or Max subscription, since the `rate_limits` input is absent otherwise.

### Prompt cache countdown

Claude Code caches the conversation server-side, and every request resets the cache timer: 1 hour on a Claude subscription within plan usage, 5 minutes with an API key, a cloud provider, or once you draw on usage credits ([details](https://code.claude.com/docs/en/prompt-caching#cache-lifetime)). Once it lapses, the next message (or `/compact`) re-processes the whole context, which is slower and counts against your usage. The segment shows how long the cache stays warm:

- `🔥 47m` — warm, minutes left (green, yellow at ≤25% of the TTL, red at ≤10%)
- `🧊 cold ↻62k` — expired; the next message re-caches ~62k tokens. If that number is large and you don't need the context, starting a fresh session is cheaper.

It needs Claude Code v2.1.251+ (for the `prompt_cache` input) and `refreshInterval` (see below) so the countdown keeps ticking while you're idle.

## Requirements

- [jq](https://jqlang.github.io/jq/)
- git 2.11 or newer, only for the git segment

## Files it writes

- `~/.claude/statusline-day-budget` — the daily budget snapshot described above.
- `~/.claude/statusline-cache/` — the git state per directory (refreshed every 5 seconds) and the billing type from `~/.claude.json` (refreshed every 60 seconds, so the cost segment can lag a minute after you switch login). Safe to delete at any time.

A normal render starts two processes (`jq` and `date`); everything else is done in the shell or read from those caches.

## Setup

1. Copy the script:
   ```bash
   cp statusline.sh ~/.claude/statusline.sh
   chmod +x ~/.claude/statusline.sh
   ```

2. Add to `~/.claude/settings.json`:
   ```json
   {
     "statusLine": {
       "type": "command",
       "command": "~/.claude/statusline.sh",
       "refreshInterval": 30
     }
   }
   ```

   `refreshInterval` re-runs the script every 30 seconds, which keeps the cache countdown and clock current while the session is idle.
