# 配布物を確かめる

WEAVE の配布物 (GitHub Releases の `weave-<版>-x86_64-linux.tar.gz`) は、開発者の鍵で署名してあります。
入れる前に、次の 2 つを確かめてください。

1. **署名**: `SHA256SUMS` (配布物のハッシュの一覧) を、開発者の鍵で署名したものか
2. **ハッシュ**: 落としてきた tar.gz が、`SHA256SUMS` に書いてあるものと同じか

どちらかが合わなければ、途中で差し替えられています。**展開せずに消してください。**

## 用意するもの

Releases から、同じ版の次の 3 つを同じフォルダに落とします。

- `weave-<版>-x86_64-linux.tar.gz`
- `SHA256SUMS`
- `SHA256SUMS.sig`

公開鍵 `release.pem` は **リポジトリから** 取ります (Releases に置いてあるものは使いません。
Releases を差し替えられる人は、そこに置いた鍵も差し替えられるため)。

```bash
curl -fsSLO https://raw.githubusercontent.com/koh-tom/WEAVE/main/keys/release.pem
```

## 確かめる

```bash
# 1. 署名 (Signature Verified Successfully と出れば正しい)
openssl pkeyutl -verify -pubin -inkey release.pem -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig

# 2. ハッシュ (OK と出れば正しい)
sha256sum -c SHA256SUMS
```

両方が通ったら、展開して使い始めます。

```bash
tar xzf weave-<版>-x86_64-linux.tar.gz
cd weave-<版>-x86_64-linux
./weave gui
```

`openssl` は 3.0 以降が必要です (Ed25519 の検証のため)。Ubuntu 22.04 以降、WSL の Ubuntu なら入っています。

## すでに WEAVE を使っている場合

前に確かめて入れた `weave-key` でも検証できます (公開鍵は hex の `keys/release.pub`)。

```bash
weave-key verify-file release.pub SHA256SUMS
```

## 開発者向け: 署名の鍵

- 秘密鍵は GitHub の Secret `WEAVE_RELEASE_KEY` (`weave-key generate` の `.key` の中身) にだけ置きます。リポジトリには入れません
- 公開鍵は `keys/release.pub` (hex) と `keys/release.pem` (`weave-key pem keys/release.pub`) をリポジトリに入れます
- `v*` のタグを付けると、`.github/workflows/release.yml` がビルド・署名し、署名がリポジトリの公開鍵で検証できることを確かめてから Releases に置きます
