# ExeToMsiRepackager

Outil PowerShell qui repackage des installeurs `.exe` en `.msi`, pour les
déployer avec `msiexec /i /qn` (FOG, GPO, SCCM, Intune, etc.) sur des
logiciels dont l'exe pose problème dans ces pipelines (fenêtre invisible,
window station non accessible en contexte SYSTEM non-interactif, installeur
asynchrone/auto-extractible, etc.) alors que le format MSI fonctionne de
façon fiable.

Deux modes selon le type d'installeur :

- **Repack** (par défaut) : capture l'état du système avant/après
  l'installation (fichiers, registre, raccourcis, entrée de désinstallation),
  calcule le diff, génère un fichier source **WiX** (`.wxs`) et le compile en
  `.msi`. Fonctionne bien pour les installeurs classiques et synchrones
  (NSIS, Inno Setup, installeurs "maison"...) qui écrivent directement leurs
  fichiers/registre et se terminent une fois l'installation réellement finie.
- **Wrapper** : génère un `.msi` qui embarque l'installeur original et le
  lance silencieusement via une `CustomAction` pendant l'installation, sans
  capturer de diff. Nécessaire pour les apps **Electron/Squirrel** (Discord,
  Slack, VS Code, Element, WhatsApp Desktop, GitHub Desktop...) : ces
  installeurs s'installent par utilisateur (`%LocalAppData%`) et extraient
  les vrais fichiers de façon asynchrone après la fin du processus
  d'installation silencieuse — un diff avant/après ne capture donc rien
  d'exploitable pour ce type d'appli.

Pas besoin de VM : le script peut tourner directement sur une machine de
référence.

## Pré-requis

- PowerShell exécuté **en administrateur**
- [WiX Toolset v3](https://wixtoolset.org/releases/) installé sur la machine
  où tu compiles le `.msi` (gratuit, licence MIT, aucune activation
  nécessaire). Le script détecte automatiquement `candle.exe`/`light.exe`
  dans le `PATH` ou dans le dossier d'installation standard
  (`Program Files (x86)\WiX Toolset v3.x\bin`) — pas besoin de modifier le
  `PATH` toi-même.
  - Ne pas confondre avec **WiX v4+/v7**, qui utilise un tout autre outil
    (`wix.exe build`) et un schéma `.wxs` incompatible avec ce que ce projet
    génère, et qui exige d'accepter une licence "Open Source Maintenance Fee"
    avant de pouvoir compiler.

## Structure du projet

```
ExeToMsiRepackager/
├── RepackEXEtoMSI.psm1   Module principal (toutes les fonctions)
├── Repackage.ps1         Point d'entrée interactif
├── Installers/           Dépose tes .exe ici (créé automatiquement)
├── Repack/               Sorties générées, un sous-dossier par produit (créé automatiquement)
└── README.md
```

`Installers/` et `Repack/` sont relatifs à l'emplacement du script
(`$PSScriptRoot`), pas au dossier courant du terminal — tout reste au même
endroit peu importe d'où tu lances `Repackage.ps1`.

> Si tu mets ce dépôt sur GitHub, ajoute un `.gitignore` excluant au minimum
> `Installers/*.exe`, `Repack/`, et tout `*.msi`/`*.log` — les installeurs
> et les artefacts générés (les snapshots `before.json`/`after.json` peuvent
> peser plusieurs centaines de Mo) n'ont rien à faire dans l'historique git.

## Utilisation rapide (interactif)

```powershell
.\Repackage.ps1
```

Le script :
1. Liste les `.exe` trouvés dans `Installers\` et demande lequel utiliser
2. Demande le mode (**Repack** ou **Wrapper**, voir plus haut)
3. Demande le nom du produit, la version, les arguments d'installation
   silencieuse (ex: `-s -all-users`)
4. Demande si c'est une mise à jour (réutiliser un `UpgradeCode` existant)
   ou un nouveau produit
5. Demande si tu veux compiler automatiquement en `.msi`

`Manufacturer` est fixé à `"IT Service"` par défaut (modifiable via
`-Manufacturer` si besoin, sans prompt). Le dossier de travail est
automatiquement `Repack\<NomDuProduit>\`.

Chaque étape longue (scan fichiers, scan registre, calcul du diff) affiche
une barre de progression — utile pour les gros disques où le scan complet
peut prendre jusqu'à une minute ou plus.

### Utilisation non-interactive

Tous les paramètres restent utilisables en ligne de commande pour sauter les
prompts (utile en script/CI) :

```powershell
.\Repackage.ps1 -InstallerPath ".\Installers\SumatraPDF-installer.exe" `
    -InstallerArguments "-s","-all-users" `
    -ProductName "SumatraPDF" -Version "3.6.1" `
    -Mode Repack -AutoCompile
```

```powershell
.\Repackage.ps1 -InstallerPath ".\Installers\Element Setup.exe" `
    -InstallerArguments "-s" `
    -ProductName "Element" -Version "1.12.24" `
    -Mode Wrapper -AutoCompile
```

### Mise à jour d'une version déjà repackagée

Réutilise le **même `UpgradeCode`** (affiché à la fin de chaque run) pour que
`msiexec` traite bien les runs suivants comme des mises à jour du même
produit, pas comme des produits différents :

```powershell
.\Repackage.ps1 -InstallerPath ".\Installers\SumatraPDF-3.7-install.exe" `
    -InstallerArguments "-s","-all-users" `
    -ProductName "SumatraPDF" -Version "3.7.0" `
    -UpgradeCode "12345678-1234-1234-1234-123456789012" `
    -AutoCompile
```

## Filtrage automatique du bruit système (mode Repack)

Le diff avant/après filtre automatiquement le bruit sans rapport avec
l'installeur avant de générer le `.wxs` :

- **Fichiers** : dossiers temporaires, caches navigateur (`INetCache`,
  `WebCache`), rapports d'erreur Windows (`WER`, `CrashDumps`), `Prefetch`,
  `Thumbs.db`, fichiers verrous Office (`~$...`), stockage
  LevelDB/IndexedDB d'apps Electron actives en arrière-plan pendant le scan
  (`Local Storage\leveldb`, `IndexedDB`, `Service Worker`, `GPUCache`...),
  cache d'icônes Windows.
- **Registre** : historiques MRU (`RecentDocs`, `RunMRU`, `TypedPaths`,
  `BagMRU`), `UserAssist`, `MuiCache`, compteurs d'usage installeur,
  `AppCompatFlags`, historique de recherche, bookkeeping Windows
  (`AppListBackup`, `UFH`, `VFUProvider`, `DiagTrack`, cache cloud).

Le nombre d'éléments filtrés est affiché à l'étape "Diff". Un fichier qui a
disparu entre le scan et la compilation (autre appli active pendant le
snapshot) est ignoré avec un avertissement plutôt que de faire échouer la
compilation.

Ces filtres sont des paramètres (`-FileExcludePatterns` /
`-RegistryExcludePatterns` sur `Compare-SystemSnapshots`) et peuvent être
étendus si besoin.

## Utilisation avancée (fonction par fonction)

```powershell
Import-Module .\RepackEXEtoMSI.psm1

New-SystemSnapshot -OutputFile C:\Repack\before.json

# ... installe le .exe manuellement ici avec ses arguments silencieux ...

New-SystemSnapshot -OutputFile C:\Repack\after.json
Compare-SystemSnapshots -Before C:\Repack\before.json -After C:\Repack\after.json -OutputFile C:\Repack\diff.json

# -> relis diff.json si besoin (le bruit système courant est déjà filtré)

New-WxsFromDiff -DiffFile C:\Repack\diff.json -OutputWxs C:\Repack\Product.wxs `
    -ProductName "MonLogiciel" -Manufacturer "MonEntreprise" -Version "1.0.0"

Invoke-WixCompile -WxsFile C:\Repack\Product.wxs -WorkDir C:\Repack
```

Mode wrapper, fonction par fonction :

```powershell
New-WrapperMsi -InstallerPath "C:\Installers\Element Setup.exe" -InstallerArguments "-s" `
    -ProductName "Element" -Manufacturer "MonEntreprise" -Version "1.12.24" `
    -OutputWxs "C:\Repack\Element\Product.wxs"

Invoke-WixCompile -WxsFile "C:\Repack\Element\Product.wxs" -WorkDir "C:\Repack\Element"
```

Compilation manuelle (sans `Invoke-WixCompile`) :
```powershell
candle.exe C:\Repack\Product.wxs -out C:\Repack\Product.wixobj
light.exe C:\Repack\Product.wixobj -out C:\Repack\Product.msi
```

## Test du MSI généré

```powershell
msiexec /i Product.msi /l*v install.log
```

Regarde `install.log` en cas de doute — notamment pour confirmer que les
fichiers ont bien été copiés au bon endroit (`C:\Program Files\...`, pas
`Program Files (x86)` par erreur) et que la `CustomAction` du mode wrapper
s'est bien exécutée.

## Limites à connaître

- **Mode Repack** : les installeurs avec des actions dynamiques complexes
  (téléchargement de composants pendant l'install, pilotes, services avec
  paramètres spécifiques, tâches planifiées) ne seront pas fidèlement
  recréés par un simple diff avant/après : il faut compléter le `.wxs` à la
  main (WiX a des éléments dédiés : `ServiceInstall`, `ServiceControl`,
  etc.)
- **Mode Repack** : ne fonctionne pas pour les installeurs Electron/Squirrel
  (installation par utilisateur + extraction asynchrone) — utilise le mode
  **Wrapper** pour ceux-là.
- Le scan registre couvre `HKLM:\SOFTWARE` et `HKCU:\SOFTWARE`. Un logiciel
  qui écrit ailleurs (ex. `HKLM:\SYSTEM` pour un pilote) demandera un ajout
  manuel.
- Une valeur de registre dont la clé dépasse la longueur max d'une colonne
  MSI (255 caractères) déclenche un avertissement `ICE03` à la compilation
  (`light.exe`) — la clé est tronquée par Windows Installer plutôt que de
  faire échouer le build ; à vérifier au cas par cas si le logiciel repose
  dessus.
- Capturer directement sur une machine "vivante" (sans VM) peut introduire
  du bruit si d'autres processus tournent en même temps (Windows Update,
  autre installation, appli Electron ouverte...) ; le filtrage automatique
  couvre les cas les plus courants mais relis `diff.json` pour les logiciels
  sensibles.
- Bien adapté aux logiciels simples et portables (comme SumatraPDF) ; plus
  hasardeux sur des suites complexes (Office, suites Adobe, etc.).

## Pourquoi ça marche là où l'exe échoue dans certains pipelines de déploiement

`msiexec.exe` est le point d'entrée du service Windows Installer, conçu pour
tourner dans n'importe quel contexte (SYSTEM, session non interactive, sans
window station). Un `.exe` classique (NSIS, Inno Setup, Squirrel...), même
avec un switch silencieux qui fonctionne en session interactive, peut
échouer silencieusement si son processus tente d'accéder à un
bureau/window station non disponible dans un contexte d'exécution non
interactif — d'où l'intérêt de repackager en MSI pour les pipelines
d'automatisation (FOG, GPO, SCCM, Intune...).
