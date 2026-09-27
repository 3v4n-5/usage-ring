#!/bin/bash
# build.sh — build, install to ~/.local/bin, (re)start the launchd agent.
#
# The agent runs $DEPLOY, never the build output: `swift build` rewrites
# .build/release in place, which kills a process running from it (tiling-wm,
# 2026-09-26). The new binary is copied beside $DEPLOY and renamed over it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

DEPLOY="$HOME/.local/bin/usage-ring"
mkdir -p "$(dirname "$DEPLOY")"
cp .build/release/usage-ring "$DEPLOY.new"
mv -f "$DEPLOY.new" "$DEPLOY"

# Written here, not kept in the repo: the label and home directory differ between
# the machines. KeepAlive only on a crash, so Quit in the menu stays quit.
LABEL="com.$(id -un).usage-ring"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$DEPLOY</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>StandardErrorPath</key>
	<string>$HOME/Library/Logs/usage-ring.err</string>
</dict>
</plist>
EOF

if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  launchctl kickstart -k "gui/$(id -u)/$LABEL"
else
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
fi
sleep 1
launchctl print "gui/$(id -u)/$LABEL" | grep -E '^\s+(state|pid) ='
