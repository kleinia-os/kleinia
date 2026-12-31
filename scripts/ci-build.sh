#!/bin/bash
# Kleinia CI build. Runs natively on the build runner (rootful podman,
# bluebuild, image-builder, QEMU straight from the host toolchain).
#
# One subcommand per workflow step. Each step logs to its own file, ends
# with an explicit status line (STEP OK / STEP FAILED / STEP SKIPPED) and
# writes its facts to /var/tmp/kleinia-ci/step-<step>.txt for the Report
# step. External components come from artifacts.yml (manifest); see the
# "artifacts" step.
#
#   prepare      self-heal the podman store                       no secrets
#   artifacts    pull + verify + alias the manifest images        no secrets
#   build        bluebuild image from recipe.yml                  no secrets
#   push         push :dev to the registry                        KLN_REGISTRY_* / github.token
#   sign         cosign sign + verify :dev by digest              KLN_COSIGN_* (or 1Password)
#   iso-build    generic-ISO + unsigned SHA256SUMS                no secrets
#   iso-sign     GPG-signed SHA256SUMS + public keys              OP_SERVICE_ACCOUNT_TOKEN
#   iso-archive  copy the release set to ISO_LOCAL_DIR            no secrets
#   iso-promote  publish a local ISO (R2) and its image (ghcr.io)  OP token + R2_* (release env)
#
# Environment:
#   KLN_ARTIFACT_REGISTRY  pull source for manifest images (default ghcr.io/kleinia-os)
#   KLN_REGISTRY           push target (default ghcr.io/$GITHUB_REPOSITORY_OWNER;
#                          a repo variable points it at the internal registry)
#   KLN_REGISTRY_USER / KLN_REGISTRY_PASSWORD
#                          push credentials; default on ghcr.io is the workflow
#                          GITHUB_TOKEN (forks push to their own namespace)
#   KLN_COSIGN_KEY / KLN_COSIGN_PASSWORD (+ KLN_COSIGN_PUB)
#                          cosign key material; unset -> 1Password -> step SKIPPED
#   KLN_REQUIRE_SIGN       "true" turns a skipped sign into a failure
#   ISO_LOCAL_DIR          local ISO archive (iso-archive target, iso-promote
#                          source); unset -> archive SKIPPED
#   ISO_PAYLOAD_REF        public payload ref embedded in the ISO
#   IMAGE_DIGEST           digest the image job pushed; iso-build uses exactly it
#   ISO_PIN                "true" keeps this ISO out of the archive pruning
#   PROMOTE_*              release metadata for iso-promote (RUN, VERSION,
#                          CODENAME, SLUG, CHANNEL, BASE); PROMOTE_SET_LATEST=true
#                          moves the public pointers, anything else is a rehearsal
#   KLN_PUBLIC_REGISTRY    where releases are published (default ghcr.io/kleinia-os)
#   R2_ENDPOINT / R2_BUCKET / R2_ACCESS_KEY_ID / R2_SECRET_ACCESS_KEY
#                          R2 (S3 API) config — promote only; CI never touches R2
#   R2_PUBLIC_BASE_URL     public base (default https://dl.kleinia.io), verified
#                          over HTTPS after upload
#   KLN_WORK / KLN_CACHE / TOOLS, proxy vars
set -euo pipefail
MODE="${1:-}"
OUT=/var/tmp/kleinia-ci
GITHUB_RUN_ID="${GITHUB_RUN_ID:-0}"
LOG="$OUT/logs/${MODE}-$GITHUB_RUN_ID.log"
mkdir -p "$OUT/logs"
exec > >(tee "$LOG") 2>&1
ts() { echo "[$(date -Is)] $*"; }
ts "=== $MODE (run=$GITHUB_RUN_ID host=$(hostname) user=$(id -un)) ==="

# mirror lowercase proxy vars to uppercase for Go-based tools (op, cosign)
export HTTP_PROXY="${HTTP_PROXY:-${http_proxy:-}}" HTTPS_PROXY="${HTTPS_PROXY:-${https_proxy:-}}" NO_PROXY="${NO_PROXY:-${no_proxy:-}}"

REG="${KLN_REGISTRY:-ghcr.io/${GITHUB_REPOSITORY_OWNER:-kleinia-os}}"
ART_REG="${KLN_ARTIFACT_REGISTRY:-ghcr.io/kleinia-os}"
IMG="kleinia"
CHANNEL_TAG="dev"
ISO_PAYLOAD_REF="${ISO_PAYLOAD_REF:-ghcr.io/kleinia-os/kleinia:aloe}"
PUB_REG="${KLN_PUBLIC_REGISTRY:-ghcr.io/kleinia-os}"
RELEASE_DIR="${RELEASE_DIR:-/srv/kleinia-ci/out}"
GPG_FPR="665F21AB4C310F7E24421224662D88E6EFACD4B0"
VAULT="KleiniaOS"
OP_VERSION="v2.41.1"
OP_ZIP_SHA256="e52476700cba9202ac7469bdfb2648ecdbf3438ac85822010f77230139e74966"
COSIGN_VERSION="v3.1.4"
COSIGN_SHA256="424e2c97d0b45fd7a6b608a87f090f35633f4c23ece5f092d48bba11aaf4bbfa"

registry_opts() { # registry_opts <host> -> --tls-verify=false unless ghcr.io
  case "${1%%/*}" in ghcr.io) ;; *) echo --tls-verify=false ;; esac
}

# privilege shim: the runner is root; kept for running as a normal user
S=""
[ "$(id -u)" = 0 ] || S="sudo -n"
runas() { # like $S but preserves the environment (rclone config vars)
  if [ -n "$S" ]; then sudo -n -E "$@"; else "$@"; fi
}
retry() { # retry <what> <attempts> <cmd...>: a network step that may be repeated
  # every transfer from this runner crosses its egress proxy, which now and
  # then drops a connection. Each such step runs up to <attempts> times; every
  # one of them is safe to repeat: a repeated read returns the same bytes and
  # a repeated upload skips what already reached the far side. The output of
  # a failed attempt is discarded, so the caller only ever receives the
  # complete output of the attempt that succeeded. A step that still fails
  # ends the run through the regular fail-fast path.
  local what=$1 n=$2 attempt rc out
  shift 2
  out=$(mktemp -p "${TMPDIR:-/tmp}" kleinia-retry.XXXXXX) || return 1
  rc=1
  for ((attempt = 1; attempt <= n; attempt++)); do
    : >"$out"
    "$@" >"$out" && rc=0 || rc=$?
    [ "$rc" = 0 ] && break
    [ "$attempt" -lt "$n" ] || break
    echo "$what: attempt $attempt of $n failed (rc=$rc); retrying in 20 s" >&2
    sleep 20
  done
  if [ "$rc" = 0 ]; then cat "$out"; rm -f "$out"; return 0; fi
  rm -f "$out"
  echo "FATAL: $what failed $n times (rc=$rc)" >&2
  return 1
}

# every failure exits through here with an unmissable status line
trap 'rc=$?; if [ "$rc" -ne 0 ] && [ -n "$MODE" ]; then echo "::error::STEP FAILED: $MODE (rc=$rc)"; ts "STEP FAILED: $MODE"; fi' EXIT
step_ok() { ts "STEP OK: $MODE"; }

summary() { # summary <line>...  -> append facts for the Report step
  for l in "$@"; do echo "$l" >> "$OUT/step-$MODE.txt"; done
}
: > "$OUT/step-$MODE.txt" 2>/dev/null || true

# ---------------------------------------------------------------------------
tools_bootstrap() { # pinned, checksummed op + cosign into $TOOLS
  TOOLS="${TOOLS:-/var/tmp/kleinia-ci-tools}"
  mkdir -p "$TOOLS"
  if ! sha256sum -c <<<"$OP_ZIP_SHA256  $TOOLS/op.zip" >/dev/null 2>&1 || [ ! -x "$TOOLS/op" ]; then
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "$TOOLS/op.zip" \
      "https://cache.agilebits.com/dist/1P/op2/pkg/$OP_VERSION/op_linux_amd64_$OP_VERSION.zip"
    echo "$OP_ZIP_SHA256  $TOOLS/op.zip" | sha256sum -c - || { echo "FATAL: op.zip checksum mismatch"; exit 2; }
    python3 -m zipfile -e "$TOOLS/op.zip" "$TOOLS/op-unz"
    install -m 0755 "$TOOLS/op-unz/op" "$TOOLS/op"
    rm -rf "$TOOLS/op-unz"
  fi
  if ! sha256sum -c <<<"$COSIGN_SHA256  $TOOLS/cosign" >/dev/null 2>&1; then
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "$TOOLS/cosign" \
      "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-amd64"
    echo "$COSIGN_SHA256  $TOOLS/cosign" | sha256sum -c - || { echo "FATAL: cosign checksum mismatch"; exit 2; }
    chmod 0755 "$TOOLS/cosign"
  fi
  # offline (no-tlog) signing config: official public config minus rekor URLs
  if [ ! -s "$TOOLS/signing-config-notlog.json" ]; then
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 "https://raw.githubusercontent.com/sigstore/root-signing/refs/heads/main/targets/signing_config.v0.2.json" \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); d.pop("rekorTlogUrls",None); json.dump(d,open("'"$TOOLS"'/signing-config-notlog.json","w"))'
  fi
  # the op TLS hang is bounded by a timeout; a read that loses its connection
  # runs again, and only a complete read reaches the caller's redirect
  op() {
    local attempt out
    for attempt in 1 2 3; do
      if [ "$1" = read ]; then
        out=$(timeout 180 "$TOOLS/op" "$@") && { printf '%s\n' "$out"; return 0; }
      else
        timeout 180 "$TOOLS/op" "$@" && return 0
      fi
      [ "$attempt" -lt 3 ] || break
      echo "op $*: attempt $attempt failed; retrying in 10 s" >&2
      sleep 10
    done
    return 1
  }
  cosign() { "$TOOLS/cosign" "$@"; }
  ts "tools ready: op $OP_VERSION, cosign $COSIGN_VERSION"
}

# tmpfs key staging + guaranteed cleanup
KEYS=""
cleanup() {
  if [ -n "$KEYS" ]; then find "$KEYS" -type f -exec shred -u {} + 2>/dev/null || true; rm -rf "$KEYS"; fi
  [ -n "${TOOLS:-}" ] && pkill -f "$TOOLS/op" 2>/dev/null || true
  return 0
}
keys_dir() { [ -n "$KEYS" ] || { KEYS=$(mktemp -d /dev/shm/kleinia-ci-keys.XXXXXX); chmod 700 "$KEYS"; }; }
keys_stage_cosign() {
  keys_dir
  if [ -n "${KLN_COSIGN_KEY:-}" ]; then
    printf '%s\n' "$KLN_COSIGN_KEY" > "$KEYS/cosign.key"
    printf '%s' "${KLN_COSIGN_PASSWORD:-}" > "$KEYS/cosign.pass"
    [ -s "$KEYS/cosign.pass" ] || { echo "FATAL: KLN_COSIGN_PASSWORD empty"; exit 2; }
    if [ -n "${KLN_COSIGN_PUB:-}" ]; then
      printf '%s\n' "$KLN_COSIGN_PUB" > "$KEYS/cosign.pub"
    else
      cosign public-key --key "$KEYS/cosign.key" > "$KEYS/cosign.pub"
    fi
  else
    [ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ] || { echo "FATAL: neither KLN_COSIGN_KEY nor OP_SERVICE_ACCOUNT_TOKEN provided"; exit 2; }
    export OP_SERVICE_ACCOUNT_TOKEN
    op read "op://$VAULT/cosign key passphrase/password" > "$KEYS/cosign.pass"
    op document get "cosign.key" --vault "$VAULT" --force --output "$KEYS/cosign.key"
    op document get "cosign.pub" --vault "$VAULT" --force --output "$KEYS/cosign.pub"
  fi
  [ -s "$KEYS/cosign.pass" ] || { echo "FATAL: empty cosign passphrase"; exit 2; }
  find "$KEYS" -maxdepth 1 -type f -exec chmod 600 {} +
  ts "cosign keys staged"
}
keys_stage_gpg() {
  [ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ] || { echo "FATAL: OP_SERVICE_ACCOUNT_TOKEN not provided (GPG keys are vault-only)"; exit 2; }
  export OP_SERVICE_ACCOUNT_TOKEN
  keys_dir
  op read "op://$VAULT/GPG Release Key passphrase/password" > "$KEYS/gpg.pass"
  op document get "gpg-subkey-secret.asc" --vault "$VAULT" --force --output "$KEYS/gpg-subkey.asc"
  op document get "gpg-public.asc"        --vault "$VAULT" --force --output "$KEYS/gpg-public.asc"
  export GNUPGHOME="$KEYS/gnupg"; mkdir -m 700 -p "$GNUPGHOME"
  gpg --batch --import "$KEYS/gpg-subkey.asc" 2>/dev/null
  gpg --list-secret-keys --with-colons | grep -q "^ssb" || { echo "FATAL: GPG subkey import failed"; exit 2; }
  find "$KEYS" -maxdepth 1 -type f -exec chmod 600 {} +
  ts "GPG keys staged"
}

registry_creds() { # -> user / pass on stdout (env pair, or github.token on ghcr)
  if [ -n "${KLN_REGISTRY_USER:-}" ] && [ -n "${KLN_REGISTRY_PASSWORD:-}" ]; then
    printf '%s\n%s\n' "$KLN_REGISTRY_USER" "$KLN_REGISTRY_PASSWORD"
    return 0
  fi
  if [ "${REG%%/*}" = ghcr.io ] && [ -n "${GITHUB_TOKEN:-}" ]; then
    printf '%s\n%s\n' "${GITHUB_REPOSITORY_OWNER:-kleinia-os}" "$GITHUB_TOKEN"
    return 0
  fi
  return 1
}

registry_login() {
  local creds user pass
  creds=$(registry_creds) || { echo "FATAL: no registry credentials (set KLN_REGISTRY_USER/PASSWORD or GITHUB_TOKEN)"; exit 2; }
  { read -r user; read -r pass; } <<< "$creds"
  echo "$pass" | $S podman login $(registry_opts "$REG") "$REG" -u "$user" --password-stdin >/dev/null 2>&1
  unset KLN_REGISTRY_PASSWORD
  ts "logged in to $REG"
}

# Self-heal the store before building: cancelled builds leave fuse-overlayfs
# mounts behind and the next build dies on "Transport endpoint is not
# connected" (KLN-64 forensics).
store_clean_stale_mounts() {
  $S bash -c '
    grep "containers/storage" /proc/self/mountinfo 2>/dev/null \
      | grep -vE " /var/lib/containers/storage(/overlay)? $" \
      | awk "{print \$5? \$5 : \$4}" | tac \
      | while read -r m; do umount -l "$m" 2>/dev/null; done
    n=$(grep -c "containers/storage/overlay/" /proc/self/mountinfo 2>/dev/null || true)
    echo "stale store mounts remaining: ${n:-0}"'
}

manifest_list() { # artifacts.yml -> "name<TAB>full-ref<TAB>verify-key-or-empty"
  python3 - "$ARTIFACTS_FILE" <<'PY'
import re, sys
def val(s):  # strip a trailing " # comment" (YAML inline comment)
    return re.split(r"\s+#", s, maxsplit=1)[0].strip()
root, comps, cur = {}, {}, None
for raw in open(sys.argv[1]):
    line = raw.rstrip("\n"); s = line.strip()
    if not s or s.startswith("#"): continue
    if not line[0].isspace():
        k, _, v = s.partition(":"); root[k.strip()] = val(v)
    else:
        indent = len(line) - len(line.lstrip())
        if indent == 2: cur = s.rstrip(":"); comps[cur] = {}
        elif indent == 4 and cur:
            k, _, v = s.partition(":"); comps[cur][k.strip()] = val(v)
reg = root.get("registry", "ghcr.io/kleinia-os")
for name, c in comps.items():
    ref = c["image"] + ("@" + c["digest"] if c.get("digest") else ":" + c["tag"])
    print("\t".join((name, f"{reg}/{ref}", c.get("verify", ""))))
PY
}

r2_env() {
  # rclone is configured entirely through these variables; without this it
  # looks for ~/.config/rclone/rclone.conf and logs a NOTICE on every call
  export RCLONE_CONFIG=/dev/null
  export RCLONE_CONFIG_R2_TYPE=s3
  export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
  export RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT"
  export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
  export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
  export RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
  export RCLONE_CONFIG_R2_ACL=private
}

sums_iso() { awk '$2 ~ /^kleinia-testing-.*\.iso$/{print $2; exit}' "$1" 2>/dev/null || true; }

# digest of a published ref as an anonymous client sees it; empty when the
# tag is missing or the package is not public
anon_digest() { # anon_digest <registry/path/image> <tag-or-digest>
  local host="${1%%/*}" path="${1#*/}" scheme=http hdr=() token
  if [ "$host" = ghcr.io ]; then
    scheme=https
    token=$(curl -sS --max-time 30 --retry 3 --retry-all-errors --retry-delay 3 "https://ghcr.io/token?scope=repository:$path:pull" | jq -r '.token // empty') || return 0
    [ -n "$token" ] || return 0
    hdr=(-H "Authorization: Bearer $token")
  fi
  curl -sSI --max-time 30 --retry 3 --retry-all-errors --retry-delay 3 "${hdr[@]}" -H "Accept: $OCI_ACCEPT" "$scheme://$host/v2/$path/manifests/$2" \
    | awk 'NR==1 && $2!=200{exit} tolower($1)=="docker-content-digest:"{gsub(/\r/,"");print $2}' || true
}
OCI_ACCEPT='application/vnd.oci.image.manifest.v1+json,application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.v2+json,application/vnd.docker.distribution.manifest.list.v2+json'

case "$MODE" in
# ===========================================================================
prepare)
  trap cleanup EXIT
  store_clean_stale_mounts
  # a leftover :testing alt-tag conflicts with bluebuild's re-tag of it
  $S podman image rm ghcr.io/kleinia-os/kleinia:testing >/dev/null 2>&1 || true
  step_ok
  ;;

# ===========================================================================
artifacts)
  trap cleanup EXIT
  ARTIFACTS_FILE="${GITHUB_WORKSPACE:-$PWD}/artifacts.yml"
  [ -f "$ARTIFACTS_FILE" ] || { echo "FATAL: artifacts.yml not found at $ARTIFACTS_FILE"; exit 2; }
  SRCROOT="$(cd "$(dirname "$ARTIFACTS_FILE")" && pwd)"
  ART_OPTS=($(registry_opts "$ART_REG"))
  [ "$REG" != "$ART_REG" ] && ts "artifact registry: $ART_REG (push target stays $REG)"
  needs_cosign=0
  while IFS=$'\t' read -r name ref verify; do
    ts "--- $name <- $ref"
    retry "podman pull $ref" 3 $S podman pull "${ART_OPTS[@]}" "$ref"
    DIGEST=$($S podman image inspect --format '{{.Digest}}' "$ref")
    if [ -n "$verify" ]; then
      KEYFILE="$SRCROOT/$verify"
      [ -f "$KEYFILE" ] || { echo "FATAL: verification key missing: $KEYFILE (see keys/README.md)"; exit 2; }
      [ "$needs_cosign" = 0 ] && { tools_bootstrap; needs_cosign=1; }
      COSIGN_OPTS=(--insecure-ignore-tlog)
      [ "${ART_OPTS[0]:-}" = --tls-verify=false ] && COSIGN_OPTS+=(--allow-insecure-registry)
      retry "cosign verify $ref" 3 cosign verify "${COSIGN_OPTS[@]}" --key "$KEYFILE" "$ref" >/dev/null
      ts "$name: signature verified ($DIGEST)"
    fi
    $S podman tag "$ref" "localhost/$name:pin"
    summary "$name=$ref" "${name}_digest=$DIGEST"
    ts "$name: pinned as localhost/$name:pin ($DIGEST)"
  done < <(manifest_list)
  step_ok
  ;;

# ===========================================================================
build)
  trap cleanup EXIT
  # force the podman drivers (docker's BuildKit cannot see the podman store
  # and treats localhost/... as a registry host) and restore chroot isolation
  # (the VM's podman bridge egress is broken; RUN steps need host networking).
  # chroot isolation sets up no network namespace: RUN steps share the host's,
  # so the job's proxy address is used unchanged and a proxy that listens on
  # loopback only is reachable from every RUN step.
  export BB_BUILD_DRIVER=podman BB_INSPECT_DRIVER=podman BUILDAH_ISOLATION=chroot
  SRCROOT="${GITHUB_WORKSPACE:-$PWD}"
  export BB_SCHEMA_DIR="$SRCROOT/scripts/bluebuild-schemas"
  BUILD=/var/tmp/kleinia-build
  # start from an empty context: `cp -a` into an existing directory merges,
  # so a leftover $BUILD from an earlier run would keep every file that run
  # had and hand it to the files module, which copies whole directories
  $S rm -rf "$BUILD"
  mkdir -p "$BUILD"
  cp -a "$SRCROOT/files" "$SRCROOT/recipe.yml" "$BUILD/"
  # stamped in the last layer of the recipe, so a new version never
  # invalidates the cached layers below it
  IMAGE_VERSION="44.$(date -u +%Y%m%d).$GITHUB_RUN_ID"
  # the identity of the files tree, stamped into a layer ahead of the files
  # module: podman does not key that module's cache on the mounted tree, so
  # without it a build can reuse the files layer of an older run
  FILES_HASH=$(cd "$BUILD" && find files -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
  sed -i "s/@IMAGE_VERSION@/$IMAGE_VERSION/; s/@FILES_HASH@/$FILES_HASH/g" "$BUILD/recipe.yml"
  summary "image_version=$IMAGE_VERSION" "files_tree=$FILES_HASH"
  cd "$BUILD"
  # warm up the recipe schemas once, serially and with retries: the
  # builder downloads all of them in parallel on every run with a short
  # per-request timeout, and one slow request through the proxy is
  # enough to abort the build before the first stage; here a slow URL
  # costs a retry instead
  warm=0
  while read -r url; do
    case "$url" in ""|"#"*) continue ;; esac
    code=$(curl -s -o /dev/null -w "%{http_code}" --retry 5 --retry-delay 2 --max-time 30 "$url") || code=$?
    [ "$code" = 200 ] || { warm=$((warm+1)); ts "schema warm-up: $url -> $code"; }
  done < "$SRCROOT/scripts/schema-warmup.list"
  [ "$warm" = 0 ] || ts "schema warm-up: $warm URL(s) still failing (the builder retries on its own)"
  bluebuild_log="$OUT/bluebuild-last.log"
  bluebuild_build() { bluebuild build -r recipe.yml 2>&1 | tee "$bluebuild_log"; }
  # bluebuild downloads its recipe schemas when it sets up its validators,
  # a few seconds into the run and before any stage is built. A download
  # that fails there has cost nothing yet, so it is retried after a short
  # pause and leaves the build cache alone; any other failure gets one plain
  # retry too. Clearing the build cache is not part of the retry: it discards
  # every layer that did build, so a corrupt cache is fixed by hand.
  schema_download_failed() { grep -q "Failed to get schema from URL" "$bluebuild_log"; }
  build_ok=0
  for attempt in 1 2 3 4 5; do
    if bluebuild_build; then build_ok=1; break; fi
    if schema_download_failed && [ "$attempt" -lt 5 ]; then
      ts "schema download failed (attempt $attempt of 5) — nothing has been built yet, retrying"
      sleep 5
      continue
    fi
    break
  done
  if [ "$build_ok" = 0 ]; then
    ts "RETRY 1/1: build failed — retrying with the build cache kept"
    bluebuild_build
    ts "RETRY 1/1: SUCCEEDED"
  fi
  BUILT=$($S podman images --format '{{.Repository}}:{{.Tag}}' \
            | grep -E "(^|/)$IMG:.*latest(-[0-9]+)?_linux_amd64$" | head -1)
  [ -n "$BUILT" ] || { echo "FATAL: built image not found in store"; exit 2; }
  # the OCI version label is what `bootc status` and container tools show, and
  # it is image config the build itself cannot read back: the recipe stamps it
  # from the same IMAGE_VERSION that os-release carries, so an image whose
  # label and os-release disagree must not leave the runner
  LABEL_VERSION=$($S podman image inspect --format '{{index .Labels "org.opencontainers.image.version"}}' "$BUILT")
  [ "$LABEL_VERSION" = "$IMAGE_VERSION" ] || { echo "FATAL: version label is '$LABEL_VERSION', the build wrote '$IMAGE_VERSION' into os-release"; exit 2; }
  echo "$BUILT" > "$OUT/image-ref-$GITHUB_RUN_ID"
  summary "image_built=$BUILT"
  ts "image built: $BUILT"
  step_ok
  ;;

# ===========================================================================
push)
  trap cleanup EXIT
  registry_login
  BUILT=$(cat "$OUT/image-ref-$GITHUB_RUN_ID" 2>/dev/null || echo "localhost/$IMG:latest_linux_amd64")
  $S podman push $(registry_opts "$REG") "$BUILT" "$REG/$IMG:$CHANNEL_TAG"
  summary "image_pushed=$REG/$IMG:$CHANNEL_TAG"
  step_ok
  ;;

# ===========================================================================
sign)
  trap cleanup EXIT
  if [ -z "${KLN_COSIGN_KEY:-}" ] && [ -z "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
    if [ "${KLN_REQUIRE_SIGN:-false}" = true ]; then
      echo "FATAL: KLN_REQUIRE_SIGN=true but no signing key configured"; exit 2
    fi
    ts "STEP SKIPPED: sign (no signing key configured)"
    summary "image_signed=skipped (no key)"
    exit 0
  fi
  tools_bootstrap
  keys_stage_cosign
  # registry WRITE auth is explicit: cosign does not read podman's auth.json
  CREDS=$(registry_creds) || { echo "FATAL: no registry credentials for signature upload"; exit 2; }
  { read -r RUSER; read -r RPASS; } <<< "$CREDS"
  # sign by DIGEST: a tag can be re-pointed between resolve and sign
  RPATH="${REG#*/}"
  ACCEPT='application/vnd.oci.image.manifest.v1+json,application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.v2+json,application/vnd.docker.distribution.manifest.list.v2+json'
  REG_SCHEME=https; case "${REG%%/*}" in ghcr.io) ;; *) REG_SCHEME=http ;; esac
  DIGEST=$(curl -fsSI --user "$RUSER:$RPASS" -H "Accept: $ACCEPT" \
             "$REG_SCHEME://${REG%%/*}/v2/$RPATH/$IMG/manifests/$CHANNEL_TAG" \
           | awk 'tolower($1)=="docker-content-digest:"{gsub(/\r/,"");print $2}')
  [ -n "$DIGEST" ] || { echo "FATAL: could not resolve digest for :$CHANNEL_TAG"; exit 2; }
  ts "resolved :$CHANNEL_TAG -> $DIGEST"
  export COSIGN_PASSWORD="$(cat "$KEYS/cosign.pass")"
  COSIGN_OPTS=(--allow-insecure-registry)
  [ "${REG%%/*}" = ghcr.io ] && COSIGN_OPTS=()
  cosign sign "${COSIGN_OPTS[@]}" --key "$KEYS/cosign.key" \
    --signing-config "$TOOLS/signing-config-notlog.json" \
    --registry-username "$RUSER" --registry-password "$RPASS" \
    -y "$REG/$IMG@$DIGEST"
  unset COSIGN_PASSWORD RPASS KLN_REGISTRY_PASSWORD
  cosign verify "${COSIGN_OPTS[@]}" --key "$KEYS/cosign.pub" --insecure-ignore-tlog \
    "$REG/$IMG@$DIGEST" && ts "signature verified (digest-pinned)"
  summary "image_signed=$REG/$IMG@$DIGEST"
  [ -z "${GITHUB_OUTPUT:-}" ] || echo "digest=$DIGEST" >> "$GITHUB_OUTPUT"
  step_ok
  ;;

# ===========================================================================
iso-build)
  trap cleanup EXIT
  ts "--- payload image ---"
  # always pull: a stale local tag silently shipped an outdated payload
  # into the ISO (the exists-check was a network-outage guard; the registry
  # is local zot, pulling is cheap)
  if [ -n "${IMAGE_DIGEST:-}" ]; then
    # exactly the image this run built and signed, whatever :dev is by now
    $S podman pull $(registry_opts "$REG") "$REG/$IMG@$IMAGE_DIGEST"
    $S podman tag "$REG/$IMG@$IMAGE_DIGEST" "$REG/$IMG:$CHANNEL_TAG"
  else
    $S podman pull $(registry_opts "$REG") "$REG/$IMG:$CHANNEL_TAG"
    IMAGE_DIGEST=$($S podman image inspect --format '{{.Digest}}' "$REG/$IMG:$CHANNEL_TAG")
  fi
  ts "payload digest: $IMAGE_DIGEST"
  # the ISO carries the public payload name
  $S podman tag "$REG/$IMG:$CHANNEL_TAG" "$ISO_PAYLOAD_REF"
  OUTDIR=/var/tmp/iso-ci-$GITHUB_RUN_ID
  # each ISO job leaves about 5.9 GB under /var/tmp/iso-ci-<run id>; the
  # finished ISO goes to the archive, so every such directory but this run's
  # is stale and can go
  $S find /var/tmp -maxdepth 1 -type d -name 'iso-ci-*' ! -name "iso-ci-$GITHUB_RUN_ID" -exec rm -rf {} +
  $S rm -rf "$OUTDIR"; mkdir -p "$OUTDIR"
  build_iso() {
    $S image-builder build \
      --bootc-ref "$REG/$IMG:$CHANNEL_TAG" \
      --bootc-installer-payload-ref "$ISO_PAYLOAD_REF" \
      --bootc-default-fs ext4 \
      --output-dir "$OUTDIR" \
      generic-iso
  }
  if ! build_iso; then
    ts "RETRY 1/1: image-builder failed — retrying"
    sleep 5
    build_iso
    ts "RETRY 1/1: SUCCEEDED"
  fi
  ISO=$(ls "$OUTDIR"/*.iso)
  HASH=$(sha256sum "$ISO" | awk '{print $1}')
  $S install -d "$RELEASE_DIR"
  ISO_NAME="kleinia-testing-$(date -u +%Y%m%d-%H%M)-r$GITHUB_RUN_ID.iso"
  $S install -m 0644 "$ISO" "$RELEASE_DIR/$ISO_NAME"
  REL=/var/tmp/kleinia-rel-$GITHUB_RUN_ID; rm -rf "$REL"; mkdir -p "$REL"; cd "$REL"
  # what this ISO was made from; listed in SHA256SUMS, so the signature
  # covers it and promote can trust the digest it publishes
  META="META-$GITHUB_RUN_ID.json"
  jq -n --arg run "$GITHUB_RUN_ID" --arg commit "${GITHUB_SHA:-}" --arg iso "$ISO_NAME" \
        --arg image "$REG/$IMG" --arg digest "$IMAGE_DIGEST" --arg payload "$ISO_PAYLOAD_REF" \
        '{run:$run, commit:$commit, iso:$iso, image:$image, digest:$digest, payload:$payload}' > "$META"
  { printf '%s  %s\n' "$HASH" "$ISO_NAME"; sha256sum "$META"; } > SHA256SUMS
  $S install -m 0644 "$META" "$RELEASE_DIR/$META"
  $S install -m 0644 SHA256SUMS "$RELEASE_DIR/SHA256SUMS-$GITHUB_RUN_ID"
  echo "$ISO_NAME" > "$OUT/iso-name-$GITHUB_RUN_ID"
  echo "$HASH"    > "$OUT/iso-hash-$GITHUB_RUN_ID"
  summary "iso_sha256=$HASH" "iso_path=$RELEASE_DIR/$ISO_NAME" "payload=$ISO_PAYLOAD_REF" "image_digest=$IMAGE_DIGEST"
  step_ok
  ;;

# ===========================================================================
iso-sign)
  trap cleanup EXIT
  if [ -z "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
    if [ "${KLN_REQUIRE_SIGN:-false}" = true ]; then
      echo "FATAL: KLN_REQUIRE_SIGN=true but no OP_SERVICE_ACCOUNT_TOKEN"; exit 2
    fi
    ts "STEP SKIPPED: iso-sign (GPG keys are vault-only; no OP token)"
    summary "sums_signed=skipped (no key)"
    exit 0
  fi
  tools_bootstrap
  keys_stage_gpg
  REL=/var/tmp/kleinia-rel-$GITHUB_RUN_ID; cd "$REL"
  gpg --batch --yes --pinentry-mode loopback \
      --passphrase "$(cat "$KEYS/gpg.pass")" \
      --local-user "$GPG_FPR" --armor --detach-sign SHA256SUMS
  $S install -m 0644 SHA256SUMS.asc "$RELEASE_DIR/SHA256SUMS-$GITHUB_RUN_ID.asc"
  $S install -m 0644 "$KEYS/gpg-public.asc" "$RELEASE_DIR/kleinia-release.pub"
  $S install -m 0644 "$KEYS/cosign.pub"     "$RELEASE_DIR/kleinia-cosign.pub" 2>/dev/null || true
  summary "sums_signed=$RELEASE_DIR/SHA256SUMS-$GITHUB_RUN_ID{,.asc}"
  step_ok
  ;;

# ===========================================================================
iso-archive)
  trap cleanup EXIT
  if [ -z "${ISO_LOCAL_DIR:-}" ]; then
    ts "STEP SKIPPED: iso-archive (ISO_LOCAL_DIR not configured)"
    summary "iso_archived=skipped (no local dir)"
    exit 0
  fi
  # by the checksum list, not by run id: re-running a job keeps the run id and
  # leaves a second ISO with the same one
  ISO="$RELEASE_DIR/$(sums_iso "$RELEASE_DIR/SHA256SUMS-$GITHUB_RUN_ID")"
  [ -f "$ISO" ] || { echo "FATAL: no ISO for run $GITHUB_RUN_ID in $RELEASE_DIR (did iso-build run?)"; exit 2; }
  $S install -d "$ISO_LOCAL_DIR"
  for f in "$ISO" \
           "$RELEASE_DIR/META-$GITHUB_RUN_ID.json" \
           "$RELEASE_DIR/SHA256SUMS-$GITHUB_RUN_ID" \
           "$RELEASE_DIR/SHA256SUMS-$GITHUB_RUN_ID.asc" \
           "$RELEASE_DIR/kleinia-release.pub" \
           "$RELEASE_DIR/kleinia-cosign.pub"; do
    [ -f "$f" ] && $S install -m 0644 "$f" "$ISO_LOCAL_DIR/"
  done
  NAME=$(basename "$ISO")
  HASH=$(awk -v n="$NAME" '$2==n{print $1}' "$RELEASE_DIR/SHA256SUMS-$GITHUB_RUN_ID")
  {
    echo "iso=$NAME"
    echo "sha256=$HASH"
    echo "payload=$ISO_PAYLOAD_REF"
    echo "built=$(date -u +%Y-%m-%dT%H:%MZ) run=$GITHUB_RUN_ID"
  } | $S tee "$ISO_LOCAL_DIR/LATEST.txt" >/dev/null
  $S ln -sfn "$NAME"                          "$ISO_LOCAL_DIR/latest.iso"
  $S ln -sfn "SHA256SUMS-$GITHUB_RUN_ID"      "$ISO_LOCAL_DIR/latest.SHA256SUMS"
  $S ln -sfn "SHA256SUMS-$GITHUB_RUN_ID.asc"  "$ISO_LOCAL_DIR/latest.SHA256SUMS.asc"
  [ "${ISO_PIN:-false}" != true ] || { $S touch "$ISO_LOCAL_DIR/PIN-$GITHUB_RUN_ID"; ts "pinned r$GITHUB_RUN_ID"; }
  # keep the newest 5 sets (names sort by embedded UTC date) plus every
  # pinned one; remove PIN-<run> to release a set. ~4G per ISO
  ls -1 "$ISO_LOCAL_DIR"/kleinia-testing-*.iso 2>/dev/null | sort \
    | while read -r iso; do rid=${iso##*-r}; [ -e "$ISO_LOCAL_DIR/PIN-${rid%.iso}" ] || echo "$iso"; done \
    | head -n -5 \
    | while read -r old; do
        rid=${old##*-r}; rid=${rid%.iso}
        $S rm -f "$old" "$ISO_LOCAL_DIR/META-$rid.json" "$ISO_LOCAL_DIR/SHA256SUMS-$rid" "$ISO_LOCAL_DIR/SHA256SUMS-$rid.asc"
        ts "pruned $(basename "$old") (keep newest 5)"
      done
  summary "iso_archived=$ISO_LOCAL_DIR/$NAME" "latest=$ISO_LOCAL_DIR/latest.iso"
  # keep the SELinux type of the archive tree: files installed here by CI do
  # not always inherit the container label (seen: var_t), which makes the
  # filebrowser container (mounted :z) return 403 on them
  $S chcon -R -t container_file_t "$ISO_LOCAL_DIR" 2>/dev/null || true
  step_ok
  ;;

# ===========================================================================
iso-promote)
  # Publish a local-archived ISO and the image it was made from:
  #   1. verify the archive (GPG signature, sha256, image digest)
  #   2. image  -> $PUB_REG/kleinia:<version>, same digest, signed
  #   3. ISO    -> R2 <version>/, re-signed under the release name
  #   4. verify both the way a user gets them: over HTTPS, anonymously
  #   5. PROMOTE_SET_LATEST=true only: move kleinia:<slug> (what installed
  #      systems update from), then releases.json (what kleinia.io serves)
  # Without step 5 nothing points at the version: that is the rehearsal.
  # Re-running after a failure continues with whatever is already published,
  # and stops if the published content differs. The bucket lock is applied
  # by an admin afterwards; CI credentials cannot modify lock rules.
  trap cleanup EXIT
  for v in R2_ENDPOINT R2_BUCKET R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY \
           PROMOTE_RUN PROMOTE_VERSION PROMOTE_CODENAME ISO_LOCAL_DIR; do
    [ -n "${!v:-}" ] || { echo "FATAL: $v not set (promote is explicit; it does not skip)"; exit 2; }
  done
  for c in rclone jq skopeo; do
    command -v "$c" >/dev/null || { echo "FATAL: $c not installed on the runner"; exit 2; }
  done
  PROMOTE_SLUG="${PROMOTE_SLUG:-$(echo "$PROMOTE_CODENAME" | tr '[:upper:]' '[:lower:]')}"
  PROMOTE_CHANNEL="${PROMOTE_CHANNEL:-preview}"
  PROMOTE_BASE="${PROMOTE_BASE:-Fedora 44}"
  SET_LATEST="${PROMOTE_SET_LATEST:-false}"
  ARCH="x86_64"
  VER="$PROMOTE_VERSION"
  [[ "$PROMOTE_RUN" =~ ^[0-9]+$ ]] || { echo "FATAL: run id must be a number: $PROMOTE_RUN"; exit 2; }
  [[ "$PROMOTE_SLUG" =~ ^[a-z][a-z0-9]*$ ]] || { echo "FATAL: bad slug: $PROMOTE_SLUG"; exit 2; }
  [[ "$VER" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[a-z0-9]+)?$ ]] || { echo "FATAL: bad version: $VER"; exit 2; }
  if [ "$SET_LATEST" = true ] && [[ "$VER" = *-* ]]; then
    echo "FATAL: $VER is a rehearsal version; it cannot become the latest release"; exit 2
  fi
  ISO_NAME="kleinia-$VER-$PROMOTE_SLUG-$ARCH.iso"
  BASE_URL="${R2_PUBLIC_BASE_URL:-https://dl.kleinia.io}"
  PUB="$PUB_REG/$IMG"
  r2_env

  ts "--- locate r$PROMOTE_RUN in the local archive ---"
  SUMS="$ISO_LOCAL_DIR/SHA256SUMS-$PROMOTE_RUN"; ASC="$SUMS.asc"
  META="$ISO_LOCAL_DIR/META-$PROMOTE_RUN.json"
  [ -f "$SUMS" ] && [ -f "$ASC" ] || { echo "FATAL: archived checksums/signature missing for r$PROMOTE_RUN"; exit 2; }
  ISO="$ISO_LOCAL_DIR/$(sums_iso "$SUMS")"
  [ -f "$ISO" ] || { echo "FATAL: no ISO for run $PROMOTE_RUN in $ISO_LOCAL_DIR"; exit 2; }
  [ -f "$META" ] || { echo "FATAL: $META missing: this ISO predates image tracking, build a new candidate"; exit 2; }
  # keep the source set until someone removes the pin
  $S touch "$ISO_LOCAL_DIR/PIN-$PROMOTE_RUN"

  ts "--- verify the archive ---"
  tools_bootstrap
  keys_stage_gpg
  gpg --verify "$ASC" "$SUMS" >/dev/null 2>&1 || { echo "FATAL: archived SHA256SUMS.asc fails GPG verification"; exit 2; }
  HASH=$(sha256sum "$ISO" | awk '{print $1}')
  grep -qxF "$HASH  $(basename "$ISO")" "$SUMS" || { echo "FATAL: recomputed sha256 does not match the archived SHA256SUMS"; exit 2; }
  grep -qxF "$(sha256sum "$META" | awk '{print $1}')  $(basename "$META")" "$SUMS" \
    || { echo "FATAL: $(basename "$META") does not match the archived SHA256SUMS"; exit 2; }
  DIGEST=$(jq -r .digest "$META"); SRC_IMAGE=$(jq -r .image "$META"); PAYLOAD=$(jq -r .payload "$META")
  [[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "FATAL: no usable image digest in $META"; exit 2; }
  # the update address is baked into the image: a candidate built for another
  # one would install systems that never see this release's updates
  [ "$PAYLOAD" = "$PUB:$PROMOTE_SLUG" ] || { echo "FATAL: installed systems would follow $PAYLOAD, not $PUB:$PROMOTE_SLUG"; exit 2; }
  ts "source: $SRC_IMAGE@$DIGEST (commit $(jq -r .commit "$META"))"

  REL=/var/tmp/kleinia-promote-$GITHUB_RUN_ID; rm -rf "$REL"; mkdir -p "$REL"
  DST="r2:$R2_BUCKET/$VER"

  ts "--- check what $VER already has ---"
  # listing errors are fatal: an unreachable bucket must not look empty, and
  # a dropped connection must not look like a missing file
  retry "rclone lsf $R2_BUCKET" 3 runas rclone lsf "r2:$R2_BUCKET" > "$REL/bucket.txt"
  UPLOAD=1
  if grep -qxF "$VER/" "$REL/bucket.txt"; then
    retry "rclone lsf $DST/" 3 runas rclone lsf "$DST/" > "$REL/version.txt"
    retry "rclone cat $DST/SHA256SUMS" 3 runas rclone cat "$DST/SHA256SUMS" > "$REL/SHA256SUMS" 2>/dev/null || true
    retry "rclone cat $DST/SHA256SUMS.asc" 3 runas rclone cat "$DST/SHA256SUMS.asc" > "$REL/SHA256SUMS.asc" 2>/dev/null || true
    if grep -qxF "$HASH  $ISO_NAME" "$REL/SHA256SUMS" && [ -s "$REL/SHA256SUMS.asc" ] \
       && grep -qxF "$ISO_NAME" "$REL/version.txt"; then
      ts "$VER/ already holds this ISO, not uploading again"; UPLOAD=0
    else
      echo "FATAL: $DST exists with other or incomplete content (releases are immutable)."
      echo "       If an earlier run was interrupted and $VER/ is not locked, purge it and re-run."
      exit 2
    fi
  fi

  ts "--- publish the image as $PUB:$VER ---"
  keys_stage_cosign
  PUSER="${KLN_PUBLIC_USER:-${GITHUB_REPOSITORY_OWNER:-kleinia-os}}"; PPASS="${KLN_PUBLIC_PASSWORD:-${GITHUB_TOKEN:-}}"
  [ -n "$PPASS" ] || { echo "FATAL: no credentials for $PUB_REG (GITHUB_TOKEN with packages: write)"; exit 2; }
  # one auth file for both registries, removed with the keys
  AUTH="$KEYS/config.json"
  jq -n --arg h "${PUB_REG%%/*}" --arg a "$(printf '%s:%s' "$PUSER" "$PPASS" | base64 -w0)" '{auths:{($h):{auth:$a}}}' > "$AUTH"
  if [ -n "${KLN_REGISTRY_USER:-}" ] && [ -n "${KLN_REGISTRY_PASSWORD:-}" ]; then
    jq --arg h "${SRC_IMAGE%%/*}" --arg a "$(printf '%s:%s' "$KLN_REGISTRY_USER" "$KLN_REGISTRY_PASSWORD" | base64 -w0)" \
      '.auths += {($h):{auth:$a}}' "$AUTH" > "$AUTH.new" && mv "$AUTH.new" "$AUTH"
  fi
  chmod 600 "$AUTH"
  tls() { [ "${1%%/*}" = ghcr.io ] && echo true || echo false; }
  pub_digest() { # digest behind a published tag, or empty; errors are fatal
    local tags
    if ! tags=$(skopeo list-tags --retry-times 3 --authfile "$AUTH" --tls-verify="$(tls "$PUB")" "docker://$PUB" 2>"$REL/tags.err"); then
      # a package that was never pushed reads as unknown/denied; the push
      # itself then reports a real permission problem
      grep -qiE 'name.unknown|not known|not found|denied' "$REL/tags.err" && return 0
      cat "$REL/tags.err" >&2; return 1
    fi
    jq -e --arg t "$1" '.Tags | index($t) != null' <<<"$tags" >/dev/null || return 0
    skopeo inspect --retry-times 3 --authfile "$AUTH" --tls-verify="$(tls "$PUB")" --format '{{.Digest}}' "docker://$PUB:$1"
  }
  copy_image() { # copy_image <src-ref> <dst-tag>: byte-identical, digest kept
    # containers/image retries a failed upload start on its own, but a
    # connection lost while a blob is being written ends the copy; a rerun
    # skips the blobs that already reached the destination, and the tag is
    # only written by the manifest at the very end
    retry "skopeo copy to $PUB:$2" 3 skopeo copy --authfile "$AUTH" --preserve-digests --retry-times 3 \
      --src-tls-verify="$(tls "$1")" --dest-tls-verify="$(tls "$PUB")" "docker://$1" "docker://$PUB:$2"
  }
  HAVE=$(pub_digest "$VER")
  case "$HAVE" in
    "")        copy_image "$SRC_IMAGE@$DIGEST" "$VER" ;;
    "$DIGEST") ts "$PUB:$VER already holds this image" ;;
    *)         echo "FATAL: $PUB:$VER already exists as $HAVE (releases are immutable)"; exit 2 ;;
  esac
  [ "$(pub_digest "$VER")" = "$DIGEST" ] || { echo "FATAL: $PUB:$VER does not resolve to $DIGEST after the push"; exit 2; }
  COSIGN_OPTS=(); [ "$(tls "$PUB")" = true ] || COSIGN_OPTS=(--allow-insecure-registry)
  COSIGN_PASSWORD="$(cat "$KEYS/cosign.pass")" DOCKER_CONFIG="$KEYS" \
    retry "cosign sign $PUB@$DIGEST" 3 cosign sign "${COSIGN_OPTS[@]}" --key "$KEYS/cosign.key" \
      --signing-config "$TOOLS/signing-config-notlog.json" -y "$PUB@$DIGEST"
  DOCKER_CONFIG="$KEYS" retry "cosign verify $PUB@$DIGEST" 3 \
    cosign verify "${COSIGN_OPTS[@]}" --key "$KEYS/cosign.pub" --insecure-ignore-tlog "$PUB@$DIGEST" >/dev/null
  ts "$PUB:$VER signed and verified ($DIGEST)"

  if [ "$UPLOAD" = 1 ]; then
    ts "--- re-sign under the release name ($ISO_NAME) ---"
    printf '%s  %s\n' "$HASH" "$ISO_NAME" > "$REL/SHA256SUMS"
    gpg --batch --yes --pinentry-mode loopback \
        --passphrase "$(cat "$KEYS/gpg.pass")" \
        --local-user "$GPG_FPR" --armor --detach-sign "$REL/SHA256SUMS"
    ts "--- upload $VER/ (immutable) ---"
    # a 5.8 GB upload prints nothing on its own, and rclone logs its transfer
    # statistics at INFO, below its default NOTICE: the INFO level and a
    # one-line summary every 30 seconds keep the run log alive while it goes.
    # Each 64 MB chunk and the file as a whole are sent again when the proxy
    # drops a connection
    UPFLAGS=(--s3-chunk-size 64M --s3-upload-concurrency 8 --retries 5 --low-level-retries 20 --stats 30s --stats-one-line --log-level INFO
             --header-upload "Cache-Control: public, max-age=31536000, immutable")
    runas rclone copyto "$ISO" "$DST/$ISO_NAME" --immutable \
      "${UPFLAGS[@]}" --header-upload "Content-Type: application/x-iso9660-image"
    runas rclone copyto "$REL/SHA256SUMS"     "$DST/SHA256SUMS"     --immutable "${UPFLAGS[@]}"
    runas rclone copyto "$REL/SHA256SUMS.asc" "$DST/SHA256SUMS.asc" --immutable "${UPFLAGS[@]}"
  fi

  ts "--- verify over HTTPS ($BASE_URL/$VER/) ---"
  # the public edge resets connections now and then, and it does so more
  # often on HTTP/2: every fetch retries, resumes where it stopped and stays
  # on HTTP/1.1; a stall under 100 KB/s for a minute counts as a reset
  fetch() { curl -fsSL --http1.1 --retry 5 --retry-all-errors --retry-delay 5 --speed-limit 100000 --speed-time 60 "$@"; }
  fetch "$BASE_URL/$VER/SHA256SUMS" -o "$REL/remote-SHA256SUMS"
  fetch "$BASE_URL/$VER/SHA256SUMS.asc" -o "$REL/remote-SHA256SUMS.asc"
  gpg --verify "$REL/remote-SHA256SUMS.asc" "$REL/remote-SHA256SUMS" >/dev/null 2>&1 \
    || { echo "FATAL: remote SHA256SUMS.asc fails GPG verification"; exit 2; }
  grep -qxF "$HASH  $ISO_NAME" "$REL/remote-SHA256SUMS" || { echo "FATAL: remote SHA256SUMS content mismatch"; exit 2; }
  # resuming needs a range request, and the edge now and then answers one
  # without ranges: curl then stops with code 33, the partial file goes away
  # and the download starts over
  rc=0; fetch -C - -o "$REL/remote-$ISO_NAME" "$BASE_URL/$VER/$ISO_NAME" || rc=$?
  if [ "$rc" = 33 ]; then rm -f "$REL/remote-$ISO_NAME"; fetch -o "$REL/remote-$ISO_NAME" "$BASE_URL/$VER/$ISO_NAME"; fi
  REMOTE_HASH=$(sha256sum "$REL/remote-$ISO_NAME" | awk '{print $1}')
  [ "$REMOTE_HASH" = "$HASH" ] || { echo "FATAL: public ISO sha256 mismatch (downloaded: $REMOTE_HASH)"; exit 2; }

  ts "--- check anonymous access to $PUB:$VER ---"
  if [ "$(anon_digest "$PUB" "$VER")" = "$DIGEST" ]; then
    ts "anyone can pull $PUB:$VER"
  elif [ "$SET_LATEST" = true ]; then
    echo "FATAL: $PUB:$VER cannot be pulled anonymously; make the package public, then re-run"; exit 2
  else
    echo "::warning::$PUB:$VER cannot be pulled anonymously yet; make the package public before the release"
  fi

  ts "--- prepare releases.json ---"
  if grep -qxF releases.json "$REL/bucket.txt"; then
    retry "rclone cat releases.json" 3 runas rclone cat "r2:$R2_BUCKET/releases.json" > "$REL/releases.json"
  else
    printf '{"latest": null, "releases": []}\n' > "$REL/releases.json"
  fi
  SIZE=$(stat -c %s "$ISO")
  python3 - "$REL/releases.json" "$VER" "$PROMOTE_CODENAME" "$PROMOTE_SLUG" \
      "$PROMOTE_CHANNEL" "$PROMOTE_BASE" "$PUB:$PROMOTE_SLUG" "$ISO_NAME" "$HASH" "$SIZE" \
      > "$REL/releases.new.json" <<'PY'
import datetime, json, sys
(path, ver, codename, slug, channel, base, image, iso, sha, size) = sys.argv[1:11]
doc = json.load(open(path))
old = next((r for r in doc.get("releases", []) if r.get("version") == ver), {})
entry = {
    "version": ver,
    "codename": codename,
    "slug": slug,
    "date": old.get("date") or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d"),
    "channel": channel,
    "base": base,
    "image": image,
    "artifacts": [{
        "arch": "x86_64",
        "kind": "iso",
        "file": f"{ver}/{iso}",
        "size": int(size),
        "sha256": sha,
        "torrent": None,
    }],
    "checksums": f"{ver}/SHA256SUMS",
    "signature": f"{ver}/SHA256SUMS.asc",
}
doc["releases"] = [r for r in doc.get("releases", []) if r.get("version") != ver] + [entry]
doc["latest"] = ver
json.dump(doc, sys.stdout, indent=2)
print()
PY
  jq . "$REL/releases.new.json"
  summary "version=$VER ($ISO_NAME)" "source_run=$PROMOTE_RUN" "sha256=$HASH" \
          "url=$BASE_URL/$VER/$ISO_NAME" "image=$PUB:$VER@$DIGEST"

  if [ "$SET_LATEST" != true ]; then
    ts "REHEARSAL: $PUB:$PROMOTE_SLUG and releases.json left untouched"
    summary "mode=rehearsal (public pointers unchanged)"
    step_ok
    exit 0
  fi

  ts "--- move the public pointers ---"
  copy_image "$PUB@$DIGEST" "$PROMOTE_SLUG"
  [ "$(anon_digest "$PUB" "$PROMOTE_SLUG")" = "$DIGEST" ] || { echo "FATAL: $PUB:$PROMOTE_SLUG does not serve $DIGEST"; exit 2; }
  retry "rclone copyto releases.json" 3 runas rclone copyto "$REL/releases.new.json" "r2:$R2_BUCKET/releases.json" \
    --header-upload "Cache-Control: public, max-age=60"
  summary "mode=release" "updates=$PUB:$PROMOTE_SLUG" "manifest=$BASE_URL/releases.json"
  ts "NEXT (manual, admin): npx wrangler@4 r2 bucket lock add $R2_BUCKET v${VER//./-} $VER/ --retention-indefinite"
  step_ok
  ;;

*) echo "usage: $0 {prepare|artifacts|build|push|sign|iso-build|iso-sign|iso-archive|iso-promote}" >&2; exit 64 ;;
esac
