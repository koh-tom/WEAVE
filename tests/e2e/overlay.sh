#!/usr/bin/env bash
# E2E: チャットのオーバーレイ (/overlay) — 視聴者の文字を、文字としてだけ表示する
#   1. ページは CSP (Trusted Types 必須・外部読み込みなし) 付きで返る
#   2. オーバーレイのトークンで繋ぐと、チャットだけが「名前と本文の文字」で届く。攻撃文字列はそのままの文字として届き、
#      制御文字は消える。チャット以外 (稼働状態・ほかのイベント) は届かない
#   3. オーバーレイのトークンでは publish できない (拒否して記録する)
#   4. 間違ったトークンでは繋げない
set -euo pipefail
cd "$(dirname "$0")/../.."
BIN=./zig-out/bin
DIR=$(mktemp -d)
PORT=3093
URL="ws://127.0.0.1:$PORT/ws"
W=0; E=0
cleanup() { [ "$E" -gt 0 ] && kill "$E" 2>/dev/null; [ "$W" -gt 0 ] && { kill -INT "$W" 2>/dev/null || true; sleep 0.3; kill -9 "$W" 2>/dev/null || true; }; echo "logs: $DIR"; }
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

"$BIN/WEAVE" --no-twitch --mock-obs --mock-obs-file "$DIR/obs.jsonl" --dash-port $PORT --node-port 8093 \
  --audit-log "$DIR/audit.log" --history "$DIR/history.jsonl" --state-dir "$DIR/state" \
  --dashboard-token fulltok --observer-token obstok --overlay-token chattok > "$DIR/weave.log" 2>&1 &
W=$!
for _ in $(seq 1 100); do grep -q "Ready in" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
grep -q "/overlay?token=chattok" "$DIR/weave.log" || fail "the overlay URL is not printed"

# --- 1 ---
curl -s -D "$DIR/h.txt" -o "$DIR/page.html" "http://127.0.0.1:$PORT/overlay"
grep -q "200 OK" "$DIR/h.txt" || fail "the overlay page is not served"
grep -qi "require-trusted-types-for 'script'" "$DIR/h.txt" || fail "no Trusted Types in the CSP"
grep -qi "default-src 'none'" "$DIR/h.txt" || fail "the CSP allows loading from elsewhere"
grep -q "textContent" "$DIR/page.html" && ! grep -qE "\.(innerHTML|outerHTML)|insertAdjacentHTML|document\.write" "$DIR/page.html" || fail "the page does not insert text as text only"
echo "ok 1: page with CSP (Trusted Types, nothing loaded from elsewhere)"

# --- 2 ---
"$BIN/weave" topic echo --url "$URL" --token chattok > "$DIR/overlay.jsonl" 2>"$DIR/echo.err" &
E=$!
sleep 0.5
pub() { "$BIN/weave" topic pub --url "$URL" --token "$1" "$2" "$3" >/dev/null 2>&1 || true; }
pub fulltok ext.twitch.chat.message '{"user":"att<b>acker","message":"<img src=x onerror=alert(1)><script>alert(2)</script>"}'
pub fulltok ext.youtube.chat.message '{"user":"yt","message":"line1\nline2 ‮gnp.exe"}'
pub fulltok ext.score.update '{"score":1}'
sleep 1.2
python3 - "$DIR/overlay.jsonl" <<'PY' || fail "the overlay did not get plain-text chat only"
import json, sys
lines = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert lines, "nothing received"
assert all(l.get("kind") == "chat" for l in lines), [l.get("topic") for l in lines]   # 稼働状態などは届かない
assert all(set(l) <= {"topic", "kind", "service", "user", "message"} for l in lines), lines   # 名前と本文だけ
PY
python3 - "$DIR/overlay.jsonl" <<'PY' || fail "the chat text was not passed as plain text"
import json, sys
lines = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
tw = [l for l in lines if l["service"] == "twitch"][0]
assert tw["user"] == "att<b>acker", tw
assert tw["message"] == "<img src=x onerror=alert(1)><script>alert(2)</script>", tw   # 文字のまま (表示側で解釈しない)
yt = [l for l in lines if l["service"] == "youtube"][0]
assert yt["message"] == "line1line2 gnp.exe", yt   # 改行と右から左への上書きは消える
assert not any("score" in json.dumps(l) for l in lines)
PY
echo "ok 2: only chat, as plain text; control characters removed"

# --- 3 ---
pub chattok ext.twitch.chat.message '{"user":"from-overlay","message":"should not be published"}'
sleep 0.8
grep -q "from-overlay" "$DIR/overlay.jsonl" && fail "the overlay token could publish"
grep -q "overlay cannot publish" "$DIR/audit.log" || fail "the refused publish was not recorded"
echo "ok 3: the overlay token cannot publish (recorded)"

# --- 4 ---
code=$(curl -s -o /dev/null -w "%{http_code}" -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" "http://127.0.0.1:$PORT/ws?token=wrong")
[ "$code" = 401 ] || fail "a wrong token was accepted ($code)"
echo "ok 4: wrong token refused"
echo "PASS"
