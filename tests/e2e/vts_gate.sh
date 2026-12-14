#!/usr/bin/env bash
# E2E: VTube Studio を操作するツールを WEAVE を通して使う (VtsGate, #82)。VTube Studio は tests/e2e/vts_sim.py
#   1. 登録していないプラグイン名・名乗る前の操作は断る (VTube Studio に届かない)
#   2. 学習モード: ホットキー・表情は通って記録される。モデルの切り替えは学習モードでも通さない。
#      顔の動き (InjectParameterData) は毎秒何十回でも止めない
#   3. weave vts lock で使った操作だけを許す宣言にすると、ほかのホットキーは断られ、監査ログに残る
#   4. 影響範囲: VTube Studio (VtsEgress) が実世界のシンクとして稼働状態に出る
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
BIN=$REPO/zig-out/bin
DIR=$(mktemp -d)
S=0; W=0
stopw() { [ "$W" -gt 0 ] && { kill -INT "$W" 2>/dev/null || true; for _ in $(seq 1 30); do kill -0 "$W" 2>/dev/null || break; sleep 0.1; done; kill -9 "$W" 2>/dev/null || true; }; W=0; }
cleanup() { stopw; [ "$S" -gt 0 ] && kill "$S" 2>/dev/null || true; echo "logs: $DIR"; }
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }
RECV="$DIR/vts_received.jsonl"
tool() { python3 "$REPO/tests/e2e/vts_tool.py" 8112 "$1"; }

python3 tests/e2e/vts_sim.py 8111 "$RECV" > "$DIR/sim.log" 2>&1 &
S=$!
mkdir -p "$DIR/work" && cd "$DIR/work"
"$BIN/weave" vts add hype --plugin "Hype Bot" > "$DIR/add.log" 2>&1 || { cat "$DIR/add.log"; fail "weave vts add failed"; }
grep -q '"mode": "learn"' .weave/vts/hype.json || fail "a new tool should start in learn mode"
start_weave() {
  "$BIN/WEAVE" --mock-obs --mock-obs-file "$DIR/obs.jsonl" --no-twitch --vts-port 8111 --vts-gate-port 8112 \
    --dash-port 3111 --node-port 8113 --dashboard-token vt --audit-log "$DIR/audit.log" --state-dir "$DIR/state" >> "$DIR/weave.log" 2>&1 &
  W=$!
  for _ in $(seq 1 60); do grep -q "VtsGate: listening" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
  grep -q "VtsGate: listening" "$DIR/weave.log" || { tail -20 "$DIR/weave.log"; fail "VtsGate did not start"; }
}
start_weave
for _ in $(seq 1 30); do grep -q "listening" "$DIR/sim.log" && break; sleep 0.1; done

# --- 1 ---
out=$(tool '[{"auth":"Evil Bot"}]')
echo "$out" | grep -q "APIError 9100" || fail "an unknown plugin was not refused: $out"
out=$(tool '[{"messageType":"HotkeyTriggerRequest","data":{"hotkeyID":"Wave"}}]')
echo "$out" | grep -q "APIError 9103" || fail "an operation before naming itself was not refused: $out"
[ -s "$RECV" ] && fail "something reached VTube Studio before authentication"
echo "ok 1: unknown plugins and unauthenticated operations never reach VTube Studio"

# --- 2 ---
out=$(tool '[{"auth":"Hype Bot"},
  {"messageType":"HotkeyTriggerRequest","data":{"hotkeyID":"Wave"}},
  {"messageType":"ExpressionActivationRequest","data":{"expressionFile":"smile.exp3.json","active":true}},
  {"messageType":"ModelLoadRequest","data":{"modelID":"other"}},
  {"messageType":"HotkeysInCurrentModelRequest"},
  {"messageType":"InjectParameterDataRequest","data":{"parameterValues":[{"id":"FaceAngleX","value":3}]},"repeat":120}]')
echo "$out" | sed -n 1p | grep -q "AuthenticationResponse True" || fail "authentication through WEAVE failed: $out"
echo "$out" | sed -n 2p | grep -q "HotkeyTriggerResponse" || fail "hotkey did not pass in learn mode: $out"
echo "$out" | sed -n 3p | grep -q "ExpressionActivationResponse" || fail "expression did not pass in learn mode: $out"
echo "$out" | sed -n 4p | grep -q "APIError 9101" || fail "a model switch passed in learn mode: $out"
echo "$out" | sed -n 5p | grep -q "HotkeysInCurrentModelResponse" || fail "a read-only request did not pass: $out"
echo "$out" | sed -n 6p | grep -q "InjectParameterDataResponse - x 120" || fail "face tracking was rate-limited: $out"
grep -q '"ModelLoadRequest"' "$RECV" && fail "the model switch reached VTube Studio"
[ "$(grep -c InjectParameterDataRequest "$RECV")" = 120 ] || fail "not all face tracking reached VTube Studio"
grep -q '"HotkeyTriggerRequest:Wave"' .weave/vts/hype.json || fail "the hotkey was not learned"
echo "ok 2: learn mode passes and records; model switch refused; face tracking never throttled"

# --- 4 (while running) ---
"$BIN/weave" topic echo --url ws://127.0.0.1:3111/ws --token vt > "$DIR/echo.jsonl" 2>/dev/null &
E=$!
sleep 1.2
kill "$E" 2>/dev/null || true
grep -q '"core.health.summary"' "$DIR/echo.jsonl" || fail "no health summary"
grep '"core.health.summary"' "$DIR/echo.jsonl" | tail -1 | grep -q '"name":"VtsEgress"' || fail "VTube Studio is not in the running state"
grep '"core.health.summary"' "$DIR/echo.jsonl" | tail -1 | grep -q '"name":"hype","kind":"wrapped"' || fail "the wrapped VTS tool is not in the running state"
echo "ok 4: VTube Studio (VtsEgress) and the tool are in the running state"

# --- 3 ---
stopw
"$BIN/weave" vts lock hype --yes > "$DIR/lock.log" 2>&1 || { cat "$DIR/lock.log"; fail "weave vts lock failed"; }
grep -q '"mode": "enforce"' .weave/vts/hype.json || fail "lock did not switch to enforce"
start_weave
: > "$RECV"
out=$(tool '[{"auth":"Hype Bot"},
  {"messageType":"HotkeyTriggerRequest","data":{"hotkeyID":"Wave"}},
  {"messageType":"HotkeyTriggerRequest","data":{"hotkeyID":"Dance"}},
  {"messageType":"ExpressionActivationRequest","data":{"expressionFile":"angry.exp3.json","active":true}}]')
echo "$out" | sed -n 2p | grep -q "HotkeyTriggerResponse" || fail "the learned hotkey did not pass after locking: $out"
echo "$out" | sed -n 3p | grep -q "APIError 9101" || fail "an unlearned hotkey passed after locking: $out"
echo "$out" | sed -n 4p | grep -q "APIError 9101" || fail "an unlearned expression passed after locking: $out"
grep -q '"Dance"' "$RECV" && fail "the refused hotkey reached VTube Studio"
grep -q 'core.security.acl_denied' "$DIR/audit.log" && grep -q 'core.vts.request.HotkeyTriggerRequest:Dance' "$DIR/audit.log" || fail "the refusal was not audited"
echo "ok 3: after weave vts lock, only learned operations pass; refusals are audited"
echo "PASS"
