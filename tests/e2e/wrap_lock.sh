#!/usr/bin/env bash
# E2E: 学習モード → ロックの案内 (#86)
#   1. 学習モードのツールがつながった WEAVE の起動の回数を数える (1 回の起動で 1 回だけ)
#   2. パネル (weave gui) に、記録した操作と回数が出る。3 回つながったら「ロックしてよさそう」(ready)
#   3. 見せた後に記録が増えていたらロックしない。見せたとおりならロックし、宣言どおりに通すようになる
#   4. ロックした後は、記録に無い操作 (番組名の書き換え) を断る
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
BIN=$REPO/zig-out/bin
DIR=$(mktemp -d)
PORT=3049
U="http://127.0.0.1:$PORT"
S=0; W=0; G=0
stopw() { [ "$W" -gt 0 ] && { kill -INT "$W" 2>/dev/null || true; for _ in $(seq 1 30); do kill -0 "$W" 2>/dev/null || break; sleep 0.1; done; kill -9 "$W" 2>/dev/null || true; }; W=0; }
cleanup() { stopw; for p in $S $G; do [ "$p" -gt 0 ] && kill "$p" 2>/dev/null || true; done; echo "logs: $DIR"; }
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

mkdir -p "$DIR/work/.weave/wrap"
cd "$DIR/work"
cat > .weave/wrap/bot.json <<'J'
{"name":"bot","password":"botpw","mode":"learn"}
J
"$BIN/weave-obs-sim" --port 4495 --password simpw --inputs OverlayText,番組名 --quiet > "$DIR/sim.log" 2>&1 &
S=$!

run_once() { # WEAVE を起動して、ツールを $1 回つなぐ
  "$BIN/WEAVE" --real-obs --obs-port 4495 --obs-pass simpw --no-twitch --gate-port 4496 --wrap-dir .weave/wrap \
    --dash-port 3097 --node-port 8097 --dashboard-token wt --audit-log "$DIR/audit.log" --state-dir "$DIR/state" >> "$DIR/weave.log" 2>&1 &
  W=$!
  for _ in $(seq 1 60); do grep -q "ObsGate: listening" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
  for _ in $(seq 1 "$1"); do
    (cd "$REPO" && python3 - <<'PY') || fail "the tool could not use OBS through WEAVE"
import sys
sys.path.insert(0, "demo/stream_sim")
from obsws import OBS
o = OBS(port=4496, password="botpw")
o.call("SetInputSettings", {"inputName": "OverlayText", "inputSettings": {"text": "hi"}})
PY
  done
  sleep 0.3
  stopw
  : > "$DIR/weave.log"
}

# --- 1 ---
run_once 2 # 1 回の起動で 2 回つないでも 1 回
grep -q '"learn_sessions": 1' .weave/wrap/bot.json || { cat .weave/wrap/bot.json; fail "one WEAVE run should count once"; }
run_once 1
run_once 1
grep -q '"learn_sessions": 3' .weave/wrap/bot.json || { cat .weave/wrap/bot.json; fail "three runs were not counted"; }
echo "ok 1: learn sessions counted once per WEAVE run (3)"

# --- 2 ---
"$BIN/weave" gui --no-open --port $PORT --url ws://127.0.0.1:1/ws > "$DIR/gui.log" 2>&1 &
G=$!
for _ in $(seq 1 50); do grep -q '#t=' "$DIR/gui.log" 2>/dev/null && break; sleep 0.1; done
TOK=$(grep -o '#t=[0-9a-f]*' "$DIR/gui.log" | cut -c4-)
H="X-WEAVE-Token: $TOK"
J="Content-Type: application/json"
curl -s -H "$H" "$U/api/state" > "$DIR/state.json"
python3 - "$DIR/state.json" <<'PY' || exit 1
import json, sys
w = [x for x in json.load(open(sys.argv[1]))["wraps"] if x["name"] == "bot"]
assert w, "bot is not listed"
w = w[0]
assert w["learning"] and w["ready"] and w["learn_sessions"] == 3, w
assert w["allow"] == ["SetInputSettings:OverlayText"], w["allow"]
assert "OverlayText" in w["allow_text"][0], w["allow_text"]
print("ok 2: the panel shows what was learned (3 runs) and recommends locking")
PY

# --- 3 ---
r=$(curl -s -H "$H" -H "$J" -d '{"name":"bot","count":5}' "$U/api/wrap/lock")
echo "$r" | grep -q "記録が増えました" || fail "a lock with a different count than shown was not refused: $r"
grep -q '"mode": "learn"' .weave/wrap/bot.json || fail "the refused lock changed the file"
r=$(curl -s -H "$H" -H "$J" -d '{"name":"../bot","count":1}' "$U/api/wrap/lock")
echo "$r" | grep -q '"ok":false' || fail "a path in the name was accepted: $r"
r=$(curl -s -H "$H" -H "$J" -d '{"name":"bot","count":1}' "$U/api/wrap/lock")
echo "$r" | grep -q '"ok":true' || fail "lock failed: $r"
python3 - .weave/wrap/bot.json <<'PY' || exit 1
import json, sys
s = json.load(open(sys.argv[1]))
assert s["mode"] == "enforce" and s["allow"] == ["SetInputSettings:OverlayText"], s
PY
echo "ok 3: lock refused if the list changed after it was shown; locked to what was shown"

# --- 4 ---
"$BIN/WEAVE" --real-obs --obs-port 4495 --obs-pass simpw --no-twitch --gate-port 4496 --wrap-dir .weave/wrap \
  --dash-port 3097 --node-port 8097 --dashboard-token wt --audit-log "$DIR/audit.log" --state-dir "$DIR/state" >> "$DIR/weave.log" 2>&1 &
W=$!
for _ in $(seq 1 60); do grep -q "ObsGate: listening" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
(cd "$REPO" && python3 - <<'PY') || exit 1
import sys
sys.path.insert(0, "demo/stream_sim")
from obsws import OBS
o = OBS(port=4496, password="botpw")
o.call("SetInputSettings", {"inputName": "OverlayText", "inputSettings": {"text": "ok"}})
try:
    o.call("SetInputSettings", {"inputName": "番組名", "inputSettings": {"text": "pwned"}})
    raise SystemExit("FAIL: an operation that was never learned passed after locking")
except RuntimeError as e:
    assert " 205 " in f" {e} ", e
print("ok 4: after locking, the learned operation passes and others are refused")
PY
echo "PASS"
