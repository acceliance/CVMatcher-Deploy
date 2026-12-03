<#
.SYNOPSIS
    Garde-fous communs des scripts de déploiement (spec de déploiement §5). Aucun secret n'est affiché.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
#: fiches d'instance : `instances/` du kit par défaut ; `CVM_INSTANCES_DIR` pour les placer ailleurs (hors de ce dépôt)
$script:InstancesRoot = $(if ($env:CVM_INSTANCES_DIR) { $env:CVM_INSTANCES_DIR } else { Join-Path $script:RepoRoot "instances" })
$script:SecretPattern = '(?i)(PASSWORD|SECRET|KEY|TOKEN)$'

function Fail([string]$Message) { throw "REFUS : $Message" }
function Warn([string]$Message) { Write-Warning $Message }

function Get-InstanceDir([string]$Fqdn) {
    if ($Fqdn -notmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') { Fail "FQDN invalide : $Fqdn" }
    $dir = Join-Path $script:InstancesRoot $Fqdn
    if (-not (Test-Path $dir)) { Fail "instance inconnue : $dir (scripts/new-instance.ps1)" }
    return $dir
}

function Read-EnvFile([string]$Path) {
    if (-not (Test-Path $Path)) { Fail "fichier absent : $Path" }
    $raw = [IO.File]::ReadAllText($Path)
    if ($raw.Contains("`r")) { Fail "$Path est en fins de ligne CRLF" }
    $vars = [ordered]@{}
    foreach ($line in $raw -split "`n") {
        if ($line -match '^\s*#' -or $line -notmatch '=') { continue }
        $k, $v = $line -split '=', 2
        $vars[$k.Trim()] = $v.Trim()
    }
    return $vars
}

function Assert-LfOnly([string]$Dir) {
    Get-ChildItem -Path $Dir -Recurse -File -Include *.sh, *.env, *.yaml, *.yml, *.json |
        Where-Object { [IO.File]::ReadAllText($_.FullName).Contains("`r") } |
        ForEach-Object { Fail "fins de ligne CRLF : $($_.FullName)" }
}

function Assert-Instance([string]$Fqdn, $HostCfg, $AppCfg, [switch]$Production) {
    if ($HostCfg.DOMAIN -ne $Fqdn) { Fail "DOMAIN de config.env ($($HostCfg.DOMAIN)) différent du dossier ($Fqdn)" }
    if ($AppCfg.INSTANCE_FQDN -ne $Fqdn) { Fail "INSTANCE_FQDN différent du dossier" }
    if ($AppCfg.PUBLIC_URL -ne "https://$Fqdn") { Fail "PUBLIC_URL doit valoir https://$Fqdn (domaine de la licence)" }
    if (-not $AppCfg.TAG) { Fail "TAG manquant (latest par défaut)" }
    foreach ($k in "NEO4J_PASSWORD", "SESSION_SECRET", "DATA_ENCRYPTION_KEY") {
        if (-not $AppCfg[$k] -or $AppCfg[$k] -like "__*") { Fail "$k manquant" }
    }
    $profiles = @(("$($AppCfg.COMPOSE_PROFILES)") -split ',' | Where-Object { $_ })
    # noms alignés sur la stack de développement (2026-12-02) : une configuration non migrée serait ignorée en silence
    $renamed = @{ FILE_QUOTA_GB = "STORAGE_QUOTA_GB"; METRICS_ALLOWED_IPS = "METRICS_ALLOW"; NEO4J_HEAP = "NEO4J_HEAP_MAX_SIZE"
        NEO4J_PAGECACHE = "NEO4J_PAGECACHE_SIZE"; OAUTH2_OIDC_ISSUER_URL = "OAUTH2_ISSUER_URL" }
    foreach ($k in $renamed.Keys) { if ($AppCfg.Contains($k)) { Fail "$k renommé $($renamed[$k]) : mettre la configuration à jour" } }
    foreach ($k in "OAUTH2_REDIRECT_URL", "THEME_EXTRACTION_ALLOWED") { if ($AppCfg.Contains($k)) { Warn "$k n'est plus lu (redirection = PUBLIC_URL/oauth2/callback) : à retirer" } }

    # Identité toujours fédérée : le mode standalone (comptes locaux, sans OAuth pour les agents) est retiré
    if ($AppCfg.AUTH_MODE -notin "keycloak", "office365", "google") {
        Fail "AUTH_MODE=$($AppCfg.AUTH_MODE) refusé : keycloak, office365 ou google (standalone est retiré)"
    }
    if ($AppCfg["BREAKGLASS_LOGIN"] -eq "true") {
        Warn "BREAKGLASS_LOGIN=true : connexion de SECOURS, l'IdP est contourné ; à remettre à false dès l'IdP rétabli"
    }
    # OIDC
    if ($AppCfg.AUTH_MODE -in "office365", "google") {
        foreach ($k in "OAUTH2_CLIENT_ID", "OAUTH2_CLIENT_SECRET", "OAUTH2_COOKIE_SECRET", "OAUTH2_ALLOWED_DOMAINS") {
            if (-not $AppCfg[$k]) { Fail "$k requis en $($AppCfg.AUTH_MODE)" }
        }
        if ($AppCfg.AUTH_MODE -eq "office365" -and -not $AppCfg["OAUTH2_ISSUER_URL"]) { Fail "OAUTH2_ISSUER_URL requis en office365" }
        if ($AppCfg.OAUTH2_ALLOWED_DOMAINS -eq "*") { Fail "OAUTH2_ALLOWED_DOMAINS=* refusé" }
        if ("federated" -notin $profiles) { Fail "le profil federated est requis en $($AppCfg.AUTH_MODE)" }
    }
    # Keycloak embarqué : annuaire de l'instance (OAUTH2_ALLOWED_DOMAINS=* admis), émetteur sur le domaine public
    if ($AppCfg.AUTH_MODE -eq "keycloak") {
        foreach ($k in "OAUTH2_CLIENT_ID", "OAUTH2_CLIENT_SECRET", "OAUTH2_COOKIE_SECRET", "KEYCLOAK_DB_PASSWORD", "KEYCLOAK_SERVICE_CLIENT_SECRET", "OAUTH2_LOGIN_URL", "OAUTH2_REDEEM_URL", "OAUTH2_OIDC_JWKS_URL") {
            if (-not $AppCfg[$k]) { Fail "$k requis en keycloak" }
        }
        if ($AppCfg["OAUTH2_ISSUER_URL"] -ne "https://$Fqdn/auth/realms/cvmatcher") { Fail "OAUTH2_ISSUER_URL doit valoir https://$Fqdn/auth/realms/cvmatcher" }
        if ("federated" -notin $profiles -or "keycloak" -notin $profiles) { Fail "les profils federated et keycloak sont requis en keycloak" }
        # la MFA se pilote dans l'application (ADR-28) : KEYCLOAK_MFA est retiré
        if ($AppCfg.Contains("KEYCLOAK_MFA")) { Fail "KEYCLOAK_MFA est retiré : imposer la MFA depuis Administration > Utilisateurs (ADR-28)" }
        if ($AppCfg["KEYCLOAK_ADMIN_PASSWORD"]) { Warn "KEYCLOAK_ADMIN_PASSWORD présent : à retirer de la configuration après le premier démarrage" }
    }
    # stockage S3 et SeaweedFS
    if ($AppCfg.FILE_STORE -eq "s3" -and -not $AppCfg.S3_ENDPOINT) { Fail "FILE_STORE=s3 sans S3_ENDPOINT" }
    if ("files-seaweedfs" -in $profiles) {
        $secret = Join-Path (Get-InstanceDir $Fqdn) "seaweedfs-s3.json"
        if (-not (Test-Path $secret)) { Fail "profil files-seaweedfs sans secret seaweedfs-s3.json" }
        if (-not $HostCfg.BACKUP_REMOTE) { Warn "files-seaweedfs sans copie externe des sauvegardes : aucune durabilité ajoutée" }
    }
    if ($AppCfg.VECTOR_BACKEND -eq "qdrant" -and (-not $AppCfg.QDRANT_API_KEY -or "vectors-qdrant" -notin $profiles)) {
        Fail "VECTOR_BACKEND=qdrant exige le profil vectors-qdrant et QDRANT_API_KEY"
    }
    # agents
    if ($AppCfg.MCP_ENABLED -eq "true" -and $AppCfg.MCP_ALLOWED_HOSTS -notmatch [regex]::Escape($Fqdn)) {
        Fail "MCP_ENABLED=true sans le FQDN dans MCP_ALLOWED_HOSTS (tout client recevrait 421)"
    }
    if ($AppCfg.AI_EGRESS_ALLOWED -eq "false" -and ($AppCfg.MCP_ENABLED -eq "true" -or $AppCfg.A2A_ENABLED -eq "true")) {
        Confirm-Explicit "AI_EGRESS_ALLOWED=false avec des agents actifs : des données peuvent sortir par les agents (EF-173)"
    }
    # jetons OAuth sur MCP / A2A : une configuration incomplète laisse OAuth désactivé (l'API le signale au démarrage)
    if ($AppCfg["MCP_OAUTH_ISSUER"]) {
        if (-not $AppCfg["MCP_OAUTH_AUDIENCE"]) { Fail "MCP_OAUTH_ISSUER sans MCP_OAUTH_AUDIENCE : un jeton destiné à une autre API serait accepté" }
        if ("$($AppCfg["MCP_OAUTH_RESOURCE"])" -notmatch ('^https://' + [regex]::Escape($Fqdn) + '(/|$)')) {
            Fail "MCP_OAUTH_RESOURCE doit être l'URL publique https://$Fqdn/api/mcp"
        }
        if (-not $AppCfg["MCP_OAUTH_SCOPES"]) { Warn "MCP_OAUTH_SCOPES vide : tout jeton de l'audience est accepté, quelle que soit sa portée" }
    }
    # thème
    foreach ($h in (("$($AppCfg.THEME_ASSET_HOSTS)") -split '[,\s]+' | Where-Object { $_ })) {
        if ($h -eq "*") {
            if ($Production) { Confirm-Explicit "THEME_ASSET_HOSTS=* : le thème peut faire charger des ressources depuis n'importe quel hôte" }
        } elseif ($h -notmatch '^(\*\.)?[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(:[0-9]{1,5})?$') {
            Fail "entrée THEME_ASSET_HOSTS invalide : $h"
        }
    }
    # sauvegardes
    if ($Production -and -not $HostCfg.BACKUP_REMOTE) { Warn "aucune copie externe des sauvegardes (BACKUP_REMOTE) : exigée en production (K-12)" }
}

function Assert-LicenceDomain([string]$Fqdn, [string]$LicencePath) {
    if (-not $LicencePath -or -not (Test-Path $LicencePath)) { Warn "licence non fournie : domaine non vérifié"; return }
    $lic = Get-Content $LicencePath -Raw | ConvertFrom-Json
    if ($lic.licence.domain -ne $Fqdn) { Fail "licence émise pour $($lic.licence.domain), instance $Fqdn" }
}

function Confirm-Explicit([string]$Message) {
    Write-Warning $Message
    if ($env:CVM_ASSUME_YES -eq "1") { return }
    $answer = Read-Host "Saisir OUI pour confirmer"
    if ($answer -ne "OUI") { Fail "annulé" }
}

function Show-Summary([string]$Fqdn, $HostCfg, $AppCfg, [string[]]$Stages) {
    $override = Test-Path (Join-Path (Get-InstanceDir $Fqdn) "docker-compose.override.yaml")
    Write-Host ""
    Write-Host "Instance        : $Fqdn"
    Write-Host "Hôte SSH        : $($HostCfg.SSH_USER)@$($HostCfg.SSH_HOST)"
    Write-Host "Tag             : $($AppCfg.TAG)"
    Write-Host "Authentification: $($AppCfg.AUTH_MODE)"
    Write-Host "Profils         : $($AppCfg.COMPOSE_PROFILES)"
    Write-Host "Étapes          : $($Stages -join ', ')"
    Write-Host ("Surcharge compose : " + $(if ($override) { "docker-compose.override.yaml" } else { "aucune" }))
    Write-Host ""
}

function New-Secret([int]$Bytes = 32, [switch]$UrlSafe) {
    $buf = New-Object byte[] $Bytes
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf)
    $rng.Dispose()
    $b64 = [Convert]::ToBase64String($buf)
    if ($UrlSafe) { return $b64.Replace('+', '-').Replace('/', '_') }
    return $b64.TrimEnd('=').Replace('+', 'A').Replace('/', 'B')
}

function Add-NoteLine([string]$Fqdn, [string]$Event) {
    $notes = Join-Path (Get-InstanceDir $Fqdn) "notes.md"
    $line = "| $(Get-Date -Format 'yyyy-MM-dd') | $env:USERNAME | $Event |"
    $text = [IO.File]::ReadAllText($notes).TrimEnd("`n")
    $marker = "## Procès-verbal de recette"
    if ($text.Contains($marker)) {
        $idx = $text.IndexOf($marker)
        $text = $text.Substring(0, $idx).TrimEnd("`n") + "`n$line`n`n" + $text.Substring($idx)
    } else { $text += "`n$line" }
    [IO.File]::WriteAllText($notes, $text + "`n")
}

function Invoke-Native([scriptblock]$Call) {
    <#
    Lance une commande native (ssh, scp) dont la progression sort sur stderr (docker compose : « Container … Stopping »).
    Sous Windows PowerShell 5.1 avec $ErrorActionPreference = "Stop", une ligne stderr redirigée (par exemple par
    `*>&1` ou Tee-Object chez l'appelant) devient une NativeCommandError bloquante : le script s'arrête et la session
    SSH est coupée en pleine opération (sauvegarde laissant les services arrêtés, constat du 2026-11-12).
    Ici stderr est affiché comme du texte, et seul le code de sortie décide de l'échec.
    #>
    $ErrorActionPreference = "Continue"   # portée locale : ne modifie pas celle du script appelant
    & $Call 2>&1 | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.ToString() } else { $_ }
    } | Out-Host
    return $LASTEXITCODE
}

function Invoke-Remote($HostCfg, [string]$Command, [string]$StdIn) {
    $target = "$($HostCfg.SSH_USER)@$($HostCfg.SSH_HOST)"
    if ($StdIn) { $code = Invoke-Native { $StdIn | ssh -o BatchMode=yes $target $Command } }
    else { $code = Invoke-Native { ssh -o BatchMode=yes $target $Command } }
    if ($code -ne 0) { Fail "commande distante en échec ($code) : $Command" }
}
