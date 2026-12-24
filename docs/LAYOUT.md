# aura3d code organization

Names follow [PROJECT_STANDARDS.md](https://github.com/Aura3D-Team/zlinter/blob/main/PROJECT_STANDARDS.md): `PascalCase.zig` is a type, `snake_case.zig` is a namespace.

## Rules

1. **Techniques are examples.** Materials, lights, shadows and post-processing are not in zender, and not in the framework either: each is an example that builds it on zender, for users to copy and change. What an example needs and zender lacks is added to zender as a general capability.
2. **Over zender, not around it.** Everything here draws through `zender.Gpu(Backend)`, so it runs on every backend. A technique that needs more uses `gpu.native()` in its example, not in the framework.
3. **Examples are small.** `examples/<technique>/main.zig` holds its technique and nothing else. What several share is in `examples/common`, or in the framework when every app needs it.
4. **The backends are here.** zender and zvkpu do not know each other: `src/backend/` connects them, and only translates.
5. **Pieces first, the loop on top.** Camera, meshes and images work in any program. The app host (`host.run`) is one more piece: a plain function that runs an example's `init`, `update`, `render` and `deinit`. An app with its own loop uses `host.Window` and `host.Input` without it.
6. **Math conventions** are zender's, and written down at the top of `src/math.zig`: right-handed, Y up, column-major, reversed depth from 0 to 1.

## Tree

```
build.zig             # the aura3d module, `run-<name>` for each example, and pages for the web (`addPage`)
src/
  root.zig            # public face: re-exports
  math.zig            # vectors, matrices, quaternions, bounds; the conventions
  math/
    vector.zig        # Vec2/3/4 on @Vector, and their functions
    Mat3.zig, Mat4.zig, Quat.zig
    Aabb.zig, Sphere.zig, Plane.zig, Frustum.zig
  Camera.zig          # perspective or orthographic; target, orbit or free look
  Mesh.zig            # streams for vertex pulling, bounds, primitives, upload
  obj.zig             # Wavefront OBJ into a Mesh
  Image.zig           # RGBA8 and HDR pixels: decode (stb_image), make, upload with mips
  DebugDraw.zig       # lines in the world: boxes, spheres, cones, frustums
  jobs.zig            # parallelFor over the cores
  AssetLoader.zig     # work off the frame, results back on the app's thread
  stb.zig             # the stb functions, compiled from c/
  gltf.zig            # glTF 2.0: meshes, materials, textures, nodes, skins, animations
  gltf/
    nodes.zig         # nodes and skins
    animation.zig     # sampling channels into nodes; joint matrices for skins
  shaders/
    mesh.wgsl         # vertex pulling: meshPosition, meshNormal, meshUv, meshColor
    debug_draw.wgsl
  backend.zig         # what zender draws with: re-exports backend/
  backend/
    Vulkan.zig        # over zvkpu
    Wgpu.zig          # over zvkpu.wgpu
    translate.zig     # what both translate alike
  host.zig            # the app host: re-exports host/
  host/
    gpu.zig           # the GPU of this build
    Window.zig        # SDL3 window, events, native handles for zender
    Input.zig         # keys and mouse as of this frame
    Context.zig       # what an example gets: GPU, window, input, timing, loader
    ShaderWatcher.zig # shows edited shaders while the app runs, in debug builds
    run.zig           # the frame loop: resize, minimize, fullscreen, surface loss, times in the title
    FlyCamera.zig     # right mouse to look, WASD to move
    sdl.h             # what is translated of SDL3
    page.html         # the page around an app on the web
examples/
  empty/              # starts the GPU and stops: the workspace builds
  triangle/           # the first triangle, in a window
  meshes/             # cube, sphere and floor through a camera, with depth, a light and MSAA
  pbr/                # metallic-roughness materials and punctual lights; any glTF model, animated and skinned
  shadows/            # cascaded shadow maps with PCF: four cascades, stable fitting, a depth-only pass each
  hdr/                # half-float target, bloom in compute, exposure and four tone mappers
  ui/                 # every widget of zui
  sandbox/            # scene, interface and 3D sound together
  bench/              # frame rates for quads and lit objects, as a JSON report
  common/             # what several examples share
    lit.wgsl, Lit.zig # bindings, vertex stages, material lookup; and the same on the CPU, with the basic shapes
    Batch.zig         # objects in any order, culled, and drawn by mesh and material
    pbr.wgsl, tone_map.wgsl
    pbr.zig           # lights and materials
    GltfScene.zig     # a glTF model on the GPU
    WindowTarget.zig  # a depth buffer or MSAA target that follows the window
    Interface.zig     # a zui interface in the window: events, cursor, clipboard, zoom, window frame
    Painter.zig, painter.wgsl # draws what zui paints
bench/
  main.zig            # `zig build bench`: math, loading, jobs, an interface, sound, in ReleaseFast
tests/
  gpu.zig             # `zig build test-gpu`: every feature on every backend, read back
  fuzz.zig            # `zig build fuzz`: loads damaged files
template/             # a project of its own, to copy and start from: see GUIDE.md
tools/
  versions.sh         # packages from GitHub or from the folders next door: see RELEASING.md
```
