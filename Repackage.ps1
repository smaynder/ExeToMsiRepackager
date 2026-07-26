#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Point d'entrée interactif : repackage un .exe en .msi.
    Lancé sans paramètre, le script demande l'installeur (choisi dans .\Installers),
    le nom du produit, la version et les arguments d'installation silencieuse.

.EXAMPLE
    .\Repackage.ps1

.EXAMPLE
    # Utilisation non-interactive (comme avant), tous les paramètres fournis en ligne de commande
    .\Repackage.ps1 -InstallerPath ".\Installers\SumatraPDF-installer.exe" `
        -InstallerArguments "-s","-all-users" `
        -ProductName "SumatraPDF" -Version "3.5.2" `
        -AutoCompile

.EXAMPLE
    # Réutilisation du même UpgradeCode pour une nouvelle version du même logiciel
    .\Repackage.ps1 -InstallerPath ".\Installers\SumatraPDF-3.6-install.exe" -InstallerArguments "-s","-all-users" `
        -ProductName "SumatraPDF" -Version "3.6.0" `
        -UpgradeCode "12345678-1234-1234-1234-123456789012" `
        -AutoCompile
#>

param(
    [string]$InstallerPath,
    [string[]]$InstallerArguments,
    [string]$ProductName,
    [string]$Manufacturer = "IT Service",
    [string]$Version,
    [string]$UpgradeCode,
    [string]$WorkDir,
    [switch]$AutoCompile,
    [string]$WixBinPath = $null,
    [ValidateSet("Repack", "Wrapper")]
    [string]$Mode
)

chcp 65001 | Out-Null
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

Import-Module (Join-Path $PSScriptRoot "RepackEXEtoMSI.psm1") -Force

$installersDir = Join-Path $PSScriptRoot "Installers"
$repackDir     = Join-Path $PSScriptRoot "Repack"
foreach ($dir in @($installersDir, $repackDir)) {
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}

if (-not $InstallerPath) {
    $exeFiles = @(Get-ChildItem -Path $installersDir -Filter *.exe -File -ErrorAction SilentlyContinue)
    if ($exeFiles.Count -eq 0) {
        Write-Host "Aucun .exe trouvé dans $installersDir." -ForegroundColor Yellow
        Write-Host "Place ton installeur dedans puis relance le script." -ForegroundColor Yellow
        return
    }

    Write-Host "`nInstalleurs disponibles dans $installersDir :" -ForegroundColor Cyan
    for ($i = 0; $i -lt $exeFiles.Count; $i++) {
        Write-Host "  [$i] $($exeFiles[$i].Name)"
    }

    do {
        $choice = Read-Host "Choisis un numéro"
        $valid = $choice -match '^\d+$' -and [int]$choice -ge 0 -and [int]$choice -lt $exeFiles.Count
        if (-not $valid) { Write-Host "Numéro invalide." -ForegroundColor Red }
    } while (-not $valid)

    $InstallerPath = $exeFiles[[int]$choice].FullName
}

if (-not $Mode) {
    Write-Host "`nMode de repackage :" -ForegroundColor Cyan
    Write-Host "  [1] Classique (diff fichiers/registre avant-après) - installeurs traditionnels (MSI-like, InnoSetup, NSIS...)"
    Write-Host "  [2] Wrapper (embarque et lance l'installeur original) - apps Electron/Squirrel (Discord, Slack, VS Code, Element...) ou tout installeur asynchrone/auto-extractible"
    $input = Read-Host "Choisis un numéro [1]"
    $Mode = if ($input -eq "2") { "Wrapper" } else { "Repack" }
}

if (-not $ProductName) {
    $suggested = [System.IO.Path]::GetFileNameWithoutExtension($InstallerPath)
    $input = Read-Host "Nom du produit (ProductName) [$suggested]"
    $ProductName = if ($input) { $input } else { $suggested }
}

if (-not $Version) {
    $input = Read-Host "Version [1.0.0]"
    $Version = if ($input) { $input } else { "1.0.0" }
}

if ($null -eq $InstallerArguments) {
    $input = Read-Host "Arguments d'installation silencieuse (ex: -s -all-users), vide si aucun"
    $InstallerArguments = if ($input) { $input -split '\s+' } else { @() }
}

if (-not $UpgradeCode) {
    $input = Read-Host "Mise à jour d'un produit existant ? Colle l'UpgradeCode existant, sinon laisse vide pour en générer un nouveau"
    $UpgradeCode = if ($input) { $input } else { [guid]::NewGuid().ToString() }
}

if (-not $WorkDir) {
    $WorkDir = Join-Path $repackDir $ProductName
}

if (-not $PSBoundParameters.ContainsKey('AutoCompile')) {
    $input = Read-Host "Compiler automatiquement en .msi avec WiX ? (O/n)"
    $AutoCompile = -not ($input -match '^[nN]')
}

if ($Mode -eq "Wrapper") {
    $result = Invoke-ExeWrapperToMsi `
        -InstallerPath $InstallerPath `
        -InstallerArguments $InstallerArguments `
        -ProductName $ProductName `
        -Manufacturer $Manufacturer `
        -Version $Version `
        -UpgradeCode $UpgradeCode `
        -WorkDir $WorkDir `
        -AutoCompile:$AutoCompile `
        -WixBinPath $WixBinPath

    Write-Host "`nUpgradeCode à conserver pour les prochaines versions : $($result.UpgradeCode)"
} else {
    $result = Invoke-ExeToMsiRepackage `
        -InstallerPath $InstallerPath `
        -InstallerArguments $InstallerArguments `
        -ProductName $ProductName `
        -Manufacturer $Manufacturer `
        -Version $Version `
        -UpgradeCode $UpgradeCode `
        -WorkDir $WorkDir `
        -AutoCompile:$AutoCompile `
        -WixBinPath $WixBinPath

    Write-Host "`nUpgradeCode à conserver pour les prochaines versions : $($result.UpgradeCode)"
    Write-Host "Fichier diff à relire/nettoyer si besoin : $($result.DiffFile)"
}
