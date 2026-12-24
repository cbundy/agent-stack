#!/bin/bash
# shellcheck disable=SC2015,SC2030,SC2031,SC2317,SC2329
# SC2015: `a && b || fail` is meant: fail when either is false. SC2030 and SC2031: each case runs in a
# subshell with its own environment. SC2317 and SC2329: log is called by the sourced library.
#
# Plain-shell test for hindsight.sh (cbundy/dev-system#1394): when Hindsight counts as configured,
# which server address is reported, the MCP server entry dev-init keeps in Claude's .claude.json
# (added while configured, removed when not, a user's own server of the same name never touched)
# and the hooks it keeps in Claude's user settings. No container, no network.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
BASE="$SCRIPT_DIR/.."

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
unset HINDSIGHT_API_URL HINDSIGHT_CONFIG
export HOME="$tmp/home" HINDSIGHT_CLIENT_DIR="$tmp/client"
mkdir -p "$HOME" "$HINDSIGHT_CLIENT_DIR/dist"
: > "$HINDSIGHT_CLIENT_DIR/dist/mcp-server.js"
log() { echo "log: $*"; }
# shellcheck source=../hindsight.sh
. "$BASE/hindsight.sh"
SERVER="$HINDSIGHT_CLIENT_DIR/dist/mcp-server.js"

# 1. Configured: by HINDSIGHT_API_URL, or by a non-empty config file (HINDSIGHT_CONFIG or the default path).
! hindsight_configured || fail "1: configured with no URL and no file"
(export HINDSIGHT_API_URL=http://h.example; hindsight_configured) || fail "1: a URL must count"
mkdir -p "$HOME/.hindsight"
: > "$HOME/.hindsight/coding-agent.json"
! hindsight_configured || fail "1: an empty config file must not count"
echo '{"apiUrl":"http://file.example"}' > "$HOME/.hindsight/coding-agent.json"
hindsight_configured || fail "1: the default config file must count"
[ "$(hindsight_api_url)" = http://file.example ] || fail "1: the file's apiUrl: $(hindsight_api_url)"
[ "$(HINDSIGHT_API_URL=http://env.example hindsight_api_url)" = http://file.example ] || fail "1: the file wins over the environment"
echo '{"bankId":"b"}' > "$tmp/other.json"
[ "$(HINDSIGHT_CONFIG="$tmp/other.json" HINDSIGHT_API_URL=http://env.example hindsight_api_url)" = http://env.example ] \
  || fail "1: a file without apiUrl leaves the environment's"
[ -z "$(HINDSIGHT_CONFIG="$tmp/other.json" hindsight_api_url)" ] || fail "1: no address anywhere must print nothing"
rm -f "$HOME/.hindsight/coding-agent.json"

# 2. The MCP entry. Not configured: nothing is added and the file is not rewritten.
cfg="$tmp/claude.json"
echo '{"installMethod":"native"}' > "$cfg"
before=$(stat -c %i "$cfg")
out=$(hindsight_seed_mcp "$cfg")
[ -z "$out" ] && [ "$(stat -c %i "$cfg")" = "$before" ] && [ "$(jq -c . "$cfg")" = '{"installMethod":"native"}' ] || fail "2: not configured: $out $(cat "$cfg")"
# Configured: the entry is added as `claude mcp add --scope user` writes it, other keys kept.
export HINDSIGHT_API_URL=http://h.example
out=$(hindsight_seed_mcp "$cfg")
want=$(jq -cn --arg s "$SERVER" '{installMethod: "native", mcpServers: {hindsight: {type: "stdio", command: "node", args: [$s], env: {HINDSIGHT_MCP_HARNESS: "claude-code"}}}}')
[ "$(jq -c . "$cfg")" = "$want" ] || fail "2: added entry: $(cat "$cfg")"
case "$out" in "log: registered the Hindsight MCP server"*) ;; *) fail "2: log: $out" ;; esac
# A second run changes nothing and says nothing.
before=$(stat -c %i "$cfg")
out=$(hindsight_seed_mcp "$cfg")
[ -z "$out" ] && [ "$(stat -c %i "$cfg")" = "$before" ] || fail "2: second run: $out"
# No longer configured: this image's entry is taken out, other servers and keys stay.
jq '.mcpServers.other = {command: "x"}' "$cfg" > "$cfg.n" && mv "$cfg.n" "$cfg"
unset HINDSIGHT_API_URL
out=$(hindsight_seed_mcp "$cfg")
[ "$(jq -c . "$cfg")" = '{"installMethod":"native","mcpServers":{"other":{"command":"x"}}}' ] || fail "2: removed entry: $(cat "$cfg")"
case "$out" in "log: removed the Hindsight MCP server"*) ;; *) fail "2: removal log: $out" ;; esac
# A server the user registered under the same name is never replaced or removed.
jq '.mcpServers.hindsight = {command: "mine"}' "$cfg" > "$cfg.n" && mv "$cfg.n" "$cfg"
mine=$(jq -c . "$cfg")
out=$(hindsight_seed_mcp "$cfg"; HINDSIGHT_API_URL=http://h.example hindsight_seed_mcp "$cfg")
[ -z "$out" ] && [ "$(jq -c . "$cfg")" = "$mine" ] || fail "2: the user's own server: $out $(cat "$cfg")"
# No client in the image, a missing file or bad JSON: nothing happens.
echo '{"installMethod":"native"}' > "$cfg"
(export HINDSIGHT_API_URL=http://h.example HINDSIGHT_CLIENT_DIR="$tmp/none"; hindsight_seed_mcp "$cfg")
[ "$(jq -c . "$cfg")" = '{"installMethod":"native"}' ] || fail "2: no client: $(cat "$cfg")"
(export HINDSIGHT_API_URL=http://h.example; hindsight_seed_mcp "$tmp/missing.json") || fail "2: a missing file must not fail"
echo 'not json' > "$cfg"
(export HINDSIGHT_API_URL=http://h.example; hindsight_seed_mcp "$cfg") || fail "2: bad JSON must not fail"
[ "$(cat "$cfg")" = 'not json' ] || fail "2: bad JSON was rewritten"

# 3. The image's list of hooks: valid JSON, exactly the three hook events, each one command that runs
#    a file of the client under its fixed path; and dev-init calls the seeds after it seeds .claude.json.
list="$BASE/hindsight-hooks.json"
[ "$(jq -c '.hooks | keys' "$list")" = '["SessionStart","Stop","UserPromptSubmit"]' ] || fail "3: hook events: $(jq -c '.hooks | keys' "$list")"
[ "$(jq -r '[.hooks[][].hooks[].command] | length' "$list")" = 3 ] || fail "3: one command per event"
while IFS= read -r cmd; do
  case "$cmd" in 'node "/opt/hindsight/coding-agents/dist/claude-'*'.js"') ;; *) fail "3: unexpected hook command: $cmd" ;; esac
done < <(jq -r '.hooks[][].hooks[].command' "$list")
order=$(grep -nE '^(seed_claude_config|seed_hindsight_mcp|seed_hindsight_hooks)$' "$BASE/dev-init" | cut -d: -f2 | tr '\n' ' ')
[ "$order" = "seed_claude_config seed_hindsight_mcp seed_hindsight_hooks " ] || fail "3: dev-init order: $order"

# 4. The hooks in Claude's user settings. The list names this test's client.
HINDSIGHT_HOOKS_FILE="$tmp/hooks.json"
CLAUDE_MANAGED_SETTINGS="$tmp/managed.json"
sed "s|/opt/hindsight/coding-agents|$HINDSIGHT_CLIENT_DIR|" "$list" > "$HINDSIGHT_HOOKS_FILE"
: > "$HINDSIGHT_CLIENT_DIR/dist/claude-hook.js"
st="$tmp/settings.json"
hooks=$(jq -c .hooks "$HINDSIGHT_HOOKS_FILE")
# No settings file: made with the hooks, mode 0600, also while the client is not configured.
! hindsight_configured || fail "4: the test must run with the client not configured"
! hindsight_hooks_ready "$st" || fail "4: ready with no settings file"
out=$(hindsight_seed_hooks "$st")
[ "$(jq -c . "$st")" = "{\"hooks\":$hooks}" ] && [ "$(stat -c %a "$st")" = 600 ] || fail "4: new file: $(cat "$st")"
[ "$out" = "log: registered the Hindsight hooks for Claude in $st" ] || fail "4: log: $out"
hindsight_hooks_ready "$st" || fail "4: not ready after the seed"
# A second run changes nothing and says nothing, also when the user has added a hook since.
same() { # same <what>: the seed leaves $st as it is, without a word
  local ino text
  ino=$(stat -c %i "$st"); text=$(cat "$st")
  out=$(hindsight_seed_hooks "$st")
  [ -z "$out" ] && [ "$(stat -c %i "$st")" = "$ino" ] && [ "$(cat "$st")" = "$text" ] || fail "4: $1: $out $(cat "$st")"
}
same "second run"
jq '.hooks.Stop += [{hooks: [{type: "command", command: "mine"}]}]' "$st" > "$st.n" && mv "$st.n" "$st"
same "a hook of the user's after ours"
# Settings and hooks of the user's own are kept, in the same event and the same group too, and an
# older entry of the client's is replaced.
jq -n --arg c "node \"$HINDSIGHT_CLIENT_DIR/dist/claude-old-hook.js\"" '{model: "opus", hooks: {
  Stop: [{hooks: [{type: "command", command: "mine"}, {type: "command", command: $c}]}],
  PreToolUse: [{matcher: "Bash", hooks: [{type: "command", command: "guard"}]}, {hooks: [{type: "command", command: $c}]}],
  SubagentStop: [{hooks: [{type: "command", command: $c}]}]}}' > "$st"
! hindsight_hooks_ready "$st" || fail "4: ready with an older entry"
hindsight_seed_hooks "$st" > /dev/null
want=$(jq -cn --argjson h "$hooks" '{model: "opus", hooks: {
  Stop: ([{hooks: [{type: "command", command: "mine"}]}] + $h.Stop),
  PreToolUse: [{matcher: "Bash", hooks: [{type: "command", command: "guard"}]}],
  SessionStart: $h.SessionStart, UserPromptSubmit: $h.UserPromptSubmit}}')
[ "$(jq -cS . "$st")" = "$(printf '%s' "$want" | jq -cS .)" ] || fail "4: merged: $(jq -c . "$st")"
same "second run after a merge"
# Machine-wide settings that run the client's hooks (an image built on this one): ours come out, so
# none runs twice. Ones without them change nothing.
echo '{"worktree":{"baseRef":"head"}}' > "$CLAUDE_MANAGED_SETTINGS"
same "machine-wide settings without the hooks"
jq '.worktree = {baseRef: "head"}' "$HINDSIGHT_HOOKS_FILE" > "$CLAUDE_MANAGED_SETTINGS"
out=$(hindsight_seed_hooks "$st")
[ "$(jq -c . "$st")" = '{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"mine"}]}],"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"guard"}]}]}}' ] || fail "4: taken out: $(cat "$st")"
[ "$out" = "log: removed the Hindsight hooks from $st" ] || fail "4: removal log: $out"
hindsight_hooks_ready "$st" || fail "4: hooks in the machine-wide settings must count"
same "second run with them in the machine-wide settings"
rm "$st"
hindsight_seed_hooks "$st"
[ ! -e "$st" ] || fail "4: a settings file was made for nothing"
rm "$CLAUDE_MANAGED_SETTINGS"
# No client in the image: nothing is made. Settings that do not parse are left alone, with a warning.
(HINDSIGHT_CLIENT_DIR="$tmp/none"; hindsight_seed_hooks "$st")
[ ! -e "$st" ] || fail "4: hooks for a client that is not there"
echo 'not json' > "$st"
out=$(hindsight_seed_hooks "$st")
[ "$(cat "$st")" = 'not json' ] || fail "4: bad JSON was rewritten"
case "$out" in "log: WARNING: could not read the hooks in $st"*) ;; *) fail "4: bad JSON log: $out" ;; esac
[ -z "$(find "$tmp" -name 'settings.json.*')" ] || fail "4: a temporary file was left behind"

echo "hindsight.test.sh: all checks passed"
