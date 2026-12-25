#!/bin/sh
set -eu

LAUNCH_FILE="/ut2004/System/.server-launch"
if [ ! -r "${LAUNCH_FILE}" ]; then
  echo "ERROR: Missing ${LAUNCH_FILE} (did ut2004-init complete successfully?)." >&2
  exit 1
fi

{
  IFS= read -r UCC_BIN
  IFS= read -r SERVER_URL
} < "${LAUNCH_FILE}"

if [ -z "${UCC_BIN}" ] || [ ! -x "${UCC_BIN}" ]; then
  echo "ERROR: Executable UCC binary not found at '${UCC_BIN}'." >&2
  exit 1
fi

UCC_DIR="$(dirname "${UCC_BIN}")"
echo "Starting UT2004 server: ${SERVER_URL}"
cd "${UCC_DIR}"
exec "${UCC_BIN}" server \
  "${SERVER_URL}" \
  ini="/ut2004/System/UT2004.ini" \
  log="/ut2004/Logs/server.log" \
  -nohomedir
