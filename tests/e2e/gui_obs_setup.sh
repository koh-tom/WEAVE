#!/usr/bin/env bash
# E2E: パネルから OBS とつなぐ (#112)。コマンドを打たずに、ボタンで weave setup と同じことをする
#   一時ディレクトリの偽の OBS 設定 (XDG_CONFIG_HOME) と weave-obs-sim だけを使う。本物の OBS の設定には触らない
#   1. weave.json に接続先が無いと、パネルは「つなぎ方がまだ」として OBS とつなぐことを勧める
#   2. OBS が止まっているときに押す → 「起動していません」と出る。weave.json には書く
#   3. パスワードが違う OBS → 「パスワードが合いません」
#   4. 正しい OBS → つながる (シーンの数)。weave.json に接続先が入り、ほかの設定は残る。パスワードは画面に返さない
#   5. パネルから WEAVE を起動すると、その設定で OBS につながる
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
BIN=$REPO/zig-out/bin
DIR=$(mktemp -d)
PORT=3048
OBS_PORT=4498
U="http://127.0.0.1:$PORT"
G=0
SIM=0
unsim() { [ "$SIM" -gt 0 ] || return 0; kill "$SIM" 2>/dev/null || true; wait "$SIM" 2>/dev/null || true; SIM=0; }
cleanup() {
  if [ "$G" -gt 0 ]; then
    curl -s -m 8 -H "X-WEAVE-Token: ${TOK:-}" -H "Content-Type: application/json" -d '{}' "$U/api/stop" >/dev/null 2>&1 || true
    kill "$G" 2>/dev/null || true
  fi
  unsim
  echo "logs: $DIR"
}
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

export XDG_CONFIG_HOME="$DIR/config"
CFG="$XDG_CONFIG_HOME/obs-studio/plugin_config/obs-websocket/config.json"
mkdir -p "$(dirname "$CFG")" "$DIR/work"
cat > "$CFG" <<JSON
{"alerts_enabled": false, "auth_required": true, "first_load": false, "server_enabled": true, "server_password": "streampw", "server_port": $OBS_PORT}
JSON
cd "$DIR/work"
cat > weave.json <<JSON
{"dashboard_port": 3093, "node_ws_port": 8093, "gate_port": 4493, "no_twitch": true, "plugins": [], "history_path": "history.jsonl"}
JSON
sim() { "$BIN/weave-obs-sim" --port $OBS_PORT --password "$1" --scenes Main,Break > "$DIR/sim_$2.log" 2>&1 & SIM=$!; for _ in $(seq 1 50); do (exec 3<>/dev/tcp/127.0.0.1/$OBS_PORT) 2>/dev/null && break; sleep 0.05; done; }

"$BIN/weave" gui --no-open --port $PORT > "$DIR/gui.log" 2>&1 &
G=$!
for _ in $(seq 1 50); do grep -q '#t=' "$DIR/gui.log" 2>/dev/null && break; sleep 0.1; done
TOK=$(grep -o '#t=[0-9a-f]*' "$DIR/gui.log" | cut -c4-)
[ ${#TOK} -ge 32 ] || fail "no URL with a token was printed"
H="X-WEAVE-Token: $TOK"
J="Content-Type: application/json"
get() { curl -s -H "$H" "$U$1"; }
post() { curl -s -m 20 -H "$H" -H "$J" -d "$2" "$U$1"; }
py() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }
field() { python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))" "$1" "$2"; }

# --- 1 ---
get /api/state | py "assert d['obs']['configured'] is False, d['obs']" || fail "the panel thinks OBS is already set up"
curl -s "$U/" | grep -q "OBS とつなぐ" || fail "the page has no button to connect OBS"
echo "ok 1: without OBS settings in weave.json, the panel offers to connect OBS"

# --- 2 ---
post /api/obs/setup '{}' | py "assert d['ok'] and d['found'] and not d['connected'] and '起動していません' in d['problem'], d" \
  || fail "OBS not running was not explained"
[ "$(field weave.json obs_port)" = "$OBS_PORT" ] || fail "weave.json was not written while OBS was not running"
echo "ok 2: OBS not running → explained; the settings are written anyway"

# --- 3 ---
sim wrongpw wrong
post /api/obs/setup '{}' | py "assert d['ok'] and not d['connected'] and 'パスワード' in d['problem'], d" || fail "a wrong password was not explained"
unsim
echo "ok 3: a wrong password is explained"

# --- 4 ---
sim streampw right
R=$(post /api/obs/setup '{}')
echo "$R" | py "assert d['ok'] and d['connected'] and d['scenes'] > 0 and d['auth'] and d['port'] == $OBS_PORT, d" || fail "could not connect to OBS: $R"
echo "$R" | grep -q streampw && fail "the OBS password was sent back to the page"
[ "$(field weave.json obs_password)" = streampw ] || fail "weave.json does not have the OBS password"
[ "$(field weave.json dashboard_port)" = 3093 ] || fail "other settings in weave.json were not kept"
get /api/state | py "assert d['obs']['configured'] is True, d['obs']" || fail "the panel does not show OBS as set up"
echo "ok 4: connected (scenes counted); weave.json has the OBS settings, other settings kept; no password in the response"

# --- 5 ---
post /api/start '{}' | py "assert d['ok'], d" || fail "start was refused"
for _ in $(seq 1 100); do grep -q "client identified" "$DIR/sim_right.log" 2>/dev/null && break; sleep 0.1; done
grep -q "client identified" "$DIR/sim_right.log" || { tail -20 "$DIR/sim_right.log"; tail -30 .weave/gui-weave.log 2>/dev/null; fail "WEAVE did not connect to OBS with the written settings"; }
post /api/stop '{}' | py "assert d['ok'], d" || fail "stop was refused"
echo "ok 5: WEAVE started from the panel connects to OBS with those settings"
echo "PASS"
