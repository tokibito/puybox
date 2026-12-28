unit Puybox.Layers;

// Applies the layers of an image to one directory (OCI Image Format: Layer Filesystem Changeset).
// Nothing in a layer may reach outside of that directory: TTarReader refuses names that leave it or
// go through a symbolic link, and RemoveTree does the same for the whiteouts.

interface

uses
  Puybox.Registry;

// The root file system of the image, unpacked now when it was not yet
function UnpackImage(const Root: string; const Registry: TRegistry; const Image: TImage): string;
// TarFile is not compressed. Base is the directory RootFs is below of
procedure ApplyLayer(const Base, RootFs, TarFile: string);

implementation

uses
  Puy.Tar,
  Puy.Zstd,
  Puybox.Base,
  Puybox.Host,
  System.Classes,
  System.Hash,
  System.IOUtils,
  System.SysUtils,
  System.ZLib;

const
  WhiteoutPrefix = '.wh.';

function LastPart(const Name: string): string;
begin
  Result := Name.Substring(Name.LastIndexOf('/') + 1);
end;

procedure ApplyWhiteout(const Base, RootFs, Name: string);
begin
  var Parent := ParentOf(Name);
  var Directory := RootFs;
  if Parent <> '' then
    Directory := RootFs + '/' + Parent;
  var Last := LastPart(Name).Substring(Length(WhiteoutPrefix));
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
  if Last.StartsWith(WhiteoutPrefix) then
    Exit;
  if (Last = '') or (Last = '.') or (Last = '..') then
    raise EPuybox.CreateFmt('unsafe whiteout in the image: %s', [Name]);
  RemoveTree(Base, Directory + '/' + Last);
end;

procedure ApplyWhiteouts(const Base, RootFs, TarFile: string);
begin
  var Source := TFile.OpenRead(TarFile);
  try
    var Archive := TTarReader.Create(Source);
    while Archive.Next do
    begin
      var Name := SafeRelative(Archive.Entry.Name);
      // Such a name cannot be looked up on the disk, so it cannot be checked either
      if Archive.Entry.IsLossy then
        raise EPuybox.CreateFmt('the image has a file name that is not UTF-8: %s', [Name]);
      if LastPart(Name).StartsWith(WhiteoutPrefix) then
        ApplyWhiteout(Base, RootFs, Name);
    end;
  finally
    Source.Close;
  end;
end;

procedure Extract(const Base, RootFs, TarFile: string);
begin
  var Source := TFile.OpenRead(TarFile);
  try
    TTarReader.Create(Source).ExtractAll(
      RootFs,
      [TTarExtractOption.AllPermissions, TTarExtractOption.Owner],
      function(var Entry: TTarEntry): Boolean
      begin
        var Name := SafeRelative(Entry.Name);
        if LastPart(Name).StartsWith(WhiteoutPrefix) then
          Exit(False);
        // TTarReader does not make them. The root of a container is mounted without devices anyway
        if Entry.Kind in
            [TTarEntryKind.CharDevice, TTarEntryKind.BlockDevice, TTarEntryKind.Fifo] then
        begin
          Note('left out, because it is a device or a FIFO: ' + Name);
          Exit(False);
        end;
        // TTarReader replaces everything but a directory
        if (Name <> '') and (Entry.Kind <> TTarEntryKind.Directory) and
            (PathKind(RootFs + '/' + Name) = TPathKind.Directory) then
          RemoveTree(Base, RootFs + '/' + Name);
        Result := True;
      end
    );
  finally
    Source.Close;
  end;
end;

procedure ApplyLayer(const Base, RootFs, TarFile: string);
begin
  try
    // Whiteouts only concern the lower layers, wherever they are in the archive
    ApplyWhiteouts(Base, RootFs, TarFile);
    Extract(Base, RootFs, TarFile);
  except
    on E: ETarError do
      raise EPuybox.CreateFmt('cannot unpack the layer: %s', [E.Message]);
  end;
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
    Output.CopyFrom(Input, 0);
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
