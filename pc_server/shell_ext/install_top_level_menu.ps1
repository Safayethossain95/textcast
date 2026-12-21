# Installs TextCast's Windows 11 top-level right-click menu ("Send with TextCast")
# Run as Administrator if LocalMachine\TrustedPeople trust is needed.

$ErrorActionPreference = "Stop"
$base = Split-Path -Parent $MyInvocation.MyCommand.Path
$externalLocation = Split-Path -Parent $base
$msixPath = Join-Path $base "TextCastShellExt.msix"
$cerPath = Join-Path $base "cert\TextCastDev.cer"

if (-not (Test-Path $msixPath)) {
  throw "Missing MSIX package: $msixPath"
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isAdmin) {
  Write-Host "Importing signing certificate into LocalMachine\TrustedPeople and LocalMachine\Root..."
  Import-Certificate -FilePath $cerPath -CertStoreLocation "Cert:\LocalMachine\TrustedPeople" | Out-Null
  Import-Certificate -FilePath $cerPath -CertStoreLocation "Cert:\LocalMachine\Root" | Out-Null
} else {
  throw "Please run this script in an Administrator PowerShell window so Windows can trust the local signing certificate."
}

Write-Host "Removing any previous TextCast.ShellExtension package..."
Get-AppxPackage -Name "TextCast.ShellExtension" -ErrorAction SilentlyContinue | Remove-AppxPackage -ErrorAction SilentlyContinue

Write-Host "Registering sparse MSIX package with ExternalLocation=$externalLocation ..."
Add-AppxPackage -Path $msixPath -ExternalLocation $externalLocation

Write-Host "Installed:"
Get-AppxPackage -Name "TextCast.ShellExtension" | Select-Object Name, Version, Status, PackageFullName | Format-List
Write-Host ""
Write-Host "Done! Right-click any file or folder in Explorer to see 'Send with TextCast' at the top level."
