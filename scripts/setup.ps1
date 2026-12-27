#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Provision a bare Windows machine (or a CI runner) for Ouranos. The Windows half of
  scripts/setup.sh.

.DESCRIPTION
  Installs, all at the versions pinned in scripts/versions.env:
    1. SBCL      -- the official MSI from SourceForge (x86-64 or arm64), per-user PATH, or
                    from an MSI you already have (-SbclMsi), or not at all
                    (-UseInstalledSbcl).
    2. Quicklisp -- into ~/quicklisp, with the dist pinned to a dated snapshot.
    3. Coalton   -- a git checkout at the pinned commit in ~/common-lisp/coalton
                    (NOT a Quicklisp system; ASDF finds ~/common-lisp by default).
  It does NOT run bootstrap.lisp -- that is the next step, and the caller's choice:
    sbcl --dynamic-space-size 4096 --script bootstrap.lisp

  Then it puts libuv into vendor\libuv, because hyperion/server-uv, the default HTTP server,
  runs on it (#504). With the MSVC C++ Build Tools installed, it builds libuv from libuv.pin
  (scripts/build-libuv.lisp). This script does NOT install the Build Tools: they are a ~2 GB
  install that needs elevation. Without them it downloads the prebuilt libuv.dll that
  libuv-prebuilt.pin names for this architecture, checks its SHA-256 and installs it in the
  same layout the build produces (#1247). When no DLL is pinned for this architecture yet,
  setup stops before installing anything, prints the winget command for the Build Tools, and
  exits 1. -WithoutUv skips libuv altogether. It is MSVC and not MSYS2/MinGW -- each platform
  uses the toolchain its own vendor ships (ECOSYSTEM decisions log).

  Idempotent: anything already present at the right version is left alone.

  A setup with no network (#1469): when the environment variable OURANOS_SOURCES_DIR names a
  directory, setup takes every file it would download from there, by the file's own name, and
  downloads nothing. A file that is not there stops setup with a message naming it, and each
  file is checked against its pin as a download is. Fill the directory on a Windows machine with
  network, with scripts/offline-sources.lisp.

.PARAMETER Check
  Report only; exit 1 if something is missing. Installs nothing.

.PARAMETER CI
  Also export PATH/SBCL_HOME into $GITHUB_PATH / $GITHUB_ENV for later workflow steps.

.PARAMETER WithoutUv
  Do not build or download libuv, and do not require MSVC. With -Check, do not report either
  as missing.
  hyperion/server-uv will not start until libuv is built.

.PARAMETER SbclMsi
  Install SBCL from this file, an SBCL MSI you already have, instead of downloading it (#1216).
  The file must have the SHA-256 that versions.env pins for this architecture's MSI
  (SBCL_SHA256_X86_64_WINDOWS or SBCL_SHA256_ARM64_WINDOWS), or setup stops before msiexec
  runs and leaves the file where it is. Nothing is downloaded for SBCL. When the pinned SBCL
  is already installed, the file is not needed and not used. When another version is
  installed, setup stops and says to uninstall it first, as it does without this option.

.PARAMETER UseInstalledSbcl
  Never download or install SBCL: use the one on PATH, and stop unless its --version is
  exactly the pinned version. With -Check, a different version is reported as missing, as it
  is without this option. Cannot be given with -SbclMsi.

.EXAMPLE
  .\scripts\setup.ps1 -Check
.EXAMPLE
  .\scripts\setup.ps1 -WithoutUv
.EXAMPLE
  .\scripts\setup.ps1 -SbclMsi $HOME\Downloads\sbcl-2.6.11-x86-64-windows-binary.msi
.EXAMPLE
  .\scripts\setup.ps1 -UseInstalledSbcl
.EXAMPLE
  $env:OURANOS_SOURCES_DIR = 'D:\ouranos-sources'; .\scripts\setup.ps1
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\setup.ps1
#>
[CmdletBinding()]
param([switch]$Check, [switch]$CI, [switch]$WithoutUv, [string]$SbclMsi, [switch]$UseInstalledSbcl)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 compatible -- that is what a fresh Windows box has.
$Here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$Root = Split-Path -Parent $Here

function Info($m) { Write-Host "==> $m" -ForegroundColor Blue }
function Note($m) { Write-Host "    $m" -ForegroundColor DarkGray }
function Die($m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 1 }
function Get-Sha256Hex($path) {
  # .NET directly, not Get-FileHash. Windows PowerShell 5.1 started with the PSModulePath of
  # a PowerShell 7 session (a pwsh terminal, or a shell that inherited its environment)
  # cannot find Get-FileHash, because that cmdlet lives in a module 5.1 then fails to load.
  # Measured on Windows 11 with 5.1.26100: Get-Command Get-FileHash is null with the
  # inherited path and found with PSModulePath unset.
  $stream = [IO.File]::OpenRead($path)
  try {
    $bytes = [Security.Cryptography.SHA256]::Create().ComputeHash($stream)
  } finally { $stream.Dispose() }
  return (($bytes | ForEach-Object { $_.ToString("x2") }) -join "")
}

# The two ways of supplying SBCL without a download (#1216), as setup.sh has them. They
# contradict each other, so setup refuses both at once rather than choosing one. A mistake in
# the arguments exits 2, as it does in setup.sh. The MSI's path is made absolute here, because
# msiexec runs in another directory.
function Stop-Usage($m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 2 }
if ($SbclMsi -and $UseInstalledSbcl) {
  Stop-Usage '-SbclMsi and -UseInstalledSbcl contradict each other; give one of them'
}
if ($PSBoundParameters.ContainsKey('SbclMsi') -and -not $SbclMsi) { Stop-Usage '-SbclMsi needs the path of an SBCL MSI' }
if ($SbclMsi) {
  if (-not (Test-Path -LiteralPath $SbclMsi -PathType Leaf)) { Stop-Usage "-SbclMsi: no file at $SbclMsi" }
  $SbclMsi = (Resolve-Path -LiteralPath $SbclMsi).ProviderPath
}

# An offline build (#1469). When OURANOS_SOURCES_DIR names a directory, every file setup would
# download comes from it instead: Get-Url, the one function that downloads, copies the file with
# the URL's last segment as its name. Quicklisp's own downloads go through the hook
# scripts/quicklisp-sources-dir.lisp, and the native build scripts read the same setting. The
# variable is set again to the full path, because those run in other directories.
$SourcesDir = $null
if ($env:OURANOS_SOURCES_DIR) {
  if (-not (Test-Path -LiteralPath $env:OURANOS_SOURCES_DIR -PathType Container)) {
    Die "OURANOS_SOURCES_DIR names $env:OURANOS_SOURCES_DIR, which is not a directory"
  }
  $SourcesDir = (Resolve-Path -LiteralPath $env:OURANOS_SOURCES_DIR).ProviderPath
  $env:OURANOS_SOURCES_DIR = $SourcesDir
}
$Getting = if ($SourcesDir) { 'taking from OURANOS_SOURCES_DIR:' } else { 'downloading' }

# Copy the file called NAME from OURANOS_SOURCES_DIR to OUTFILE, or stop naming it. The caller
# checks the copy against its pin, as it would a download, so the directory's own file is never
# changed or deleted.
function Copy-FromSourcesDir($name, $outFile, $from) {
  $source = Join-Path $SourcesDir $name
  if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
    Die ("OURANOS_SOURCES_DIR is set, so nothing is downloaded, and $name is not in $SourcesDir" +
      $(if ($from) { "`n       It comes from $from" }))
  }
  Copy-Item -LiteralPath $source -Destination $outFile -Force
  Note "$($name): taken from OURANOS_SOURCES_DIR"
}

# --- the pins ---------------------------------------------------------------
$Pins = @{}
Get-Content (Join-Path $Here 'versions.env') | ForEach-Object {
  # [A-Z0-9_]+, not [A-Z_]+: SQLITE_SHA256_X64 has a digit in the KEY, and the old
  # pattern silently skipped such a line rather than failing -- a pin that is quietly
  # absent is worse than one that is wrong.
  if ($_ -match '^\s*([A-Z0-9_]+)\s*=\s*(.+?)\s*$') { $Pins[$matches[1]] = $matches[2] }
}
foreach ($k in 'SBCL_VERSION', 'QUICKLISP_DIST') {
  if (-not $Pins.ContainsKey($k)) { Die "versions.env: $k missing" }
}
$SbclVersion = $Pins['SBCL_VERSION']
$QlDist = $Pins['QUICKLISP_DIST']
$SqliteVersion = $Pins['SQLITE_VERSION']
$SqliteYear = $Pins['SQLITE_YEAR']

# Coalton's commit comes from the repo-root coalton.pin -- the single source of truth for it
# across every machine (docs/coalton-upstream.md). Deliberately NOT duplicated in
# versions.env: two files naming a Coalton commit is the drift this pin exists to prevent.
$CoaltonRef = $null
$pinFile = Join-Path $Root 'coalton.pin'
if (Test-Path $pinFile) {
  foreach ($line in Get-Content $pinFile) {
    if ($line -match '^\s*sha\s+(\S+)') { $CoaltonRef = $matches[1]; break }
  }
}
if (-not $CoaltonRef) { Die "no 'sha' line in $pinFile" }
# The full commit id and its tree id, which check a Coalton extracted from its archive (#1469).
$CoaltonCommit = $null
$CoaltonTree = $null
foreach ($line in Get-Content $pinFile) {
  if (-not $CoaltonCommit -and $line -match '^\s*commit\s+(\S+)') { $CoaltonCommit = $matches[1] }
  if (-not $CoaltonTree -and $line -match '^\s*tree\s+(\S+)') { $CoaltonTree = $matches[1] }
}
# An optional `repo` line lets the pin name a FORK; without it we track upstream. A sha is
# only meaningful relative to a repository, so a machine cloned from upstream and one cloned
# from a fork can disagree about what a given sha even refers to.
$CoaltonRepo = 'https://github.com/coalton-lang/coalton'
if (Test-Path $pinFile) {
  foreach ($line in Get-Content $pinFile) {
    if ($line -match '^\s*repo\s+(\S+)') { $CoaltonRepo = $matches[1]; break }
  }
}

$QlHome = if ($env:QUICKLISP_HOME) { $env:QUICKLISP_HOME } else { Join-Path $HOME 'quicklisp' }
$CoaltonDir = if ($env:COALTON_DIR) { $env:COALTON_DIR } else { Join-Path $HOME 'common-lisp\coalton' }
$Arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x86-64' }
# Windows' own tar (Windows 10 1803 and later), by its full path. Git's tar, when it is first on
# PATH, reads the C: of a Windows path as the name of a remote machine.
$Tar = Join-Path ([Environment]::SystemDirectory) 'tar.exe'

function Get-SbclVersion {
  $cmd = Get-Command sbcl -ErrorAction SilentlyContinue
  if (-not $cmd) { return $null }
  $out = & sbcl --version 2>$null
  if ($out -match 'SBCL\s+(\S+)') { return $matches[1] }
  return $null
}

# --- downloading, with a retry that covers what actually goes wrong ----------
#
# ONE HELPER, because there were two download sites and two different bugs: the MSI
# fetch had a --retry that cannot see the failure it was for, and the Quicklisp fetch
# had no retry at all. Two call sites drifting apart is how one of them keeps being the
# one nobody fixed.
#
# curl.exe rather than Invoke-WebRequest, everywhere: SourceForge answers with an HTML
# interstitial that Invoke-WebRequest happily saves AS the .msi, and msiexec then fails
# with the opaque 1620. curl ships with Windows 10+ and follows mirror redirects.
#
# FOR FILES VERIFIED AGAINST A PIN ONLY. Every caller checks what this fetched against a
# SHA-256 pin before using it: the SBCL MSI, quicklisp.lisp and the SQLite zip against
# versions.env, the prebuilt libuv.dll against libuv-prebuilt.pin.
# That is what makes --ssl-revoke-best-effort below safe, so a download with no pin must not
# go through this function.
function Get-Url {
  param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$OutFile)
  if ($SourcesDir) { Copy-FromSourcesDir ($Url -split '/')[-1] $OutFile $Url; return }
  # --retry-all-errors is the flag that makes --retry cover a mid-transfer close
  # (curl exit 18). Available since curl 7.71; Windows 10+ ships 8.x.
  #
  # --ssl-revoke-best-effort (#275). Windows curl uses Schannel, which by default refuses the
  # connection when it cannot reach the certificate's revocation server, even for a good
  # certificate: a CI runner failed that way with CRYPT_E_REVOCATION_OFFLINE (curl exit 35),
  # and --retry does not retry exit 35. With the flag, curl still refuses a certificate it
  # finds revoked, and goes on only when the revocation check cannot be made. The file is
  # then checked against its pinned SHA-256 whatever the TLS layer did.
  & curl.exe -fsSL --retry 4 --retry-delay 2 --retry-all-errors --ssl-revoke-best-effort -o $OutFile $Url
  if ($LASTEXITCODE -ne 0) {
    # A partial file is worse than none: it fails later, somewhere else, as a corrupt
    # archive rather than as a download that did not finish.
    Remove-Item $OutFile -Force -ErrorAction SilentlyContinue
    Die "downloading $Url failed (curl exit $LASTEXITCODE)"
  }
}

# --- 1. SBCL ----------------------------------------------------------------
function Install-Sbcl {
  # FROM is an MSI the developer already has (-SbclMsi, #1216). Without it the MSI is
  # downloaded. Either way the same checks below decide whether msiexec runs. The difference is
  # what happens to the file: a download is deleted after a failed check or after the install,
  # and the developer's own file is left where it is.
  param([string]$From)
  # Upstream ships Windows binaries as an MSI (x86-64 and arm64 for 2.6.6).
  $msi = "sbcl-$SbclVersion-$Arch-windows-binary.msi"
  if ($From) {
    $tmp = $From
    $what = $From
    $discard = { }
    Info "installing SBCL $SbclVersion ($Arch) from $From; nothing is downloaded"
  } else {
    $url = "https://downloads.sourceforge.net/project/sbcl/sbcl/$SbclVersion/$msi"
    $tmp = Join-Path $env:TEMP $msi
    $what = if ($SourcesDir) { "$msi in $SourcesDir" } else { "what downloaded from $url" }
    $discard = { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    Info "$Getting SBCL $SbclVersion ($Arch) ..."
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
    # curl.exe, not Invoke-WebRequest: SourceForge answers with an HTML interstitial that
    # Invoke-WebRequest happily saves AS the .msi, and msiexec then fails with the utterly
    # opaque 1620 ("package could not be opened"). Observed exactly that on a CI runner.
    # curl ships with Windows 10+ and follows the mirror redirects properly.
    # --retry-all-errors, NOT bare --retry. curl(1) limits --retry to a timeout, an FTP
    # 4xx, or HTTP 408/429/500/502/503/504/522/524. A mid-transfer close is NONE of those,
    # so the flag that was here could not absorb the one failure it was added for: the
    # Linux lane measured `curl: (18) transfer closed with 11526315 bytes remaining to
    # read' on a clean-machine run, after 3m23s, with nothing installed, and proved it both
    # directions against a server that truncates its first two responses (pre-publication issue 198).
    Get-Url -Url $url -OutFile $tmp
  }

  # Verify it really is an MSI before handing it to msiexec: an MSI is an OLE compound
  # file, magic D0 CF 11 E0. Failing here says what went wrong; failing in msiexec does not.
  $bytes = [IO.File]::ReadAllBytes($tmp)
  $isMsi = $bytes.Length -gt 1MB -and $bytes[0] -eq 0xD0 -and $bytes[1] -eq 0xCF -and $bytes[2] -eq 0x11 -and $bytes[3] -eq 0xE0
  if (-not $isMsi) {
    $head = [Text.Encoding]::ASCII.GetString($bytes[0..([Math]::Min(180, $bytes.Length - 1))])
    & $discard
    Die "$what is not an MSI ($($bytes.Length) bytes). First bytes:`n$head"
  }
  # THE CHECK THAT DECIDES (#211). The signature bytes above only say the download is an MSI,
  # which any MSI is. msiexec installs for the whole machine, possibly elevated, so the file
  # must be the one pinned in versions.env before it runs. An architecture with no pin is
  # refused too: installing an unverified MSI is what this check exists to prevent.
  $pinKey = if ($Arch -eq 'arm64') { 'SBCL_SHA256_ARM64_WINDOWS' } else { 'SBCL_SHA256_X86_64_WINDOWS' }
  $want = $Pins[$pinKey]
  if (-not $want) {
    & $discard
    Die "versions.env has no $pinKey, so $msi cannot be verified; refusing to install it"
  }
  $got = Get-Sha256Hex $tmp
  if ($got -ne $want.ToLower()) {
    & $discard
    $which = if ($From) { "$From is not the pinned $msi. It was left where it is." } elseif ($SourcesDir) { "$msi in $SourcesDir is not the pinned one." } else { 'the downloaded file is not the pinned one.' }
    Die ("SBCL installer checksum mismatch for $msi`n" +
      "       expected $($want.ToLower())`n" +
      "       got      $got`n" +
      "       scripts/versions.env is the pin; a mismatch means $which Nothing was installed.")
  }
  Note "sha256 $got matches $pinKey"
  # The MSI installs per machine, which needs administrator rights. msiexec started with
  # /quiet from a shell that is not elevated shows no UAC prompt: it fails with 1603 and
  # installs nothing (#1414). So an elevated shell, which is what a CI runner has, keeps the
  # silent install, and any other shell starts msiexec with -Verb RunAs, which shows the
  # prompt. /passive shows a progress bar and needs no clicks besides the prompt.
  if (Test-Elevated) {
    Info "installing (msiexec, per-machine) ..."
    $p = Start-Process msiexec.exe -ArgumentList '/i', "`"$tmp`"", '/quiet', '/norestart' -Wait -PassThru
  } elseif ($CI) {
    # Nobody is there to answer a UAC prompt, so the job would wait until it timed out.
    Die ("installing SBCL needs administrator rights, and this shell does not have them.`n" +
      "       Run setup from an elevated shell. Nothing was installed.")
  } else {
    Info "installing (msiexec, per-machine) -- Windows will ask for administrator rights ..."
    try {
      $p = Start-Process msiexec.exe -Verb RunAs -ArgumentList '/i', "`"$tmp`"", '/passive', '/norestart' -Wait -PassThru
    } catch {
      # Start-Process throws when the UAC prompt is declined, before msiexec runs.
      Die ("the administrator prompt was declined, so SBCL was not installed.`n" +
        "       Run .\scripts\setup.ps1 again and accept the prompt, or run it from a PowerShell" +
        " started with 'Run as administrator'.")
    }
  }
  if ($p.ExitCode -ne 0) { Die "msiexec exited $($p.ExitCode) installing $msi" }
  & $discard
}

function Test-Elevated {
  # True when this process holds administrator rights (an elevated token), which is what a
  # per-machine MSI needs. Under UAC an administrator's ordinary shell is not elevated.
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Find-SbclHome {
  # SBCL_HOME must point at the directory holding sbcl.core, or `--script` runs and
  # `require` of a contrib fail. Look beside whatever sbcl is on PATH first -- that covers
  # hand-unpacked installs (e.g. C:\bin\sbcl\<version>\) as well as the MSI's location.
  if ($env:SBCL_HOME -and (Test-Path (Join-Path $env:SBCL_HOME 'sbcl.core'))) { return $env:SBCL_HOME }
  $cmd = Get-Command sbcl -ErrorAction SilentlyContinue
  if ($cmd) {
    $dir = Split-Path -Parent $cmd.Source
    foreach ($c in @($dir, (Join-Path $dir 'lib\sbcl'), (Join-Path (Split-Path -Parent $dir) 'lib\sbcl'))) {
      if ($c -and (Test-Path (Join-Path $c 'sbcl.core'))) { return $c }
    }
  }
  foreach ($p in @("$env:ProgramFiles\Steel Bank Common Lisp",
                   "${env:ProgramFiles(x86)}\Steel Bank Common Lisp",
                   "$env:ProgramFiles\sbcl")) {
    if (Test-Path (Join-Path $p 'sbcl.core')) { return $p }
    if (Test-Path $p) {
      $sub = Get-ChildItem $p -Directory -ErrorAction SilentlyContinue |
             Where-Object { Test-Path (Join-Path $_.FullName 'sbcl.core') } | Select-Object -First 1
      if ($sub) { return $sub.FullName }
    }
  }
  return $null
}

function Export-SbclEnv {
  # An MSI updates the MACHINE PATH, but a running process's PATH is a snapshot taken when
  # it started -- so the sbcl we just installed is invisible to THIS process until we merge
  # the machine/user PATH back in by hand. Without this, everything downstream believes SBCL
  # is missing immediately after installing it.
  #
  # This process's PATH goes FIRST, and the machine and user PATH after it. Setup installs SBCL
  # only when this PATH has no sbcl at all, so a fresh install is still found. When an sbcl was
  # found instead, the one setup checked against the pin (with -UseInstalledSbcl, or the "SBCL
  # present" line) stays the one every later step and CI export uses. With the machine and user
  # PATH first, an older SBCL installed for the whole machine took its place (Copilot, #1531).
  $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
  $user = [Environment]::GetEnvironmentVariable('Path', 'User')
  $env:PATH = (@($env:PATH, $machine, $user) | Where-Object { $_ }) -join ';'

  $home_ = Find-SbclHome
  if ($home_) { $env:SBCL_HOME = $home_ }

  # NB: (Get-Command …).Source on a missing command is $null, and Split-Path -Parent $null
  # throws ParameterArgumentValidationErrorNullNotAllowed -- guard rather than chain.
  $cmd = Get-Command sbcl -ErrorAction SilentlyContinue
  $bin = if ($cmd) { Split-Path -Parent $cmd.Source } elseif ($home_) { $home_ } else { $null }

  if ($CI -and $env:GITHUB_ENV -and $home_) { "SBCL_HOME=$home_" | Out-File -Append -Encoding utf8 $env:GITHUB_ENV }
  if ($CI -and $env:GITHUB_PATH -and $bin) { $bin | Out-File -Append -Encoding utf8 $env:GITHUB_PATH }

  if (-not $cmd -and -not $home_) {
    Die ("SBCL was installed but cannot be located afterwards. Searched PATH, the NSIS-style" +
      " registry keys, and the usual Program Files locations. If the MSI installed" +
      " somewhere unusual, set SBCL_HOME and add its directory to PATH by hand.")
  }
}

# --- 2. Quicklisp -----------------------------------------------------------

function Invoke-SbclForm {
  <#
    Evaluate a Lisp FORM by writing it to a temp file and --load-ing it.

    Not --eval, which is a trap here: PowerShell mangles embedded double quotes when
    passing arguments to a native exe, so `--eval '(… :path "C:/Users/x/quicklisp/")'`
    reaches SBCL with the quotes stripped. Its reader then parses C:/Users/... as a
    package-qualified symbol and dies with 'Package "C" does not exist'. A file has no
    argument-quoting layer at all. (No BOM either -- WriteAllText with UTF8Encoding($false).)
  #>
  param([Parameter(Mandatory = $true)][string]$Form, [string]$PreLoad)
  $f = Join-Path $env:TEMP ("ouranos-" + [guid]::NewGuid().ToString('N') + ".lisp")
  [IO.File]::WriteAllText($f, $Form, (New-Object Text.UTF8Encoding($false)))
  try {
    if ($PreLoad) { & sbcl --non-interactive --no-userinit --load $PreLoad --load $f | Out-Null }
    else { & sbcl --non-interactive --no-userinit --load $f | Out-Null }
    return $LASTEXITCODE
  } finally { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}

# The lines SBCL prints to standard output while it loads FORM from a temp file, for the same
# quoting reason as Invoke-SbclForm. -UserInit lets SBCL read the developer's own init files,
# which is what a plain `sbcl` does; without it the run is --no-userinit like every other step.
# Returns $null when sbcl exits non-zero. ErrorActionPreference is Continue here because, under
# the script's 'Stop', Windows PowerShell turns anything sbcl writes to stderr into a
# terminating error even with 2>$null (the same as Resolve-GitCommit, #697).
function Get-SbclFormOutput {
  param([Parameter(Mandatory = $true)][string]$Form, [string]$PreLoad, [switch]$UserInit)
  $ErrorActionPreference = 'Continue'
  $f = Join-Path $env:TEMP ("ouranos-" + [guid]::NewGuid().ToString('N') + ".lisp")
  [IO.File]::WriteAllText($f, $Form, (New-Object Text.UTF8Encoding($false)))
  try {
    $sbclArgs = @('--non-interactive')
    if (-not $UserInit) { $sbclArgs += '--no-userinit' }
    if ($PreLoad) { $sbclArgs += @('--load', $PreLoad) }
    $sbclArgs += @('--load', $f)
    $out = & sbcl @sbclArgs 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return @($out | ForEach-Object { [string]$_ })
  } finally { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}

# Whether a plain `sbcl`, which reads the developer's own init files, starts with Quicklisp
# loaded. This asks SBCL rather than searching the init file for a line, because an init file
# can load Quicklisp in more than one way (#1213).
function Test-PlainSbclHasQuicklisp {
  if (-not (Get-Command sbcl -ErrorAction SilentlyContinue)) { return $false }
  $out = Get-SbclFormOutput -UserInit -Form '(format t "~&QL-LOADED ~A~%" (if (find-package "QL") "yes" "no"))'
  return [bool]($out | Where-Object { $_ -eq 'QL-LOADED yes' })
}

# The manual fix, printed by the step below when it fails and by -Check.
function Write-QuicklispInitFix {
  $setup = ($QlHome -replace '\\', '/') + '/setup.lisp'
  Write-Host "       fix: in sbcl, run (load `"$setup`")" -ForegroundColor DarkGray
  Write-Host '            then (ql:add-to-init-file) and press Enter' -ForegroundColor DarkGray
}

# Add Quicklisp's loader to the SBCL init file (.sbclrc in the home directory SBCL uses), so
# that a plain `sbcl` has the QL package. Before #1217 this script never did, and nothing
# reported it: every step here and the bootstrap load setup.lisp explicitly, and -Check only
# looked for the Quicklisp directory. setup.sh has done this since #1213.
#
# It runs only when this script installed Quicklisp itself, and not with -CI, where nothing
# reads the init file. When Quicklisp was already installed, setup does not touch the init file
# (scripts/verify-tree.lisp also treats it as the developer's file). A fresh install can still
# meet an init file the developer wrote: if it already makes a plain sbcl load Quicklisp,
# nothing is added; otherwise Quicklisp's block is appended to it.
#
# A failure here only warns. The init file is a convenience for the REPL and the build does
# not read it, so a read-only init file must not stop the Quicklisp dist and Coalton from
# installing; -Check reports the missing loader on every later run. ql:add-to-init-file waits
# for Enter before it writes, and ql-util:without-prompting answers that.
function Register-QuicklispInInitFile {
  if ($CI) { return }
  if (Test-PlainSbclHasQuicklisp) {
    Note 'the SBCL init file already loads Quicklisp; left unchanged'
    return
  }
  $out = Get-SbclFormOutput -PreLoad (Join-Path $QlHome 'setup.lisp') `
    -Form '(ql-util:without-prompting (format t "~&INIT-FILE ~A~%" (ql:add-to-init-file)))'
  $line = $out | Where-Object { $_ -like 'INIT-FILE *' } | Select-Object -First 1
  if ($line) {
    Note "added Quicklisp to $($line.Substring('INIT-FILE '.Length)), so a plain sbcl loads it"
  }
  else {
    Write-Host '    WARNING: could not add Quicklisp to the SBCL init file; the build does not need it, a plain sbcl REPL does' -ForegroundColor Yellow
    Write-QuicklispInitFix
  }
}

# Stop unless FILE, a copy of the file called NAME, has the SHA-256 WANT, which comes from SOURCE.
function Assert-Sha256($file, $want, $name, $source) {
  if (-not $want) { Die "$source gives no SHA-256 for $name, so it cannot be checked; refusing to use it" }
  $got = Get-Sha256Hex $file
  if ($got -ne $want.ToLower()) {
    Die ("$name checksum mismatch`n" +
      "       expected $($want.ToLower())   ($source)`n" +
      "       got      $got`n" +
      "       It was not used.")
  }
}

# Quicklisp without its installer, which downloads the client (#1469), as setup.sh does it.
# quicklisp.lisp unpacks quicklisp.tar into the Quicklisp directory and puts setup.lisp, asdf.lisp
# and client-info.sexp beside it; this does the same from OURANOS_SOURCES_DIR. client-info.sexp is
# checked against its pin, and the other three files against the SHA-256 it gives for each.
# Creating dists\ stops setup.lisp from installing the newest dist the first time it loads;
# Set-QlDist installs the pinned one.
function Install-QuicklispOffline {
  Info "installing Quicklisp client $($Pins['QUICKLISP_CLIENT_VERSION']) from OURANOS_SOURCES_DIR -> $QlHome"
  $stage = Join-Path $env:TEMP ('ouranos-quicklisp-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $stage | Out-Null
  try {
    $info = Join-Path $stage 'client-info.sexp'
    Copy-FromSourcesDir 'client-info.sexp' $info
    Assert-Sha256 $info $Pins['QUICKLISP_CLIENT_INFO_SHA256'] 'client-info.sexp' 'scripts/versions.env'
    $form = '(let ((info (with-open-file (in "' + ($info -replace '\\', '/') + '") (let ((*read-eval* nil)) (read in))))) ' +
      '(dolist (key (quote (:client-tar :setup :asdf))) (let* ((part (getf info key)) (url (getf part :url))) ' +
      '(format t "~&CLIENT-FILE ~A ~A~%" (subseq url (1+ (position #\/ url :from-end t))) (getf part :sha256)))))'
    $files = @(Get-SbclFormOutput -Form $form | Where-Object { $_ -match '^CLIENT-FILE \S+ \S+$' })
    if ($files.Count -ne 3) { Die "could not read the three file names and SHA-256s from Quicklisp's client-info.sexp" }
    foreach ($line in $files) {
      $null, $name, $sha = $line -split ' '
      Copy-FromSourcesDir $name (Join-Path $stage $name)
      Assert-Sha256 (Join-Path $stage $name) $sha $name 'client-info.sexp'
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $QlHome 'dists') | Out-Null
    & $Tar -xf (Join-Path $stage 'quicklisp.tar') -C $QlHome
    if ($LASTEXITCODE -ne 0) { Die "unpacking quicklisp.tar failed (tar exit $LASTEXITCODE)" }
    foreach ($name in 'setup.lisp', 'asdf.lisp', 'client-info.sexp') { Copy-Item (Join-Path $stage $name) $QlHome -Force }
  } finally { Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue }
  Install-QuicklispHook
  Register-QuicklispInInitFile
}

# Put scripts/quicklisp-sources-dir.lisp into Quicklisp's local-init\, which every process that
# loads Quicklisp loads. While OURANOS_SOURCES_DIR is set it gives Quicklisp each file from there
# and checks each release archive against releases.txt. While it is unset, Quicklisp downloads as
# before.
function Install-QuicklispHook {
  $dir = Join-Path $QlHome 'local-init'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  Copy-Item (Join-Path $Here 'quicklisp-sources-dir.lisp') (Join-Path $dir 'ouranos-sources-dir.lisp') -Force
  Note "Quicklisp takes its downloads from OURANOS_SOURCES_DIR ($dir\ouranos-sources-dir.lisp)"
}

# Check the pinned dist's three index files in OURANOS_SOURCES_DIR before Quicklisp reads them.
function Assert-QuicklispIndexFiles {
  foreach ($pair in @(@('distinfo.txt', 'QUICKLISP_DISTINFO_SHA256'), @('releases.txt', 'QUICKLISP_RELEASES_SHA256'),
                      @('systems.txt', 'QUICKLISP_SYSTEMS_SHA256'))) {
    $copy = Join-Path $env:TEMP ('ouranos-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
      Copy-FromSourcesDir $pair[0] $copy
      Assert-Sha256 $copy $Pins[$pair[1]] $pair[0] "$($pair[1]) in scripts/versions.env"
    } finally { Remove-Item $copy -Force -ErrorAction SilentlyContinue }
  }
}

function Install-Quicklisp {
  if ($SourcesDir) { Install-QuicklispOffline; return }
  Info "installing Quicklisp -> $QlHome"
  $tmp = Join-Path $env:TEMP 'quicklisp.lisp'
  # Was Invoke-WebRequest with NO retry of any kind -- a second hole, and a worse one:
  # the MSI download at least tried. One transient here fails the whole setup.
  Get-Url -Url 'https://beta.quicklisp.org/quicklisp.lisp' -OutFile $tmp
  # Verified before SBCL loads it (#211), against the pin setup.sh uses too. The URL is not
  # versioned, so a new Quicklisp installer stops setup here until the pin is updated after
  # checking its signature, as versions.env describes.
  $want = $Pins['QUICKLISP_LISP_SHA256']
  if (-not $want) {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    Die 'versions.env has no QUICKLISP_LISP_SHA256, so quicklisp.lisp cannot be verified; refusing to load it'
  }
  $got = Get-Sha256Hex $tmp
  if ($got -ne $want.ToLower()) {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    Die ("quicklisp.lisp checksum mismatch`n" +
      "       expected $($want.ToLower())`n" +
      "       got      $got`n" +
      "       scripts/versions.env is the pin; a mismatch means the downloaded file is not the pinned one. Nothing was loaded.")
  }
  Note "sha256 $got matches QUICKLISP_LISP_SHA256"
  # Forward slashes: backslash is the Lisp reader's escape character inside a string.
  $path = ($QlHome -replace '\\', '/') + '/'
  $rc = Invoke-SbclForm -PreLoad $tmp -Form "(quicklisp-quickstart:install :path `"$path`")"
  if ($rc -ne 0) { Die "Quicklisp install failed (sbcl exit $rc)" }
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  Register-QuicklispInInitFile
}

function Get-QlDist {
  $d = Join-Path $QlHome 'dists\quicklisp\distinfo.txt'
  if (-not (Test-Path $d)) { return $null }
  foreach ($line in Get-Content $d) { if ($line -match '^version:\s*(\S+)') { return $matches[1] } }
  return $null
}

function Set-QlDist {
  $current = Get-QlDist
  if ($current -eq $QlDist) { Note "Quicklisp dist $current (pinned)"; return }
  Info "pinning Quicklisp dist $current -> $QlDist"
  if ($SourcesDir) { Assert-QuicklispIndexFiles }
  $setup = Join-Path $QlHome 'setup.lisp'
  $rc = Invoke-SbclForm -PreLoad $setup `
    -Form "(ql-dist:install-dist `"http://beta.quicklisp.org/dist/quicklisp/$QlDist/distinfo.txt`" :replace t :prompt nil)"
  if ($rc -ne 0) { Die "pinning the Quicklisp dist failed (sbcl exit $rc)" }
}

# --- 3. Coalton -------------------------------------------------------------
# The commit REV names in the checkout at DIR, or $null when git cannot resolve it. A pin that
# the checkout has not fetched yet is the ordinary case on an upgrade, and it must reach the
# fetch below. Under the script's ErrorActionPreference 'Stop', Windows PowerShell turns git's
# "unknown revision" on stderr into a terminating error even with 2>$null, so the setup stopped
# before the fetch (#697, a CI runner whose cached checkout predates the pin).
function Resolve-GitCommit($dir, $rev) {
  $ErrorActionPreference = 'Continue'
  $out = (& git -C $dir rev-parse --verify --quiet "$rev^{commit}" 2>$null)
  if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
  return ([string]$out).Trim()
}

# The git tree id of the files in DIR, a Coalton with no git history, or '' when it cannot be
# computed. coalton.pin's `executable` lines say which files are executable (scripts/tree-id.ps1).
# Run as its own process: the script ends with `exit', and its messages go to stderr.
function Get-CoaltonTree($dir) {
  $ErrorActionPreference = 'Continue'
  $exe = (Get-Process -Id $PID).Path
  $out = & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Here 'tree-id.ps1') -Dir $dir -Pin $pinFile
  if ($LASTEXITCODE -ne 0 -or -not $out) { return '' }
  return ([string]($out | Select-Object -Last 1)).Trim()
}

# Offline, Coalton comes from GitHub's archive of the pinned commit, not from a git clone, as in
# setup.sh (#1462). It is extracted beside $CoaltonDir and accepted only if its files hash to
# coalton.pin's tree id, so a file of the right name with other contents is refused.
function Install-CoaltonOffline {
  if (-not $CoaltonCommit -or -not $CoaltonTree) {
    Die "coalton.pin has no 'commit' or no 'tree' line, which an offline build needs to check Coalton's archive"
  }
  if (Test-Path -LiteralPath $CoaltonDir) {
    $have = Get-CoaltonTree $CoaltonDir
    if ($have -eq $CoaltonTree) { Note "Coalton already at the pinned $CoaltonRef (tree $CoaltonTree)"; return }
    Die ("$CoaltonDir exists and is not the pinned Coalton $CoaltonRef`n" +
      "       its files hash to $(if ($have) { $have } else { 'nothing' }), and the pin's tree is $CoaltonTree`n" +
      "       Offline, setup does not replace it. Move it aside and run setup again.")
  }
  $name = "coalton-$CoaltonCommit.tar.gz"
  $unpack = "$CoaltonDir.partial"
  if (Test-Path -LiteralPath $unpack) { Remove-Item -LiteralPath $unpack -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $unpack | Out-Null
  try {
    $archive = Join-Path $unpack $name
    Copy-FromSourcesDir $name $archive "$CoaltonRepo/archive/$CoaltonCommit.tar.gz"
    & $Tar -xzf $archive -C $unpack
    if ($LASTEXITCODE -ne 0) { Die "$name in $SourcesDir does not extract (tar exit $LASTEXITCODE)" }
    $top = Join-Path $unpack "coalton-$CoaltonCommit"
    if (-not (Test-Path -LiteralPath $top)) { Die "$name in $SourcesDir does not hold the directory coalton-$CoaltonCommit" }
    $have = Get-CoaltonTree $top
    if ($have -ne $CoaltonTree) {
      Die ("the files in $name hash to the tree $(if ($have) { $have } else { '(not computed)' }), and coalton.pin's tree is $CoaltonTree`n" +
        "       So it is not Coalton at $CoaltonRef. It was not used.")
    }
    Move-Item -LiteralPath $top -Destination $CoaltonDir
  } finally { Remove-Item -LiteralPath $unpack -Recurse -Force -ErrorAction SilentlyContinue }
  Note "Coalton $($CoaltonRef): the archive's files hash to the pinned tree $CoaltonTree"
}

function Install-Coalton {
  # A checkout already at the pin needs nothing, offline or not; the branch below reads it.
  if ($SourcesDir -and -not (Test-Path (Join-Path $CoaltonDir '.git'))) { Install-CoaltonOffline; return }
  if (Test-Path (Join-Path $CoaltonDir '.git')) {
    # coalton.pin carries a SHORT sha, so compare RESOLVED commit ids -- a string compare
    # against HEAD's full sha never matches and would re-checkout on every run.
    $current = Resolve-GitCommit $CoaltonDir 'HEAD'
    $want = Resolve-GitCommit $CoaltonDir $CoaltonRef
    if ($want -and $current -eq $want) { Note "Coalton already at the pinned $CoaltonRef"; return }
    if ($SourcesDir) {
      Die ("the Coalton checkout at $CoaltonDir is not at the pinned $CoaltonRef, and OURANOS_SOURCES_DIR is set, so nothing is fetched.`n" +
        "       Move it aside and run setup again; setup then extracts Coalton from its archive.")
    }
    Info "fetching Coalton -> $CoaltonRef"
    & git -C $CoaltonDir fetch --quiet origin
  } else {
    Info "cloning Coalton from $CoaltonRepo -> $CoaltonDir"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $CoaltonDir) | Out-Null
    & git clone --quiet $CoaltonRepo $CoaltonDir
  }
  # A checkout tracking a different remote than the pin declares will fetch shas that do not
  # exist there -- or, worse, different commits sharing a short prefix.
  $origin = (& git -C $CoaltonDir remote get-url origin 2>$null)
  if ($origin -and $origin.Trim() -ne $CoaltonRepo) {
    Note "WARNING: $CoaltonDir tracks $($origin.Trim()) but coalton.pin declares $CoaltonRepo"
  }
  & git -C $CoaltonDir checkout --quiet $CoaltonRef
  if ($LASTEXITCODE -ne 0) { Die "commit $CoaltonRef not found in $CoaltonDir (wrong remote, or the fetch failed)" }
}

# Install the Quicklisp releases Coalton's compiler depends on, before anything loads Coalton.
# Coalton is a git checkout, not a dist system, so Quicklisp finds its dependencies one
# MISSING-DEPENDENCY error at a time while ASDF reads coalton.asd, and SBCL prints "While
# evaluating the form starting at line 23 ... compilation unit aborted" for each one (#8).
# Harmless, but it looks exactly like a real error. The list is read from
# coalton-compiler.asd, so it follows the Coalton pin. The same step is in setup.sh.
function Install-CoaltonDeps {
  $asd = (Join-Path $CoaltonDir 'coalton-compiler.asd') -replace '\\', '/'
  $setup = Join-Path $QlHome 'setup.lisp'
  $rc = Invoke-SbclForm -PreLoad $setup `
    -Form "(progn (asdf:load-asd `"$asd`") (ql:quickload (asdf:system-depends-on (asdf:find-system `"coalton-compiler`")) :silent t))"
  if ($rc -ne 0) {
    Die ("installing the Quicklisp releases Coalton depends on failed (sbcl exit $rc)" +
      $(if ($SourcesDir) { "`n       SBCL's message above says why; for a file missing from $SourcesDir it names the file." }))
  }
  Note "Coalton's Quicklisp dependencies are installed"
}

# --- 4. SQLite (pre-publication issue 229) --------------------------------------------------------
#
# mnemosyne's DEFAULT backend, and until this existed `setup.ps1` never mentioned it. On a
# machine provisioned exactly as documented, `setup.ps1` exited 0, `bootstrap.lisp` exited
# 0, and mnemosyne could not load:
#
#   PATH = SBCL + System32 only   ->  Unable to load any of the alternatives:
#                                        ((:DEFAULT "libsqlite3") (:DEFAULT "sqlite3"))
#
# and the suite did not report failures -- it did not RUN. Exit 3, no checks at all.
#
# THE MACHINE THAT REPORTED IT GREEN WAS BEING CARRIED BY SOFTWARE NOBODY INSTALLED FOR
# THIS. The working `sqlite3.dll` came from Embarcadero RAD Studio, the AWS CLI, and a
# stray `C:\bin`. That is the "green on one machine" class in its purest form: the CHECK
# was honest -- it ran, it compiled, it reported 36 real checks against a real backend --
# and the dishonesty was one layer below anything the gate can see.
#
# WINDOWS SHIPS SQLITE ALREADY, AS `winsqlite3.dll`, AND IT WORKS. Measured: copy it in
# under the name cl-sqlite looks for and mnemosyne's entire suite passes -- 360 checks,
# `BACKEND-CHECKS sqlite 36`. It is not used here for two reasons and both matter. It is an
# OS component Microsoft documents as not for third-party use, and a COPY of it is frozen:
# Windows Update would patch System32 and leave our duplicate behind, which is a poor thing
# to do to the library holding a user's data. A pinned upstream build is stale in the same
# way, but visibly, in versions.env, where bumping it is a decision somebody makes.
function Get-SqliteUrl {
  # Upstream encodes the version in the filename as MMmmppXX -- 3.54.1 becomes 3540100.
  # Derived rather than pinned separately, because two places naming one version is the
  # drift every pin in this file exists to prevent.
  $parts = $SqliteVersion -split '\.'
  while ($parts.Count -lt 3) { $parts += '0' }
  $enc = '{0}{1:00}{2:00}00' -f [int]$parts[0], [int]$parts[1], [int]$parts[2]
  $a = if ($Arch -eq 'arm64') { 'arm64' } else { 'x64' }
  return "https://sqlite.org/$SqliteYear/sqlite-dll-win-$a-$enc.zip"
}

function Get-SqliteSha {
  if ($Arch -eq 'arm64') { return $Pins['SQLITE_SHA256_ARM64'] }
  return $Pins['SQLITE_SHA256_X64']
}

function Get-PeMachine($path) {
  # The Machine field of a PE file's COFF header, read from the file rather than guessed from
  # its name or directory: 0x014c is x86, 0x8664 is x64, 0xAA64 is ARM64. $null if PATH is not
  # a PE file. The DOS header's e_lfanew (offset 0x3C) points at the 'PE\0\0' signature, and
  # the Machine field is the two bytes after it.
  try {
    $fs = [IO.File]::OpenRead($path)
    try {
      $br = New-Object IO.BinaryReader($fs)
      if ($fs.Length -lt 0x40) { return $null }
      $fs.Position = 0x3C
      $pe = $br.ReadInt32()
      if ($pe -lt 0 -or $pe + 6 -gt $fs.Length) { return $null }
      $fs.Position = $pe
      if ($br.ReadUInt32() -ne 0x00004550) { return $null }     # 'PE\0\0'
      return [int]$br.ReadUInt16()
    } finally { $fs.Dispose() }
  } catch { return $null }
}

function Get-PeMachineName($machine) {
  switch ($machine) {
    0x014c { 'x86 (32-bit)' }
    0x8664 { 'x64' }
    0xAA64 { 'ARM64' }
    default { if ($null -eq $machine) { 'not a PE file' } else { '0x{0:X4}' -f $machine } }
  }
}

# The SQLite DLL files the search passed over because SBCL cannot load them (#201). Filled by
# Find-SqliteDll, reported by the check.
$script:SkippedSqlite = @()

# The names cl-sqlite asks for, in the order it asks. Its library definition in
# cl-sqlite-20190813-git's sqlite-ffi.lisp is
#   (t (:or (:default "libsqlite3") (:default "sqlite3")))
# so CFFI tries libsqlite3.dll first, and tries sqlite3.dll only when no libsqlite3.dll can
# be loaded from anywhere on the search path (#239).
$SqliteDllNames = @('libsqlite3.dll', 'sqlite3.dll')

function Find-SqliteDll {
  # WHERE THE LOADER WOULD ACTUALLY FIND ONE, searching the way CFFI and Windows do: NAME
  # FIRST. CFFI hands LoadLibrary one bare name, and Windows looks for that name through its
  # whole search order before CFFI tries the next name. The search order, with
  # SafeDllSearchMode on (the default): the executable's directory (sbcl.exe, for everything
  # this tree runs), System32, the 16-bit System directory, the Windows directory, the
  # current directory, then PATH.
  #
  # The loop used to run the other way, directory first and both names in each, so it found
  # sqlite3.dll beside sbcl.exe and reported it, while cl-sqlite loaded a libsqlite3.dll from
  # PHP further down PATH (#239). A file in the executable's directory wins only for the name
  # being searched for.
  #
  # Windows ships winsqlite3.dll in System32 under a name cl-sqlite never asks for, so that
  # copy is invisible here on purpose -- this reports what the LOADER sees, not what exists.
  #
  # A DLL BUILT FOR ANOTHER ARCHITECTURE IS SKIPPED, as the loader skips it (#201). On a
  # machine with Embarcadero Delphi, the first sqlite3.dll on PATH is Delphi's 32-bit copy; a
  # 64-bit SBCL cannot load it, and Windows goes on to the next one on PATH, which on that
  # machine is Delphi's 64-bit copy. Measured: SBCL loaded ...\Studio\37.0\bin64\sqlite3.dll
  # (3.45.3) while this function, before this change, reported ...\Studio\37.0\bin\sqlite3.dll.
  # The architecture wanted is sbcl.exe's own, read from its header, because an x64 SBCL can
  # run on an ARM64 machine and would load x64 DLLs there.
  $script:SkippedSqlite = @()
  $dirs = @()
  $cmd = Get-Command sbcl -ErrorAction SilentlyContinue
  $want = $null
  if ($cmd) {
    $dirs += (Split-Path -Parent $cmd.Source)
    $want = Get-PeMachine $cmd.Source
  }
  $dirs += [Environment]::SystemDirectory
  $dirs += (Join-Path $env:WINDIR 'System')
  $dirs += $env:WINDIR
  $dirs += (Get-Location).ProviderPath
  $dirs += ($env:PATH -split ';' | Where-Object { $_ })
  foreach ($n in $SqliteDllNames) {
    foreach ($d in $dirs) {
      try { $p = Join-Path $d $n } catch { continue }
      if (Test-Path -LiteralPath $p -ErrorAction SilentlyContinue) {
        $m = Get-PeMachine $p
        if ($want -and $m -ne $want) {
          $script:SkippedSqlite += [pscustomobject]@{ Path = $p; Machine = $m }
          continue
        }
        return $p
      }
    }
  }
  return $null
}

# Where Install-Sqlite puts the pinned DLL when it cannot write beside sbcl.exe (a per-machine
# SBCL under Program Files, run without elevation). One definition, because -Check and
# verify-clean-machine.ps1 have to recognise this directory as provisioned: -Check looked only
# beside sbcl.exe and reported a machine provisioned here as "NOT provisioned" (#267).
function Get-SqliteFallbackDir { Join-Path $env:LOCALAPPDATA 'Ouranos\lib' }

function Install-Sqlite {
  $cmd = Get-Command sbcl -ErrorAction SilentlyContinue
  if (-not $cmd) { Note 'no sbcl on PATH yet -- skipping sqlite'; return }
  $sbclDir = Split-Path -Parent $cmd.Source

  # BESIDE sbcl.exe, because the executable's own directory is the FIRST place Windows
  # searches for a name. That makes the copy this script provisions win over whatever else a
  # developer's machine carries, but only under the name cl-sqlite tries first: Windows
  # searches every directory for libsqlite3.dll before cl-sqlite asks for sqlite3.dll, so a
  # sqlite3.dll here loses to a libsqlite3.dll anywhere on PATH. The CI runner's PHP install
  # carries one, and it was what the Windows leg tested against (#239). So the pinned DLL is
  # installed under both names. libsqlite3.dll is the one that loads; sqlite3.dll is kept so
  # that nothing written against the earlier layout finds it gone.
  #
  # That determinism is the point: "two machines stand up the same toolchain" is not true if
  # the answer depends on whether Delphi or PHP is installed.
  $targets = @($SqliteDllNames | ForEach-Object { Join-Path $sbclDir $_ })
  # Every name is tested, not only the old one, so a machine provisioned before #239 (which
  # has sqlite3.dll and nothing else) gets libsqlite3.dll on the next run.
  if (-not ($targets | Where-Object { -not (Test-Path -LiteralPath $_) })) {
    Note "$($SqliteDllNames -join ' and ') present beside sbcl.exe"
    return
  }

  $url = Get-SqliteUrl
  $want = Get-SqliteSha
  if (-not $want) { Die "versions.env: no SQLITE_SHA256 for $Arch" }
  $zip = Join-Path $env:TEMP "sqlite-dll-$SqliteVersion-$Arch.zip"
  Info "$Getting SQLite $SqliteVersion ($Arch) ..."
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
  # Through Get-Url (#275). This was a separate curl.exe call without --retry-all-errors
  # or --ssl-revoke-best-effort, and it is the download that failed on the runner.
  Get-Url -Url $url -OutFile $zip

  $got = Get-Sha256Hex $zip
  if ($got -ne $want.ToLower()) {
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    Die "sqlite checksum mismatch for $url`n  expected $want`n  got      $got"
  }

  $stage = Join-Path $env:TEMP "sqlite-dll-$SqliteVersion-$Arch"
  if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
  # Expand-Archive exists in Windows PowerShell 5.1, which is what a fresh box has.
  Expand-Archive -Path $zip -DestinationPath $stage -Force
  $dll = Join-Path $stage 'sqlite3.dll'
  if (-not (Test-Path $dll)) { Die "$url did not contain sqlite3.dll" }

  try {
    foreach ($t in $targets) {
      Copy-Item $dll $t -Force
      Note "sqlite3.dll -> $t"
    }
  } catch {
    # A per-machine SBCL under Program Files is not writable without elevation. Fall back
    # rather than demanding admin -- but say so, because a PATH entry is LATER in the
    # search order than the machine PATH, so another sqlite3.dll can still win.
    $lib = Get-SqliteFallbackDir
    New-Item -ItemType Directory -Force -Path $lib | Out-Null
    foreach ($n in $SqliteDllNames) { Copy-Item $dll (Join-Path $lib $n) -Force }
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (($userPath -split ';') -notcontains $lib) {
      [Environment]::SetEnvironmentVariable('Path', (@($lib, $userPath) | Where-Object { $_ }) -join ';', 'User')
      Note "added $lib to your user PATH"
    }
    $env:PATH = "$lib;$env:PATH"
    Write-Host "    WARN could not write beside sbcl.exe ($sbclDir) -- installed to $lib instead." -ForegroundColor Yellow
    Write-Host "         Another libsqlite3.dll earlier on PATH would still win; run -Check to see which one does." -ForegroundColor DarkGray
  }
  Remove-Item $zip -Force -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
}

# --- 5. MSVC (required for libuv, never installed) -----------------------------
# scripts/build-libuv.lisp compiles libuv with it. Kept in sync with find-msvc in
# scripts/msvc.lisp: OURANOS_MSVC_PATH first, then the same vswhere path and query. Without
# the override here, setup refused on a machine where build-libuv.lisp would have found MSVC.
function Find-Msvc {
  if ($env:OURANOS_MSVC_PATH) {
    $p = $env:OURANOS_MSVC_PATH.Trim().Trim('"')
    if ($p -and (Test-Path (Join-Path $p 'VC\Auxiliary\Build\vcvarsall.bat'))) {
      return [pscustomobject]@{ Path = $p; Name = "OURANOS_MSVC_PATH ($p)" }
    }
    # build-libuv.lisp refuses such a path rather than falling back, so this does too.
    return $null
  }
  $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
  if (-not (Test-Path $vswhere)) { return $null }
  # -products * is load-bearing: without it vswhere ignores Build Tools installs and
  # answers only for Community/Professional/Enterprise -- so the leanest machine, the one
  # carrying exactly what we ask people to install, would report "no compiler".
  # -requires pins it to the C++ tools: a VS carrying only the .NET workload cannot build.
  $path = & $vswhere -latest -products * `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
    -property installationPath 2>$null
  if (-not $path) { return $null }
  $path = ($path | Select-Object -First 1).Trim()
  if (-not (Test-Path (Join-Path $path 'VC\Auxiliary\Build\vcvarsall.bat'))) { return $null }
  $name = & $vswhere -latest -products * `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
    -property displayName 2>$null
  return [pscustomobject]@{ Path = $path; Name = ($name | Select-Object -First 1) }
}

$MsvcInstallHint = 'winget install --id Microsoft.VisualStudio.2022.BuildTools --override "--quiet --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"'

# What to print when MSVC is missing: what to install, the command to run next, and how to
# set up without libuv. One copy, for the -Check report and for the refusal before installing.
function Write-MsvcMissing {
  Write-Host '  MISSING MSVC C++ Build Tools (setup builds libuv with them; hyperion/server-uv, the default HTTP server, runs on libuv)' -ForegroundColor Red
  Write-Host "       fix: $MsvcInstallHint" -ForegroundColor DarkGray
  Write-Host '            then run .\scripts\setup.ps1 again' -ForegroundColor DarkGray
  Write-Host '            or, to set up without libuv: .\scripts\setup.ps1 -WithoutUv' -ForegroundColor DarkGray
}

# --- 6. libuv (#504) -----------------------------------------------------------
# The file scripts/build-libuv.lisp writes on Windows, and the release its BUILT-FROM stamp
# names. build-libuv.lisp rebuilds when the stamp does not name libuv.pin's release (#977).
$LibuvVendor = [IO.Path]::Combine($Root, 'vendor', 'libuv')
$LibuvDll = [IO.Path]::Combine($LibuvVendor, 'lib', 'libuv.dll')
function Get-PinVersion($file) {
  if (-not (Test-Path $file)) { return $null }
  foreach ($line in Get-Content $file) { if ($line -match '^\s*version\s+(\S+)') { return $matches[1] } }
  return $null
}

# A pin file's `name value' lines as a hashtable, first occurrence of each name; blank lines and
# # comments skipped. $null when the file does not exist.
function Get-PinFields($file) {
  if (-not (Test-Path -LiteralPath $file)) { return $null }
  $fields = @{}
  foreach ($line in Get-Content -LiteralPath $file) {
    if ($line -match '^\s*#' -or $line -notmatch '^\s*(\S+)\s+(\S+)') { continue }
    if (-not $fields.ContainsKey($matches[1])) { $fields[$matches[1]] = $matches[2] }
  }
  return $fields
}

# --- 6a. the prebuilt libuv.dll, for a machine without MSVC (#1247) -----------------
# libuv-prebuilt.pin names, per architecture, the URL and SHA-256 of a libuv.dll built by
# .github/workflows/libuv-prebuilt.yml from libuv.pin's release. This returns what it says for
# ARCH (x64 or arm64): Status 'Pinned' with the URL, the DLL's SHA-256, the version and
# libuv.pin's tarball SHA-256 (which the stamp records); or Status 'NotPinned' with a Reason that
# says why there is nothing to download.
function Get-LibuvPrebuilt {
  param([Parameter(Mandatory)][string]$PinFile, [Parameter(Mandatory)][string]$LibuvPinFile,
        [Parameter(Mandatory)][ValidateSet('x64', 'arm64')][string]$Arch)
  function NotPinned($why) { [pscustomobject]@{ Status = 'NotPinned'; Reason = $why; Arch = $Arch } }
  $pin = Get-PinFields $PinFile
  if ($null -eq $pin) { return NotPinned "$(Split-Path -Leaf $PinFile) does not exist" }
  $source = Get-PinFields $LibuvPinFile
  if ($null -eq $source -or -not $source['version'] -or -not $source['sha256']) {
    return NotPinned "$(Split-Path -Leaf $LibuvPinFile) does not name a version and a sha256"
  }
  if ($pin['version'] -ne $source['version']) {
    return NotPinned ("libuv-prebuilt.pin names libuv $($pin['version']) and libuv.pin names " +
      "$($source['version']), so the pinned DLL is not a build of the pinned release")
  }
  $url = $pin["$Arch-url"]
  $sha = $pin["$Arch-sha256"]
  if (-not $sha -or $sha -notmatch '^[0-9a-fA-F]{64}$') {
    return NotPinned ("libuv-prebuilt.pin has no DLL pinned for windows-$Arch yet " +
      "(its $Arch-sha256 line is '$sha'; a DLL is pinned once the maintainer publishes one)")
  }
  if (-not $url) { return NotPinned "libuv-prebuilt.pin has a $Arch-sha256 line and no $Arch-url line" }
  return [pscustomobject]@{
    Status = 'Pinned'; Arch = $Arch; Version = $pin['version']; Url = $url
    Sha256 = $sha.ToLower(); SourceSha256 = $source['sha256'].ToLower()
  }
}

# The first two lines of vendor\libuv\BUILT-FROM for a library of VERSION built from the tarball
# whose SHA-256 is SOURCESHA, exactly as scripts/built-from.lisp writes them (LF). A stamp that
# begins with them is current; lines after them only record where the library came from.
function Get-LibuvStampHead($version, $sourceSha) { "version $version`nsha256 $($sourceSha.ToLower())`n" }

function Test-LibuvStampCurrent($vendor, $version, $sourceSha) {
  $stamp = Join-Path $vendor 'BUILT-FROM'
  if (-not (Test-Path -LiteralPath $stamp)) { return $false }
  $text = [IO.File]::ReadAllText($stamp)
  return $text.StartsWith((Get-LibuvStampHead $version $sourceSha), [StringComparison]::Ordinal)
}

# Download the DLL PREBUILT describes (from Get-LibuvPrebuilt), check it, and install it as
# VENDOR\lib\libuv.dll with VENDOR\BUILT-FROM, the layout scripts/build-libuv.lisp produces, so
# aion/uv, -Check and the bundler find it where they find a build. Nothing is replaced until the
# download has passed both checks; a file that fails one is deleted.
function Install-LibuvPrebuilt {
  param([Parameter(Mandatory)]$Prebuilt, [Parameter(Mandatory)][string]$Vendor)
  $lib = Join-Path $Vendor 'lib'
  $dll = Join-Path $lib 'libuv.dll'
  $stamp = Join-Path $Vendor 'BUILT-FROM'
  if ((Test-Path -LiteralPath $dll) -and (Test-LibuvStampCurrent $Vendor $Prebuilt.Version $Prebuilt.SourceSha256)) {
    Note "libuv $($Prebuilt.Version) already in $Vendor (its BUILT-FROM names libuv.pin's release)"
    return
  }
  Info "$Getting the prebuilt libuv $($Prebuilt.Version) for windows-$($Prebuilt.Arch) (no MSVC Build Tools; pinned in libuv-prebuilt.pin)"
  New-Item -ItemType Directory -Force -Path $lib | Out-Null
  $tmp = "$dll.download"
  Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
  # Get-Url is for pinned downloads only; this one is checked against libuv-prebuilt.pin below.
  Get-Url -Url $Prebuilt.Url -OutFile $tmp
  $got = Get-Sha256Hex $tmp
  if ($got -ne $Prebuilt.Sha256) {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    Die ("prebuilt libuv.dll checksum mismatch for $($Prebuilt.Url)`n" +
      "       expected $($Prebuilt.Sha256)   (libuv-prebuilt.pin, $($Prebuilt.Arch)-sha256)`n" +
      "       got      $got`n" +
      "       The downloaded file was deleted and nothing was installed. Either the release asset is not the one pinned, or the pin is wrong.")
  }
  # The architecture is read from the PE header as well: the checksum proves the file is the one
  # pinned, and this proves the pin is for this machine.
  $wantMachine = if ($Prebuilt.Arch -eq 'arm64') { 0xAA64 } else { 0x8664 }
  $machine = Get-PeMachine $tmp
  if ($machine -ne $wantMachine) {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    Die ("the prebuilt libuv.dll pinned for windows-$($Prebuilt.Arch) is built for $(Get-PeMachineName $machine), not $(Get-PeMachineName $wantMachine).`n" +
      "       The downloaded file was deleted and nothing was installed. libuv-prebuilt.pin's $($Prebuilt.Arch) lines name the wrong file.")
  }
  # The old stamp goes before the library is replaced, as in build-libuv.lisp (#1001): a failure
  # in between must not leave a stamp saying the library is current.
  Remove-Item -LiteralPath $stamp -Force -ErrorAction SilentlyContinue
  Move-Item -LiteralPath $tmp -Destination $dll -Force
  $text = (Get-LibuvStampHead $Prebuilt.Version $Prebuilt.SourceSha256) +
    "prebuilt $($Prebuilt.Url)`nprebuilt-sha256 $got`n"
  [IO.File]::WriteAllText($stamp, $text, (New-Object Text.UTF8Encoding($false)))
  Note "sha256 $got matches libuv-prebuilt.pin's $($Prebuilt.Arch)-sha256"
  Note "libuv.dll -> $dll"
}

function Get-ThisLibuvPrebuilt {
  Get-LibuvPrebuilt -PinFile (Join-Path $Root 'libuv-prebuilt.pin') -LibuvPinFile (Join-Path $Root 'libuv.pin') `
    -Arch $(if ($Arch -eq 'arm64') { 'arm64' } else { 'x64' })
}

function Build-Libuv {
  Info 'building libuv from libuv.pin (scripts/build-libuv.lisp)'
  & sbcl --dynamic-space-size 4096 --script (Join-Path $Here 'build-libuv.lisp')
  if ($LASTEXITCODE -ne 0) {
    Die ("building libuv failed (sbcl exit $LASTEXITCODE) -- see the output above.`n" +
      "       hyperion/server-uv, the default HTTP server, cannot start without it.`n" +
      "       Fix what it names and run .\scripts\setup.ps1 again, or skip libuv with .\scripts\setup.ps1 -WithoutUv")
  }
}

# --- report / act -----------------------------------------------------------
Info "Ouranos setup on Windows ($Arch) -- pins: SBCL $SbclVersion, QL dist $QlDist, SQLite $SqliteVersion, Coalton $CoaltonRef"
if ($SourcesDir) { Note "offline: every file comes from OURANOS_SOURCES_DIR=$SourcesDir, and nothing is downloaded" }

if ($Check) {
  $missing = 0
  function Miss($what, $fix) { Write-Host "  MISSING $what" -ForegroundColor Red; Write-Host "       fix: $fix" -ForegroundColor DarkGray; $script:missing++ }
  function Pass($what) { Write-Host "  PASS    $what" -ForegroundColor Green }

  if (Get-Command git -ErrorAction SilentlyContinue) { Pass 'git' } else { Miss 'git' 'winget install --id Git.Git' }
  # A different version is a failure, as it is in setup.sh on Linux and macOS (#1400). Setup
  # leaves an SBCL it finds alone, so the fix is to remove that one first.
  $v = Get-SbclVersion
  if (-not $v -and $UseInstalledSbcl) { Miss 'SBCL' "install SBCL $SbclVersion, or run .\scripts\setup.ps1 without -UseInstalledSbcl" }
  elseif (-not $v) { Miss 'SBCL' ".\scripts\setup.ps1   (installs $SbclVersion)" }
  elseif ($v -ne $SbclVersion) { Miss "SBCL $SbclVersion (found $v)" "uninstall SBCL $v, then run .\scripts\setup.ps1   (installs $SbclVersion)" }
  else { Pass "SBCL $v" }
  if (Find-SbclHome) { Pass "SBCL_HOME resolvable ($(Find-SbclHome))" }
  elseif ($v) { Write-Host "  WARN    cannot locate sbcl.core -- set SBCL_HOME by hand" -ForegroundColor Yellow }
  if (Test-Path (Join-Path $QlHome 'setup.lisp')) { Pass "Quicklisp at $QlHome (dist $(Get-QlDist))" }
  else { Miss 'Quicklisp' '.\scripts\setup.ps1' }
  # A WARN, not a MISSING: the build loads Quicklisp itself, and only a plain sbcl REPL needs
  # the init file. Setup writes it only on a fresh Quicklisp install (#1217), so this line is
  # what reports an install whose init-file step failed, on every later run. Not with -CI,
  # where nothing reads the init file.
  if (-not $CI -and (Test-Path (Join-Path $QlHome 'setup.lisp')) -and -not (Test-PlainSbclHasQuicklisp)) {
    Write-Host '  WARN    a plain sbcl does not load Quicklisp (the build does not need it; the REPL does)' -ForegroundColor Yellow
    Write-QuicklispInitFix
  }
  # Checking the directory EXISTS is not enough: a checkout at the wrong commit is the exact
  # drift coalton.pin exists to catch, and it stays invisible until something behaves oddly.
  if (Test-Path (Join-Path $CoaltonDir '.git')) {
    $head = Resolve-GitCommit $CoaltonDir 'HEAD'
    $want = Resolve-GitCommit $CoaltonDir $CoaltonRef
    if ($want -and $head -and $head -eq $want) { Pass "Coalton at $CoaltonDir (pinned $CoaltonRef)" }
    elseif (-not $want) { Miss "Coalton pin $CoaltonRef not present in $CoaltonDir" '.\scripts\setup.ps1   (fetches; or the remote is wrong)' }
    elseif (-not $head) { Miss "Coalton checkout at $CoaltonDir has no readable HEAD" '.\scripts\setup.ps1' }
    else { Miss "Coalton is at $($head.Substring(0,8)), pin says $CoaltonRef" '.\scripts\setup.ps1' }
  }
  elseif ((Test-Path -LiteralPath $CoaltonDir) -and $CoaltonTree -and (Get-CoaltonTree $CoaltonDir) -eq $CoaltonTree) {
    # Installed from the archive (offline, #1469): no git history, so the files are hashed.
    Pass "Coalton at $CoaltonDir (pinned $CoaltonRef, from its archive: tree $CoaltonTree)"
  }
  else { Miss 'Coalton checkout' '.\scripts\setup.ps1' }
  Write-Host "      (deep check -- which Coalton actually LOADS: sbcl --script scripts/check-coalton.lisp)" -ForegroundColor DarkGray

  # NAMES THE FILE, not just "present". The whole of pre-publication issue 229 is that this machine reported
  # the sqlite backend green on a DLL supplied by an unrelated Delphi installation, so a
  # bare PASS here would be the same lie one level up. Say which file the loader will find
  # first, and warn when it is not the one this script provisioned.
  $dll = Find-SqliteDll
  $cmd = Get-Command sbcl -ErrorAction SilentlyContinue
  $sbclDir = if ($cmd) { Split-Path -Parent $cmd.Source } else { $null }
  # The provisioned copy UNDER THE NAME THAT WAS FOUND. Comparing against sqlite3.dll alone
  # passed on the CI runner while libsqlite3.dll from PHP was the file that loaded (#239).
  $ours = if ($sbclDir -and $dll) { Join-Path $sbclDir (Split-Path -Leaf $dll) } else { $null }
  # The same file in the fallback directory Install-Sqlite uses when it cannot write beside
  # sbcl.exe (#267).
  $fallback = Get-SqliteFallbackDir
  $oursFallback = if ($dll) { Join-Path $fallback (Split-Path -Leaf $dll) } else { $null }
  # What setup.ps1 put beside sbcl.exe or in the fallback directory, under either name.
  # Separates "provisioned, but another file loads first" from "never provisioned".
  $provisioned = @(@($sbclDir, $fallback) | Where-Object { $_ } | ForEach-Object {
                     $d = $_; $SqliteDllNames | ForEach-Object { Join-Path $d $_ } } |
                   Where-Object { Test-Path -LiteralPath $_ })
  # Name what the search passed over and why, so the file reported below is not mistaken for
  # the first SQLite DLL on PATH (#201).
  foreach ($s in $script:SkippedSqlite) {
    Write-Host ("  note    skipped {0} -- built for {1}; sbcl.exe is {2}, so it cannot load it" -f `
        $s.Path, (Get-PeMachineName $s.Machine), (Get-PeMachineName (Get-PeMachine $cmd.Source))) -ForegroundColor DarkGray
  }
  if (-not $dll) {
    Miss 'libsqlite3.dll or sqlite3.dll (cl-sqlite needs one; mnemosyne cannot load without it)' '.\scripts\setup.ps1'
    Write-Host '            Windows ships winsqlite3.dll, which WORKS but is a name cl-sqlite never tries.' -ForegroundColor DarkGray
  }
  elseif ($ours -and $dll -eq $ours) { Pass "$(Split-Path -Leaf $dll) (provisioned) -- $dll" }
  elseif ($oursFallback -and $dll -eq $oursFallback) {
    # Provisioned, through the fallback (#267). It passes, and says why it is weaker: this
    # copy is found through the user PATH, which Windows searches after the machine PATH, so
    # a copy there can still win. Re-running setup.ps1 elevated installs beside sbcl.exe.
    Pass "$(Split-Path -Leaf $dll) (provisioned, in setup.ps1's fallback directory) -- $dll"
    Write-Host '            found through the user PATH, after the machine PATH; setup.ps1 run elevated installs it beside sbcl.exe instead' -ForegroundColor DarkGray
  }
  elseif ($provisioned.Count -gt 0) {
    # PROVISIONED, BUT ANOTHER FILE LOADS FIRST (#239). The usual cause is a machine set up
    # before setup.ps1 installed libsqlite3.dll: its sqlite3.dll beside sbcl.exe is searched
    # for only after every directory has been searched for libsqlite3.dll, so a libsqlite3.dll
    # on PATH (PHP ships one) wins. Worded differently from the unprovisioned case below
    # because the fix is different: re-run setup.ps1, rather than provision for the first time.
    Write-Host "  WARN    SQLite loads from $dll" -ForegroundColor Yellow
    Write-Host '            provisioned by setup.ps1, but loaded from elsewhere. The copy beside sbcl.exe is:' -ForegroundColor DarkGray
    $provisioned | ForEach-Object { Write-Host "              $_" -ForegroundColor DarkGray }
    Write-Host '            cl-sqlite asks for libsqlite3.dll before sqlite3.dll, and Windows searches every' -ForegroundColor DarkGray
    Write-Host '            directory for the first name before the second one is tried.' -ForegroundColor DarkGray
    Write-Host '            fix: .\scripts\setup.ps1   (installs the pinned build as libsqlite3.dll beside sbcl.exe)' -ForegroundColor DarkGray
    # Counted as missing for the reason given in the branch below: nothing downstream reads
    # the WARN text, and -Check must not exit 0 while the pinned build is not the one in use.
    $script:missing++
  }
  else {
    Write-Host "  WARN    SQLite loads from $dll" -ForegroundColor Yellow
    Write-Host '            NOT provisioned by setup.ps1. mnemosyne loads because something else on this' -ForegroundColor DarkGray
    Write-Host '            machine supplies it, so a green sqlite backend here says nothing about a clean box.' -ForegroundColor DarkGray
    Write-Host '            fix: .\scripts\setup.ps1   (installs the pinned build where the loader looks first)' -ForegroundColor DarkGray
    # AND IT COUNTS AS MISSING. The WARN above is prose, and nothing downstream reads prose:
    # without this the summary still says "this machine is provisioned" and -Check still exits
    # 0, which is pre-publication issue 229's own defect one level up -- a machine carried by an unrelated Delphi
    # install reporting green, now with a paragraph explaining that the green means nothing.
    # This branch is reachable ONLY when nothing is provisioned beside sbcl.exe under either
    # name; the branch above takes the case where something is. So WARN here means NOT
    # PROVISIONED, which is what missing is.
    # The wording above is left exactly as it stands: verify-clean-machine.ps1 (pre-publication issue 230) greps
    # for 'NOT provisioned by setup.ps1', so it is a contract, not just a message.
    $script:missing++
  }

  # MSVC and libuv count as missing unless -WithoutUv: hyperion/server-uv, the default HTTP
  # server, runs on libuv (#504). They used to be reported as optional, when only aion/uv
  # needed them. Loading the tree still needs no compiler; only building libuv does.
  if ($WithoutUv) {
    Write-Host '  SKIP    libuv and MSVC (-WithoutUv). hyperion/server-uv will not start until libuv is built:' -ForegroundColor DarkGray
    Write-Host "            .\scripts\setup.ps1   (or: sbcl --script scripts/build-libuv.lisp, from $Root)" -ForegroundColor DarkGray
  } else {
    # Either MSVC or a pinned prebuilt DLL is enough (#1247): setup builds with the first and
    # downloads the second.
    $msvc = Find-Msvc
    if ($msvc) { Pass "MSVC C++ tools -- $($msvc.Name)   (builds libuv)" }
    else {
      $prebuilt = Get-ThisLibuvPrebuilt
      if ($prebuilt.Status -eq 'Pinned') {
        Write-Host "  note    no MSVC C++ Build Tools; setup downloads the prebuilt libuv $($prebuilt.Version) for windows-$($prebuilt.Arch) that libuv-prebuilt.pin names" -ForegroundColor DarkGray
      } else {
        Write-Host "  note    no prebuilt libuv.dll to download instead: $($prebuilt.Reason)" -ForegroundColor DarkGray
        Write-MsvcMissing; $script:missing++
      }
    }
    $pinV = Get-PinVersion (Join-Path $Root 'libuv.pin')
    $stampFile = Join-Path $LibuvVendor 'BUILT-FROM'
    $builtV = Get-PinVersion $stampFile
    $stampFields = Get-PinFields $stampFile
    if (-not (Test-Path $LibuvDll)) {
      Miss 'libuv (hyperion/server-uv, the default HTTP server, runs on it)' '.\scripts\setup.ps1   (builds or downloads it into vendor\libuv)'
    } elseif ($builtV -ne $pinV) {
      $named = if ($builtV) { $builtV } else { 'nothing' }
      Miss "libuv in vendor\libuv is not a build of libuv.pin's $pinV (its BUILT-FROM names '$named')" '.\scripts\setup.ps1   (builds or downloads it again)'
    } elseif ($stampFields -and $stampFields['prebuilt-sha256']) {
      # A downloaded DLL's stamp records its checksum, so -Check can tell when the file was
      # replaced after setup installed it.
      $have = Get-Sha256Hex $LibuvDll
      if ($have -ne $stampFields['prebuilt-sha256'].ToLower()) {
        Miss "libuv.dll in vendor\libuv is not the prebuilt DLL its BUILT-FROM records (sha256 $have, recorded $($stampFields['prebuilt-sha256']))" 'delete vendor\libuv, then .\scripts\setup.ps1'
      } else { Pass "libuv $pinV at $LibuvDll (prebuilt, downloaded from $($stampFields['prebuilt']))" }
    } else { Pass "libuv $pinV at $LibuvDll (built from source)" }
  }

  if ($missing -gt 0) { Write-Host 'missing prerequisites (see above).' -ForegroundColor Red; exit 1 }
  Info 'this machine is provisioned.'
  exit 0
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Die 'git is required (winget install --id Git.Git)' }
# Before anything is installed, so a machine without MSVC learns it now rather than after the
# SBCL, Quicklisp and Coalton installs. Without MSVC, a prebuilt DLL pinned for this
# architecture is downloaded instead (#1247); only when there is none does setup stop.
$UvSource = if ($WithoutUv) { 'none' } elseif (Find-Msvc) { 'build' } else { 'prebuilt' }
if ($UvSource -eq 'prebuilt') {
  $prebuilt = Get-ThisLibuvPrebuilt
  if ($prebuilt.Status -ne 'Pinned') {
    Write-Host "  no prebuilt libuv.dll to download instead: $($prebuilt.Reason)" -ForegroundColor Yellow
    Write-MsvcMissing
    Die 'install the above first, then re-run.'
  }
  Note "no MSVC C++ Build Tools: setup will download the prebuilt libuv $($prebuilt.Version) for windows-$($prebuilt.Arch) that libuv-prebuilt.pin names"
}

$v = Get-SbclVersion
if ($UseInstalledSbcl) {
  # -UseInstalledSbcl (#1216): no download and no install, whatever is found. A version that
  # differs from the pin is refused, not left alone with a note as below, because the developer
  # asked for this SBCL in place of the pinned download.
  if (-not $v) {
    Die ("-UseInstalledSbcl, but no sbcl was found on PATH.`n" +
      "       Install SBCL $SbclVersion, or run .\scripts\setup.ps1 without this option to download it.")
  }
  if ($v -ne $SbclVersion) {
    Die ("-UseInstalledSbcl, but the installed SBCL is not the pinned version.`n" +
      "       pinned $SbclVersion  (SBCL_VERSION in scripts\versions.env)`n" +
      "       found  $v  ($((Get-Command sbcl).Source))`n" +
      "       Nothing was downloaded or installed.")
  }
  Note "SBCL $v present at $((Get-Command sbcl).Source), the pinned version (-UseInstalledSbcl)"
} elseif (-not $v) { Install-Sbcl -From $SbclMsi }
elseif ($v -ne $SbclVersion -and $SbclMsi) {
  # On Windows setup never installs the pin over or beside an SBCL it finds (#1400): the run
  # without -SbclMsi leaves the other version alone, and -Check tells the reader to uninstall it
  # first. -SbclMsi keeps that rule, and stops instead of only noting it, because the developer
  # asked for an install that is not going to happen.
  Die ("SBCL $v is installed, and the pin is $SbclVersion.`n" +
    "       Uninstall SBCL $v first, then run .\scripts\setup.ps1 -SbclMsi `"$SbclMsi`" again.`n" +
    "       $SbclMsi was not checked or used, and nothing was installed.")
}
elseif ($v -ne $SbclVersion) { Note "SBCL $v present, pin is $SbclVersion -- leaving it alone (remove it first to install the pin)" }
elseif ($SbclMsi) { Note "SBCL $v present, the pinned version -- $SbclMsi was not needed and was not used" }
else { Note "SBCL $v present" }
Export-SbclEnv
if (-not (Test-Path (Join-Path $QlHome 'setup.lisp'))) { Install-Quicklisp }
elseif ($SourcesDir) { Install-QuicklispHook }
Set-QlDist
Install-Coalton
Install-CoaltonDeps
Install-Sqlite
switch ($UvSource) {
  'none' { Note 'libuv not built (-WithoutUv)' }
  'build' { Build-Libuv }
  'prebuilt' { Install-LibuvPrebuilt -Prebuilt $prebuilt -Vendor $LibuvVendor }
}

Info "provisioned. Next: sbcl --dynamic-space-size 4096 --script bootstrap.lisp   (from $Root)"
