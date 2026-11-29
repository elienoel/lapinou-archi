#!/usr/bin/env bash
#
# One-time production server setup for the Lapinou stack (backend + website).
# Run this ONCE on a fresh Ubuntu/Debian server (as a user with sudo rights).
#
# It installs Docker, clones the infra repo (docker-compose.prod.yml + deploy/),
# the backend app repo (into <deploy-path>/backend), and the website repo
# (into <deploy-path>/website), generates the .env file, builds + starts the
# stack, and wires up the host-level Nginx (vhosts + Let's Encrypt certs via
# certbot's nginx plugin) for both the backend ($DOMAIN) and the website
# ($WEBSITE_DOMAIN).
#
# This server already runs a host-level Nginx for other domains and owns
# ports 80/443:
#   - lapinou_nginx (backend) listens on 127.0.0.1:8010
#   - lapinou_website (Next.js) listens on 127.0.0.1:8011
# This script adds host Nginx vhosts for both domains and runs `certbot --nginx`
# to get the real certificates -- nothing left to do by hand.
#
# Repos are private, so the server needs its own git credentials (SSH deploy
# key, or HTTPS URLs containing a token) -- see --repo, --backend-repo and
# --website-repo below. There is no Docker registry involved: images are built
# directly on the server.
#
# Sensitive values (DB password, Django secret key) are NEVER hardcoded here:
# pass them as flags, or leave them out and you will be prompted with hidden
# input.
#
# Usage example:
#   ./setup-server.sh \
#     --domain api.clap-in.elienoel.dev \
#     --website-domain clap-in.elienoel.dev \
#     --email admin@elienoel.dev

set -euo pipefail


# ---------- Defaults ----------
# Infra repo: contains docker-compose.prod.yml + deploy/ at its root.
REPO_URL="https://github.com/elienoel/lapinou-archi.git"
# Backend app repo: contains the Django source + Dockerfile.
BACKEND_REPO_URL="https://github.com/elienoel/lapinou-backend.git"
# Website repo: contains the Next.js landing page + Dockerfile.
WEBSITE_REPO_URL="https://github.com/elienoel/lapinou-landing-page.git"
BRANCH="prod"
WEBSITE_BRANCH="main"
DEPLOY_PATH="/projects/lapinou-archi"
DB_NAME="lapinou"
DB_USER="lapinou"
DB_PASSWORD=""
SECRET_KEY=""
DOMAIN=""
WEBSITE_DOMAIN=""
EMAIL=""
ALLOWED_HOSTS=""

# ---------- Parse arguments ----------
while [ $# -gt 0 ]; do
    case "$1" in
        --domain)         DOMAIN="$2"; shift 2 ;;
        --website-domain) WEBSITE_DOMAIN="$2"; shift 2 ;;
        --email)          EMAIL="$2"; shift 2 ;;
        --repo)           REPO_URL="$2"; shift 2 ;;
        --backend-repo)   BACKEND_REPO_URL="$2"; shift 2 ;;
        --website-repo)   WEBSITE_REPO_URL="$2"; shift 2 ;;
        --branch)         BRANCH="$2"; shift 2 ;;
        --website-branch) WEBSITE_BRANCH="$2"; shift 2 ;;
        --deploy-path)    DEPLOY_PATH="$2"; shift 2 ;;
        --db-name)        DB_NAME="$2"; shift 2 ;;
        --db-user)        DB_USER="$2"; shift 2 ;;
        --db-password)    DB_PASSWORD="$2"; shift 2 ;;
        --secret-key)     SECRET_KEY="$2"; shift 2 ;;
        --allowed-hosts)  ALLOWED_HOSTS="$2"; shift 2 ;;
        -h|--help)
            grep '^#' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

# ---------- Prompt for anything required but missing ----------
[ -z "$DOMAIN" ] && read -r -p "Backend domain name (e.g. api.clap-in.elienoel.dev): " DOMAIN
if [ -z "$WEBSITE_DOMAIN" ]; then
    read -r -p "Website domain name [clap-in.elienoel.dev]: " WEBSITE_DOMAIN
    WEBSITE_DOMAIN="${WEBSITE_DOMAIN:-clap-in.elienoel.dev}"
fi
[ -z "$EMAIL" ] && read -r -p "Email for Let's Encrypt renewal notices: " EMAIL
[ -z "$ALLOWED_HOSTS" ] && ALLOWED_HOSTS="$DOMAIN"

if [ -z "$DB_PASSWORD" ]; then
    read -r -s -p "PostgreSQL password for user '$DB_USER': " DB_PASSWORD
    echo
fi

if [ -z "$SECRET_KEY" ]; then
    read -r -s -p "Django SECRET_KEY (leave empty to auto-generate): " SECRET_KEY
    echo
    if [ -z "$SECRET_KEY" ]; then
        SECRET_KEY="$(python3 -c 'import secrets; print(secrets.token_urlsafe(50))' 2>/dev/null || openssl rand -base64 50)"
        echo "Generated a random SECRET_KEY."
    fi
fi

echo
echo "== Configuration summary =="
echo "Backend domain:  $DOMAIN (127.0.0.1:8010)"
echo "Website domain:  $WEBSITE_DOMAIN (127.0.0.1:8011)"
echo "Deploy path:     $DEPLOY_PATH"
echo "Infra repo:      $REPO_URL @ $BRANCH"
echo "Backend repo:    $BACKEND_REPO_URL @ $BRANCH"
echo "Website repo:    $WEBSITE_REPO_URL @ $WEBSITE_BRANCH"
echo "DB name/user:    $DB_NAME / $DB_USER"
echo

# ---------- 1. Install base packages (git, envsubst) ----------
if ! command -v git >/dev/null 2>&1 || ! command -v envsubst >/dev/null 2>&1; then
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends git gettext-base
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

# ---------- 3. Clone or update the infra repo ----------
if [ -d "$DEPLOY_PATH/.git" ]; then
    echo "Infra repo already present at $DEPLOY_PATH, pulling latest $BRANCH..."
    git -C "$DEPLOY_PATH" fetch origin "$BRANCH"
    git -C "$DEPLOY_PATH" checkout "$BRANCH"
    git -C "$DEPLOY_PATH" pull origin "$BRANCH"
else
    echo "Cloning $REPO_URL ($BRANCH) into $DEPLOY_PATH..."
    sudo mkdir -p "$(dirname "$DEPLOY_PATH")"
    sudo git clone --branch "$BRANCH" "$REPO_URL" "$DEPLOY_PATH"
    sudo chown -R "$USER":"$USER" "$DEPLOY_PATH"
fi

# ---------- 4. Clone or update the backend app repo ----------
BACKEND_PATH="$DEPLOY_PATH/backend"
if [ -d "$BACKEND_PATH/.git" ]; then
    echo "Backend repo already present at $BACKEND_PATH, pulling latest $BRANCH..."
    git -C "$BACKEND_PATH" fetch origin "$BRANCH"
    git -C "$BACKEND_PATH" checkout "$BRANCH"
    git -C "$BACKEND_PATH" pull origin "$BRANCH"
else
    echo "Cloning $BACKEND_REPO_URL ($BRANCH) into $BACKEND_PATH..."
    git clone --branch "$BRANCH" "$BACKEND_REPO_URL" "$BACKEND_PATH"
fi

# ---------- 5. Clone or update the website repo ----------
WEBSITE_PATH="$DEPLOY_PATH/website"
if [ -d "$WEBSITE_PATH/.git" ]; then
    echo "Website repo already present at $WEBSITE_PATH, pulling latest $WEBSITE_BRANCH..."
    git -C "$WEBSITE_PATH" fetch origin "$WEBSITE_BRANCH"
    git -C "$WEBSITE_PATH" checkout "$WEBSITE_BRANCH"
    git -C "$WEBSITE_PATH" pull origin "$WEBSITE_BRANCH"
else
    echo "Cloning $WEBSITE_REPO_URL ($WEBSITE_BRANCH) into $WEBSITE_PATH..."
    git clone --branch "$WEBSITE_BRANCH" "$WEBSITE_REPO_URL" "$WEBSITE_PATH"
fi

cd "$DEPLOY_PATH"

# ---------- 6. Generate .env ----------
cat > .env <<EOF
DEBUG=False
SECRET_KEY=${SECRET_KEY}
ALLOWED_HOSTS=${ALLOWED_HOSTS}
CSRF_TRUSTED_ORIGINS=https://${DOMAIN},https://${WEBSITE_DOMAIN}
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
DOMAIN=${DOMAIN}
WEBSITE_DOMAIN=${WEBSITE_DOMAIN}
EOF
chmod 600 .env
echo ".env written to $DEPLOY_PATH/.env"

# ---------- 7. Generate nginx.conf from template ----------
DOMAIN="$DOMAIN" envsubst '${DOMAIN}' < deploy/nginx.conf.template > deploy/nginx.conf
echo "deploy/nginx.conf generated for domain $DOMAIN"

# ---------- 8. Build the backend & website images and start the stack ----------
$DOCKER compose -f docker-compose.prod.yml build backend website
$DOCKER compose -f docker-compose.prod.yml up -d

# ---------- 9. Install nginx/certbot on the host if needed ----------
if ! command -v nginx >/dev/null 2>&1 || ! command -v certbot >/dev/null 2>&1; then
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends nginx certbot python3-certbot-nginx
fi

# ---------- 10. Host Nginx vhosts: reverse-proxy backend & website ----------
configure_vhost() {
    local vhost_domain="$1"
    local upstream_port="$2"
    local vhost_path

    if [ -d /etc/nginx/sites-enabled ]; then
        vhost_path="/etc/nginx/sites-available/$vhost_domain"
    else
        vhost_path="/etc/nginx/conf.d/$vhost_domain.conf"
    fi

    sudo tee "$vhost_path" > /dev/null <<EOF
server {
    listen 80;
    server_name ${vhost_domain};
    client_max_body_size 20M;

    location / {
        proxy_pass http://127.0.0.1:${upstream_port};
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
        sudo ln -sf "$vhost_path" "/etc/nginx/sites-enabled/$vhost_domain"
    fi

    echo "Host Nginx vhost written to $vhost_path (127.0.0.1:${upstream_port})."
}

configure_vhost "$DOMAIN" "8010"
configure_vhost "$WEBSITE_DOMAIN" "8011"

sudo nginx -t
sudo systemctl reload nginx
echo "Host Nginx reloaded."

# ---------- 11. Get/renew Let's Encrypt certificates ----------
sudo certbot --nginx -d "$DOMAIN" --email "$EMAIL" --agree-tos --non-interactive --redirect
sudo certbot --nginx -d "$WEBSITE_DOMAIN" --email "$EMAIL" --agree-tos --non-interactive --redirect

echo
echo "Setup complete!"
echo "  Backend : https://$DOMAIN"
echo "  Website : https://$WEBSITE_DOMAIN"
echo "For subsequent deployments (e.g. from CI), use deploy/deploy.sh instead."
