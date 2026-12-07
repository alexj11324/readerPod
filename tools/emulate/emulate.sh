#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${EMULATE_CONFIG:-${SCRIPT_DIR}/emulate.config.yaml}"
DEFAULT_SERVICES="${EMULATE_SERVICES:-clerk,google,apple,ai}"
DEFAULT_PORT="${EMULATE_PORT:-4000}"
DEFAULT_HOST="${EMULATE_HOST:-127.0.0.1}"
TMP_DIR="${SCRIPT_DIR}/.tmp"
PID_FILE="${TMP_DIR}/emulate.pid"
LOG_FILE="${TMP_DIR}/emulate.log"
META_FILE="${TMP_DIR}/emulate.meta"

usage() {
  cat <<'EOF'
Usage: tools/emulate/emulate.sh <command> [options]

Non-interactive wrapper around Vercel `emulate` for ReaderPod local & CI testing.

Commands:
  start [--background] [--services <csv>] [--port <port>] [--host <host>]
      Start the local emulate services (default: clerk,google,apple,ai on 127.0.0.1:4000).
      With --background, daemonizes cleanly, waits for readiness, and writes PID/log to tools/emulate/.tmp/.

  stop
      Stop a background emulate instance started with `start --background`.

  status
      Report whether a background emulate instance is running and show its base port/services.

  env [--port <port>] [--host <host>]
      Print shell `export` statements pointing ReaderPod env vars at the local emulate endpoints.
      Example: eval "$(tools/emulate/emulate.sh env)"

  smoke [--port <port>] [--host <host>]
      Run a non-interactive end-to-end verification: start emulate on an isolated port
      (default: 4100), verify Clerk OIDC+JWKS, Google OIDC+JWKS, Apple JWKS, and AI /v1/models,
      then shut down cleanly.

  help
      Show this help message.
EOF
}

resolve_emulate_bin() {
  if [ -x "${SCRIPT_DIR}/node_modules/.bin/emulate" ]; then
    echo "${SCRIPT_DIR}/node_modules/.bin/emulate"
    return 0
  fi
  echo "Installing @readerpod/emulate dependencies in ${SCRIPT_DIR}..." >&2
  (cd "${SCRIPT_DIR}" && npm ci --no-audit --no-fund >/dev/null 2>&1 || npm install --no-audit --no-fund >/dev/null)
  if [ ! -x "${SCRIPT_DIR}/node_modules/.bin/emulate" ]; then
    echo "ERROR: emulate binary not found after npm install." >&2
    return 1
  fi
  echo "${SCRIPT_DIR}/node_modules/.bin/emulate"
}

wait_for_http() {
  local url="$1"
  local retries="${2:-50}"
  local delay="${3:-0.2}"
  local i
  for i in $(seq 1 "${retries}"); do
    if curl -sf "${url}" >/dev/null 2>&1; then
      return 0
    fi
    sleep "${delay}"
  done
  return 1
}

is_pid_running() {
  local pid="$1"
  [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null
}

cmd_start() {
  local background=0
  local services="${DEFAULT_SERVICES}"
  local port="${DEFAULT_PORT}"
  local host="${DEFAULT_HOST}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --background|-b)
        background=1
        shift
        ;;
      --services|-s)
        services="$2"
        shift 2
        ;;
      --port|-p)
        port="$2"
        shift 2
        ;;
      --host)
        host="$2"
        shift 2
        ;;
      *)
        echo "ERROR: Unknown option for start: $1" >&2
        usage >&2
        exit 2
        ;;
    esac
  done

  local bin
  bin="$(resolve_emulate_bin)"

  if [ "${background}" -eq 0 ]; then
    exec "${bin}" start \
      --service "${services}" \
      --config "${CONFIG_FILE}" \
      --port "${port}" \
      --host "${host}"
  fi

  mkdir -p "${TMP_DIR}"
  if [ -f "${PID_FILE}" ]; then
    local existing_pid
    existing_pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
    if is_pid_running "${existing_pid}"; then
      echo "emulate is already running (pid=${existing_pid}). Run 'stop' first." >&2
      exit 1
    fi
    rm -f "${PID_FILE}" "${META_FILE}"
  fi

  nohup "${bin}" start \
    --service "${services}" \
    --config "${CONFIG_FILE}" \
    --port "${port}" \
    --host "${host}" \
    >"${LOG_FILE}" 2>&1 </dev/null &
  local pid=$!
  echo "${pid}" >"${PID_FILE}"
  cat >"${META_FILE}" <<EOF
PORT=${port}
HOST=${host}
SERVICES=${services}
EOF

  # Wait until the first service port accepts HTTP connections
  local probe_url="http://${host}:${port}/"
  if [[ ",${services}," == *",clerk,"* ]]; then
    probe_url="http://${host}:${port}/.well-known/openid-configuration"
  fi

  if ! wait_for_http "${probe_url}" 50 0.2; then
    echo "ERROR: emulate failed to become ready at ${probe_url}." >&2
    echo "--- log ---" >&2
    cat "${LOG_FILE}" >&2 || true
    kill "${pid}" 2>/dev/null || true
    rm -f "${PID_FILE}" "${META_FILE}"
    exit 1
  fi

  echo "emulate started in background (pid=${pid}, host=${host}, base_port=${port}, services=${services})"
  echo "Logs: ${LOG_FILE}"
}

cmd_stop() {
  if [ ! -f "${PID_FILE}" ]; then
    echo "emulate is not running (no PID file)."
    return 0
  fi

  local pid
  pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
  if is_pid_running "${pid}"; then
    kill "${pid}" 2>/dev/null || true
    local i
    for i in $(seq 1 25); do
      if ! is_pid_running "${pid}"; then
        break
      fi
      sleep 0.1
    done
    if is_pid_running "${pid}"; then
      kill -9 "${pid}" 2>/dev/null || true
    fi
    echo "Stopped emulate (pid=${pid})."
  else
    echo "emulate was not running (stale pid=${pid})."
  fi
  rm -f "${PID_FILE}" "${META_FILE}"
}

cmd_status() {
  if [ ! -f "${PID_FILE}" ]; then
    echo "emulate: stopped"
    return 1
  fi
  local pid
  pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
  if is_pid_running "${pid}"; then
    local meta=""
    if [ -f "${META_FILE}" ]; then
      meta="$(tr '\n' ' ' <"${META_FILE}")"
    fi
    echo "emulate: running (pid=${pid} ${meta})"
    return 0
  fi
  echo "emulate: stopped (stale pid=${pid})"
  return 1
}

cmd_env() {
  local port="${DEFAULT_PORT}"
  local host="${DEFAULT_HOST}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --port|-p)
        port="$2"
        shift 2
        ;;
      --host)
        host="$2"
        shift 2
        ;;
      *)
        echo "ERROR: Unknown option for env: $1" >&2
        exit 2
        ;;
    esac
  done

  local clerk_port="${port}"
  local google_port=$((port + 1))
  local apple_port=$((port + 2))
  local ai_port=$((port + 3))

  cat <<EOF
export CLERK_ISSUER="http://localhost:${clerk_port}"
export CLERK_JWKS_URL="http://${host}:${clerk_port}/v1/jwks"
export CLERK_API_BASE_URL="http://${host}:${clerk_port}"
export GOOGLE_OAUTH_BASE_URL="http://${host}:${google_port}"
export GOOGLE_JWKS_URL="http://${host}:${google_port}/oauth2/v3/certs"
export APPLE_OAUTH_BASE_URL="http://${host}:${apple_port}"
export APPLE_JWKS_URL="http://${host}:${apple_port}/auth/keys"
export CLOUDFLARE_AI_GATEWAY_COMPAT_URL="http://${host}:${ai_port}/v1"
export CLOUDFLARE_AI_GATEWAY_TOKEN="emulate-local-token"
EOF
}

cmd_smoke() {
  local port="${EMULATE_SMOKE_PORT:-4100}"
  local host="${DEFAULT_HOST}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --port|-p)
        port="$2"
        shift 2
        ;;
      --host)
        host="$2"
        shift 2
        ;;
      *)
        echo "ERROR: Unknown option for smoke: $1" >&2
        exit 2
        ;;
    esac
  done

  local bin
  bin="$(resolve_emulate_bin)"
  mkdir -p "${TMP_DIR}"
  local smoke_log="${TMP_DIR}/smoke.log"

  "${bin}" start \
    --service "clerk,google,apple,ai" \
    --config "${CONFIG_FILE}" \
    --port "${port}" \
    --host "${host}" \
    >"${smoke_log}" 2>&1 </dev/null &
  local pid=$!
  trap "kill ${pid} 2>/dev/null || true; wait ${pid} 2>/dev/null || true" EXIT

  local clerk_port="${port}"
  local google_port=$((port + 1))
  local apple_port=$((port + 2))
  local ai_port=$((port + 3))

  if ! wait_for_http "http://${host}:${clerk_port}/.well-known/openid-configuration" 50 0.2; then
    echo "FAIL: emulate did not start within timeout." >&2
    cat "${smoke_log}" >&2 || true
    exit 1
  fi

  echo "Checking Clerk OIDC discovery (:${clerk_port})..."
  curl -sf "http://${host}:${clerk_port}/.well-known/openid-configuration" | grep -q '"jwks_uri"'

  echo "Checking Clerk JWKS (:${clerk_port}/v1/jwks)..."
  curl -sf "http://${host}:${clerk_port}/v1/jwks" | grep -q '"keys"'

  echo "Checking Google OIDC discovery (:${google_port})..."
  curl -sf "http://${host}:${google_port}/.well-known/openid-configuration" | grep -q '"authorization_endpoint"'

  echo "Checking Google JWKS (:${google_port}/oauth2/v3/certs)..."
  curl -sf "http://${host}:${google_port}/oauth2/v3/certs" | grep -q '"keys"'

  echo "Checking Apple JWKS (:${apple_port}/auth/keys)..."
  curl -sf "http://${host}:${apple_port}/auth/keys" | grep -q '"keys"'

  echo "Checking AI models list (:${ai_port}/v1/models)..."
  curl -sf "http://${host}:${ai_port}/v1/models" | grep -q '"gpt-4o-mini"'

  echo "PASS: All Vercel emulate services (clerk, google, apple, ai) verified."
}

main() {
  local cmd="${1:-help}"
  shift || true
  case "${cmd}" in
    start)
      cmd_start "$@"
      ;;
    stop)
      cmd_stop "$@"
      ;;
    status)
      cmd_status "$@"
      ;;
    env)
      cmd_env "$@"
      ;;
    smoke)
      cmd_smoke "$@"
      ;;
    help|--help|-h)
      usage
      ;;
    *)
      echo "ERROR: Unknown command: ${cmd}" >&2
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
