# Building an app with Aura3D

## Start from the template

Copy [template/](../template) to a folder of your own, remove the `.aura3d` entry from its `build.zig.zon`, and let Zig write the one for GitHub:

```sh
zig fetch --save git+https://github.com/Aura3D-Team/aura3d
```

Pick a `.name`; Zig prints the `.fingerprint` that goes with it. Then `zig build run`, with `-Dnaga=<path>` if you have a naga-cli 31.0.1, or else `cargo` builds one the first time. You need Zig 0.17.1 and SDL3.

A lit cube turns in the window. Hold the right mouse button and use WASD to fly, F3 shows where the time goes in the title, F11 covers the display, Esc quits.

| File | |
|---|---|
| [build.zig](../template/build.zig) | takes every module from `aura3d`, so that all parts share one zender |
| [src/main.zig](../template/src/main.zig) | the app: a type with `init`, `update`, `render` and `deinit` |
| [src/lit.wgsl](../template/src/lit.wgsl) | its shader |

Leave it running and change a number in `lit.wgsl`: in debug builds the window shows it within a second. A mistake is printed, and the old shader stays.

## How a frame goes

The host calls `update` once a frame, for input and movement, then `render`, to record passes that draw into the window's image. `context` brings the rest:

| `context.` | |
|---|---|
| `gpu` | creates resources, uploads data |
| `input` | keys and mouse: `isDown`, `wasPressed` |
| `dt`, `time` | in seconds |
| `size`, `aspect()` | of the window, in pixels |
| `loader` | reads and decodes files off the frame |

To draw a mesh: `Mesh.upload` puts it on the GPU, a pipeline says how its triangles become pixels, and in a pass you set the pipeline and the bind groups and call `draw`. Shaders fetch vertices from storage buffers by index; `// #include "mesh.wgsl"` brings `meshPosition` and its siblings.

## What to know

- **Conventions:** right-handed, Y up, the camera looks down -Z, matrices are column-major. Depth is reversed: 1 is near, 0 is far, and passes clear to 0.
- **Uniforms:** `gpu.upload` copies a value into memory of this frame and gives its offset. Declare the binding `.dynamic`, make the bind group once, and pass the offset each time.
- **Structs shared with WGSL** are `extern struct`s. A `vec3f` starts at a multiple of 16 bytes there, so prefer `[4]f32`.
- **Colors are linear.** The window encodes them.
- **`init` returns by value.** What others point to, such as an interface or a sound device, belongs on the heap: see `examples/sandbox`.
- **Destroying** an object is safe at any time; the GPU finishes with it first.

## Which backend

`-Dgpu=vulkan` (default) or `-Dgpu=wgpu`. The same code and shaders run on both, and every example does. Vulkan 1.3 is the least, and has what WebGPU lacks: mesh shaders, ray queries, a table of all textures, GPU-written draw counts. Ask with `gpu.supports(.ray_queries)`; using one on wgpu is a compile error unless you branch at compile time.

For another GPU layer, write a backend for zender ([how](https://github.com/Aura3D-Team/zender/blob/main/docs/LAYOUT.md#writing-a-backend)) and name it in your main file. The host then draws with it:

```zig
pub const aura3d_backend = @import("MyBackend.zig");
```

## Next steps

| For | Look at |
|---|---|
| Materials, lights, glTF models | `examples/pbr`, and `examples/common` to copy from |
| Shadows, bloom and tone mapping | `examples/shadows`, `examples/hdr` |
| Smooth edges | `examples/meshes` |
| Loading without stopping the frame | `src/AssetLoader.zig` |
| Lines and boxes in the world, to debug | `src/DebugDraw.zig` |
| Text, buttons, menus | the next section, `examples/ui` and zui's README |
| Sound | zound's README, and `examples/sandbox` for all of it together |
| GPU work of your own | zender's README |

Techniques are examples on purpose: copy one and change it. Neither zender nor the framework decides how your app looks.

## An interface

[zui](https://github.com/Aura3D-Team/zui) makes it, and two files of the examples connect it: they are yours to copy and change.

1. Copy `Interface.zig`, `Painter.zig` and `painter.wgsl` from `examples/common` to your `src`.
2. Run `zig fetch --save git+https://github.com/Aura3D-Team/zui`, and in `build.zig` the module `zui` to the imports and `src/painter.wgsl` to the shaders.
3. Make one with `Interface.create` in `init`, call its `update` in yours, and its `draw` in the last pass over the window's image. The top of `Interface.zig` shows how.

## In a browser

```sh
zig build run -Dtarget=wasm32-emscripten -Doptimize=small
```

The same app as a page: `zig-out/web/app.html`, with a `.js` and a `.wasm` next to it. You need the [Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html), tested with 6.0.13, with `$EMSDK` set as its setup does. It downloads SDL3 and its WebGPU library the first time. Where the SDK belongs to another user, as in a container, also set `EM_CACHE` to a folder of yours, such as `~/.cache/emscripten`. `run` serves the page and opens a browser. On a machine without one, `zig build run ... -- --no_browser` only serves it.

- **WebGPU** has to be on in the browser, and the address has to be `https` or `localhost`. Firefox on Linux wants `dom.webgpu.enabled` in `about:config`. A page without WebGPU says so.
- **Nothing can wait for the GPU.** `gpu.readBuffer` and `readTexture` are compile errors: use `startReadBuffer`, and `finishRead` in a later frame.
- **`host.run` never returns**, and what comes after it in `main` does not run.
- **Files** are not there: put them in the app with `@embedFile`.
- **One thread.** `loader` and `jobs` work, one after the other, so a large file stops the frame while it is decoded.
- **No GPU times** in the title, and mistakes in the use of WebGPU come out in the console, not as errors.

## Shipping

`-Doptimize=ReleaseFast` for speed, `ReleaseSafe` to keep the checks. Assets go in with `@embedFile`, or are read by the app. The libraries build for Windows and Android too, but windows open only on Linux and in the browser so far: the host needs an SDL3 for the target.
