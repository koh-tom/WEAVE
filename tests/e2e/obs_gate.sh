#!/usr/bin/env bash
# E2E: 既存ツールを WEAVE の下に置く (ObsGate)。ツールは OBS (ここでは weave-obs-sim) の代わりに WEAVE の 4456 番につなぐだけ
#   1. パスワードが合わないツールはつながれない
#   2. 宣言した対象への操作は OBS に届く。宣言にない対象 (番組名) と操作 (StopStream) は 205 で断られ、OBS に届かない
#   3. 止める強さは 2 段 (#85)。目安を少し超えただけなら止めずに知らせ (weave suggest に「止める / 許す」が出る)、
#      目安の 3 倍を超えて送り続けると、そのツールだけが止まる (207)。core.security.* と core.wrap.status に出る。
#      weave wrap on-excess <name> pause にすると、目安を超えたらすぐ止まる (起動し直さずに効く)
#   4. 宣言ファイルを書き換えると、起動し直さずに効く
set -euo pipefail
cd "$(dirname "$0")/../.."
BIN=./zig-out/bin
DIR=$(mktemp -d)
W=0; S=0
cleanup() {
  for p in $W $S; do [ "$p" -gt 0 ] && { kill -INT "$p" 2>/dev/null || true; }; done
  sleep 0.3
  for p in $W $S; do [ "$p" -gt 0 ] && { kill -9 "$p" 2>/dev/null || true; }; done
  echo "logs: $DIR"
}
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }

"$BIN/weave-obs-sim" --port 4475 --password simpw --inputs OverlayText,番組名 --scenes Overlay --quiet > "$DIR/sim.log" 2>&1 &
S=$!
ROOT=$(pwd)
WRAP="$DIR/proj/.weave/wrap" # weave wrap ... は、作業ディレクトリの .weave/wrap を書き換える
mkdir -p "$WRAP"
cat > "$WRAP/bot.json" <<'J'
{"name":"bot","password":"botpw","mode":"enforce","allow":["SetInputSettings:OverlayText","SetSceneItemEnabled:Overlay#1"],"rate_per_sec":5,"burst":5,"quarantine_secs":3}
J
"$BIN/WEAVE" --real-obs --obs-port 4475 --obs-pass simpw --no-twitch --gate-port 4476 --wrap-dir "$WRAP" \
  --dash-port 3075 --node-port 8075 --dashboard-token gt --audit-log "$DIR/audit.log" --state-dir "$DIR/state" > "$DIR/weave.log" 2>&1 &
W=$!
for _ in $(seq 1 60); do grep -q "ObsGate: listening" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
grep -q "ObsGate: listening" "$DIR/weave.log" || fail "ObsGate did not start"

python3 - <<'PY' || exit 1
import sys
sys.path.insert(0, "demo/stream_sim")
from obsws import OBS

try:
    OBS(port=4476, password="wrong")
    raise SystemExit("FAIL: a tool with a wrong password was accepted")
except SystemExit:
    raise
except Exception:
    print("ok: wrong password rejected")

o = OBS(port=4476, password="botpw")
o.call("SetInputSettings", {"inputName": "OverlayText", "inputSettings": {"text": "hi"}})
print("ok: declared target passes")

def code_of(rt, data):
    try:
        o.call(rt, data)
        return 100
    except RuntimeError as e:
        return int(str(e).split(": ")[1].split(" ")[0])

c = code_of("SetInputSettings", {"inputName": "番組名", "inputSettings": {"text": "pwned"}})
assert c == 205, f"undeclared target should be 205, got {c}"
c = code_of("StopStream", {})
assert c == 205, f"undeclared request should be 205, got {c}"
print("ok: undeclared target / request denied (205)")

# 目安 (1 秒に 5 回・瞬間 5 回) を少しだけ超える: 止めずに通す
codes = [code_of("SetInputSettings", {"inputName": "OverlayText", "inputSettings": {"text": str(i)}}) for i in range(9)]
assert codes == [100] * 9, f"a little over the rate should only warn, got {codes}"
print("ok: a little over the rate → passed (warn only)")
PY
grep -q "ObsGate: bot over its rate (warn only)" "$DIR/weave.log" || fail "no warning for going over the rate"
sleep 0.5
"$BIN/weave" suggest --url ws://127.0.0.1:3075/ws --token gt --history "$DIR/none.jsonl" > "$DIR/suggest.txt" 2>&1 || true
grep -q "bot が OBS を目安より速く操作しています" "$DIR/suggest.txt" || { cat "$DIR/suggest.txt"; fail "weave suggest does not show the warning"; }
grep -q '\$ weave wrap on-excess bot pause' "$DIR/suggest.txt" && grep -q '\$ weave wrap rate bot [0-9]' "$DIR/suggest.txt" || { cat "$DIR/suggest.txt"; fail "no stop / allow choices"; }
echo "ok: weave suggest offers 'stop at the rate' or 'allow that speed'"

python3 - <<'PY' || exit 1
import sys
sys.path.insert(0, "demo/stream_sim")
from obsws import OBS
o = OBS(port=4476, password="botpw")
def code_of(rt, data):
    try:
        o.call(rt, data)
        return 100
    except RuntimeError as e:
        return int(str(e).split(": ")[1].split(" ")[0])
# 暴走: 返事を待たずに 60 件送る。目安の 3 倍 (瞬間 15 件) を超えたところで止まる
for i in range(60):
    o.send({"op": 6, "d": {"requestType": "SetInputSettings", "requestId": f"flood-{i}", "requestData": {"inputName": "OverlayText", "inputSettings": {"text": str(i)}}}})
codes = {}
while len(codes) < 60:
    m = o.recv()
    if m["op"] == 7 and m["d"].get("requestId", "").startswith("flood-"):
        st = m["d"]["requestStatus"]
        codes[int(m["d"]["requestId"][6:])] = 100 if st.get("result") else st.get("code")
codes = [codes[i] for i in range(60)]
assert 207 in codes, f"a runaway flood was never stopped: {codes}"
first = codes.index(207)
assert first > 5, f"it should not stop at the rate itself in warn mode: {codes}"
print(f"ok: runaway flood stopped after {first} request(s) (207)")
PY
grep -q '"core.security.acl_denied"' "$DIR/audit.log" || fail "denial not audited"
grep -q '"core.security.limit_exceeded"' "$DIR/audit.log" || fail "quarantine not audited"
sleep 3.5
grep -q "ObsGate: bot released" "$DIR/weave.log" || fail "bot was not released after quarantine_secs"

# 3c. 目安を超えたらすぐ止める設定にする (パネルの「目安を超えたら止める」と同じ)
(cd "$DIR/proj" && "$ROOT/$BIN/weave" wrap on-excess bot pause) > /dev/null 2>&1 || fail "weave wrap on-excess failed"
grep -q '"on_excess": "pause"' "$WRAP/bot.json" || fail "on_excess was not written"
sleep 1.5
python3 - <<'PY' || exit 1
import sys
sys.path.insert(0, "demo/stream_sim")
from obsws import OBS
o = OBS(port=4476, password="botpw")
def code_of(rt, data):
    try:
        o.call(rt, data)
        return 100
    except RuntimeError as e:
        return int(str(e).split(": ")[1].split(" ")[0])
for i in range(20):
    o.send({"op": 6, "d": {"requestType": "SetInputSettings", "requestId": f"p-{i}", "requestData": {"inputName": "OverlayText", "inputSettings": {"text": str(i)}}}})
got = {}
while len(got) < 20:
    m = o.recv()
    if m["op"] == 7 and m["d"].get("requestId", "").startswith("p-"):
        st = m["d"]["requestStatus"]
        got[int(m["d"]["requestId"][2:])] = 100 if st.get("result") else st.get("code")
codes = [got[i] for i in range(20)]
# 瞬間 5 件 + 処理の間に補充される数件で止まる (warn なら 15 件を超えるまで止まらない)
assert 207 in codes and codes.index(207) <= 10, f"with on_excess=pause it should stop right at the rate: {codes}"
print(f"ok: on_excess=pause → stopped right at the rate (after {codes.index(207)})")
PY
sleep 3.5

# 4. 宣言を書き換えると (weave wrap lock と同じ)、起動し直さずに効く
cat > "$WRAP/bot.json" <<'J'
{"name":"bot","password":"botpw","mode":"enforce","allow":["SetInputSettings:OverlayText","SetInputSettings:番組名"],"rate_per_sec":5,"burst":5,"quarantine_secs":3}
J
sleep 1.5
python3 - <<'PY' || exit 1
import sys
sys.path.insert(0, "demo/stream_sim")
from obsws import OBS
o = OBS(port=4476, password="botpw")
o.call("SetInputSettings", {"inputName": "番組名", "inputSettings": {"text": "ok"}})
print("ok: the rewritten declaration took effect without a restart")
PY
echo "PASS"
