#!/usr/bin/env bash
# E2E: weave suggest — いまの状態と履歴から、次に打つコマンドを提案する (実行はしない)
#   1. 動いている WEAVE: 起動忘れ (score_tool) に「起動していない・そのせいで scoreboard も」とコマンドを出す
#   2. 何度も落ちて止めたプラグイン (loop_node) に、履歴を確かめるコマンドを出す
#   3. --json は JSON で、running が true
#   4. WEAVE を止めた後でも、履歴だけから「繰り返し止まった」を出す
set -euo pipefail
cd "$(dirname "$0")/../.."
BIN=./zig-out/bin
DIR=$(mktemp -d)
PORT=3081
URL="ws://127.0.0.1:$PORT/ws"
H="$DIR/history.jsonl"
W=0
cleanup() { [ "$W" -gt 0 ] && { kill -INT "$W" 2>/dev/null || true; sleep 0.3; kill -9 "$W" 2>/dev/null || true; }; echo "logs: $DIR"; }
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

"$BIN/WEAVE" --no-twitch --mock-obs --mock-obs-file "$DIR/obs.jsonl" \
  --dash-port $PORT --node-port 8081 --audit-log "$DIR/audit.log" --history "$H" --state-dir "$DIR/state" \
  --dashboard-token tok --expect wasm-apps/score_tool.json \
  wasm-apps/scoreboard.wasm wasm-apps/loop_node.wasm > "$DIR/weave.log" 2>&1 &
W=$!
for _ in $(seq 1 100); do grep -q "Ready in" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
sleep 0.5

# --- 1 ---
"$BIN/weave" suggest --url "$URL" --token tok --history "$H" > "$DIR/s1.txt"
grep -q "score_tool が起動していません (そのせいで scoreboard も止まっています)" "$DIR/s1.txt" || fail "missing score_tool was not explained with its impact"
grep -q '^     \$ weave ' "$DIR/s1.txt" || fail "no command was suggested"
grep -q "WEAVE は実行しません" "$DIR/s1.txt" || fail "it does not say that nothing is executed"
echo "ok 1: missing plugin → why (with impact) + commands"

# --- 2: loop_node を何度も落として止めさせる ---
for i in $(seq 1 6); do
  "$BIN/weave" topic pub --url "$URL" --token tok ext.twitch.chat.message "{\"user\":\"x$i\",\"message\":\"!freeze $i\"}" >/dev/null 2>&1
  sleep 0.2
done
for _ in $(seq 1 50); do grep -q '"node":"loop_node".*"quarantined"' "$H" 2>/dev/null && break; sleep 0.1; done
"$BIN/weave" suggest --url "$URL" --token tok --history "$H" > "$DIR/s2.txt"
grep -q "loop_node は何度も落ちたので止めています" "$DIR/s2.txt" || fail "the quarantined plugin was not explained"
grep -A2 "loop_node は何度も落ちた" "$DIR/s2.txt" | grep -q '\$ weave history --since 10m' || fail "no history command for the quarantined plugin"
echo "ok 2: quarantined plugin → look at the history, then restart"

# --- 3 ---
"$BIN/weave" suggest --url "$URL" --token tok --history "$H" --json > "$DIR/s3.json"
python3 - "$DIR/s3.json" <<'PY' || fail "--json is not the expected JSON"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["running"] is True, d
assert any(s["node"] == "score_tool" and s["commands"] for s in d["suggestions"]), d
PY
echo "ok 3: --json"
kill -0 $W || fail "WEAVE died"

# --- 4: 止めた後、履歴だけから ---
kill -INT $W; for _ in $(seq 1 40); do kill -0 $W 2>/dev/null || break; sleep 0.05; done; W=0
"$BIN/weave" suggest --url "$URL" --history "$H" > "$DIR/s4.txt"
grep -q "WEAVE が動いていないので" "$DIR/s4.txt" || fail "it does not say WEAVE is not running"
grep -q "loop_node はこの 30 分で [0-9]* 回止まっています" "$DIR/s4.txt" || fail "repeated stops were not found from the history"
echo "ok 4: from the history alone after WEAVE stopped"
echo "PASS"
