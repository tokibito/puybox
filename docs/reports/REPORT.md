# REPORT

## まとめ

`Dockerfile` と `compose.yaml` のある小さなアプリを、`puybox up -d` でビルドして裏で動かし、`ps`、`logs`、`exec` で様子を見て、
`down --volumes` で残骸なしに片付けられる。すべて Object Pascal(Puy 0.4.0)で書いた。

Puy の側から見ると、**制御の部分**(設定の解釈、ビルド、監視、再起動、ログ、中継)には足りないものがほとんどない。
**カーネルの機能に触れる部分**には、外部コマンドでも代えられない不足が残っている。seccomp、PTY、拡張属性の 3 つと、
外部コマンドで代えているネットワークの設定である。

| | 最初の版(0.3.0) | 0.4.0 へ移行 | 今 |
| --- | --- | --- | --- |
| 必要な外部コマンド | 17 個 | `ip` と `nft` | `ip` と `nft` |
| 埋め込んだ sh のスクリプト | 4 本 | 0 本 | 0 本 |
| 本体の行数 | | 約 2,800 | 約 6,800 |
| テスト | 27 件 | 35 件 | 67 件 |

## Puy の次の機能の候補

puybox での効果の大きい順。番号は `FRICTION.md` のもの。

| 順 | 機能 | 番号 | 今の迂回と、あればできること |
| --- | --- | --- | --- |
| 1 | `TCommand` で、ケーパビリティの上限だけを決める | F-18 | 今の動作は、Docker と同じつもりで使うと権限を広げる。直すか、説明が要る |
| 2 | 拡張属性の読み書きと、`Puy.Tar` での保持 | F-11 | 迂回なし。レイヤーを tar にして `push` や `save` ができる。file capability も落ちなくなる |
| 3 | seccomp のフィルター(`TCommand` の設定) | F-20 | 迂回なし。「信用できないイメージには使えない」という制限を弱められる |
| 4 | ネットワークの設定(ブリッジ、veth、アドレス、経路) | F-05 | `ip` を呼ぶ。外部コマンドが `nft` だけになる |
| 5 | PTY | F-21 | 迂回なし。`run -it` と `exec -it` |
| 6 | `CreateRole` と `EnterNamespaces` の組み合わせ | F-19 | 約 35 行で迂回。コンテナの中で Puy のコードを動かせる |
| 7 | `TDirectoryScope` に、root とみなしてリンクをたどる動作 | F-14 | 約 45 行で迂回。競合に強い書き方ができる |
| 8 | YAML の値の位置 | F-12 | 約 90 行で迂回 |
| 9 | 名前のパターンの照合(`**` も) | F-15 | 約 150 行で迂回 |
| 10 | `setsid` と、標準エラーの差し替え | F-22 | SIGHUP を無視して迂回 |

言語とコンパイラーでは、**F-13(定数の配列に、型名を付けた列挙値を書けない)が不具合**で、直す範囲も小さそうに見える。
F-16(1 文字の文字列が `Char` になる)と F-17(`while True` の後の E2001)は、書いていて何度も当たった。
F-23(ファイルの操作でもタスクが切り替わる)は、`TFile` の説明に 1 行あるだけで防げる。

よかったもの: `TTask` の `Select` と `Cancel`、`CreateRole`、`TJson.Serialize<T>`、`TCommandLine`。特に、サービスごとのタスクに
「待つ、起動する、調べる、再起動する」をそのまま順に書けたことは、監視のコードを短くした。

## 対応範囲

| 項目 | 内容 |
| --- | --- |
| `pull`、`images` | Docker Hub から匿名で。実行中の CPU 向け(x64、arm64)だけ。digest の検証とキャッシュ。名前、作成日時、大きさの一覧 |
| 展開 | gzip、zstd、無圧縮のレイヤー。whiteout。rootfs の外に出る名前の検査 |
| `run` | 名前空間、pivot_root、Entrypoint、Cmd、Env、User、WorkingDir、終了コード、SIGTERM、ネットワークの 3 つのモード |
| `build` | マルチステージ、`ARG`、`COPY`(`--from`、`--chown`、`--chmod`)、`.dockerignore`、ステップごとのキャッシュ |
| `up`、`up -d` | image、build、command、environment、volumes(名前付きとホストのフォルダ)、ports(TCP)、depends_on(条件も)、healthcheck、restart、mem_limit、cap_add、cap_drop |
| `ps`、`logs`、`exec` | 状態とヘルスチェック(`--json` も)、`-f` と `--tail`、コンテナと同じ利用者と権限でのコマンド |
| 権限 | Docker の既定から `MKNOD` を除いたケーパビリティ。`/proc` の一部を読み取り専用にするか隠す |
| `down` | 強制終了された `up` の後片付けも行う。`--volumes` |

対応していないものは `docs/LATER.md` にある。候補のうち、**seccomp と、`ip` の netlink への置き換えは、Puy に API がなく実装できなかった**。

## 確かめ方

テストは 67 件。GitHub Actions の Ubuntu 24.04(cgroup v2、Docker が同居)で、プルリクエストごとに全件を動かす。
35 件は本物のイメージを使い、多くは mount、リンク、経路、nft、cgroup、`ip_forward`、`/run/puybox`、
`/var/lib/puybox`、プロセスを前後で比べて、残骸がないことを確かめる。

| 検証項目 | 結果 | テスト |
| --- | --- | --- |
| デモの応答、サービス名での接続、3 回の up と down | 成功 | `TheGoalThreeTimes` |
| ビルドしたイメージの起動 | 成功 | `UpBuildsTheDemo` |
| `COPY` の所有者、権限、リンク | Docker 29 と一致 | `CopiesLikeDocker` |
| キャッシュが、変わったステップから後だけをやり直す | 成功 | `BuildsAndUsesTheCache` |
| 強制終了された `up`、`build`、`run` の後片付け | 成功 | `DownAfterAKilledUp`、`StopsAndCleansUp` など |
| 条件付きの `depends_on`、unhealthy での停止、再起動 | 成功 | `WaitsForConditions`、`StopsWhenAConditionFails`、`StartsAgain` |
| `/proc/sys` への書き込み、`mount`、`mknod` ができない | 成功 | `LimitsWhatAContainerMayDo` |
| ホストのフォルダとファイルのマウント。中身を消さず、読み取り専用も効く | 成功 | `MountsFoldersOfTheHost`、`TakesNothingAwayInAFolderOfTheHost` |
| `mem_limit` を超えたプロセスが止まる | 成功(終了コード 137) | `MemoryLimitStopsTheProcess` |
| 展開と削除が rootfs の外に触れない | 成功 | `Layers_test`(11 件) |

手動で確かめたもの:

- `build` の結果を Docker 29(BuildKit)と比べた。同じ Dockerfile からできたファイル 282 項目の種類、所有者、権限、大きさと、
  環境変数が一致した。最初の実装は 2 点(`COPY --from` の所有者、`WORKDIR` の作成)で違っていて、比べて直した
- コンテナから外への HTTP と名前解決(ブリッジと `--network host`)。Docker が同居するホストでは、ブリッジからの外向き通信は
  Docker のファイアウォールに捨てられ、`--network host` なら通る
- `python:3.13-slim` のアプリ。`apt-get`、`venv` と `pip`、マルチステージ、root 以外の利用者、`HEALTHCHECK` を使い、
  直さずに動いた(取得を含めて 17 秒)
- 5 つの `build` と `run` の同時実行、100 個のレイヤーを重ねたイメージ

速さの目安(4 コアの仮想マシン): `run alpine true` は、ブリッジで 0.19 秒、`--network none` で 0.05 秒。
9 ステップのビルドは、最初が 0.4 秒、全部キャッシュにあれば 0.04 秒。

確かめていないこと:

- arm64 での動作。コードは対応しているが、動かしていない
- zstd のレイヤー。使っているイメージがなく、テストもない
- 1 GB を超えるような大きなイメージ、コンパイラを使う重いビルド
- 数日にわたって動かし続けること
