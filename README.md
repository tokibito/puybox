# puybox

Object Pascal([Puy](https://github.com/puy-lang/puy))だけで書いた、Linux 用のコンテナ実行ツール。
Docker なしで、Docker Hub のイメージの取得、`Dockerfile` からのビルド、`compose.yaml` に書いた複数のコンテナの起動を行う。

目的は Puy の実用性の検証。結果は [REPORT.md](REPORT.md) にまとめた。

> **信用できないイメージの隔離には使えない。** ケーパビリティと `/proc` は制限しているが、コンテナの中の root はホストの
> root と同じ利用者で、seccomp もない。使い捨ての仮想マシンの中で、信用できるイメージだけを動かすこと。

## 使い方

```
puybox pull IMAGE
puybox images
puybox run [--network bridge|host|none] [--cap-add NAME] [--cap-drop NAME] IMAGE [COMMAND [ARGUMENT...]]
puybox build [-t NAME] [OPTION...] DIRECTORY   # オプションは build --help
```

`compose.yaml` のあるディレクトリで使うもの:

```
puybox up                   # 起動する。Ctrl+C で全部止まる
puybox up -d                # 起動したら戻る。プロジェクトは裏で動き続ける
puybox ps [--json]          # サービスの状態。ヘルスチェックの結果と再起動の回数も出る。--json はプログラム向け
puybox logs [-f] [--tail N] [SERVICE...]
puybox exec SERVICE COMMAND [ARGUMENT...]
puybox down [--volumes]     # 片付ける。--volumes で名前付きボリュームも消す
```

`demo/compose.yaml` が、nginx と Valkey の 2 つを動かす例。`demo/build` が、ビルドしたイメージを動かす例。

動かすには root と次のものが要る(Ubuntu 24.04 で確認)。

- cgroup v2(memory コントローラーが有効なこと)、overlayfs、nftables
- コマンド `ip`(iproute2)と `nft`(nftables)。`pull` と、`--network host` か `none` の `run` と `build` には要らない

同じホストで Docker が動いていると、そのファイアウォールがコンテナの外向き通信を捨てる(その場合は知らせる)。
`run` と `build` は、`--network host` にすれば通信できる。

イメージとボリュームは `/var/lib/puybox`(`PUYBOX_ROOT` で変更できる)、実行中の状態は `/run/puybox` に置く。
`down --volumes` の後も、取得したイメージは残る。

## compose.yaml

`compose.yaml`、`compose.yml`、`compose.json` の順に探し、最初に見つけたものを使う。YAML では、アンカー、エイリアス、
`<<` によるマージも使える。

対応する項目は `image`、`build`(`context`、`dockerfile`、`target`、`args`、`network`)、`command`、`environment`、
`volumes`(名前付きと、ホストのフォルダかファイル)、`ports`、`depends_on`(`condition` も)、`healthcheck`、`restart`、`mem_limit`、`cap_add`、`cap_drop`、
`security_opt`(`no-new-privileges` だけ)。ほかの項目があると、項目名と行番号を示して止まる。

`volumes` は `元:コンテナの絶対パス[:ro|:rw]` と書く。元が `.`、`/`、`~` で始まれば、ホストのフォルダかファイルになる。

```yaml
volumes:
  - ./src:/app                                # compose.yaml のあるディレクトリから見た場所
  - ./nginx.conf:/etc/nginx/nginx.conf:ro
  - modules:/app/node_modules                 # 名前付き。フォルダの中にも重ねられる
```

- ホストにないものは、フォルダとして作って知らせる。ファイルの名前を間違えたときも、フォルダができる
- 「ホスト」は puybox を動かすコンピューター。仮想マシンの中で動かすなら、その中のフォルダになる
- `~` は `HOME`。`sudo puybox` では、多くの環境で `/root` を指す
- コンテナの利用者がそのまま書き込むので、root で動くコンテナが作ったファイルは root のものになる
- `down --volumes` は、ホストのフォルダを消さない

`ps --json` は、サービスごとに同じ項目を出す。`state` は `waiting`、`running`、`restarting`、`ended`、`not started`、`dead`
(puybox が強制終了された)のどれか。`health` は、ヘルスチェックのあるコンテナが動いている間だけ `starting`、`healthy`、
`unhealthy` のどれかになり、ほかは `null`。`exitCode` は `ended` のときだけ入る。

```json
{ "services": [ { "name": "web", "image": "nginx:alpine", "state": "running", "health": null, "exitCode": null,
                  "restarts": 0, "ports": [ { "address": "0.0.0.0", "hostPort": 8080, "containerPort": 80 } ] } ] }
```

`build` のあるサービスは、`up` のたびにビルドする。変わっていなければキャッシュを使うので、すぐに終わる。

## Dockerfile

- 対応する命令は `FROM`(マルチステージ、`scratch`)、`ARG`、`ENV`、`RUN`、`COPY`(`--from`、`--chown`、`--chmod`)、
  `WORKDIR`、`USER`、`CMD`、`ENTRYPOINT`、`SHELL`、`HEALTHCHECK`、`STOPSIGNAL`。`.dockerignore` も読む
- `EXPOSE`、`LABEL`、`MAINTAINER` は読み飛ばす。`VOLUME` は、効果がないことを表示する
- `ADD`、`ONBUILD`、`RUN --mount`、ヒアドキュメントなどは、行番号を示して止まる
- できたイメージは手元の puybox だけで使える。レイヤーは 1 つのイメージに 100 個まで

## 開発

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.4.0/install.sh | PUY_VERSION=0.4.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build && puy test -j 1
```

テストは実際のイメージを動かし、マウントやリンクの残りを調べる。root で、使い捨ての仮想マシンの中で実行する。
8080 番のポートを使い、前後の状態を比べるので、`-j 1` が要る。状態を調べるのに、findmnt、ip、nft、ps なども使う。

プルリクエストごとに、`.github/workflows/test.yml` がテストを行う。

GitHub でリリースを公開すると、`.github/workflows/release.yml` がテストとビルドを行い、zip(linux-x64、linux-arm64)を
リリースに添付する。リリースの実行ファイルは `--compress` で圧縮してあり、起動のたびに自分をメモリ上(memfd)に展開する。
memfd からの実行を禁止したホスト(`vm.memfd_noexec=2`)では、`puy build` で作った圧縮なしのものを使う。

| 文書 | 内容 |
| --- | --- |
| [REPORT.md](REPORT.md) | 対応範囲、Puy の評価、欲しい API |
| [FRICTION.md](FRICTION.md) | Puy の不具合、不足、書きにくさ(再現コード付き) |
| [DECISIONS.md](DECISIONS.md) | 実装の判断 |
| [LATER.md](LATER.md) | 見送った機能 |
| [PROGRESS.md](PROGRESS.md) | 経過時間 |
