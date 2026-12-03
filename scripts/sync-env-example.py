"""Régénère kit/compose/.env.example depuis cvmatcher/.env.example (la référence), avec les valeurs de production.

Usage (depuis CVMatcher-Deploy) : python scripts/sync-env-example.py [chemin de cvmatcher/.env.example]
Mêmes sections, variables et commentaires que la référence ; seuls changent les défauts propres à la production
(images, HTTPS, aucun identifiant de développement, durée de session, délai A2A sous le proxy Apache).
"""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REF = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT.parent / "cvmatcher" / ".env.example"
OUT = ROOT / "kit" / "compose" / ".env.example"
FQDN = "cvmatcher-client.example.fr"

HEADER = f"""# =============================================================================
#  CVMatcher — environnement de PRODUCTION (copier en .env, ne jamais versionner .env)
#
#  Pour docker-compose.yaml du kit (images Docker Hub). Mêmes variables que le .env.example de la stack de
#  développement ; seuls diffèrent les défauts de production (HTTPS, aucun identifiant de développement).
#  Les secrets sont générés par scripts/new-instance.ps1 ; ne jamais réutiliser une valeur entre instances.
#  Une variable laissée vide prend la valeur par défaut du code.
#  Généré par scripts/sync-env-example.py depuis cvmatcher/.env.example : ne pas modifier à la main.
# =============================================================================

# ── Images ───────────────────────────────────────────────────────────────────
#  Docker Hub : <namespace>/cvmatcher-{{app,web,docproc}}, publiques (aucun login).
#  « latest » par défaut ; un tag versionné fige la version.
CVMATCHER_IMAGE_NAMESPACE=acceliance
TAG=latest

"""

# (texte de la référence, texte de production) : chaque texte doit apparaître exactement une fois
REPLACEMENTS = [
    (
        "DATA_ENCRYPTION_KEY=\n",
        "DATA_ENCRYPTION_KEY=\n#  Pendant une rotation seulement (§4.6) : ancienne(s) clé(s), déchiffrement seul\n"
        "# DATA_ENCRYPTION_KEY_PREVIOUS=\n",
    ),
    (
        "#  URL publique https://<fqdn> : domaine de la licence, carte A2A, redirection OIDC\n"
        "#  (vide : http://localhost:8091 pour oauth2-proxy, INSTANCE_FQDN pour la licence)\nPUBLIC_URL=\n"
        "#  Domaine de l'instance quand PUBLIC_URL est vide (comparé au domaine de la licence)\nINSTANCE_FQDN=localhost",
        "#  URL publique https://<fqdn> : domaine de la licence, carte A2A, redirection OIDC, émetteur Keycloak (obligatoire)\n"
        f"PUBLIC_URL=https://{FQDN}\n"
        f"#  Domaine de l'instance (obligatoire, comparé au domaine de la licence)\nINSTANCE_FQDN={FQDN}",
    ),
    (
        "NEO4J_HEAP_MAX_SIZE=1G\nNEO4J_PAGECACHE_SIZE=512M",
        "#  Mémoire Neo4j (§8) : 1536m/1536m pour une VM de 8 Go ; 4G/4G pour 16 Go ; 8G/12G pour 32 Go.\n"
        "NEO4J_HEAP_MAX_SIZE=1536m\nNEO4J_PAGECACHE_SIZE=1536m",
    ),
    (
        "#  HTTP sans TLS en local : pas de cookie `Secure`\nCOOKIE_SECURE=false\nSESSION_TTL_HOURS=12",
        "#  COOKIE_SECURE est forcé à true par le compose de production (HTTPS)\nSESSION_TTL_HOURS=8",
    ),
    (
        "#  local | s3 (s3 en local : profil compose `files-seaweedfs`, identités dans tools/seaweedfs-s3.json)\n"
        "FILE_STORE=local\nS3_ENDPOINT=http://seaweedfs:8333\nS3_BUCKET=cvmatcher\nS3_ACCESS_KEY=cvmatcher\n"
        "S3_SECRET_KEY=cvmatcher-secret",
        "#  local | s3 (s3 local : profil compose `files-seaweedfs`, identités dans le secret secrets/seaweedfs-s3.json)\n"
        "FILE_STORE=local\nS3_ENDPOINT=\nS3_BUCKET=\nS3_ACCESS_KEY=\nS3_SECRET_KEY=",
    ),
    ("MCP_ENABLED=true\n", "MCP_ENABLED=\n"),
    (
        "MCP_ALLOWED_HOSTS=\nMCP_ALLOWED_ORIGINS=\n",
        f"MCP_ALLOWED_HOSTS={FQDN}:*\nMCP_ALLOWED_ORIGINS=https://{FQDN}\n",
    ),
    (
        "#  URL publiée dans la carte A2A : l'edge transmet Host sans le port de publication\n"
        "A2A_PUBLIC_URL=http://localhost:8091/api\n#  Durée maximale d'une tâche A2A (s)\nA2A_TASK_TIMEOUT=3600",
        f"#  URL publiée dans la carte A2A\nA2A_PUBLIC_URL=https://{FQDN}/api\n"
        "#  Durée maximale d'une tâche A2A (s) : sous le délai du proxy Apache (04-apache.sh)\nA2A_TASK_TIMEOUT=240",
    ),
    (
        "#  Clé d'API de Qdrant (vide = sans clé, développement seulement ; obligatoire en production)",
        "#  Clé d'API de Qdrant (obligatoire avec le profil vectors-qdrant, contrôlée par lib/guards.ps1)",
    ),
    (
        "console d'administration sur l'hôte seulement : http://127.0.0.1:8191/auth/admin (utilisateur KEYCLOAK_ADMIN).",
        "console d'administration par tunnel SSH vers 127.0.0.1:8191/auth/admin (utilisateur KEYCLOAK_ADMIN).",
    ),
]


def main() -> None:
    s = REF.read_text(encoding="utf-8")
    s = HEADER + s[s.index("# ── Secrets OBLIGATOIRES") :]
    for old, new in REPLACEMENTS:
        if s.count(old) != 1:
            raise SystemExit(f"texte de référence introuvable ou ambigu, script à mettre à jour :\n{old}")
        s = s.replace(old, new)
    s = s.replace("http://localhost:8091", f"https://{FQDN}").replace("https://cvmatcher.example.fr", f"https://{FQDN}")
    if "localhost" in s.replace("localhost uniquement", ""):
        raise SystemExit("une adresse localhost subsiste dans le .env.example du kit")
    OUT.write_text(s, encoding="utf-8", newline="\n")
    print(f"{OUT.relative_to(ROOT)} régénéré depuis {REF}")


if __name__ == "__main__":
    main()
