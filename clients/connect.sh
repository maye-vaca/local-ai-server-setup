#!/bin/sh
set -eu
cd "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
expected=''
trust=false
check=false
while [ "$#" -gt 0 ]; do
    case "$1" in
        --fingerprint) [ "$#" -ge 2 ] || { echo 'Missing fingerprint' >&2; exit 1; }; expected="$2"; shift 2 ;;
        --trust-certificate) trust=true; shift ;;
        --check-only) check=true; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done
for tool in openssl curl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "Install your OS-provided $tool first." >&2; exit 1; }
done
expected="$(printf '%s' "$expected" | tr -d '[:space:]:-' | tr '[:lower:]' '[:upper:]')"
[ "${#expected}" -eq 64 ] || { echo 'Supply --fingerprint with the SHA256 confirmed directly with the administrator.' >&2; exit 1; }
case "$expected" in *[!0-9A-F]*) echo 'Invalid SHA256 fingerprint' >&2; exit 1 ;; esac
actual="$(openssl x509 -in LocalAI-Root.crt -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr '[:lower:]' '[:upper:]')"
[ "$actual" = "$expected" ] || { echo 'CA fingerprint mismatch; stop and contact the administrator.' >&2; exit 1; }
openssl x509 -in LocalAI-Root.crt -noout -checkend 0 >/dev/null
url="$(cat server-url.txt)"
case "$url" in https://[0-9]*.[0-9]*.[0-9]*.[0-9]*) ;; *) echo 'Invalid HTTPS IPv4 server URL' >&2; exit 1 ;; esac
case "$url" in *[!0-9.htps:/]*) echo 'Unexpected characters in server URL' >&2; exit 1 ;; esac
printf 'Verified local CA SHA256: %s\n' "$actual"
os="$(uname -s)"
if [ "$trust" = true ]; then
    case "$os" in
        Darwin)
            security add-trusted-cert -r trustRoot -k "$HOME/Library/Keychains/login.keychain-db" LocalAI-Root.crt
            ;;
        Linux)
            # OS-owned trust tooling may ask for sudo authorization. Never suppress errors.
            if command -v update-ca-certificates >/dev/null 2>&1; then
                sudo install -m 0644 LocalAI-Root.crt "/usr/local/share/ca-certificates/local-ai-$actual.crt"
                sudo update-ca-certificates
            elif command -v update-ca-trust >/dev/null 2>&1; then
                sudo install -m 0644 LocalAI-Root.crt "/etc/pki/ca-trust/source/anchors/local-ai-$actual.crt"
                sudo update-ca-trust extract
            else
                echo 'No supported OS trust tool found. Import LocalAI-Root.crt through your OS certificate settings.' >&2
                exit 1
            fi
            ;;
        *) echo 'Use Connect.ps1 on Windows; this launcher supports macOS and Linux.' >&2; exit 1 ;;
    esac
fi
# curl uses the OS trust store, not --insecure or a bundled-CA-only success fallback.
health="$(curl --fail --silent --show-error --connect-timeout 5 --max-time 15 "$url/health")"
printf '%s' "$health" | grep -Eq '"status"[[:space:]]*:[[:space:]]*true' || {
    echo 'The server did not report a healthy WebUI endpoint.' >&2; exit 1;
}
if [ "$check" = true ]; then
    echo 'HTTPS connectivity and platform certificate trust passed.'
    exit 0
fi
case "$os" in
    Darwin) open "$url/" ;;
    Linux)
        if command -v xdg-open >/dev/null 2>&1; then
            xdg-open "$url/"
        else
            printf 'No desktop browser launcher found. Open %s/ manually.\n' "$url"
        fi
        ;;
    *) echo 'Unsupported desktop OS' >&2; exit 1 ;;
esac
printf 'Sign in with your own WebUI account at %s/\n' "$url"
