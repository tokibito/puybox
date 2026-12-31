# Tests install.ps1 with a made-up release on disk. Needs neither the network nor a build.
# For Windows PowerShell 5.1; also runs in PowerShell 7 on Linux
$ErrorActionPreference = 'Stop'
$windows = $env:OS -eq 'Windows_NT'
$shell = (Get-Process -Id $PID).Path
$script = Join-Path (Split-Path $PSScriptRoot) 'install.ps1'
$tar = if ($windows) { "$env:SystemRoot\System32\tar.exe" } else { 'tar' }
$work = Join-Path ([System.IO.Path]::GetTempPath()) "puybox-test-$([Guid]::NewGuid())"
$env:PUYBOX_RELEASES_URL = "$work/releases"
$env:PUYBOX_INSTALL_DIR = Join-Path $work "it's my folder"
$env:PUYBOX_VERSION = ''
$env:PUYBOX_SILENT = ''
$env:PUYBOX_ARCH = 'x64'
$program = Join-Path $env:PUYBOX_INSTALL_DIR 'puybox'

function Check([bool] $Condition, [string] $What) {
    if (-not $Condition) { throw "FAILED: $What`n$script:log" }
}

function New-Release([string] $Folder, [string] $Version) {
    $out = "$work/releases/$Folder"
    New-Item -ItemType Directory -Force -Path $out | Out-Null
    $sums = ''
    foreach ($arch in 'x64', 'arm64') {
        $name = "puybox-linux-$arch"
        New-Item -ItemType Directory -Force -Path "$work/$name" | Out-Null
        [System.IO.File]::WriteAllText("$work/$name/puybox", "$arch $Version")
        & $tar -czf "$out/$name.tar.gz" -C $work $name
        $hash = (Get-FileHash -Algorithm SHA256 "$out/$name.tar.gz").Hash.ToLowerInvariant()
        $sums += "$hash  $name.tar.gz`n"
    }
    [System.IO.File]::WriteAllText("$out/SHA256SUMS", $sums)
}

# As users run it, with the policy that Windows has by default. True if it succeeds
function Install([string] $Folder = $work) {
    $policy = if ($windows) { @('-ExecutionPolicy', 'Restricted') } else { @() }
    $command = "Set-Location -LiteralPath '$Folder'; [System.IO.File]::ReadAllText('$script') | Invoke-Expression"
    # Windows PowerShell 5.1 makes an error of each line on the redirected standard error
    $ErrorActionPreference = 'Continue'
    $script:log = & $shell -NoProfile @policy -Command $command 2>&1 | Out-String -Width 1000
    return $LASTEXITCODE -eq 0
}

function Test-Program([string] $Expected, [string] $Path = $program) {
    return [System.IO.File]::ReadAllText($Path) -eq $Expected
}

try {
    New-Release 'latest/download' '2.0.0'
    New-Release 'download/v1.0.0' '1.0.0'

    $env:PUYBOX_VERSION = '1.0.0'
    Check (Install) 'get a version'
    Check (Test-Program 'x64 1.0.0') 'the version asked for is there'
    $env:PUYBOX_VERSION = ''
    Check (Install) 'update to the latest'
    Check (Test-Program 'x64 2.0.0') 'the latest version is there'
    $env:PUYBOX_SILENT = '1'
    Check (Install) 'get it silently'
    Check (-not $log.Trim()) 'print nothing when silent'
    $env:PUYBOX_SILENT = ''

    $env:PUYBOX_ARCH = 'arm64'
    Check (Install) 'get the program for arm64'
    Check (Test-Program 'arm64 2.0.0') 'the program for arm64 is there'
    $env:PUYBOX_ARCH = 'mips'
    Check (-not (Install)) 'refuse another processor'
    $env:PUYBOX_ARCH = ''

    $here = Join-Path $work 'here'
    New-Item -ItemType Directory -Path $here | Out-Null
    $folder = $env:PUYBOX_INSTALL_DIR
    $env:PUYBOX_INSTALL_DIR = ''
    Check (Install $here) 'get it without any setting'
    Check (Test-Path -LiteralPath (Join-Path $here 'puybox')) 'it is in the current folder'
    $env:PUYBOX_INSTALL_DIR = $folder

    $env:PUYBOX_ARCH = 'arm64'
    New-Release 'latest/download' '3.0.0'
    $stream = [System.IO.File]::Open("$work/releases/latest/download/puybox-linux-arm64.tar.gz", 'Append')
    $stream.WriteByte(0)
    $stream.Dispose()
    Check (-not (Install)) 'refuse a wrong hash'
    Check ($log.Contains('nothing was installed')) 'say that the hash is wrong'
    $env:PUYBOX_VERSION = '9.9.9'
    Check (-not (Install)) 'refuse a version that does not exist'
    Check (Test-Program 'arm64 2.0.0') 'keep the old version after a failure'
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host 'install.ps1: all passed'
# Not the exit code of the last try, which had to fail
exit 0
