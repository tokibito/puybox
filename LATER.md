# LATER

- 新しい名前付きボリュームへ、イメージ側のディレクトリの内容と所有者を写す(root で始まらないイメージに必要)
- `StopSignal`(nginx は SIGQUIT を指定しているが、今は常に SIGTERM)
- `run` の端末からの標準入力
- capability の制限(Puy 0.4.0 の `TCommand.Capabilities` と `NoNewPrivileges` で書ける)、seccomp、`/proc` の一部を隠すこと
- `/sys` と `/dev/pts`
- 使わなくなったイメージの削除
- `up` がイメージを取得している間の `down`(状態のファイルがまだなく、`up` は止まらない)
- レイヤーの拡張属性(file capability など)。Puy に API がなく、黙って落ちる(FRICTION.md F-11)
- レイヤーの中のデバイスと FIFO。展開せず、名前を表示する
- FORWARD の既定が drop のホスト(Docker と同居する場合など)での、ブリッジからの外向き通信。今は知らせるだけ
- `build` の `ADD`、ヒアドキュメント、`RUN --mount`(キャッシュと秘密の値)、`HEALTHCHECK` などの保存
- ビルドしたイメージの `push` と `save`(DECISIONS.md D-15)
