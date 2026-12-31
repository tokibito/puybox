# FRICTION

Puy 0.3.0 で `puybox` を書いていて見つけた不具合、不足している API、書きにくい点と、0.4.0 での結果。
重要度順のまとめと、欲しい API の一覧は `REPORT.md` にある。

- 種類: **不足** / **不具合** / **書きにくさ**
- 影響: 高(外部コマンドや大きな迂回が必要) / 中(迂回できるが手間か損失がある) / 低
- 再現コードは 0.3.0 のもの。`puy +0.3.0 run ファイル` でそのまま試せる。コンパイルエラーになるものは、その番号を書いた
- 外部コマンドの呼び出しは、すべて `src/Puybox/Host.pas` にある

| 番号 | 0.4.0 での結果 |
| --- | --- |
| F-01 名前空間、マウント、root の切り替え | 解決。`Puy.Containers`、`TCommand.NewNamespaces`、`CreateRole`、`Exec` |
| F-02 所有者、mode、リンク、デバイス | 解決。`TFile`、`TDirectoryScope`、`MakeCharDevice` |
| F-03 tar | 解決。`Puy.Tar`。ただし拡張属性は F-11 |
| F-04 自分の子でないプロセス | 解決。`TProcesses.TryOpen`、`TProcess` |
| F-05 ネットワークの設定 | 一部。`TNetworkInterface.All` で一覧は取れる。作成と変更、経路、nftables はまだない |
| F-06 標準ライブラリの説明 | 一部。`Puy.Process` などには付いた。`Puy.Tar` と `Puy.Containers` は、多くが宣言だけ |
| F-07 存在しないパスの例外 | 解決。`TFile.GetInfo` は `EFileNotFoundException`(`TFileSystem.Host.GetInfo` は同じまま) |
| F-08 `CopyFrom` | 解決 |
| F-09 レコードの結果の `Default` | 変わらない |
| F-10 匿名メソッドの型の推論 | 変わらない |
| F-11 拡張属性 | 0.4.0 で見つけた |
| F-12 YAML の値の行番号 | 0.4.0 で見つけた |
| F-13 から F-17 | 0.4.0 で `build` を書いて見つけた |
| F-18 から F-23 | 0.4.0 で `up -d`、`exec`、権限の制限を書いて見つけた |

`pit` の FRICTION.md に書かれているものは、番号だけを引く(「pit F-03」など)。

## F-01 不足・高: 名前空間、マウント、root の切り替えを扱う API がない

`unshare`、`setns`、`mount`、`umount2`、`pivot_root`、`chroot`、`sethostname`、`mknod` に当たるものがなく、
`fork` と `exec` の間に処理を挟む口もない。コンテナの起動は、全部を外部コマンドと短い sh で行うことになる。

```pascal
program F01;
uses Puy.Process;
begin
  // E0700。TCommand で変えられるのは環境変数、ディレクトリ、標準入出力、uid と gid だけ
  TCommand.Create('id').Unshare([]).Status;
end.
```

迂回: `Host.pas` の `Stage0` から `Stage2`。`pivot_root` の後はホストのコマンドを実行できなくなるので、
ホスト側の root を指すファイル記述子を残しておく工夫が要った(DECISIONS.md D-06)。
子プロセスの中で動く処理を Puy で書けないことが、一番大きな制約だった。

## F-02 不足・高: ファイルの所有者、mode、シンボリックリンク、デバイスを扱う API がない

pit F-01 と同じ。`ln`、`chown --reference`、`chmod --reference`、`mknod` を使う。

```pascal
program F02;
uses System.IOUtils;
begin
  TFile.CreateSymbolicLink('l', 'target'); // E0700: `TFile` has no member `CreateSymbolicLink`
end.
```

## F-03 不足・高: tar を読む API がない

`System.Zip` はあるが tar はない。イメージのレイヤーは tar なので、一覧も展開も `tar` に頼る。
一覧は `--quoting-style=c` の出力を解析している。

```pascal
program F03;
uses Puy.Tar; // そのようなユニットはない
begin
end.
```

## F-04 不足・中: 自分の子でないプロセスにシグナルを送れない

`TChildProcess.SendSignal` は `Spawn` したものにだけ使える。pid からは作れない。コンテナの 1 番の
プロセス(子の子)と、別の端末で動いている `puybox up` に SIGTERM を送るのに、`sh -c 'kill -TERM PID'` を使う。

```pascal
program F04;
uses Puy.Process, Puy.Signals;
begin
  TProcesses.Signal(1, TSignal.sigTerm); // E0700: `TProcesses` has no member `Signal`
end.
```

プロセスの開始時刻や生存を調べる API もなく、`/proc/PID/stat` を自分で読む。

## F-05 不足・中: ネットワークの設定(netlink)を扱う API がない

ブリッジ、veth、アドレス、経路、nftables を扱うには `ip` と `nft` が要る。経路の一覧も取れないので、
空いているサブネットは `ip route` の文字列から探す。コンテナ以外では使わないので、影響は中とした。

```pascal
program F05;
uses Puy.Net.Sockets;
begin
  WriteLn(Length(TNetworkInterface.All)); // E0700: undeclared identifier
end.
```

0.4.0 でも、`AF_NETLINK` のソケットを開けない(`Puy.Net.Sockets` は TCP、UDP、UNIX だけ)ので、netlink を自分で書いて `ip` を
置き換えることもできない。Rust の拡張を使えば書けるはずだが、Object Pascal だけで書くという目的から外れるので見送った。

## F-06 書きにくさ・中: 標準ライブラリに説明がない

`puy doc` は宣言だけを表示し、説明が付かない。`KillOnParentExit` が `SIGKILL` に対しても働くか、
`THTTPClient` が別ホストへのリダイレクトで `Authorization` を外すか、`TZDecompressionStream` が
連結された gzip を最後まで読むかは、動かして確かめるしかなかった(結果はどれも「はい」だった)。

```
$ puy doc TCommand.KillOnParentExit
function KillOnParentExit(Value: Boolean = True): TCommand;
```

`puy help diff`(Delphi との違い)も「この版にはまだない」と出る。

## F-07 不具合・中: 存在しないパスの例外が `EFileNotFoundException` でない

`GetInfo` は `EInOutError` をそのまま出す。`EFileNotFoundException` という型があるので、それを捕まえる
コードを書いたが、すり抜けた。

```pascal
program F07;
uses System.SysUtils;
begin
  try
    TFileSystem.Host.GetInfo('/nope', False);
  except
    on E: EFileNotFoundException do WriteLn('not found');  // 期待
    on E: EInOutError do WriteLn(E.ClassName, ' ', E.ErrorCode); // 実際: EInOutError 2
  end;
end.
```

迂回: `ErrorCode` が 2(ENOENT)か 20(ENOTDIR)かを見る(`Base.pas` の `PathKind`)。

## F-08 書きにくさ・低: `CopyFrom(Source, 0)` が、シークできないストリームで例外になる

0 は「最後まで」の意味だが、先に `Size` を調べるため、展開のストリームには使えない。
毎回、`Read` のループを書くことになる(`Registry.pas`、`Layers.pas`、`Proxy.pas` の 3 か所)。

```pascal
program F08;
uses System.Classes, System.ZLib;
begin
  var Compressed := TMemoryStream.Create;
  ZCompressStream(TStringStream.Create('hello'), Compressed);
  Compressed.Seek(0, TSeekOrigin.soBeginning);
  // EStreamError: the decompression stream can only seek forward
  TMemoryStream.Create.CopyFrom(TZDecompressionStream.Create(Compressed), 0);
end.
```

## F-09 書きにくさ・低: レコードを返す関数で、最初に `Default` を代入しなければならない

すべてのフィールドに代入しても `E2001` と `E2000` になる。直し方はメッセージに出る。

```pascal
program F09;
type
  TPoint = record X, Y: Integer; end;
function Make: TPoint;
begin // E2001。先頭に Result := Default(TPoint); が要る
  Result.X := 1;
  Result.Y := 2;
end;
begin
  WriteLn(Make.X);
end.
```

## F-10 書きにくさ・低: 匿名メソッドを型なしの `var` に代入できない

```pascal
program F10;
begin
  var Show := procedure(Text: string) begin WriteLn(Text); end; // E0729
  Show('a'); // 型を付けて var Show: TProc<string> := ... なら動く
end.
```

## F-11 不足・中: 拡張属性を扱う API がない

ファイルの拡張属性を読み書きする API がない。`TTarReader` は、pax ヘッダーの `SCHILY.xattr.*` をエラーにも
警告にもせずに読み飛ばし、`TTarEntry` にも入れない。移行の前は `tar --xattrs` で復元していたので、
file capability(`security.capability`)を持つプログラムを root 以外で動かすイメージでは、動作が変わる。
デモの 3 つのイメージには、拡張属性を持つファイルはない。

迂回: なし。せめて `TTarEntry` に入っていれば、落ちたことを利用者に伝えられる。

## F-12 不足・中: YAML の値の行番号と、書かれたままの文字が取れない

`TYamlValue` に位置がない。行番号が分かるのは構文エラー(`EYamlParseError.Line`)だけで、「この項目には対応して
いない」のような、読んだ後のエラーには使えない。`System.JSON.Readers` は、トークンごとの行番号を返す。
数値は変換された後の値だけなので、`3.10` と `3.1` を区別できない。

迂回: 語を置き換えて読み直し、位置を探す(`YamlTree.pas`、DECISIONS.md D-14)。

`build` では影響が増えた。

- overlayfs は、作り直されたディレクトリに `trusted.overlay.opaque` を付ける。これを読めないので、レイヤーの差分を
  tar にできず、イメージを外に出せない(DECISIONS.md D-15)
- `COPY` でも file capability が落ちる

## F-13 不具合・中: 定数の配列に、型名を付けた列挙値を書けない

`TFileKind` の値は型名を付けないと使えない(E0736)が、付けると定数の配列として読めない。`(` の次の値を、かっこで囲んだ
1 つの式と解釈しているように見える。レコードの配列の中(`(Kind: TFileKind.fkFile)`)なら書ける。

```pascal
program F13;
uses System.SysUtils;
const
  // E0702: expected `array[0..1] of TFileKind`, found `TFileKind`。続けて E0400: expected `)`, found `,`
  Kinds: array[0..1] of TFileKind = (TFileKind.fkFile, TFileKind.fkOther);
begin
end.
```

迂回: ルーチンの中で `var Kinds: TArray<TFileKind> := [...]` とする(`Copy.pas` の `ReadMode`)。

## F-14 不足・中: ディレクトリを root とみなしてリンクをたどれない

`TDirectoryScope` の `InsideOnly` は、絶対パスのリンクを拒む。コンテナのイメージでは `/var/run -> /run` のようなリンクは
普通で、`/run` はイメージの中の `/run` を指す。Linux の `openat2` の `RESOLVE_IN_ROOT` に当たる動作がない。

```pascal
program F14;
uses Puy.Paths, System.IOUtils;
begin
  TDirectory.CreateDirectory('root/run');
  TFile.WriteAllText('root/run/x', 'x');
  TFile.CreateSymLink('root/link', '/run');
  // EInOutError: 'link' leads out of the directory。期待は root/run/x の内容
  WriteLn(TDirectoryScope.Create('root').ReadAllText('link/x'));
end.
```

迂回: リンクを 1 段ずつ自分でたどる(`RootFs.pas` の `ResolveInRoot`、約 45 行)。調べてから使うまでの間に
入れ替えられる余地が残るので、何も動いていないファイルシステムにしか使えない。

## F-15 不足・低: ワイルドカードの照合がない

`*.md` のような名前の照合だけを行う関数がない。`TFilePath.Entries` のパターンは、ディレクトリを読むときにしか使えない。
`**` もない。`.dockerignore` と `COPY` のために自分で書いた(`Patterns.pas`、約 150 行)。

## F-16 書きにくさ・低: 1 文字の文字列が `Char` になる

`var` の型と配列の要素の型を最初の値から決めるので、1 文字だけの文字列で始まると、続く文字列がエラーになる。
並べる順序を変えるだけで通るので、理由に気付きにくい。

```pascal
program F16;
begin
  for var Pattern in ['a*c', '*'] do WriteLn(Pattern); // 動く
  for var Pattern in ['*', 'a*c'] do WriteLn(Pattern); // E0702: expected `Char`, found `string`
end.
```

## F-17 書きにくさ・低: `Exit(...)` でしか終わらない `while True` に E2001 が出る

ループの後には進まないのに、「`Result` を代入せずに終わることがある」というエラーになる。先頭に意味のない代入が要る。

```pascal
program F17;
function Next(N: Integer): Integer;
begin // E2001
  while True do
  begin
    Inc(N);
    if N mod 7 = 0 then
      Exit(N);
  end;
end;
begin
  WriteLn(Next(1));
end.
```

## F-18 不具合・高: `Capabilities` が、root 以外の利用者にも権限を持たせる

`UserId` で root 以外にしても、`Capabilities` に渡したものが ambient に入り、有効なまま残る。Docker の同じ指定では、
root 以外の利用者の有効な権限は空で、setuid のプログラムで得られる上限(bounding)だけが決まる。「残す」つもりで Docker の
既定の一覧を渡すと、`USER app` のコンテナが `CAP_DAC_OVERRIDE` や `CAP_SETUID` を持ち、制限したつもりで広げることになる。

```pascal
program F18;
uses Puy.Process;
begin
  // CapPrm、CapEff、CapAmb が 1 になる。Docker の --cap-drop ALL --cap-add CHOWN --user 65534 では 0
  WriteLn(TCommand.Create('grep').Args(['-E', 'Cap(Prm|Eff|Bnd|Amb)', '/proc/self/status'])
      .UserId(65534, 65534)
      .Capabilities([TLinuxCapability.Chown])
      .Output
      .StdoutText);
end.
```

説明の「Leaves the child only these capabilities」とは合っているので、仕様どおりかもしれない。その場合も、上限だけを決める
方法(例えば、ambient に入れない指定)と、説明への注意書きが欲しい。
迂回: root 以外には空の集合を渡す(`Limits.pas`)。`sudo` などが使えなくなる。

## F-19 不足・中: 別のマウント名前空間で、自分自身を起動できない

`CreateRole` と `EnterNamespaces([Mount])` を一緒に使うと、自分の実行ファイルを相手側のパスで探して「file not found」になる。
`CreateRole` と `NewNamespaces` の組み合わせでは、実行ファイルを開いてから起動しているので動く。同じ方法でよいはず。
普通の `Create` も、絶対パスでないと `EArgumentException` になる(説明に書いてある)。

迂回: `/proc/PID/root` を開いて `PATH` を自分で調べる(`Launch.pas` の `FindProgram`、約 35 行)。

## F-20 不足・中: seccomp を設定する API がない

フィルターを組み立てる機能も、BPF のバイト列を渡す機能もない。`Exec` の直前に入れる必要があるので、外部コマンドでも
代えられない(`TCommand` の設定として要る)。コンテナの隔離で、残っている一番大きな穴。

## F-21 不足・中: 擬似端末(PTY)を作る API がない

`docker run -it` や `docker exec -it` に当たるものを作れない。今の `exec` は、手元の端末をそのまま渡している。
`Puy.Console` には raw モードと大きさの取得があるので、足りないのは PTY の作成と、`TStdio` として渡すことだけ。

## F-22 不足・低: デーモンにする方法がない

`setsid` に当たるものがなく、`NewProcessGroup` ではセッションが端末につながったままになる。
迂回: SIGHUP を受け取って無視する。標準エラーの行き先も途中で変えられないので、書き込みの関数を差し替えた(`Base.pas` の
`NoteTarget`)。

## F-23 書きにくさ・低: ファイルの読み書きでもタスクが切り替わる

`TFile.WriteAllText` と `RenameFile` の間に別のタスクが動き、同じ一時ファイルを取り合って失敗した。「タスクは待つところ
でだけ切り替わる」という説明のとおりだが、ファイルの操作が「待つところ」に入ることは、`TFile` の説明からは分からない。
変数だけを使うコードと同じつもりで書くと、まれにしか起きない不具合になる。`TMutex` で囲めば解決する。

## 使ってみて問題がなかったもの

`pit` では使わなかった部分で、期待どおりに動いたもの。

- `Puy.Process`: パイプ、プロセスグループ、`KillOnParentExit`(親が SIGKILL で死んでも子が終わる)
- `Puy.Signals` と `Puy.Tasks`: シグナル、子の終了、時間切れを `TTask.Select` で同時に待てる。
  `up` の監視ループはこれだけで書けた
- `Puy.Net.Sockets`: 半分だけ閉じる接続を含む TCP の中継。40 並列と 50 MB の転送で確認
- `Puy.Net.HttpClient`: TLS、環境変数のプロキシ、リダイレクト
- `System.JSON.Readers`: トークンごとの行番号
- 静的リンクされた 1 ファイルの実行形式: VM へそのままコピーして動いた

0.4.0 で加わったもの。

- `CreateRole` と `NewNamespaces`: `--compress` で圧縮した実行ファイルでも、自分自身を 1 番のプロセスにできた。
  ループバックも自動で有効になり、`Exec` の後に余計なファイル記述子や環境変数は残らない
- `Puy.Tar`: デモの 3 つのイメージ(約 3,800 エントリ)で、所有者、mode、時刻、リンクがすべてアーカイブどおりだった

`build` で加わったもの。

- `TTask.Detached` と `Cancel`: ビルド全体をタスクにして、シグナルと一緒に `Select` で待つだけで、ダウンロードの途中でも
  子プロセスの待ち中でも止められた
- `TJson.Serialize<T>`: 入れ子のレコードを、そのまま別のプロセスへの依頼、保存するイメージ、キャッシュの鍵に使えた
- `CreateRole`: 名前空間の違う処理を同じプログラムの中に書ける。`COPY` もこれで動く
- `TCommandLine.TryParse`: 属性だけで `build` のオプションとヘルプができた
- `TFileLock`、`TRegEx`、`TDirectory.Move`

`up -d`、`exec` などで加わったもの。

- `EnterNamespaces`、`Capabilities`、`NoNewPrivileges`、`TMounts.Bind` の読み取り専用: 組み合わせて期待どおりに動いた
- `TTask.WithTimeout` と `Output`: ヘルスチェックの時間切れで、子プロセスも止まる
- `TRttiEnumerationType`: 列挙の名前から `cap_add` の名前を引けた
