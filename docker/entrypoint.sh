#!/usr/bin/env bash
set -euo pipefail

UT_DIR="/ut2004"
RUNTIME_SYS_DIR="/ut2004-runtime-system"
PATCH_DIR="/opt/oldunreal-patch"
MODS_DIR="/ut2004-mods"
REDIRECT_ROOT="/redirect"
CONFIG_TMPL="/config/ut2004-overrides.ini.tmpl"
MOD_ASSETS_MANIFEST="${UT_DIR}/.installed-mod-assets"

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

# 2. Remove previously mod-installed non-System assets before overlaying OldUnreal patch
if [ -f "${MOD_ASSETS_MANIFEST}" ] && [ ! -L "${MOD_ASSETS_MANIFEST}" ]; then
  echo "Cleaning previously installed mod assets from ${UT_DIR}..."
  while IFS= read -r rel_path || [ -n "${rel_path}" ]; do
    if printf '%s' "${rel_path}" | grep -Eq '^(Maps|Textures|StaticMeshes|Sounds|Animations)/[^/]+$'; then
      old_asset="${UT_DIR}/${rel_path}"
      if [ -f "${old_asset}" ] && [ ! -L "${old_asset}" ]; then
        rm -f "${old_asset}"
      fi
    fi
  done < "${MOD_ASSETS_MANIFEST}"
fi
rm -f "${MOD_ASSETS_MANIFEST}"
: > "${MOD_ASSETS_MANIFEST}"
chown 0:0 "${MOD_ASSETS_MANIFEST}"
chmod 0600 "${MOD_ASSETS_MANIFEST}"

# Overlay OldUnreal v3374+ Linux 64-bit patch binaries onto base assets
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
  "${REDIRECT_DIR}"

# Migrate any existing regular .uz2 cache files into the active token path and prune stale token dirs
while IFS= read -r -d '' old_uz2; do
  mv -f "${old_uz2}" "${REDIRECT_DIR}/$(basename "${old_uz2}")"
done < <(find "${REDIRECT_ROOT}" -maxdepth 2 -type f ! -type l -name '*.uz2' ! -path "${REDIRECT_DIR}/*" -print0)
find "${REDIRECT_ROOT}" -mindepth 1 -maxdepth 1 -type d ! -path "${REDIRECT_DIR}" -exec rm -rf {} +

# Keep active REDIRECT_DIR inaccessible to UID 1000 while running .uz2 compression.
# Traverse-only 0711 on REDIRECT_ROOT prevents UID 1000 from listing the capability token dir
# while still allowing traversal into .compress-work (step 8 restores 0755 for Nginx UID 101).
chown 0:0 "${REDIRECT_ROOT}"
chmod 0711 "${REDIRECT_ROOT}"
chown -R 0:0 "${REDIRECT_DIR}"
chmod 0700 "${REDIRECT_DIR}"

# 3. Prepare disposable scratch runtime System directory for unprivileged .uz2 compression
echo "Preparing scratch runtime System directory for unprivileged compression..."
find "${RUNTIME_SYS_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
cp -af "${UT_DIR}/System/." "${RUNTIME_SYS_DIR}/"

echo "Locking ownership and permissions on game and scratch System directories..."
chown -R 0:0 "${UT_DIR}" "${RUNTIME_SYS_DIR}"
chmod -R u+rwX,go+rX,go-w "${UT_DIR}" "${RUNTIME_SYS_DIR}"
chown 0:1000 "${RUNTIME_SYS_DIR}"
chmod 1770 "${RUNTIME_SYS_DIR}"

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

# 4. Pass 1: install non-System drop-in mods (collision-checked) and compress .uz2 files as UID 1000.
#    REDIRECT_DIR stays 0700 root:root and RUNTIME_SYS_DIR is wiped clean right after this pass.
ACTIVE_UZ2_LIST="/tmp/active-uz2-files.txt"
: > "${ACTIVE_UZ2_LIST}"
COMPRESS_WORK="${REDIRECT_ROOT}/.compress-work"
rm -rf "${COMPRESS_WORK}"
mkdir -p "${COMPRESS_WORK}"
chown 1000:1000 "${COMPRESS_WORK}"
chmod 0700 "${COMPRESS_WORK}"

has_noserverpackage() {
  local mod_file="$1"
  local base_no_ext="$2"
  find "$(dirname "${mod_file}")" -maxdepth 1 -type f -iname "${base_no_ext}.noserverpackage" -print -quit | grep -q .
}

compress_if_needed() {
  local src_file="$1"
  local filename
  filename="$(basename "${src_file}")"
  local target_uz2="${REDIRECT_DIR}/${filename}.uz2"
  local work_file="${COMPRESS_WORK}/${filename}"

  if [ -f "${target_uz2}" ] && [ ! -L "${target_uz2}" ] && [ ! "${src_file}" -nt "${target_uz2}" ]; then
    return 0
  fi

  echo "Compressing ${filename} -> ${filename}.uz2 for HTTP redirect (as UID 1000)..."
  rm -f "${work_file}" "${work_file}.uz2" "${RUNTIME_SYS_DIR}/${filename}.uz2"
  cp -pf "${src_file}" "${work_file}"
  chown 1000:1000 "${work_file}"
  chmod 0644 "${work_file}"

  python3 - "${RUNTIME_SYS_DIR}" "${COMPRESS_UCC_BIN}" "${work_file}" "${REDIRECT_DIR}" "${filename}" <<'PYEOF'
import os
import shutil
import stat
import subprocess
import sys
import tempfile

work_dir, ucc_bin, work_file, redirect_dir, filename = sys.argv[1:6]
target_uz2 = os.path.join(redirect_dir, f"{filename}.uz2")
candidates = [f"{work_file}.uz2", os.path.join(work_dir, f"{filename}.uz2")]

def drop_privs():
    os.setgroups([])
    os.setgid(1000)
    os.setuid(1000)

subprocess.run(
    [ucc_bin, "compress", work_file, "-nohomedir"],
    cwd=work_dir,
    preexec_fn=drop_privs,
    check=True,
)

copied = False
for cand in candidates:
    try:
        fd = os.open(cand, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        continue
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            print(f"WARNING: Rejecting non-regular or hard-linked compression output: {cand}", file=sys.stderr)
            continue
        out_fd, tmp_path = tempfile.mkstemp(prefix=".uz2-", dir=redirect_dir)
        try:
            os.fchown(out_fd, 0, 0)
            os.fchmod(out_fd, 0o644)
            with os.fdopen(fd, "rb") as src, os.fdopen(out_fd, "wb") as dst:
                fd = -1
                out_fd = -1
                shutil.copyfileobj(src, dst)
            os.replace(tmp_path, target_uz2)
            copied = True
            break
        except Exception:
            if out_fd >= 0:
                os.close(out_fd)
            if os.path.exists(tmp_path):
                os.unlink(tmp_path)
            raise
    finally:
        if fd >= 0:
            os.close(fd)

if not copied:
    print(f"WARNING: Expected regular compressed file for {filename} was not produced.", file=sys.stderr)

for p in [work_file, *candidates, os.path.join(work_dir, "ucc.log")]:
    try:
        os.unlink(p)
    except FileNotFoundError:
        pass
PYEOF
}

if [ -d "${MODS_DIR}" ]; then
  while IFS= read -r -d '' mod_file; do
    filename="$(basename "${mod_file}")"
    ext="${filename##*.}"
    ext_lower="$(printf '%s' "${ext}" | tr '[:upper:]' '[:lower:]')"
    base_no_ext="${filename%.*}"
    asset_subdir=""

    case "${ext_lower}" in
      ut2) asset_subdir="Maps" ;;
      utx) asset_subdir="Textures" ;;
      usx) asset_subdir="StaticMeshes" ;;
      uax) asset_subdir="Sounds" ;;
      ukx) asset_subdir="Animations" ;;
      u)
        if find "${UT_DIR}/System" -maxdepth 1 -type f -iname "${filename}" -print -quit | grep -q .; then
          echo "WARNING: Skipping mod package colliding with core/stock System package: ${filename}" >&2
          continue
        fi
        if has_noserverpackage "${mod_file}" "${base_no_ext}"; then
          echo "Server-only .u package detected (${base_no_ext}.noserverpackage); skipping .uz2 redirect compression for ${filename}."
        else
          compress_if_needed "${mod_file}"
          printf '%s.uz2\n' "${filename}" >> "${ACTIVE_UZ2_LIST}"
        fi
        ;;
      int|ucl|ini|noserverpackage|txt|md)
        ;;
      *)
        echo "Skipping unrecognized mod file: ${mod_file}"
        ;;
    esac

    if [ -n "${asset_subdir}" ]; then
      rel_dest="${asset_subdir}/${filename}"
      if find "${UT_DIR}/${asset_subdir}" -maxdepth 1 -type f -iname "${filename}" -print -quit | grep -q .; then
        echo "WARNING: Skipping mod asset colliding with stock/patch asset: ${rel_dest}" >&2
        continue
      fi
      dest="${UT_DIR}/${rel_dest}"
      cp -pf "${mod_file}" "${dest}"
      chown 0:0 "${dest}"
      chmod 0644 "${dest}"
      printf '%s\n' "${rel_dest}" >> "${MOD_ASSETS_MANIFEST}"
      compress_if_needed "${dest}"
      printf '%s.uz2\n' "${filename}" >> "${ACTIVE_UZ2_LIST}"
    fi
  done < <(find "${MODS_DIR}" -type f -print0 | sort -z)
fi
rm -rf "${COMPRESS_WORK}"

# Prune stale .uz2 redirect files no longer backed by active mods
python3 - "${REDIRECT_DIR}" "${ACTIVE_UZ2_LIST}" <<'PYEOF'
import os
import sys

redirect_dir, active_list_path = sys.argv[1], sys.argv[2]
with open(active_list_path, "r", encoding="utf-8") as f:
    active = {line.strip() for line in f if line.strip()}

for entry in os.listdir(redirect_dir):
    full_path = os.path.join(redirect_dir, entry)
    if entry not in active:
        if os.path.isfile(full_path) or os.path.islink(full_path):
            os.unlink(full_path)
            print(f"Pruned stale redirect file: {entry}")
PYEOF
rm -f "${ACTIVE_UZ2_LIST}"

# Terminate any lingering UID 1000 subprocesses inside ut2004-init's PID namespace
# after Pass 1 compression and before rebuilding runtime-system and UT2004.ini.
python3 - <<'PYEOF'
import os
import signal

pid = os.fork()
if pid == 0:
    os.setgroups([])
    os.setgid(1000)
    os.setuid(1000)
    try:
        os.kill(-1, signal.SIGKILL)
    except ProcessLookupError:
        pass
    os._exit(0)
os.waitpid(pid, 0)
PYEOF

# Wipe scratch RUNTIME_SYS_DIR completely after UID 1000 compression to eliminate any
# tampering, dropped files, or planted symlinks before installing verified System mods.
echo "Wiping scratch System directory and rebuilding clean root-owned runtime System..."
find "${RUNTIME_SYS_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
cp -af "${UT_DIR}/System/." "${RUNTIME_SYS_DIR}/"
chown -R 0:0 "${RUNTIME_SYS_DIR}"
chmod -R u+rwX,go+rX,go-w "${RUNTIME_SYS_DIR}"

# Pass 2: install validated System mod files from read-only /ut2004-mods into clean root-owned RUNTIME_SYS_DIR
PKG_LIST="/tmp/custom-server-packages.txt"
: > "${PKG_LIST}"

if [ -d "${MODS_DIR}" ]; then
  while IFS= read -r -d '' mod_file; do
    filename="$(basename "${mod_file}")"
    filename_lc="$(printf '%s' "${filename}" | tr '[:upper:]' '[:lower:]')"
    ext="${filename##*.}"
    ext_lower="$(printf '%s' "${ext}" | tr '[:upper:]' '[:lower:]')"
    base_no_ext="${filename%.*}"

    case "${ext_lower}" in
      u)
        if find "${UT_DIR}/System" -maxdepth 1 -type f -iname "${filename}" -print -quit | grep -q .; then
          continue
        fi
        dest="${RUNTIME_SYS_DIR}/${filename}"
        cp -pf "${mod_file}" "${dest}"
        chown 0:0 "${dest}"
        chmod 0644 "${dest}"
        if has_noserverpackage "${mod_file}" "${base_no_ext}"; then
          echo "Skipping ServerPackages registration for server-only package: ${base_no_ext}"
        elif printf '%s' "${base_no_ext}" | grep -Eq '^[A-Za-z0-9_-]+$'; then
          echo "${base_no_ext}" >> "${PKG_LIST}"
        else
          echo "WARNING: Skipping invalid ServerPackage name: ${base_no_ext}" >&2
        fi
        ;;
      int|ucl)
        if find "${UT_DIR}/System" -maxdepth 1 -type f -iname "${filename}" -print -quit | grep -q .; then
          echo "WARNING: Skipping mod metadata file colliding with core/stock System file: ${filename}" >&2
          continue
        fi
        cp -pf "${mod_file}" "${RUNTIME_SYS_DIR}/${filename}"
        chown 0:0 "${RUNTIME_SYS_DIR}/${filename}"
        chmod 0644 "${RUNTIME_SYS_DIR}/${filename}"
        ;;
      ini)
        case "${filename_lc}" in
          ut2004.ini|default.ini|user.ini|defuser.ini|xadmin.ini|build.ini|defunrealed.ini|mapvotehistory.ini)
            echo "Skipping reserved core INI file from mods: ${filename}" >&2
            ;;
          *)
            if find "${UT_DIR}/System" -maxdepth 1 -type f -iname "${filename}" -print -quit | grep -q .; then
              echo "WARNING: Skipping mod INI file colliding with core/stock System INI: ${filename}" >&2
              continue
            fi
            cp -pf "${mod_file}" "${RUNTIME_SYS_DIR}/${filename}"
            chown 0:0 "${RUNTIME_SYS_DIR}/${filename}"
            chmod 0644 "${RUNTIME_SYS_DIR}/${filename}"
            ;;
        esac
        ;;
    esac
  done < <(find "${MODS_DIR}" -type f -print0 | sort -z)
fi

# 5. Render UT2004 overrides INI safely via Python (handles special characters)
RENDERED_OVERRIDES="/tmp/ut2004-overrides.ini"
export CONFIG_TMPL RENDERED_OVERRIDES
python3 - <<'PYEOF'
import os
import re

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
    if "\r" in value or "\n" in value:
        raise SystemExit(f"ERROR: Value for {token} must not contain newlines.")

pattern = re.compile("|".join(re.escape(k) for k in replacements))
content = pattern.sub(lambda m: replacements[m.group(0)], content)

with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(content)
PYEOF

# 6. Auto-detect optional mod-powered modes (TAM/Freon via 3SPN) and mutators
MIN_PLAYERS="${MIN_PLAYERS:-10}"
MAX_PLAYERS="${MAX_PLAYERS:-16}"
AUTO_ENABLE_MODS="${AUTO_ENABLE_MODS:-true}"
EFFECTIVE_MUTATORS="${EXTRA_MUTATORS:-}"

SPN_FILE="$(find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f ! -type l -iname '3spn*.u' | sort | head -n1 || true)"
if [ -n "${SPN_FILE}" ]; then
  SPN_PKG="$(basename "${SPN_FILE}" .u)"
  SPN_PKG="${SPN_PKG%.U}"
  if printf '%s' "${SPN_PKG}" | grep -Eq '^[A-Za-z0-9_-]+$'; then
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
  else
    echo "WARNING: Skipping 3SPN package with unexpected name: ${SPN_PKG}" >&2
  fi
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
  UTCOMP_FILE="$(find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f ! -type l -iname 'utcomp*.u' | sort | head -n1 || true)"
  if [ -n "${UTCOMP_FILE}" ]; then
    UTCOMP_PKG="$(basename "${UTCOMP_FILE}" .u)"
    UTCOMP_PKG="${UTCOMP_PKG%.U}"
    if printf '%s' "${UTCOMP_PKG}" | grep -Eq '^[A-Za-z0-9_-]+$'; then
      append_mutator_if_missing "${UTCOMP_PKG}.MutUTComp"
    else
      echo "WARNING: Skipping UTComp package with unexpected name: ${UTCOMP_PKG}" >&2
    fi
  fi

  SMARTER_FILE="$(find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f ! -type l -iname 'smarterbots.u' | sort | head -n1 || true)"
  if [ -n "${SMARTER_FILE}" ]; then
    SMARTER_PKG="$(basename "${SMARTER_FILE}" .u)"
    SMARTER_PKG="${SMARTER_PKG%.U}"
    if printf '%s' "${SMARTER_PKG}" | grep -Eq '^[A-Za-z0-9_-]+$'; then
      append_mutator_if_missing "${SMARTER_PKG}.MutSmartBots"
    else
      echo "WARNING: Skipping SmarterBots package with unexpected name: ${SMARTER_PKG}" >&2
    fi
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

LAUNCH_TMP="$(mktemp "${RUNTIME_SYS_DIR}/.server-launch.XXXXXX")"
printf '%s\n%s\n' "${UCC_BIN}" "${SERVER_URL}" > "${LAUNCH_TMP}"
chmod 0444 "${LAUNCH_TMP}"
mv -f "${LAUNCH_TMP}" "${RUNTIME_SYS_DIR}/.server-launch"
if [ -f "${RUNTIME_SYS_DIR}/DefUser.ini" ] && [ ! -f "${RUNTIME_SYS_DIR}/User.ini" ]; then
  cp -pf "${RUNTIME_SYS_DIR}/DefUser.ini" "${RUNTIME_SYS_DIR}/User.ini"
fi

echo "Finalizing permissions on game, redirect, and runtime System directories..."
chown -R 0:0 "${UT_DIR}" "${REDIRECT_ROOT}" "${RUNTIME_SYS_DIR}"
chmod -R u+rwX,go+rX,go-w "${UT_DIR}" "${REDIRECT_ROOT}" "${RUNTIME_SYS_DIR}"
chmod 0600 "${MOD_ASSETS_MANIFEST}"
chmod 0444 "${RUNTIME_SYS_DIR}/.server-launch"

# Sticky bit (1770, root:ut2004) keeps binaries, .so libraries, .u packages, Default.ini,
# and .server-launch immutable to UID 1000 while allowing UT2004 SaveConfig() INI updates
# (MapVoteHistory, User.ini, UTComp, WebAdmin edits) during an active game session.
chown 0:1000 "${RUNTIME_SYS_DIR}"
chmod 1770 "${RUNTIME_SYS_DIR}"
find "${RUNTIME_SYS_DIR}" -maxdepth 1 -type f ! -type l -iname '*.ini' \
  ! -iname 'Default.ini' ! -iname 'DefUser.ini' \
  -exec chown -h 1000:1000 {} + -exec chmod 0600 {} +

echo "UT2004 initialization complete (server URL: ${SERVER_URL})."
