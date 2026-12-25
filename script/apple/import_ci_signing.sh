#!/usr/bin/env bash
# Only run on a fresh GitHub-hosted macOS runner, never on a developer's keychain.
set -euo pipefail
umask 077

if [[ "${RUNNER_ENVIRONMENT:-}" != "github-hosted" ]]; then
  echo "import_ci_signing.sh may only run on a GitHub-hosted runner." >&2
  exit 1
fi

missing=()
for var in APPLE_P12_BASE64 APPLE_P12_PASSWORD ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_BASE64; do
  if [[ -z "${!var:-}" ]]; then
    missing+=("$var")
  fi
done
if [[ ${#missing[@]} -gt 0 ]]; then
  echo "Missing required secrets in GitHub Environment 'apple-macos': ${missing[*]}" >&2
  exit 1
fi

TEAM_ID="${APPLE_TEAM_ID:-QT792GAY4C}"
if [[ ! "$ASC_KEY_ID" =~ ^[A-Z0-9]+$ ]]; then
  echo "Invalid ASC_KEY_ID format." >&2
  exit 1
fi

dir="$RUNNER_TEMP/signing"
mkdir -m 700 -p "$dir"
keychain="$dir/ci.keychain-db"
password="$(openssl rand -hex 32)"

security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security list-keychains -d user -s "$keychain"

python3 - "$dir/signing.p12" <<'PY'
import base64, os, sys
raw = base64.b64decode(os.environ["APPLE_P12_BASE64"], validate=False)
with open(sys.argv[1], "wb") as f:
    f.write(raw)
PY

security import "$dir/signing.p12" -k "$keychain" -P "$APPLE_P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/security
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null

identity="$(security find-identity -v -p codesigning "$keychain" \
  | awk -v team="(${TEAM_ID})" 'index($0, "Developer ID Application:") && index($0, team) { print $2; exit }')"
if [[ ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
  echo "Could not find a valid 'Developer ID Application' identity for team (${TEAM_ID}) in the imported keychain." >&2
  exit 1
fi

key_path="$dir/AuthKey_${ASC_KEY_ID}.p8"
python3 - "$key_path" <<'PY'
import base64, os, sys
raw = base64.b64decode(os.environ["ASC_PRIVATE_KEY_BASE64"], validate=False)
with open(sys.argv[1], "wb") as f:
    f.write(raw)
PY
chmod 600 "$key_path"

{
  echo "AUGMA_RELEASE_SIGN_IDENTITY=$identity"
  echo "ASC_PRIVATE_KEY_PATH=$key_path"
} >> "$GITHUB_ENV"
echo "Imported Developer ID Application identity for team (${TEAM_ID})."
