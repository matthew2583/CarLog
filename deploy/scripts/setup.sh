#!/usr/bin/bash
# Поднимает окружение для стратегий деплоя CarLog на локальном minikube:
#   1. minikube (docker-драйвер)
#   2. Envoy Gateway + Gateway API CRD
#   3. kube-prometheus-stack (Prometheus + Grafana)
#   4. образы CarLog, namespace, Gateway, ServiceMonitor
#   5. Helm-чарт carlog (frontend, auth-service, backend v1, db, prober) и маршруты
# Конкретные стратегии применяются отдельно (см. README.md).
# Запускать из любого каталога: пути считаются от расположения скрипта.
set -euo pipefail

ENVOY_GATEWAY_VERSION="${ENVOY_GATEWAY_VERSION:-v1.10.0}"
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERE="$(cd "${SCRIPTS_DIR}/.." && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mОШИБКА: %s\033[0m\n' "$*" >&2; exit 1; }

# --- 0. Зависимости -----------------------------------------------------------
for bin in kubectl helm minikube; do
  command -v "$bin" >/dev/null 2>&1 || die "не найден $bin — установите его и повторите"
done

# --- 1. minikube --------------------------------------------------------------
if minikube status >/dev/null 2>&1; then
  log "minikube уже запущен"
else
  log "Запускаем minikube (docker-драйвер, 4 CPU / 8 GB)"
  minikube start --driver=docker --cpus=4 --memory=8192 --disk-size=40g \
    --kubernetes-version=v1.32.0
fi
kubectl get nodes

# --- 2. Envoy Gateway + Gateway API ------------------------------------------
log "Устанавливаем Envoy Gateway ${ENVOY_GATEWAY_VERSION} (вместе с Gateway API CRD)"
kubectl apply --server-side -f \
  "https://github.com/envoyproxy/gateway/releases/download/${ENVOY_GATEWAY_VERSION}/install.yaml"
kubectl wait --timeout=5m -n envoy-gateway-system deployment/envoy-gateway \
  --for=condition=Available

# --- 3. kube-prometheus-stack -------------------------------------------------
log "Устанавливаем kube-prometheus-stack (Prometheus + Grafana)"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo update >/dev/null
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  --set grafana.adminUser=admin \
  --set grafana.adminPassword=admin \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
  --wait --timeout 10m

# --- 4. Образы CarLog, namespace, Gateway, ServiceMonitor --------------------
log "Собираем образы CarLog в minikube"
( cd "${ROOT}"
  minikube image build -t carlog-backend:1.3 -f backend/Dockerfile .
  minikube image build -t carlog-auth:1.2 -f auth_service/Dockerfile .
  minikube image build -t carlog-frontend:1.0 frontend/
  minikube image build -t carlog-prober:1.1 prober/ )

log "Применяем namespace, Gateway, маршруты и ServiceMonitor"
kubectl apply -f "${HERE}/00-namespace.yaml"
kubectl apply -f "${HERE}/01-gateway.yaml"
kubectl apply -f "${HERE}/02-carlog-routes.yaml"
kubectl apply -f "${HERE}/monitoring/servicemonitor.yaml"

# Дашборд Grafana — автопровиженинг: ConfigMap с меткой grafana_dashboard=1
# подхватывает sidecar kps-grafana, ручной импорт через UI не нужен.
log "Провиженим дашборд Grafana (CarLog Deployment Strategies)"
kubectl create configmap grafana-dashboard-deploy-strategies \
  --namespace monitoring \
  --from-file=deploy-strategies.json="${HERE}/monitoring/grafana-dashboard.json" \
  --dry-run=client -o yaml \
  | kubectl label --local=true --dry-run=client -o yaml -f - grafana_dashboard="1" \
  | kubectl apply -f -

# На minikube LoadBalancer остаётся в Pending (нет внешнего IP), поэтому условие
# Programmed может не стать True без `minikube tunnel`. Ждём Accepted — его
# достаточно: Envoy-прокси поднимется, а доступ получим через port-forward (traffic.sh).
kubectl wait --timeout=3m -n carlog gateway/eg --for=condition=Accepted

# --- 5. Helm-чарт CarLog ------------------------------------------------------
# prober ходит к приложению через Envoy-прокси (как обычный пользователь), поэтому
# ждём, пока Envoy Gateway создаст сервис прокси, и подставляем его адрес в чарт.
log "Ищем Envoy-прокси для Gateway eg"
SVC=""
for _ in $(seq 1 60); do
  SVC="$(kubectl get svc -n envoy-gateway-system \
    -l gateway.envoyproxy.io/owning-gateway-name=eg,gateway.envoyproxy.io/owning-gateway-namespace=carlog \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [[ -n "$SVC" ]] && break
  sleep 2
done
[[ -n "$SVC" ]] || die "Envoy-прокси не появился"

log "Устанавливаем Helm-чарт carlog (backend v1.0.0)"
helm upgrade --install carlog "${ROOT}/helm/carlog" --namespace carlog \
  -f "${HERE}/strategies/rolling/01-app-v1.yaml" \
  --set proberTarget="http://${SVC}.envoy-gateway-system"
kubectl apply -f "${HERE}/strategies/rolling/httproute-backend.yaml"
for d in backend auth-service frontend; do
  kubectl rollout status "deploy/$d" -n carlog --timeout=5m
done

cat <<'EOF'

Готово. Дальше:
  # 1) трафик через Envoy-прокси (откроет порт и будет слать запросы)
  ./traffic.sh

  # 2) применить стратегию (пример: canary) и смотреть версии
  kubectl apply -f app/app-v2.yaml
  kubectl apply -f strategies/canary/httproute-90-10.yaml

  # 3) Grafana: пробросить порт (3001 — на 3000 может жить Grafana прошлого семинара)
  kubectl port-forward -n monitoring svc/kps-grafana 3001:80   # admin / admin
  # дашборд «CarLog Deployment Strategies (Gateway API)» уже в Dashboards — провиженится автоматически

Полный пошаговый сценарий — в README.md.
EOF
