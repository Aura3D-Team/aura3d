#!/bin/sh
# Where the packages next to this one get each other from. Run it from anywhere:
#
#   tools/versions.sh github zvkpu v0.1.0   every manifest that uses zvkpu takes that tag from GitHub
#   tools/versions.sh local                 back to the folders next to each other
#
# Zig checks what it downloads against the hash written here. It cannot log in, so a private repository works only
# through folders. `zig fetch --save` does the same for one new dependency, but breaks an entry that has a `.path`.
#
# To release: docs/RELEASING.md.
set -eu

packages="zlinter zvkpu zui zound zender aura3d"
# %s is the package, then the tag.
url=${AURA3D_URL:-git+https://github.com/Aura3D-Team/%s#%s}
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
    # shellcheck disable=SC2059
    source=$(printf "$url" "$2" "$3")
    set_source "$2" ".url = \"$source\", .hash = \"$(zig fetch "$source")\""
    ;;
local)
    for package in $packages; do set_source "$package" ".path = \"../$package\""; done
    ;;
*)
    sed -n '2,7p' "$0"
    exit 1
    ;;
esac
