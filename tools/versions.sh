#!/bin/sh
# Where the packages get each other from. Run it from anywhere, with the repositories cloned side by side:
#
#   tools/versions.sh github zvkpu main     every manifest that uses zvkpu takes what main is now, or a tag
#   tools/versions.sh local                 the folders next to each other, for a change across several packages
#
# A manifest names one commit and its hash, so a push to zvkpu changes nothing here until this runs again.
#
# The order to push in: docs/RELEASING.md.
set -eu

packages="zlinter zvkpu zui zound zender aura3d"
cd "$(dirname "$0")/../.."

# set_source <package> <fields>: what its entry says, in every manifest that has one. `.lazy` stays.
set_source() {
    for name in $packages; do
        manifest=$name/build.zig.zon
        grep -q "^ *\.$1 = \.{" "$manifest" 2>/dev/null || continue
        lazy=$(grep "^ *\.$1 = \.{" "$manifest" | grep -o ', \.lazy = true' || true)
        sed -i "s|^\( *\.$1 = \.{\).*},\$|\1 $2$lazy },|" "$manifest"
        echo "$manifest: $1 = $2"
    done
}

case ${1:-} in
github)
    [ $# -eq 3 ] || { sed -n '2,7p' "$0"; exit 1; }
    url=https://github.com/Aura3D-Team/$2
    # An annotated tag comes twice, and the commit it points to is the last.
    commit=$(git ls-remote "$url" "refs/heads/$3" "refs/tags/$3" "refs/tags/$3^{}" | tail -n 1 | cut -f 1)
    [ -n "$commit" ] || { echo "$url has no branch or tag $3" >&2; exit 1; }
    source="git+$url?ref=$3#$commit"
    hash=$(zig fetch "$source")
    set_source "$2" ".url = \"$source\", .hash = \"$hash\""
    ;;
local)
    for package in $packages; do set_source "$package" ".path = \"../$package\""; done
    ;;
*)
    sed -n '2,7p' "$0"
    exit 1
    ;;
esac
