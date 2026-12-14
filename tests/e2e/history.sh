#!/usr/bin/env bash
# E2E: 事故の履歴 (.weave/history.jsonl) と weave history
#   1. 起動を記録し、起動忘れ (score_tool) を「停止・そのせいで止まったもの (scoreboard)・直し方」として残す
#   2. 何度も暴走したプラグイン (loop_node) をブレーカーで止めたことと、時間が過ぎて戻ったこと (止まっていた時間) を残す
#   3. 遅延などの細かい揺れでは履歴が増えない (同じ状態のまま待っても行数が変わらない)
#   4. weave history が人の読める形で出す / --json / --since
set -euo pipefail
cd "$(dirname "$0")/../.."
BIN=./zig-out/bin
DIR=$(mktemp -d)
PORT=3071
URL="ws://127.0.0.1:$PORT/ws"
H="$DIR/history.jsonl"
cleanup() {
  kill -INT "${W:-0}" 2>/dev/null || true; sleep 0.3
  kill -9 "${W:-0}" 2>/dev/null || true
  echo "logs: $DIR"
}
trap cleanup EXIT INT TERM

"$BIN/WEAVE" --no-twitch --mock-obs --mock-obs-file "$DIR/obs.jsonl" \
  --dash-port $PORT --node-port 8071 --audit-log "$DIR/audit.log" --history "$H" --state-dir "$DIR/state" \
  --dashboard-token fulltok \
  --expect wasm-apps/score_tool.json \
  wasm-apps/scoreboard.wasm wasm-apps/loop_node.wasm > "$DIR/weave.log" 2>&1 &
W=$!
for _ in $(seq 1 100); do grep -q "Ready in" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
for _ in $(seq 1 30); do grep -q '"kind":"down","node":"score_tool"' "$H" 2>/dev/null && break; sleep 0.1; done

# --- 1 ---
grep -q '"kind":"start"' "$H" || { echo "FAIL: the start of WEAVE was not recorded"; cat "$H"; exit 1; }
grep -q '"kind":"down","node":"score_tool","status":"missing"' "$H" || { echo "FAIL: missing score_tool was not recorded"; cat "$H"; exit 1; }
grep '"node":"score_tool"' "$H" | grep -q '"affected":\["scoreboard"\]' || { echo "FAIL: what score_tool stopped (scoreboard) was not recorded"; cat "$H"; exit 1; }
"$BIN/weave" history --file "$H" > "$DIR/out1.txt"
grep -q "停止      score_tool  起動していない" "$DIR/out1.txt" || { echo "FAIL: weave history does not show the stop"; cat "$DIR/out1.txt"; exit 1; }
grep -q "そのせいで止まったもの: scoreboard" "$DIR/out1.txt" || { echo "FAIL: weave history does not show the impact"; cat "$DIR/out1.txt"; exit 1; }
grep -q "直し方: score_tool が起動していません" "$DIR/out1.txt" || { echo "FAIL: weave history does not show the fix"; cat "$DIR/out1.txt"; exit 1; }
echo "ok: start + missing score_tool → scoreboard stopped + how to fix"

# --- 3: 同じ状態のまま待っても増えない ---
N1=$(wc -l < "$H"); sleep 1.5; N2=$(wc -l < "$H")
[ "$N1" = "$N2" ] || { echo "FAIL: history grew while nothing changed ($N1 → $N2)"; tail -3 "$H"; exit 1; }
echo "ok: no entries while nothing changes"

# --- 2: 何度も暴走 → ブレーカーで止める → 時間が過ぎたら戻る ---
# 同じ中身のメッセージは「毒メッセージ」として 1 回で外されるので、毎回少しずつ変える
for i in $(seq 1 6); do
  "$BIN/weave" topic pub --url "$URL" --token fulltok ext.twitch.chat.message "{\"user\":\"x$i\",\"message\":\"!freeze $i\"}" >/dev/null 2>&1
  sleep 0.2
done
for _ in $(seq 1 50); do grep -q '"node":"loop_node","status":"quarantined"\|"node":"loop_node","from":"[a-z]*","status":"quarantined"' "$H" && break; sleep 0.1; done
grep -q '"node":"loop_node".*"quarantined"' "$H" || { echo "FAIL: the breaker stopping loop_node was not recorded"; grep loop_node "$H" || cat "$DIR/weave.log" | tail -20; exit 1; }
echo "ok: loop_node stopped by the breaker is recorded"
# 止めておく時間 (10 秒) が過ぎた後の最初のメッセージで、1 回だけ試して戻る
sleep 10.5
"$BIN/weave" topic pub --url "$URL" --token fulltok ext.twitch.chat.message '{"user":"y","message":"hello"}' >/dev/null 2>&1
for _ in $(seq 1 50); do grep -q '"kind":"up","node":"loop_node","was":"quarantined"' "$H" && break; sleep 0.1; done
grep -q '"kind":"up","node":"loop_node","was":"quarantined"' "$H" || { echo "FAIL: loop_node coming back from the breaker was not recorded"; grep loop_node "$H"; exit 1; }
"$BIN/weave" history --file "$H" > "$DIR/out2.txt"
# 作り直し (restarting) は稼働状態の要約の間隔より速く終わると記録に残らない (速い CI ではよく起きる)。
# 記録に残ったときだけ、1 行にまとまっているかを確かめる
if grep -q '"kind":"down","node":"loop_node","status":"restarting"' "$H"; then
  grep -q "自動復帰  loop_node  作り直して .* で戻った" "$DIR/out2.txt" || { echo "FAIL: quick automatic restarts are not shown as one line"; cat "$DIR/out2.txt"; exit 1; }
fi
grep -q "復帰      loop_node  1[0-9]\.[0-9] 秒止まっていた (何度も落ちたので止めている)" "$DIR/out2.txt" || { echo "FAIL: weave history does not show how long loop_node was stopped"; cat "$DIR/out2.txt"; exit 1; }
echo "ok: loop_node back, with how long it was down"

# --- 4: --json / --since ---
"$BIN/weave" history --file "$H" --json --last 3 > "$DIR/out3.jsonl"
[ "$(wc -l < "$DIR/out3.jsonl")" = 3 ] || { echo "FAIL: --json --last 3 did not print 3 lines"; cat "$DIR/out3.jsonl"; exit 1; }
python3 -c "import json,sys; [json.loads(l) for l in open(sys.argv[1])]" "$DIR/out3.jsonl" || { echo "FAIL: --json is not JSON lines"; exit 1; }
"$BIN/weave" history --file "$H" --since 1s > "$DIR/out4.txt" || true
sleep 1.2
"$BIN/weave" history --file "$H" --since 1s > "$DIR/out5.txt"
grep -q "この期間の履歴はありません" "$DIR/out5.txt" || { echo "FAIL: --since did not filter old entries"; cat "$DIR/out5.txt"; exit 1; }
echo "ok: --json / --since"

kill -0 $W || { echo "FAIL: WEAVE died"; exit 1; }
echo "PASS"
