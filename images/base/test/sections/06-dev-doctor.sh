# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154
#
# Section 6 of the base image container tests. Sourced by test.sh after lib.sh, which
# provides IMAGE, RUN_ID, SECRET, check, in_image and the rest; never run directly.

echo "== 6. dev-doctor"
check "dev-doctor exits non-zero with no auth and prints a hint per failure" bash -c "
  out=\$(docker run --rm '$IMAGE' dev-doctor 2>&1); rc=\$?
  echo \"\$out\"
  [ \$rc -ne 0 ] || exit 1
  fails=\$(echo \"\$out\" | grep -c 'FAIL ' || true)
  warns=\$(echo \"\$out\" | grep -c 'WARN ' || true)
  hints=\$(echo \"\$out\" | grep -c 'fix: ' || true)
  [ \"\$fails\" -ge 3 ] && [ \"\$((fails + warns))\" = \"\$hints\" ] &&
  echo \"\$out\" | grep -q 'claude auth login' &&
  echo \"\$out\" | grep -q 'codex login' &&
  echo \"\$out\" | grep -q 'gh auth login'"
check "dev-doctor warns, without failing, for each /persist dir with no volume behind it" bash -c "
  vol=\$(docker volume create --label '$RUN_ID')
  out=\$(docker run --rm --entrypoint '' -v \"\$vol:/persist/claude\" '$IMAGE' dev-doctor 2>&1)
  echo \"\$out\"
  for t in $PERSIST_PLAIN_NAMES; do
    echo \"\$out\" | grep -q \"WARN \$t state dir /persist/\$t is writable but not on a volume\" || { echo \"no WARN for \$t\"; exit 1; }
  done
  for t in dev-restart-self; do
    echo \"\$out\" | grep -q \"OK   \$t state dir /persist/\$t is writable\" || { echo \"no OK for \$t\"; exit 1; }
  done
  echo \"\$out\" | grep -q 'OK   claude state dir /persist/claude is writable' &&
  [ \"\$(echo \"\$out\" | grep -c 'FAIL ')\" = \"\$(echo \"\$out\" | sed -n 's/^dev-doctor: \\([0-9]*\\) check(s) failed\$/\\1/p')\" ]"
check "dev-doctor prints one memory line (INFO or WARN) and mem-pressure.sh is installed, when the cgroup has memory.events" in_image '
  test -f /usr/local/share/dev-system/mem-pressure.sh
  out=$(dev-doctor --warn-only 2>&1); echo "$out"
  if [ -r /sys/fs/cgroup/memory.events ] || [ -r /sys/fs/cgroup/memory.pressure ]; then
    [ "$(echo "$out" | grep -cE "(INFO|WARN) memory: ")" = 1 ] &&
    echo "$out" | grep -qE "memory: .* MiB / (no limit|[0-9]+ MiB), max events .*OOM kills .*PSI avg10 some .* / full "
  else
    ! echo "$out" | grep -q "memory: "
  fi' --entrypoint ""
vol=$(docker volume create --label "$RUN_ID")
check "dev-doctor FAILs, naming the fix, for a missing /persist/dev-restart-self" in_image '
  sudo -n rm -rf /persist/dev-restart-self
  sudo -n chown root:root /persist
  out=$(dev-doctor 2>&1); echo "$out"
  echo "$out" | grep -q "FAIL dev-restart-self state dir /persist/dev-restart-self is missing or not writable" &&
  echo "$out" | grep -qF "fix: sudo install -d -o 1000 -g 1000 -m 0700 /persist/dev-restart-self"' --entrypoint ""
check "dev-doctor: no persistence WARN with one volume for all of /persist (the k8s / Coder shape)" in_image '
  out=$(dev-doctor --warn-only); echo "$out"
  ! echo "$out" | grep -q "WARN .*state dir"' \
  -v "$vol:/persist"
check "dev-doctor --warn-only exits 0 with the same failures" in_image '
  out=$(dev-doctor --warn-only); rc=$?
  echo "$out"; [ $rc -eq 0 ] && echo "$out" | grep -q "FAIL "'

check "dev-init exits 0 on a repo git refuses (dubious ownership) and dev-doctor fails it with the fix" bash -c "
  out=\$(docker run --rm --user root '$IMAGE' bash -c '
    git init -q /ws
    su node -c \"cd /ws && dev-init; echo dev-init-rc=\\\$?; dev-doctor\"' 2>&1)
  echo \"\$out\"
  echo \"\$out\" | grep -qx 'dev-init-rc=0' &&
  echo \"\$out\" | grep -q 'FAIL git cannot read the repo at /ws' &&
  echo \"\$out\" | grep -q 'safe.directory /ws'"

# dev-version (cbundy/dev-system#271): the image stamps its own release info from the build
# args, and the command and its dev-doctor summary degrade to UNKNOWN offline.
check "the image carries a release stamp with non-empty keys" in_image '
  f=/usr/local/share/dev-system/image-release; cat "$f"
  for k in IMAGE VERSION REVISION CREATED AGENTSVIEW_VERSION CODER_VERSION HINDSIGHT_AGENTS_VERSION; do
    [ -n "$(sed -n "s/^$k=//p" "$f")" ] || { echo "empty $k"; exit 1; }
  done
  [ "$(sed -n "s/^IMAGE=//p" "$f")" = "$WANT_IMAGE" ]' -e WANT_IMAGE="$IMAGE_NAME" --entrypoint ""
check "dev-version offline: every network line UNKNOWN, exit 0, within 5s" in_image '
  start=$(date +%s)
  out=$(dev-version); rc=$?
  echo "$out"
  [ $rc -eq 0 ] && [ $(($(date +%s) - start)) -le 5 ] &&
  ! echo "$out" | grep -q "^dev-version: STALE " &&
  echo "$out" | grep -q "^dev-version: UNKNOWN base-image" &&
  echo "$out" | grep -q "^dev-version: INFO image-layers none"' --network none --entrypoint ""
check "dev-doctor reports a STALE base image as WARN with the rebuild fix, without changing its exit status" in_image '
  # The test container has unrelated FAILs (not logged in), so compare exit codes of a
  # run with an all-OK dev-version against one with a STALE base image: they must match.
  mkdir -p /tmp/stub
  printf "#!/bin/sh\necho \"dev-version: OK base-image running=aaaaaaa latest=aaaaaaa\"\n" > /tmp/stub/dev-version
  chmod +x /tmp/stub/dev-version
  ok_out=$(PATH=/tmp/stub:$PATH dev-doctor 2>&1); ok_rc=$?
  printf "#!/bin/sh\necho \"dev-version: STALE base-image running=aaaaaaa latest=bbbbbbb (x)\"\necho \"dev-version: STALE claude running=1 latest=2\"\n" > /tmp/stub/dev-version
  out=$(PATH=/tmp/stub:$PATH dev-doctor 2>&1); rc=$?
  echo "$out"
  echo "ok run rc=$ok_rc, stale run rc=$rc"
  [ "$ok_rc" -eq "$rc" ] &&
  ! echo "$ok_out" | grep -q "WARN image is out of date" &&
  echo "$out" | grep -q "dev-doctor: WARN image is out of date: STALE base-image" &&
  echo "$out" | grep -A1 "WARN image is out of date" | grep -q "fix: rebuild the container" &&
  ! echo "$out" | grep -q "WARN image is out of date: STALE claude" &&
  [ "$(echo "$out" | grep -c "WARN image is out of date")" = 1 ] &&
  echo "$out" | grep -q "dev-doctor: INFO versions: 1 stale"' --entrypoint ""
check "dev-doctor prints the versions INFO line and still exits 0 offline" in_image '
  out=$(dev-doctor --warn-only); rc=$?
  echo "$out"; [ $rc -eq 0 ] && echo "$out" | grep -q "dev-doctor: INFO versions: "' --network none
# Coder credentials (#1343): dev-restart-self --check, only inside a Coder workspace.
check "dev-doctor WARNs, naming coder_login and a fix, in a Coder workspace with no token, and never FAILs on it" in_image '
  out=$(dev-doctor --warn-only 2>&1); echo "$out"
  echo "$out" | grep -q "WARN coder credentials: .*no Coder session token" &&
  echo "$out" | grep -A1 "WARN coder credentials" | grep -q "fix: .*coder_login.*Coder CLI" &&
  ! echo "$out" | grep -q "FAIL coder credentials"' \
  -e CODER_WORKSPACE_ID=00000000-0000-0000-0000-000000000001 -e CODER_URL=http://coder.invalid \
  -e CODER_SESSION_TOKEN= --entrypoint ""
check "dev-doctor OKs the Coder credentials, naming env, when a token and URL are set, and prints no token" in_image '
  out=$(dev-doctor --warn-only 2>&1); echo "$out"
  echo "$out" | grep -q "OK   coder credentials: credentials found (token from env)" &&
  ! echo "$out" | grep -q "tok-not-printed"' \
  -e CODER_WORKSPACE_ID=00000000-0000-0000-0000-000000000001 -e CODER_URL=http://coder.invalid \
  -e CODER_SESSION_TOKEN=tok-not-printed --entrypoint ""
check "dev-doctor prints no Coder credentials line outside a Coder workspace" in_image '
  out=$(env -u CODER_WORKSPACE_ID dev-doctor --warn-only 2>&1); echo "$out"
  ! echo "$out" | grep -q "coder credentials"' --entrypoint ""

# Health check drop-ins (doctor.d): an image built on this one adds checks of its own. One added by
# hand stands in for it: its FAIL counts and its lines carry dev-doctor's prefix.
check "dev-doctor runs a doctor.d drop-in: its lines are reported and its FAIL counts" in_image '
  before=$(dev-doctor --warn-only 2>&1 | sed -n "s/^dev-doctor: \([0-9]*\) check(s) failed$/\1/p")
  printf "%s\n" "info \"drop-in sees \$workspace\"" "fail \"drop-in check failed\" \"drop-in fix\"" |
    sudo -n tee /usr/local/share/dev-system/doctor.d/90-test.sh >/dev/null
  out=$(dev-doctor --warn-only 2>&1); echo "$out"
  after=$(echo "$out" | sed -n "s/^dev-doctor: \([0-9]*\) check(s) failed$/\1/p")
  echo "$out" | grep -q "^dev-doctor: INFO drop-in sees /" &&
  echo "$out" | grep -qF "dev-doctor: FAIL drop-in check failed" &&
  echo "$out" | grep -qF "dev-doctor:        fix: drop-in fix" &&
  [ "$after" -eq "$((${before:-0} + 1))" ]' --entrypoint ""

# Hindsight memory: information only, off without an address or a config file. On, it is a failure
# when Claude does not run the hooks; dev-init puts them there.
check "dev-doctor: Hindsight off is an INFO line, an address nothing listens on is reported as INFO, a config file counts, and on without its hooks is a FAIL" in_image '
  out=$(env -u HINDSIGHT_API_URL dev-doctor --warn-only 2>&1); echo "$out" | grep -i hindsight
  echo "$out" | grep -q "^dev-doctor: INFO Hindsight memory is off (HINDSIGHT_API_URL is not set and there is no /home/node/.hindsight/coding-agent.json)" || exit 1
  dev-init >/dev/null 2>&1
  out=$(HINDSIGHT_API_URL=http://127.0.0.1:1 dev-doctor --warn-only 2>&1); echo "$out" | grep -i hindsight
  echo "$out" | grep -q "^dev-doctor: INFO Hindsight memory is on: http://127.0.0.1:1, NOT reachable" || exit 1
  echo "{\"apiUrl\":\"http://127.0.0.1:2\"}" > /tmp/hs.json
  out=$(env -u HINDSIGHT_API_URL HINDSIGHT_CONFIG=/tmp/hs.json dev-doctor --warn-only 2>&1); echo "$out" | grep -i hindsight
  echo "$out" | grep -q "^dev-doctor: INFO Hindsight memory is on: http://127.0.0.1:2, NOT reachable" &&
  ! echo "$out" | grep -q "FAIL.*Hindsight" || exit 1
  [ ! -f /etc/claude-code/managed-settings.json ] || exit 0
  rm "$CLAUDE_CONFIG_DIR/settings.json"
  out=$(HINDSIGHT_API_URL=http://127.0.0.1:1 dev-doctor --warn-only 2>&1); echo "$out" | grep -i hindsight
  echo "$out" | grep -qF "dev-doctor: FAIL Hindsight memory is on, but its Claude hooks are not in $CLAUDE_CONFIG_DIR/settings.json"' --entrypoint ""
