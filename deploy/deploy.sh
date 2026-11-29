#!/usr/bin/env bash
#
# Redeploy the Lapinou stack (backend and/or website) by pulling the latest
# source from git and rebuilding the Docker images directly on the server
# (no external registry: repos are private, so images are never pushed anywhere).
# Run this on the server after setup-server.sh has been run once.
# This is also the script the GitHub Actions workflow runs over SSH.
#
# Usage:
#   ./deploy.sh [--deploy-path /projects/lapinou-archi] [--only backend|website]

set -euo pipefail

DEPLOY_PATH="/projects/lapinou-archi"
ONLY=""

while [ $# -gt 0 ]; do
    case "$1" in
        --deploy-path) DEPLOY_PATH="$2"; shift 2 ;;
        --only)        ONLY="$2"; shift 2 ;;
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

DOCKER="docker"
command -v docker >/dev/null 2>&1 || DOCKER="sudo docker"

# Pick up any infra changes (compose file, nginx template, this script).
cd "$DEPLOY_PATH"
git fetch origin
git checkout "$(git rev-parse --abbrev-ref HEAD)"
git merge --ff-only "origin/$(git rev-parse --abbrev-ref HEAD)"

# Redeploy backend if requested (or deploying all)
if [ -z "$ONLY" ] || [ "$ONLY" = "backend" ]; then
    if [ -d "$DEPLOY_PATH/backend/.git" ]; then
        cd "$DEPLOY_PATH/backend"
        git fetch origin
        git checkout "$(git rev-parse --abbrev-ref HEAD)"
        git merge --ff-only "origin/$(git rev-parse --abbrev-ref HEAD)"
        BACKEND_REV="$(git rev-parse --short HEAD)"

        cd "$DEPLOY_PATH"
        $DOCKER compose -f docker-compose.prod.yml build backend
        $DOCKER compose -f docker-compose.prod.yml up -d --no-deps backend
        echo "Deployed backend @ ${BACKEND_REV}."
    fi
fi

# Redeploy website if requested (or deploying all)
if [ -z "$ONLY" ] || [ "$ONLY" = "website" ]; then
    if [ -d "$DEPLOY_PATH/website/.git" ]; then
        cd "$DEPLOY_PATH/website"
        git fetch origin
        git checkout "$(git rev-parse --abbrev-ref HEAD)"
        git merge --ff-only "origin/$(git rev-parse --abbrev-ref HEAD)"
        WEBSITE_REV="$(git rev-parse --short HEAD)"

        cd "$DEPLOY_PATH"
        $DOCKER compose -f docker-compose.prod.yml build website
        $DOCKER compose -f docker-compose.prod.yml up -d --no-deps website
        echo "Deployed website @ ${WEBSITE_REV}."
    fi
fi

$DOCKER image prune -f
