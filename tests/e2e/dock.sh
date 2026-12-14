#!/usr/bin/env bash
# E2E: OBS のドック用の小さい状態表示 (/dock)
#   1. 起動時に [DOCK] の URL (観測専用のトークン付き) を出す
#   2. ページは CSP (Trusted Types 必須・外からの読み込みなし) 付きで返り、文字は textContent でだけ入れる
#   3. 観測専用のトークンで、起動忘れ (score_tool) を含む稼働状態が届く。チャットは届かない
set -euo pipefail
cd "$(dirname "$0")/../.."
BIN=./zig-out/bin
DIR=$(mktemp -d)
PORT=3095
URL="ws://127.0.0.1:$PORT/ws"
W=0; E=0
cleanup() { [ "$E" -gt 0 ] && kill "$E" 2>/dev/null; [ "$W" -gt 0 ] && { kill -INT "$W" 2>/dev/null || true; sleep 0.3; kill -9 "$W" 2>/dev/null || true; }; echo "logs: $DIR"; }
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

"$BIN/WEAVE" --no-twitch --mock-obs --mock-obs-file "$DIR/obs.jsonl" --dash-port $PORT --node-port 8095 \
  --audit-log "$DIR/audit.log" --history "$DIR/history.jsonl" --state-dir "$DIR/state" \
  --dashboard-token fulltok --observer-token obstok --expect wasm-apps/score_tool.json > "$DIR/weave.log" 2>&1 &
W=$!
for _ in $(seq 1 100); do grep -q "Ready in" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done

# --- 1 ---
grep -q "/dock?token=obstok" "$DIR/weave.log" || fail "the dock URL is not printed"
echo "ok 1: dock URL printed (observer token)"

# --- 2 ---
curl -s -D "$DIR/h.txt" -o "$DIR/page.html" "http://127.0.0.1:$PORT/dock"
grep -q "200 OK" "$DIR/h.txt" || fail "the dock page is not served"
grep -qi "require-trusted-types-for 'script'" "$DIR/h.txt" || fail "no Trusted Types in the CSP"
grep -q "textContent" "$DIR/page.html" && ! grep -qE "\.(innerHTML|outerHTML)|insertAdjacentHTML|document\.write" "$DIR/page.html" || fail "the page does not insert text as text only"
echo "ok 2: page with CSP, text only"

# --- 3 ---
"$BIN/weave" topic echo --url "$URL" --token obstok > "$DIR/obs.jsonl.out" 2>/dev/null &
E=$!
sleep 0.6
"$BIN/weave" topic pub --url "$URL" --token fulltok ext.twitch.chat.message '{"user":"u","message":"secret chat"}' >/dev/null 2>&1
sleep 0.8
grep -q '"topic":"core.health.summary"' "$DIR/obs.jsonl.out" || fail "the health summary does not reach the dock"
grep -q '"node":"score_tool","status":"missing"' "$DIR/obs.jsonl.out" || fail "the missing plugin is not in what the dock receives"
grep -q "secret chat" "$DIR/obs.jsonl.out" && fail "chat reached the dock (observer token)"
echo "ok 3: the dock gets the state (score_tool missing), not the chat"
echo "PASS"
