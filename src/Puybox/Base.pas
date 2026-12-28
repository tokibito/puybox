unit Puybox.Base;

// What every other unit uses: the error, the places on the disk and paths without symbolic links.

interface

uses
  System.SysUtils;

type
  // An error that ends the command. Shown as `puybox: MESSAGE`
  EPuybox = class(Exception);

  TPathKind = (Missing, FileOrOther, Directory, SymLink);

const
  // State that must not survive a restart of the computer
  RunRoot = '/run/puybox';
  DefaultPath = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin';

// Images, volumes and containers: /var/lib/puybox, or PUYBOX_ROOT for the tests
function DataRoot: string;
function EnvVar(const Name: string): string;
procedure Note(const Text: string);

var
  // Where Note writes. The standard error when it is nil
  NoteTarget: TProc<string>;

// Never follows a symbolic link at the end of the path
function PathKind(const Path: string): TPathKind;
// `./a//b/` becomes `a/b`, and the root becomes ''. Raises for absolute paths and `..`
function SafeRelative(const Name: string): string;
// The parts without empty ones, `.` and `..`, which stops at the root. The result is relative
function CleanPath(const Path: string): string;
// Raises when a directory on the way from Root to Relative is a symbolic link
procedure CheckParents(const Root, Relative: string);
function ParentOf(const Relative: string): string;
function LastPart(const Name: string): string;
function Sha256(const Text: string): string; overload;
function Sha256(const Bytes: TBytes): string; overload;
function JoinStrings(const Items: TArray<string>; const Separator: string): string;
function ReadText(const Path: string): string;
// Writes next to the file, then renames: readers never see half of it
procedure WriteTextAtomic(const Path, Text: string);

implementation

uses
  Puy.OS,
  System.Hash,
  System.IOUtils;

function EnvVar(const Name: string): string;
begin
  Result := '';
  for var Item in GetEnvironmentVariables do
    if Item.Name = Name then
      Exit(Item.Value);
end;

function DataRoot: string;
begin
  Result := EnvVar('PUYBOX_ROOT');
  if Result = '' then
    Result := '/var/lib/puybox';
end;

procedure Note(const Text: string);
begin
  if Assigned(NoteTarget) then
  begin
    NoteTarget(Text);
    Exit;
  end;
  WriteLn(ErrOutput, 'puybox: ', Text);
  Flush(ErrOutput);
end;

function PathKind(const Path: string): TPathKind;
const
  NoSuchFile = 2;
  NotADirectory = 20;
begin
  try
    case TFileSystem.Host.GetInfo(Path, False).Kind of
      TFileKind.fkDirectory: Result := TPathKind.Directory;
      TFileKind.fkSymLink: Result := TPathKind.SymLink;
    else
      Result := TPathKind.FileOrOther;
    end;
  except
    on E: EInOutError do
    begin
      if (E.ErrorCode <> NoSuchFile) and (E.ErrorCode <> NotADirectory) then
        raise;
      Result := TPathKind.Missing;
    end;
  end;
end;

function SafeRelative(const Name: string): string;
begin
  if Name.StartsWith('/') then
    raise EPuybox.CreateFmt('unsafe path in the image: %s is absolute', [Name]);
  Result := '';
  for var Part in Name.Split(['/']) do
  begin
    if (Part = '') or (Part = '.') then
      Continue;
    if Part = '..' then
      raise EPuybox.CreateFmt('unsafe path in the image: %s leaves the root', [Name]);
    if Result <> '' then
      Result := Result + '/';
    Result := Result + Part;
  end;
end;

function CleanPath(const Path: string): string;
begin
  Result := '';
  for var Part in Path.Split(['/']) do
    if Part = '..' then
      Result := ParentOf(Result)
    else if (Part <> '') and (Part <> '.') then
    begin
      if Result <> '' then
        Result := Result + '/';
      Result := Result + Part;
    end;
end;

function ParentOf(const Relative: string): string;
begin
  Result := Relative.Substring(0, Relative.LastIndexOf('/') + 1);
  if Result <> '' then
    Result := Result.Substring(0, Length(Result) - 1);
end;

function LastPart(const Name: string): string;
begin
  Result := Name.Substring(Name.LastIndexOf('/') + 1);
end;

procedure CheckParents(const Root, Relative: string);
begin
  var Parent := ParentOf(Relative);
  while Parent <> '' do
  begin
    if PathKind(Root + '/' + Parent) = TPathKind.SymLink then
      raise EPuybox.CreateFmt(
        'unsafe path in the image: %s goes through the symbolic link %s',
        [Relative, Parent]
      );
    Parent := ParentOf(Parent);
  end;
end;

function Sha256(const Text: string): string;
begin
  Result := Sha256(TEncoding.UTF8.GetBytes(Text));
end;

function Sha256(const Bytes: TBytes): string;
begin
  var Hash := THashSHA2.Create;
  Hash.Update(Bytes);
  Result := LowerCase(Hash.HashAsString);
end;

function JoinStrings(const Items: TArray<string>; const Separator: string): string;
begin
  Result := '';
  for var I := 0 to High(Items) do
  begin
    if I > 0 then
      Result := Result + Separator;
    Result := Result + Items[I];
  end;
end;

function ReadText(const Path: string): string;
begin
  Result := TFile.ReadAllText(Path);
end;

procedure WriteTextAtomic(const Path, Text: string);
begin
  TFile.WriteAllText(Path + '.new', Text);
  if not RenameFile(Path + '.new', Path) then
    raise EPuybox.CreateFmt('cannot write %s', [Path]);
end;

end.
