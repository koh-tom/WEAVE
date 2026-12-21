#!/usr/bin/env bash
# =============================================================================
# 配布物を作る (#87, #108): zig build なしで使える Linux x86_64 版の tar.gz、Windows x86_64 版の zip と、SHA256SUMS
#
#   使い方: ./scripts/package.sh <版 (例 v0.3.0)> <出力先> [署名の秘密鍵 (weave-key generate の .key)]
#
#   出力: <出力先>/weave-<版>-x86_64-linux.tar.gz、weave-<版>-x86_64-windows.zip、SHA256SUMS、(鍵を渡せば) SHA256SUMS.sig と release.pem
#   中身: 実行ファイル (最適化したビルド)、配信で使うプラグイン (wasm + manifest)、README、VERIFY.md
#   展開して cd し、./weave gui で使い始められる (実行ファイルは同じ場所にあるものを互いに使う)
#   Windows 版は展開して weave.exe をダブルクリックすると、パネルがブラウザで開く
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

# --- Windows 版 (Core は weave-core.exe。プラグインの別プロセス隔離 weave-cell は Linux だけ) ---
WNAME="weave-$VER-x86_64-windows"
zig build -Dtarget=x86_64-windows -Doptimize=ReleaseSafe -p "$WORK/wbuild"
WSTAGE="$WORK/$WNAME"
mkdir -p "$WSTAGE/wasm-apps"
for b in weave-core weave weave-key weave-obs-sim weave-bridge; do cp "$WORK/wbuild/bin/$b.exe" "$WSTAGE/"; done
cp "$STAGE"/wasm-apps/* "$WSTAGE/wasm-apps/"
cp README.md docs/VERIFY.md "$WSTAGE/"
printf '%s\r\n' "WEAVE (Windows)" "" "weave.exe をダブルクリックすると、操作パネルがブラウザで開きます。" \
  "プラグインは「プラグインを入れる」から選んで入れられます。" "" \
  "このフォルダのファイルは同じ場所に置いたまま使ってください。" > "$WSTAGE/はじめに.txt"

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
# 同じ中身なら同じ tar.gz になるように (並び・時刻・所有者を固定する)
tar --sort=name --mtime="@0" --owner=0 --group=0 --numeric-owner -C "$WORK" -czf "$OUT/$NAME.tar.gz" "$NAME"
# zip も並びと時刻を固定する
find "$WORK/$WNAME" -exec touch -h -d "@315532800" {} +
(cd "$WORK" && find "$WNAME" | LC_ALL=C sort | zip -q -X -D "$OUT/$WNAME.zip" -@)
(cd "$OUT" && sha256sum "$NAME.tar.gz" "$WNAME.zip" > SHA256SUMS)
if [ -n "$KEY" ]; then
  "$WORK/build/bin/weave-key" sign-file "$KEY" "$OUT/SHA256SUMS" >/dev/null
  "$WORK/build/bin/weave-key" pem "${KEY%.key}.pub" > "$OUT/release.pem"
fi
ls -l "$OUT"
