#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PID_DIR="${ROOT_DIR}/.runtime/pids"
LOG_DIR="${ROOT_DIR}/.runtime/logs"
HOST="${HOST:-127.0.0.1}"
PYTHON_BIN="${PYTHON:-${ROOT_DIR}/.venv/bin/python}"

if [[ ! -x "${PYTHON_BIN}" ]]; then
  PYTHON_BIN="$(command -v python3 || true)"
fi

if [[ -z "${PYTHON_BIN}" ]]; then
  echo "No Python interpreter found. Create .venv or set PYTHON=/path/to/python." >&2
  exit 1
fi

SERVICES=(
  "po|PO Workspace|po_agent_workspace.interface.app:app|8001"
  "em|EM Workspace|em_agent_workspace.interface.app:app|8002"
  "ux|UX Workspace|ux_agent_workspace.interface.app:app|8003"
  "frontend|Frontend Workspace|frontend_agent_workspace.interface.app:app|8004"
)

usage() {
  cat <<'EOF'
Usage: scripts/services.sh <start|stop|status|restart>

Commands:
  start    Start PO, EM, UX, and Frontend web services in the background
  stop     Stop services started by this script
  status   Show PID, port, and health status for each service
  restart  Stop and then start all services

Environment:
  HOST      Bind host, default 127.0.0.1
  PYTHON    Python executable, default .venv/bin/python when present
EOF
}

ensure_dirs() {
  mkdir -p "${PID_DIR}" "${LOG_DIR}"
}

service_field() {
  local entry="$1"
  local index="$2"
  IFS="|" read -r key name module port <<<"${entry}"
  case "${index}" in
    key) echo "${key}" ;;
    name) echo "${name}" ;;
    module) echo "${module}" ;;
    port) echo "${port}" ;;
  esac
}

pid_file() {
  echo "${PID_DIR}/$1.pid"
}

log_file() {
  echo "${LOG_DIR}/$1.log"
}

pid_is_running() {
  local pid="$1"
  [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null
}

read_pid() {
  local key="$1"
  local file
  file="$(pid_file "${key}")"
  [[ -f "${file}" ]] && cat "${file}" || true
}

health_check() {
  local port="$1"
  "${PYTHON_BIN}" - "${HOST}" "${port}" <<'PY' >/dev/null 2>&1
import json
import sys
import urllib.request

host, port = sys.argv[1], sys.argv[2]
try:
    with urllib.request.urlopen(f"http://{host}:{port}/health", timeout=2) as response:
        body = response.read().decode("utf-8")
    data = json.loads(body)
    raise SystemExit(0 if data.get("status") == "ok" else 1)
except Exception:
    raise SystemExit(1)
PY
}

port_is_open() {
  local port="$1"
  "${PYTHON_BIN}" - "${HOST}" "${port}" <<'PY' >/dev/null 2>&1
import socket
import sys

host, port = sys.argv[1], int(sys.argv[2])
sock = socket.socket()
sock.settimeout(1)
try:
    sock.connect((host, port))
    raise SystemExit(0)
except OSError:
    raise SystemExit(1)
finally:
    sock.close()
PY
}

wait_for_health() {
  local key="$1"
  local port="$2"
  local log
  log="$(log_file "${key}")"

  for _ in {1..30}; do
    if health_check "${port}"; then
      return 0
    fi
    sleep 1
  done

  echo "Service ${key} did not become healthy. Recent log output:" >&2
  tail -n 40 "${log}" >&2 || true
  return 1
}

start_service() {
  local entry="$1"
  local key name module port pid log
  key="$(service_field "${entry}" key)"
  name="$(service_field "${entry}" name)"
  module="$(service_field "${entry}" module)"
  port="$(service_field "${entry}" port)"
  pid="$(read_pid "${key}")"
  log="$(log_file "${key}")"

  if pid_is_running "${pid}"; then
    echo "${name} already running on ${HOST}:${port} (PID ${pid})"
    return 0
  fi

  if port_is_open "${port}"; then
    echo "${name} cannot start: ${HOST}:${port} is already in use." >&2
    return 1
  fi

  echo "Starting ${name} on http://${HOST}:${port}"
  pid="$(
    "${PYTHON_BIN}" - "${ROOT_DIR}" "${PYTHON_BIN}" "${module}" "${HOST}" "${port}" "${log}" <<'PY'
import os
import subprocess
import sys

root, python_bin, module, host, port, log_path = sys.argv[1:]
env = os.environ.copy()
env["PYTHONPATH"] = root
env["PYTHONWARNINGS"] = env.get("PYTHONWARNINGS", "ignore")
log = open(log_path, "ab", buffering=0)
proc = subprocess.Popen(
    [
        python_bin,
        "-m",
        "uvicorn",
        module,
        "--host",
        host,
        "--port",
        port,
        "--log-level",
        "warning",
    ],
    cwd=root,
    env=env,
    stdout=log,
    stderr=subprocess.STDOUT,
    close_fds=True,
    start_new_session=True,
)
print(proc.pid)
PY
  )"
  echo "${pid}" >"$(pid_file "${key}")"

  if wait_for_health "${key}" "${port}"; then
    echo "${name} ready (PID ${pid})"
  fi
}

stop_service() {
  local entry="$1"
  local key name pid file
  key="$(service_field "${entry}" key)"
  name="$(service_field "${entry}" name)"
  file="$(pid_file "${key}")"
  pid="$(read_pid "${key}")"

  if ! pid_is_running "${pid}"; then
    echo "${name} not running"
    rm -f "${file}"
    return 0
  fi

  echo "Stopping ${name} (PID ${pid})"
  kill "${pid}" 2>/dev/null || true

  for _ in {1..20}; do
    if ! pid_is_running "${pid}"; then
      rm -f "${file}"
      echo "${name} stopped"
      return 0
    fi
    sleep 0.5
  done

  echo "Force stopping ${name} (PID ${pid})"
  kill -9 "${pid}" 2>/dev/null || true
  rm -f "${file}"
}

status_service() {
  local entry="$1"
  local key name port pid status health url
  key="$(service_field "${entry}" key)"
  name="$(service_field "${entry}" name)"
  port="$(service_field "${entry}" port)"
  pid="$(read_pid "${key}")"
  url="http://${HOST}:${port}"

  if pid_is_running "${pid}"; then
    status="running"
  else
    status="stopped"
    pid="-"
  fi

  if health_check "${port}"; then
    health="healthy"
  else
    health="unhealthy"
  fi

  printf "%-10s %-20s %-8s %-10s %-10s %s\n" "${key}" "${name}" "${pid}" "${status}" "${health}" "${url}"
}

start_all() {
  ensure_dirs
  for entry in "${SERVICES[@]}"; do
    start_service "${entry}"
  done
}

stop_all() {
  ensure_dirs
  for entry in "${SERVICES[@]}"; do
    stop_service "${entry}"
  done
}

status_all() {
  ensure_dirs
  printf "%-10s %-20s %-8s %-10s %-10s %s\n" "SERVICE" "NAME" "PID" "STATUS" "HEALTH" "URL"
  for entry in "${SERVICES[@]}"; do
    status_service "${entry}"
  done
}

case "${1:-}" in
  start)
    start_all
    ;;
  stop)
    stop_all
    ;;
  status)
    status_all
    ;;
  restart)
    stop_all
    start_all
    ;;
  -h|--help|help|"")
    usage
    ;;
  *)
    echo "Unknown command: $1" >&2
    usage >&2
    exit 1
    ;;
esac
