#!/bin/bash
# CVMatcher - démarrage de Keycloak (monté en lecture seule, utilisé comme point d'entrée).
# Repris de Graph-RAG (keycloak/start.sh).
#
#  - Sans KC_BOOTSTRAP_ADMIN_PASSWORD (tous les démarrages après le premier), Keycloak refuse un nom
#    d'administrateur d'amorçage seul : les deux variables sont retirées.
#  - Avec ce mot de passe, une fois Keycloak prêt :
#     * la connexion du realm master passe sur l'adresse d'administration (KC_HOSTNAME_ADMIN, 127.0.0.1
#       seulement) : sinon l'administrateur se connecterait sur l'adresse PUBLIQUE (KC_HOSTNAME), où l'edge
#       refuse /auth/realms/master. Répété tant que le mot de passe est fourni.
#     * MFA pilotée par CVMatcher (ADR-28) : le parcours « browser-mfa » (mot de passe, puis code d'une
#       application d'authentification, configurée à la première connexion par qui n'en a pas) est créé s'il
#       manque, SANS être lié : c'est l'application (Administration ▸ Utilisateurs ▸ « MFA obligatoire pour
#       tous ») qui le lie comme parcours navigateur ou revient au parcours « browser » (code demandé seulement
#       à qui a configuré un authentificateur). L'activation par personne (Mon compte) passe aussi par
#       l'application.
#     * Compte de service de l'application (client confidentiel cvmatcher-admin, secret
#       CVMATCHER_KEYCLOAK_SERVICE_SECRET) : rôles realm-management view-users, manage-users, view-realm,
#       manage-realm (lier le parcours navigateur). Créé s'il manque ; son secret est réaligné sur la variable
#       à chaque démarrage (la variable fait foi). Vide : rien n'est créé, la MFA reste gérée dans Keycloak.
#     * Pas de seconde connexion pour configurer ou supprimer un authentificateur depuis la page de compte :
#       Keycloak en exige une si la dernière date de plus de 5 minutes ; CONFIGURE_TOTP et delete_credential
#       acceptent CVMATCHER_KEYCLOAK_AIA_MAX_AGE secondes à la place (défaut 43200 = la session de 12 h).
#       Une fois par realm également (attribut cvmatcherAiaMaxAge).
#     * Le client MCP (cvmatcher-mcp) reçoit les URI de redirection de CVMATCHER_KEYCLOAK_MCP_REDIRECT_URIS
#       qui lui manquent (realms importés avant leur ajout au fichier). Ajoute seulement, ne retire jamais.
#     * Enregistrement dynamique de clients (RFC 7591) pour les clients MCP qui l'exigent (ChatGPT), si
#       CVMATCHER_KEYCLOAK_DCR_TRUSTED_HOSTS est renseignée (ex. « chatgpt.com ») : la politique anonyme
#       « Trusted Hosts » accepte alors un enregistrement de partout, mais SEULEMENT pour des clients dont les
#       URI de redirection sont sur ces hôtes (« * » : tout hôte). La portée par défaut du realm
#       cvmatcher-api-audience met aud=cvmatcher-api dans leurs jetons (exigé par CVMatcher). Appliqué à chaque
#       démarrage tant que le mot de passe est fourni : la variable fait foi. Vide (défaut) : rien n'est
#       changé (Keycloak refuse l'enregistrement).
#    Tout est stocké dans la base de Keycloak et survit aux redémarrages.
set -u

KCADM=/opt/keycloak/bin/kcadm.sh
REALM=cvmatcher
FLOW=browser-mfa
FORMS=browser-mfa-forms
MCP_CLIENT=cvmatcher-mcp
SERVICE_CLIENT=cvmatcher-admin
# Rappels (callbacks) de clients MCP ajoutés depuis le premier import du realm
# (remplacés par CVMATCHER_KEYCLOAK_MCP_REDIRECT_URIS, séparés par des espaces).
MCP_REDIRECT_URIS="https://chatgpt.com/connector_platform_oauth_redirect"
AUDIENCE_SCOPE=cvmatcher-api-audience
API_AUDIENCE=cvmatcher-api

# Ajoute une exécution (authentificateur) à un parcours ; n'affiche rien.
add_execution() { "$KCADM" create "authentication/flows/$1/executions/execution" -r "$REALM" --config "$cfg" -s "provider=$2" >/dev/null 2>&1; }

# Fixe l'exigence de chaque exécution de $FLOW dont la ligne (id,nom,...) correspond à $1.
set_requirement() {
  local line id prio
  "$KCADM" get "authentication/flows/$FLOW/executions" -r "$REALM" --config "$cfg" \
    --format csv --noquotes --fields id,displayName,providerId,priority | grep -E "$1" | while IFS= read -r line; do
    id=$(echo "$line" | cut -d, -f1)
    prio=$(echo "$line" | cut -d, -f4)
    "$KCADM" update "authentication/flows/$FLOW/executions" -r "$REALM" --config "$cfg" \
      -b "{\"id\":\"$id\",\"requirement\":\"$2\",\"priority\":${prio:-0}}" >/dev/null
  done
}

# Crée le parcours $FLOW s'il manque (sans le lier : l'application choisit le parcours navigateur).
ensure_mfa_flow() {
  if "$KCADM" get "authentication/flows" -r "$REALM" --config "$cfg" --fields alias --format csv --noquotes | grep -qx "$FLOW"; then
    return 0
  fi
  "$KCADM" create authentication/flows -r "$REALM" --config "$cfg" -s "alias=$FLOW" -s providerId=basic-flow     -s topLevel=true -s builtIn=false -s "description=CVMatcher : mot de passe, puis code d'authentification pour tous" >/dev/null 2>&1 || return 1
  add_execution "$FLOW" auth-cookie || return 1
  add_execution "$FLOW" identity-provider-redirector || return 1
  "$KCADM" create "authentication/flows/$FLOW/executions/flow" -r "$REALM" --config "$cfg"     -s "alias=$FORMS" -s type=basic-flow -s provider=registration-page-form     -s "description=Identifiant, mot de passe et code d'authentification" >/dev/null 2>&1 || return 1
  add_execution "$FORMS" auth-username-password-form || return 1
  add_execution "$FORMS" auth-otp-form || return 1
  set_requirement ',auth-cookie,|,identity-provider-redirector,|^[^,]*,'"$FORMS"',' ALTERNATIVE
  set_requirement ',auth-username-password-form,|,auth-otp-form,' REQUIRED
}

# Compte de service de l'application ($SERVICE_CLIENT, secret $1) : créé s'il manque, secret réaligné, rôles
# d'administration des utilisateurs et du realm (MFA par personne, parcours navigateur).
ensure_service_client() {
  local id
  id=$("$KCADM" get clients -r "$REALM" --config "$cfg" -q "clientId=$SERVICE_CLIENT"     --fields id --format csv --noquotes 2>/dev/null | head -n 1)
  if [ -z "$id" ]; then
    "$KCADM" create clients -r "$REALM" --config "$cfg" -b "{
      \"clientId\": \"$SERVICE_CLIENT\", \"name\": \"CVMatcher - compte de service\",
      \"description\": \"API CVMatcher : MFA par personne et MFA obligatoire (ADR-28).\",
      \"enabled\": true, \"protocol\": \"openid-connect\", \"publicClient\": false,
      \"clientAuthenticatorType\": \"client-secret\", \"secret\": \"$1\",
      \"standardFlowEnabled\": false, \"implicitFlowEnabled\": false, \"directAccessGrantsEnabled\": false,
      \"serviceAccountsEnabled\": true}" >/dev/null 2>&1 || return 1
  else
    "$KCADM" update "clients/$id" -r "$REALM" --config "$cfg" -s "secret=$1" -s serviceAccountsEnabled=true >/dev/null 2>&1 || return 1
  fi
  "$KCADM" add-roles -r "$REALM" --config "$cfg" --uusername "service-account-$SERVICE_CLIENT"     --cclientid realm-management --rolename view-users --rolename manage-users     --rolename view-realm --rolename manage-realm >/dev/null 2>&1
}

# Actions de la page de compte (configurer / supprimer un authentificateur) sans nouvelle connexion
# pendant $1 secondes ; une fois par realm.
set_aia_max_age() {
  local action
  if "$KCADM" get "realms/$REALM" --config "$cfg" 2>/dev/null | grep -q '"cvmatcherAiaMaxAge"'; then
    return 0
  fi
  for action in CONFIGURE_TOTP delete_credential; do
    "$KCADM" update "authentication/required-actions/$action/config" -r "$REALM" --config "$cfg" \
      -b "{\"config\":{\"max_auth_age\":\"$1\"}}" >/dev/null 2>&1 || return 1
  done
  "$KCADM" update "realms/$REALM" --config "$cfg" -s "attributes.cvmatcherAiaMaxAge=$1" >/dev/null 2>&1
}

# Ajoute au client MCP chaque URI de redirection de $1 (séparées par des espaces) qui lui manque
# (realm-cvmatcher.json n'est importé qu'à la création du realm). Ajoute seulement : les URI posées par un
# administrateur sont conservées. Affiche les URI ajoutées.
ensure_mcp_redirect_uris() {
  local id current uri missing=""
  id=$("$KCADM" get clients -r "$REALM" --config "$cfg" -q "clientId=$MCP_CLIENT" \
    --fields id --format csv --noquotes 2>/dev/null | head -n 1)
  [ -n "$id" ] || return 1
  set -f   # des URI comme http://localhost/* ne sont pas des motifs de fichiers (exécuté dans $(...) : sans fuite)
  # {"redirectUris":["a","b"]} -> "a","b" (pas de jq dans l'image Keycloak)
  current=$("$KCADM" get "clients/$id" -r "$REALM" --config "$cfg" --fields redirectUris 2>/dev/null \
    | tr -d '\n' | sed -e 's/^[^[]*\[//' -e 's/\][^]]*$//' -e 's/^ *//' -e 's/ *$//')
  for uri in $1; do
    case "$current" in *"\"$uri\""*) continue ;; esac
    missing="$missing $uri"
    current="${current:+$current, }\"$uri\""
  done
  [ -n "$missing" ] || return 0
  "$KCADM" update "clients/$id" -r "$REALM" --config "$cfg" -b "{\"redirectUris\":[$current]}" >/dev/null 2>&1 || return 1
  echo "$missing"
}

# Portée cliente par défaut du realm ajoutant aud=cvmatcher-api aux jetons d'accès de tout client créé
# désormais (y compris enregistré dynamiquement). Les clients existants sont inchangés (cvmatcher-mcp a son
# propre mappeur d'audience).
ensure_audience_scope() {
  local id
  id=$("$KCADM" get client-scopes -r "$REALM" --config "$cfg" --fields id,name --format csv --noquotes 2>/dev/null \
    | grep ",$AUDIENCE_SCOPE\$" | cut -d, -f1 | head -n 1)
  if [ -z "$id" ]; then
    id=$("$KCADM" create client-scopes -r "$REALM" --config "$cfg" -i -b "{
      \"name\": \"$AUDIENCE_SCOPE\", \"protocol\": \"openid-connect\",
      \"description\": \"CVMatcher : aud=$API_AUDIENCE dans les jetons d'accès (MCP / A2A / API)\",
      \"attributes\": {\"include.in.token.scope\": \"false\", \"display.on.consent.screen\": \"false\"},
      \"protocolMappers\": [{\"name\": \"audience $API_AUDIENCE\", \"protocol\": \"openid-connect\",
        \"protocolMapper\": \"oidc-audience-mapper\", \"consentRequired\": false,
        \"config\": {\"included.custom.audience\": \"$API_AUDIENCE\", \"access.token.claim\": \"true\",
                     \"id.token.claim\": \"false\", \"introspection.token.claim\": \"true\"}}]}" 2>/dev/null) || return 1
    [ -n "$id" ] || return 1
  fi
  # (déjà par défaut : Keycloak répondrait 409, rien à faire)
  if "$KCADM" get "realms/$REALM/default-default-client-scopes" --config "$cfg" --fields id --format csv --noquotes 2>/dev/null \
      | grep -qx "$id"; then
    return 0
  fi
  "$KCADM" update "default-default-client-scopes/$id" -r "$REALM" --config "$cfg" >/dev/null 2>&1
}

# Politique d'enregistrement anonyme « Trusted Hosts » : requêtes de toute adresse, mais seulement pour des
# clients dont les URI sont sur les hôtes de $1 (séparés par espaces ou virgules). « * » : tout hôte -
# Keycloak refuse une politique Trusted Hosts qui ne vérifie rien, elle est donc supprimée (les autres
# politiques anonymes - consentement, nombre de clients, portées - s'appliquent toujours), et recréée quand
# une liste d'hôtes est fournie plus tard.
set_dcr_trusted_hosts() {
  local id hosts="" h parent
  id=$("$KCADM" get components -r "$REALM" --config "$cfg" \
    -q type=org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy \
    --fields id,name,subType --format csv --noquotes 2>/dev/null | grep ',Trusted Hosts,anonymous$' | cut -d, -f1 | head -n 1)
  if [ "$1" = "*" ]; then
    [ -z "$id" ] || "$KCADM" delete "components/$id" -r "$REALM" --config "$cfg" >/dev/null 2>&1
    return
  fi
  set -f
  for h in $(echo "$1" | tr ',' ' '); do hosts="${hosts:+$hosts,}\"$h\""; done
  set +f
  if [ -z "$id" ]; then
    parent=$("$KCADM" get "realms/$REALM" --config "$cfg" --fields id --format csv --noquotes 2>/dev/null | head -n 1)
    [ -n "$parent" ] || return 1
    "$KCADM" create components -r "$REALM" --config "$cfg" -b "{\"name\": \"Trusted Hosts\",
      \"providerId\": \"trusted-hosts\", \"subType\": \"anonymous\", \"parentId\": \"$parent\",
      \"providerType\": \"org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy\",
      \"config\": {\"trusted-hosts\": [$hosts], \"host-sending-registration-request-must-match\": [\"false\"],
                 \"client-uris-must-match\": [\"true\"]}}" >/dev/null 2>&1
    return
  fi
  "$KCADM" update "components/$id" -r "$REALM" --config "$cfg" \
    -s "config.\"trusted-hosts\"=[$hosts]" \
    -s 'config."host-sending-registration-request-must-match"=["false"]' \
    -s 'config."client-uris-must-match"=["true"]' >/dev/null 2>&1
}

if [ -z "${KC_BOOTSTRAP_ADMIN_PASSWORD:-}" ]; then
  unset KC_BOOTSTRAP_ADMIN_USERNAME KC_BOOTSTRAP_ADMIN_PASSWORD
else
  (
    cfg=/tmp/kcadm-cvmatcher.config
    kc_login() {
      "$KCADM" config credentials --config "$cfg" --server http://127.0.0.1:8080/auth \
        --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD" >/dev/null 2>&1
    }
    for _ in $(seq 1 120); do
      kc_login && break
      sleep 5
    done
    if [ -n "${KC_HOSTNAME_ADMIN:-}" ]; then
      if "$KCADM" update realms/master --config "$cfg" -s "attributes.frontendUrl=${KC_HOSTNAME_ADMIN}" >/dev/null 2>&1; then
        echo "[cvmatcher] connexion du realm master gardée sur ${KC_HOSTNAME_ADMIN}"
        # La nouvelle URL change l'émetteur du realm master : le jeton ci-dessus est refusé (401).
        # Nouvelle connexion avant les étapes du realm.
        kc_login || echo "[cvmatcher] AVERTISSEMENT : nouvelle connexion impossible après le changement d'URL" >&2
      else
        echo "[cvmatcher] AVERTISSEMENT : URL d'administration du realm master non fixée (${KC_HOSTNAME_ADMIN})" >&2
      fi
    fi
    if ensure_mfa_flow; then
      echo "[cvmatcher] realm $REALM : parcours $FLOW disponible (MFA obligatoire pilotée par CVMatcher)"
    else
      echo "[cvmatcher] AVERTISSEMENT : parcours $FLOW non créé dans le realm $REALM" >&2
    fi
    if [ -n "${CVMATCHER_KEYCLOAK_SERVICE_SECRET:-}" ]; then
      if ensure_service_client "$CVMATCHER_KEYCLOAK_SERVICE_SECRET"; then
        echo "[cvmatcher] realm $REALM : compte de service $SERVICE_CLIENT prêt (MFA pilotée par CVMatcher)"
      else
        echo "[cvmatcher] AVERTISSEMENT : compte de service $SERVICE_CLIENT non configuré (realm $REALM)" >&2
      fi
    else
      echo "[cvmatcher] realm $REALM : KEYCLOAK_SERVICE_CLIENT_SECRET vide, la MFA se gère dans Keycloak" >&2
    fi
    if set_aia_max_age "${CVMATCHER_KEYCLOAK_AIA_MAX_AGE:-43200}"; then
      echo "[cvmatcher] realm $REALM : authentificateur configurable depuis la page de compte sans nouvelle connexion (${CVMATCHER_KEYCLOAK_AIA_MAX_AGE:-43200} s)"
    else
      echo "[cvmatcher] AVERTISSEMENT : max_auth_age non fixé sur le realm $REALM" >&2
    fi
    if added=$(ensure_mcp_redirect_uris "${CVMATCHER_KEYCLOAK_MCP_REDIRECT_URIS:-$MCP_REDIRECT_URIS}"); then
      if [ -n "$added" ]; then
        echo "[cvmatcher] realm $REALM : le client $MCP_CLIENT accepte les URI de redirection$added"
      fi
    else
      echo "[cvmatcher] AVERTISSEMENT : URI de redirection du client $MCP_CLIENT non ajoutées (realm $REALM)" >&2
    fi
    if [ -n "${CVMATCHER_KEYCLOAK_DCR_TRUSTED_HOSTS:-}" ]; then
      if ensure_audience_scope && set_dcr_trusted_hosts "$CVMATCHER_KEYCLOAK_DCR_TRUSTED_HOSTS"; then
        echo "[cvmatcher] realm $REALM : enregistrement dynamique pour les URI de redirection sur : $CVMATCHER_KEYCLOAK_DCR_TRUSTED_HOSTS (jetons aud=$API_AUDIENCE)"
      else
        echo "[cvmatcher] AVERTISSEMENT : enregistrement dynamique non configuré (realm $REALM)" >&2
      fi
    fi
    rm -f "$cfg"
  ) &
fi

exec /opt/keycloak/bin/kc.sh "$@"
