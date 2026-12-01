#!/usr/bin/env bash
# Builds pli from git and runs it as a macOS LaunchAgent, rolling back if the
# new build fails its health check. Safe to run repeatedly; each run updates.
#
# Usage: deploy.sh [git ref]   (default: main)
#
# Environment overrides:
#   PLI_ADDR     listen address            (default 0.0.0.0:1337)
#   PLI_HOME     source and data directory (default ~/.local/share/pli)
#   PLI_REPO     git remote                (default https://github.com/mgomes/pli.git)
set -euo pipefail

ref="${1:-main}"
addr="${PLI_ADDR:-0.0.0.0:1337}"
home_dir="${PLI_HOME:-$HOME/.local/share/pli}"
repo="${PLI_REPO:-https://github.com/mgomes/pli.git}"
label="local.pli"
src="$home_dir/src"
data="$home_dir/data"
bin="$HOME/.local/bin/pli"
logs="$HOME/Library/Logs/pli"
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
port="${addr##*:}"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

log() { printf '==> %s\n' "$*"; }

lock="$home_dir/.deploy.lock"
mkdir -p "$home_dir" "$data" "$logs" "$(dirname "$bin")" "$(dirname "$plist")"
if ! mkdir "$lock" 2>/dev/null; then
  echo "Another deploy is running (remove $lock if it is stale)." >&2
  exit 1
fi
trap 'rmdir "$lock"' EXIT

if [[ ! -d "$src/.git" ]]; then
  log "Cloning $repo"
  git clone --quiet "$repo" "$src"
fi
log "Fetching $ref"
git -C "$src" fetch --quiet --prune origin
commit="$(git -C "$src" rev-parse --verify --quiet "origin/$ref^{commit}" || git -C "$src" rev-parse --verify "$ref^{commit}")"
git -C "$src" checkout --quiet --detach "$commit"
log "Building $(git -C "$src" log -1 --format='%h %s')"
cargo build --quiet --release --locked --manifest-path "$src/Cargo.toml"

if [[ -x "$bin" ]]; then
  cp -p "$bin" "$bin.previous"
fi
install -m 755 "$src/target/release/pli" "$bin.new"
mv -f "$bin.new" "$bin"

cat > "$plist.new" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$label</string>
	<key>ProgramArguments</key>
	<array>
		<string>$bin</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PLI_ADDR</key>
		<string>$addr</string>
		<key>PLI_DB_PATH</key>
		<string>$data/pli.db</string>
	</dict>
	<key>WorkingDirectory</key>
	<string>$home_dir</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>StandardOutPath</key>
	<string>$logs/pli.log</string>
	<key>StandardErrorPath</key>
	<string>$logs/pli.log</string>
</dict>
</plist>
EOF

restart() {
  if [[ -f "$plist" ]] && cmp -s "$plist" "$plist.new" && launchctl print "$domain/$label" >/dev/null 2>&1; then
    rm -f "$plist.new"
    launchctl kickstart -k "$domain/$label"
  else
    launchctl bootout "$domain/$label" 2>/dev/null || true
    mv -f "$plist.new" "$plist"
    launchctl bootstrap "$domain" "$plist"
  fi
}

healthy() {
  for _ in $(seq 30); do
    curl -fsS -m 2 "http://127.0.0.1:$port/healthz" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

log "Restarting $label on $addr"
restart
if healthy; then
  log "pli $(git -C "$src" rev-parse --short HEAD) is healthy at http://$(hostname -s):$port"
  exit 0
fi

echo "New build failed its health check; see $logs/pli.log" >&2
if [[ -x "$bin.previous" ]]; then
  log "Rolling back to the previous binary"
  mv -f "$bin.previous" "$bin"
  launchctl kickstart -k "$domain/$label"
  healthy && log "Previous build restored" || echo "Previous build is also unhealthy" >&2
fi
exit 1
