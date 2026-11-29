#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

mode=${1:-}
backup=${2:?Specify an absolute path to the encrypted .tar.gpg backup}
case "$mode" in create|upload|resume) ;; *) echo 'Use create, upload or resume.' >&2; exit 1 ;; esac
[[ "$backup" == /*.tar.gpg ]] || { echo 'Use an absolute path ending in .tar.gpg.' >&2; exit 1; }

repo=primord1aal/Ordita-0.1v
scratch=$(mktemp -d /tmp/orbita-owner-signing.XXXXXX)
trap 'rm -f -- "$scratch/orbita-test.jks" "$scratch/passwords" "$scratch/backup.tar"; rmdir -- "$scratch"' EXIT
store=ORBITA_TEST_STORE_PASSWORD
key=ORBITA_TEST_KEY_PASSWORD
keystore=ORBITA_TEST_KEYSTORE_B64

printf 'Backup passphrase (input is hidden): ' >&2
IFS= read -rs passphrase </dev/tty
printf '\n' >&2
[[ ${#passphrase} -ge 16 ]] || { echo 'Use a passphrase of at least 16 characters.' >&2; exit 1; }

if [[ "$mode" == create ]]; then
  [[ ! -e "$backup" && ! -L "$backup" ]] || { echo 'Backup already exists.' >&2; exit 1; }
  printf 'Repeat the backup passphrase: ' >&2
  IFS= read -rs repeat </dev/tty
  printf '\n' >&2
  [[ "$repeat" == "$passphrase" ]] || { echo 'Passphrases differ.' >&2; exit 1; }
  store_password=$(openssl rand -hex 24)
  key_password=$(openssl rand -hex 24)
  ORBITA_TEST_STORE_PASSWORD=$store_password ORBITA_TEST_KEY_PASSWORD=$key_password keytool -genkeypair -noprompt \
    -storetype JKS -keystore "$scratch/orbita-test.jks" -alias orbita-test \
    -keyalg RSA -keysize 3072 -validity 10000 -dname 'CN=Orbita Test' \
    -storepass:env "$store" -keypass:env "$key" >/dev/null 2>&1
  printf '%s\n%s\n' "$store_password" "$key_password" > "$scratch/passwords"
  tar -cf "$scratch/backup.tar" -C "$scratch" orbita-test.jks passwords
  mkdir -p -- "$(dirname -- "$backup")"
  gpg --batch --no-symkey-cache --pinentry-mode loopback --passphrase-fd 3 --cipher-algo AES256 \
    --output "$backup" --symmetric "$scratch/backup.tar" 3<<<"$passphrase"
else
  gpg --batch --no-symkey-cache --pinentry-mode loopback --passphrase-fd 3 \
    --output "$scratch/backup.tar" --decrypt "$backup" 3<<<"$passphrase"
  tar -xOf "$scratch/backup.tar" orbita-test.jks > "$scratch/orbita-test.jks"
  mapfile -t passwords < <(tar -xOf "$scratch/backup.tar" passwords)
  [[ ${#passwords[@]} == 2 && ${passwords[0]} =~ ^[a-f0-9]{48}$ && ${passwords[1]} =~ ^[a-f0-9]{48}$ ]]
  store_password=${passwords[0]}
  key_password=${passwords[1]}
fi

fingerprint=$(ORBITA_TEST_STORE_PASSWORD=$store_password keytool -exportcert \
  -alias orbita-test -storetype JKS -keystore "$scratch/orbita-test.jks" \
  -storepass:env "$store" 2>/dev/null | sha256sum | cut -d ' ' -f 1)
ORBITA_TEST_STORE_PASSWORD=$store_password ORBITA_TEST_KEY_PASSWORD=$key_password keytool -certreq \
  -alias orbita-test -storetype JKS -keystore "$scratch/orbita-test.jks" \
  -storepass:env "$store" -keypass:env "$key" >/dev/null 2>&1

if [[ "$mode" == create ]]; then
  printf 'Encrypted backup: %s\n' "$backup"
else
  printf 'Fine-grained GitHub token for %s (input is hidden): ' "$repo" >&2
  IFS= read -rs GH_TOKEN </dev/tty
  printf '\n' >&2
  [[ "$GH_TOKEN" == github_pat_* ]] || { echo 'A fine-grained token is required.' >&2; exit 1; }
  export GH_TOKEN
  existing=$(gh api --hostname github.com --paginate "repos/$repo/actions/secrets" --jq '.secrets[].name')
  if [[ "$mode" == upload ]] && grep -Eq '^ORBITA_TEST_(KEYSTORE_B64|STORE_PASSWORD|KEY_PASSWORD)$' <<<"$existing"; then
    echo 'A signing secret already exists. Resume only an interrupted upload with the same backup.' >&2
    exit 1
  fi
  for name in "$keystore" "$store" "$key"; do
    if printf '%s\n' "$existing" | grep -Fxq "$name"; then
      printf '%s already exists and was left untouched.\n' "$name"
      continue
    fi
    case "$name" in
      "$keystore") openssl base64 -A -in "$scratch/orbita-test.jks" ;;
      "$store") printf '%s' "$store_password" ;;
      "$key") printf '%s' "$key_password" ;;
    esac | GH_HOST=github.com gh secret set "$name" --repo "$repo" --app actions
  done
  unset GH_TOKEN
fi
printf 'Public certificate SHA-256: %s\n' "$fingerprint"
