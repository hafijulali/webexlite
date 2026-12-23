#!/bin/sh

# Read the objects Git will send, even when the checkout has replacement refs.
export GIT_NO_REPLACE_OBJECTS=1

# Keep the release name syntax in sync with "Read release metadata" in CI.
release_version='[0-9]+[.][0-9]+[.][0-9]+(-[0-9A-Za-z.-]+)?'

fail() {
    printf 'pre-push: %s\n' "$*" >&2
    exit 1
}

is_release_tag() {
    printf '%s\n' "$1" | grep -Eq "^v${release_version}$"
}

nearest_release_tag() {
    tip=$1
    set --
    tags=$(git for-each-ref --format='%(refname:strip=2)' refs/tags) || return 1
    while IFS= read -r candidate; do
        if is_release_tag "$candidate"; then
            set -- "$@" "--match=$candidate"
        fi
    done <<EOF
$tags
EOF
    [ "$#" -gt 0 ] || return 1
    git describe --tags --abbrev=0 --candidates="$#" "$@" "$tip" 2>/dev/null
}

while read -r local_ref local_oid remote_ref remote_oid; do
    # Git reports an all-zero local object ID for deletions.
    case "$local_oid" in
        *[!0]*) ;;
        *) continue ;;
    esac

    case "$remote_ref" in
        refs/tags/*)
            tag=${remote_ref#refs/tags/}
            is_release_tag "$tag" ||
                fail "$remote_ref: tags must use vX.Y.Z or vX.Y.Z-prerelease."
            ;;
        refs/heads/next)
            tag=
            ;;
        *) continue ;;
    esac

    commit=$(git rev-parse --verify --end-of-options "$local_oid^{commit}" 2>/dev/null) ||
        fail "$remote_ref does not point to a commit."

    if [ -z "$tag" ]; then
        tag=$(nearest_release_tag "$commit") ||
            fail "next: no reachable release tag at $commit; fetch release tags and relevant history."
    fi

    pubspec=$(git cat-file blob "$commit:pubspec.yaml" 2>/dev/null) ||
        fail "$tag: pubspec.yaml is missing or unreadable at $commit."

    version=$(printf '%s\n' "$pubspec" | awk -v app="$release_version" '
        /^version:/ {
            count++
            value = $0
            sub(/\r$/, "", value)
            if (sub(/^version:[ \t]+/, "", value) != 1) value = ""
            sub(/[ \t]+#.*/, "", value)
            sub(/[ \t]+$/, "", value)
        }
        END {
            if (count != 1 || value !~ ("^" app "(\\+[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?$"))
                exit 1
            print value
        }') || fail "$tag: expected exactly one valid version in pubspec.yaml at $commit."

    expected="v${version%%+*}"
    [ "$tag" = "$expected" ] ||
        fail "$remote_ref: $tag does not match pubspec.yaml version $version at $commit (expected $expected)."
done
