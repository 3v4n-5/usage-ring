# usage-ring

Claude plan usage as two rings in the menu bar: outer = 5-hour window, inner = weekly
limit. Click for percentages and reset times.

- Data: `GET https://api.anthropic.com/api/oauth/usage` (what Claude Code's `/usage`
  reads; undocumented, so it may change), with Claude Code's OAuth token from the keychain item
  `Claude Code-credentials`. Read only; Claude Code renews the token.
- Refresh: at launch, on changes under `~/.claude/projects` (at most once a minute), when
  the menu opens, on wake, and at each reset time.
- Notifies once per window as either limit reaches 25, 50, 75 and 90%. Allow notifications
  when macOS asks; change them later in System Settings → Notifications → usage-ring.
- `./build.sh` builds, installs `~/Applications/usage-ring.app`, and (re)starts the launchd
  agent `com.<user>.usage-ring`. Errors go to `~/Library/Logs/usage-ring.err`.

## Install

Needs macOS 14+, Swift 5.9 (Xcode or the Command Line Tools), and Claude Code signed in
with a Claude subscription.

```sh
git clone https://github.com/3v4n-5/usage-ring && cd usage-ring && ./build.sh
```

Quit from the menu to stop it. To remove it: `launchctl bootout gui/$(id -u)/com.$(id -un).usage-ring`,
then delete the plist in `~/Library/LaunchAgents` and `~/Applications/usage-ring.app`.
