#!/usr/bin/env bash
# E2E: weave setup --lock-obs / --unlock-obs (ラップしたツールが OBS に直結して WEAVE を素通りするのをふさぐ)
#   一時ディレクトリの偽の OBS 設定 (XDG_CONFIG_HOME) と weave-obs-sim だけを使う。本物の OBS の設定には触らない
#   1. ラップしたツールがあるのにロックしていなければ、weave doctor が知らせる
#   2. OBS が動いている間は変えない (OBS が終了時に設定を上書きするため)
#   3. ロック: OBS のパスワードが新しい値になり (ほかの設定は残る)、weave.json にも入る。元の値は控える
#   4. 再起動した OBS に、前のパスワードで直接つなぐツールは弾かれ、WEAVE (weave.json の値) はつながる
#   5. 二重ロックはしない。アンロックで元のパスワードに戻る
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
BIN=$REPO/zig-out/bin
DIR=$(mktemp -d)
PORT=4475
SIM=0
cleanup() { [ "$SIM" -gt 0 ] && kill "$SIM" 2>/dev/null || true; echo "logs: $DIR"; }
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

export XDG_CONFIG_HOME="$DIR/config"
CFG="$XDG_CONFIG_HOME/obs-studio/plugin_config/obs-websocket/config.json"
mkdir -p "$(dirname "$CFG")" "$DIR/work/.weave/wrap"
cat > "$CFG" <<JSON
{"alerts_enabled": false, "auth_required": true, "first_load": false, "server_enabled": true, "server_password": "oldpw", "server_port": $PORT}
JSON
echo '{"name":"hype_bot","password":"x","mode":"learn","allow":[]}' > "$DIR/work/.weave/wrap/hype_bot.json"
cd "$DIR/work"

sim() { "$BIN/weave-obs-sim" --port $PORT --password "$1" > "$DIR/sim_$2.log" 2>&1 & SIM=$!; for _ in $(seq 1 50); do (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && break; sleep 0.05; done; }
unsim() { [ "$SIM" -gt 0 ] || return 0; kill "$SIM" 2>/dev/null || true; wait "$SIM" 2>/dev/null || true; SIM=0; }
field() { python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))" "$1" "$2"; }

# --- 1 ---
"$BIN/weave" doctor > "$DIR/doctor1.txt" 2>&1 || true
grep -q "weave setup --lock-obs" "$DIR/doctor1.txt" || fail "weave doctor did not warn that wrapped tools can bypass WEAVE"
echo "ok 1: weave doctor warns when wrapped tools could connect to OBS directly"

# --- 2 ---
sim oldpw running
"$BIN/weave" setup --lock-obs --yes > "$DIR/lock_running.txt" 2>&1 && fail "locked while OBS was running"
grep -q "OBS が動いています" "$DIR/lock_running.txt" || fail "no explanation for refusing while OBS runs"
[ "$(field "$CFG" server_password)" = oldpw ] || fail "the OBS config changed while OBS was running"
unsim
echo "ok 2: refuses while OBS is running"

# --- 3 ---
"$BIN/weave" setup --lock-obs --yes > "$DIR/lock.txt"
NEW=$(field "$CFG" server_password)
[ "$NEW" != oldpw ] && [ ${#NEW} -ge 24 ] || fail "the OBS password was not replaced with a new random one ($NEW)"
[ "$(field "$CFG" auth_required)" = True ] || fail "authentication is not required after locking"
[ "$(field "$CFG" alerts_enabled)" = False ] || fail "other OBS settings were not kept"
[ "$(field weave.json obs_password)" = "$NEW" ] || fail "weave.json does not have the new password"
[ "$(field .weave/obs-websocket.before-lock.json server_password)" = oldpw ] || fail "the old password was not kept for unlocking"
"$BIN/weave" doctor > "$DIR/doctor2.txt" 2>&1 || true
grep -q "weave setup --lock-obs" "$DIR/doctor2.txt" && fail "weave doctor still warns after locking"
echo "ok 3: locked (new password in OBS and weave.json, other settings kept, old one kept for unlock)"

# --- 4: OBS を起動し直したつもりで、新しいパスワードの sim を立てる ---
sim "$NEW" locked
timeout 5 python3 "$REPO/demo/wrap/hype_bot.py" --chat "$DIR/none.jsonl" --port $PORT --password oldpw --max-seconds 1 > "$DIR/tool.txt" 2>&1 || true
grep -q "authentication failed" "$DIR/sim_locked.log" || fail "a tool with the old password was not rejected by OBS"
"$BIN/weave" setup > "$DIR/setup.txt" 2>&1 || true
grep -q "OBS につながりました" "$DIR/setup.txt" || fail "WEAVE cannot connect with the new password"
unsim
echo "ok 4: a tool with the old password is rejected; WEAVE connects"

# --- 5 ---
"$BIN/weave" setup --lock-obs --yes > "$DIR/lock2.txt" 2>&1 && fail "locked twice"
grep -q "もうロックしています" "$DIR/lock2.txt" || fail "no explanation for refusing a second lock"
"$BIN/weave" setup --unlock-obs --yes > "$DIR/unlock.txt"
[ "$(field "$CFG" server_password)" = oldpw ] || fail "unlock did not restore the old OBS password"
[ "$(field weave.json obs_password)" = oldpw ] || fail "unlock did not restore weave.json"
[ -e .weave/obs-websocket.before-lock.json ] && fail "the backup was not removed after unlocking"
echo "ok 5: no double lock; unlock restores the old password"
echo "PASS"
