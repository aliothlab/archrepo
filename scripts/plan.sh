#!/usr/bin/bash
# Decides which packages are out of date and emits them as a job matrix.
# nvchecker checks upstream; the oldver file on the release records what was
# last published, so whatever nvcmp reports has changed upstream since.
set -euo pipefail

: "${REPO:?}"
FORCE=${FORCE:-false}
ONLY=${ONLY:-}
DB=out/$REPO.db

install -dm755 out
conf=out/nvchecker.toml
{
	printf '[__config__]\noldver = "%s"\nnewver = "%s"\n' \
		"$PWD/out/$REPO.nvchecker.json" "$PWD/out/new.json"
	cat packages/*/.nvchecker.toml
} >"$conf"

nvopts=()
if [[ -n ${GH_TOKEN:-} ]]; then
	# Outside the workspace, so nothing that collects out/ can pick it up.
	keyfile=$(mktemp)
	printf '[keys]\ngithub = "%s"\n' "$GH_TOKEN" >"$keyfile"
	nvopts=(-k "$keyfile")
fi

nvchecker -c "$conf" "${nvopts[@]}" --failures ||
	printf '::warning::some version checks failed; those packages are left as they are\n'

mapfile -t changed < <(nvcmp -c "$conf" -q)
published=()
[[ -f $DB ]] && mapfile -t published < <(bsdtar -xOf "$DB" '*/desc' | awk '/^%BASE%$/ { getline; print }' | sort -u)

entries=()
for dir in packages/*/; do
	pkgbase=${dir%/}
	pkgbase=${pkgbase##*/}
	[[ -z $ONLY || " $ONLY " == *" $pkgbase "* ]] || continue
	if [[ $FORCE != true && " ${published[*]} " == *" $pkgbase "* && " ${changed[*]} " != *" $pkgbase "* ]]; then
		continue
	fi
	ver=$(jq -r --arg n "$pkgbase" '.data[$n].version // ""' out/new.json)
	# Upstream picks this string and it ends up in pkgver; allow pkgver's charset only.
	if [[ -n $ver && ! $ver =~ ^[[:alnum:]._+~]+$ ]]; then
		printf '::warning::%s: rejected upstream version %q\n' "$pkgbase" "$ver"
		continue
	fi
	printf 'build: %s %s\n' "$pkgbase" "$ver"
	entries+=("$(jq -cn --arg b "$pkgbase" --arg v "$ver" '{pkgbase: $b, ver: $v}')")
done

# pkgbases the database still offers but packages/ no longer carries.
stale=()
for b in "${published[@]}"; do
	[[ -d packages/$b ]] || { printf 'drop: %s\n' "$b"; stale+=("$b"); }
done

{
	printf 'packages=[%s]\n' "$(IFS=,; printf '%s' "${entries[*]}")"
	printf 'stale=%s\n' "${stale[*]}"
} >>"${GITHUB_OUTPUT:-/dev/stdout}"
