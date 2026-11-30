#!/usr/bin/env bash
# graspium.koplugin: runs every local check.
# Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later
#   bash tests/run.sh            (from koreader-plugin/; needs luajit, node, curl, zip, md5/md5sum)
# 1. syntax/load check of every Lua file with LuaJIT (KOReader's Lua), node --check, bash -n,
#    and every user-facing string has a German entry
# 2. unit tests of the pure modules, 3. background-job loop with a simulated fork,
# 4. mock server + plugin flows (main.lua with KOReader stubbed), 5. protocol check against the mock.
set -uo pipefail
cd "$(dirname "$0")/.."
export GRASPIUM_TEST_TMP="$PWD/tests/.tmp"
mkdir -p "$GRASPIUM_TEST_TMP"
PORT="${PORT:-8797}"
fail=0

echo "== 1. syntax"
n=0
for f in graspium.koplugin/*.lua tests/*.lua tests/lib/*.lua; do
  if luajit -bl "$f" > /dev/null; then n=$((n + 1)); else echo "FAIL $f"; fail=1; fi
done
node --check tests/mock/server.mjs || fail=1
bash -n install-kobo.sh || fail=1
bash -n tests/fixtures/make-epub.sh || fail=1
echo "syntax: $n Lua files ok, mock ok, shell scripts ok"
luajit tests/check_l10n.lua || fail=1

echo "== 2. unit tests"
luajit tests/test_unit.lua || fail=1

echo "== 3. background job loop"
luajit tests/test_bgjob.lua || fail=1

echo "== 4. plugin flows against the mock"
bash tests/fixtures/make-epub.sh "$GRASPIUM_TEST_TMP/test.epub" > /dev/null
start_mock() {
  node tests/mock/server.mjs "$PORT" > "$GRASPIUM_TEST_TMP/mock.log" 2>&1 &
  MOCK_PID=$!
  for _ in $(seq 1 50); do
    grep -q listening "$GRASPIUM_TEST_TMP/mock.log" 2>/dev/null && return 0
    perl -e 'select(undef,undef,undef,0.1)'
  done
  echo "mock did not start"; cat "$GRASPIUM_TEST_TMP/mock.log"; return 1
}
start_mock || exit 1
luajit tests/test_plugin.lua "http://127.0.0.1:$PORT" "$GRASPIUM_TEST_TMP/test.epub" || fail=1
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null

echo "== 5. protocol check against a fresh mock"
start_mock || exit 1
luajit tests/protocol-check.lua --base "http://127.0.0.1:$PORT" --code K7M2Q9XA --stream --unpair || fail=1
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null

if [ "$fail" = 0 ]; then echo "ALL CHECKS PASSED"; else echo "SOME CHECKS FAILED"; fi
exit "$fail"
