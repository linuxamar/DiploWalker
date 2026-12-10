# ---------------------------------------------------------------------------
#  pipeline.ps1  –  Build, tests et publication self-contained (Release)
# ---------------------------------------------------------------------------
#  Structure de sortie :
#    ./publish/WindowsServices/<platform>/<projet>/
#
#  Usage :
#    .\pipeline.ps1                  # publie x64 + x86
#    .\pipeline.ps1 -Platform x64   # publie x64 uniquement
#    .\pipeline.ps1 -Restore         # restaure les packages NuGet en 1er
#    .\pipeline.ps1 -Clean           # supprime bin/ obj/ avant publication
#    .\pipeline.ps1 -DoTests         # lance uniquement les tests
#    .\pipeline.ps1 -DoTests -NoSignTests   # tests sans signer les binaires
#    .\pipeline.ps1 -DoPublish       # publie uniquement (sans tests)
#    .\pipeline.ps1 -DoPublish -SignCert C:\certs\code.pfx -SignPassword "***"
#    .\pipeline.ps1 -DoPublish -SignThumbprint <SHA1-du-certificat>
#    .\pipeline.ps1 -DoPublish -TimestampUrl http://timestamp.digicert.com
# ---------------------------------------------------------------------------

[CmdletBinding()]
param(
    [ValidateSet("x64", "x86")]
    [string]$Platform,
    [switch]$Restore,
    [switch]$Clean,
    [switch]$DoTests,
    [switch]$DoPublish,
    [string]$SignCert,
    [string]$SignPassword,
    [string]$SignThumbprint,
    [string]$TimestampUrl,
    [string]$TestLogDir,
    [switch]$NoSignTests
)

# -DoTests et -DoPublish peuvent être combinés :
#   -DoTests -DoPublish  → tests d'abord, puis publication si tests réussis
#   -DoTests             → tests uniquement
#   -DoPublish           → publication uniquement
#   (aucun flag)         → rien, affiche l'aide

$ErrorActionPreference = "Stop"

# Configuration TLS 1.2+ pour éviter les erreurs SSL lors des opérations réseau
# (dotnet restore, téléchargements, etc.) dans les conteneurs Windows
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072

# Encodage UTF-8 de la sortie console : les accents français (é, è, ✓, ═…)
# restent lisibles dans Windows Terminal et les journaux capturés,
# quelle que soit la page de codes OEM (CP850/CP437) par défaut.
try {
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
    $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
} catch {
    # Console redirigée ou encodage non modifiable : on continue tel quel.
}

if (-not $DoTests -and -not $DoPublish -and -not $Clean -and -not $Restore) {
    Write-Host "Usage : .\pipeline.ps1 [-Clean] [-Restore] [-DoTests] [-DoPublish] [-Platform x64|x86]" -ForegroundColor Yellow
    Write-Host "  -Clean      supprime bin/ obj/ avant publication"
    Write-Host "  -Restore    restaure les packages NuGet en 1er"
    Write-Host "  -DoTests    lance les tests unitaires uniquement"
    Write-Host "  -DoPublish  lance la publication uniquement"
    Write-Host "  -TestLogDir dossier où journaliser la sortie de chaque projet de test"
    Write-Host ""
    Write-Host "  Exemples :"
    Write-Host "    .\pipeline.ps1 -DoTests -DoPublish   # tests puis publication"
    Write-Host "    .\pipeline.ps1 -Clean -Restore -DoPublish  # nettoyage, restauration, publication"
    exit 0
}

# --- Configuration --------------------------------------------------------

$Projects = @(
    "DiploWalker.Container",
    "DiploWalker.Volume",
    "DiploWalker.Network",
    "DiploWalker.Installer",
    "DiploWalker.Abstractions",
    "DiploWalker.Contracts",
    "DiploWalker.Grpc",
    "DiploWalker.Cli"
)

$Platforms = if ($Platform) { @($Platform) } else { @("x64", "x86") }

# Hôte d'exécution : la signature forte F# et une partie de la suite de tests
# dépendent de Windows. `$env:OS` vaut "Windows_NT" sur tous les hôtes Windows
# (Windows PowerShell comme PowerShell 7) et n'est pas défini ailleurs.
$onWindows    = $env:OS -eq "Windows_NT"
$hostPlatform = if ($onWindows) { "Windows" } else { "Unix" }

$PublishRoot = Join-Path (Join-Path $PSScriptRoot "publish") "WindowsServices"

# --- Fonction utilitaire --------------------------------------------------

function Publish-Project {
    param(
        [string]$ProjectName,
        [string]$Plat
    )

    $projectPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "src") $ProjectName) "$ProjectName.fsproj"
    $outputDir   = Join-Path (Join-Path $PublishRoot $Plat) $ProjectName

    if (-not (Test-Path $projectPath)) {
        # fallback .csproj (DiploWalker.Grpc ou futurs projets C#)
        $projectPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "src") $ProjectName) "$ProjectName.csproj"
    }

    if (-not (Test-Path $projectPath)) {
        Write-Warning "Projet introuvable : $projectPath — ignoré."
        return
    }

    $rid = "win-$Plat"

    # Horodatage Authenticode facultatif, transmis à Directory.Build.targets.
    # Sans lui, signtool signe sans "/tr" : la signature est considérée comme
    # expiree par le systeme a la premiere rotation de la cle signataire.
    $extraPublishArgs = @()
    if ($TimestampUrl) {
        Write-Host "  Horodatage : $TimestampUrl"
        $extraPublishArgs = @("-p:DiploWalkerCodeSigningTimestampUrl=$TimestampUrl")
    }

    Write-Host ""
    Write-Host "═══ $ProjectName  ($Plat) ═══" -ForegroundColor Cyan
    Write-Host "  Source  : $projectPath"
    Write-Host "  RID     : $rid"
    Write-Host "  Sortie  : $outputDir"

    dotnet publish $projectPath `
        --configuration Release `
        --output $outputDir `
        --self-contained true `
        -r $rid `
        -p:Platform=$Plat `
        -p:PublishTrimmed=false `
        -p:PublishSingleFile=false `
        -p:IncludeNativeLibrariesForSelfExtract=true `
        -p:DebugType=None `
        -p:DebugSymbols=false `
        @extraPublishArgs

    if ($LASTEXITCODE -ne 0) {
        throw "Échec de la publication de $ProjectName ($Plat)."
    }

    Write-Host "  ✓ OK" -ForegroundColor Green
}

# --- Point d'entrée -------------------------------------------------------

$timer = [System.Diagnostics.Stopwatch]::StartNew()

# --- Calcul total étapes pour progression ----------------------------------

$runTests   = $DoTests.IsPresent
$runPublish = $DoPublish.IsPresent

$testProjects = @(
    "DiploWalker.Abstractions.Tests",
    "DiploWalker.Container.Tests",
    "DiploWalker.Volume.Tests",
    "DiploWalker.Network.Tests",
    "DiploWalker.Core.Tests",
    "DiploWalker.Installer.Tests",
    "DiploWalker.Disk.Tests",
    "DiploWalker.Cli.Tests",
    "DiploWalker.Gui.Tests",
    "DiploWalker.Integration.Tests"
)

$totalSteps = 0
if ($Clean)   { $totalSteps++ }
if ($Restore) { $totalSteps++ }
if ($runTests)   { $totalSteps += $testProjects.Count }
if ($runPublish) { $totalSteps += $Platforms.Count * $Projects.Count }
$currentStep = 0

# --- Nettoyage bin/obj (optionnel) -----------------------------------------

if ($Clean) {
    $currentStep++
    Write-Host ""
    Write-Host "═══ Nettoyage bin/ obj/ ═══" -ForegroundColor Cyan
    Write-Progress -Id 1 -Activity "Publication DiploWalker" -Status "Nettoyage..." -PercentComplete (($currentStep / $totalSteps) * 100)
    $dirs = @("src", "tests")
    foreach ($dir in $dirs) {
        $base = Join-Path $PSScriptRoot $dir
        if (Test-Path $base) {
            Get-ChildItem -Path $base -Directory | ForEach-Object {
                foreach ($sub in @("bin", "obj")) {
                    $path = Join-Path $_.FullName $sub
                    if (Test-Path $path) {
                        Write-Host "  Suppression : $path"
                        Remove-Item -Path $path -Recurse -Force
                    }
                }
            }
        }
    }
    Write-Host "  ✓ Nettoyage terminé." -ForegroundColor Green
}

# --- Restauration NuGet (optionnel) ----------------------------------------

if ($Restore) {
    $currentStep++
    Write-Host ""
    Write-Host "═══ Restauration NuGet ═══" -ForegroundColor Cyan
    Write-Progress -Id 1 -Activity "Publication DiploWalker" -Status "Restauration NuGet..." -PercentComplete (($currentStep / $totalSteps) * 100)
    $solutionPath = Join-Path $PSScriptRoot "DiploWalker.slnx"
    if (-not (Test-Path $solutionPath)) {
        $solutionPath = Join-Path $PSScriptRoot "DiploWalker.sln"
    }
    dotnet restore $solutionPath
    if ($LASTEXITCODE -ne 0) {
        throw "Échec de la restauration NuGet."
    }
    Write-Host "  ✓ Restauration terminée." -ForegroundColor Green
}

# --- Tests unitaires (avant publication) -----------------------------------

if ($runTests) {
    Write-Host "═══ Tests unitaires ═══" -ForegroundColor Cyan

    # Signature désactivée pendant les tests (-NoSignTests) : voir la
    # construction de $testArgs plus bas.

    # Libère les verrous de fichiers de sortie (obj/bin) détenus par les
    # serveurs MSBuild / compilateur laissés par des exécutions précédentes.
    # Sans cela, `dotnet test` peut échouer en cascade sur une collision de
    # remplacement de fichier (System.IO.FileSystem.ReplaceFile).
    Write-Host "  ▸ Arrêt des serveurs de compilation..." -ForegroundColor Yellow
    dotnet build-server shutdown | Out-Null
    Write-Host "  ✓ Serveurs de compilation arrêtés." -ForegroundColor Green

    # Une restauration complète de la solution est requise avant de tester :
    # après un -Clean, les assets (obj/project.assets.json) ont été purgés et
    # une restauration projet par projet échoue sur les références croisées
    # (code de sortie 5, « Zéro tests exécutés »). Restaurer la solution
    # entière rend `-DoTests` autonome dans n'importe quelle console.
    if (-not $Restore) {
        Write-Host "  ▸ Restauration NuGet de la solution..." -ForegroundColor Yellow
        $solutionForTests = Join-Path $PSScriptRoot "DiploWalker.slnx"
        if (-not (Test-Path $solutionForTests)) {
            $solutionForTests = Join-Path $PSScriptRoot "DiploWalker.sln"
        }
        dotnet restore $solutionForTests
        if ($LASTEXITCODE -ne 0) {
            throw "Échec de la restauration NuGet avant les tests."
        }
        Write-Host "  ✓ Restauration effectuée." -ForegroundColor Green
    }

    $allPassed = $true
    foreach ($test in $testProjects) {
        $currentStep++
        $testPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "tests") $test) "$test.fsproj"
        if (-not (Test-Path $testPath)) {
            Write-Warning "Projet de test introuvable : $testPath — ignoré."
            continue
        }

        Write-Host ""
        Write-Host "  ▸ $test" -ForegroundColor Yellow
        Write-Progress -Id 1 -Activity "Publication DiploWalker" -Status "Tests : $test ($currentStep/$totalSteps)" -PercentComplete (($currentStep / $totalSteps) * 100)
        # Tue les testhosts orphelins du projet précédent : ils retiennent les
        # verrous sur les DLL de sortie partagées et font échouer le projet
        # suivant en cascade (collision de remplacement de fichier).
        Get-Process testhost,testhost.x64,vstest.console -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep 2

        # Journalisation détaillée : sortie complète de `dotnet test` écrite dans
        # un fichier par projet (pour diagnostic, cf. -TestLogDir).
        $testLogRoot = if ($TestLogDir) { $TestLogDir } else { Join-Path $PSScriptRoot "pipeline-tests" }
        $safeName = $test -replace '[^A-Za-z0-9._-]', '_'
        $projectLog = Join-Path $testLogRoot "$safeName.log"
        New-Item -ItemType Directory -Path $testLogRoot -Force | Out-Null

        # Certains tests ne s'appuient que sur des comportements Windows :
        # cmd.exe, PowerShell, C:\ProgramData, tubes nommés, images disque
        # montées... Ils portent le trait « Platform=Windows » et sont
        # exclus sur les autres systèmes, où ils échoueraient. Sur Windows
        # toute la suite est exécutée.
        $testArgs = @("--project", $testPath, "--configuration", "Release", "--no-restore")
        # -NoSignTests : aucun test n'examine la signature Authenticode d'un
        # binaire compilé (ArtifactSigningTests forge ses clés RSA en mémoire),
        # donc signer les DLL de test n'apporte rien. Pire, cela fait échouer le
        # build d'un runner CI : les PFX sont versionnés, donc présents, et
        # signtool tente de charger du ciphertext git-crypt, qu'il refuse.
        # La signature de la publication reste inchangée : -p: n'est posé que
        # sur la commande `dotnet test`, jamais sur `dotnet publish`.
        if ($NoSignTests) {
            $testArgs += "-p:DiploWalkerSignOutputAfterBuild=false"
        }
        if ($onWindows) {
            Write-Host "    Plateforme Windows : toute la suite est exécutée." -ForegroundColor DarkGray
        } else {
            $testArgs += @("--filter-not-trait", "Platform=Windows")
            Write-Host "    Plateforme $hostPlatform : tests « Platform=Windows » exclus." -ForegroundColor DarkGray
        }

        dotnet test @testArgs *>&1 | Tee-Object -FilePath $projectLog -ErrorAction SilentlyContinue
        $testExitCode = $LASTEXITCODE
        if ($testExitCode -ne 0) {
            Write-Host "  ✗ Échec des tests : $test — détails dans $projectLog" -ForegroundColor Red
            $allPassed = $false
        } else {
            Write-Host "  ✓ OK" -ForegroundColor Green
        }
    }

    if (-not $allPassed) {
        throw "Des tests ont échoué — publication annulée."
    }

    Write-Host ""
    Write-Host "  Tous les tests sont passés." -ForegroundColor Green
}

# --- Publication ------------------------------------------------------------

if ($runPublish) {

foreach ($plat in $Platforms) {
    foreach ($project in $Projects) {
        $currentStep++
        Write-Progress -Id 1 -Activity "Publication DiploWalker" -Status "Publication : $project $plat ($currentStep/$totalSteps)" -PercentComplete (($currentStep / $totalSteps) * 100)
        Publish-Project -ProjectName $project -Plat $plat
    }
}

}

# --- Package NSIS (après publication) ----------------------------------------

if ($runPublish) {
    foreach ($plat in $Platforms) {
        $setupRoot = Join-Path $PSScriptRoot "setup"
        $setupScript = Join-Path $setupRoot "build.ps1"
        if (Test-Path $setupScript) {
    Write-Host ""
    Write-Host "═══ Package NSIS ($plat) ═══" -ForegroundColor Cyan
            $appVersion = (Select-Xml -Path (Join-Path $PSScriptRoot "Directory.Build.props") -XPath "//Version").Node.InnerText
            $setupArgs = @{ Version = $appVersion; Platform = $plat; Sign = $true }
            if ($SignCert) { $setupArgs.SignCert = $SignCert }
            if ($SignPassword) { $setupArgs.SignPassword = $SignPassword }
            if ($SignThumbprint) { $setupArgs.SignThumbprint = $SignThumbprint }
            & $setupScript @setupArgs
            if ($LASTEXITCODE -ne 0) {
                Write-Warning "Le packaging NSIS a échoué pour $plat."
            } else {
                Write-Host "  ✓ Package NSIS ($plat) créé." -ForegroundColor Green
            }
        }
    }
}

$timer.Stop()

Write-Progress -Id 1 -Activity "Publication DiploWalker" -Completed

Write-Host ""
Write-Host "══════════════════════════════════════" -ForegroundColor Green
Write-Host " DiploWalker terminé en $($timer.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Green
Write-Host "══════════════════════════════════════" -ForegroundColor Green
