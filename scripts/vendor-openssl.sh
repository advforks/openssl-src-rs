#!/usr/bin/env bash
# Vendor an official OpenSSL release into openssl/, or check that openssl/
# is exactly that release minus the strip rules.
#
#   scripts/vendor-openssl.sh --check            verify the committed tree
#   scripts/vendor-openssl.sh openssl-4.1.2      vendor a new release tag
#
# Strip rules (applied to paths inside the OpenSSL tree):
#   - submodule links (krb5, wycheproof, ...): Cargo would fetch them all
#   - *.pem and *.key: test and demo keys, never built into libcrypto
#   - any path with a component starting with "." (.github, .gitignore, ...)
#   - dev/ and util/mktar.sh: release tooling
# Everything else, including file modes, is the upstream tag unchanged.
#
# Vendoring updates openssl/, openssl-source.env and the "+X.Y.Z" build
# metadata in Cargo.toml, and bumps the crate patch version. Review and
# commit the result yourself.
set -euo pipefail

UPSTREAM=https://github.com/openssl/openssl.git
ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"

die() { echo "error: $*" >&2; exit 1; }

# Build the stripped tree of $1 (a tag) inside a temporary clone and print
# "<clone dir> <commit> <tree> <stripped path count>". --check compares the
# committed HEAD:openssl, so commit before checking.
stripped_tree() {
  local tag=$1 tmp
  tmp=$(mktemp -d)
  # A shallow clone of an annotated tag warns "... is not a commit!"; drop
  # only that line.
  git clone --quiet --depth 1 --branch "$tag" --no-recurse-submodules \
    -c advice.detachedHead=false "$UPSTREAM" "$tmp/src" \
    2> >(grep -v ' is not a commit!$' >&2)
  local commit
  commit=$(git -C "$tmp/src" rev-parse HEAD)
  export GIT_INDEX_FILE="$tmp/index"
  git -C "$tmp/src" read-tree HEAD
  git -C "$tmp/src" ls-files -s | awk -F '\t' '
    {
      split($1, meta, " "); path = $2
      strip = (meta[1] == "160000") || path ~ /\.(pem|key)$/ ||
              path ~ /(^|\/)\./ || path ~ /^dev\// || path == "util/mktar.sh"
      if (strip) print path
    }' > "$tmp/strip.txt"
  if [ -s "$tmp/strip.txt" ]; then
    git -C "$tmp/src" update-index --force-remove --stdin < "$tmp/strip.txt"
  fi
  local tree
  tree=$(git -C "$tmp/src" write-tree)
  unset GIT_INDEX_FILE
  echo "$tmp $commit $tree $(wc -l < "$tmp/strip.txt")"
}

# Copy the objects of tree $2 from the clone in $1 into this repository.
import_tree() {
  git -C "$1/src" rev-list --objects "$2" |
    git -C "$1/src" pack-objects --quiet --stdout |
    git unpack-objects -q
}

if [ "${1:-}" = "--check" ]; then
  # shellcheck disable=SC1091
  . ./openssl-source.env
  read -r tmp commit tree stripped < <(stripped_tree "$OPENSSL_TAG")
  trap 'rm -rf "$tmp"' EXIT
  [ "$commit" = "$OPENSSL_COMMIT" ] ||
    die "$OPENSSL_TAG is now $commit upstream, expected $OPENSSL_COMMIT"
  version=${OPENSSL_TAG#openssl-}
  grep -Eq "^version = \"[0-9]+\.[0-9]+\.[0-9]+\+$version\"" Cargo.toml ||
    die "Cargo.toml version does not end in +$version"
  have=$(git rev-parse HEAD:openssl)
  if [ "$have" != "$tree" ]; then
    echo "openssl/ differs from $OPENSSL_TAG ($commit) minus the strip rules" >&2
    echo "(committed tree $have, expected $tree); first differences," >&2
    echo "A = only committed, D = missing, M = changed content or mode:" >&2
    import_tree "$tmp" "$tree"
    git diff-tree -r --no-renames --name-status "$tree" "$have" | head -50 >&2
    exit 1
  fi
  echo "ok: openssl/ is $OPENSSL_TAG ($commit) with $stripped paths stripped, tree $tree"
  exit 0
fi

tag=${1:-}
[[ "$tag" =~ ^openssl-[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  die "usage: $0 --check | $0 openssl-X.Y.Z (release tags only)"
[ -z "$(git status --porcelain -- openssl Cargo.toml openssl-source.env)" ] ||
  die "openssl/, Cargo.toml or openssl-source.env has uncommitted changes"

read -r tmp commit tree stripped < <(stripped_tree "$tag")
trap 'rm -rf "$tmp"' EXIT

# Copy the stripped tree's objects into this repository and swap openssl/.
import_tree "$tmp" "$tree"
git rm -r -q --cached openssl
rm -rf openssl
git read-tree --prefix=openssl/ -u "$tree"

version=${tag#openssl-}
cat > openssl-source.env <<ENV
# The OpenSSL release vendored in openssl/. scripts/vendor-openssl.sh writes
# this file; its --check mode (run by .github/workflows/source-check.yml)
# proves that openssl/ is exactly this commit minus the strip rules.
OPENSSL_TAG=$tag
OPENSSL_COMMIT=$commit
ENV
# 300.99.P+old -> 300.99.(P+1)+new: openssl-sys still requires ^300.2.0.
current=$(sed -n 's/^version = "\([0-9]*\.[0-9]*\.[0-9]*\)+.*"/\1/p' Cargo.toml)
next=$(echo "$current" | awk -F. '{ printf "%s.%s.%d", $1, $2, $3 + 1 }')
sed -i "s/^version = \"$current+[^\"]*\"/version = \"$next+$version\"/" Cargo.toml
sed -i "s/^# requirement accepts this fork. The sources are OpenSSL .*\$/# requirement accepts this fork. The sources are OpenSSL $version./" Cargo.toml
git add openssl-source.env Cargo.toml

echo "vendored $tag ($commit): $stripped paths stripped, tree $tree"
echo "crate version $next+$version. Review with 'git status', build, then commit."
