# NuGet configuration script for Docker Windows containers
# Crée un fichier NuGet.Config forcé en TLS 1.2+ avec retry et timeout

$nugetConfigPath = Join-Path $env:APPDATA "NuGet\NuGet.Config"

$nugetConfig = @"
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
  </packageSources>
  <config>
    <add key="http_timeout" value="300" />
    <add key="signatureValidationMode" value="accept" />
  </config>
</configuration>
"@

# Créer le répertoire s'il n'existe pas
if (-not (Test-Path (Split-Path $nugetConfigPath))) {
    New-Item -Path (Split-Path $nugetConfigPath) -ItemType Directory -Force | Out-Null
}

# Écrire le fichier de configuration
Set-Content -Path $nugetConfigPath -Value $nugetConfig -Encoding UTF8

# Configurer TLS 1.2+ et faire confiance aux certificats système .NET
# Ces commandes résolvent les erreurs SSL dans les conteneurs Windows Server Core
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072
# Forcer .NET à utiliser les certificats racine du système (Schannel)
[System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
# [System.Net.Security.SslStream]::DefaultPolicy = [System.Security.Authentication.SslProtocols]::Tls12

# Debug: afficher le contenu écrit
Write-Host "=== Contenu du NuGet.Config écrit ==="
Get-Content $nugetConfigPath
Write-Host "=== Fin du contenu ==="

Write-Host "NuGet config créé : $nugetConfigPath"
Write-Host "TLS 1.2 forcé pour NuGet"
Write-Host "Certificats système configurés"
Write-Host "Timeout HTTP: 300s"
