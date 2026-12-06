#!/usr/bin/env bash
# Calls one SimTool MCP tool from a shell and prints its structured result.
#
#   Scripts/mcp-call.sh <simtool> <tool> '<json arguments>'
#   Scripts/mcp-call.sh .build/release/simtool doctor '{}'
#   Scripts/mcp-call.sh simtool test_run '{"test":"login.yml"}'
#
# It starts `simtool mcp` in the working directory (so the project is the one
# found from here), runs `initialize`, `notifications/initialized` and one
# `tools/call`, prints the call's `structuredContent` (or its text when the tool
# answers without any) and exits 0, or 1 when the tool reports an error. stdin
# stays open until the answer arrives: the server stops what a call started
# when its stdin closes, so closing it early would cancel the call.
#
# MCP_CALL_TIMEOUT is the seconds to wait for the answer (default 600). Needs
# macOS's plutil (to read the JSON), bash 3.2 or later. This is a repository
# script, not part of the release archive.
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 <simtool> <tool> '<json arguments>'" >&2
  exit 2
fi

SIMTOOL="$1"
TOOL="$2"
ARGUMENTS="${3:-{\}}"
TIMEOUT="${MCP_CALL_TIMEOUT:-600}"

if [[ ! "$TOOL" =~ ^[A-Za-z0-9_]+$ ]]; then
  echo "mcp-call: '$TOOL' is not a tool name" >&2
  exit 2
fi
if ! command -v plutil >/dev/null 2>&1; then
  echo "mcp-call: plutil is needed to read the JSON answers (macOS)" >&2
  exit 2
fi
# plutil reads JSON and old-style plists alike: a JSON object starts with `{`, and
# converting it to JSON is what fails for anything that is not valid.
if [[ "$ARGUMENTS" != "{"* ]] || ! printf '%s' "$ARGUMENTS" | plutil -convert json -o /dev/null - >/dev/null 2>&1; then
  echo "mcp-call: the arguments are not a JSON object: $ARGUMENTS" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mcp-call.XXXXXX")"
SERVER_PID=""
cleanup() {
  exec 3>&- 2>/dev/null || true
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    # The server stops its children when stdin closes; give it a moment, then insist.
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$SERVER_PID" 2>/dev/null || break
      sleep 1
    done
    kill "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

mkfifo "$WORK/in" "$WORK/out"
"$SIMTOOL" mcp < "$WORK/in" > "$WORK/out" 2> "$WORK/err" &
SERVER_PID=$!
# Opening the pipes ends the server's wait for them; fd 3 is its stdin, held open.
exec 3> "$WORK/in" 4< "$WORK/out"

send() { printf '%s\n' "$1" >&3; }

# Reads lines until the response to request $1; leaves it in $RESPONSE.
await() {
  local id="$1" line seen deadline=$((SECONDS + TIMEOUT))
  while (( SECONDS < deadline )); do
    if IFS= read -r -t 1 line <&4; then
      seen="$(printf '%s' "$line" | plutil -extract id raw -o - - 2>/dev/null || true)"
      if [[ "$seen" == "$id" ]]; then
        RESPONSE="$line"
        return 0
      fi
    elif ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "mcp-call: simtool mcp exited before it answered" >&2
      cat "$WORK/err" >&2
      return 1
    fi
  done
  echo "mcp-call: no answer within ${TIMEOUT}s" >&2
  return 1
}

send '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"mcp-call","version":"1"}}}'
await 1
send '{"jsonrpc":"2.0","method":"notifications/initialized"}'
send "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"$TOOL\",\"arguments\":$ARGUMENTS}}"
await 2

if message="$(printf '%s' "$RESPONSE" | plutil -extract error.message raw -o - - 2>/dev/null)"; then
  echo "mcp-call: $message" >&2
  exit 1
fi
FAILED="$(printf '%s' "$RESPONSE" | plutil -extract result.isError raw -o - - 2>/dev/null || echo false)"
if printf '%s' "$RESPONSE" | plutil -extract result.structuredContent json -o - - 2>/dev/null; then
  :
else
  printf '%s' "$RESPONSE" | plutil -extract result.content.0.text raw -o - - 2>/dev/null || true
  echo
fi
if [[ "$FAILED" == "true" ]]; then
  exit 1
fi
