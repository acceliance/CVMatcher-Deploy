#Requires -Version 5.1
<#
.SYNOPSIS
    Crée la fiche d'une instance (spec §4.1 étape 2) : instances/<fqdn>/ depuis _template, secrets aléatoires,
    variables OIDC et agents dérivées du FQDN. Les config*.env ne sont jamais versionnés.
.EXAMPLE
    ./scripts/new-instance.ps1 cvmatcher-client.acceliance.fr -Customer "Client SA" -AdminIp 203.0.113.10 -AuthMode office365 -OidcTenant <id> -AllowedDomains client.fr
#>
param(
    [Parameter(Mandatory)] [string]$Fqdn,
    [Parameter(Mandatory)] [string]$Customer,
    [Parameter(Mandatory)] [string]$AdminIp,
    [string]$CustomerIps = "",
    # fournisseur d'identité, toujours fédéré (le mode standalone est retiré) : keycloak = Keycloak embarqué
    [ValidateSet("keycloak", "office365", "google")] [string]$AuthMode = "keycloak",
    # keycloak : MFA imposée à tous (required) ou laissée à chacun (optional)
    [string]$OidcTenant = "",
    [string]$AllowedDomains = "",
    [string]$Tag = "latest",
    [ValidateSet("local", "s3")] [string]$FileStore = "local",
    [ValidateSet("hosting", "seaweedfs")] [string]$S3Target = "hosting"
)
. "$PSScriptRoot/lib/guards.ps1"

$dir = Join-Path $script:InstancesRoot $Fqdn
if (Test-Path $dir) { Fail "l'instance existe déjà : $dir" }
if ($AuthMode -eq "office365" -and -not $OidcTenant) { Fail "-OidcTenant requis en office365" }
# Keycloak embarqué : l'annuaire est celui de l'instance, les comptes y sont créés par l'administrateur
if ($AuthMode -eq "keycloak" -and -not $AllowedDomains) { $AllowedDomains = "*" }
if (-not $AllowedDomains) { Fail "-AllowedDomains requis en $AuthMode" }
New-Item -ItemType Directory -Path $dir | Out-Null
$tpl = Join-Path $script:RepoRoot "instances/_template"
$slug = ($Fqdn -split '\.')[0]
$profiles = @()
$profiles += "federated"
if ($AuthMode -eq "keycloak") { $profiles += "keycloak" }
$kc = $AuthMode -eq "keycloak"
$s3 = @{ endpoint = ""; bucket = ""; access = ""; secret = "" }
if ($FileStore -eq "s3") {
    if ($S3Target -eq "seaweedfs") {
        $profiles += "files-seaweedfs"
        $s3 = @{ endpoint = "http://seaweedfs:8333"; bucket = "cvmatcher"; access = "cvmatcher"; secret = (New-Secret 24) }
        $seaweed = @{ identities = @(@{ name = "cvmatcher"; credentials = @(@{ accessKey = $s3.access; secretKey = $s3.secret }); actions = @("Admin", "Read", "Write", "List", "Tagging") }) }
        [IO.File]::WriteAllText((Join-Path $dir "seaweedfs-s3.json"), ($seaweed | ConvertTo-Json -Depth 6) + "`n")
    } else {
        $s3.bucket = "cvmatcher-$slug"
        Warn "FILE_STORE=s3 (hébergeur) : renseigner S3_ENDPOINT, S3_ACCESS_KEY, S3_SECRET_KEY dans config.app.env"
    }
}
$values = @{
    "__FQDN__" = $Fqdn; "__ADMIN_IP__" = $AdminIp; "__CUSTOMER_IPS__" = $CustomerIps; "__TAG__" = $Tag; "__SLUG__" = $slug
    "__PROFILES__" = ($profiles -join ","); "__AUTH_MODE__" = $AuthMode
    "__OAUTH2_PROVIDER__" = $(if ($AuthMode -eq "google") { "google" } else { "oidc" })
    "__OAUTH2_ISSUER__" = $(if ($AuthMode -eq "office365") { "https://login.microsoftonline.com/$OidcTenant/v2.0" }
        elseif ($kc) { "https://$Fqdn/auth/realms/cvmatcher" } else { "" })
    "__OAUTH2_CLIENT_ID__" = $(if ($kc) { "cvmatcher-web" } else { "" })
    "__OAUTH2_CLIENT_SECRET__" = $(if ($kc) { New-Secret 32 -UrlSafe } else { "" })
    "__OIDC_GROUP_ROLES__" = $(if ($kc) { "cvmatcher-administrator=administrator;cvmatcher-steward=steward;cvmatcher-recruiter=recruiter;cvmatcher-business-manager=business_manager;cvmatcher-visitor=visitor" } else { "" })
    "__KC_ADMIN_PASSWORD__" = $(if ($kc) { New-Secret 24 } else { "" })
    "__KC_DB_PASSWORD__" = $(if ($kc) { New-Secret 24 } else { "" })
    "__KC_SERVICE_SECRET__" = $(if ($kc) { New-Secret 32 -UrlSafe } else { "" })
    "__KC_SKIP_DISCOVERY__" = $(if ($kc) { "true" } else { "" })
    "__KC_LOGIN_URL__" = $(if ($kc) { "https://$Fqdn/auth/realms/cvmatcher/protocol/openid-connect/auth" } else { "" })
    "__KC_REDEEM_URL__" = $(if ($kc) { "http://keycloak:8080/auth/realms/cvmatcher/protocol/openid-connect/token" } else { "" })
    "__KC_JWKS_URL__" = $(if ($kc) { "http://keycloak:8080/auth/realms/cvmatcher/protocol/openid-connect/certs" } else { "" })
    "__ALLOWED_DOMAINS__" = $AllowedDomains
    "__SECRET_NEO4J__" = (New-Secret 24); "__SECRET_SESSION__" = (New-Secret 48)
    "__SECRET_FERNET__" = (New-Secret 32 -UrlSafe); "__SECRET_OAUTH2_COOKIE__" = (New-Secret 32 -UrlSafe)
    "__FILE_STORE__" = $FileStore; "__S3_ENDPOINT__" = $s3.endpoint; "__S3_BUCKET__" = $s3.bucket
    "__S3_ACCESS_KEY__" = $s3.access; "__S3_SECRET_KEY__" = $s3.secret
    "__CUSTOMER__" = $Customer; "__DATE__" = (Get-Date -Format "yyyy-MM-dd"); "__AUTHOR__" = $env:USERNAME
}
foreach ($pair in @(@("config.env.example", "config.env"), @("config.app.env.example", "config.app.env"), @("notes.md", "notes.md"))) {
    $text = [IO.File]::ReadAllText((Join-Path $tpl $pair[0])).Replace("`r", "")
    foreach ($k in $values.Keys) { $text = $text.Replace($k, [string]$values[$k]) }
    [IO.File]::WriteAllText((Join-Path $dir $pair[1]), $text)
}
New-Item -ItemType Directory -Path (Join-Path $dir "branding") | Out-Null
Write-Host "instance créée : $dir"
Write-Host "secrets générés dans config.app.env (non versionné) : à verser au coffre de l'instance"
if ($kc) {
    Write-Host "Keycloak : realm cvmatcher importé au premier démarrage ; retirer KEYCLOAK_ADMIN_PASSWORD ensuite"
    Write-Host "MFA : à imposer depuis CVMatcher, Administration > Utilisateurs > MFA obligatoire pour tous"
    Write-Host "           de config.app.env une fois l'instance démarrée ; personnes à créer dans la console Keycloak (« Email vérifié »)"
} else { Write-Host "OIDC : déclarer https://$Fqdn/oauth2/callback dans l'IdP, puis renseigner OAUTH2_CLIENT_ID et OAUTH2_CLIENT_SECRET" }
