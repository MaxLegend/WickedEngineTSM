# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repository is

A **fork of [Wicked Engine](https://github.com/turanszkij/WickedEngine)** containing only the engine library. Two things follow from that and are easy to get wrong:

- **The git root is this folder** (`WickedEngine/WickedEngine`), not the outer `WickedEngine/` directory. The parent on disk holds upstream's `Editor/`, `Samples/`, `Content/` and `WickedEngine.sln`, but **none of it is tracked here** — the parent has no `.git`.
- **The real consumer is a separate project**: the *SocialistRepublic* city-builder at `E:/Programming/SocialistRepublic/SocialistRepublic` (has its own `CLAUDE.md` plus `CLAUDE_ROADSDF.md`, `CLAUDE_BUILDINGS.md`, `CLAUDE_TERRAIN.md`, `CLAUDE_CITIZENS.md`, …). It **links the prebuilt static lib** at `cmake-build-{debug,release}-visual-studio/WickedEngine_Windows.lib`, so those build-directory names are load-bearing — building elsewhere breaks the game's CMake.

Fork-specific divergence from upstream is marked `// MODIFY` in C++ and `(socrep)` in comments. Preserve those markers when editing nearby code — they are how upstream merges stay traceable.

## Build

CMake root is **this** directory; it produces only the engine lib and the shader compiler (`WickedEngine_Windows`, `offlineshadercompiler`, plus `Jolt`, `LUA`, `Utility`). Configured for Ninja + MSVC via CLion.

```bash
cd cmake-build-release-visual-studio && "E:/Programs/CLion 2026.1.4/bin/ninja/win/x64/ninja.exe" -j4
```

- The user normally builds from the IDE — **don't build unless asked**; summarize the change instead.
- The outer `WickedEngine.sln` / outer `CMakeLists.txt` build upstream's Editor and Samples. Not part of this repo's workflow.
- **There is no automated test suite.** `WICKED_TESTS` builds an interactive sample app, not unit tests. Verification means running the game or the editor.

## Shader pipeline

Everything in `shaders/`. Understanding it requires three pieces together:

1. **`ShaderInterop_*.h` are compiled twice** — once as C++, once as HLSL. `shaders/ShaderInterop.h` supplies the `__cplusplus` branch (`float3` → `XMFLOAT3`, `CBUFFER` → `struct alignas(16)`) and the HLSL branch (`CBUFFER` → `cbuffer … : register(bN)`). Editing a struct changes both sides at once; keep 16-byte alignment and explicit padding fields.
2. **Engine shaders are registered twice**: an entry in the `SHADERTYPE` enum ([wiEnums.h:109](wiEnums.h:109)) and a `LoadShader(stage, shaders[X], "name.cso")` call inside `LoadShaders()` ([wiRenderer.cpp:852](wiRenderer.cpp:852)), which runs across the job system.
3. **`.cso` name mirrors the `.hlsl` name.** At runtime `LoadShader` ([wiRenderer.cpp:750](wiRenderer.cpp:750)) recompiles from `SHADERSOURCEPATH` whenever the binary is outdated — so shader edits usually need no C++ rebuild. Permutations append `_DEFINE` to the binary filename.

Other essentials:

- `add_custom_command(POST_BUILD …)` in [CMakeLists.txt:229](CMakeLists.txt:229) copies `shaders/` into the build dir. **Never edit `cmake-build-*/shaders/`** — those are copies.
- `offlineshadercompiler` takes `hlsl6`, `spirv`, `hlsl6_xs`, `rebuild`, `shaderdump`. `shaderdump` emits `wiShaderDump.h`; if that file exists, CMake defines `SHADERDUMP_ENABLED` for `wiRenderer.cpp` and shaders load from the embedded dump instead of disk.
- **Constant-buffer slots** are hand-assigned `CBSLOT_*` defines across `ShaderInterop_*.h`. b0/b1 (frame/camera) are reserved by the engine; fork systems already occupy **b5–b12** (water, snow, CDLOD terrain, ocean surface, terrain decal, ore overlay, clouds, terrain editor). Grep the `CBSLOT_` defines before claiming a slot.
- **Push constants: 48 bytes max.** Anything larger goes in a constant buffer.
- Game-owned shaders (`rc3d_*`, `ssrc_*`, `rsiv_*`, `socviz_*`, `roadSDF*`) live here but are loaded by the game through the public `wi::renderer::LoadShader`, not through `SHADERTYPE`.

## Architecture

**Layering:** `wi::Application` → `RenderPath` (`RenderPath2D` / `RenderPath3D` / `RenderPath3D_PathTracing`) → `wi::renderer` (free functions, global state) → `wi::graphics::GraphicsDevice` (DX12 / Vulkan / PS5). Never talk to a graphics API directly; go through `GraphicsDevice`.

**ECS:** `wi::ecs::ComponentManager` instances registered into `Scene`'s component library ([wiScene.h:24](wiScene.h:24)), each with a serialization version number — bump it when changing a component's serialized layout. Normal renderable entities need `TransformComponent` + `MeshComponent` + `ObjectComponent`.

**Bindless everywhere.** Resources are referenced by descriptor index (`device->GetDescriptorIndex(&res, SubresourceType::SRV)`), passed through CBs/push constants, and dereferenced in HLSL as `bindless_textures[idx]`, `bindless_textures3D[idx]`, … (see `shaders/globals.hlsli`). `-1` means "none" and is the standard disabled sentinel.

**Frame flow (`RenderPath3D`):** `PreUpdate` → `Update` (scene update, `UpdateVisibility` culling) → `Render()` (many command lists recorded in parallel via `wi::jobsystem`: shadow atlas, async-compute prepare, Z-prepass, visibility surface/shade, opaque, transparent) → `Compose`.

### The fork's extension pattern — read this before adding a system

The engine holds no game code. Game-owned systems are injected as `std::function` callbacks, in two families:

- **Per-render-path members** — public `std::function<void(CommandList)>` fields on `RenderPath3D` ([wiRenderPath3D.h:345-377](wiRenderPath3D.h:345)): water, snow, clouds, ocean, CDLOD terrain (prepare / prepass / render / shadow), terrain decals, ore overlay, citizens, wires, viz overlay. The game assigns them after constructing the path.
- **Renderer globals** — `wi::renderer::Set*Callback` ([wiRenderer.h:118-200](wiRenderer.h:118)): custom terrain GPU, CDLOD shadow + shadow-prepare, RSIV, RC3D, screen-space RC. Invoked by `RenderPath3D` through `Process*Update`.

Two rules govern *where* a hook may fire:

- **`*PrepareCallback` hooks run before `RenderPassBegin`** — buffer uploads inside a render pass are illegal. That is the entire reason the prepare/render pairs are split.
- GI update hooks (`ProcessRSIVUpdate`, `ProcessRC3DUpdate`) run in the **async-prepare command list**, at the point where upstream's DDGI would run: after the acceleration-structure update, before opaque shading.

**Publishing data to shaders:** a params struct (`RSIVParams`, `RC3DParams`) carries bindless descriptor indices from the game; the scene update copies it into `ShaderScene` ([wiScene.cpp:1011](wiScene.cpp:1011), struct in `shaders/ShaderInterop_Renderer.h`) every frame, so object / terrain / water / transparent shaders all sample it uniformly from `shadingHF.hlsli`. Intensity `0` or texture index `-1` is how the shader branch gets disabled.

**CDLOD terrain is invisible to the standard pipeline.** It is drawn fully custom, without an `ObjectComponent`, so `RenderMeshes` and the primitiveID visibility system never see it. Hence the extra machinery: `cdlodTerrainPrepassCallback` writes depth into `depthBuffer_Main` during the Z-prepass so AO/SSGI/SSR/VXGI see it, and `terrainDepthSnapshot` ([wiRenderPath3D.h:134](wiRenderPath3D.h:134)) copies that depth for the compute-queue visibility pipeline. Anything else drawn this way needs the same treatment.

**No primitiveID also means no visibility NORMAL.** `visibility_surfaceCS` writes `visibilityResources.texture_normals` only for binned (primitiveID != 0) pixels, so any screen-space pass that reads `texture_normal` gets stale garbage on terrain / road-deck pixels. `screenspaceshadowCS` does — its `NdotL` gate would then reject every ray and leave the shadow mask at 0 (= fully shadowed), turning any consumer of the mask pitch black. It now rebuilds a geometric normal from depth for those pixels and defaults their unraytraced light slots to "lit". This is the enabling fix for contact shadows on terrain (`terrainCDLOD_PS`) and roads (`roadSDF_renderPS`, plus `SHADOW_MASK_DEPTH_GATE` in `shadingHF::GetShadowMask` because the road never enters the prepass). Contact-shadow shape (`thickness` / `depthbias` / `strength`) is pushed from `Postprocess_ScreenSpaceShadow`, not hardcoded. Terrain shadow CASTING is gated by `wi::renderer::SetCDLODTerrainShadowsEnabled()` (skips both the prepare hook and the per-cascade draw). Full write-up: the game's `CLAUDE_AO.md` §3.7.

## Code conventions

Also documented at length in `.kilocode/rules/` (`01_instruction.md` plus C++ Core Guidelines, memory-leak patterns, and C++/shader audit checklists).

- Use engine types: `wi::vector`, `wi::unordered_map`, `wi::ecs::Entity`, `wi::primitive::AABB`.
- Vector math via `XMVectorAdd` / `XMVectorSubtract` / `XMVectorMultiply` / `XMVectorScale` / `XMVectorDivide` and friends, not operator overloads.
- Logging is expected in new code, prefixed `[ClassName::MethodName]`: informational calls wrapped in `if (g_debugLoggingEnabled)`, warnings/errors/successes unconditional.
- Comments in English, only where the logic or math is non-obvious.
- When writing a shader, state which pipeline stage it belongs to.
- Call out explicitly if a change requires engine config or preprocessor changes.
- Commit messages follow `# <increment> <short description>` (e.g. `# 20 RSIV Light`).
- Reply to the user in Russian.
