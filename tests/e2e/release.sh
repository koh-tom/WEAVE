#!/usr/bin/env bash
# E2E: 配布物 (#87)。使い捨ての鍵で作り、利用者と同じ手順 (openssl と sha256sum) で確かめる
#   1. 作った配布物は、署名もハッシュも通る (weave-key verify-file でも通る)
#   2. tar.gz を差し替えるとハッシュで、SHA256SUMS を書き換えると署名で、別の鍵の署名は署名で弾かれる
#   3. 展開したものだけで (zig も リポジトリも無しで) WEAVE が起動し、プラグインを読み込める
#   4. 同じ中身からは同じ tar.gz ができる (作り直しても SHA256SUMS が変わらない)
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
DIR=$(mktemp -d)
W=0
cleanup() { [ "$W" -gt 0 ] && { kill -INT "$W" 2>/dev/null || true; sleep 0.3; kill -9 "$W" 2>/dev/null || true; }; echo "logs: $DIR"; }
trap cleanup EXIT INT TERM
fail() { echo "FAIL: $*"; exit 1; }
K=$REPO/zig-out/bin/weave-key

(cd "$DIR" && "$K" generate release >/dev/null 2>&1 && "$K" generate other >/dev/null 2>&1)
"$K" pem "$DIR/release.pub" > "$DIR/trusted.pem" # 利用者がリポジトリから取る公開鍵の代わり
./scripts/package.sh v0.0.0-test "$DIR/dist" "$DIR/release.key" > "$DIR/package.log" 2>&1 || { cat "$DIR/package.log"; fail "packaging failed"; }
cd "$DIR/dist"
T=weave-v0.0.0-test-x86_64-linux.tar.gz

# --- 1 ---
openssl pkeyutl -verify -pubin -inkey "$DIR/trusted.pem" -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig > /dev/null || fail "signature does not verify"
sha256sum -c SHA256SUMS > /dev/null || fail "hash does not match"
"$K" verify-file "$DIR/release.pub" SHA256SUMS > /dev/null 2>&1 || fail "weave-key verify-file failed"
echo "ok 1: signature and hash verify (openssl, sha256sum, weave-key)"

# --- 2 ---
mkdir -p "$DIR/bad" && cp "$T" SHA256SUMS SHA256SUMS.sig "$DIR/bad/" && cd "$DIR/bad"
printf 'x' >> "$T"
sha256sum -c SHA256SUMS > /dev/null 2>&1 && fail "a replaced tar.gz passed the hash check"
cp "$DIR/dist/$T" . && sha256sum "$T" | sed 's/^./0/' > SHA256SUMS
openssl pkeyutl -verify -pubin -inkey "$DIR/trusted.pem" -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig > /dev/null 2>&1 && fail "a rewritten SHA256SUMS passed the signature check"
cp "$DIR/dist/SHA256SUMS" . && "$K" sign-file "$DIR/other.key" SHA256SUMS > /dev/null 2>&1
openssl pkeyutl -verify -pubin -inkey "$DIR/trusted.pem" -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig > /dev/null 2>&1 && fail "a signature by another key passed"
echo "ok 2: replaced archive / rewritten SHA256SUMS / other key are all rejected"

# --- 3 ---
mkdir -p "$DIR/user" && cd "$DIR/user" && tar xzf "$DIR/dist/$T"
cd weave-v0.0.0-test-x86_64-linux
for f in WEAVE weave weave-cell weave-key VERIFY.md README.md wasm-apps/kusa_node.wasm wasm-apps/kusa_node.json; do [ -e "$f" ] || fail "$f is missing from the archive"; done
[ -e wasm-apps/malicious_plugin.wasm ] && fail "a test-only plugin is in the archive"
env -i HOME="$DIR/user" PATH=/usr/bin:/bin ./WEAVE --no-twitch --mock-obs --mock-obs-file obs.jsonl --dash-port 3099 --node-port 8099 \
  --audit-log audit.log --state-dir state wasm-apps/kusa_node.wasm > weave.log 2>&1 &
W=$!
for _ in $(seq 1 100); do grep -q "Ready in" weave.log 2>/dev/null && break; sleep 0.1; done
grep -q "Ready in" weave.log || { tail -20 weave.log; fail "the extracted WEAVE did not start"; }
grep -q "Loaded plugin 'kusa_node'" weave.log || fail "the extracted WEAVE did not load a plugin"
echo "ok 3: the extracted archive runs on its own (no zig, no repository)"

# --- 4 ---
cd "$REPO"
./scripts/package.sh v0.0.0-test "$DIR/dist2" > /dev/null 2>&1
cmp -s "$DIR/dist/SHA256SUMS" "$DIR/dist2/SHA256SUMS" || fail "rebuilding gave a different archive"
echo "ok 4: the same source gives the same archive"
echo "PASS"
