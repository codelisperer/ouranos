#!/usr/bin/env pwsh
# scripts/tree-id.ps1 -Dir DIR [-Pin FILE] --- print the git tree id of the files under DIR.
#
# The Windows counterpart of scripts/tree-id.sh (#1462, #1469): the id is the one
# `git rev-parse <commit>^{tree}` prints for a commit whose files are exactly these, so it says
# whether a source extracted from an archive is the commit its pin's `tree` line names. As in
# tree-id.sh, every file is counted, one a .gitignore under DIR matches too; line endings are not
# converted; DIR's own .git is left out; and nothing under DIR is changed.
#
# A tree id also covers which files are executable, and Windows does not record that on disk. So
# -Pin names a pin file whose `executable` lines list them, one path under DIR per line, and those
# files are counted as executable. A list that is wrong gives a different id, so the pin's `tree`
# line checks the list as well as the files.
#
# scripts/setup.ps1, scripts/coalton-pin.ps1 and scripts/offline-sources.lisp run it. Exits 1, with
# git's message, when the id cannot be computed.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Dir, [string]$Pin)

# Continue, not Stop: Windows PowerShell 5.1 turns a line a program writes to stderr into a
# terminating error under Stop when the output is redirected (#697). Exit codes are read instead.
$ErrorActionPreference = 'Continue'
function Stop-TreeId($m) { [Console]::Error.WriteLine("tree-id.ps1: $m"); exit 1 }

if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { Stop-TreeId "$Dir is not a directory" }
$Dir = (Resolve-Path -LiteralPath $Dir).ProviderPath
$executable = @()
if ($Pin) {
  if (-not (Test-Path -LiteralPath $Pin -PathType Leaf)) { Stop-TreeId "no pin file at $Pin" }
  $executable = @(Get-Content -LiteralPath $Pin | ForEach-Object { if ($_ -match '^executable\s+(.+?)\s*$') { $matches[1] } })
}

$git = Join-Path ([IO.Path]::GetTempPath()) ('ouranos-tree-id-' + [guid]::NewGuid().ToString('N'))
try {
  & git init --quiet --bare $git
  if ($LASTEXITCODE -ne 0) { Stop-TreeId 'git init failed' }
  $at = @('-C', $Dir, "--git-dir=$git", '--work-tree=.', '-c', 'core.autocrlf=false', '-c', 'core.safecrlf=false',
          '-c', 'core.filemode=false', '-c', 'core.bare=false', '-c', 'core.longpaths=true')
  & git @at add --all --force .
  if ($LASTEXITCODE -ne 0) { Stop-TreeId "git add failed in $Dir" }
  foreach ($file in $executable) {
    & git @at update-index --chmod=+x -- $file
    if ($LASTEXITCODE -ne 0) { Stop-TreeId "$Pin lists $file as executable, and it is not under $Dir" }
  }
  $id = & git "--git-dir=$git" write-tree
  if ($LASTEXITCODE -ne 0 -or -not $id) { Stop-TreeId 'git write-tree failed' }
  Write-Output ([string]$id).Trim()
} finally { Remove-Item -LiteralPath $git -Recurse -Force -ErrorAction SilentlyContinue }
