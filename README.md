# WEAVE

**W**EAVE **E**vent **A**rchitecture with **V**erifiable **E**xtensions

> 配信・イベントのための、壊れても止まらないセキュアなイベント基盤。
> 「配信のための ROS 2」— Node / Topic / Pub-Sub / QoS を配信の世界へ。

配信の現場では、OBS・チャット Bot・オーバーレイ・自動化ツールが直結で絡み合い、
**プラグイン 1 つの不具合や侵害が全体を巻き込みます**。WEAVE は全てのイベントを 1 本のバスに通し、
拡張 (プラグイン) を WebAssembly のサンドボックスと「セル」に閉じ込めることで、次の 3 つを保証します。

| 保証 | どう実現するか |
|---|---|
| **乗っ取られても、影響はここまで** | manifest (権限宣言) を全入口 (Wasm / リモートノード / Inspector) で強制。影響範囲を起動前に計算 (`weave audit`) |
| **落ちても、配信は止まらない** | プラグインごとのセル (専用スレッド) で障害と遅延を隔離。Core が落ちても Supervisor が即再起動し、状態を復元 |
| **誰が作ったかを検証できる** | Ed25519 署名で wasm と manifest を束縛。strict モードでは未署名・改ざんをロード拒否 |

---

## クイックスタート

必要なもの: **Zig 0.15.2**。Inspector (ブラウザ UI) を使う場合は **bun** (または npm)。

```bash
git clone --recursive <repository-url> WEAVE && cd WEAVE
zig build                                   # Core・CLI・Wasm プラグインを一括ビルド
(cd dashboard && bun install && bun run build)   # Inspector (任意)

./weave doctor                              # 環境の自己診断
./weave obs-sim &                           # OBS が無ければシミュレータで代用 (127.0.0.1:4455)
./weave up --real-obs --no-twitch --introspection contents wasm-apps/kusa_node.wasm
```

起動ログの `[INSPECTOR] http://127.0.0.1:3030/?token=...` を開くと、左に「現実世界 (配信画面)」、
右に「WEAVE 内部 (セル・拒否したもの・障害と復帰)」が表示されます。サイドバーの「草ラッシュ」で
kusa_node が OBS のオーバーレイを表示し、5 秒後に自動で消します。

### Windows で使う

**画像つきの手順: [docs/START.md](docs/START.md)** (ダウンロードから、OBS とつないでプラグインを動かすまで)

Releases の `weave-<版>-x86_64-windows.zip` を展開して、**`weave.exe` をダブルクリック**します。
ブラウザで WEAVE パネルが開き、「プラグインを入れる」から使いたいものを選ぶだけで入れられます。
フォルダの中身 (`weave-core.exe` が本体、`wasm-apps/` がプラグイン) は同じ場所に置いたまま使ってください。
ソースから作るなら `zig build -Dtarget=x86_64-windows` (Linux からでも作れます)。

### 配信者として、いまの環境のまま始める

```bash
./weave setup                           # OBS の WebSocket 設定を読んで、つながるか確かめる (weave.json に書く)
./weave up                              # 起動。OBS に自動でつながり、落ちてもすぐ戻る
./weave wrap add streamerbot            # いま使っている OBS 連携ツールを WEAVE の下に置く (下を参照)
```

**コマンドを打たずに使うなら `./weave gui`。** ブラウザで「WEAVE パネル」が開き、ボタンで次のことができます。

- OBS とつなぐ (`weave setup` と同じ。OBS の WebSocket 設定を読み、つながるか確かめて weave.json に書く。パスワードは画面に出さない)
- 起動・停止・起動し直す (`weave up` と同じ。承認したプラグインを起動し、落ちてもすぐ戻る)
- いまの状態: 全体 (すべて動いている / N 個止まっている) と機能ごとの状態、そのせいで止まっているもの
- 次にやること: `weave suggest` と同じ提案を理由つきで。「中身を見て承認する」「起動し直す」などのボタンになる (**押すのは人。WEAVE が勝手に直すことはしない**)
- プラグインを入れる: 同梱のプラグインが「何をするか」「OBS に何を用意するか」つきで並ぶ。使いたいものにチェックを付けて
  「入れる」を押し、何ができるようになるかを確かめれば入る (WEAVE の実行ファイルの隣の `wasm-apps` も探す)。
  自作のプラグインも、manifest に `title` / `summary` / `needs` を書けばここに並ぶ (説明も署名の対象)
- プラグインの承認: 権限を人の言葉で見て、使わせたくない権限のチェックを外してから承認する。乗っ取られたとき届く出口と署名も出る。取り消しもここで
- 事故の履歴 (`weave history` と同じ)、OBS のロック / 解除、パネルから起動した WEAVE のログ

**チャットを配信画面に出すなら、WEAVE のオーバーレイを使えます。** 起動時に出る `[OVERLAY]` の URL を OBS のブラウザソースに貼ります。
視聴者の名前と本文は文字としてだけ表示し、HTML として解釈しません (`<img onerror=...>` のような文字列も、そのまま文字で出るだけ)。
改行や右から左への上書きなどの制御文字は消し、長すぎる本文は切ります。オーバーレイ用のトークンではチャットしか受け取れず、何も送れません。

**配信中は、OBS の中で状態を見られます。** 起動時に出る `[DOCK]` の URL を、OBS の「ドック → カスタムブラウザドック」に貼ると、
「WEAVE: すべて正常」「WEAVE: 問題 1 件」と、止まっているものの名前が OBS の画面の中に出ます (観測専用のトークンなので、チャットの本文などは届きません)。

パネルは `127.0.0.1` だけで待ち受け、起動ごとのトークン付き URL でしか操作できません (違う Host・Origin からの呼び出しは断る)。

**既存ツールはそのまま使えます。** OBS を操作するツール (Streamer.bot の OBS 連携、Touch Portal、自作スクリプトなど) は、
OBS の接続先を `127.0.0.1:4455` から **WEAVE の `127.0.0.1:4456`** に変え、`weave wrap add` が表示したパスワードを入れるだけで
WEAVE の下に入ります (ツールの中身は変えません)。WEAVE は OBS のふりをして間に入り、要求を 1 つずつ確かめてから本物の OBS に渡します。

- 最初は **学習モード**: 普段どおり使うと、実際に使った操作と対象 (例: 「OverlayText の文字を変える」) を記録する。
  `weave wrap lock <name>` (パネルなら「ロックする…」) で「その操作だけを許す」宣言にする。
  パネルは学習した配信の回数を数え、3 回ほど使ったらロックを勧める。配信・録画の停止、シーンやソースの削除は学習モードでも通さない
- 宣言にない対象・操作 (乗っ取られて番組名を書き換える、配信を止める) は、**すぐ** 断る。OBS には届かない
- 操作の速さは 2 段で見る。誤検知で正しい演出を配信中に止めると、それ自体が配信事故になるため:
  - 目安 (1 秒あたりの回数) を少し超えただけなら、**止めずに知らせる**。パネル (`weave gui`) と `weave suggest` に
    「目安を超えたら止める」「この速さを許す」が出るので、配信者が選ぶ (`weave wrap on-excess <name> pause` / `weave wrap rate <name> <回数>`)
  - 目安の 3 倍を超える、または超えた状態が 10 秒続く (明らかな暴走) と、**そのツールだけ** を一定時間止め、壊された表示を暴走の前に戻す
- ツールは Inspector と /status に「wrapped」として載り、止めた理由もそこに出る

**VTube Studio を操作するツールも同じように置けます。** `weave vts add <名前> --plugin "<プラグイン名>"` で登録し、
ツールの VTube Studio の接続先ポートを 8001 から **WEAVE の 8002** に変えます (プラグイン名は、ツールが VTube Studio の
「プラグインを許可しますか」に出す名前。この許可は今まで通り VTube Studio が出します)。

- 学習モードで使ったホットキー・表情などを記録し、`weave vts lock <名前>` でそれだけを許す。モデルの切り替えは学習モードでも通さない
- 顔や体の動き (InjectParameterData) は毎秒何十回も来るのが普通なので、頻度の上限には数えない
- VTube Studio は影響範囲に「VtsEgress」として出る (どのツールが乗っ取られたら、アバターまで届くか)
- VTube Studio にはパスワードが無いので、OBS のロックのように直結をふさぐことはできない。直結しようとすると、
  VTube Studio が新しいプラグインとして許可を求めるので、そこで断ってください

本物の OBS で前後を比べるデモ: `python3 demo/wrap/run.py` (既存ツール役の `demo/wrap/hype_bot.py` を、直接つないだときと WEAVE 経由のときで動かす)

### プラグインを書く (開発者)

```bash
./weave init my_bot                     # wasm-apps/my_bot.zig と manifest (my_bot.json) ができる
./weave dev my_bot                      # ビルドして起動。保存するたびに作り直し、WEAVE を止めずに差し替える
                                        # (weave setup 済みなら本物の OBS、まだなら OBS なしで送った操作をファイルに記録)
```

Inspector の「テスト用チャット」から試せます。書くのは「何を受け取り、何を出すか」の宣言とロジックだけで、
OBS やチャットの API を個別に調べる必要はありません。

**差し替え (`--watch-plugins`)。** 読み込んだプラグインの `.wasm` / manifest / `.sig` が書き換わると、WEAVE を止めずに
新しいコードに差し替えます (`weave dev` はこれを使います。OBS とのつながりや、プラグインの状態はそのまま)。

- 起動時と同じ検証 (署名・承認) を通ったものだけを入れる。通らなければ前のコードが動き続ける
- **権限 (publish / subscribe / data_access)・名前・セルが変わっていたら差し替えない。** 承認し直しが要るので、WEAVE を起動し直す
- 結果は `core.node.reloaded` / `core.node.reload_failed` で出る (`weave topic echo 'core.node.#'`)
- 開発向けの機能で、既定はオフ。配信中に知らないうちにコードが変わらないように

### プラグインを入れる

```bash
./weave add wasm-apps/subgoal.wasm      # 入れるプラグインを、権限を見て承認 (一度だけ)
./weave add wasm-apps/countdown.wasm
./weave list                            # 承認したプラグインと今の状態 (更新された・権限が増えた・ファイルが無い)
./weave up --real-obs                   # プラグインを指定しなければ、承認したものを全部起動
./weave remove countdown                # もう使わないものは承認を取り消す
```

うまく動かないときは、起動ログの `[STATUS]` の URL (スマホでも可) を開くと、止まっているものと
**どうすればいいか** が出ます。OBS がプラグインの操作を断ったとき (ソース名・シーン名の違いがいちばん多い) は、
どのプラグインの操作かと、OBS にある近い名前 (「もしかして『Score Board』?」) を出します。名前を直して OBS を
起動し直せば、WEAVE が意図した表示を送り直し、表示は消えます。

一番見せたいもの (通しデモ):

```bash
./demo/run_resilience_demo.sh          # 各幕で Enter 待ち (発表用)
./demo/run_resilience_demo.sh --auto   # 自動再生 (録画・ブース用)
```

---

## 何が起きても止まらないことを、実測で

`./demo/run_resilience_demo.sh` と `tests/e2e/*.sh` で再現できる数値 (Ryzen 7 7840U, Linux):

| 状況 | 結果 |
|---|---|
| 起動 (5 プラグイン, 署名・監査込み) | **約 35〜65 ms** で Ready (以前は 565 ms。うち 500 ms は旧依存 zap の固定 sleep だった) |
| Core を `kill -9` | **約 60〜90 ms** で復帰。OBS の表示状態はそのまま、kusa の自動非表示も予定どおり (状態の復元は Supervisor がクラッシュ後に再起動したときだけ。普通に起動したときは古い状態を戻さない) |
| OBS 自体が落ちて戻る | 戻ってから **約 200〜330 ms** で WEAVE が意図した表示を自動で再適用 |
| 暴走 Bot (毎秒 100 件) | manifest の上限 (5 件/秒) でバスの手前でドロップ。他のプラグインは無傷 |
| ハウリング (ツール同士の無限反響) | 因果の深さ 16 でバスが停止し、`loop_detected` を監査ログへ |
| チャット 1 行でプラグインが trap | そのプラグインだけ自動再起動。プロセスも他のセルも無傷 (以前はプロセスごと落ちた: P0-6) |
| 中央バスのコスト | 約 516 ns/msg、約 194 万 msg/s (`zig build bench -Doptimize=ReleaseFast`) |

---

## アーキテクチャ

```
 Twitch ─ TwitchAdapter ─┐                          ┌─ cell "egress" ─ ObsEgress ─── OBS (WebSocket v5)
 StreamElements / Streamlabs (wss) ┤                          │     (意図した状態を保持し、再接続時に再適用)
 Streamer.bot ─ bridge ──┤   ┌───────────────────┐  │
 (remote cell)           ├──▶│  EventBus         │──┤
 Inspector (ブラウザ) ────┘   │  制御プレーン:     │  ├─ cell "plugin.kusa_node"  ─ Wasm (WAMR)
                             │   購読表・権限・    │  ├─ cell "plugin.chat_node"  ─ Wasm
                             │   ルーティング     │  ├─ cell "plugin.spam_node"  ─ Wasm (流量上限)
                             └───────────────────┘  └─ cell "observe" ─ 監査ログ / Inspector / ゲートウェイ
        Supervisor (weave up) ─ Core を監視し、落ちたら即再起動 + スナップショットから復元
```

- **セル = 障害ドメイン = スケジューリング単位**。各セルが専用のキューと実行スレッドを持つので、
  あるセルが遅延・停止・再起動しても他のセルの配送は待たされません。
- **購読時の再配送 (Transient) もキュー経由**。コールバックを同期で呼ばないので、
  再起動中のプラグインに毒メッセージが再配送されてデッドロックする経路がありません。
- **メッセージは参照カウントで共有**。宛先セルの数だけコピーせずに配ります。
- **トピック種別** (`src/core/topics.zig`): event (保持しない) / state (最新値を保持) / control (実世界操作) /
  telemetry / system (Core 専用)。外部入力の既定 QoS は種別で決まります。
- **因果トレース**: プラグインが処理中のイベントに反応して発行したものは parent と深さ (hops) を持ちます。

制御プレーンは中央、データプレーンは差し替え可能 (ADR-006)。全通信が宣言済みの単一バスを通るので、
影響範囲を起動前に計算できます (ADR-008)。

---

## セキュリティ

### 守れること・守れないこと

WEAVE が守るのは、**OBS を操作するツールとプラグインの層** です。PC 全体や OBS そのものは守れません。
実際に起きた攻撃で分けると次のとおりです。

| 攻撃 (実例) | WEAVE で | 理由 |
|---|---|---|
| ラップしたツールやプラグインが乗っ取られ、配信を止める・番組名を書き換える・暴走する | **守れる** | 宣言にない操作は OBS に届かない。頻度の上限を超えたらそのツールだけを止め、壊された表示を戻す。影響範囲が分かる |
| WEAVE に入れるプラグイン (Wasm) に悪いコードが入っている | **守れる** | 承認した権限の外は使えない。命令数とメモリに上限がある。外した権限は使おうとすると拒否して記録する |
| 承認した後でプラグインのファイルが差し替えられる | **守れる** | digest が変われば、権限が増えたものは起動しない。署名で作者を確かめられる |
| ツールが OBS (4455) に直接つなぎ直して、WEAVE を素通りする | **一部守れる** | `weave setup --lock-obs` で OBS のパスワードを WEAVE だけが知る値にする。OBS の設定ファイルを読みにいくツールは防げない (同じユーザーなら読めるため) |
| チャットに攻撃文字列を書き、自作のオーバーレイ (ブラウザソース) で配信 PC 上のコードを実行させる (2026 年 9 月の報告) | **まだ守れない** | チャットはオーバーレイに直接届いている。WEAVE が出す、文字として表示するだけのオーバーレイを作っている (#81) |
| OBS のネイティブプラグイン (DLL など) のマルウェア (2026 年 3 月、OBS フォーラムのプラグインが差し替えられた) | **守れない** | OBS の中で動くので、WEAVE の外 |
| 偽の案件メールなどで PC にマルウェアを入れられ、ブラウザのログイン情報 (Cookie) を盗まれてチャンネルを乗っ取られる | **守れない** | PC 全体の問題。ハードウェアのセキュリティキー、知らない添付ファイルを開かない、などで防ぐ |

### manifest v1

```json
{
  "abi_version": 1,
  "name": "kusa_node",
  "version": "0.1.0",
  "permissions": {
    "publish": ["core.obs.request.SetSceneItemEnabled"],
    "subscribe": ["ext.twitch.chat.message", "core.system.tick", "core.obs.event.SceneItemEnableStateChanged"],
    "data_access": ["pii"]
  },
  "rate_limit_eps": 20
}
```

- **予約名前空間** (`core.node.*` / `core.system.*` / `core.security.*` / `core.cell.*`) はプラグインが宣言できません
  (障害通知や監査イベントの偽造を防ぐ)。
- 個人情報を含みうるトピック (チャット本文など) の購読には `data_access: ["pii"]` の宣言が必要です。
- 強制点は 3 つとも同じ検査を通ります: **Wasm の Host API**、**リモートノード** (`hello` で manifest を名乗る)、
  **Inspector** (固定の権限。OBS 操作や予約名前空間は発行不可)。
- Host API はゲストが渡した (ポインタ, 長さ) が自分の線形メモリに収まっているかを検証します。
- 既定の待ち受けは `127.0.0.1`。外に開くのは `--bind 0.0.0.0` で明示したときだけ。Inspector とリモートノードはトークン必須。
- OBS への要求はトピック末尾 = 要求種別が権限の単位です (生の OBS フレームの素通しはしません)。

### 利用者による承認 (トラストアンカー Stage 0)

```bash
./weave add wasm-apps/subgoal.wasm      # 権限を人の言葉で表示 (「チャットの本文を読む」「配信画面の文字を変える」…) → y で承認
./weave run --approval-mode strict wasm-apps/subgoal.wasm
./weave list / ./weave remove subgoal   # 承認の一覧 (今の状態つき) / 取り消し
```

承認した権限と wasm+manifest のダイジェストを `.weave/approved.json` に記録します。strict では、承認していないプラグインと、
更新で **権限が増えた** プラグインを読み込みません (稼働状態には「承認待ち」と出ます)。もう一度 `weave add` すると、
増えた権限だけに ★ を付けて見せます。権限が増えていないコードの更新はそのまま通します。
`WEAVE_ENV=production` では承認モードの既定も strict です。

### 署名 (トラストアンカー Stage 1)

```bash
./weave key generate .weave/devkey
cp .weave/devkey.pub .weave/trusted_keys
./weave key sign .weave/devkey.key wasm-apps/kusa_node.wasm wasm-apps/kusa_node.json
./weave run --signature-mode strict wasm-apps/kusa_node.wasm
```

署名対象は wasm と manifest の両方です。検証に使ったのと同じバイト列を manifest としてロードします (TOCTOU 対策)。
`WEAVE_ENV=production` では署名モードの既定が strict になります。

### 影響範囲の監査

```bash
./weave audit                      # 全ノード: 実世界シンクに届くか / PII を読めるか / 落ちたら何が止まるか
./weave audit kusa_node            # 乗っ取られたら何ができるか
./weave audit --failure kusa_node  # 落ちたらどこまで止まるか
```

---

## プラグインと既存ツール

| 経路 | 使いどころ | 例 |
|---|---|---|
| **Zig SDK** (`wasm-apps/plugin_sdk.zig`) | 新しく書く | `./weave init my_bot` → `zig build` で自動的にビルド対象になる |
| **C / OBS 互換 shim** (`wasm-apps/obs_compat/obs_shim.h`) | 既存の OBS プラグインの C ソースを載せ替える | `scene_switcher.c` を `zig build` が wasm32 にビルド |
| **ラッパー** (ObsGate, `:4456`) | OBS を直接操作する既存ツールを、そのまま WEAVE の下に置く | 接続先を 4456 に変えるだけ。`weave wrap add` / `lock` で対象つきの宣言 (`SetInputSettings:OverlayText`) |
| **ブリッジ** (`weave-bridge`) | 改変できない常駐ツールを繋ぐ | Streamer.bot のイベントを WEAVE へ、WEAVE から Streamer.bot のアクションを実行 |
| **ネイティブアダプタ** (Core 内) | クラウドサービスの実プロトコル | OBS WebSocket v5、Twitch IRC、StreamElements Astro (`ext.streamelements.activity.<type>`)、Streamlabs Socket API (`ext.streamlabs.event.<type>`) |
| **リモートノード** (WebSocket, `ws://127.0.0.1:8081/`) | 任意の言語のプロセス | `{"type":"hello","manifest":{...}}` で参加 |

Host API v1 (Wasm から呼べる関数): `os_api_publish` / `os_api_subscribe` / `os_api_unsubscribe` / `os_api_log` /
`os_api_message_timestamp` (処理中のイベントの時刻。再生しても同じ) / `os_api_now` (壁時計)。
旧名 `os_api_current_timestamp` は互換のため残しています。

---

## CLI

| コマンド | 内容 |
|---|---|
| `weave run [options] [plugins...]` | Core を起動 |
| `weave up [options] [plugins...]` | Supervisor 付きで起動 (落ちても即再起動・状態復元) |
| `weave audit [node \| --failure node]` | 影響範囲の監査 |
| `weave key generate\|sign\|verify` | プラグイン署名 |
| `weave obs-sim [--port N] [--password P] [--state-file F] [--inputs A,B] [--scenes X,Y]` | OBS WebSocket v5 シミュレータ (`--inputs/--scenes` で無い名前への操作を本物と同じく断る) |
| `weave topic pub <topic> <payload>` / `weave topic echo [pattern]` | イベントの発行・表示 |
| `weave node ls` | ノード一覧 (所属セル・状態) |
| `weave doctor` | 環境の自己診断 |
| `weave add <plugin.wasm> [--yes]` | 権限を確かめて承認 (承認したものはプラグイン指定なしの `weave run` で起動) |
| `weave add <plugin.wasm> --deny <権限>` / `--edit` | 一部の権限だけ外して承認 / 承認済みのものの外す権限を選び直す。外した権限は宣言にあっても使えない (使うと拒否して監査ログへ)。承認し直しても外したまま |
| `weave list` / `weave remove <name>` | 承認したプラグインと今の状態 / 承認の取り消し |
| `weave gui [--port 3040] [--no-open]` | コマンドなしで使う WEAVE パネルをブラウザで開く。起動・停止、状態、次の一手、OBS とつなぐ、承認 (権限を外す)、履歴、OBS のロック |
| `weave suggest [--json]` | いまの状態 (動いていれば) と履歴から、次に打つコマンドを理由つきで提案する。**実行はしない**。`--json` は AI などに渡す用 |
| `weave history [--since 10m] [--last N] [--json]` | 事故の履歴: 止まった・そのせいで止まったもの・直し方・戻った (止まっていた時間)・止めた理由を時系列で。配信の後の振り返り用 |
| `weave setup` | OBS の WebSocket 設定を読み、つながるか確かめて `weave.json` に書く |
| `weave setup --lock-obs` / `--unlock-obs` | OBS の WebSocket パスワードを WEAVE だけが知る値に変え、ラップしたツールが 4455 に直結して WEAVE を素通りするのをふさぐ / 元に戻す (OBS を閉じて実行。OBS の設定ファイルを読みにいく悪意あるツールまでは防げない) |
| `weave wrap add <name> [--allow A,B:target] [--rate N]` | 既存ツールを ObsGate (`:4456`) の下に置く。`--allow` なしなら学習モード |
| `weave wrap list` / `show <name>` / `lock <name>` / `remove <name>` | ラップしたツールの一覧 / 接続先とパスワード / 学習した操作を宣言にする / やめる |
| `weave init <name>` | プラグインのひな形 |
| `weave dev <name>` | ビルドして起動し、保存するたびに作り直す |
| `weave-bridge [--streamerbot ws://...] [--weave ws://...]` | Streamer.bot ブリッジ (`mock-streamerbot` / `mock-astro` / `mock-streamlabs` でモック) |

主な起動オプション: `--mock-obs` / `--real-obs --obs-port --obs-pass` / `--mock-twitch <scenario> [--mock-twitch-once]` /
`--no-twitch` / `--gate-port` / `--wrap-dir` / `--no-gate` / `--bind` / `--dash-port` / `--node-port` / `--introspection off|metadata|contents` /
`--signature-mode off|warn|strict` / `--approval-mode off|warn|strict` / `--audit-log` / `--history` / `--state-dir` / `--no-snapshot` /
`--streamelements-channel <id>` (JWT は環境変数 `STREAMELEMENTS_JWT` のみ) / `--streamlabs` (トークンは環境変数 `STREAMLABS_SOCKET_TOKEN` のみ)。`./zig-out/bin/WEAVE --help` で全て表示。

---

## テスト

```bash
zig build test_all                  # ユニット + EventBus + ストレス (Wasm が 10 万件を処理)
./tests/e2e/kusa_pipeline.sh        # チャット → Wasm → OBS
./tests/e2e/obs_compat_pipeline.sh  # ソースからビルドした OBS 互換 C プラグインをサンドボックスで
./tests/e2e/obs_reconnect.sh        # OBS が落ちて戻っても表示状態を再適用
./tests/e2e/core_restart.sh         # Core を kill -9 しても 1 秒未満で復帰・状態復元
./tests/e2e/streamerbot_bridge.sh   # 既存ツール (Streamer.bot) を remote ノードとして接続
./tests/e2e/howling.sh              # 無限反響を因果の深さで停止
./tests/e2e/streamelements.sh       # StreamElements Astro (モック) のアクティビティ・PING/PONG・不正 JWT
./tests/e2e/streamlabs.sh           # Streamlabs Socket API (モック) のアラート・Engine.IO の ping・不正トークン
```

CI (`.github/workflows/ci.yml`) は上の全てと `weave audit` を実行します。

---

## 既知の制限

- **Windows 版では、プラグインを別プロセスに分けられません** (#108)。別プロセスでの隔離は seccomp を使うので Linux だけです。
  Windows ではプラグインは Wasm サンドボックス (命令数・メモリの上限つき) の中だけで動きます。`weave demo` も Linux だけです。
- **YouTube のチャットには、まだ直接つながりません。** 今は Streamer.bot のブリッジ経由だけです (#80)。
  VTube Studio も WEAVE を通っていません (#82)。WEAVE を通らない操作は、影響範囲の計算と監視の外です。
- **プラグインを別プロセスに分けるのは、指定したものだけです** (`isolate_plugins` / `--isolate-plugin`)。既定では同じプロセスの
  Wasm サンドボックス (命令数・メモリの上限つき) で動きます。
- **プラグインのメモリ上の状態は、プラグインの作り直しで失われます。** 保持されている state 種別のトピック
  (例: `core.obs.event.*`) から状態を取り戻す書き方をすれば、作り直しも Core の再起動もまたげます (kusa_node がその例)。
- **ブレーカーは、止めるか止めないかの 1 段だけです。** 配信中に正しいツールを誤って止めると、それ自体が配信事故になります。
  致命的な操作だけをすぐ止め、ほかは知らせるだけにする 2 段の仕組みを作っています (#85)。
- **配布物はまだ出していません。** 署名付きの配布物を作る仕組み (`v*` のタグで GitHub Releases に置く。確かめ方は [docs/VERIFY.md](docs/VERIFY.md)) はできています。最初の版を出すまでは `zig build` でビルドします。

守れる範囲と守れない範囲は、上の「[守れること・守れないこと](#守れること守れないこと)」を見てください。
実運用に向けた計画: `WEAVE_docs/docs/realworld_plan_2026-12.md`

---

## プロジェクト構造

```text
src/
├── main.zig              Core デーモン (Supervisor: --supervise)
├── cli_main.zig          weave CLI
├── audit_main.zig        weave-audit (影響範囲: 侵害時 / 障害時)
├── keytool_main.zig      weave-key (Ed25519 署名)
├── obs_sim_main.zig      weave-obs-sim (OBS WebSocket v5 シミュレータ)
├── bridge_main.zig       weave-bridge (Streamer.bot ブリッジ + Streamer.bot / Astro / Streamlabs のモック)
├── core/                 EventBus (セル) / pattern / topics / manifest / graph / snapshot / プラグイン管理
├── api/host_api.zig      Wasm から呼ばれる Host API v1
├── builtin/              Twitch / OBS (状態の再適用) / StreamElements / Streamlabs / mock / Dashboard (自前 HTTP + WebSocket)
├── transport/            ws_proto (RFC 6455, wss は std の TLS + システム CA) / node_ws (リモートノード)
├── cli_gui.zig + gui/    weave gui (WEAVE パネル: 埋め込みの 1 枚のページ + 小さな HTTP API)
├── security/signing.zig  署名とトラストストア
└── audit/blast.zig       影響範囲の計算
wasm-apps/                プラグイン (*.zig は自動でビルド) / SDK / OBS 互換 C shim
dashboard/                Inspector (Svelte 5)
demo/                     デモ台本とシナリオ
tests/e2e/                E2E テスト
```
