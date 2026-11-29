#!/usr/bin/env bash
#
# One-time (and re-runnable) production server setup for the Clap'in website.
# Run this directly ON the Ubuntu/Debian VPS (as a user with sudo rights).
#
# It installs git & Docker if needed, clones/pulls the website repo
# (https://github.com/elienoel/lapinou-landing-page.git), builds and starts
# the Next.js standalone Docker container on 127.0.0.1:8011 (the Lapinou
# backend already occupies 127.0.0.1:8010), configures the host-level Nginx
# reverse proxy for $DOMAIN, and obtains the Let's Encrypt HTTPS certificate
# via certbot.
#
# Usage example:
#   chmod +x setup-website-server.sh
#   ./setup-website-server.sh --domain clap-in.elienoel.dev --email admin@elienoel.dev
#
# For private repos, make sure the server has Git credentials (SSH deploy key
# or HTTPS URL with token via --repo).

set -euo pipefail

# ---------- Defaults ----------
REPO_URL="https://github.com/elienoel/lapinou-landing-page.git"
BRANCH="main"
DEPLOY_PATH="/projects/lapinou-landing-page"
DOMAIN="clap-in.elienoel.dev"
EMAIL=""
APP_PORT="8011"
CONTAINER_NAME="clapin_website"
IMAGE_NAME="clapin-website:latest"

# ---------- Parse arguments ----------
while [ $# -gt 0 ]; do
    case "$1" in
        --domain)      DOMAIN="$2"; shift 2 ;;
        --email)       EMAIL="$2"; shift 2 ;;
        --repo)        REPO_URL="$2"; shift 2 ;;
        --branch)      BRANCH="$2"; shift 2 ;;
        --deploy-path) DEPLOY_PATH="$2"; shift 2 ;;
        --app-port)    APP_PORT="$2"; shift 2 ;;
        -h|--help)
            grep '^#' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

# ---------- Prompt for anything required but missing ----------
[ -z "$DOMAIN" ] && read -r -p "Domain name (e.g. clap-in.elienoel.dev): " DOMAIN
[ -z "$EMAIL" ] && read -r -p "Email for Let's Encrypt renewal notices: " EMAIL

echo
echo "== Configuration summary =="
echo "Domain:         $DOMAIN"
echo "Deploy path:    $DEPLOY_PATH"
echo "Website repo:   $REPO_URL @ $BRANCH"
echo "Local port:     127.0.0.1:$APP_PORT"
echo "Container:      $CONTAINER_NAME"
echo

# ---------- 1. Install base packages (git) ----------
if ! command -v git >/dev/null 2>&1; then
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends git
fi

# ---------- 2. Install Docker ----------
if ! command -v docker >/dev/null 2>&1; then
    echo "Installing Docker..."
    curl -fsSL https://get.docker.com | sudo sh
    sudo usermod -aG docker "$USER"
    echo "Docker installed. You may need to log out/in for group changes to apply."
else
    echo "Docker already installed, skipping."
fi

DOCKER="sudo docker"
if groups "$USER" | grep -qw docker; then
    DOCKER="docker"
fi

# ---------- 3. Clone or update the website repo ----------
if [ -d "$DEPLOY_PATH/.git" ]; then
    echo "Website repo already present at $DEPLOY_PATH, pulling latest $BRANCH..."
    git -C "$DEPLOY_PATH" fetch origin "$BRANCH"
    git -C "$DEPLOY_PATH" checkout "$BRANCH"
    git -C "$DEPLOY_PATH" pull --ff-only origin "$BRANCH"
else
    echo "Cloning $REPO_URL ($BRANCH) into $DEPLOY_PATH..."
    sudo mkdir -p "$(dirname "$DEPLOY_PATH")"
    sudo git clone --branch "$BRANCH" "$REPO_URL" "$DEPLOY_PATH"
    sudo chown -R "$USER":"$USER" "$DEPLOY_PATH"
fi

WEBSITE_REV="$(git -C "$DEPLOY_PATH" rev-parse --short HEAD)"

# ---------- 4. Build the Next.js image and start the container ----------
cd "$DEPLOY_PATH"
echo "Building Docker image $IMAGE_NAME (@ $WEBSITE_REV)..."
$DOCKER build -t "$IMAGE_NAME" .

$DOCKER rm -f "$CONTAINER_NAME" 2>/dev/null || true
$DOCKER run -d \
    --name "$CONTAINER_NAME" \
    --restart unless-stopped \
    -p "127.0.0.1:${APP_PORT}:3000" \
    "$IMAGE_NAME"

$DOCKER image prune -f >/dev/null 2>&1 || true

# ---------- 5. Install nginx/certbot on the host if needed ----------
if ! command -v nginx >/dev/null 2>&1 || ! command -v certbot >/dev/null 2>&1; then
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends nginx certbot python3-certbot-nginx
fi

# ---------- 6. Host Nginx vhost: reverse-proxy $DOMAIN to the container ----------
if [ -d /etc/nginx/sites-enabled ]; then
    VHOST_PATH="/etc/nginx/sites-available/$DOMAIN"
else
    VHOST_PATH="/etc/nginx/conf.d/$DOMAIN.conf"
fi

if [ ! -f "$VHOST_PATH" ]; then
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

    if [ -d /etc/nginx/sites-enabled ]; then
        sudo ln -sf "$VHOST_PATH" "/etc/nginx/sites-enabled/$DOMAIN"
    fi

    sudo nginx -t
    sudo systemctl reload nginx
    echo "Host Nginx vhost written to $VHOST_PATH and reloaded."
else
    echo "Host Nginx vhost already exists at $VHOST_PATH, keeping existing config."
fi

# ---------- 7. Get/renew the Let's Encrypt certificate ----------
if [ ! -d "/etc/letsencrypt/live/$DOMAIN" ]; then
    sudo certbot --nginx -d "$DOMAIN" --email "$EMAIL" --agree-tos --non-interactive --redirect
else
    echo "Let's Encrypt certificate already present for $DOMAIN."
fi

echo
echo "Setup complete! Website (@ $WEBSITE_REV) should now be reachable at https://$DOMAIN"
