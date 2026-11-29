#!/usr/bin/env bash
#
# Déploie le site vitrine Clap'in (Next.js) sur un VPS Ubuntu/Debian via SSH + rsync + Docker.
# Gère à la fois le premier déploiement (Nginx + certificat HTTPS Let's Encrypt)
# et les redéploiements suivants.
#
# Architecture sur le VPS :
#   - Conteneur Docker `clapin_website` écoutant en local sur 127.0.0.1:8011
#     (le backend Lapinou occupe déjà 127.0.0.1:8010)
#   - Nginx système reverse-proxy https://clap-in.elienoel.dev -> 127.0.0.1:8011
#
# Usage :
#   ./deploy/deploy-website.sh --host <IP_OU_DOMAINE_VPS> --user <USER_SSH> [--email <EMAIL_SSL>]
#
# Exemple premier déploiement :
#   ./deploy/deploy-website.sh --host 123.45.67.89 --user ubuntu --email contact@elienoel.dev
#
# Exemple redéploiement rapide (Nginx + SSL déjà en place) :
#   ./deploy/deploy-website.sh --host 123.45.67.89 --user ubuntu
#
# Vous pouvez aussi définir VPS_HOST, VPS_USER, VPS_PORT, SSL_EMAIL dans votre environnement.

set -euo pipefail

# ---------- Valeurs par défaut ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LOCAL_WEBSITE_DIR="$PROJECT_ROOT/website"

VPS_HOST="${VPS_HOST:-}"
VPS_USER="${VPS_USER:-}"
VPS_PORT="${VPS_PORT:-22}"
SSH_KEY="${SSH_KEY:-}"

DOMAIN="${DOMAIN:-clap-in.elienoel.dev}"
SSL_EMAIL="${SSL_EMAIL:-}"
REMOTE_PATH="${REMOTE_PATH:-/projects/clap-in-website}"
APP_PORT="${APP_PORT:-8011}"
CONTAINER_NAME="clapin_website"
IMAGE_NAME="clapin-website:latest"
FORCE_NGINX=false

# ---------- Lecture des arguments ----------
while [ $# -gt 0 ]; do
    case "$1" in
        --host)        VPS_HOST="$2"; shift 2 ;;
        --user)        VPS_USER="$2"; shift 2 ;;
        --port)        VPS_PORT="$2"; shift 2 ;;
        --key)         SSH_KEY="$2"; shift 2 ;;
        --domain)      DOMAIN="$2"; shift 2 ;;
        --email)       SSL_EMAIL="$2"; shift 2 ;;
        --remote-path) REMOTE_PATH="$2"; shift 2 ;;
        --app-port)    APP_PORT="$2"; shift 2 ;;
        --setup-nginx) FORCE_NGINX=true; shift ;;
        -h|--help)
            grep '^#' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "Argument inconnu : $1" >&2; exit 1 ;;
    esac
done

# ---------- Vérifications locales ----------
if [ ! -d "$LOCAL_WEBSITE_DIR" ]; then
    echo "Erreur : dossier introuvable : $LOCAL_WEBSITE_DIR" >&2
    exit 1
fi

[ -z "$VPS_HOST" ] && read -r -p "Adresse IP ou domaine du VPS : " VPS_HOST
[ -z "$VPS_USER" ] && read -r -p "Utilisateur SSH (ex: root, ubuntu) : " VPS_USER

SSH_OPTS=(-p "$VPS_PORT" -o StrictHostKeyChecking=accept-new)
if [ -n "$SSH_KEY" ]; then
    SSH_OPTS+=(-i "$SSH_KEY")
fi
SSH_TARGET="${VPS_USER}@${VPS_HOST}"

echo
echo "== Récapitulatif du déploiement =="
echo "Serveur        : $SSH_TARGET (port $VPS_PORT)"
echo "Domaine        : https://$DOMAIN"
echo "Dossier distant: $REMOTE_PATH"
echo "Port local VPS : 127.0.0.1:$APP_PORT"
echo

# ---------- 1. Préparer le dossier distant ----------
echo "[1/4] Préparation du dossier distant sur le VPS..."
ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo mkdir -p '$REMOTE_PATH' && sudo chown -R \"\$USER\":\"\$USER\" '$REMOTE_PATH'"

# ---------- 2. Synchroniser le code du site via rsync ----------
echo "[2/4] Envoi des fichiers du site via rsync..."
RSYNC_SSH="ssh -p $VPS_PORT -o StrictHostKeyChecking=accept-new"
if [ -n "$SSH_KEY" ]; then
    RSYNC_SSH="$RSYNC_SSH -i $SSH_KEY"
fi

rsync -avz --delete \
    --exclude 'node_modules' \
    --exclude '.next' \
    --exclude '.git' \
    --exclude '.DS_Store' \
    --exclude 'tsconfig.tsbuildinfo' \
    -e "$RSYNC_SSH" \
    "$LOCAL_WEBSITE_DIR/" "${SSH_TARGET}:${REMOTE_PATH}/"

# ---------- 3. Build & démarrage du conteneur Docker sur le VPS ----------
echo "[3/4] Build de l'image Docker et démarrage du conteneur sur le VPS..."
ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- "$REMOTE_PATH" "$IMAGE_NAME" "$CONTAINER_NAME" "$APP_PORT" <<'REMOTE_DOCKER'
set -euo pipefail
REMOTE_PATH="$1"
IMAGE_NAME="$2"
CONTAINER_NAME="$3"
APP_PORT="$4"

if ! command -v docker >/dev/null 2>&1; then
    echo "Docker n'est pas installé sur le VPS. Installation en cours..."
    curl -fsSL https://get.docker.com | sudo sh
    sudo usermod -aG docker "$USER" || true
fi

DOCKER="sudo docker"
if groups "$USER" | grep -qw docker; then
    DOCKER="docker"
fi

cd "$REMOTE_PATH"
$DOCKER build -t "$IMAGE_NAME" .

$DOCKER rm -f "$CONTAINER_NAME" 2>/dev/null || true
$DOCKER run -d \
    --name "$CONTAINER_NAME" \
    --restart unless-stopped \
    -p "127.0.0.1:${APP_PORT}:3000" \
    "$IMAGE_NAME"

$DOCKER image prune -f >/dev/null 2>&1 || true

# Vérification rapide que le conteneur tourne
sleep 2
$DOCKER ps --filter "name=${CONTAINER_NAME}" --format "Conteneur {{.Names}} : {{.Status}}"
REMOTE_DOCKER

# ---------- 4. Configuration Nginx système + SSL Let's Encrypt (si besoin) ----------
echo "[4/4] Vérification de Nginx et du certificat HTTPS pour $DOMAIN..."
ssh "${SSH_OPTS[@]}" "$SSH_TARGET" bash -s -- "$DOMAIN" "$APP_PORT" "$SSL_EMAIL" "$FORCE_NGINX" <<'REMOTE_NGINX'
set -euo pipefail
DOMAIN="$1"
APP_PORT="$2"
SSL_EMAIL="$3"
FORCE_NGINX="$4"

if [ -d /etc/nginx/sites-enabled ]; then
    VHOST_PATH="/etc/nginx/sites-available/$DOMAIN"
    USES_SITES_ENABLED=true
else
    VHOST_PATH="/etc/nginx/conf.d/$DOMAIN.conf"
    USES_SITES_ENABLED=false
fi

if [ ! -f "$VHOST_PATH" ] || [ "$FORCE_NGINX" = "true" ]; then
    echo "Configuration du vhost Nginx pour $DOMAIN..."

    if ! command -v nginx >/dev/null 2>&1 || ! command -v certbot >/dev/null 2>&1; then
        sudo apt-get update
        sudo apt-get install -y --no-install-recommends nginx certbot python3-certbot-nginx
    fi

    sudo tee "$VHOST_PATH" > /dev/null <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    location / {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection 'upgrade';
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
    }
}
EOF

    if [ "$USES_SITES_ENABLED" = "true" ]; then
        sudo ln -sf "$VHOST_PATH" "/etc/nginx/sites-enabled/$DOMAIN"
    fi

    sudo nginx -t
    sudo systemctl reload nginx
    echo "Vhost Nginx activé ($VHOST_PATH)."

    # Certificat SSL Let's Encrypt
    if [ ! -d "/etc/letsencrypt/live/$DOMAIN" ]; then
        if [ -n "$SSL_EMAIL" ]; then
            sudo certbot --nginx -d "$DOMAIN" --email "$SSL_EMAIL" --agree-tos --non-interactive --redirect
        else
            echo "Aucun --email fourni : lancement de certbot avec --register-unsafely-without-email..."
            sudo certbot --nginx -d "$DOMAIN" --register-unsafely-without-email --agree-tos --non-interactive --redirect
        fi
    else
        echo "Certificat Let's Encrypt déjà présent pour $DOMAIN."
    fi
else
    echo "Vhost Nginx déjà configuré ($VHOST_PATH), rien à modifier."
fi
REMOTE_NGINX

echo
echo "Déploiement terminé ! Le site devrait être accessible sur : https://${DOMAIN}/"
