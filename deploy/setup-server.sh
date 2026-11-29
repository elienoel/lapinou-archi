#!/usr/bin/env bash
#
# Production server setup for the Lapinou stack (backend + website) in a single
# folder ($DEPLOY_PATH). Run on an Ubuntu/Debian VPS (as a user with sudo).
#
# Smart & idempotent:
#   - Detects what is already installed in $DEPLOY_PATH:
#       * If the backend is already set up ($DEPLOY_PATH/backend + .env), it is
#         left untouched (no password/secret prompts, no .env overwrite, no
#         backend rebuild or vhost overwrite) and ONLY the missing component
#         (e.g. the website) is installed and configured.
#       * If neither is installed (fresh server), both backend and website are
#         set up.
#       * If both are already installed, nothing is recreated (use deploy.sh
#         for subsequent updates, or pass --only backend|website to force one).
#
# Ports on localhost (host-level Nginx owns 80/443):
#   - lapinou_nginx (backend) -> 127.0.0.1:8010
#   - lapinou_website (Next.js) -> 127.0.0.1:8011
#
# Usage examples:
#   # Fresh server (backend + website):
#   ./setup-server.sh --domain api.clap-in.elienoel.dev --website-domain clap-in.elienoel.dev --email admin@elienoel.dev
#
#   # Backend already deployed, add website only:
#   ./setup-server.sh --website-domain clap-in.elienoel.dev --email admin@elienoel.dev

set -euo pipefail

# ---------- Defaults ----------
REPO_URL="https://github.com/elienoel/lapinou-archi.git"
BACKEND_REPO_URL="https://github.com/elienoel/lapinou-backend.git"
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
ONLY=""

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
        --only)           ONLY="$2"; shift 2 ;;
        -h|--help)
            grep '^#' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

if [ -n "$ONLY" ] && [ "$ONLY" != "backend" ] && [ "$ONLY" != "website" ]; then
    echo "Invalid --only value: $ONLY (expected 'backend' or 'website')" >&2
    exit 1
fi

# ---------- Helper: read a key from existing .env ----------
read_env_var() {
    local key="$1"
    local env_file="$DEPLOY_PATH/.env"
    if [ -f "$env_file" ]; then
        grep -E "^${key}=" "$env_file" | tail -n 1 | cut -d'=' -f2- || true
    fi
}

# ---------- Detect what is already set up ----------
BACKEND_INSTALLED=false
if [ -d "$DEPLOY_PATH/backend/.git" ] && [ -f "$DEPLOY_PATH/.env" ]; then
    BACKEND_INSTALLED=true
fi

WEBSITE_INSTALLED=false
if [ -d "$DEPLOY_PATH/website/.git" ]; then
    WEBSITE_INSTALLED=true
fi

SETUP_BACKEND=false
SETUP_WEBSITE=false

if [ "$ONLY" = "backend" ]; then
    SETUP_BACKEND=true
elif [ "$ONLY" = "website" ]; then
    SETUP_WEBSITE=true
else
    [ "$BACKEND_INSTALLED" = false ] && SETUP_BACKEND=true
    [ "$WEBSITE_INSTALLED" = false ] && SETUP_WEBSITE=true
fi

if [ "$SETUP_BACKEND" = false ] && [ "$SETUP_WEBSITE" = false ]; then
    echo "Backend and website are already set up in $DEPLOY_PATH."
    echo "Use ./deploy/deploy.sh to update them, or pass --only backend|website to re-run setup."
    exit 0
fi

# ---------- Prompt ONLY for what is actually needed ----------
if [ "$SETUP_BACKEND" = true ]; then
    [ -z "$DOMAIN" ] && DOMAIN="$(read_env_var DOMAIN)"
    [ -z "$DOMAIN" ] && read -r -p "Backend domain name (e.g. api.clap-in.elienoel.dev): " DOMAIN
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
fi

if [ "$SETUP_WEBSITE" = true ]; then
    [ -z "$WEBSITE_DOMAIN" ] && WEBSITE_DOMAIN="$(read_env_var WEBSITE_DOMAIN)"
    if [ -z "$WEBSITE_DOMAIN" ]; then
        read -r -p "Website domain name [clap-in.elienoel.dev]: " WEBSITE_DOMAIN
        WEBSITE_DOMAIN="${WEBSITE_DOMAIN:-clap-in.elienoel.dev}"
    fi
fi

[ -z "$EMAIL" ] && read -r -p "Email for Let's Encrypt renewal notices: " EMAIL

echo
echo "== Setup plan =="
echo "Deploy path:     $DEPLOY_PATH"
echo "Setup backend:   $SETUP_BACKEND $([ "$BACKEND_INSTALLED" = true ] && echo '(already installed)' || echo '')"
[ "$SETUP_BACKEND" = true ] && echo "  -> Backend:    https://$DOMAIN (127.0.0.1:8010) | $BACKEND_REPO_URL @ $BRANCH"
echo "Setup website:   $SETUP_WEBSITE $([ "$WEBSITE_INSTALLED" = true ] && echo '(already installed)' || echo '')"
[ "$SETUP_WEBSITE" = true ] && echo "  -> Website:    https://$WEBSITE_DOMAIN (127.0.0.1:8011) | $WEBSITE_REPO_URL @ $WEBSITE_BRANCH"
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
    echo "Infra repo present at $DEPLOY_PATH, pulling latest $BRANCH..."
    git -C "$DEPLOY_PATH" fetch origin "$BRANCH"
    git -C "$DEPLOY_PATH" checkout "$BRANCH"
    git -C "$DEPLOY_PATH" pull --ff-only origin "$BRANCH"
else
    echo "Cloning $REPO_URL ($BRANCH) into $DEPLOY_PATH..."
    sudo mkdir -p "$(dirname "$DEPLOY_PATH")"
    sudo git clone --branch "$BRANCH" "$REPO_URL" "$DEPLOY_PATH"
    sudo chown -R "$USER":"$USER" "$DEPLOY_PATH"
fi

cd "$DEPLOY_PATH"

# ---------- Helper: Host Nginx vhost + Let's Encrypt ----------
ensure_nginx_and_certbot() {
    if ! command -v nginx >/dev/null 2>&1 || ! command -v certbot >/dev/null 2>&1; then
        sudo apt-get update
        sudo apt-get install -y --no-install-recommends nginx certbot python3-certbot-nginx
    fi
}

configure_vhost_and_ssl() {
    local vhost_domain="$1"
    local upstream_port="$2"
    local vhost_path

    ensure_nginx_and_certbot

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

    sudo nginx -t
    sudo systemctl reload nginx
    echo "Host Nginx vhost written to $vhost_path (127.0.0.1:${upstream_port}) and reloaded."

    sudo certbot --nginx -d "$vhost_domain" --email "$EMAIL" --agree-tos --non-interactive --redirect
}

# ---------- 4. Setup BACKEND (only if needed) ----------
if [ "$SETUP_BACKEND" = true ]; then
    echo
    echo "=== Setting up backend ==="
    BACKEND_PATH="$DEPLOY_PATH/backend"
    if [ -d "$BACKEND_PATH/.git" ]; then
        git -C "$BACKEND_PATH" fetch origin "$BRANCH"
        git -C "$BACKEND_PATH" checkout "$BRANCH"
        git -C "$BACKEND_PATH" pull --ff-only origin "$BRANCH"
    else
        git clone --branch "$BRANCH" "$BACKEND_REPO_URL" "$BACKEND_PATH"
    fi

    CSRF_ORIGINS="https://${DOMAIN}"
    [ -n "$WEBSITE_DOMAIN" ] && CSRF_ORIGINS="${CSRF_ORIGINS},https://${WEBSITE_DOMAIN}"

    cat > .env <<EOF
DEBUG=False
SECRET_KEY=${SECRET_KEY}
ALLOWED_HOSTS=${ALLOWED_HOSTS}
CSRF_TRUSTED_ORIGINS=${CSRF_ORIGINS}
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
DOMAIN=${DOMAIN}
WEBSITE_DOMAIN=${WEBSITE_DOMAIN}
EOF
    chmod 600 .env
    echo ".env written to $DEPLOY_PATH/.env"

    DOMAIN="$DOMAIN" envsubst '${DOMAIN}' < deploy/nginx.conf.template > deploy/nginx.conf
    echo "deploy/nginx.conf generated for domain $DOMAIN"

    $DOCKER compose -f docker-compose.prod.yml build backend
    $DOCKER compose -f docker-compose.prod.yml up -d db backend nginx

    configure_vhost_and_ssl "$DOMAIN" "8010"
fi

# ---------- 5. Setup WEBSITE (only if needed) ----------
if [ "$SETUP_WEBSITE" = true ]; then
    echo
    echo "=== Setting up website ==="
    WEBSITE_PATH="$DEPLOY_PATH/website"
    if [ -d "$WEBSITE_PATH/.git" ]; then
        git -C "$WEBSITE_PATH" fetch origin "$WEBSITE_BRANCH"
        git -C "$WEBSITE_PATH" checkout "$WEBSITE_BRANCH"
        git -C "$WEBSITE_PATH" pull --ff-only origin "$WEBSITE_BRANCH"
    else
        git clone --branch "$WEBSITE_BRANCH" "$WEBSITE_REPO_URL" "$WEBSITE_PATH"
    fi

    # Record WEBSITE_DOMAIN in .env without touching existing backend values
    if [ -f .env ]; then
        if grep -q '^WEBSITE_DOMAIN=' .env; then
            sed -i "s|^WEBSITE_DOMAIN=.*|WEBSITE_DOMAIN=${WEBSITE_DOMAIN}|" .env
        else
            echo "WEBSITE_DOMAIN=${WEBSITE_DOMAIN}" >> .env
        fi
    fi

    $DOCKER compose -f docker-compose.prod.yml build website
    $DOCKER compose -f docker-compose.prod.yml up -d --no-deps website

    configure_vhost_and_ssl "$WEBSITE_DOMAIN" "8011"
fi

echo
echo "Setup complete!"
[ "$SETUP_BACKEND" = true ] && echo "  Backend : https://$DOMAIN"
[ "$SETUP_WEBSITE" = true ] && echo "  Website : https://$WEBSITE_DOMAIN"
echo "For subsequent updates, use ./deploy/deploy.sh."
