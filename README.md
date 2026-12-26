# Aura3D

A framework for 3D apps and games in Zig, on Vulkan and WebGPU, on the desktop and in the browser. It has what every such app needs, and leaves the look to you: materials, lights, shadows and post-processing are examples to copy and change, not a renderer to fight.

![Four examples: materials, shadows, bloom, and an interface](docs/examples.png)

- **Scenes:** meshes, OBJ and glTF 2.0 with skins and animations, images, cameras, culling, debug lines.
- **App host:** window, input, frame loop, resizing, fullscreen, frame times, shaders that reload when saved.
- **Loading** in the background, and loops split over the cores.
- **Math:** vectors, matrices, quaternions and bounds, on SIMD vectors.

## The parts

Each is a package of its own, and useful without the others.

| | |
|---|---|
| **aura3d** | the framework and its examples |
| [zender](https://github.com/Aura3D-Team/zender) | one interface to draw and compute, over any GPU layer |
| [zvkpu](https://github.com/Aura3D-Team/zvkpu) | a thin layer over Vulkan, and one over WebGPU |
| [zui](https://github.com/Aura3D-Team/zui) | widgets, for any window library and renderer |
| [zound](https://github.com/Aura3D-Team/zound) | sound, also in 3D |

```
your app ─> aura3d ─> zender
   │           └────> zvkpu ─> Vulkan, WebGPU
   ├──────> zui
   └──────> zound ─> SDL3
```

## Start

Copy [template/](template) and follow the [guide](docs/GUIDE.md): from there to a window with a lit cube is one `zig build run`. Or look at the examples first:

```sh
zig build run-sandbox          # a scene, an interface and 3D sound together
zig build run-pbr -- model.glb # any glTF model, animated
```

| `zig build run-...` | |
|---|---|
| `triangle` | the least that draws |
| `meshes` | a camera, depth, and smooth edges with MSAA |
| `pbr` | metallic-roughness materials and lights; glTF models |
| `shadows` | cascaded shadow maps with soft edges |
| `hdr` | bloom, exposure and four tone mappers |
| `ui` | every widget, in a window that draws its own frame |
| `sandbox` | everything together |
| `bench` | frame rates for up to 8000 quads and 5000 lit objects, as a JSON report |

For the browser, add `-Dtarget=wasm32-emscripten`: see [the guide](docs/GUIDE.md#in-a-browser).

In each, F3 shows the frame times in the window's title, F11 covers the display, and Esc quits.

## Build

Needs Zig 0.17.1, and SDL3 (found through pkg-config). The build downloads the other packages; [docs/RELEASING.md](docs/RELEASING.md) says how to use a local copy of one instead. Shaders for Vulkan need naga: see [zender](https://github.com/Aura3D-Team/zender#build).

| Command | |
|---|---|
| `zig build` | builds every example |
| `zig build test` | unit tests |
| `zig build test-leaks` | the tests again, with each allocation failing in turn: nothing may leak or crash |
| `zig build test-gpu` | draws and computes on Vulkan and WebGPU, with each feature, and checks what comes out |
| `zig build fuzz -- 30 <files>` | loads damaged copies of models, images and sounds for 30 seconds: nothing may crash or leak |
| `zig build bench` | times the work on the CPU: math, loading, jobs, an interface, sound |
| `zig build docs` | API documentation, in `zig-out/docs` |
| `zig build lint` | check the code against the standard. `-- --fix` formats it |
| `-Dgpu=vulkan` or `-Dgpu=wgpu` | what the examples draw with |
| `-Dwindow=sdl3` or `-Dwindow=none` | without a window only the libraries build. The default when cross-compiling |
| `-Dnaga=<path>` | a naga-cli of your own, instead of a build by `cargo` |
| `-Dtarget=...`, `-Dandroid_ndk=<path>` | cross-compiles for Windows and Android, and checks the code for macOS, whose programs link only on a Mac. Windows open on Linux and the web only so far |
| `-Dtarget=wasm32-emscripten` | makes pages in `zig-out/web`. Needs the Emscripten SDK, and `$EMSDK` set |
| `AURA3D_FRAMES=<n>` | an example ends after n frames |

## More

- [docs/GUIDE.md](docs/GUIDE.md): building an app
- [docs/LAYOUT.md](docs/LAYOUT.md): how the code is organized, and the rules it follows
- [docs/RELEASING.md](docs/RELEASING.md): versions of the packages
- [CHANGELOG.md](CHANGELOG.md)
- [PROJECT_STANDARDS.md](https://github.com/Aura3D-Team/zlinter/blob/main/PROJECT_STANDARDS.md): conventions of the code, in zlinter

Licensed under [Apache-2.0](LICENSE).
