# LATER

- `volumes` の長い書き方(`type`、`source`、`target`)、名前のないボリューム(`/app/node_modules` だけの行)、`cached` や `z` などのオプション
- 新しい名前付きボリュームへ、イメージ側のディレクトリの内容と所有者を写す(root で始まらないイメージに必要)
- `run` の端末からの標準入力。`run` と `exec` の擬似端末(Puy に API がない。FRICTION.md F-21)
- seccomp(Puy に API がない。FRICTION.md F-20)、ユーザー名前空間(`TCommand.UserMap` で書けそうだが、レイヤーの所有者の変換が要る)
- `/sys` と `/dev/pts`
- 使わなくなったイメージ、レイヤー、キャッシュの削除。`build` を繰り返すと増え続ける
- `up` がイメージを取得している間の `down`(状態のファイルがまだなく、`up` は止まらない)
- レイヤーの拡張属性(file capability など)。Puy に API がなく、黙って落ちる(FRICTION.md F-11)
- レイヤーの中のデバイスと FIFO。展開せず、名前を表示する
- FORWARD の既定が drop のホスト(Docker と同居する場合など)での、ブリッジからの外向き通信。今は知らせるだけ
- `build` の `ADD`、ヒアドキュメント、`RUN --mount`(キャッシュと秘密の値)
- ビルドしたイメージの `push` と `save`(DECISIONS.md D-15)
- `up` の後の `compose.yaml` の変更の反映(今は `down` してから `up` する)、`stop` と `restart` のコマンド
- コンピューターの起動時に `up -d` をやり直すこと。`restart: always` が効くのは、裏の puybox が動いている間だけ
