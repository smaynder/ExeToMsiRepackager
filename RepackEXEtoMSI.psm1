#Requires -RunAsAdministrator
<#
    RepackEXEtoMSI
    --------------
    Module PowerShell pour repackager un installeur .exe silencieux en .msi,
    par capture d'état avant/après installation (comme EMCO / Advanced Installer),
    sans dépendance à une VM : la capture peut se faire directement sur la
    machine de référence.

    Fonctions publiques :
      - New-SystemSnapshot
      - Compare-SystemSnapshots
      - New-WxsFromDiff
      - Invoke-ExeToMsiRepackage   (orchestrateur : fait tout en un seul appel)
#>

function Get-RegistryTreeFast {
    <#
    .SYNOPSIS
        Parcourt récursivement un ou plusieurs chemins de registre via l'API .NET
        (Microsoft.Win32.Registry) au lieu du provider PowerShell : Get-ChildItem
        -Recurse + Get-ItemProperty par clé est très lent sur de gros arbres
        (ex: HKLM:\SOFTWARE peut contenir des centaines de milliers de sous-clés).
    #>
    param([string[]]$Paths)

    $registry = @{}
    $progressSw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastProgressMs = 0
    foreach ($path in $Paths) {
        if ($path -match '^HKLM:\\(.*)$') {
            $hive = [Microsoft.Win32.Registry]::LocalMachine
            $sub = $Matches[1]
        } elseif ($path -match '^HKCU:\\(.*)$') {
            $hive = [Microsoft.Win32.Registry]::CurrentUser
            $sub = $Matches[1]
        } else {
            continue
        }

        $rootKey = $null
        try { $rootKey = $hive.OpenSubKey($sub) } catch { }
        if (-not $rootKey) { continue }

        $stack = New-Object System.Collections.Generic.Stack[Microsoft.Win32.RegistryKey]
        $stack.Push($rootKey)

        while ($stack.Count -gt 0) {
            $key = $stack.Pop()
            try {
                $values = @{}
                foreach ($valName in $key.GetValueNames()) {
                    $vn = if ([string]::IsNullOrEmpty($valName)) { "(default)" } else { $valName }
                    try { $values[$vn] = "$($key.GetValue($valName))" } catch { }
                }
                $registry[$key.Name] = $values

                foreach ($childName in $key.GetSubKeyNames()) {
                    try {
                        $child = $key.OpenSubKey($childName)
                        if ($child) { $stack.Push($child) }
                    } catch { }
                }

                if ($progressSw.ElapsedMilliseconds - $lastProgressMs -ge 150) {
                    Write-Progress -Activity "Scan du registre" -Status "$($registry.Count) cles indexees - $($key.Name)"
                    $lastProgressMs = $progressSw.ElapsedMilliseconds
                }
            } catch {
            } finally {
                $key.Dispose()
            }
        }
    }
    Write-Progress -Activity "Scan du registre" -Completed
    return $registry
}

function New-SystemSnapshot {
    <#
    .SYNOPSIS
        Capture un instantané de l'état du système : fichiers, registre,
        raccourcis, entrées de désinstallation, services.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OutputFile,

        [string[]]$FileScanPaths = @(
            "$env:ProgramFiles",
            "${env:ProgramFiles(x86)}",
            "$env:ProgramData",
            "$env:LOCALAPPDATA",
            "$env:APPDATA"
        ),

        [string[]]$RegistryScanPaths = @(
            "HKLM:\SOFTWARE",
            "HKCU:\SOFTWARE"
        )
    )

    $FileScanPaths = $FileScanPaths | Where-Object { $_ -and (Test-Path $_) }

    Write-Host "== Scan des fichiers ==" -ForegroundColor Cyan
    $files = @{}
    $progressSw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastProgressMs = 0
    foreach ($root in $FileScanPaths) {
        Get-ChildItem -Path $root -Recurse -File -ErrorAction SilentlyContinue |
            ForEach-Object {
                $files[$_.FullName] = @{
                    Length       = $_.Length
                    LastWriteUtc = $_.LastWriteTimeUtc.ToString("o")
                }
                if ($progressSw.ElapsedMilliseconds - $lastProgressMs -ge 150) {
                    Write-Progress -Activity "Scan des fichiers" -Status "$($files.Count) fichiers indexes - $root"
                    $lastProgressMs = $progressSw.ElapsedMilliseconds
                }
            }
    }
    Write-Progress -Activity "Scan des fichiers" -Completed
    Write-Host "  -> $($files.Count) fichiers indexés"

    Write-Host "== Scan du registre ==" -ForegroundColor Cyan
    $registry = Get-RegistryTreeFast -Paths $RegistryScanPaths
    Write-Host "  -> $($registry.Count) clés indexées"

    Write-Host "== Scan des raccourcis (.lnk) ==" -ForegroundColor Cyan
    $shortcutRoots = @(
        "$env:ProgramData\Microsoft\Windows\Start Menu",
        "$env:APPDATA\Microsoft\Windows\Start Menu",
        "$env:PUBLIC\Desktop",
        "$env:USERPROFILE\Desktop"
    ) | Where-Object { Test-Path $_ }

    $shortcuts = @{}
    foreach ($root in $shortcutRoots) {
        Get-ChildItem -Path $root -Recurse -Filter *.lnk -ErrorAction SilentlyContinue |
            ForEach-Object { $shortcuts[$_.FullName] = $true }
    }
    Write-Host "  -> $($shortcuts.Count) raccourcis trouvés"

    Write-Host "== Scan des entrées de désinstallation ==" -ForegroundColor Cyan
    $uninstallRoots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"
    ) | Where-Object { Test-Path $_ }

    $uninstallEntries = @{}
    foreach ($root in $uninstallRoots) {
        Get-ChildItem -Path $root -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                $p = Get-ItemProperty -Path $_.PSPath -ErrorAction Stop
                $uninstallEntries[$_.PSChildName] = @{
                    DisplayName     = $p.DisplayName
                    DisplayVersion  = $p.DisplayVersion
                    Publisher       = $p.Publisher
                    InstallLocation = $p.InstallLocation
                    UninstallString = $p.UninstallString
                }
            } catch { }
        }
    }
    Write-Host "  -> $($uninstallEntries.Count) entrées trouvées"

    Write-Host "== Scan des services ==" -ForegroundColor Cyan
    $services = @{}
    Get-Service | ForEach-Object { $services[$_.Name] = $_.DisplayName }

    $snapshot = @{
        CapturedAtUtc    = (Get-Date).ToUniversalTime().ToString("o")
        Files            = $files
        Registry         = $registry
        Shortcuts        = $shortcuts
        UninstallEntries = $uninstallEntries
        Services         = $services
    }

    $snapshot | ConvertTo-Json -Depth 6 | Out-File -FilePath $OutputFile -Encoding utf8
    Write-Host "Snapshot enregistré dans : $OutputFile" -ForegroundColor Green
}

function Compare-SystemSnapshots {
    <#
    .SYNOPSIS
        Compare deux snapshots (before/after) et produit un diff exploitable.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Before,
        [Parameter(Mandatory = $true)][string]$After,
        [Parameter(Mandatory = $true)][string]$OutputFile,

        # Chemins de fichiers à ignorer (bruit système / fichiers temporaires courants)
        [string[]]$FileExcludePatterns = @(
            '\\Temp\\',
            '\\tmp\\',
            '\.tmp$',
            '\.log$',
            '\.etl$',
            '\\INetCache\\',
            '\\WebCache\\',
            '\\WER\\',
            '\\CrashDumps\\',
            '\\Prefetch\\',
            'Thumbs\.db$',
            '~\$',
            '\\Local Storage\\leveldb\\',
            '\\IndexedDB\\',
            '\\Session Storage\\',
            '\\Service Worker\\',
            '\\GPUCache\\',
            '\\Code Cache\\',
            '\\blob_storage\\',
            '\.ldb$',
            '\\Microsoft\\Windows\\Caches\\'
        ),

        # Clés de registre à ignorer (MRU, caches, compteurs d'usage... pas liés à l'installeur)
        [string[]]$RegistryExcludePatterns = @(
            '\\Shell\\BagMRU\\',
            '\\Shell\\Bags\\',
            '\\Explorer\\RecentDocs\\',
            '\\Explorer\\RunMRU\\',
            '\\Explorer\\TypedPaths\\',
            '\\Explorer\\UserAssist\\',
            '\\Explorer\\ComDlg32\\',
            '\\CurrentVersion\\Search\\',
            '\\Installer\\UserData\\.*\\Usage\\',
            '\\AppCompatFlags\\',
            '\\Shell\\MuiCache\\',
            '\\AppListBackup\\',
            '\\CurrentVersion\\UFH\\',
            '\\CurrentVersion\\VFUProvider\\',
            '\\Diagnostics\\DiagTrack\\',
            '\\CloudStore\\Store\\.*\\CloudCacheInvalidator'
        )
    )

    $fileExcludeRegex = if ($FileExcludePatterns.Count -gt 0) { [regex]::new(($FileExcludePatterns -join '|'), 'IgnoreCase') } else { $null }
    $registryExcludeRegex = if ($RegistryExcludePatterns.Count -gt 0) { [regex]::new(($RegistryExcludePatterns -join '|'), 'IgnoreCase') } else { $null }
    $filteredCount = 0

    $b = Get-Content $Before -Raw | ConvertFrom-Json
    $a = Get-Content $After  -Raw | ConvertFrom-Json

    function Get-PropNames($obj) {
        if ($null -eq $obj) { return @() }
        return $obj.PSObject.Properties.Name
    }

    function New-StringSet($items) {
        $set = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($i in $items) { [void]$set.Add($i) }
        return ,$set
    }

    function ConvertTo-Dict($obj) {
        $dict = New-Object 'System.Collections.Generic.Dictionary[string,object]'
        if ($obj) {
            foreach ($prop in $obj.PSObject.Properties) { $dict[$prop.Name] = $prop.Value }
        }
        return ,$dict
    }

    Write-Host "== Diff fichiers ==" -ForegroundColor Cyan
    $beforeFilesSet = New-StringSet (Get-PropNames $b.Files)
    $allNewFiles = Get-PropNames $a.Files | Where-Object { -not $beforeFilesSet.Contains($_) }
    if ($fileExcludeRegex) {
        $newFiles = @($allNewFiles | Where-Object { -not $fileExcludeRegex.IsMatch($_) })
        $filteredCount += $allNewFiles.Count - $newFiles.Count
    } else {
        $newFiles = @($allNewFiles)
    }
    Write-Host "  -> $($newFiles.Count) nouveaux fichiers"

    Write-Host "== Diff registre ==" -ForegroundColor Cyan
    $beforeRegistry = ConvertTo-Dict $b.Registry
    $afterRegistry  = ConvertTo-Dict $a.Registry

    $beforeKeysSet = New-Object 'System.Collections.Generic.HashSet[string]' (,[string[]]$beforeRegistry.Keys)
    $afterKeysSet  = New-Object 'System.Collections.Generic.HashSet[string]' (,[string[]]$afterRegistry.Keys)

    $newKeysSet = New-Object 'System.Collections.Generic.HashSet[string]' $afterKeysSet
    $newKeysSet.ExceptWith($beforeKeysSet)
    if ($registryExcludeRegex) {
        $newKeys = @($newKeysSet | Where-Object { -not $registryExcludeRegex.IsMatch($_) })
        $filteredCount += $newKeysSet.Count - $newKeys.Count
    } else {
        $newKeys = @($newKeysSet)
    }

    $commonKeysSet = New-Object 'System.Collections.Generic.HashSet[string]' $afterKeysSet
    $commonKeysSet.IntersectWith($beforeKeysSet)

    $changedKeyValues = @{}
    $totalCommon = $commonKeysSet.Count
    $processed = 0
    $progressSw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastProgressMs = 0
    foreach ($k in $commonKeysSet) {
        if (-not ($registryExcludeRegex -and $registryExcludeRegex.IsMatch($k))) {
            $afterObj  = $afterRegistry[$k]
            $beforeObj = $beforeRegistry[$k]
            $vals = $null
            if ($afterObj) {
                foreach ($prop in $afterObj.PSObject.Properties) {
                    $beforeProp = if ($beforeObj) { $beforeObj.PSObject.Properties[$prop.Name] } else { $null }
                    if ($null -eq $beforeProp -or "$($prop.Value)" -ne "$($beforeProp.Value)") {
                        if ($null -eq $vals) { $vals = @{} }
                        $vals[$prop.Name] = $prop.Value
                    }
                }
            }
            if ($vals) { $changedKeyValues[$k] = $vals }
        }

        $processed++
        if ($progressSw.ElapsedMilliseconds - $lastProgressMs -ge 150) {
            $percent = if ($totalCommon -gt 0) { [int](($processed / $totalCommon) * 100) } else { 100 }
            Write-Progress -Activity "Diff registre" -Status "$processed / $totalCommon clés comparées" -PercentComplete $percent
            $lastProgressMs = $progressSw.ElapsedMilliseconds
        }
    }
    Write-Progress -Activity "Diff registre" -Completed
    Write-Host "  -> $($newKeys.Count) nouvelles clés, $($changedKeyValues.Count) clés modifiées"

    Write-Host "== Diff raccourcis ==" -ForegroundColor Cyan
    $beforeShortcutsSet = New-StringSet (Get-PropNames $b.Shortcuts)
    $newShortcuts = Get-PropNames $a.Shortcuts | Where-Object { -not $beforeShortcutsSet.Contains($_) }
    Write-Host "  -> $($newShortcuts.Count) nouveaux raccourcis"

    Write-Host "== Diff entrées de désinstallation ==" -ForegroundColor Cyan
    $beforeUninstallSet = New-StringSet (Get-PropNames $b.UninstallEntries)
    $newUninstall = Get-PropNames $a.UninstallEntries | Where-Object { -not $beforeUninstallSet.Contains($_) }
    Write-Host "  -> $($newUninstall.Count) nouvelles entrées"

    $newKeysData = @{}
    foreach ($k in $newKeys) { $newKeysData[$k] = $afterRegistry[$k] }

    $uninstallData = @{}
    foreach ($u in $newUninstall) { $uninstallData[$u] = $a.UninstallEntries.$u }

    Write-Host "  -> $filteredCount éléments de bruit système ignorés automatiquement (temp, MRU, caches...)" -ForegroundColor DarkGray

    $diff = @{
        NewFiles            = $newFiles
        NewRegistryKeys     = $newKeysData
        ChangedRegistryKeys = $changedKeyValues
        NewShortcuts        = $newShortcuts
        NewUninstallEntries = $uninstallData
    }

    $diff | ConvertTo-Json -Depth 8 | Out-File -FilePath $OutputFile -Encoding utf8
    Write-Host "Diff enregistré dans : $OutputFile" -ForegroundColor Green
}

function New-WxsFromDiff {
    <#
    .SYNOPSIS
        Génère un fichier source WiX (.wxs) à partir du diff.json.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DiffFile,
        [Parameter(Mandatory = $true)][string]$OutputWxs,
        [Parameter(Mandatory = $true)][string]$ProductName,
        [Parameter(Mandatory = $true)][string]$Manufacturer,
        [string]$Version = "1.0.0",
        [string]$UpgradeCode = [guid]::NewGuid().ToString()
    )

    $diff = Get-Content $DiffFile -Raw | ConvertFrom-Json

    # "ProgramFiles64Folder" et "ProgramFilesFolder" sont les seuls identifiants standards MSI
    # pour Program Files (le premier résout toujours vers le vrai dossier 64-bit, quelle que
    # soit la plateforme du package). Sans cette distinction, tout finissait mappé sur
    # "ProgramFilesFolder", qui pointe vers "Program Files (x86)" à l'installation.
    $isX64Os = [Environment]::Is64BitOperatingSystem
    $nativeProgramFilesId = if ($isX64Os) { "ProgramFiles64Folder" } else { "ProgramFilesFolder" }
    $roots = @(
        @{ Path = $env:ProgramFiles;         Id = $nativeProgramFilesId }
        @{ Path = ${env:ProgramFiles(x86)};  Id = "ProgramFilesFolder" }
        @{ Path = $env:ProgramData;          Id = "CommonAppDataFolder" }
        @{ Path = $env:LOCALAPPDATA;         Id = "LocalAppDataFolder" }
        @{ Path = $env:APPDATA;              Id = "AppDataFolder" }
    ) | Where-Object { $_.Path }

    function Get-RootMapping($fullPath) {
        foreach ($r in $roots) {
            if ($fullPath -like "$($r.Path)\*") {
                return @{ RootId = $r.Id; RelativePath = $fullPath.Substring($r.Path.Length + 1) }
            }
        }
        return $null
    }

    function Protect-MsiFormatted($text) {
        # Les champs "Formatted" de MSI (Key/Name/Value du Registry table) traitent [ ] comme des
        # références de propriété ("[ProductName]"). Une valeur contenant un [ ou ] littéral (ex:
        # une clé de registre Windows stockant du JSON) fait échouer light.exe avec ICE03. On échappe
        # selon la syntaxe MSI standard : "[" -> "[\[]", "]" -> "[\]]". Un caractère de remplacement
        # temporaire évite qu'un remplacement corrompe l'autre sur des textes avec les deux.
        if ($null -eq $text) { return $text }
        $placeholder = "`u{E000}"
        return $text.Replace('[', $placeholder).Replace(']', '[\]]').Replace($placeholder, '[\[]')
    }

    $trees = @{}
    $script:idCounter = 0
    function New-Id($prefix) {
        $script:idCounter++
        return "$prefix$($script:idCounter)"
    }

    $skippedFiles = 0
    $missingFiles = 0
    foreach ($f in $diff.NewFiles) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) {
            # Fichier disparu entre le scan et la compilation (souvent un fichier temporaire
            # d'une autre appli active pendant le snapshot, ex: leveldb d'une appli Electron).
            $missingFiles++
            continue
        }
        $mapping = Get-RootMapping $f
        if (-not $mapping) { $skippedFiles++; continue }
        if (-not $trees.ContainsKey($mapping.RootId)) {
            $trees[$mapping.RootId] = @{ Subdirs = @{}; Files = @() }
        }
        $parts = $mapping.RelativePath -split '\\'
        $node = $trees[$mapping.RootId]
        for ($i = 0; $i -lt $parts.Length - 1; $i++) {
            $part = $parts[$i]
            if (-not $node.Subdirs.ContainsKey($part)) {
                $node.Subdirs[$part] = @{ Subdirs = @{}; Files = @() }
            }
            $node = $node.Subdirs[$part]
        }
        $node.Files += $f
    }
    if ($skippedFiles -gt 0) {
        Write-Warning "$skippedFiles fichier(s) hors des racines standard ignorés. Ajoute-les manuellement si besoin."
    }
    if ($missingFiles -gt 0) {
        Write-Warning "$missingFiles fichier(s) du diff n'existent plus (probablement du bruit d'une autre appli active pendant le scan) : ignorés."
    }

    $componentRefs = New-Object System.Collections.Generic.List[string]

    function Build-DirectoryXml($node, $dirId, $indent, $is64) {
        $sb = New-Object System.Text.StringBuilder
        $pad = " " * $indent

        if ($node.Files.Count -gt 0) {
            $compId = New-Id "Comp_"
            $script:componentRefsLocal = $compId
            $componentRefs.Add($compId)
            # ICE80 : dès que le package est en Platform="x64" (cf plus bas), chaque composant
            # doit déclarer explicitement son Win64, sinon light.exe refuse de le lier.
            $win64Attr = if ($isX64Os) { if ($is64) { ' Win64="yes"' } else { ' Win64="no"' } } else { '' }
            [void]$sb.AppendLine("$pad<Component Id=`"$compId`" Guid=`"$([guid]::NewGuid())`"$win64Attr>")
            $first = $true
            foreach ($file in $node.Files) {
                $fileId = New-Id "File_"
                $escaped = [System.Security.SecurityElement]::Escape($file)
                $keyPathAttr = if ($first) { 'yes' } else { 'no' }
                $first = $false
                [void]$sb.AppendLine("$pad  <File Id=`"$fileId`" Source=`"$escaped`" KeyPath=`"$keyPathAttr`" />")
            }
            [void]$sb.AppendLine("$pad</Component>")
        }

        foreach ($subName in $node.Subdirs.Keys) {
            $subId = New-Id "Dir_"
            [void]$sb.AppendLine("$pad<Directory Id=`"$subId`" Name=`"$([System.Security.SecurityElement]::Escape($subName))`">")
            [void]$sb.Append((Build-DirectoryXml $node.Subdirs[$subName] $subId ($indent + 2) $is64))
            [void]$sb.AppendLine("$pad</Directory>")
        }

        return $sb.ToString()
    }

    $rootDirsXml = New-Object System.Text.StringBuilder
    foreach ($rootId in $trees.Keys) {
        [void]$rootDirsXml.AppendLine("        <Directory Id=`"$rootId`">")
        [void]$rootDirsXml.Append((Build-DirectoryXml $trees[$rootId] $rootId 10 ($rootId -eq "ProgramFiles64Folder")))
        [void]$rootDirsXml.AppendLine("        </Directory>")
    }

    $registryXml = New-Object System.Text.StringBuilder
    $regEntries = @{}
    foreach ($p in @($diff.NewRegistryKeys.PSObject.Properties)) { $regEntries[$p.Name] = $p.Value }
    foreach ($p in @($diff.ChangedRegistryKeys.PSObject.Properties)) { $regEntries[$p.Name] = $p.Value }

    foreach ($keyEntry in $regEntries.GetEnumerator()) {
        $keyPath = $keyEntry.Key
        if ($keyPath -like "HKEY_LOCAL_MACHINE*") { $root = "HKLM"; $sub = $keyPath -replace '^HKEY_LOCAL_MACHINE\\', '' }
        elseif ($keyPath -like "HKEY_CURRENT_USER*") { $root = "HKCU"; $sub = $keyPath -replace '^HKEY_CURRENT_USER\\', '' }
        else { continue }
        $subEscaped = [System.Security.SecurityElement]::Escape((Protect-MsiFormatted $sub))

        $values = @($keyEntry.Value.PSObject.Properties)
        if ($values.Count -eq 0) { continue }

        # Un composant par clé, avec la première valeur en KeyPath : MSI n'autorise qu'un seul
        # keypath par composant, et candle.exe échoue si plusieurs RegistryValue sont ambigus.
        # Win64="yes" : le scan lit la vue registre 64-bit native (HKLM\SOFTWARE), donc sans ce
        # marquage Windows Installer écrirait dans la vue redirigée WOW6432Node au lieu du bon endroit.
        $regWin64Attr = if ($isX64Os) { ' Win64="yes"' } else { '' }
        $regCompId = New-Id "CompReg_"
        [void]$registryXml.AppendLine("        <Component Id=`"$regCompId`" Guid=`"$([guid]::NewGuid())`" Directory=`"TARGETDIR`"$regWin64Attr>")
        $first = $true
        foreach ($val in $values) {
            $valId = New-Id "Reg_"
            $name = [System.Security.SecurityElement]::Escape((Protect-MsiFormatted $val.Name))
            $data = [System.Security.SecurityElement]::Escape((Protect-MsiFormatted "$($val.Value)"))
            $keyPathAttr = if ($first) { 'yes' } else { 'no' }
            $first = $false
            [void]$registryXml.AppendLine("          <RegistryValue Id=`"$valId`" Root=`"$root`" Key=`"$subEscaped`" Name=`"$name`" Value=`"$data`" Type=`"string`" KeyPath=`"$keyPathAttr`" />")
        }
        [void]$registryXml.AppendLine("        </Component>")
        $componentRefs.Add($regCompId)
    }

    $componentRefsXml = ($componentRefs | ForEach-Object { "      <ComponentRef Id=`"$_`" />" }) -join "`n"
    $platformAttr = if ($isX64Os) { ' Platform="x64"' } else { '' }

    $wxs = @"
<?xml version="1.0" encoding="UTF-8"?>
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product Id="*" Name="$ProductName" Language="1036" Version="$Version"
           Manufacturer="$Manufacturer" UpgradeCode="$UpgradeCode" Codepage="UTF-8">

    <Package InstallerVersion="500" Compressed="yes" InstallScope="perMachine"$platformAttr />

    <MajorUpgrade DowngradeErrorMessage="Une version plus récente de [ProductName] est déjà installée." />
    <MediaTemplate EmbedCab="yes" />

    <Directory Id="TARGETDIR" Name="SourceDir">
$rootDirsXml
    </Directory>

$registryXml

    <Feature Id="MainFeature" Title="$ProductName" Level="1">
$componentRefsXml
    </Feature>
  </Product>
</Wix>
"@

    $wxs | Out-File -FilePath $OutputWxs -Encoding utf8
    Write-Host "Fichier WiX généré : $OutputWxs" -ForegroundColor Green
    Write-Host "UpgradeCode utilisé (à conserver pour les prochaines versions) : $UpgradeCode" -ForegroundColor Yellow
}

function Find-WixBinPath {
    <#
    .SYNOPSIS
        Localise le dossier bin de WiX Toolset v3 (candle.exe/light.exe) : d'abord dans le PATH,
        puis dans les emplacements d'installation standards (l'installeur WiX v3 ne modifie pas le PATH).
    #>
    $fromPath = (Get-Command candle.exe -ErrorAction SilentlyContinue).Source
    if ($fromPath) { return Split-Path $fromPath -Parent }

    $searchRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
    foreach ($root in $searchRoots) {
        $found = Get-ChildItem -Path $root -Directory -Filter "WiX Toolset v3*" -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            ForEach-Object { Join-Path $_.FullName "bin" } |
            Where-Object { Test-Path (Join-Path $_ "candle.exe") } |
            Select-Object -First 1
        if ($found) { return $found }
    }
    return $null
}

function Invoke-WixCompile {
    <#
    .SYNOPSIS
        Compile un .wxs en .msi via candle.exe/light.exe (détection auto de WiX, logs détaillés).
        Retourne le chemin du .msi généré, ou $null en cas d'échec.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$WxsFile,
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [string]$WixBinPath = $null
    )

    Write-Host "`n=== Compilation automatique (candle.exe / light.exe) ===" -ForegroundColor Magenta
    $resolvedWixBinPath = if ($WixBinPath) { $WixBinPath } else { Find-WixBinPath }
    $candle = if ($resolvedWixBinPath) { Join-Path $resolvedWixBinPath "candle.exe" }
    $light  = if ($resolvedWixBinPath) { Join-Path $resolvedWixBinPath "light.exe" }

    if (-not $candle -or -not (Test-Path $candle) -or -not $light -or -not (Test-Path $light)) {
        Write-Warning "candle.exe/light.exe introuvables. Installe le WiX Toolset v3 (https://wixtoolset.org/releases/) ou passe -WixBinPath."
        return $null
    }

    $wixobj    = Join-Path $WorkDir "Product.wixobj"
    $msi       = Join-Path $WorkDir "Product.msi"
    $candleLog = Join-Path $WorkDir "candle.log"
    $lightLog  = Join-Path $WorkDir "light.log"

    & $candle $WxsFile -out $wixobj *> $candleLog
    $candleExit = $LASTEXITCODE
    & $light $wixobj -out $msi *> $lightLog
    $lightExit = $LASTEXITCODE

    if (Test-Path $msi) {
        Write-Host "`nMSI généré : $msi" -ForegroundColor Green
        return $msi
    } else {
        Write-Warning "La compilation semble avoir échoué (candle exit=$candleExit, light exit=$lightExit)."
        Write-Host "--- candle.exe ($candleLog) ---" -ForegroundColor DarkGray
        Get-Content $candleLog -ErrorAction SilentlyContinue | Write-Host
        Write-Host "--- light.exe ($lightLog) ---" -ForegroundColor DarkGray
        Get-Content $lightLog -ErrorAction SilentlyContinue | Write-Host
        return $null
    }
}

function New-WrapperMsi {
    <#
    .SYNOPSIS
        Génère un MSI "wrapper" qui embarque l'installeur original et le lance silencieusement
        via une CustomAction, au lieu de rejouer un diff fichiers/registre.

        Nécessaire pour les installeurs asynchrones/auto-extractibles (Squirrel/Electron :
        Discord, Slack, VS Code, Element...) qui s'installent par utilisateur et où l'extraction
        réelle des fichiers a lieu après la fin du processus d'installation silencieuse : capturer
        un diff avant/après ne donne rien d'exploitable pour ce genre d'appli.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallerPath,
        [string[]]$InstallerArguments = @(),
        [Parameter(Mandatory = $true)][string]$ProductName,
        [Parameter(Mandatory = $true)][string]$Manufacturer,
        [string]$Version = "1.0.0",
        [string]$UpgradeCode = [guid]::NewGuid().ToString(),
        [Parameter(Mandatory = $true)][string]$OutputWxs
    )

    if (-not (Test-Path $InstallerPath)) {
        throw "Installeur introuvable : $InstallerPath"
    }
    $installerFullPath = (Resolve-Path $InstallerPath).Path

    $exeCommand = ($InstallerArguments | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) -join ' '

    $installerPathEscaped = [System.Security.SecurityElement]::Escape($installerFullPath)
    $exeCommandEscaped    = [System.Security.SecurityElement]::Escape($exeCommand)
    $productNameEscaped   = [System.Security.SecurityElement]::Escape($ProductName)
    $manufacturerEscaped  = [System.Security.SecurityElement]::Escape($Manufacturer)
    $markerKey            = [System.Security.SecurityElement]::Escape("SOFTWARE\$Manufacturer\$ProductName")

    $wxs = @"
<?xml version="1.0" encoding="UTF-8"?>
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product Id="*" Name="$productNameEscaped" Language="1036" Version="$Version"
           Manufacturer="$manufacturerEscaped" UpgradeCode="$UpgradeCode" Codepage="UTF-8">

    <Package InstallerVersion="500" Compressed="yes" InstallScope="perMachine" />

    <MajorUpgrade DowngradeErrorMessage="Une version plus récente de [ProductName] est déjà installée." />
    <MediaTemplate EmbedCab="yes" />

    <Directory Id="TARGETDIR" Name="SourceDir" />

    <Binary Id="EmbeddedInstaller" SourceFile="$installerPathEscaped" />

    <Component Id="CompMarker" Guid="$([guid]::NewGuid())" Directory="TARGETDIR">
      <RegistryValue Root="HKLM" Key="$markerKey" Name="Version" Value="$Version" Type="string" KeyPath="yes" />
      <RegistryValue Root="HKLM" Key="$markerKey" Name="WrappedInstaller" Value="$installerPathEscaped" Type="string" />
    </Component>

    <CustomAction Id="RunEmbeddedInstaller" BinaryKey="EmbeddedInstaller" ExeCommand="$exeCommandEscaped" Execute="deferred" Impersonate="no" Return="check" />

    <InstallExecuteSequence>
      <Custom Action="RunEmbeddedInstaller" After="InstallFiles">NOT Installed</Custom>
    </InstallExecuteSequence>

    <Feature Id="MainFeature" Title="$productNameEscaped" Level="1">
      <ComponentRef Id="CompMarker" />
    </Feature>
  </Product>
</Wix>
"@

    $wxs | Out-File -FilePath $OutputWxs -Encoding utf8
    Write-Host "Fichier WiX (wrapper) généré : $OutputWxs" -ForegroundColor Green
    Write-Host "UpgradeCode utilisé (à conserver pour les prochaines versions) : $UpgradeCode" -ForegroundColor Yellow
}

function Invoke-ExeWrapperToMsi {
    <#
    .SYNOPSIS
        Orchestrateur pour le mode "wrapper" : génère un MSI qui embarque et lance l'installeur
        original silencieusement, sans capture de diff. Pour les apps Squirrel/Electron ou tout
        installeur dont le repackage classique (New-SystemSnapshot/Compare-SystemSnapshots) ne
        capture rien d'exploitable.

    .EXAMPLE
        Invoke-ExeWrapperToMsi -InstallerPath "C:\Installers\Element Setup.exe" `
            -InstallerArguments "-s" -ProductName "Element" -Manufacturer "IT Service" `
            -Version "1.12.24" -WorkDir "C:\Repack\Element" -AutoCompile
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallerPath,
        [string[]]$InstallerArguments = @(),
        [Parameter(Mandatory = $true)][string]$ProductName,
        [Parameter(Mandatory = $true)][string]$Manufacturer,
        [string]$Version = "1.0.0",
        [string]$UpgradeCode = [guid]::NewGuid().ToString(),
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [switch]$AutoCompile,
        [string]$WixBinPath = $null
    )

    if (-not (Test-Path $WorkDir)) { New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null }
    $wxsFile = Join-Path $WorkDir "Product.wxs"

    Write-Host "`n=== [1/2] Génération du fichier WiX (wrapper) ===" -ForegroundColor Magenta
    New-WrapperMsi -InstallerPath $InstallerPath -InstallerArguments $InstallerArguments `
        -ProductName $ProductName -Manufacturer $Manufacturer -Version $Version `
        -UpgradeCode $UpgradeCode -OutputWxs $wxsFile

    $msi = $null
    if ($AutoCompile) {
        Write-Host "`n=== [2/2] Compilation ===" -ForegroundColor Magenta
        $msi = Invoke-WixCompile -WxsFile $wxsFile -WorkDir $WorkDir -WixBinPath $WixBinPath
    } else {
        Write-Host "`nCompile ensuite manuellement avec :" -ForegroundColor Cyan
        Write-Host "  candle.exe `"$wxsFile`" -out Product.wixobj"
        Write-Host "  light.exe Product.wixobj -out Product.msi"
    }

    return @{
        WxsFile     = $wxsFile
        MsiFile     = $msi
        UpgradeCode = $UpgradeCode
    }
}

function Invoke-ExeToMsiRepackage {
    <#
    .SYNOPSIS
        Orchestrateur complet : snapshot avant -> installation -> snapshot après
        -> diff -> génération .wxs -> (optionnel) compilation .msi.
        Se lance directement sur la machine de référence (pas besoin de VM),
        mais lance-le sur une machine "propre"/peu chargée pour limiter le bruit
        capturé par accident (mises à jour, autres logiciels en cours d'exécution...).

    .EXAMPLE
        Invoke-ExeToMsiRepackage -InstallerPath "C:\Installers\SumatraPDF-installer.exe" `
            -InstallerArguments "-s","-all-users" `
            -ProductName "SumatraPDF" -Manufacturer "MonEntreprise" -Version "3.5.2" `
            -WorkDir "C:\Repack\SumatraPDF" -AutoCompile
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallerPath,
        [string[]]$InstallerArguments = @(),
        [Parameter(Mandatory = $true)][string]$ProductName,
        [Parameter(Mandatory = $true)][string]$Manufacturer,
        [string]$Version = "1.0.0",
        [string]$UpgradeCode = [guid]::NewGuid().ToString(),
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [switch]$AutoCompile,
        [string]$WixBinPath = $null
    )

    if (-not (Test-Path $WorkDir)) { New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null }

    $beforeFile = Join-Path $WorkDir "before.json"
    $afterFile  = Join-Path $WorkDir "after.json"
    $diffFile   = Join-Path $WorkDir "diff.json"
    $wxsFile    = Join-Path $WorkDir "Product.wxs"

    Write-Host "`n=== [1/5] Snapshot AVANT installation ===" -ForegroundColor Magenta
    New-SystemSnapshot -OutputFile $beforeFile

    Write-Host "`n=== [2/5] Exécution de l'installeur ===" -ForegroundColor Magenta
    Write-Host "  $InstallerPath $($InstallerArguments -join ' ')"
    $proc = Start-Process -FilePath $InstallerPath -ArgumentList $InstallerArguments -Wait -PassThru
    Write-Host "  Code de sortie : $($proc.ExitCode)"

    Write-Host "`n=== [3/5] Snapshot APRÈS installation ===" -ForegroundColor Magenta
    New-SystemSnapshot -OutputFile $afterFile

    Write-Host "`n=== [4/5] Calcul du diff ===" -ForegroundColor Magenta
    Compare-SystemSnapshots -Before $beforeFile -After $afterFile -OutputFile $diffFile
    Write-Host "`n>>> Le bruit système courant (temp, MRU, caches) a été filtré automatiquement. Relis quand même $diffFile si besoin avant de continuer. <<<" -ForegroundColor Yellow

    Write-Host "`n=== [5/5] Génération du fichier WiX ===" -ForegroundColor Magenta
    New-WxsFromDiff -DiffFile $diffFile -OutputWxs $wxsFile -ProductName $ProductName `
        -Manufacturer $Manufacturer -Version $Version -UpgradeCode $UpgradeCode

    if ($AutoCompile) {
        $null = Invoke-WixCompile -WxsFile $wxsFile -WorkDir $WorkDir -WixBinPath $WixBinPath
    } else {
        Write-Host "`nCompile ensuite manuellement avec :" -ForegroundColor Cyan
        Write-Host "  candle.exe `"$wxsFile`" -out Product.wixobj"
        Write-Host "  light.exe Product.wixobj -out Product.msi"
    }

    return @{
        BeforeSnapshot = $beforeFile
        AfterSnapshot  = $afterFile
        DiffFile       = $diffFile
        WxsFile        = $wxsFile
        UpgradeCode    = $UpgradeCode
    }
}

Export-ModuleMember -Function New-SystemSnapshot, Compare-SystemSnapshots, New-WxsFromDiff, Invoke-ExeToMsiRepackage, New-WrapperMsi, Invoke-ExeWrapperToMsi