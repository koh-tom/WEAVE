#!/usr/bin/env bash
# E2E: weave gui — コマンドなしで使う WEAVE パネル (ブラウザが叩くのと同じ API を curl で叩く)
#   1. トークンなし・違う Host (DNS rebinding)・違う Origin・フォーム送信の API は断る。ページ自体は返す
#   2. WEAVE が止まっている状態が見え、未承認のプラグインが一覧に出る
#   3. パネルから起動 → 起動忘れ (score_tool) が「止まっている + 承認ボタンにつながる提案」として見える
#   4. 中身を見る → 見た後に差し替えられたもの (digest 違い) は承認しない → 権限を 1 つ外して承認 → 記録に残る
#   5. 起動し直すと score_tool が動き、全体が ok になる。外した権限がパネルにも出る
#   6. パネルから止める。止まったことと理由が見える
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
BIN=$REPO/zig-out/bin
DIR=$(mktemp -d)
PORT=3046
U="http://127.0.0.1:$PORT"
G=0
cleanup() {
  if [ "$G" -gt 0 ]; then
    curl -s -m 8 -H "X-WEAVE-Token: ${TOK:-}" -H "Content-Type: application/json" -d '{}' "$U/api/stop" >/dev/null 2>&1 || true
    kill "$G" 2>/dev/null || true
  fi
  echo "logs: $DIR"
}
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

mkdir -p "$DIR/work"
cd "$DIR/work"
ln -s "$REPO/wasm-apps" wasm-apps
cat > weave.json <<JSON
{"dashboard_port": 3092, "node_ws_port": 8092, "gate_port": 4492, "no_twitch": true, "mock_obs": true,
 "mock_obs_filepath": "obs.jsonl", "expect": ["wasm-apps/score_tool.json"], "plugins": [], "history_path": "history.jsonl"}
JSON
"$BIN/weave" gui --no-open --port $PORT > "$DIR/gui.log" 2>&1 &
G=$!
for _ in $(seq 1 50); do grep -q '#t=' "$DIR/gui.log" 2>/dev/null && break; sleep 0.1; done
TOK=$(grep -o '#t=[0-9a-f]*' "$DIR/gui.log" | cut -c4-)
[ ${#TOK} -ge 32 ] || fail "no URL with a token was printed"
H="X-WEAVE-Token: $TOK"
J="Content-Type: application/json"
code() { curl -s -o /dev/null -w "%{http_code}" "$@"; }
get() { curl -s -H "$H" "$U$1"; }
post() { curl -s -H "$H" -H "$J" -d "$2" "$U$1"; }
py() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }

# --- 1 ---
[ "$(code "$U/api/state")" = 401 ] || fail "the API answered without a token"
[ "$(code -H "$H" -H "Host: evil.example:$PORT" "$U/api/state")" = 403 ] || fail "a foreign Host (DNS rebinding) was not refused"
[ "$(code -H "$H" -H "$J" -H "Origin: https://evil.example" -d '{}' "$U/api/start")" = 403 ] || fail "a foreign Origin was not refused"
[ "$(code -H "$H" -d 'x=1' "$U/api/start")" = 415 ] || fail "a form post (no CORS preflight) was not refused"
[ "$(code "$U/")" = 200 ] || fail "the page itself is not served"
curl -s "$U/" | grep -q "WEAVE パネル" || fail "the page is not the panel"
echo "ok 1: token / Host / Origin / content type are checked"

# --- 2 ---
get /api/state | py "assert d['ok'] and not d['running'] and not d['managed'], d; assert any(c['name']=='score_tool' for c in d['candidates']), d['candidates']" \
  || fail "the stopped state or the unapproved plugins are not shown"
echo "ok 2: stopped state + unapproved plugins"
# 「プラグインを入れる」(#106): 説明 (title) のある同梱プラグインだけが並び、テスト用のものは出ない
get /api/state | py "c={x['name']:x for x in d['catalog']}; assert c['kusa_node']['title'] and c['kusa_node']['needs'] and not c['kusa_node']['installed'], c; assert 'score_tool' not in c and 'malicious_plugin' not in c, list(c); assert not any(x['name']=='kusa_node' for x in d['candidates'])" \
  || fail "the plugin catalog is wrong"
echo "ok 2b: the plugin catalog lists only described plugins"

# --- 3 ---
post /api/start '{}' | py "assert d['ok'], d" || fail "could not start WEAVE from the panel"
for _ in $(seq 1 80); do get /api/state | py "assert d['running']" 2>/dev/null && break; sleep 0.1; done
get /api/state > "$DIR/s3.json"
py "
h=d['health']; assert d['running'] and d['managed'], d
assert any(p['node']=='score_tool' and p['status']=='missing' for p in h['problems']), h['problems']
assert any(s['node']=='score_tool' and 'weave add wasm-apps/score_tool.wasm' in s['commands'] for s in d['suggestions']), d['suggestions']
" < "$DIR/s3.json" || fail "the missing plugin and its fix are not shown"
post /api/start '{}' | py "assert not d['ok'] and 'もう動いています' in d['error'], d" || fail "a second start was not refused"
echo "ok 3: started from the panel; missing score_tool + approve suggestion"

# --- 4 ---
get "/api/plugin?path=wasm-apps%2Fscore_tool.wasm" > "$DIR/p.json"
py "p=d['plugin']; assert p['verdict']=='not_approved' and any(x['topic']=='pii' for x in p['perms']), p" < "$DIR/p.json" || fail "the permissions are not shown"
DIG=$(py "print(d['plugin']['digest'])" < "$DIR/p.json")
post /api/approve '{"path":"wasm-apps/score_tool.wasm","deny":["pii"],"digest":"0000"}' | py "assert not d['ok'] and '変わりました' in d['error'], d" \
  || fail "a plugin changed after it was shown was approved"
post /api/approve '{"path":"wasm-apps/score_tool.wasm","deny":["core.obs.request.StopStream"],"digest":"'"$DIG"'"}' | py "assert not d['ok'], d" \
  || fail "a permission that is not declared was accepted as removed"
post /api/approve '{"path":"wasm-apps/score_tool.wasm","deny":["pii"],"digest":"'"$DIG"'"}' | py "assert d['ok'], d" || fail "could not approve"
py "e=[x for x in d['plugins'] if x['name']=='score_tool'][0]; assert e['denied']['data_access']==['pii'], e" < .weave/approved.json \
  || fail "the removed permission is not in the approval record"
echo "ok 4: shown → a changed file is refused → approved with pii removed"

# --- 5 ---
post /api/stop '{}' | py "assert d['ok'], d" || fail "could not stop for the restart"
post /api/start '{}' | py "assert d['ok'], d" || fail "could not start again"
for _ in $(seq 1 80); do get /api/state | py "assert d['running'] and d['health']['overall']=='ok'" 2>/dev/null && break; sleep 0.1; done
get /api/state > "$DIR/s5.json"
py "
assert d['health']['overall']=='ok', d['health']
assert any(n['name']=='score_tool' and n['status']=='active' for n in d['health']['nodes']), d['health']['nodes']
e=[x for x in d['plugins'] if x['name']=='score_tool'][0]; assert len(e['denied'])==1 and '個人情報' in e['denied'][0] and e['state']=='ok', e
assert '起動していない' in d['history'], d['history']
" < "$DIR/s5.json" || fail "after the restart score_tool is not running, or the panel does not show it"
echo "ok 5: restarted → score_tool runs, all ok, pii shown as removed, history shown"

# --- 6 ---
post /api/stop '{}' | py "assert d['ok'], d" || fail "could not stop WEAVE from the panel"
for _ in $(seq 1 40); do get /api/state | py "assert not d['running'] and not d['managed']" 2>/dev/null && break; sleep 0.1; done
get /api/state | py "assert not d['managed'] and d['last_exit']=='止めました', d" || fail "the stop is not shown"
post /api/stop '{}' | py "assert not d['ok'], d" || fail "stopping twice did not say WEAVE is not running"
echo "ok 6: stopped from the panel"
echo "PASS"
