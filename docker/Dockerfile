# Stage 1: Fetch, verify, and extract OldUnreal Linux patch (keeps curl/jq/bzip2 out of final images)
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS patch-fetcher

ARG OLDUNREAL_PATCH_URL=""
ARG OLDUNREAL_PATCH_SHA256=""

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    bzip2 \
    jq \
  && rm -rf /var/lib/apt/lists/* \
  && mkdir -p /opt/oldunreal-patch

RUN set -eu; \
    PATCH_URL="${OLDUNREAL_PATCH_URL}"; \
    EXPECTED_SHA256="${OLDUNREAL_PATCH_SHA256#sha256:}"; \
    GH_DIGEST=""; \
    if [ -z "${PATCH_URL}" ]; then \
      echo "Resolving latest OldUnreal UT2004 Linux amd64 patch from GitHub releases..."; \
      RELEASE_JSON="$(curl -fsSL -H 'Accept: application/vnd.github+json' 'https://api.github.com/repos/OldUnreal/UT2004Patches/releases/latest')"; \
      ASSET_JSON="$(printf '%s' "${RELEASE_JSON}" | jq -c '[.assets[] | select(.name | test("OldUnreal-UT2004Patch.*Linux.*amd64.*\\.tar\\.bz2$"; "i"))][0] // empty')"; \
      if [ -z "${ASSET_JSON}" ]; then \
        ASSET_JSON="$(printf '%s' "${RELEASE_JSON}" | jq -c '[.assets[] | select(.name | test("OldUnreal-UT2004Patch.*Linux.*\\.tar\\.bz2$"; "i")) | select(.name | test("arm64|aarch64|ppc64"; "i") | not)][0] // empty')"; \
      fi; \
      if [ -n "${ASSET_JSON}" ]; then \
        PATCH_URL="$(printf '%s' "${ASSET_JSON}" | jq -r '.browser_download_url // empty')"; \
        GH_DIGEST="$(printf '%s' "${ASSET_JSON}" | jq -r '.digest // empty')"; \
      fi; \
    fi; \
    if [ -z "${PATCH_URL}" ] || [ "${PATCH_URL}" = "null" ]; then \
      echo "ERROR: Could not locate an OldUnreal UT2004 Linux amd64 .tar.bz2 release asset." >&2; \
      echo "Set oldunreal_patch_url in terraform.tfvars (or OLDUNREAL_PATCH_URL build arg) to the exact release URL from https://github.com/OldUnreal/UT2004Patches/releases" >&2; \
      exit 1; \
    fi; \
    if [ -z "${EXPECTED_SHA256}" ] && [ -n "${GH_DIGEST}" ] && [ "${GH_DIGEST}" != "null" ]; then \
      case "${GH_DIGEST}" in \
        sha256:*) EXPECTED_SHA256="${GH_DIGEST#sha256:}" ;; \
      esac; \
    fi; \
    EXPECTED_SHA256="$(printf '%s' "${EXPECTED_SHA256}" | tr '[:upper:]' '[:lower:]')"; \
    if ! printf '%s' "${EXPECTED_SHA256}" | grep -Eq '^[a-f0-9]{64}$'; then \
      echo "ERROR: Missing or invalid SHA-256 digest for OldUnreal patch (${PATCH_URL})." >&2; \
      echo "Set oldunreal_patch_sha256 in terraform.tfvars to the expected 64-character hex SHA-256." >&2; \
      exit 1; \
    fi; \
    echo "Downloading OldUnreal patch: ${PATCH_URL}"; \
    curl -fsSL --retry 3 --retry-delay 5 -o /tmp/oldunreal-patch.tar.bz2 "${PATCH_URL}"; \
    echo "Verifying OldUnreal patch SHA-256 (${EXPECTED_SHA256})..."; \
    printf '%s  /tmp/oldunreal-patch.tar.bz2\n' "${EXPECTED_SHA256}" | sha256sum -c -; \
    echo "Extracting OldUnreal patch..."; \
    tar --no-same-owner --no-same-permissions -xjf /tmp/oldunreal-patch.tar.bz2 -C /opt/oldunreal-patch; \
    chmod -R u+rwX,go+rX,go-w /opt/oldunreal-patch; \
    rm -f /tmp/oldunreal-patch.tar.bz2

# Stage 2: One-shot initialization image (runs patch overlay, .uz2 compression, and Python INI merge, then exits)
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS init

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    python3 \
    libstdc++6 \
    zlib1g \
    libgcc-s1 \
    libopenal1 \
    libvorbisfile3 \
  && rm -rf /var/lib/apt/lists/* \
  && groupadd -g 1000 ut2004 \
  && useradd -M -u 1000 -g 1000 -s /usr/sbin/nologin ut2004 \
  && mkdir -p /opt/oldunreal-patch /ut2004 /ut2004-runtime-system /ut2004-mods /redirect /config

COPY --from=patch-fetcher /opt/oldunreal-patch /opt/oldunreal-patch
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY merge-ini.py /usr/local/bin/merge-ini.py
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/merge-ini.py

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

# Stage 3: Minimal runtime image for long-running ucc-bin server (no python3, curl, jq, or bzip2)
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS runtime

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    libstdc++6 \
    zlib1g \
    libgcc-s1 \
    libopenal1 \
    libvorbisfile3 \
  && rm -rf /var/lib/apt/lists/* \
  && groupadd -g 1000 ut2004 \
  && useradd -M -u 1000 -g 1000 -s /usr/sbin/nologin ut2004 \
  && mkdir -p /ut2004

COPY run-server.sh /usr/local/bin/run-server.sh
RUN chmod 0755 /usr/local/bin/run-server.sh

USER ut2004
WORKDIR /ut2004

EXPOSE 7777/udp 7778/udp 8080/tcp

ENTRYPOINT ["/usr/local/bin/run-server.sh"]

# Stage 4: Unprivileged Nginx .uz2 fast-download redirect with Alpine security updates
FROM nginxinc/nginx-unprivileged:1.31-alpine@sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e AS redirect

USER root
RUN apk update && apk upgrade --no-cache
USER 101
