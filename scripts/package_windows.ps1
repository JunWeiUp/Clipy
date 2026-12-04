param(
  [Parameter(Mandatory = $true)][string]$Version,
  [string]$OutputDirectory = "dist"
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$buildRoot = Join-Path $root "clipy_flutter/build/windows"
$candidates = @(Get-ChildItem $buildRoot -Filter ClipyClone.exe -Recurse -File |
  Where-Object { $_.Directory.Name -eq "Release" })
if ($candidates.Count -ne 1) {
  throw "Expected one Windows Release executable; found $($candidates.Count)."
}
$bundle = $candidates[0].Directory.FullName
foreach ($required in @("ClipyClone.exe", "flutter_windows.dll", "data/flutter_assets")) {
  if (-not (Test-Path (Join-Path $bundle $required))) {
    throw "Missing Windows runtime item: $required"
  }
}

$output = Join-Path $root $OutputDirectory
New-Item -ItemType Directory -Force -Path $output | Out-Null
$temporaryRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$stage = Join-Path $temporaryRoot "clipy-windows-package"
$verify = Join-Path $temporaryRoot "clipy-windows-verify"

function Resolve-VcRuntimeDll([string]$DllName) {
  $candidates = @()
  if ($env:VCToolsRedistDir) {
    $candidates += @(
      (Join-Path $env:VCToolsRedistDir "x64/Microsoft.VC143.CRT/$DllName"),
      (Join-Path $env:VCToolsRedistDir "x64/Microsoft.VC142.CRT/$DllName")
    )
  }
  $candidates += (Join-Path $env:WINDIR "System32/$DllName")
  foreach ($candidate in $candidates) {
    if ($candidate -and (Test-Path $candidate)) { return $candidate }
  }
  throw "Missing MSVC runtime: $DllName"
}

try {
  if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
  New-Item -ItemType Directory -Force -Path $stage | Out-Null
  Copy-Item (Join-Path $bundle "*") $stage -Recurse -Force

  # Flutter's unpackaged ZIP needs the MSVC runtime on a clean machine.
  foreach ($dll in @("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll")) {
    $runtime = Resolve-VcRuntimeDll $dll
    Copy-Item $runtime (Join-Path $stage $dll) -Force
  }
  Copy-Item (Join-Path $root "LICENSE") $stage
  Copy-Item (Join-Path $root "THIRD_PARTY_NOTICES.md") $stage

  $archive = Join-Path $output "ClipyClone-Windows-x64-v$Version.zip"
  if (Test-Path $archive) { Remove-Item -Force $archive }
  Compress-Archive -Path (Join-Path $stage "*") -DestinationPath $archive -CompressionLevel Optimal

  if (Test-Path $verify) { Remove-Item -Recurse -Force $verify }
  Expand-Archive -Path $archive -DestinationPath $verify
  foreach ($required in @("ClipyClone.exe", "flutter_windows.dll", "data/flutter_assets", "msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll", "LICENSE", "THIRD_PARTY_NOTICES.md")) {
    if (-not (Test-Path (Join-Path $verify $required))) {
      throw "Archive verification failed: $required"
    }
  }
  Write-Output $archive
} finally {
  if (Test-Path $stage) { Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue }
  if (Test-Path $verify) { Remove-Item -Recurse -Force $verify -ErrorAction SilentlyContinue }
}
