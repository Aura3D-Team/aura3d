# Versions

The six packages follow [semantic versioning](https://semver.org), and before 1.0 a new minor version may break things. The version is in each `build.zig.zon`, in the code as `zender.version`, and as a git tag: `v0.1.0`.

## Which version a package uses

Each `build.zig.zon` names one commit of what it uses, and the hash of its files. So a push to zvkpu changes nothing in aura3d until aura3d takes it:

```sh
tools/versions.sh github zvkpu main     # whoever uses zvkpu takes what main is now. A tag works too
```

The script changes every manifest in the folders side by side:

```
aura3d/  zender/  zui/  zvkpu/  zound/  zlinter/
```

Only aura3d uses the others: zvkpu, zender, zui and zound name nothing but zlinter.

## Changing two packages at once

A local copy takes the place of the one from GitHub for one build, and nothing is written:

```sh
zig build --fork=../zvkpu
```

`tools/versions.sh local` writes the folders into the manifests instead. Do not push that: Zig refuses a downloaded package that reaches outside itself with a `../`.

## Pushing and releasing

Whoever is used goes first, since its commit has to be on GitHub before another manifest can name it. To push a change through all:

1. Push `zlinter`, then `tools/versions.sh github zlinter main`.
2. Push `zvkpu`, `zender`, `zui` and `zound`, in any order, then run the script for each of the four.
3. Push `aura3d`.

Start at the package that changed. A release is the same with tags: raise `.version` in `build.zig.zon`, bring `CHANGELOG.md` up to date, commit, tag, push, and give the script the tag instead of `main`.

Pushing a tag such as `v0.1.0` to zlinter, zvkpu, zender, zui or zound also publishes a GitHub release, described by the `## [0.1.0]` part of `CHANGELOG.md`. It fails when `build.zig.zon` names another version or the changelog has no such part. It does not run the tests: wait for a green CI on the commit before tagging it.

## CI

`.github/workflows/zig.yml` checks all six: the standard, tests on Linux and Windows, the build on macOS, cross-compiling, the GPU tests on a CPU driver. The other repositories call it from their `ci.yml`, with the versions their manifests name. `zig-nightly.yml` checks each against the latest `main` of the others. The organization needs two secrets, listed at the top of `zig.yml`.
