#!/usr/bin/env bash
# =============================================================================
# 配布物を作る (#87): zig build なしで使える Linux x86_64 版の tar.gz と、SHA256SUMS
#
#   使い方: ./scripts/package.sh <版 (例 v0.3.0)> <出力先> [署名の秘密鍵 (weave-key generate の .key)]
#
#   出力: <出力先>/weave-<版>-x86_64-linux.tar.gz、SHA256SUMS、(鍵を渡せば) SHA256SUMS.sig と release.pem
#   中身: 実行ファイル (最適化したビルド)、配信で使うプラグイン (wasm + manifest)、README、VERIFY.md
#   展開して cd し、./weave gui で使い始められる (実行ファイルは同じ場所にあるものを互いに使う)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
VER=${1:?usage: package.sh <version> <outdir> [signing.key]}
OUT=${2:?usage: package.sh <version> <outdir> [signing.key]}
KEY=${3:-}
case "$VER" in v[0-9]*) ;; *) echo "version must look like v1.2.3" >&2; exit 2 ;; esac
NAME="weave-$VER-x86_64-linux"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

zig build -Doptimize=ReleaseSafe -p "$WORK/build"
STAGE="$WORK/$NAME"
mkdir -p "$STAGE/wasm-apps"
for b in WEAVE weave weave-cell weave-key weave-obs-sim weave-bridge; do cp "$WORK/build/bin/$b" "$STAGE/"; done
# 配信で使うプラグインだけ (テスト用の暴走・悪意のあるプラグインは入れない)
for p in chat_node countdown kusa_node scene_switcher score_tool scoreboard sfx shoutout subgoal; do
  cp "wasm-apps/$p.wasm" "wasm-apps/$p.json" "$STAGE/wasm-apps/"
done
cp README.md "$STAGE/"
cp docs/VERIFY.md "$STAGE/"

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
# 同じ中身なら同じ tar.gz になるように (並び・時刻・所有者を固定する)
tar --sort=name --mtime="@0" --owner=0 --group=0 --numeric-owner -C "$WORK" -czf "$OUT/$NAME.tar.gz" "$NAME"
(cd "$OUT" && sha256sum "$NAME.tar.gz" > SHA256SUMS)
if [ -n "$KEY" ]; then
  "$WORK/build/bin/weave-key" sign-file "$KEY" "$OUT/SHA256SUMS" >/dev/null
  "$WORK/build/bin/weave-key" pem "${KEY%.key}.pub" > "$OUT/release.pem"
fi
ls -l "$OUT"
