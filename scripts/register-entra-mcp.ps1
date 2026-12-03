#Requires -Version 5.1
<#
.SYNOPSIS
    Inscrit (ou reprend) l'application Entra ID des connecteurs MCP d'une instance (OAuth 2.1 sur /api/mcp, /api/mcp/rw,
    /api/a2a) et renseigne config.app.env : MCP_OAUTH_ISSUER, MCP_OAUTH_AUDIENCE, MCP_OAUTH_RESOURCE, MCP_OAUTH_SCOPES.
.DESCRIPTION
    Inscription distincte de celle de la connexion web (register-entra.ps1) : son secret est saisi dans le connecteur
    de chaque client (Claude, Copilot…), il ne doit pas être celui d'oauth2-proxy.
    Prérequis : Azure CLI (az) et un compte du tenant autorisé à créer des inscriptions d'application.
    Étapes :
      1. connexion au tenant (az login si nécessaire) ;
      2. inscription « CVMatcher <fqdn> MCP » créée ou reprise (idempotent) : mono-tenant, URI d'application
         api://<app-id>, jetons d'accès v2, portée déléguée mcp.access, redirections des clients MCP
         (claude.ai, claude.com et chatgpt.com par défaut), revendication facultative email dans le jeton d'accès ;
      3. principal de service créé s'il manque ;
      4. nouveau secret client (sauf -NoSecret), jamais affiché ;
      5. écriture des variables MCP_OAUTH_* dans config.app.env, dont MCP_OAUTH_CLIENT_ID et MCP_OAUTH_CLIENT_SECRET
         que la page Mon compte présente aux personnes (le secret à la demande, journalisé), et ligne datée dans notes.md.
    Le jeton v2 d'Entra porte aud = <app-id> : MCP_OAUTH_AUDIENCE accepte donc api://<app-id> et <app-id>.
.EXAMPLE
    ./scripts/register-entra-mcp.ps1 cv.client.fr -Tenant client.fr
.EXAMPLE
    ./scripts/register-entra-mcp.ps1 cv.client.fr -Tenant client.fr -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$Fqdn,
    #: identifiant ou domaine du tenant (ex. client.fr) ; vide = tenant de la session az en cours
    [string]$Tenant = "",
    [string]$DisplayName = "",
    #: URL de retour OAuth supplémentaires (ajoutées à celles déjà présentes) ; celle de la façade
    #: (https://<fqdn>/api/mcp/oauth/callback) est toujours ajoutée : ChatGPT change d'URL à chaque connecteur
    [string[]]$RedirectUris = @("https://claude.ai/api/mcp/auth_callback", "https://claude.com/api/mcp/auth_callback",
        "https://chatgpt.com/connector_platform_oauth_redirect"),
    [ValidateRange(1, 2)] [int]$SecretYears = 2,
    #: ne crée pas de secret client (inscription reprise dont le secret est déjà distribué)
    [switch]$NoSecret
)
. "$PSScriptRoot/lib/guards.ps1"

$ScopeName = "mcp.access"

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
if ($appCfg.AUTH_MODE -ne "office365") { Fail "AUTH_MODE=$($appCfg.AUTH_MODE) : ce script ne sert qu'en office365 (Keycloak : voir le README)" }
if ($appCfg.PUBLIC_URL -ne "https://$Fqdn") { Fail "PUBLIC_URL doit valoir https://$Fqdn (la ressource OAuth en dérive)" }
if ($appCfg.MCP_ENABLED -ne "true") { Warn "MCP_ENABLED n'est pas à true : l'endpoint MCP restera fermé" }
if (-not $DisplayName) { $DisplayName = "CVMatcher $Fqdn MCP" }
$resource = "https://$Fqdn/api/mcp"
$RedirectUris = @("https://$Fqdn/api/mcp/oauth/callback") + $RedirectUris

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
Write-Host "Ressource       : $resource"
Write-Host "Redirections    : $($RedirectUris -join ', ')"
Write-Host "Émetteur        : $issuer"
Write-Host ""

# --- 2. inscription -------------------------------------------------------------------------------------------------
$existing = @(Invoke-Az @("ad", "app", "list", "--display-name", $DisplayName, "-o", "json") -Json)
$existing = @($existing | Where-Object { $_ -and $_.displayName -eq $DisplayName })
if ($existing.Count -gt 1) { Fail "plusieurs inscriptions nommées « $DisplayName » : supprimez les doublons ou passez -DisplayName" }

if ($existing.Count -eq 1) {
    $app = $existing[0]
    Write-Host "Inscription existante reprise : $($app.appId)"
} elseif ($PSCmdlet.ShouldProcess($DisplayName, "création de l'inscription d'application")) {
    $app = Invoke-Az @("ad", "app", "create", "--display-name", $DisplayName,
        "--sign-in-audience", "AzureADMyOrg", "-o", "json") -Json
    Write-Host "Inscription créée : $($app.appId)"
} else {
    $app = [pscustomobject]@{ appId = "<à créer>"; id = $null }
}
$appId = $app.appId

if ($app.id) {
    # une portée active ne peut être ni supprimée ni renumérotée : on reprend son identifiant s'il existe
    $scope = @($app.api.oauth2PermissionScopes) | Where-Object { $_ -and $_.value -eq $ScopeName } | Select-Object -First 1
    $scopeId = if ($scope) { $scope.id } else { [guid]::NewGuid().ToString() }
    $uris = @($app.web.redirectUris) + $RedirectUris | Where-Object { $_ } | Select-Object -Unique
    $patch = @{
        identifierUris = @("api://$appId")
        web            = @{ redirectUris = @($uris) }
        optionalClaims = @{ accessToken = @(@{ name = "email"; essential = $false }); idToken = @(); saml2Token = @() }
        api            = @{
            requestedAccessTokenVersion = 2
            oauth2PermissionScopes      = @(@{
                id                      = $scopeId
                value                   = $ScopeName
                type                    = "User"
                isEnabled               = $true
                adminConsentDisplayName = "Accès CVMatcher par les agents"
                adminConsentDescription = "Permet à un client MCP (Claude, Copilot…) d'appeler CVMatcher au nom de la personne connectée, avec son rôle."
                userConsentDisplayName  = "Accès CVMatcher par vos agents"
                userConsentDescription  = "Permet à votre client MCP d'appeler CVMatcher en votre nom, avec votre rôle."
            })
        }
    }
    $patchFile = Write-TempJson $patch
    try {
        if ($PSCmdlet.ShouldProcess($DisplayName, "URI api://$appId, jetons v2, portée $ScopeName, redirections, revendication email")) {
            Invoke-Az @("rest", "--method", "PATCH", "--uri", "https://graph.microsoft.com/v1.0/applications/$($app.id)",
                "--headers", "Content-Type=application/json", "--body", "@$patchFile") | Out-Null
        }
    } finally {
        Remove-Item -Force $patchFile -ErrorAction SilentlyContinue -WhatIf:$false
    }

    # --- 3. principal de service ----------------------------------------------------------------------------------------
    $sp = Invoke-Az @("ad", "sp", "show", "--id", $appId, "-o", "json") -Json -AllowFailure
    if (-not $sp -and $PSCmdlet.ShouldProcess($DisplayName, "création du principal de service")) {
        Invoke-Az @("ad", "sp", "create", "--id", $appId, "-o", "none") | Out-Null
        Write-Host "Principal de service créé"
    }
}

# --- 4. secret client des connecteurs -------------------------------------------------------------------------------
$expiry = $null
if (-not $NoSecret -and $app.id -and $PSCmdlet.ShouldProcess($DisplayName, "ajout d'un secret client valable $SecretYears an(s)")) {
    $secret = Invoke-Az @("ad", "app", "credential", "reset", "--id", $appId, "--append",
        "--display-name", "connecteurs MCP $(Get-Date -Format 'yyyy-MM-dd')", "--years", "$SecretYears",
        "--query", "password", "-o", "tsv")
    if (-not $secret) { Fail "secret client non obtenu" }
    $expiry = (Get-Date).AddYears($SecretYears).ToString("yyyy-MM-dd")
    Write-Host "Secret client créé (non affiché), valable jusqu'au $expiry : reportez-le au coffre depuis config.app.env."
}

# --- 5. configuration de l'instance ---------------------------------------------------------------------------------
$values = @{
    MCP_OAUTH_ISSUER   = $issuer
    MCP_OAUTH_AUDIENCE = "api://$appId,$appId"
    MCP_OAUTH_RESOURCE = $resource
    MCP_OAUTH_SCOPES   = "api://$appId/$ScopeName"
    MCP_OAUTH_CLIENT_ID = $appId
    # façade : Claude, ChatGPT… s'inscrivent seuls, le secret reste sur le serveur ; l'URL MCP suffit
    MCP_OAUTH_FACADE   = "true"
}
if ($secret) { $values.MCP_OAUTH_CLIENT_SECRET = $secret }
if ($PSCmdlet.ShouldProcess($appCfgPath, "écriture de $($values.Keys -join ', ')")) {
    Set-EnvValues $appCfgPath $values
    $secret = $null; $values = $null
    $note = "Entra ID MCP : application $appId (tenant $tenantId), OAuth activé sur /api/mcp"
    if ($expiry) { $note += ", secret des connecteurs jusqu'au $expiry (à reporter au coffre)" }
    Add-NoteLine $Fqdn ($note + " ; à redéployer (étapes : config, app)")
    Write-Host ""
    Write-Host "config.app.env renseigné. Étapes suivantes :"
    Write-Host "  1. portail Entra ▸ Inscriptions d'applications ▸ $DisplayName ▸ Autorisations d'API ▸"
    Write-Host "     « Accorder le consentement administrateur » si le tenant interdit le consentement des utilisateurs ;"
    Write-Host "  2. ./scripts/deploy.ps1 $Fqdn -Stage config,app"
    Write-Host "  3. vérifier https://$Fqdn/.well-known/oauth-protected-resource/api/mcp (émetteur $issuer) ;"
    Write-Host "  4. chaque personne colle l'URL MCP (CVMatcher ▸ Mon compte) dans Claude ou ChatGPT, sans paramètre avancé."
} else {
    Write-Host "simulation terminée : rien n'a été modifié"
}
