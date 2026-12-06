#!/usr/bin/env bash

set -euo pipefail

APP_DIR="/opt/sms-backend"
NEW_IMAGE_TAG="${1:?Image tag is required}"
TARGET_ENV="${2:?Environment is required}"

# Validate image tag
if [[ ! "$NEW_IMAGE_TAG" =~ ^[a-f0-9]{40}$ ]]; then
    echo "Invalid Git commit SHA"
    exit 1
fi

cd "$APP_DIR"

# Prevent simultaneous deployments
exec 9>.deploy.lock

flock -n 9 || {
    echo "Another deployment is running"
    exit 1
}

# Verify target environment
CURRENT_ENV=$(grep '^SPRING_PROFILES_ACTIVE=' .env | cut -d= -f2-)

if [[ "$CURRENT_ENV" != "$TARGET_ENV" ]]; then
    echo "Environment mismatch"
    exit 1
fi

# Read existing image version
OLD_IMAGE_TAG=$(grep '^IMAGE_TAG=' .env | cut -d= -f2-)

echo "Environment: $TARGET_ENV"
echo "Current version: $OLD_IMAGE_TAG"
echo "New version: $NEW_IMAGE_TAG"

# Validate existing configuration
docker compose config --quiet

# Backup existing configuration
umask 077
cp .env .env.backup
chmod 600 .env.backup

# Pull new Docker image
echo "Pulling new Docker image"

docker pull "migaming/sms-backend-app:$NEW_IMAGE_TAG"

# Update image version
sed -i "s/^IMAGE_TAG=.*/IMAGE_TAG=$NEW_IMAGE_TAG/" .env

chmod 600 .env

# Validate updated configuration
docker compose config --quiet

# Deploy new backend
echo "Starting new application version"

docker compose up -d --no-deps sms-backend

# Verify application health
echo "Checking application health"

for attempt in $(seq 1 30); do

    HTTP_STATUS=$(curl -s \
        --max-time 5 \
        -o /dev/null \
        -w '%{http_code}' \
        http://localhost/api/v1/students) || HTTP_STATUS=000

    if [[ "$HTTP_STATUS" == "200" ]]; then

        echo "Application deployed successfully"
        docker compose ps
        exit 0

    fi

    echo "Attempt $attempt: HTTP $HTTP_STATUS"
    sleep 5

done

echo "Deployment health verification failed"
echo "Previous image version: $OLD_IMAGE_TAG"

exit 1