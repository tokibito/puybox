# REPORT

## まとめ

ゴールの `compose.json` は `puybox up` で動き、`puybox down --volumes` で残骸なしに消える。これを 3 回連続で
行い、前後の状態が一致することを、自動テスト(`TheGoalThreeTimes`)で確認した。

Puy は、コンテナの**制御側**(取得、設定の解釈、監視、ログ、TCP の中継、状態の管理)を書くには十分に使えた。
足りないのは OS の機能を直接呼ぶ部分で、コンテナの**起動そのもの**は外部コマンドと sh で書くしかなかった。

- 本体は約 2,600 行。うち外部コマンドを呼ぶ `Host.pas` が約 400 行
- 開始から全テストの成功まで約 30 分

## 対応範囲

| 項目 | 内容 |
| --- | --- |
| `pull` | Docker Hub から匿名で。実行中の CPU 向け(x64、arm64)だけ。digest の検証とキャッシュ |
| 展開 | gzip、zstd、無圧縮のレイヤー。whiteout。rootfs の外に出る名前の検査 |
| `run` | mount / pid / uts / ipc / net の名前空間、pivot_root、Entrypoint、Cmd、Env、User、WorkingDir、終了コード、SIGTERM |
| `up` | image、command、environment、volumes(名前付き)、ports(TCP)、depends_on(順番)、mem_limit |
| `down` | 強制終了された `up` の後片付けも行う。`--volumes` |

対象外と決められていたもの以外で、対応していないものは `LATER.md` にある。

## 確かめ方

QEMU で起動した Ubuntu 24.04(カーネル 6.8、cgroup v2、systemd-resolved)の中で、27 件のテストがすべて成功した。
その後、GitHub Actions のランナーで、強制終了の直後の `down` がまれに失敗する競合が見つかり、直した。今は 28 件。

| 検証項目 | 結果 | テスト |
| --- | --- | --- |
| 8080 番の応答と、web から `cache:6379` への接続 | 成功 | `TheGoalThreeTimes` |
| up → 確認 → `down --volumes` を 3 回、残骸なし | 成功 | `TheGoalThreeTimes` |
| `mem_limit` を超えたプロセスが止まる | 成功(終了コード 137) | `MemoryLimitStopsTheProcess` |
| `up` を SIGKILL した後の `down` | 成功、残骸なし | `DownAfterAKilledUp` |
| 起動に失敗したとき | 残骸なし | `FailedStartLeavesNothing` |
| 展開と削除が rootfs の外に触れない | 成功 | `Layers_test`(9 件) |
| 別ホストへのリダイレクトで Authorization を送らない | 成功 | `PullsVerifiesAndCaches` |

残骸は、mount、ip link、経路、nft、cgroup、ip_forward、`/run/puybox`、`/var/lib/puybox`、プロセスを比べて調べる。
手動では、外向きの通信と名前解決、50 MB の転送、40 並列で 200 件のリクエストを確認した。

確かめていないこと:

- arm64 での動作。コードは対応しているが、動かしていない
- zstd のレイヤー。使っているイメージがなく、テストもない
- KVM や実機での速度。上の VM は命令をソフトウェアで再現するもので、`up` の開始から応答まで約 7 秒かかった

## FRICTION のまとめ(重要度順)

### 外部コマンドなしでは作れなかった

- F-01 名前空間、マウント、pivot_root。起動の途中の処理を Puy で書けない
- F-02 所有者、mode、シンボリックリンク、デバイス
- F-03 tar の読み込み

### 迂回できるが、手間か危険がある

- F-04 任意の pid へのシグナル、プロセスの情報
- F-05 ネットワークの設定
- F-06 標準ライブラリの説明がない
- F-07 存在しないパスの例外の型が、期待と違う
- pit F-03 UTF-8 でないファイル名を扱えない(そのようなイメージは展開を拒む)
- pit F-02 ファイルを排他的に作れない(`up` の二重起動を完全には防げない)

### 書きにくいが、すぐ避けられる

- F-08 `CopyFrom` がシークできないストリームで使えない
- F-09 レコードの結果に `Default` が要る
- F-10 匿名メソッドの型を推論しない

今回、結果が黙って壊れる種類の新しい不具合は見つからなかった。配列の `Delete` / `Insert` は使っていない。

## Puy に欲しい API

効果の大きい順。括弧は、置き換えられる外部コマンド。

1. **子プロセスの起動時の指定**: 新しい名前空間、入る名前空間、cgroup、root、追加のグループを `TCommand` に
   渡せること。理想は、名前空間を作った後に Puy のコードを動かせること(unshare、nsenter、setpriv、sh)
2. **マウント**: `Mount`、`Unmount`(遅延を含む)、`PivotRoot`、マウントの一覧(mount、umount、pivot_root、findmnt)
3. **ファイルの属性**: `CreateSymbolicLink`、`ReadLink`、mode、所有者、`mknod`(ln、chmod、chown、mknod)
4. **リンクをたどらないファイル操作**: あるディレクトリの下に限って開く、消す(`openat2` の
   `RESOLVE_BENEATH` に当たるもの)。今は、検査してから消すまでの間に変えられる余地がある(rm)
5. **tar の読み書き**: `System.Zip` と同じ形のもの(tar)
6. **プロセス**: pid を指定したシグナル、親子、開始時刻(`sh -c kill`、`/proc` の解析)
7. **排他的なファイルの作成とロック**: `O_EXCL`、`flock`
8. **ネットワーク**: インターフェースと経路の一覧。作成と nftables は用途が狭く、外部コマンドのままでもよい
   (ip、nft)
