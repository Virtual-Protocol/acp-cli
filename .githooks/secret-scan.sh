#!/bin/sh
set -u

root=$(git rev-parse --show-toplevel)
dir="$root/.githooks"
ignore="$root/.gitleaksignore"
mode=${1:---staged}
fail=0

die() {
  echo "secret-scan: $1 (blocked: the scan could not run, so it does not pass)"
  exit 1
}

if ! command -v gitleaks >/dev/null 2>&1; then
  echo "secret-scan: gitleaks is not installed, so changes can't be checked for secrets."
  echo "  install: brew install gitleaks   (Linux: https://github.com/gitleaks/gitleaks/releases)"
  exit 1
fi

case "$mode" in
  --staged)
    files=$(git diff --cached --no-color --name-only --diff-filter=ACMR) || die "git diff failed"
    diff=$(git diff --cached --no-color -U0 --diff-filter=ACMR) || die "git diff failed"
    ;;
  --range)
    base=${2:?usage: secret-scan.sh --range BASE HEAD}
    head=${3:?usage: secret-scan.sh --range BASE HEAD}
    git cat-file -e "${head}^{commit}" 2>/dev/null || die "$head is not a commit"
    empty=$(git hash-object -t tree /dev/null)
    if git cat-file -e "${base}^{commit}" 2>/dev/null; then
      logrange="$base..$head"
      netdiff() { git diff --no-color "$@" "$base...$head"; }
    elif [ "$base" = "$empty" ]; then
      logrange="$head"
      netdiff() { git diff --no-color "$@" "$empty" "$head"; }
    else
      die "$base is neither a commit nor the empty tree"
    fi
    net_files=$(netdiff --name-only --diff-filter=ACMR) || die "git diff failed"
    log_files=$(git log --no-color --format= --name-only --diff-filter=ACMR $logrange) || die "git log failed"
    files=$(printf '%s\n%s\n' "$net_files" "$log_files" | sed '/^$/d' | sort -u)
    net_diff=$(netdiff -U0 --diff-filter=ACMR) || die "git diff failed"
    log_diff=$(git log --no-color --format= -p -U0 --diff-filter=ACMR $logrange) || die "git log failed"
    merges=$(git rev-list --merges $logrange) || die "git rev-list failed"
    merge_diff=""
    for m in $merges; do
      d=$(git show --no-color --remerge-diff --format= -U0 "$m") || die "git show --remerge-diff failed for $m"
      merge_diff="$merge_diff
$d"
    done
    diff=$(printf '%s\n%s\n%s\n' "$log_diff" "$net_diff" "$merge_diff")
    ;;
  --publish)
    pkg=$(mktemp -d)
    trap 'rm -rf "$pkg"' EXIT
    tarball=$(cd "${2:-$PWD}" && npm pack --silent --pack-destination "$pkg" | tail -n 1) || die "npm pack failed"
    tar -xzf "$pkg/$tarball" -C "$pkg" || die "could not unpack $tarball"
    pkgroot="$pkg/package"
    files=$(cd "$pkgroot" && find . -type f | sed 's|^\./||')
    diff=$(cd "$pkgroot" && find . -type f | sed 's|^\./||' | while IFS= read -r f; do
      grep -Iq . "$f" 2>/dev/null || continue
      printf 'diff --git a/%s b/%s\n+++ b/%s\n@@ -0,0 +1 @@\n' "$f" "$f" "$f"
      sed 's/^/+/' "$f"
    done)
    ;;
  *)
    echo "usage: secret-scan.sh [--staged | --range BASE HEAD | --publish [PACKAGE_DIR]]"
    exit 2
    ;;
esac

allowed() {
  [ -f "$ignore" ] && grep -qxF "$1" "$ignore"
}

bad_files=$(printf '%s\n' "$files" | grep -Ei '(^|/)(\.env($|\.)|id_(rsa|dsa|ecdsa|ed25519)($|\.)|[^/]*\.(pem|key|p12|pfx|keystore|jks|ppk)$|[^/]*keypair[^/]*\.json$|id\.json$|UTC--[^/]*$|[^/]*service[-_]?account[^/]*\.json$|credentials\.json$)' | grep -Ev '(^|/)\.env\.(example|sample|template)$' || true)
for f in $bad_files; do
  if ! allowed "$f:secret-file:0"; then
    echo "secret-scan: $f looks like a credential or key file."
    fail=1
  fi
done

case "$mode" in
  --staged) gitleaks git "$root" --pre-commit --staged --config "$root/.gitleaks.toml" --no-banner --redact || fail=1 ;;
  --range)
    gitleaks git "$root" --config "$root/.gitleaks.toml" --no-banner --redact --log-opts="$logrange" || fail=1
    if [ -n "$merges" ]; then
      printf '%s\n' "$merge_diff" | grep '^+' | grep -v '^+++ ' | gitleaks stdin --config "$root/.gitleaks.toml" --no-banner --redact || fail=1
    fi
    ;;
  --publish) gitleaks dir "$pkgroot" --config "$root/.gitleaks.toml" --gitleaks-ignore-path "$ignore" --no-banner --redact || fail=1 ;;
esac

phrases=$(printf '%s\n' "$diff" | awk -v wl="$dir/bip39-english.txt" -v ig="$ignore" '
  BEGIN {
    while ((getline w < wl) > 0) W[w] = 1
    while ((getline l < ig) > 0) if (l ~ /:seed-phrase:0$/) { sub(/:seed-phrase:0$/, "", l); IG[l] = 1 }
  }
  /^diff --git / { hdr = 1; next }
  hdr && /^\+\+\+ / { f = substr($0, 7); next }
  /^@@/ { hdr = 0; match($0, /\+[0-9]+/); ln = substr($0, RSTART + 1, RLENGTH - 1) - 1; next }
  hdr { next }
  /^\+/ {
    ln++
    if (f in IG) next
    n = split(tolower(substr($0, 2)), t, /[^a-z]+/)
    run = 0
    for (i = 1; i <= n; i++) {
      if (t[i] == "") continue
      if (!(t[i] in W)) { run = 0; continue }
      R[++run] = t[i]
      if (run >= 12) {
        split("", U); u = 0
        for (j = run - 11; j <= run; j++) if (!(R[j] in U)) { U[R[j]] = 1; u++ }
        if (u >= 11) { print f ":" ln; break }
      }
    }
  }' | sort -u)
for p in $phrases; do
  echo "secret-scan: $p has 12+ consecutive BIP-39 words (a seed phrase)."
  fail=1
done

if [ "$fail" -ne 0 ]; then
  echo ""
  echo "secret-scan: blocked. Remove the secret. A key or seed phrase that was ever pushed or published is leaked: move funds off it and replace it."
  echo "  Public test keys and mnemonics (Hardhat/Anvil defaults, docs examples) are blocked too: generate keys at test time instead."
  echo "  A genuine false positive goes in .gitleaksignore: the fingerprint gitleaks prints, or <path>:secret-file:0 / <path>:seed-phrase:0."
  exit 1
fi
