# Removes TextCast's Windows 11 top-level right-click menu ("Send with TextCast")
Get-AppxPackage -Name "TextCast.ShellExtension" -ErrorAction SilentlyContinue | Remove-AppxPackage
Write-Host "TextCast.ShellExtension removed."
