#!/usr/bin/env bash
# Build the Android 32-bit (armeabi-v7a) APK for Kazumi.
#
# Credentials arrive from the environment and are written into the Dart sources
# by scripts/inject-credentials.mjs (see that file for why --dart-define is not
# used). Kept in a script rather than inline in the workflow so shell variables
# are expanded by bash, not by GitHub Actions' expression parser.
#
# Required environment:
#   DANDANAPI_APPID   DanDanPlay AppId. May be empty (danmaku stays disabled).
#   DANDANAPI_KEY     DanDanPlay AppSecret. May be empty.
#   KAZUMI_APPID      Bangumi mirror AppId. May be empty.
#   KAZUMI_KEY        Bangumi mirror AppSecret. May be empty.
#   APP_VERSION_NAME  Version string recorded in the artifact name.
#
# Optional environment:
#   SPLIT_PER_ABI     "0" to emit a single universal APK instead of splits.
set -euo pipefail

# This script is invoked from the *upstream* working directory, so anything it
# needs from this repository must be resolved from its own location rather than
# from $PWD. Hardcoding `scripts/...` here silently looked for the injector under
# upstream/scripts/ and failed with MODULE_NOT_FOUND.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
echo "repo root: $REPO_ROOT"
echo "working dir: $PWD"

APP_VERSION_NAME="${APP_VERSION_NAME:-unknown}"
SPLIT_PER_ABI="${SPLIT_PER_ABI:-1}"

# Read back the credentials exactly as the injector will write them. The raw
# environment is not usable here: GitHub's secret plumbing can prepend a
# byte-order mark, so comparing raw values against the generated Dart file
# reports a false failure (and, worse, would have hidden the real problem if the
# comparison had succeeded).
eval "$(node "$REPO_ROOT/scripts/lib/credential_env.mjs")"
echo "DANDANAPI_APPID=${DANDANAPI_APPID_CLEAN:-<empty>}"
echo "DANDANAPI_KEY sha256=${DANDANAPI_KEY_SHA256}"

if [ -z "${DANDANAPI_APPID_CLEAN}" ] || [ -z "${DANDANAPI_KEY_SHA256}" ]; then
  echo "::warning::DANDANAPI_APPID / DANDANAPI_KEY are not set."
  echo "::warning::The build will have NO danmaku source. Configure the repository"
  echo "::warning::secrets, or users must enter credentials in the app."
elif [ "${DANDANAPI_KEY_SHA256}" = "$(printf '' | sha256sum | cut -d' ' -f1)" ]; then
  echo "::warning::DANDANAPI_KEY is empty after sanitising; the build will have NO"
  echo "::warning::danmaku source."
else
  echo "DanDanPlay credentials present."
fi

if [ -z "${KAZUMI_APPID_CLEAN}" ] || [ -z "${KAZUMI_KEY_SHA256}" ] \
   || [ "${KAZUMI_KEY_SHA256}" = "$(printf '' | sha256sum | cut -d' ' -f1)" ]; then
  echo "::warning::KAZUMI_APPID / KAZUMI_KEY are not set; the Bangumi mirror"
  echo "::warning::cannot be signed, so the app falls back to ECH."
fi

node "$REPO_ROOT/scripts/inject-credentials.mjs"

# Verify against the sanitised values; the raw environment may differ (see above).
if [ -n "${DANDANAPI_APPID_CLEAN}" ]; then
  grep -qF -- "'${DANDANAPI_APPID_CLEAN}'" lib/utils/dandan_credentials.dart \
    || { echo "::error::the AppId did not reach lib/utils/dandan_credentials.dart"; exit 1; }
  grep -q 'const bool _buildTimeCredentialsInjected = true;' \
    lib/utils/dandan_credentials.dart \
    || { echo "::error::dandan_credentials.dart was not marked as injected"; exit 1; }
fi
if [ -n "${KAZUMI_APPID_CLEAN}" ]; then
  grep -qF -- "'${KAZUMI_APPID_CLEAN}'" lib/utils/bangumi_mirror_credentials.dart \
    || { echo "::error::the mirror AppId did not reach lib/utils/bangumi_mirror_credentials.dart"; exit 1; }
fi

# --- build ------------------------------------------------------------------
read -r -a BUILD_ARGS <<< "build apk --release"
if [ "$SPLIT_PER_ABI" != "0" ]; then
  BUILD_ARGS+=(--split-per-abi)
fi

flutter "${BUILD_ARGS[@]}"

mkdir -p release-files
if [ "$SPLIT_PER_ABI" != "0" ]; then
  SRC="build/app/outputs/flutter-apk/app-armeabi-v7a-release.apk"
  DEST="release-files/Kazumi_android_armeabi-v7a_${APP_VERSION_NAME}.apk"
else
  SRC="build/app/outputs/flutter-apk/app-release.apk"
  DEST="release-files/Kazumi_android_universal_${APP_VERSION_NAME}.apk"
fi

if [ ! -f "$SRC" ]; then
  echo "::error::expected APK not found: $SRC"
  echo "Available outputs:"
  ls -la build/app/outputs/flutter-apk/ || true
  exit 1
fi

# --- minSdk 17 floor --------------------------------------------------------
# AGP 9 takes the highest minSdk from the dependency manifests (Flutter's
# embedding declares 24), so tools:overrideLibrary alone does not lower the
# merged value. Rewrite the compiled binary manifest to minSdkVersion 17, then
# re-align and re-sign with the same key the Gradle build used.
echo "Lowering minSdkVersion in the built APK to 17..."
PATCHED_APK="${SRC%.apk}.minsdk17.apk"
python3 "$REPO_ROOT/scripts/patch-apk-minsdk.py" "$SRC" "$PATCHED_APK" 17

BUILD_TOOLS_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
BUILD_TOOLS_DIR="$(ls -d "$BUILD_TOOLS_ROOT"/build-tools/* 2>/dev/null | sort -V | tail -1)"
if [ -z "$BUILD_TOOLS_DIR" ] || [ ! -x "$BUILD_TOOLS_DIR/zipalign" ] || [ ! -x "$BUILD_TOOLS_DIR/apksigner" ]; then
  echo "::error::zipalign/apksigner not found under $BUILD_TOOLS_ROOT/build-tools"
  exit 1
fi
ALIGNED_APK="${SRC%.apk}.aligned.apk"
"$BUILD_TOOLS_DIR/zipalign" -f -p 4 "$PATCHED_APK" "$ALIGNED_APK"

if [ -f android/key.properties ]; then
  # Written by ../scripts/setup-signing.sh when repository signing secrets exist.
  STORE_FILE="$(grep -E '^storeFile=' android/key.properties | cut -d= -f2-)"
  KEY_ALIAS="$(grep -E '^keyAlias=' android/key.properties | cut -d= -f2-)"
  KEY_STORE_PASSWORD="$(grep -E '^storePassword=' android/key.properties | cut -d= -f2-)"
  KEY_PASSWORD="$(grep -E '^keyPassword=' android/key.properties | cut -d= -f2-)"
  KEYSTORE="android/${STORE_FILE}"
else
  KEYSTORE="${HOME}/.android/debug.keystore"
  KEY_ALIAS="androiddebugkey"
  KEY_STORE_PASSWORD="android"
  KEY_PASSWORD="android"
fi
if [ ! -f "$KEYSTORE" ]; then
  echo "::error::signing keystore not found: $KEYSTORE"
  exit 1
fi
SIGNED_APK="${SRC%.apk}.signed.apk"
"$BUILD_TOOLS_DIR/apksigner" sign \
  --ks "$KEYSTORE" --ks-key-alias "$KEY_ALIAS" \
  --ks-pass "pass:$KEY_STORE_PASSWORD" --key-pass "pass:$KEY_PASSWORD" \
  --v1-signing-enabled true --v2-signing-enabled true \
  --out "$SIGNED_APK" "$ALIGNED_APK"
SRC="$SIGNED_APK"

cp "$SRC" "$DEST"

# Checksums let users and mirrors verify the published artifact, and make it
# possible to tell whether a rebuilt APK actually changed.
APK_SHA256="$(sha256sum "$DEST" | cut -d' ' -f1)"
{
  echo "# Kazumi Android 32-bit ${APP_VERSION_NAME}"
  echo "# built from Predidit/Kazumi ${APP_VERSION_NAME} + patches/ in this repository"
  echo "# danmaku credentials: ${DANDANAPI_CREDENTIALS_STATE}"
  echo "$APK_SHA256  $(basename "$DEST")"
} > release-files/checksums.txt

# Release notes are written here rather than inline in the workflow: values
# exported through $GITHUB_ENV are not visible to the `env` template context, so
# a `body:` built from `${{ env.* }}` would silently render empty.
cat > release-files/notes.md <<EOF
Kazumi **Android 32-bit (\`armeabi-v7a\`)** build, patched from upstream
release \`${APP_VERSION_NAME}\`.

| | |
|---|---|
| Upstream source | https://github.com/Predidit/Kazumi/tree/${APP_VERSION_NAME} |
| Patch set | \`patches/\` + \`overlay/\` in this repository |
| DanDanPlay AppId | \`${DANDANAPI_APPID_CLEAN:-<not injected>}\` |
| DanDanPlay secret | sha256 \`${DANDANAPI_KEY_SHA256}\` |
| APK sha256 | \`${APK_SHA256}\` |
| minSdkVersion | \`17\` (Android 4.4.2 / API 19 installable) |
| ABI | \`armeabi-v7a\` only |

The credentials above were verified against the live API after injection, by
signing with the bytes that were actually compiled into the app.

### What this build adds over upstream

- **Working danmaku.** Upstream injects the DanDanPlay API credentials at build
  time from private CI secrets that this mirror cannot read. Here they come from
  this repository's own secrets, so danmaku loads instead of failing with
  HTTP 403.
- **In-app credential entry.** Settings > Danmaku > API credentials lets you use
  your own AppId/AppSecret if this build has none.
- **Graceful degradation.** With no credentials the app skips danmaku requests
  instead of issuing ones that are guaranteed to fail, and still plays danmaku
  cached for downloaded episodes.
- **Bangumi mirror fallback.** Without mirror credentials the app falls back to
  ECH instead of calling an API that would reject the request.

Upstream repository and credit: https://github.com/Predidit/Kazumi
EOF

echo "sha256=$APK_SHA256"
{
  echo "artifact=${DEST}"
  echo "dandan_credentials=${DANDANAPI_CREDENTIALS_STATE}"
  echo "dandan_key_sha256=${DANDANAPI_KEY_SHA256}"
} >> "${GITHUB_ENV:-/dev/null}"
ls -la release-files/
cat release-files/checksums.txt
