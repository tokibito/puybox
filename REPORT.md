# REPORT

## まとめ

ゴールの構成(今は `demo/compose.yaml`)は `puybox up` で動き、`puybox down --volumes` で残骸なしに消える。これを 3 回連続で
行い、前後の状態が一致することを、自動テスト(`TheGoalThreeTimes`)で確認した。

最初の版は Puy 0.3.0 で書いた。コンテナの**制御側**(取得、設定の解釈、監視、ログ、TCP の中継、状態の管理)には
十分だったが、**起動そのもの**は外部コマンドと sh で書くしかなかった。
Puy 0.4.0 で足りない機能の多くが加わり、起動もすべて Puy で書けるようになった。

| | 0.3.0 | 0.4.0 |
| --- | --- | --- |
| 必要な外部コマンド | 17 個 | `ip` と `nft`(`up` と `down` だけ。`pull` と `run` は 0 個) |
| 埋め込んだ sh のスクリプト | 4 本 | 0 本 |

本体は約 2,600 行。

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
その後、GitHub Actions のランナーで、強制終了の直後の `down` がまれに失敗する競合が見つかり、直した。
Puy 0.4.0 に移した後も、同じ構成の VM(カーネル 6.8)で 31 件がすべて成功した。
YAML への対応を加えた後は 35 件。

| 検証項目 | 結果 | テスト |
| --- | --- | --- |
| 8080 番の応答と、web から `cache:6379` への接続 | 成功 | `TheGoalThreeTimes` |
| up → 確認 → `down --volumes` を 3 回、残骸なし | 成功 | `TheGoalThreeTimes` |
| `mem_limit` を超えたプロセスが止まる | 成功(終了コード 137) | `MemoryLimitStopsTheProcess` |
| `up` を SIGKILL した後の `down` | 成功、残骸なし | `DownAfterAKilledUp` |
| 起動に失敗したとき | 残骸なし | `FailedStartLeavesNothing` |
| 展開と削除が rootfs の外に触れない | 成功 | `Layers_test`(11 件) |
| 同時に始めた 2 つの `up` の片方だけが動く | 成功 | `OnlyOneUpAtATime` |
| 別ホストへのリダイレクトで Authorization を送らない | 成功 | `PullsVerifiesAndCaches` |

残骸は、mount、ip link、経路、nft、cgroup、ip_forward、`/run/puybox`、`/var/lib/puybox`、プロセスを比べて調べる。
手動では、0.3.0 の版で、外向きの通信と名前解決、50 MB の転送、40 並列で 200 件のリクエストを確認した。
0.4.0 の版では、外向きの通信、使用中のサブネットを避けること、`strace` で見た外部コマンドの呼び出し
(`run` は 0 回、`up` は `ip` と `nft` だけ)、展開したファイルの属性がアーカイブと一致することを確認した。

確かめていないこと:

- arm64 での動作。コードは対応しているが、動かしていない
- zstd のレイヤー。使っているイメージがなく、テストもない
- KVM や実機での速度。上の VM は命令をソフトウェアで再現するもので、`up` の開始から応答まで約 7 秒かかった

## FRICTION のまとめ

番号ごとの結果は `FRICTION.md` の表にある。0.4.0 でも残っているもの:

- F-05 ネットワークの設定を変えられない(`ip` と `nft` が要る)
- F-11 拡張属性がない(イメージの file capability が落ちる)
- F-12 YAML の値の行番号が取れない
- F-06 `Puy.Tar` と `Puy.Containers` は、`puy doc` に出る説明が少ない
- F-09、F-10 書きにくいが、すぐ避けられる

## Puy に欲しい API

前の版で挙げた 8 項目のうち、起動時の指定、マウント、ファイルの属性、リンクをたどらない操作、tar、プロセス、
ロックの 7 つは 0.4.0 に入った。残りは、効果の大きい順に次のとおり。

1. **ネットワーク**: ブリッジと veth の作成、アドレスと経路の設定(`ip`)。これがあれば残りは `nft` だけになる
2. **拡張属性**: 読み書きと、`Puy.Tar` での保持
3. **YAML の位置**: `TYamlValue` の行と桁、書かれたままの文字
4. **nftables**: 用途が狭く、外部コマンドのままでもよい(`nft`)
