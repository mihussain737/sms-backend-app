#!/usr/bin/env bash

set -euo pipefail

APP_DIR="/opt/sms-backend"
DOCKER_IMAGE="migaming/sms-backend-app"
REPOSITORY="mihussain737/sms-backend-app"

NEW_IMAGE_TAG="${1:?Image tag is required}"
TARGET_ENV="${2:?Environment is required}"

# Validate image tag
if [[ ! "$NEW_IMAGE_TAG" =~ ^[a-f0-9]{40}$ ]]; then
    echo "Invalid Git commit SHA"
    exit 1
fi

cd "$APP_DIR"

# Prevent concurrent deployments
exec 9>.deploy.lock

flock -n 9 || {
    echo "Another deployment is running"
    exit 1
}

# Validate environment
CURRENT_ENV=$(grep '^SPRING_PROFILES_ACTIVE=' .env | cut -d= -f2-)

if [[ "$CURRENT_ENV" != "$TARGET_ENV" ]]; then
    echo "Environment mismatch"
    exit 1
fi

OLD_IMAGE_TAG=$(grep '^IMAGE_TAG=' .env | cut -d= -f2-)

echo "Environment: $TARGET_ENV"
echo "Current version: $OLD_IMAGE_TAG"
echo "New version: $NEW_IMAGE_TAG"

# Prevent shell variables overriding .env image tag
unset IMAGE_TAG

# Health verification function
verify_health() {

    local expected_tag="$1"
    local require_health="$2"

    for attempt in $(seq 1 30); do

        ACTUAL_IMAGE=$(docker inspect sms-backend \
            --format '{{.Config.Image}}' 2>/dev/null) \
            || ACTUAL_IMAGE="missing"

        HEALTH_STATUS=$(docker inspect sms-backend \
            --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
            2>/dev/null) || HEALTH_STATUS="missing"

        HTTP_STATUS=$(curl -s \
            --max-time 5 \
            -o /dev/null \
            -w '%{http_code}' \
            http://localhost/api/v1/students) \
            || HTTP_STATUS=000

        echo "Attempt $attempt: Health=$HEALTH_STATUS HTTP=$HTTP_STATUS"

        if [[ "$ACTUAL_IMAGE" == "$DOCKER_IMAGE:$expected_tag" ]] &&
           [[ "$HTTP_STATUS" == "200" ]]; then

            if [[ "$HEALTH_STATUS" == "healthy" ]] ||
               [[ "$require_health" == "false" &&
                  "$HEALTH_STATUS" == "none" ]]; then

                return 0

            fi
        fi

        sleep 5

    done

    return 1
}

# Automatic rollback function
rollback() {

    echo "================================="
    echo "Starting automatic rollback"
    echo "Restoring version: $OLD_IMAGE_TAG"
    echo "================================="

    if ! cp .env.backup .env ||
       ! cp compose.yml.backup compose.yml ||
       ! chmod 600 .env; then

        echo "CRITICAL: Configuration restoration failed"
        return 1
    fi

    if ! docker compose config --quiet ||
       ! docker compose up -d --no-deps sms-backend; then

        echo "CRITICAL: Previous container restoration failed"
        return 1
    fi

    if verify_health "$OLD_IMAGE_TAG" false; then

        echo "ROLLBACK SUCCESSFUL"
        docker compose ps
        return 0

    fi

    echo "CRITICAL: Rollback health verification failed"
    return 1
}

# Validate existing configuration
docker compose config --quiet

# Verify existing application before changing it
if ! verify_health "$OLD_IMAGE_TAG" false; then
    echo "Current application is not healthy"
    echo "Deployment cancelled"
    exit 1
fi

# Backup existing configuration
umask 077

cp .env .env.backup
cp compose.yml compose.yml.backup

chmod 600 .env.backup

# Download new Compose configuration
TEMP_COMPOSE=$(mktemp)

trap 'rm -f "$TEMP_COMPOSE"' EXIT

curl -fsSL --retry 3 \
    "https://raw.githubusercontent.com/${REPOSITORY}/${NEW_IMAGE_TAG}/deploy/compose.yml" \
    -o "$TEMP_COMPOSE"

test -s "$TEMP_COMPOSE"

# Validate downloaded configuration
docker compose \
    --project-directory "$APP_DIR" \
    --env-file "$APP_DIR/.env" \
    -f "$TEMP_COMPOSE" \
    config --quiet

# Pull new image before replacing current container
echo "Pulling new Docker image"

docker pull "$DOCKER_IMAGE:$NEW_IMAGE_TAG"

# Deploy new version
if cp "$TEMP_COMPOSE" compose.yml &&
   sed -i "s/^IMAGE_TAG=.*/IMAGE_TAG=$NEW_IMAGE_TAG/" .env &&
   chmod 600 .env &&
   docker compose config --quiet &&
   docker compose up -d --no-deps sms-backend; then

    echo "Verifying new application"

    if verify_health "$NEW_IMAGE_TAG" true; then

        echo "DEPLOYMENT SUCCESSFUL"

        docker compose ps

        exit 0

    fi
fi

echo "DEPLOYMENT FAILED"

# Display failure logs
docker compose logs --tail=50 sms-backend || true

# Restore previous working version
if rollback; then
    echo "Previous application restored successfully"
    exit 1
else
    echo "Manual recovery required"
    exit 2
fi