unit Puybox.Layers;

// Applies the layers of an image to one directory (OCI Image Format: Layer Filesystem Changeset).
// Nothing in a layer may reach outside of that directory: every name is checked before tar runs.

interface

uses
  Puybox.Registry,
  System.SysUtils;

type
  TTarEntry = record
    // The first character of the mode: - d l h c b p
    Kind: Char;
    Name: string;
    // The target of a symbolic or a hard link
    Link: string;
  end;

// The root file system of the image, unpacked now when it was not yet
function UnpackImage(const Root: string; const Registry: TRegistry; const Image: TImage): string;
// TarFile is not compressed. Base is the directory RootFs is below of
procedure ApplyLayer(const Base, RootFs, TarFile: string);
// A line of `tar --list --verbose --quoting-style=c`
function ParseTarLine(const Line: string): TTarEntry;

implementation

uses
  Puy.Zstd,
  Puybox.Base,
  Puybox.Host,
  System.Classes,
  System.Generics.Collections,
  System.Hash,
  System.IOUtils,
  System.ZLib;

// Reads the C string that starts at the quote at Position, and moves behind it
function ReadQuoted(const Line: string; var Position: Integer): string;
const
  Escapes = 'abfnrtv\"';
  Values: array[0..8] of Integer = (7, 8, 12, 10, 13, 9, 11, 92, 34);
begin
  var Bytes := TMemoryStream.Create;
  Inc(Position);
  while (Position < Length(Line)) and (Line.Chars[Position] <> '"') do
  begin
    var C := Line.Chars[Position];
    Inc(Position);
    if C <> '\' then
    begin
      Bytes.WriteText(C);
      Continue;
    end;
    var Escape := Escapes.IndexOf(Line.Chars[Position]);
    var Value := 0;
    if Escape >= 0 then
    begin
      Value := Values[Escape];
      Inc(Position);
    end
    else
      for var I := 1 to 3 do
      begin
        Value := Value * 8 + Ord(Line.Chars[Position]) - Ord('0');
        Inc(Position);
      end;
    var One: TBytes := [Value];
    Bytes.WriteBuffer(One, 1);
  end;
  Inc(Position);
  Result := TEncoding.UTF8.GetString(Bytes.ToBytes);
  // Such a name cannot be looked up on the disk (FRICTION.md), so it cannot be checked either
  if Result.Contains(#$FFFD) then
    raise EPuybox.CreateFmt('the image has a file name that is not UTF-8: %s', [Line]);
end;

function ParseTarLine(const Line: string): TTarEntry;
begin
  Result := Default(TTarEntry);
  Result.Kind := Line.Chars[0];
  var Position := Line.IndexOf('"');
  if (Position < 0) or ('-dlhcbp'.IndexOf(Result.Kind) < 0) then
    raise EPuybox.CreateFmt('unsupported entry in the layer: %s', [Line]);
  Result.Name := ReadQuoted(Line, Position);
  if (Result.Kind = 'l') or (Result.Kind = 'h') then
  begin
    Position := Line.IndexOf('"', Position);
    if Position < 0 then
      raise EPuybox.CreateFmt('unsupported entry in the layer: %s', [Line]);
    Result.Link := ReadQuoted(Line, Position);
  end;
end;

procedure ApplyWhiteout(const Base, RootFs, Name: string);
const
  Prefix = '.wh.';
begin
  var Parent := ParentOf(Name);
  var Directory := RootFs;
  if Parent <> '' then
    Directory := RootFs + '/' + Parent;
  var Last := Name.Substring(Name.LastIndexOf('/') + 1).Substring(Length(Prefix));
  CheckParents(RootFs, Name);
  if Last = '.wh..opq' then
  begin
    // Everything the lower layers have in this directory
    if PathKind(Directory) = TPathKind.SymLink then
      raise EPuybox.CreateFmt('unsafe whiteout in the image: %s', [Name]);
    if PathKind(Directory) = TPathKind.Directory then
      for var Item in TFileSystem.Host.ListDirectory(Directory) do
        RemoveTree(Base, Directory + '/' + Item.Name);
    Exit;
  end;
  // Other names that start with .wh..wh. are notes of old tools
  if Last.StartsWith(Prefix) then
    Exit;
  if (Last = '') or (Last = '.') or (Last = '..') then
    raise EPuybox.CreateFmt('unsafe whiteout in the image: %s', [Name]);
  RemoveTree(Base, Directory + '/' + Last);
end;

procedure ApplyLayer(const Base, RootFs, TarFile: string);
begin
  var Lines := ListTar(TarFile);
  var Entries: TArray<TTarEntry>;
  SetLength(Entries, Length(Lines));
  for var I := 0 to High(Lines) do
  begin
    Entries[I] := ParseTarLine(Lines[I]);
    Entries[I].Name := SafeRelative(Entries[I].Name);
    if Entries[I].Kind = 'h' then
      Entries[I].Link := SafeRelative(Entries[I].Link);
  end;
  // Whiteouts only concern the lower layers, wherever they are in the archive
  for var Entry in Entries do
    if Entry.Name.Substring(Entry.Name.LastIndexOf('/') + 1).StartsWith('.wh.') then
      ApplyWhiteout(Base, RootFs, Entry.Name);

  // The names this layer has made a symbolic link of, even if only for a while
  var Links := THashSet<string>.Create;
  var Checked := THashSet<string>.Create;
  try
    var CheckName: TProc<string> := procedure(Name: string)
    begin
      var Parent := ParentOf(Name);
      while Parent <> '' do
      begin
        if Links.Contains(Parent) then
          raise EPuybox.CreateFmt(
            'unsafe path in the image: %s goes through the symbolic link %s',
            [Name, Parent]
          );
        Parent := ParentOf(Parent);
      end;
      if Checked.Add(ParentOf(Name)) then
        CheckParents(RootFs, Name);
    end;
    for var Entry in Entries do
    begin
      if Entry.Name = '' then
        Continue;
      CheckName(Entry.Name);
      var Existing := PathKind(RootFs + '/' + Entry.Name);
      if Entry.Kind = 'h' then
      begin
        CheckName(Entry.Link);
        // A hard link to a symbolic link is one too
        if Links.Contains(Entry.Link) or
            (PathKind(RootFs + '/' + Entry.Link) = TPathKind.SymLink) then
          Links.Add(Entry.Name);
      end;
      if Entry.Kind = 'l' then
        Links.Add(Entry.Name);
      // tar neither replaces a directory that is not empty nor, always, a link to a directory
      if (Existing <> TPathKind.Missing) and
          ((Entry.Kind = 'd') <> (Existing = TPathKind.Directory)) then
      begin
        RemoveTree(Base, RootFs + '/' + Entry.Name);
        Checked.Clear;
      end;
    end;
  finally
    Links.Free;
    Checked.Free;
  end;
  ExtractTar(TarFile, RootFs);
end;

// Checks the digest of the archive itself, which the configuration of the image has
procedure Unpack(const Source, MediaType, DiffId, Target: string);
begin
  var Output := TFile.Create(Target);
  if MediaType.EndsWith('zstd') then
    ZstdDecompressStream(TFile.OpenRead(Source), Output, Int64(16) * 1024 * 1024 * 1024)
  else
  begin
    var Input: TStream := TFile.OpenRead(Source);
    if MediaType.EndsWith('gzip') then
      Input := TZDecompressionStream.Create(Input, 31);
    var Buffer: TBytes;
    SetLength(Buffer, 65536);
    while True do
    begin
      var Count := Input.Read(Buffer, 0, Length(Buffer));
      if Count = 0 then
        Break;
      Output.WriteBuffer(Buffer, Count);
    end;
  end;
  Output.Close;
  if 'sha256:' + LowerCase(THashSHA2.GetHashStringFromFile(Target)) <> DiffId then
    raise EPuybox.CreateFmt('%s: the layer does not match the configuration', [DiffId]);
end;

function UnpackImage(const Root: string; const Registry: TRegistry; const Image: TImage): string;
begin
  Result := Root + '/images/' + Image.Id;
  if TDirectory.Exists(Result) then
    Exit;
  Note('unpacking ' + Image.Id.Substring(0, 12));
  // What an interrupted run has left is thrown away
  var Work := Result + '.part';
  RemoveTree(Root, Work);
  TDirectory.CreateDirectory(Work + '/rootfs');
  for var I := 0 to High(Image.Layers) do
  begin
    var TarFile := Work + '/layer.tar';
    Unpack(Registry.BlobFile(Image.Layers[I]), Image.LayerTypes[I], Image.DiffIds[I], TarFile);
    ApplyLayer(Root, Work + '/rootfs', TarFile);
    TFile.Delete(TarFile);
  end;
  if not RenameFile(Work + '/rootfs', Result) then
    raise EPuybox.CreateFmt('cannot write %s', [Result]);
  RemoveTree(Root, Work);
end;

end.
