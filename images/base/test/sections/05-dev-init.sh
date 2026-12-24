# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154
#
# Section 5 of the base image container tests. Sourced by test.sh after lib.sh, which
# provides IMAGE, RUN_ID, SECRET, check, in_image and the rest; never run directly.

echo "== 5. dev-init"
vol=$(docker volume create --label "$RUN_ID")
check "dev-init runs twice cleanly on an empty volume at /persist" in_image '
  set -e
  dev-init; dev-init
  grep -q "^sandbox_mode = \"danger-full-access\"" /persist/codex/config.toml
  [ "$(grep -c "^sandbox_mode" /persist/codex/config.toml)" = 1 ]' \
  -v "$vol:/persist" --entrypoint ""
check "dev-restart-self is on PATH and dev-init with no marker still exits 0 and makes no request" in_image '
  set -e
  command -v dev-restart-self
  dev-restart-self --resume
  dev-init >/dev/null 2>&1' \
  -v "$vol:/persist" --entrypoint ""
check "dev-init on an empty volume mounted at /persist leaves node-owned subdirs" in_image '
  for d in claude codex gh agentsview; do [ "$(stat -c %u "/persist/$d")" = 1000 ] || exit 1; done' \
  -v "$vol:/persist"
check "dev-init seeds installMethod into an existing .claude.json without touching other keys" in_image '
  set -e
  echo "{\"keep\":1}" > /persist/claude/.claude.json
  dev-init >/dev/null 2>&1; dev-init >/dev/null 2>&1
  # claude itself (via dev-doctor) adds keys too, so only these two are compared
  [ "$(jq -c "{keep, installMethod}" /persist/claude/.claude.json)" = "{\"keep\":1,\"installMethod\":\"native\"}" ]
  [ "$(stat -c %a /persist/claude/.claude.json)" = 600 ]'
# Claude's login directory (CLAUDE_SECURESTORAGE_CONFIG_DIR) shared by two
# containers, each with its own CLAUDE_CONFIG_DIR volume, as Coder's "shared"
# Claude login sets it up: the first to start moves its older login in; the
# second keeps its own, unused. Without the variable nothing moves.
authvol=$(docker volume create --label "$RUN_ID")
cfga=$(docker volume create --label "$RUN_ID")
cfgb=$(docker volume create --label "$RUN_ID")
CREDS='{"claudeAiOauth":{"accessToken":"sk-ant-oat01-first","refreshToken":"r","expiresAt":4102444800000,"scopes":["user:inference"],"subscriptionType":"max"}}'
check "dev-init moves an older Claude login into an empty shared login dir, which Claude then reads" in_image '
  set -e
  printf "%s\n" "$CREDS" > /persist/claude/.credentials.json
  dev-init >/dev/null 2>&1
  [ ! -e /persist/claude/.credentials.json ]
  [ "$(stat -c %u:%a /persist/claude-auth/.credentials.json)" = 1000:600 ]
  ! ls -A /persist/claude-auth | grep "^\.credentials\.json\."
  claude auth status --json | jq -e ".loggedIn == true and .authMethod == \"claude.ai\""' \
  -e CREDS="$CREDS" -e CLAUDE_SECURESTORAGE_CONFIG_DIR=/persist/claude-auth \
  -v "$cfga:/persist/claude" -v "$authvol:/persist/claude-auth" --entrypoint ""
check "dev-init in a second container leaves the shared login and its own older one as they are" in_image '
  set -e
  printf "{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-oat01-second\"}}\n" > /persist/claude/.credentials.json
  dev-init >/dev/null 2>&1
  grep -q sk-ant-oat01-second /persist/claude/.credentials.json
  grep -q sk-ant-oat01-first /persist/claude-auth/.credentials.json' \
  -e CLAUDE_SECURESTORAGE_CONFIG_DIR=/persist/claude-auth \
  -v "$cfgb:/persist/claude" -v "$authvol:/persist/claude-auth" --entrypoint ""
check "without CLAUDE_SECURESTORAGE_CONFIG_DIR (a private login) dev-init leaves the Claude login where it is" in_image '
  set -e
  printf "%s\n" "$CREDS" > /persist/claude/.credentials.json
  dev-init >/dev/null 2>&1
  grep -q sk-ant-oat01-first /persist/claude/.credentials.json
  [ ! -e /persist/claude-auth/.credentials.json ]
  claude auth status --json | jq -e ".loggedIn == true"' \
  -e CREDS="$CREDS" --entrypoint ""
check "dev-init keeps an existing top-level sandbox_mode and ignores one inside a table" in_image '
  set -e
  printf "sandbox_mode = \"workspace-write\"\n" > /persist/codex/config.toml
  dev-init >/dev/null 2>&1
  [ "$(cat /persist/codex/config.toml)" = "sandbox_mode = \"workspace-write\"" ]
  printf "[profiles.x]\nsandbox_mode = \"read-only\"\n" > /persist/codex/config.toml
  dev-init >/dev/null 2>&1
  head -n 2 /persist/codex/config.toml | grep -qx "sandbox_mode = \"danger-full-access\""
  grep -qx "\[profiles.x\]" /persist/codex/config.toml'
rootvol=$(docker volume create --label "$RUN_ID")
# The volume must not be empty, or Docker copies the image's node-owned
# directory into it again on the next mount.
docker run --rm --user root -v "$rootvol:/persist/claude" "$IMAGE" \
  bash -c 'touch /persist/claude/.root-owned && chown -R root:root /persist/claude'
check "dev-init warns but exits 0 (twice) with a root-owned /persist/claude" in_image '
  out=$( { dev-init; echo "rc=$?"; dev-init; echo "rc=$?"; } 2>&1 )
  echo "$out"
  [ "$(echo "$out" | grep -c "^rc=0$")" = 2 ] &&
  echo "$out" | grep -q "WARNING: /persist/claude is not writable" &&
  echo "$out" | grep -q "chown 1000:1000" &&
  echo "$out" | grep -q "FAIL claude state dir"' \
  -v "$rootvol:/persist/claude"
# A volume that predates a contract directory (cbundy/dev-system#269): /persist
# is root-owned 0755 and holds only the older tool dirs, so node cannot mkdir the
# newer one. Docker copies the image's /persist into an EMPTY volume only, so
# the seed makes it non-empty first, then drops the newest dir and hands
# /persist to root - exactly what a workspace from before that directory has.
oldvol=$(docker volume create --label "$RUN_ID")
docker run --rm --user root -v "$oldvol:/persist" "$IMAGE" bash -c '
  rm -rf /persist/dev-restart-self
  for t in claude codex gh agentsview; do touch /persist/$t/.seed; done
  chown root:root /persist && chmod 0755 /persist'
check "dev-init creates a missing contract dir as 1000:1000 0700 on a volume that predates it, and a second run is quiet" in_image '
  out=$( { dev-init; echo "rc=$?"; } 2>&1 ); echo "$out"
  echo "$out" | grep -qx "rc=0" || exit 1
  [ "$(stat -c %u:%g:%a /persist/dev-restart-self)" = 1000:1000:700 ] || { echo "/persist/dev-restart-self: $(stat -c %u:%g:%a /persist/dev-restart-self)"; exit 1; }
  out2=$( { dev-init; echo "rc=$?"; } 2>&1 ); echo "$out2"
  echo "$out2" | grep -qx "rc=0" && ! echo "$out2" | grep -q "dev-init: WARNING: /persist"' \
  -v "$oldvol:/persist" --entrypoint ""
# Existing dirs are never chowned, but a node-owned looser one is tightened.
check "dev-init tightens a node-owned looser contract dir to 0700 and leaves the rest alone" in_image '
  chmod 0755 /persist/codex
  dev-init >/dev/null 2>&1
  [ "$(stat -c %u:%g:%a /persist/codex)" = 1000:1000:700 ]' \
  -v "$oldvol:/persist" --entrypoint ""
# No sudo (Kubernetes with no-new-privileges, say): one WARNING per dir naming
# the fix, and the start still succeeds.
nosudovol=$(docker volume create --label "$RUN_ID")
docker run --rm --user root -v "$nosudovol:/persist" "$IMAGE" bash -c '
  rm -rf /persist/dev-restart-self
  for t in claude codex gh agentsview; do touch /persist/$t/.seed; done
  chown root:root /persist && chmod 0755 /persist'
check "dev-init warns with the exact fix for a missing dir and exits 0 when sudo is unusable" bash -c "
  out=\$(docker run --rm --entrypoint '' --security-opt no-new-privileges -v '$nosudovol:/persist' '$IMAGE' bash -c 'dev-init; echo rc=\$?' 2>&1)
  echo \"\$out\"
  echo \"\$out\" | grep -qx 'rc=0' &&
  echo \"\$out\" | grep -qF 'dev-init: WARNING: /persist/dev-restart-self is missing and cannot be created' &&
  echo \"\$out\" | grep -qF 'sudo install -d -o 1000 -g 1000 -m 0700 /persist/dev-restart-self' &&
  echo \"\$out\" | grep -q 'FAIL dev-restart-self state dir'"

# The start-up warning for /persist dirs with no volume behind them (#78):
# loud, naming each one, but never failing the start.
check "dev-init warns (exit 0) naming every /persist dir with no volume, only those" bash -c "
  want=\$(for n in claude $PERSIST_PLAIN_NAMES; do printf ' /persist/%s' \"\$n\"; done)
  out=\$(docker run --rm --entrypoint '' '$IMAGE' bash -c 'dev-init; echo rc=\$?' 2>&1)
  echo \"\$out\"
  echo \"\$out\" | grep -qx 'rc=0' &&
  echo \"\$out\" | grep -qF \"dev-init: WARNING: no volume behind\$want - \" &&
  ! echo \"\$out\" | grep -E 'no volume behind.*(dev-restart-self)' &&
  out=\$(docker run --rm --entrypoint '' -v \"\$(docker volume create --label '$RUN_ID'):/persist/claude\" '$IMAGE' dev-init 2>&1) &&
  echo \"\$out\" | grep -qF \"dev-init: WARNING: no volume behind\${want# /persist/claude} - \""
check "dev-init: no volume warning with one volume for all of /persist (the k8s / Coder shape)" in_image '
  out=$(dev-init 2>&1); echo "$out"
  ! echo "$out" | grep -q "no volume behind"' \
  -v "$vol:/persist" --entrypoint ""
check "dev-init: no volume warning with a volume per /persist dir (the devcontainer shape)" bash -c "
  args=()
  for t in $PERSIST_NAMES; do
    args+=(-v \"\$(docker volume create --label '$RUN_ID'):/persist/\$t\")
  done
  out=\$(docker run --rm --entrypoint '' \"\${args[@]}\" '$IMAGE' dev-init 2>&1)
  echo \"\$out\"
  ! echo \"\$out\" | grep -q 'no volume behind'"

# cbundy/dev-system#101: with no systemd in the container, systemctl must fail,
# so a tool that installs a user service falls back to running its daemon
# itself at once instead of waiting on a unit that never starts.
check "systemctl fails without systemd, and no build-time systemd unit ships" in_image '
  out=$(systemctl --user daemon-reload 2>&1); rc=$?; echo "$out"
  [ $rc -ne 0 ] && echo "$out" | grep -q "systemd is not running" && [ ! -e ~/.config/systemd ]' \
  --entrypoint ""

# Start-up drop-ins (init.d): an image built on this one adds steps of its own. Two added by hand
# stand in for it: both run, in name order, with dev-init's log, and the one that exits non-zero is
# reported and stops neither the one after it nor the start.
check "dev-init runs the init.d drop-ins in name order, and one that fails stops neither the next nor the start" in_image '
  printf "%s\n" "log \"drop-in one ran\"" "exit 3" | sudo -n tee /usr/local/share/dev-system/init.d/90-one.sh >/dev/null
  printf "%s\n" "log \"drop-in two ran\"" | sudo -n tee /usr/local/share/dev-system/init.d/91-two.sh >/dev/null
  out=$(dev-init 2>&1); rc=$?; echo "$out"
  [ "$rc" -eq 0 ] || exit 1
  echo "$out" | grep -qF "dev-init: drop-in one ran" &&
  echo "$out" | grep -qF "dev-init: WARNING: start-up drop-in /usr/local/share/dev-system/init.d/90-one.sh exited 3 - carrying on" &&
  [ "$(echo "$out" | grep -n "drop-in one ran" | cut -d: -f1)" -lt "$(echo "$out" | grep -n "drop-in two ran" | cut -d: -f1)" ]' --entrypoint ""

# Hindsight's MCP server: registered for the user in .claude.json while the
# runtime configures Hindsight, taken out again when it does not, and a second run is quiet.
check "dev-init registers the Hindsight MCP server while HINDSIGHT_API_URL is set, once, and removes it when it is not" in_image '
  f=$CLAUDE_CONFIG_DIR/.claude.json
  out=$(HINDSIGHT_API_URL=http://127.0.0.1:1 dev-init 2>&1); echo "$out" | grep -i hindsight
  echo "$out" | grep -qF "dev-init: registered the Hindsight MCP server for Claude in $f" &&
  [ "$(jq -c .mcpServers.hindsight "$f")" = "{\"type\":\"stdio\",\"command\":\"node\",\"args\":[\"/opt/hindsight/coding-agents/dist/mcp-server.js\"],\"env\":{\"HINDSIGHT_MCP_HARNESS\":\"claude-code\"}}" ] &&
  [ "$(jq -r .installMethod "$f")" = native ] || exit 1
  out=$(HINDSIGHT_API_URL=http://127.0.0.1:1 dev-init 2>&1)
  ! echo "$out" | grep -q "Hindsight MCP server" || { echo "second run: $out"; exit 1; }
  out=$(env -u HINDSIGHT_API_URL dev-init 2>&1)
  echo "$out" | grep -qF "dev-init: removed the Hindsight MCP server from $f" &&
  [ "$(jq -c ".mcpServers.hindsight // null" "$f")" = null ]' --entrypoint ""
# Its hooks: in Claude's user settings whether or not Hindsight is configured, beside what is there
# already, once, and still there after dev-init has installed plugins (which writes the same file).
# Not in an image that runs them from machine-wide settings of its own.
base_check "dev-init keeps the Hindsight hooks in Claude's user settings, and leaves them to machine-wide settings that have them" in_image '
  f=$CLAUDE_CONFIG_DIR/settings.json; list=/usr/local/share/dev-system/hindsight-hooks.json
  echo "{\"model\":\"opus\",\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"mine\"}]}]}}" > "$f"
  out=$(env -u HINDSIGHT_API_URL dev-init 2>&1); echo "$out" | grep -i hindsight; jq -c . "$f"
  echo "$out" | grep -qF "dev-init: registered the Hindsight hooks for Claude in $f" &&
  jq -e --slurpfile l "$list" ".model == \"opus\" and .hooks.Stop[0].hooks[0].command == \"mine\" and .hooks.Stop[1:] == \$l[0].hooks.Stop and
    .hooks.SessionStart == \$l[0].hooks.SessionStart and .hooks.UserPromptSubmit == \$l[0].hooks.UserPromptSubmit" "$f" >/dev/null || exit 1
  out=$(dev-init 2>&1)
  ! echo "$out" | grep -q "Hindsight hooks" || { echo "second run: $out"; exit 1; }
  sudo -n cp "$list" /etc/claude-code/managed-settings.json
  out=$(dev-init 2>&1)
  echo "$out" | grep -qF "dev-init: removed the Hindsight hooks from $f" &&
  [ "$(jq -c .hooks "$f")" = "{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"mine\"}]}]}" ]' --entrypoint ""
check "dev-init registers no Hindsight MCP server when Hindsight is not configured" in_image '
  out=$(env -u HINDSIGHT_API_URL dev-init 2>&1)
  ! echo "$out" | grep -q "Hindsight MCP server" && [ "$(jq -c ".mcpServers // null" "$CLAUDE_CONFIG_DIR/.claude.json")" = null ]' --entrypoint ""
