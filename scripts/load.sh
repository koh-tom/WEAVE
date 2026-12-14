#!/usr/bin/env bash
# =============================================================================
# 負荷 (#89): よくある配信構成に WEAVE を足したときの CPU とメモリを測り、目標と比べる
#
#   使い方: ./scripts/load.sh [各段階の秒数 (既定 20)] [チャットの件数/秒 (既定 30)]
#
#   構成: OBS (mock)、Inspector、チャットを使うプラグイン 6 個 (草・字幕・サブ目標・シャウトアウト・効果音・シーン切替)
#   段階: 1. 待機 (チャットなし)  2. 混んでいる配信 (チャット 30 件/秒。同接数千人の配信のピーク程度)
#   測るもの: CPU (1 コアに対する %、WEAVE の全スレッド)、メモリ (RSS の最大)
#   目標 (超えたら終了コード 1。CI では表を Job Summary に出す):
#     メモリ 100 MiB 以下 / 待機中の CPU 1% 以下 / 混んでいるときの CPU 10% 以下
#   OBS・VTube Studio・ブラウザ・ゲームを同時に動かす配信 PC で、邪魔にならない大きさを目安にしている
#   配る形 (最適化したビルド) で測る: WEAVE_BIN=zig-out-release/bin/WEAVE (zig build -Doptimize=ReleaseSafe -p zig-out-release)。
#   Debug ビルドは数倍重いので、目標とは比べない
#   SOFT_CPU=1: CPU が目標を超えても失敗にしない (CI。共有のマシンでは CPU の値が揺れるので、警告だけ出す)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
SECS=${1:-20}
RATE=${2:-30}
MAX_RSS_MIB=${MAX_RSS_MIB:-100}
MAX_IDLE_CPU=${MAX_IDLE_CPU:-1}
MAX_BUSY_CPU=${MAX_BUSY_CPU:-10}
DIR=$(mktemp -d)
PORT=3061
HZ=$(getconf CLK_TCK)

BIN=${WEAVE_BIN:-./zig-out/bin/WEAVE}
"$BIN" --no-twitch --mock-obs --mock-obs-file "$DIR/obs.jsonl" --dash-port $PORT --node-port 8061 \
  --dashboard-token loadtok --audit-log "$DIR/audit.log" --state-dir "$DIR/state" --history "$DIR/history.jsonl" \
  wasm-apps/kusa_node.wasm wasm-apps/chat_node.wasm wasm-apps/subgoal.wasm wasm-apps/shoutout.wasm \
  wasm-apps/sfx.wasm wasm-apps/scene_switcher.wasm > "$DIR/weave.log" 2>&1 &
W=$!
cleanup() { kill -INT "$W" 2>/dev/null || true; sleep 0.5; kill -9 "$W" 2>/dev/null || true; }
trap cleanup EXIT
for _ in $(seq 1 100); do grep -q "Ready in" "$DIR/weave.log" 2>/dev/null && break; sleep 0.1; done
grep -q "Ready in" "$DIR/weave.log" || { echo "FAIL: WEAVE did not start"; tail -20 "$DIR/weave.log"; exit 1; }
sleep 2 # 起動直後の読み込みを測らない

ticks() { awk '{print $14 + $15}' "/proc/$W/stat"; } # utime + stime (全スレッド)
rss_kb() { awk '/VmRSS/{print $2}' "/proc/$W/status"; }

# 1 段階を測る: CPU % と RSS の最大 (KiB) を出す。測っている間、$2 (あれば) を動かす
measure() {
  local secs=$1 load_pid=0 peak=0 t0 t1 s0 s1
  [ -n "${2:-}" ] && { $2 & load_pid=$!; }
  t0=$(ticks); s0=$(date +%s%N)
  for _ in $(seq 1 $((secs * 2))); do
    kill -0 "$W" 2>/dev/null || { echo "FAIL: WEAVE died"; tail -20 "$DIR/weave.log"; exit 1; }
    r=$(rss_kb); [ "$r" -gt "$peak" ] && peak=$r
    sleep 0.5
  done
  t1=$(ticks); s1=$(date +%s%N)
  [ "$load_pid" -gt 0 ] && { kill "$load_pid" 2>/dev/null || true; wait "$load_pid" 2>/dev/null || true; }
  awk -v dt=$((t1 - t0)) -v ns=$((s1 - s0)) -v hz="$HZ" -v peak="$peak" 'BEGIN { printf "%.2f %d\n", dt / hz / (ns / 1e9) * 100, peak }'
}

# チャットを RATE 件/秒で流し続ける (Inspector の WebSocket から ext.twitch.chat.message を出す)
chat() {
  exec python3 - "$PORT" "$RATE" <<'PY'
import base64, json, os, random, socket, struct, sys, time
port, rate = int(sys.argv[1]), int(sys.argv[2])
s = socket.create_connection(("127.0.0.1", port))
key = base64.b64encode(os.urandom(16)).decode()
s.sendall((f"GET /ws?token=loadtok HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
buf = b""
while b"\r\n\r\n" not in buf:
    buf += s.recv(4096)
assert b" 101 " in buf.split(b"\r\n")[0], buf[:80]
s.setblocking(False)
def send(obj):
    p = json.dumps(obj, ensure_ascii=False).encode()
    m = os.urandom(4)
    n = len(p)
    h = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n))
    s.setblocking(True)
    s.sendall(h + m + bytes(b ^ m[i % 4] for i, b in enumerate(p)))
    s.setblocking(False)
    try:
        while s.recv(65536):
            pass
    except BlockingIOError:
        pass
words = ["こんにちは", "www", "草", "!so streamer_b", "88888", "かわいい", "!sfx clap", "初見です", "ナイス!", "おつかれさま"]
i = 0
t = time.monotonic()
while True:
    i += 1
    send({"topic": "ext.twitch.chat.message", "payload": {"user": f"viewer{i % 500}", "message": random.choice(words), "id": str(i)}})
    t += 1.0 / rate
    d = t - time.monotonic()
    if d > 0:
        time.sleep(d)
PY
}

read -r idle_cpu idle_rss < <(measure "$SECS")
read -r busy_cpu busy_rss < <(measure "$SECS" chat)
peak_rss=$(( idle_rss > busy_rss ? idle_rss : busy_rss ))
peak_mib=$(awk -v k="$peak_rss" 'BEGIN { printf "%.1f", k / 1024 }')
delivered=$(grep -c . "$DIR/obs.jsonl" 2>/dev/null || echo 0)

within() { awk -v v="$1" -v max="$2" 'BEGIN { exit !(v <= max) }'; }
ok=1
v_rss=ok; within "$peak_mib" "$MAX_RSS_MIB" || { ok=0; v_rss="**超えた**"; }
cpu_over() { # $1 = 何の CPU か
  if [ -n "${SOFT_CPU:-}" ]; then echo "::warning title=WEAVE の負荷::$1 の CPU が目標を超えました (共有のマシンの値なので、手元でも測ってください)" >&2; else ok=0; fi
}
v_idle=ok; within "$idle_cpu" "$MAX_IDLE_CPU" || { v_idle="**超えた**"; cpu_over 待機; }
v_busy=ok; within "$busy_cpu" "$MAX_BUSY_CPU" || { v_busy="**超えた**"; cpu_over "チャット ${RATE} 件/秒"; }

report=$(cat <<MD
### WEAVE の負荷 (プラグイン 6 個 + Inspector + OBS mock、各 ${SECS} 秒)

| 測るもの | 値 | 目標 | |
|---|---|---|---|
| メモリ (RSS の最大) | ${peak_mib} MiB | ${MAX_RSS_MIB} MiB 以下 | ${v_rss} |
| CPU (待機) | ${idle_cpu} % | ${MAX_IDLE_CPU} % 以下 | ${v_idle} |
| CPU (チャット ${RATE} 件/秒) | ${busy_cpu} % | ${MAX_BUSY_CPU} % 以下 | ${v_busy} |

CPU は 1 コアに対する割合 (WEAVE の全スレッド)。チャットを流している間に OBS (mock) へ送った操作: ${delivered} 件
MD
)
echo "$report"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$report" >> "$GITHUB_STEP_SUMMARY"
echo "logs: $DIR"
[ "$ok" -eq 1 ] || { echo "FAIL: 目標を超えました"; exit 1; }
echo "PASS"
