# Versions

The six packages follow [semantic versioning](https://semver.org), and before 1.0 a new minor version may break things. The version is in each `build.zig.zon`, in the code as `zender.version`, and as a git tag: `v0.1.0`.

## While developing

The packages find each other in folders side by side, so a change in one is there in the next build of all:

```
aura3d/  zender/  zui/  zvkpu/  zound/  zlinter/
```

## Taking versions from GitHub

`tools/versions.sh` changes where every manifest gets a package from:

```sh
tools/versions.sh github zvkpu v0.1.0   # whoever uses zvkpu takes that tag, checked by its hash
tools/versions.sh local                 # back to the folders
```

With versions from GitHub, a local copy still takes their place for one build:

```sh
zig build --fork=../zvkpu
```

Zig cannot log in to GitHub. So long as the repositories are private, versions cannot be downloaded, and the folders are the way.

An app adds the framework with `zig fetch --save git+https://github.com/Aura3D-Team/aura3d#v0.1.0`. That is for a package it does not have yet: over an entry with a `.path` it leaves a broken one behind.

## Releasing

A manifest holds the hash of what it uses, so whoever is used goes first.

1. In each package: raise `.version` in `build.zig.zon`, and move what is new in `CHANGELOG.md` under it.
2. Commit, tag and push `zlinter`, then `tools/versions.sh github` for it.
3. Commit, tag and push `zvkpu`, `zui` and `zound`.
4. `tools/versions.sh github` for these three. Commit, tag and push `zender`.
5. `tools/versions.sh github` for `zender`. Commit, tag and push `aura3d`.
6. `tools/versions.sh local`, and commit that, to go on developing.

## CI

`.github/workflows/zig.yml` checks all six: the standard, tests, cross-compiling, the GPU tests on a CPU driver. The other repositories call it from their `ci.yml`. For that, this repository has to allow it (Settings, Actions, General, Access), and the organization needs three secrets, listed at the top of the file.
