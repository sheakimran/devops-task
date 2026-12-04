#!/usr/bin/env bash
#
# Runs on the EC2 instance through SSM. Pulls the requested tag, swaps the
# container, waits for /health and remembers the previous tag for rollback.
#
#   bash remote-deploy.sh <image-tag>
set -euo pipefail

new_tag="${1:?usage: remote-deploy.sh <image-tag>}"
image="ghcr.io/sheakimran/devops-task:${new_tag}"

current_file="/opt/app/current_tag"
previous_file="/opt/app/previous_tag"

mkdir -p /opt/app
previous="$(cat "$current_file" 2>/dev/null || true)"

docker pull "$image"

docker rm -f app >/dev/null 2>&1 || true
docker run -d --name app --restart=always \
  -p 8080:8080 \
  -e ENVIRONMENT=prod \
  -e APP_VERSION="${new_tag}" \
  -e LOG_LEVEL=info \
  "$image"

for _ in $(seq 1 20); do
  if curl -fsS --max-time 3 http://127.0.0.1:8080/health >/dev/null 2>&1; then
    if [[ -n "$previous" ]]; then
      echo "$previous" >"$previous_file"
    fi
    echo "$new_tag" >"$current_file"
    echo "deployed ${new_tag} (previous: ${previous:-none})"
    exit 0
  fi
  sleep 3
done

echo "deploy of ${new_tag} did not become healthy" >&2
docker logs --tail 50 app >&2 || true
exit 1
