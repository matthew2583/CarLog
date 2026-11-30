#!/usr/bin/env bash
# Отправляет N запросов (по умолчанию 200) через deploy/traffic.sh и считает доли v1/v2.
# Использование: ./deploy/check-traffic.sh [N]
set -euo pipefail

N="${1:-200}"
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG="${DEPLOY_DIR}/logs/traffic-split.log"
mkdir -p "$(dirname "$LOG")"

RATE=0 "${DEPLOY_DIR}/traffic.sh" "$N" | tee "$LOG"

echo "---"
for v in v1.0.0 v2.0.0; do
  c=$(grep -c "\"version\":\"$v\"" "$LOG" || true)
  awk -v v="$v" -v c="$c" -v n="$N" 'BEGIN{printf "%s: %d/%d (%.1f%%)\n", v, c, n, c*100/n}'
done
