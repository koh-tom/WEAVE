#!/usr/bin/env bash
# E2E: プラグインの差し替え (#33 / #34)。--watch-plugins で動かし、ファイルを書き換える
#   1. 新しいコード (同じ権限) に書き換える → 差し替わり、新しいコードの on_init が走る。core.node.reloaded が出る
#      差し替えた後も、チャットの「草」で OBS への要求が出る (購読はそのまま)
#   2. 壊れた .wasm に書き換える → 差し替えない。core.node.reload_failed が出て、前のコードが動き続ける
#   3. 権限を増やした manifest に書き換える → 差し替えない (承認し直しが要るので)
#   4. 静かに止まり、リークが無い
set -euo pipefail
cd "$(dirname "$0")/../.."
BIN=./zig-out/bin
DIR=$(mktemp -d)
P="$DIR/plugins"
mkdir -p "$P"
cp wasm-apps/kusa_node.wasm wasm-apps/kusa_node.json "$P/"
W=""
E=""
cleanup() { [ -n "$E" ] && kill "$E" 2>/dev/null; [ -n "$W" ] && kill "$W" 2>/dev/null; true; }
trap 'cleanup; echo "logs: $DIR"' EXIT
fail() { echo "FAIL: $*"; echo "--- WEAVE"; grep -v "subscribed to topic" "$DIR/weave.log" | tail -30; echo "--- events"; tail -5 "$DIR/events.log"; exit 1; }
wait_for() { # wait_for <file> <pattern> <what>
  for _ in $(seq 1 100); do grep -q -- "$2" "$1" 2>/dev/null && return 0; sleep 0.1; done
  fail "timed out: $3"
}
# 中身を一度に入れ替える (書きかけを読ませない。エディタやビルドと同じ)
put() { cp "$1" "$2.tmp" && mv "$2.tmp" "$2"; }
URL=ws://127.0.0.1:3051/ws
pub() { "$BIN/weave" topic pub --url "$URL" --token rtok "$@" >/dev/null 2>&1; }

"$BIN/WEAVE" --no-twitch --mock-obs --mock-obs-file "$DIR/obs.jsonl" --watch-plugins \
  --dash-port 3051 --node-port 8051 --gate-port 4451 --dashboard-token rtok \
  --audit-log "$DIR/audit.log" --state-dir "$DIR/state" "$P/kusa_node.wasm" > "$DIR/weave.log" 2>&1 &
W=$!
wait_for "$DIR/weave.log" "Running" "WEAVE ready"
grep -q "Reload: 1 個のプラグインを見張ります" "$DIR/weave.log" || fail "the watcher did not start"
"$BIN/weave" topic echo --url "$URL" --token rtok 'core.node.#' > "$DIR/events.log" 2>&1 &
E=$!
sleep 0.5

# --- 1. 新しいコード (起動時の表示だけ変えた版。権限は同じ) ---
python3 - "$P/kusa_node.wasm" "$DIR/kusa_v2.wasm" <<'EOF'
import sys
d = open(sys.argv[1], 'rb').read()
assert d.count(b'Initializing kusa_node') == 1
open(sys.argv[2], 'wb').write(d.replace(b'Initializing kusa_node', b'INITIALIZING kusa_node'))
EOF
put "$DIR/kusa_v2.wasm" "$P/kusa_node.wasm"
wait_for "$DIR/weave.log" "INITIALIZING kusa_node" "the new code's on_init ran"
wait_for "$DIR/weave.log" "新しいコードに差し替えました" "reload logged"
wait_for "$DIR/events.log" "core.node.reloaded" "core.node.reloaded published"
for _ in $(seq 1 12); do pub ext.twitch.chat.message '{"user":"viewer","message":"草"}'; done
wait_for "$DIR/obs.jsonl" '"sceneItemEnabled":true' "kusa still reacts to chat after the reload"
echo "ok 1: swapped in the new code (on_init of the new code ran; subscriptions kept; core.node.reloaded)"

# --- 2. 壊れた .wasm ---
printf 'not a wasm module' > "$DIR/broken.wasm"
put "$DIR/broken.wasm" "$P/kusa_node.wasm"
wait_for "$DIR/events.log" "core.node.reload_failed" "core.node.reload_failed for a broken module"
grep -q "古いコードのまま動かします" "$DIR/weave.log" || fail "the reason was not logged"
n_before=$(grep -c "trigger: visible=true" "$DIR/weave.log" || true)
sleep 7 # kusa は 7 秒に 1 回しか出さない
for _ in $(seq 1 12); do pub ext.twitch.chat.message '{"user":"viewer","message":"草"}'; done
for _ in $(seq 1 50); do [ "$(grep -c 'trigger: visible=true' "$DIR/weave.log")" -gt "$n_before" ] && break; sleep 0.1; done
[ "$(grep -c 'trigger: visible=true' "$DIR/weave.log")" -gt "$n_before" ] || fail "the old code stopped working after a broken file"
echo "ok 2: a broken .wasm is not swapped in; the previous code keeps running"

# --- 3. 権限を増やす ---
put "$DIR/kusa_v2.wasm" "$P/kusa_node.wasm"
for _ in $(seq 1 50); do [ "$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")" -ge 2 ] && break; sleep 0.1; done
[ "$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")" -ge 2 ] || fail "a fixed file was not swapped in"
python3 - "$P/kusa_node.json" "$DIR/kusa_more.json" <<'EOF'
import json, sys
m = json.load(open(sys.argv[1]))
m["permissions"]["publish"].append("ext.kusa.more")
json.dump(m, open(sys.argv[2], "w"))
EOF
put "$DIR/kusa_more.json" "$P/kusa_node.json"
wait_for "$DIR/weave.log" "権限が変わっています" "a permission change is refused"
[ "$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")" -eq 2 ] || fail "swapped in although the permissions changed"
echo "ok 3: a manifest with more permissions is not swapped in (needs approval: restart WEAVE)"

# --- 3b. 続けて何度も差し替える (イベントが流れている最中に。終了時のリーク検査で漏れを見る) ---
cp wasm-apps/kusa_node.json "$DIR/kusa_orig.json"
put "$DIR/kusa_orig.json" "$P/kusa_node.json"
for _ in $(seq 1 50); do [ "$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")" -ge 3 ] && break; sleep 0.1; done
[ "$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")" -ge 3 ] || fail "putting the approved manifest back was not swapped in"
ROUNDS=${ROUNDS:-20}
base=$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")
for i in $(seq 1 "$ROUNDS"); do
  if [ $((i % 2)) = 1 ]; then put wasm-apps/kusa_node.wasm "$P/kusa_node.wasm"; else put "$DIR/kusa_v2.wasm" "$P/kusa_node.wasm"; fi
  for _ in $(seq 1 30); do
    [ "$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")" -ge $((base + i)) ] && break
    pub ext.twitch.chat.message '{"user":"viewer","message":"草"}'
    sleep 0.1
  done
  [ "$(grep -c '新しいコードに差し替えました' "$DIR/weave.log")" -ge $((base + i)) ] || fail "round $i was not swapped in"
done
echo "ok 3b: swapped $ROUNDS times in a row while chat events were flowing"

# --- 4. 静かに止まる ---
kill "$E" 2>/dev/null || true
E=""
kill -INT "$W"
for _ in $(seq 1 40); do kill -0 "$W" 2>/dev/null || break; sleep 0.05; done
kill -0 "$W" 2>/dev/null && fail "WEAVE did not exit"
set +e; wait "$W"; rc=$?; set -e
W=""
[ "$rc" = 0 ] || fail "exit code $rc"
if grep -qE "panic|Segmentation|leaked" "$DIR/weave.log"; then grep -m1 -A20 -E "panic|Segmentation|leaked" "$DIR/weave.log"; fail "panic or leak"; fi
echo "ok 4: clean shutdown, no leaks"
echo "PASS"
