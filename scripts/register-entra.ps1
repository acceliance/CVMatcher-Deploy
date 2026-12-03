#Requires -Version 5.1
<#
.SYNOPSIS
    Inscrit (ou reprend) l'application Entra ID d'une instance en AUTH_MODE=office365 et renseigne config.app.env :
    OAUTH2_ISSUER_URL, OAUTH2_CLIENT_ID, OAUTH2_CLIENT_SECRET. Le secret n'est jamais affiché.
.DESCRIPTION
    Prérequis : Azure CLI (az) et un compte du tenant autorisé à créer des inscriptions d'application
    (rôle « Développeur d'applications » ou « Administrateur d'applications »).
    Étapes :
      1. connexion au tenant (az login si nécessaire) ;
      2. inscription « CVMatcher <fqdn> » créée, ou reprise si elle existe déjà (idempotent) : mono-tenant,
         redirection https://<fqdn>/oauth2/callback, permissions déléguées openid, email, profile, User.Read,
         revendication facultative email dans le jeton d'identité (et groups si OIDC_GROUP_ROLES est renseigné) ;
      3. principal de service créé s'il manque (sans lui, la connexion des utilisateurs échoue) ;
      4. nouveau secret client ajouté (les anciens restent valides jusqu'à leur expiration ou leur retrait manuel) ;
      5. écriture des trois variables dans config.app.env (fins de ligne LF conservées) et ligne datée dans notes.md.
    Le secret doit aussi être reporté dans le coffre : config.app.env n'est jamais versionné.
.EXAMPLE
    ./scripts/register-entra.ps1 cvmatcher.acceliance.fr -Tenant acceliance.fr
.EXAMPLE
    ./scripts/register-entra.ps1 cvmatcher.acceliance.fr -Tenant acceliance.fr -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$Fqdn,
    #: identifiant ou domaine du tenant (ex. acceliance.fr) ; vide = tenant de la session az en cours
    [string]$Tenant = "",
    [string]$DisplayName = "",
    [ValidateRange(1, 2)] [int]$SecretYears = 2,
    #: ne crée pas de nouveau secret si OAUTH2_CLIENT_SECRET est déjà renseigné pour la même application
    [switch]$KeepSecret
)
. "$PSScriptRoot/lib/guards.ps1"

# identifiants Microsoft Graph et de ses permissions déléguées (valeurs publiques, identiques pour tous les tenants)
$GraphAppId = "00000003-0000-0000-c000-000000000000"
$GraphScopes = [ordered]@{
    openid    = "37f7f235-527c-4136-accd-4a02d197296e"
    email     = "64a6cdd6-aab1-4aaf-94b8-3cc8405e90d0"
    profile   = "14dad69e-099b-42c9-810b-d002981feec1"
    "User.Read" = "e1fc6d35-ed1a-4c12-9cde-a5bf2a1e8c66"
}

function Invoke-Az([string[]]$Arguments, [switch]$Json, [switch]$AllowFailure) {
    <# Appelle az sans laisser stderr interrompre le script (PowerShell 5.1) ; renvoie la sortie, désérialisée si -Json. #>
    $ErrorActionPreference = "Continue"
    $out = & az @Arguments --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0) {
        if ($AllowFailure) { return $null }
        Fail "az $($Arguments[0..1] -join ' ') en échec ($LASTEXITCODE)"
    }
    if ($Json) { if ($out) { return ($out -join "`n") | ConvertFrom-Json } else { return $null } }
    return ($out -join "`n").Trim()
}

function Write-TempJson($Object) {
    <# az attend du JSON en argument : un fichier évite les pièges de guillemets de PowerShell 5.1. #>
    $path = Join-Path ([IO.Path]::GetTempPath()) ("cvm-entra-" + [guid]::NewGuid().ToString("N") + ".json")
    [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $Object -Depth 10), (New-Object Text.UTF8Encoding $false))
    return $path
}

function Set-EnvValues([string]$Path, [hashtable]$Values) {
    <# Remplace les lignes KEY=… existantes (ajoute celles qui manquent) en conservant LF et l'absence de BOM. #>
    $text = [IO.File]::ReadAllText($Path)
    foreach ($k in $Values.Keys) {
        $pattern = "(?m)^$([regex]::Escape($k))=.*$"
        $line = "$k=$($Values[$k])"
        if ([regex]::IsMatch($text, $pattern)) {
            $text = [regex]::Replace($text, $pattern, $line.Replace('$', '$$'))
        } else {
            $text = $text.TrimEnd("`n") + "`n$line`n"
        }
    }
    [IO.File]::WriteAllText($Path, $text, (New-Object Text.UTF8Encoding $false))
}

# --- instance -------------------------------------------------------------------------------------------------------
$dir = Get-InstanceDir $Fqdn
$appCfgPath = Join-Path $dir "config.app.env"
$appCfg = Read-EnvFile $appCfgPath
if ($appCfg.AUTH_MODE -ne "office365") { Fail "AUTH_MODE=$($appCfg.AUTH_MODE) : ce script ne sert qu'en office365" }
if ($appCfg.PUBLIC_URL -ne "https://$Fqdn") { Fail "PUBLIC_URL doit valoir https://$Fqdn (la redirection OIDC en dérive)" }
if (-not $DisplayName) { $DisplayName = "CVMatcher $Fqdn" }
$redirectUri = "https://$Fqdn/oauth2/callback"
$wantGroups = [bool]$appCfg["OIDC_GROUP_ROLES"]

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Fail "Azure CLI absent : https://learn.microsoft.com/cli/azure/install-azure-cli-windows"
}

# --- 1. connexion ---------------------------------------------------------------------------------------------------
$account = Invoke-Az @("account", "show", "-o", "json") -Json -AllowFailure
$tenantMatches = $account -and (-not $Tenant -or $account.tenantId -eq $Tenant -or $account.user.name -like "*@$Tenant")
if (-not $tenantMatches) {
    Write-Host "Connexion à Entra ID$(if ($Tenant) { " (tenant $Tenant)" })…"
    $login = @("login", "--allow-no-subscriptions", "-o", "none")
    if ($Tenant) { $login += @("--tenant", $Tenant) }
    $ErrorActionPreference = "Continue"; & az @login; $code = $LASTEXITCODE; $ErrorActionPreference = "Stop"
    if ($code -ne 0) { Fail "az login en échec ($code)" }
    $account = Invoke-Az @("account", "show", "-o", "json") -Json
}
$tenantId = $account.tenantId
$issuer = "https://login.microsoftonline.com/$tenantId/v2.0"
Write-Host ""
Write-Host "Tenant          : $tenantId ($($account.user.name))"
Write-Host "Application     : $DisplayName"
Write-Host "Redirection     : $redirectUri"
Write-Host "Émetteur        : $issuer"
Write-Host ("Revendications  : email" + $(if ($wantGroups) { ", groups" } else { "" }))
Write-Host ""

# --- 2. inscription -------------------------------------------------------------------------------------------------
$existing = @(Invoke-Az @("ad", "app", "list", "--display-name", $DisplayName, "-o", "json") -Json)
$existing = @($existing | Where-Object { $_ -and $_.displayName -eq $DisplayName })
if ($existing.Count -gt 1) { Fail "plusieurs inscriptions nommées « $DisplayName » : supprimez les doublons ou passez -DisplayName" }

$claims = @(@{ name = "email"; essential = $false })
if ($wantGroups) { $claims += @{ name = "groups"; essential = $false } }
$claimsFile = Write-TempJson @{ idToken = $claims; accessToken = @(); saml2Token = @() }
$accessFile = Write-TempJson @(@{
    resourceAppId  = $GraphAppId
    resourceAccess = @($GraphScopes.Values | ForEach-Object { @{ id = $_; type = "Scope" } })
})
try {
    if ($existing.Count -eq 1) {
        $app = $existing[0]
        Write-Host "Inscription existante reprise : $($app.appId)"
        $uris = @($app.web.redirectUris) + $redirectUri | Where-Object { $_ } | Select-Object -Unique
        if ($PSCmdlet.ShouldProcess($DisplayName, "mise à jour de la redirection, des permissions et des revendications")) {
            $update = @("ad", "app", "update", "--id", $app.appId, "--web-redirect-uris") + $uris + @(
                "--optional-claims", "@$claimsFile", "--required-resource-accesses", "@$accessFile")
            Invoke-Az $update | Out-Null
        }
    } else {
        if ($PSCmdlet.ShouldProcess($DisplayName, "création de l'inscription d'application")) {
            $app = Invoke-Az @("ad", "app", "create", "--display-name", $DisplayName,
                "--sign-in-audience", "AzureADMyOrg", "--web-redirect-uris", $redirectUri,
                "--optional-claims", "@$claimsFile", "--required-resource-accesses", "@$accessFile", "-o", "json") -Json
            Write-Host "Inscription créée : $($app.appId)"
        } else {
            $app = [pscustomobject]@{ appId = "<à créer>" }
        }
    }
} finally {
    Remove-Item -Force $claimsFile, $accessFile -ErrorAction SilentlyContinue -WhatIf:$false
}
$appId = $app.appId

if ($wantGroups -and $PSCmdlet.ShouldProcess($DisplayName, "groupMembershipClaims=SecurityGroup")) {
    Invoke-Az @("ad", "app", "update", "--id", $appId, "--set", "groupMembershipClaims=SecurityGroup") | Out-Null
}

# --- 3. principal de service ----------------------------------------------------------------------------------------
if ($appId -ne "<à créer>") {
    $sp = Invoke-Az @("ad", "sp", "show", "--id", $appId, "-o", "json") -Json -AllowFailure
    if (-not $sp -and $PSCmdlet.ShouldProcess($DisplayName, "création du principal de service")) {
        Invoke-Az @("ad", "sp", "create", "--id", $appId, "-o", "none") | Out-Null
        Write-Host "Principal de service créé"
    }
}

# --- 4. secret client -----------------------------------------------------------------------------------------------
$values = @{ OAUTH2_ISSUER_URL = $issuer; OAUTH2_CLIENT_ID = $appId }
$reuse = $KeepSecret -and $appCfg["OAUTH2_CLIENT_SECRET"] -and $appCfg["OAUTH2_CLIENT_ID"] -eq $appId
if ($reuse) {
    Write-Host "Secret client conservé (-KeepSecret)"
} elseif ($PSCmdlet.ShouldProcess($DisplayName, "ajout d'un secret client valable $SecretYears an(s)")) {
    $secret = Invoke-Az @("ad", "app", "credential", "reset", "--id", $appId, "--append",
        "--display-name", "cvmatcher $(Get-Date -Format 'yyyy-MM-dd')", "--years", "$SecretYears",
        "--query", "password", "-o", "tsv")
    if (-not $secret) { Fail "secret client non obtenu" }
    $values.OAUTH2_CLIENT_SECRET = $secret
    $expiry = (Get-Date).AddYears($SecretYears).ToString("yyyy-MM-dd")
}

# --- 5. configuration de l'instance ---------------------------------------------------------------------------------
if ($PSCmdlet.ShouldProcess($appCfgPath, "écriture de $($values.Keys -join ', ')")) {
    Set-EnvValues $appCfgPath $values
    $note = "Entra ID : application $appId (tenant $tenantId)"
    if ($values.ContainsKey("OAUTH2_CLIENT_SECRET")) { $note += ", nouveau secret client jusqu'au $expiry (à reporter au coffre)" }
    Add-NoteLine $Fqdn ($note + " ; à redéployer (étapes : config, app)")
    $secret = $null; $values = $null
    Write-Host ""
    Write-Host "config.app.env renseigné (secret non affiché). Étapes suivantes :"
    Write-Host "  1. reporter OAUTH2_CLIENT_SECRET dans le coffre ;"
    Write-Host "  2. si le tenant exige le consentement administrateur : portail Entra ▸ Inscriptions d'applications ▸"
    Write-Host "     $DisplayName ▸ Autorisations d'API ▸ « Accorder le consentement administrateur » ;"
    Write-Host "  3. ./scripts/deploy.ps1 $Fqdn -Stage config,app"
} else {
    Write-Host "simulation terminée : rien n'a été modifié"
}
