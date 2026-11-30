#!/usr/bin/env bash
# Self-healing local tunnels to the mlops-aws-dev cluster UIs (read-only port-forwards).
#   bash scripts/ui-tunnels.sh start|stop|status|restart
# Each tunnel is health-checked every 10s; a dead or hung kubectl is restarted. Survives the EKS
# public-CIDR changes made by the Training/Release workflows and Pod replacement during canary.
# Runs detached (setsid), so it keeps going after the terminal or shell session closes.
set -uo pipefail

export AWS_PROFILE="${AWS_PROFILE:-mlops-dev}"
STATE="${XDG_RUNTIME_DIR:-/tmp}/mlops-ui-tunnels"
# name namespace service local:remote scheme health-path
TUNNELS=(
  "mlflow     mlops      mlflow                5000:5000 http  /health"
  "fastapi    mlops      inference-api         8000:8000 http  /healthz"
  "argocd     argocd     argocd-server         8443:443  https /healthz"
  "grafana    monitoring m33-grafana           3000:80   http  /api/health"
  "prometheus monitoring m33-prometheus-server 9090:80   http  /-/ready"
)

healthy() { curl -ks -o /dev/null --max-time 4 -w '%{http_code}' "$1" | grep -q '^[23]'; }

supervise() {
  local name=$1 ns=$2 svc=$3 ports=$4 scheme=$5 path=$6 pid='' fails=0
  local url="$scheme://127.0.0.1:${ports%%:*}$path"
  trap '[[ -n "$pid" ]] && kill "$pid" 2>/dev/null; exit 0' TERM INT
  while true; do
    if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
      kubectl -n "$ns" port-forward --address 127.0.0.1 "service/$svc" "$ports" >>"$STATE/$name.log" 2>&1 &
      pid=$!
      fails=0
      sleep 20   # AWS token + websocket upgrade can take ~15-30s on this cluster
      continue
    fi
    if healthy "$url"; then fails=0; else fails=$((fails + 1)); fi
    if (( fails >= 3 )); then
      echo "$(date '+%F %T') $name unhealthy, restarting" >>"$STATE/$name.log"
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      pid=''
      sleep 3
      continue
    fi
    sleep 10
  done
}

start() {
  mkdir -p "$STATE"
  if [[ -f "$STATE/pids" ]] && kill -0 "$(head -1 "$STATE/pids")" 2>/dev/null; then
    echo "already running (bash scripts/ui-tunnels.sh status)"; return 0
  fi
  : >"$STATE/pids"
  local row
  for row in "${TUNNELS[@]}"; do
    # shellcheck disable=SC2086
    setsid "$0" _supervise $row </dev/null >/dev/null 2>&1 &
    echo $! >>"$STATE/pids"
  done
  echo "started; URLs ready in ~30s. Logs: $STATE/<name>.log"
}

stop() {
  [[ -f "$STATE/pids" ]] || { echo "not running"; return 0; }
  local pid
  while read -r pid; do
    kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null
  done <"$STATE/pids"
  rm -f "$STATE/pids"
  echo "stopped"
}

status() {
  local row name ns svc ports scheme path url
  for row in "${TUNNELS[@]}"; do
    read -r name ns svc ports scheme path <<<"$row"
    url="$scheme://127.0.0.1:${ports%%:*}"
    if healthy "$url$path"; then echo "UP    $name  $url"; else echo "DOWN  $name  $url"; fi
  done
}

case "${1:-}" in
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 2; start ;;
  status) status ;;
  _supervise) shift; supervise "$@" ;;
  *) echo "usage: bash scripts/ui-tunnels.sh start|stop|status|restart" >&2; exit 2 ;;
esac
