# Gets puybox from the releases on GitHub, on Windows. puybox runs in Linux only, so this puts the program
# for a Linux VM into the current folder, as the file `puybox`:
#
#     irm https://raw.githubusercontent.com/tokibito/puybox/main/install.ps1 | iex
#
# In a Linux VM or a distribution of WSL, use install.sh instead.
#
# Environment variables:
#   PUYBOX_VERSION       the version to get, such as `0.3.0`; the latest by default. Those before 0.3.0
#                        cannot be had this way
#   PUYBOX_INSTALL_DIR   where to put the program; the current folder by default
#   PUYBOX_ARCH          `x64` or `arm64`, the processor of the VM; that of this computer by default
#   PUYBOX_SILENT        `1` shows only errors
#   PUYBOX_RELEASES_URL  where to download from instead of GitHub (a URL or a folder), for tests
#
# Run it again to update. It needs no administrator, and changes no settings.
# Works in Windows PowerShell 5.1 and PowerShell 7.

# In a block, as `iex` would leave the variables and functions in the user's session
& {
    $ErrorActionPreference = 'Stop'
    # The progress bar makes downloads very slow in Windows PowerShell 5.1
    $ProgressPreference = 'SilentlyContinue'

    function Say([string] $Message) {
        if ($env:PUYBOX_SILENT -ne '1') { Write-Host "puybox-install: $Message" }
    }

    # Not `exit`, which would close the user's terminal
    function Fail([string] $Message) {
        throw "puybox-install: error: $Message"
    }

    function Get-File([string] $From, [string] $To) {
        try {
            if ($From -match '^https?://') {
                Invoke-WebRequest -UseBasicParsing -Uri $From -OutFile $To
            } else {
                Copy-Item -LiteralPath $From -Destination $To
            }
        } catch {
            Fail "cannot download ${From}: $($_.Exception.Message)"
        }
    }

    function Get-Sha256([string] $Path) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant()
        } finally {
            $stream.Dispose()
            $sha.Dispose()
        }
    }

    $arch = $env:PUYBOX_ARCH
    if (-not $arch) {
        # An emulated x64 process on Arm sees AMD64 in its environment, but not in the registry
        $found = $env:PROCESSOR_ARCHITECTURE
        try {
            $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
            $found = (Get-ItemProperty -LiteralPath $key -Name PROCESSOR_ARCHITECTURE).PROCESSOR_ARCHITECTURE
        } catch {
        }
        $arch = if ($found -eq 'ARM64') { 'arm64' } else { 'x64' }
    }
    if ('x64', 'arm64' -notcontains $arch) { Fail "there is no release for '$arch'; set PUYBOX_ARCH to x64 or arm64" }

    # That of Windows, as the tar of Git takes `C:` for the name of a computer
    $tar = 'tar'
    if ($env:SystemRoot) {
        $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (-not (Test-Path -LiteralPath $tar)) { Fail "$tar is needed, which Windows 10 has from version 1803 on" }
    }

    # GitHub needs TLS 1.2, which Windows PowerShell 5.1 may not offer by default
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $url = if ($env:PUYBOX_RELEASES_URL) { $env:PUYBOX_RELEASES_URL } else { 'https://github.com/tokibito/puybox/releases' }
    $url += if ($env:PUYBOX_VERSION) { '/download/v' + ($env:PUYBOX_VERSION -replace '^v', '') } else { '/latest/download' }
    $folder = if ($env:PUYBOX_INSTALL_DIR) { $env:PUYBOX_INSTALL_DIR } else { (Get-Location -PSProvider FileSystem).ProviderPath }
    $name = "puybox-linux-$arch"
    $archive = "$name.tar.gz"

    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "puybox-install-$([Guid]::NewGuid())"
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        Say "downloading $url/$archive"
        $sums = Join-Path $tmp 'SHA256SUMS'
        $file = Join-Path $tmp $archive
        Get-File "$url/SHA256SUMS" $sums
        Get-File "$url/$archive" $file
        $want = ''
        foreach ($line in [System.IO.File]::ReadAllLines($sums)) {
            $hash, $listed = $line -split '\s+', 2
            if ($listed -eq $archive) { $want = $hash }
        }
        if (-not $want) { Fail "SHA256SUMS of the release does not list $archive" }
        $got = Get-Sha256 $file
        if ($got -ne $want) { Fail "the SHA-256 of $archive is '$got' instead of '$want'; nothing was installed, try again" }

        & $tar -xzf $file -C $tmp "$name/puybox"
        if ($LASTEXITCODE -ne 0) { Fail "cannot unpack $archive" }
        $folder = (New-Item -ItemType Directory -Force -Path $folder).FullName
        $program = Join-Path $folder 'puybox'
        Move-Item -LiteralPath (Join-Path $tmp "$name/puybox") -Destination $program -Force
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Say "put puybox for Linux ($arch) at $program; it does not run in Windows itself"
    Say 'next, copy it to your Linux VM, and install it there: sudo install puybox /usr/local/bin/puybox'
}
