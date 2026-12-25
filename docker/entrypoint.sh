#!/usr/bin/env bash
set -euo pipefail

UT_DIR="/ut2004"
RUNTIME_SYS_DIR="/ut2004-runtime-system"
LOGS_DIR="/ut2004-logs"
PATCH_DIR="/opt/oldunreal-patch"
MODS_DIR="/ut2004-mods"
REDIRECT_ROOT="/redirect"
CONFIG_TMPL="/config/ut2004-overrides.ini.tmpl"

# 1. Verify base UT2004 game assets have been uploaded and extracted
if [ ! -d "${UT_DIR}/Maps" ] || [ ! -d "${UT_DIR}/System" ]; then
  echo "=================================================================" >&2
  echo "ERROR: Base UT2004 game assets are missing in ${UT_DIR}." >&2
  echo "Upload your UT2004 installation to GCS first by running:" >&2
  echo "  .\\scripts\\upload-assets.ps1 -Ut2004Path \"C:\\Path\\To\\UT2004\"" >&2
  echo "Then restart this VM or run: sudo systemctl restart ut2004-server" >&2
  echo "=================================================================" >&2
  exit 1
fi

# Validate capability token gating the HTTP .uz2 fast-download redirect
REDIRECT_TOKEN="${REDIRECT_TOKEN:-}"
if ! printf '%s' "${REDIRECT_TOKEN}" | grep -Eq '^[a-f0-9]{16,32}$'; then
  echo "ERROR: REDIRECT_TOKEN must be a 16-32 character lowercase hex token." >&2
  exit 1
fi
REDIRECT_DIR="${REDIRECT_ROOT}/${REDIRECT_TOKEN}"

# 2. Overlay OldUnreal v3374+ Linux 64-bit patch binaries onto base assets
echo "Applying OldUnreal Linux patch overlay..."
cp -af "${PATCH_DIR}/." "${UT_DIR}/"

mkdir -p \
  "${UT_DIR}/Maps" \
  "${UT_DIR}/System" \
  "${UT_DIR}/Textures" \
  "${UT_DIR}/StaticMeshes" \
  "${UT_DIR}/Sounds" \
  "${UT_DIR}/Animations" \
  "${UT_DIR}/Logs" \
  "${RUNTIME_SYS_DIR}" \
  "${LOGS_DIR}" \
  "${REDIRECT_DIR}"

# Migrate any existing .uz2 cache into the active token path and prune stale token dirs
while IFS= read -r -d '' old_uz2; do
  mv -f "${old_uz2}" "${REDIRECT_DIR}/$(basename "${old_uz2}")"
done < <(find "${REDIRECT_ROOT}" -maxdepth 2 -type f -name '*.uz2' ! -path "${REDIRECT_DIR}/*" -print0)
find "${REDIRECT_ROOT}" -mindepth 1 -maxdepth 1 -type d ! -path "${REDIRECT_DIR}" -exec rm -rf {} +

# 3. Rebuild clean runtime System directory on every boot (eliminates cross-boot persistence)
echo "Preparing clean ephemeral runtime System directory..."
find "${RUNTIME_SYS_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
cp -af "${UT_DIR}/System/." "${RUNTIME_SYS_DIR}/"

echo "Locking ownership and permissions on game and runtime System directories..."
chown -R 0:0 "${UT_DIR}" "${RUNTIME_SYS_DIR}"
chmod -R u+rwX,go+rX,go-w "${UT_DIR}" "${RUNTIME_SYS_DIR}"
chown 0:1000 "${RUNTIME_SYS_DIR}"
chmod 1775 "${RUNTIME_SYS_DIR}"

# Locate the ucc server binary (path matches runtime mount layout inside ut2004-server)
UCC_BIN=""
for candidate in \
  "${UT_DIR}/System/ucc-bin-linux-amd64" \
  "${UT_DIR}/System/ucc-bin" \
  "${UT_DIR}/System/ucc" \
  "${UT_DIR}/System64/ucc-bin"; do
  if [ -x "${candidate}" ]; then
    UCC_BIN="${candidate}"
    break
  fi
done

if [ -z "${UCC_BIN}" ]; then
  echo "ERROR: Could not find an executable ucc binary in ${UT_DIR}." >&2
  ls -la "${UT_DIR}/System" >&2 || true
  exit 1
fi
echo "Using UCC binary: ${UCC_BIN}"
COMPRESS_UCC_BIN="${UCC_BIN}"
if [ -x "${RUNTIME_SYS_DIR}/$(basename "${UCC_BIN}")" ]; then
  COMPRESS_UCC_BIN="${RUNTIME_SYS_DIR}/$(basename "${UCC_BIN}")"
fi

# 4. Install drop-in custom mods from /ut2004-mods and auto-compress .uz2 files as unprivileged UID 1000
PKG_LIST="/tmp/custom-server-packages.txt"
: > "${PKG_LIST}"
chown 0:0 "${REDIRECT_ROOT}"
chmod 0755 "${REDIRECT_ROOT}"
COMPRESS_WORK="${REDIRECT_ROOT}/.compress-work"
rm -rf "${COMPRESS_WORK}"
mkdir -p "${COMPRESS_WORK}"
chown 1000:1000 "${COMPRESS_WORK}"
chmod 0700 "${COMPRESS_WORK}"

compress_if_needed() {
  local src_file="$1"
  local filename
  filename="$(basename "${src_file}")"
  local target_uz2="${REDIRECT_DIR}/${filename}.uz2"
  local work_file="${COMPRESS_WORK}/${filename}"

  if [ -f "${target_uz2}" ] && [ ! "${src_file}" -nt "${target_uz2}" ]; then
    return 0
  fi

  echo "Compressing ${filename} -> ${filename}.uz2 for HTTP redirect (as UID 1000)..."
  rm -f "${work_file}" "${work_file}.uz2" "${RUNTIME_SYS_DIR}/${filename}.uz2"
  cp -pf "${src_file}" "${work_file}"
  chown 1000:1000 "${work_file}"
  chmod 0644 "${work_file}"

  python3 - "${RUNTIME_SYS_DIR}" "${COMPRESS_UCC_BIN}" "${work_file}" <<'PYEOF'
import os
import subprocess
import sys

work_dir, ucc_bin, target = sys.argv[1], sys.argv[2], sys.argv[3]

def drop_privs():
    os.setgroups([])
    os.setgid(1000)
    os.setuid(1000)

subprocess.run(
    [ucc_bin, "compress", target, "-nohomedir"],
    cwd=work_dir,
    preexec_fn=drop_privs,
    check=True,
)
PYEOF

  if [ -f "${work_file}.uz2" ]; then
    mv -f "${work_file}.uz2" "${target_uz2}"
    chown 0:0 "${target_uz2}"
    chmod 0644 "${target_uz2}"
  elif [ -f "${RUNTIME_SYS_DIR}/${filename}.uz2" ]; then
    mv -f "${RUNTIME_SYS_DIR}/${filename}.uz2" "${target_uz2}"
    chown 0:0 "${target_uz2}"
    chmod 0644 "${target_uz2}"
  else
    echo "WARNING: Expected compressed file for ${filename} was not produced." >&2
  fi
  rm -f "${work_file}" "${RUNTIME_SYS_DIR}/ucc.log"
}

if [ -d "${MODS_DIR}" ]; then
  while IFS= read -r -d '' mod_file; do
    filename="$(basename "${mod_file}")"
    filename_lc="$(printf '%s' "${filename}" | tr '[:upper:]' '[:lower:]')"
    ext="${filename##*.}"
    ext_lower="$(printf '%s' "${ext}" | tr '[:upper:]' '[:lower:]')"
    base_no_ext="${filename%.*}"

    case "${ext_lower}" in
      ut2)
        dest="${UT_DIR}/Maps/${filename}"
        cp -pf "${mod_file}" "${dest}"
        compress_if_needed "${dest}"
        ;;
      u)
        dest="${RUNTIME_SYS_DIR}/${filename}"
        cp -pf "${mod_file}" "${dest}"
        if [ ! -f "${mod_file%.*}.noserverpackage" ]; then
          echo "${base_no_ext}" >> "${PKG_LIST}"
        fi
        compress_if_needed "${dest}"
        ;;
      int|ucl)
        cp -pf "${mod_file}" "${RUNTIME_SYS_DIR}/${filename}"
        ;;
      ini)
        case "${filename_lc}" in
          ut2004.ini|default.ini|user.ini|defuser.ini)
            echo "Skipping reserved core INI file from mods: ${filename}" >&2
            ;;
          *)
            cp -pf "${mod_file}" "${RUNTIME_SYS_DIR}/${filename}"
            ;;
        esac
        ;;
      utx)
        dest="${UT_DIR}/Textures/${filename}"
        cp -pf "${mod_file}" "${dest}"
        compress_if_needed "${dest}"
        ;;
      usx)
        dest="${UT_DIR}/StaticMeshes/${filename}"
        cp -pf "${mod_file}" "${dest}"
        compress_if_needed "${dest}"
        ;;
      uax)
        dest="${UT_DIR}/Sounds/${filename}"
        cp -pf "${mod_file}" "${dest}"
        compress_if_needed "${dest}"
        ;;
      ukx)
        dest="${UT_DIR}/Animations/${filename}"
        cp -pf "${mod_file}" "${dest}"
        compress_if_needed "${dest}"
        ;;
      noserverpackage|txt|md)
        ;;
      *)
        echo "Skipping unrecognized mod file: ${mod_file}"
        ;;
    esac
  done < <(find "${MODS_DIR}" -type f -print0 | sort -z)
fi
rm -rf "${COMPRESS_WORK}" "${RUNTIME_SYS_DIR}/ucc.log"

# 5. Render UT2004 overrides INI safely via Python (handles special characters)
RENDERED_OVERRIDES="/tmp/ut2004-overrides.ini"
export CONFIG_TMPL RENDERED_OVERRIDES
python3 - <<'PYEOF'
import os

tmpl_path = os.environ["CONFIG_TMPL"]
out_path = os.environ["RENDERED_OVERRIDES"]

with open(tmpl_path, "r", encoding="utf-8") as f:
    content = f.read()

bot_difficulty_raw = os.environ.get("BOT_DIFFICULTY", "").strip() or "3"
bot_difficulty_ini = f"{float(bot_difficulty_raw):.6f}"

replacements = {
    "__SERVER_NAME__": os.environ.get("SERVER_NAME", "UT2004 Friends Server"),
    "__GAME_PASSWORD__": os.environ.get("GAME_PASSWORD", ""),
    "__ADMIN_USER__": os.environ.get("WEBADMIN_USERNAME", "admin"),
    "__ADMIN_PASS__": os.environ.get("WEBADMIN_PASSWORD", ""),
    "__REDIRECT_URL__": os.environ.get("REDIRECT_URL", ""),
    "__MIN_PLAYERS__": os.environ.get("MIN_PLAYERS", "10"),
    "__MAX_PLAYERS__": os.environ.get("MAX_PLAYERS", "16"),
    "__BOT_DIFFICULTY__": bot_difficulty_ini,
}

if not replacements["__GAME_PASSWORD__"]:
    raise SystemExit("ERROR: GAME_PASSWORD environment variable must not be empty.")

if not replacements["__ADMIN_PASS__"]:
    raise SystemExit("ERROR: WEBADMIN_PASSWORD environment variable must not be empty.")

for token, value in replacements.items():
    content = content.replace(token, value)

with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(content)
PYEOF

# 6. Auto-detect optional mod-powered modes (TAM/Freon via 3SPN) and mutators
MIN_PLAYERS="${MIN_PLAYERS:-10}"
MAX_PLAYERS="${MAX_PLAYERS:-16}"
AUTO_ENABLE_MODS="${AUTO_ENABLE_MODS:-true}"
EFFECTIVE_MUTATORS="${EXTRA_MUTATORS:-}"

SPN_FILE="$(find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f -iname '3spn*.u' | sort | head -n1 || true)"
if [ -n "${SPN_FILE}" ]; then
  SPN_PKG="$(basename "${SPN_FILE}" .u)"
  SPN_PKG="${SPN_PKG%.U}"
  echo "Detected 3SPN package (${SPN_PKG}); adding Team ArenaMaster, ArenaMaster, and Freon to MapVote."
  cat >> "${RENDERED_OVERRIDES}" <<EOF
GameConfig=(GameClass="${SPN_PKG}.TeamArenaMaster",Prefix="DM",Acronym="TAM",GameName="Team ArenaMaster v3",Mutators="",Options="")
GameConfig=(GameClass="${SPN_PKG}.ArenaMaster",Prefix="DM",Acronym="AM",GameName="ArenaMaster v3",Mutators="",Options="")
GameConfig=(GameClass="${SPN_PKG}.Freon",Prefix="DM",Acronym="Freon",GameName="Freon (Freeze Tag)",Mutators="",Options="")

[${SPN_PKG}.TeamArenaMaster]
MinPlayers=${MIN_PLAYERS}
MaxPlayers=${MAX_PLAYERS}
bAdjustSkill=True
bPlayersBalanceTeams=True
bBalanceTeams=True

[${SPN_PKG}.ArenaMaster]
MinPlayers=${MIN_PLAYERS}
MaxPlayers=${MAX_PLAYERS}
bAdjustSkill=True

[${SPN_PKG}.Freon]
MinPlayers=${MIN_PLAYERS}
MaxPlayers=${MAX_PLAYERS}
bAdjustSkill=True
bPlayersBalanceTeams=True
bBalanceTeams=True
EOF
fi

append_mutator_if_missing() {
  local mut_class="$1"
  local current_lc mut_lc
  current_lc="$(printf '%s' ",${EFFECTIVE_MUTATORS}," | tr '[:upper:]' '[:lower:]')"
  mut_lc="$(printf '%s' ",${mut_class}," | tr '[:upper:]' '[:lower:]')"
  case "${current_lc}" in
    *"${mut_lc}"*)
      return 0
      ;;
  esac
  if [ -z "${EFFECTIVE_MUTATORS}" ]; then
    EFFECTIVE_MUTATORS="${mut_class}"
  else
    EFFECTIVE_MUTATORS="${EFFECTIVE_MUTATORS},${mut_class}"
  fi
  echo "Auto-enabled mutator: ${mut_class}"
}

AUTO_ENABLE_MODS_LC="$(printf '%s' "${AUTO_ENABLE_MODS}" | tr '[:upper:]' '[:lower:]')"
if [ "${AUTO_ENABLE_MODS_LC}" = "true" ]; then
  UTCOMP_FILE="$(find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f -iname 'utcomp*.u' | sort | head -n1 || true)"
  if [ -n "${UTCOMP_FILE}" ]; then
    UTCOMP_PKG="$(basename "${UTCOMP_FILE}" .u)"
    UTCOMP_PKG="${UTCOMP_PKG%.U}"
    append_mutator_if_missing "${UTCOMP_PKG}.MutUTComp"
  fi

  SMARTER_FILE="$(find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f -iname 'smarterbots.u' | sort | head -n1 || true)"
  if [ -n "${SMARTER_FILE}" ]; then
    SMARTER_PKG="$(basename "${SMARTER_FILE}" .u)"
    SMARTER_PKG="${SMARTER_PKG%.U}"
    append_mutator_if_missing "${SMARTER_PKG}.MutSmartBots"
  fi
fi

# 7. Always merge overrides onto pristine Default.ini (prevents persistent INI injection across restarts)
BASE_INI="${RUNTIME_SYS_DIR}/Default.ini"
if [ ! -f "${BASE_INI}" ]; then
  BASE_INI="${RUNTIME_SYS_DIR}/UT2004.ini"
fi
if [ ! -f "${BASE_INI}" ]; then
  echo "ERROR: Neither Default.ini nor UT2004.ini found in ${RUNTIME_SYS_DIR}." >&2
  exit 1
fi

echo "Merging server configuration onto pristine $(basename "${BASE_INI}")..."
python3 /usr/local/bin/merge-ini.py \
  --base "${BASE_INI}" \
  --overrides "${RENDERED_OVERRIDES}" \
  --output "${RUNTIME_SYS_DIR}/UT2004.ini" \
  --server-packages-file "${PKG_LIST}"

rm -f "${RENDERED_OVERRIDES}" "${PKG_LIST}"

# 8. Write immutable launch descriptor and lock down filesystem permissions
START_MAP="${START_MAP:-CTF-FaceClassic}"
START_GAMETYPE="${START_GAMETYPE:-XGame.xCTFGame}"
BOT_DIFFICULTY="${BOT_DIFFICULTY:-3}"
MUTATOR_QUERY=""
if [ -n "${EFFECTIVE_MUTATORS}" ]; then
  MUTATOR_QUERY="?Mutator=${EFFECTIVE_MUTATORS}"
fi
SERVER_URL="${START_MAP}?Game=${START_GAMETYPE}?MinPlayers=${MIN_PLAYERS}?MaxPlayers=${MAX_PLAYERS}?Difficulty=${BOT_DIFFICULTY}${MUTATOR_QUERY}"

printf '%s\n%s\n' "${UCC_BIN}" "${SERVER_URL}" > "${RUNTIME_SYS_DIR}/.server-launch"
if [ -f "${RUNTIME_SYS_DIR}/DefUser.ini" ] && [ ! -f "${RUNTIME_SYS_DIR}/User.ini" ]; then
  cp -pf "${RUNTIME_SYS_DIR}/DefUser.ini" "${RUNTIME_SYS_DIR}/User.ini"
fi

echo "Finalizing permissions on game, redirect, runtime System, and log directories..."
chown -R 0:0 "${UT_DIR}" "${REDIRECT_ROOT}" "${RUNTIME_SYS_DIR}"
chmod -R u+rwX,go+rX,go-w "${UT_DIR}" "${REDIRECT_ROOT}" "${RUNTIME_SYS_DIR}"
chmod 0444 "${RUNTIME_SYS_DIR}/.server-launch"

# Sticky bit (1775, root:ut2004) keeps binaries, .so libraries, .u packages, Default.ini,
# and .server-launch immutable to UID 1000 while allowing UT2004 SaveConfig() INI updates
# (MapVoteHistory, User.ini, UTComp, WebAdmin edits) during an active game session.
chown 0:1000 "${RUNTIME_SYS_DIR}"
chmod 1775 "${RUNTIME_SYS_DIR}"
find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f -iname '*.ini' \
  ! -iname 'Default.ini' ! -iname 'DefUser.ini' \
  -exec chown 1000:1000 {} + -exec chmod 0644 {} +

chown -R 1000:1000 "${LOGS_DIR}"
chmod 0750 "${LOGS_DIR}"

echo "UT2004 initialization complete (server URL: ${SERVER_URL})."
