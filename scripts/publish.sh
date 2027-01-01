#!/usr/bin/bash
# Signs everything the matrix produced, folds it into the database and syncs the
# release. Single job on purpose: the database and the release are not shardable.
set -euo pipefail

: "${REPO:?}" "${TAG:?}" "${GPG_PRIVATE_KEY:?}"
GPG_PASSPHRASE=${GPG_PASSPHRASE:-}
read -ra stale <<<"${STALE:-}"

shopt -s nullglob
install -dm755 out
cd out
pkgs=(*.pkg.tar.zst)
((${#pkgs[@]} + ${#stale[@]})) || { printf 'nothing to publish\n'; exit 0; }

retry() {
	local delay
	for delay in 5 10 20; do
		"$@" && return
		sleep "$delay"
	done
	"$@"
}

# Puts the uploaded $1.new in place of $1. GitHub cannot overwrite an asset, so
# $1 is missing between the two requests. Safe to repeat after a failure.
swap() {
	local assets old new
	assets=$(gh release view "$TAG" --json assets -q '.assets[] | "\(.name) \(.apiUrl)"') || return
	old=$(awk -v n="$1" '$1 == n { print $2 }' <<<"$assets")
	new=$(awk -v n="$1.new" '$1 == n { print $2 }' <<<"$assets")
	[[ -n $new ]] || return 0
	[[ -z $old ]] || gh api --silent -X DELETE "$old" || return
	gh api --silent -X PATCH "$new" -f name="$1"
}

# Whatever the database does not list is deleted from the release below, so a
# release that already has packages must yield its database before it is touched.
gh release view "$TAG" >/dev/null 2>&1 ||
	gh release create "$TAG" --title "$REPO ($TAG)" --notes 'pacman repository, updated by CI.'
published=$(gh release view "$TAG" --json assets -q '[.assets[].name | select(endswith(".pkg.tar.zst"))] | length')
if ((published)); then
	# An earlier run may have stopped inside swap; its .new is then the only copy.
	orphans=$(gh release view "$TAG" --json assets -q '[.assets[] | select(.state == "uploaded") | .name] as $names |
		$names[] | select(endswith(".new")) | rtrimstr(".new") | select(IN($names[]) | not)')
	for f in $orphans; do retry swap "$f"; done
	gh release download "$TAG" --pattern "$REPO.db" --pattern "$REPO.files" --pattern "$REPO.nvchecker.json"
	for f in "$REPO.db" "$REPO.files"; do
		[[ -f $f ]] || { printf '::error::%s is missing from the release\n' "$f"; exit 1; }
	done
fi

export GNUPGHOME=/tmp/gnupg
install -dm700 "$GNUPGHOME"
printf '%s' "$GPG_PRIVATE_KEY" | gpg --batch --quiet --import
keyid=$(gpg --list-secret-keys --with-colons | awk -F: '/^sec:/{print $5; exit}')
[[ -n $keyid ]] || { printf '::error::no secret key in GPG_PRIVATE_KEY\n'; exit 1; }

sign() {
	printf '%s' "$GPG_PASSPHRASE" |
		gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 \
			--local-user "$keyid" --detach-sign --no-armor "$1"
}

# repo-add insists on a database archive extension; the release carries the
# names pacman fetches.
db=$REPO.db.tar.zst
files=$REPO.files.tar.zst
if [[ -f $REPO.db ]]; then mv "$REPO.db" "$db"; fi
if [[ -f $REPO.files ]]; then mv "$REPO.files" "$files"; fi

# repo-add never removes, so a split package a rebuild stops producing (a
# -debug after !debug) lingers; clear rebuilt pkgbases before re-adding them,
# and drop pkgbases deleted from packages/ outright.
mapfile -t built < <(for f in "${pkgs[@]}"; do bsdtar -xOf "$f" .PKGINFO; done | awk '$1 == "pkgbase" { print $3 }' | sort -u)
bases=("${built[@]}" "${stale[@]}")
old=()
[[ -f $db ]] && mapfile -t old < <(bsdtar -xOf "$db" '*/desc' |
	awk -v b=" ${bases[*]} " '/^%NAME%$/ { getline; n = $0 } /^%BASE%$/ { getline; if (index(b, " " $0 " ")) print n }')
((${#old[@]} == 0)) || repo-remove -q "$db" "${old[@]}"

for f in "${pkgs[@]}"; do sign "$f"; done
repo-add -q --include-sigs "$db" "${pkgs[@]}"
sign "$db"
sign "$files"
mv -f "$db.sig" "$REPO.db.sig"
mv -f "$files.sig" "$REPO.files.sig"
mv -f "$db" "$REPO.db"
mv -f "$files" "$REPO.files"

# Record what was published, so the next plan only rebuilds on newer upstream.
ver=$REPO.nvchecker.json
mapfile -t take < <(jq -r --arg b " ${built[*]} " \
	'.[] | .pkgbase as $p | select(.ver != "" and ($b | contains(" " + $p + " "))) | "\($p)=\(.ver)"' <<<"${PACKAGES:-[]}")
if ((${#take[@]})); then
	printf '[__config__]\noldver = "%s"\nnewver = "%s"\n' "$PWD/$ver" "$PWD/new.json" >nvtake.toml
	nvtake -c nvtake.toml "${take[@]}"
fi

meta=("$REPO.files" "$REPO.files.sig" "$REPO.db" "$REPO.db.sig")
[[ ! -f $ver ]] || meta+=("$ver")

# Upload everything under a temporary name first, so that a failed upload leaves
# the published files alone. Packages are swapped in before the database that
# lists them, and the version record last, so an unfinished run is built again.
assets=("${pkgs[@]}" "${pkgs[@]/%/.sig}" "${meta[@]}")
for f in "${assets[@]}"; do ln "$f" "$f.new"; done
retry gh release upload "$TAG" --clobber "${assets[@]/%/.new}"
for f in "${assets[@]}"; do retry swap "$f"; done

# The database is the only record of what the repository still offers; anything
# else on the release is a superseded build.
mapfile -t keep < <(bsdtar -xOf "$REPO.db" '*/desc' |
	awk '/^%FILENAME%$/ { getline; print; print $0 ".sig" }')
keep+=("${meta[@]}")
gh release view "$TAG" --json assets -q '.assets[].name' | while read -r asset; do
	[[ " ${keep[*]} " == *" $asset "* ]] || gh release delete-asset "$TAG" "$asset" --yes
done
