# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154
#
# Section 2 of the base image container tests. Sourced by test.sh after lib.sh, which
# provides IMAGE, RUN_ID, SECRET, check, in_image and the rest; never run directly.

echo "== 2. toolchain"
for tool in node npm claude codex gh git uv uvx agentsview shellcheck; do
  check "$tool runs --version as node" in_image "[ \"\$(id -un)\" = node ] && $tool --version"
done
# The base holds nothing of the factory that cbundy/dev-system builds on it: none of its commands,
# tools or libraries, empty drop-in directories, and a start-up and a health check that never name
# it. Held only for the base itself, not for an image built on it.
base_check "the base holds no factory command, tool or library, and its drop-in directories are empty" in_image '
  for c in treehouse psql dev-query factory-db-bootstrap factory-db-migrate; do
    ! command -v "$c" >/dev/null 2>&1 || { echo "$c is on PATH"; exit 1; }
  done
  ! ls /usr/local/bin/fabriek-* /usr/local/bin/callum-flow-* >/dev/null 2>&1 || { echo "factory commands are installed"; exit 1; }
  s=/usr/local/share/dev-system
  for f in heartbeat-loop heartbeat-state event-push-loop factory-event-push-loop factory-db.sh factory-db trusted-authors.sh claim-events.sh fabriek-env.sh github-health.sh; do
    [ ! -e "$s/$f" ] || { echo "$s/$f is installed"; exit 1; }
  done
  [ ! -e /usr/local/share/callum-tools ] && [ ! -e /persist/events ] || { echo "callum-tools or /persist/events is there"; exit 1; }
  for d in init.d doctor.d stop.d persist-dirs.d; do
    [ -d "$s/$d" ] && [ "$(stat -c %a "$s/$d")" = 755 ] && [ -z "$(ls -A "$s/$d")" ] || { echo "$s/$d is missing, not 0755 or not empty"; exit 1; }
  done' --entrypoint ""
base_check "dev-init and dev-doctor run to the end and never name the factory" in_image '
  out=$(dev-init 2>&1); rc=$?; echo "$out"
  [ "$rc" -eq 0 ] || exit 1
  doc=$(dev-doctor --warn-only 2>&1); echo "$doc"
  ! printf "%s\n%s\n" "$out" "$doc" | grep -iE "fabriek|callum-flow|factory|heartbeat|treehouse|trusted author|not found|No such file" || exit 1
  echo "$doc" | grep -q "^dev-doctor: OK   uv is on PATH"' --entrypoint ""
# Hindsight memory: the client is baked in at the Dockerfile's pin with the list of its three
# hooks, and with no server address configured they do nothing. The base has no machine-wide
# settings for Claude: with them Claude Code keeps a person's plugins out of some hooks.
hindsight_pin=$(sed -n 's/^ARG HINDSIGHT_AGENTS_VERSION=//p' "$(dirname "${BASH_SOURCE[0]}")/../../Dockerfile")
check "the Hindsight client is installed at the Dockerfile's pin ($hindsight_pin), owned by node, and the list of its Claude hooks names three that exist" in_image "
  [ -n '$hindsight_pin' ] &&
  [ \"\$(jq -r .version /opt/hindsight/coding-agents/package.json)\" = '$hindsight_pin' ] &&
  [ \"\$(stat -c %U /opt/hindsight/coding-agents)\" = node ] && [ ! -L /opt/hindsight/coding-agents ] &&
  [ -f /opt/hindsight/coding-agents/dist/mcp-server.js ] && [ -r /usr/local/share/dev-system/hindsight.sh ] &&
  f=/usr/local/share/dev-system/hindsight-hooks.json && [ \"\$(stat -c %a \$f)\" = 644 ] &&
  [ \"\$(jq -c '.hooks | keys' \$f)\" = '[\"SessionStart\",\"Stop\",\"UserPromptSubmit\"]' ] &&
  jq -r '.hooks[][].hooks[].command' \$f | sed 's/^node \"\\(.*\\)\"\$/\\1/' | while read -r p; do [ -f \"\$p\" ] || { echo \"missing \$p\"; exit 1; }; done &&
  [ \"\$HINDSIGHT_AUTO_INJECT\" = pages ] && [ -z \"\${HINDSIGHT_API_URL:-}\" ]" --entrypoint ""
base_check "Claude has no machine-wide settings" in_image '
  [ -d /etc/claude-code ] && [ -z "$(ls -A /etc/claude-code)" ]' --entrypoint ""
check "with Hindsight not configured its three hooks exit 0 and print nothing" in_image '
  d=$(mktemp -d) && git init -q "$d" && cd "$d" || exit 1
  for h in claude-sessionstart-hook claude-hook claude-stop-hook; do
    out=$(printf "%s" "{\"session_id\":\"11111111-1111-4111-8111-111111111111\",\"transcript_path\":\"/nonexistent.jsonl\",\"cwd\":\"$d\",\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hello\",\"source\":\"startup\"}" |
      env -u HINDSIGHT_API_URL -u HINDSIGHT_CONFIG timeout 20 node /opt/hindsight/coding-agents/dist/$h.js 2>&1); rc=$?
    [ "$rc" = 0 ] && [ -z "$out" ] || { echo "$h: rc=$rc out=$out"; exit 1; }
  done' --entrypoint ""
check "dev-prune-worktrees is installed and runs a dry run in a repo with no bridge worktrees" in_image '
  git init -q /tmp/prune-r && dev-prune-worktrees --workspace /tmp/prune-r | grep -q "no bridge worktrees"'
check "codex helper binaries are installed (codex-code-mode-host)" in_image '
  find "$(npm prefix -g)/lib/node_modules/@openai/codex" -name codex-code-mode-host -type f -perm -u+x | grep -q .'
# The one check that reaches PyPI: a Python repo's gates install their deps
# this way (cbundy/dev-system#149), so only a real install proves they can.
# UV_PYTHON_DOWNLOADS=never pins it to the image's own python3, the one that
# lacks pip and venv.
check "uv installs a package and runs it with the image's python3, as node" in_image '
  [ "$(id -un)" = node ] &&
  UV_PYTHON_DOWNLOADS=never uv run --no-project --with pytest python -c "import pytest"' \
  --entrypoint ""
# The Coder CLI is pinned to the deployment's server version by the Dockerfile's
# CODER_VERSION: a mismatched CLI silently ignores flags (cbundy/dev-system#108).
coder_pin=$(sed -n 's/^ARG CODER_VERSION=//p' "$(dirname "${BASH_SOURCE[0]}")/../../Dockerfile")
check "coder CLI runs as node and reports the Dockerfile's CODER_VERSION pin ($coder_pin)" in_image "
  [ \"\$(id -un)\" = node ] && [ -n '$coder_pin' ] &&
  coder version | grep -q 'v$coder_pin'" \
  --entrypoint ""
