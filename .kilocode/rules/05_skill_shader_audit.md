---
name: shader-code-audit
description: Детальный скилл аудита шейдерного кода для проекта SocialistRepublic на Wicked Engine. Покрывает ShaderInterop заголовки, PushConstants, константные буферы, bindless ресурсы, HLSL шейдеры, alignment/padding, GPU buffer stride, compute dispatch dimensions. Используй при аудите, ревью или написании шейдерного кода.
---

# Shader Code Audit Skill — SocialistRepublic / Wicked Engine

Систематический чеклист аудита шейдерного кода градостроительного симулятора на Wicked Engine.
Покрывает все слои: ShaderInterop заголовки, PushConstants, CBUFFER, bindless ресурсы, HLSL compute/vertex/pixel шейдеры.

---

# When to Use

Use this skill when:

- Reviewing ShaderInterop_*.h headers for C++ ↔ HLSL compatibility
- Auditing PushConstants structures for 48-byte limit compliance
- Reviewing CBUFFER declarations and bind slot assignments
- Writing or reviewing HLSL shaders (.hlsl, .hlsli)
- Debugging GPU layout mismatches, rendering artifacts, or crashes
- Adding new GPU-driven systems (compute shaders, structured buffers)
- Validating bindless resource access patterns
- Checking compute shader dispatch dimensions and thread group sizes

---

# When NOT to Use

Do not use this skill for:

- Pure C++ logic without GPU/shader interaction
- Asset files, textures, configuration files
- Build system files (CMakeLists.txt, vcxproj)
- Non-shader-related debugging

---

# Audit Workflow

При аудите шейдерного кода проходи по разделам последовательно.
Для каждого найденного issue указывай severity:

| Severity | Meaning |
|---|---|
| CRITICAL | GPU crash, device removal, undefined behavior, data corruption |
| HIGH | Incorrect rendering, layout mismatch, resource leak |
| MEDIUM | Performance degradation, suboptimal resource usage |
| LOW | Style violation, missing comment, minor inconsistency |

---

# 1. ShaderInterop Header Architecture

## 1.1 Общая архитектура

Wicked Engine использует единую систему ShaderInterop заголовков, которые подключаются и в C++, и в HLSL:

```
ShaderInterop.h              — Базовый: типы (float4 = XMFLOAT4), макросы CBUFFER/PUSHCONSTANT, bind slots
ShaderInterop_Renderer.h     — Основной: FrameCB, CameraCB, ShaderScene, ShaderMaterial, ShaderGeometry, ShaderMeshInstance
ShaderInterop_Postprocess.h  — PostProcess push constants, Bloom, MSAO, tonemap
ShaderInterop_Weather.h      — AtmosphereParameters, ShaderWeather
ShaderInterop_RoadSDF.h      — RoadSegmentGPU, RoadSDFPushConstants, RoadSDFCB
ShaderInterop_Citizens.h     — CitizenInstanceGPU, PathNodeGPU, CitizensSimPushConstants
ShaderInterop_Water.h        — WaterCell, WaterSimulationPushConstants, WaterRenderParams CB
ShaderInterop_Snow.h         — SnowCell, SnowSimulationPushConstants, SnowMeltToWaterPushConstants
ShaderInterop_Terrain.h      — ShaderTerrain, ShaderTerrainChunk, TerrainVirtualTextureCB
ShaderInterop_DDGI.h         — DDGIPushConstants, DDGIRayData
ShaderInterop_SurfelGI.h     — Surfel, SurfelData, SurfelVarianceData
ShaderInterop_Image.h        — ImageConstants CB
ShaderInterop_Font.h         — FontConstants CB
```

## Что проверять

- Каждый новый ShaderInterop_*.h должен включать `#include "ShaderInterop.h"` первым
- Заголовок должен иметь `#ifndef` / `#define` / `#endif` guard
- Структуры, используемые в CBUFFER, должны иметь `alignas(16)`
- Структуры, используемые как PushConstants, НЕ должны иметь `alignas(16)` — они и так выровнены
- C++-only код оборачивается в `#ifdef __cplusplus`
- HLSL-only код оборачивается в `#ifndef __cplusplus`

## Red Flags

```cpp
// BAD: Нет include guard
// BAD: Нет #include "ShaderInterop.h"
// BAD: PushConstants структура с alignas(16) — избыточно и может дать неверный sizeof
struct alignas(16) MyPushConstants { ... }; // Push constants не нужны в alignas(16)!
// BAD: HLSL-only код без #ifndef __cplusplus
inline float3 compute() { ... } // Эта функция не скомпилируется в C++!
```

## Правильные паттерны

```cpp
// GOOD: PushConstants без alignas
struct RoadSDFPushConstants
{
    uint   resolution;        // 4
    float  resolution_rcp;    // 4
    float2 worldOrigin;       // 8
    float2 worldScale;        // 8
    uint   segmentCount;      // 4
    float  sminK;             // 4
    float  edgeSharpness;     // 4
    float  _pad;              // 4
};
// Total: 48 bytes — ровно лимит!

// GOOD: CBUFFER структура с alignas(16)
struct alignas(16) RoadSDFCB { ... };

// GOOD: HLSL-only хелперы
#ifndef __cplusplus
inline float3 PathNodePos(PathNodeGPU n) { return float3(n.posX, n.posY, n.posZ); }
#endif
```

---

# 2. PushConstants Audit (48 байт лимит!)

## 2.1 Механизм

PushConstants в Wicked Engine реализованы через макрос `PUSHCONSTANT(name, type)`:
- **Vulkan:** `[[vk::push_constant]] type name;` — настоящий push constant блок
- **DX12:** `ConstantBuffer<type> name : register(b999)` — эмуляция через root constant
- **C++:** `#define PUSHCONSTANT(name, type)` — макрос игнорируется, тип используется напрямую

C++ сторона вызывает `device->PushConstants(&data, sizeof(data), cmd)`.

## 2.2 Лимит: 48 байт

**Это критический лимит!** Vulkan гарантирует минимум 128 байт, но Wicked Engine ограничивает до 48 байт для совместимости с DX12 root constants.

## Что проверять

- `sizeof(PushStruct)` ≤ 48 байт — ВСЕГДА!
- Явный padding до 16-байтной границы (HLSL требует 16-байтное выравнивание членов)
- Нет `float4x4` в PushConstants — одна матрица = 64 байта, уже превышение!
- Нет массивов в PushConstants
- Нет `uint64_t` в PushConstants (8 байт, может нарушить packing)
- Каждый член выровнен по своей естественной границе: float2 → 8, float3 → 16, float4 → 16

## Известные PushConstants структуры в проекте

| Структура | Размер | Использование |
|---|---|---|
| `PostProcess` | 48 байт | Большинство постпроцесс-шейдеров |
| `RoadSDFPushConstants` | 48 байт | roadSDF_generateCS.hlsl |
| `CitizensSimPushConstants` | 16 байт | citizens_cS.hlsl |
| `WaterSimulationPushConstants` | 48 байт | waterSimulationCS.hlsl |
| `WaterModificationPushConstants` | 48 байт | waterModificationCS.hlsl |
| `SnowSimulationPushConstants` | 48 байт | snowSimulationCS.hlsl |
| `SnowModificationPushConstants` | 48 байт | snowModificationCS.hlsl |
| `SnowMeltToWaterPushConstants` | 48 байт | snowMeltToWaterCS.hlsl |
| `SkinningPushConstants` | 48 байт | skinningCS.hlsl |
| `ObjectPushConstants` | 16 байт | objectVS.hlsl |
| `DDGIPushConstants` | 16 байт | ddgi_*.hlsl |
| `PushConstantsTonemap` | 48 байт | tonemapCS.hlsl |
| `PaintTexturePushConstants` | 48 байт | paint_textureCS.hlsl |
| `MipgenPushConstants` | 48 байт | generateMIPChain*CS.hlsl |
| `FilterEnvmapPushConstants` | 48 байт | filterEnvMapCS.hlsl |
| `CopyTextureCB` | 32 байт | copytexture2D*.hlsl |
| `LensFlarePush` | 32 байт | lensFlareVS.hlsl |
| `WetmapPush` | 16 байт | wetmap_updateCS.hlsl |
| `DebugObjectPushConstants` | 4 байта | objectVS_debug.hlsl |
| `LightmapPushConstants` | 16 байт | renderlightmapVS.hlsl |
| `VisibilityPushConstants` | 8 байт | visibility_*.hlsl |
| `Bloom` | 32 байт | bloomseparateCS.hlsl |
| `ShadingRateClassification` | 32 байт | shadingRateClassificationCS.hlsl |
| `StencilBitPush` | 16 байт | extractStencilBitPS.hlsl |
| `TerrainVirtualTexturePush` | 48 байт | terrainVirtualTextureUpdateCS.hlsl |
| `VirtualTextureTileAllocatePush` | 32 байт | virtualTextureTileAllocateCS.hlsl |
| `VirtualTextureTileRequestsPush` | 32 байт | virtualTextureTileRequestsCS.hlsl |
| `AerialPerspectiveCapturePushConstants` | 32 байт | aerialPerspectiveCS.hlsl |
| `VolumetricCloudCapturePushConstants` | 48 байт | volumetricCloud_renderCS.hlsl |
| `TrailRendererCB` | CBUFFER | trailPS.hlsl / trailVS.hlsl |

## Red Flags

```cpp
// CRITICAL: Превышение 48 байт
struct MyPushConstants
{
    float4x4 mvp;       // 64 байта — ПРЕВЫШЕНИЕ!
};

// CRITICAL: Нет padding, HLSL добавит неявный padding
struct BadPush
{
    float3 position;    // 12 bytes
    float intensity;    // 4 bytes  — OK пока
    float2 uv;          // 8 bytes  — OK
    float3 normal;      // 12 bytes — но HLSL может добавить 4 bytes padding перед normal!
};
// sizeof может быть 40 или 44 — зависит от компилятора!

// CRITICAL: Массив в push constants
struct BadPush2
{
    uint data[20]; // 80 байт — ПРЕВЫШЕНИЕ!
};
```

## Правильные паттерны

```cpp
// GOOD: Явный padding до 16-байтных блоков
struct RoadSDFPushConstants
{
    uint   resolution;        // 4  (offset 0)
    float  resolution_rcp;    // 4  (offset 4)
    float2 worldOrigin;       // 8  (offset 8)
    float2 worldScale;        // 8  (offset 16)
    uint   segmentCount;      // 4  (offset 24)
    float  sminK;             // 4  (offset 28)
    float  edgeSharpness;     // 4  (offset 32)
    float  _pad;              // 4  (offset 36)
}; // Total: 40 байт, можно добавить ещё 8

// GOOD: Использование static_assert
static_assert(sizeof(RoadSDFPushConstants) <= 48, "PushConstants exceed 48 byte limit!");

// GOOD: Если нужно больше 48 байт — используй CBUFFER
// PushConstants — только индекс/offset
// Данные — через GPUBuffer с CBUFFER
```

---

# 3. Constant Buffers (CBUFFER) Audit

## 3.1 Механизм

CBUFFER в Wicked Engine объявляются через макрос `CBUFFER(name, slot)`:
- **HLSL:** `cbuffer name : register(b[slot])`
- **C++:** `struct alignas(16) name`

Также есть `CONSTANTBUFFER(name, type, slot)` — создаёт и тип, и экземпляр:
- **HLSL:** `ConstantBuffer<type> name : register(b[slot])`
- **C++:** `static const int CB_GETBINDSLOT(name) = slot;`

## 3.2 Bind Slot Map

Слоты 0-10 распределены между системами. На non-PS5 платформах слоты могут перекрываться:

| Slot | Основной | Перекрывающиеся системы |
|---|---|---|
| 0 | CBSLOT_IMAGE / CBSLOT_FONT / CBSLOT_RENDERER_FRAME | — |
| 1 | CBSLOT_RENDERER_CAMERA | — |
| 2 | CBSLOT_RENDERER_FORWARD_LIGHTMASK / CBSLOT_RENDERER_TRACED | — |
| 3 | CBSLOT_RENDERER_VOLUMELIGHT / CBSLOT_RENDERER_VOXELIZER / CBSLOT_RENDERER_MISC | FFT, Ocean, Cloud, Trail |
| 4 | CBSLOT_OTHER_EMITTEDPARTICLE / CBSLOT_OTHER_HAIRPARTICLE | GPUSort, MSAO, FSR |
| 5 | CBSLOT_RENDERER_WATER / CBSLOT_ROADSDF | — |
| 6 | CBSLOT_RENDERER_SNOW | — |
| 7 | CBSLOT_CDLOD_TERRAIN | — |
| 8 | CBSLOT_RENDERER_OCEAN_SURFACE | — |
| 9 | CBSLOT_TERRAIN_DECAL | — |
| 10 | CBSLOT_ORE_OVERLAY | — |

**ВАЖНО:** Перекрывающиеся слоты означают, что только ОДНА система может использовать слот одновременно!

## Что проверять

- Каждая новая CBUFFER система должна использовать уникальный слот ИЛИ гарантированно не конфликтовать
- `alignas(16)` на всех структурах CBUFFER
- Размер CBUFFER кратен 16 байтам
- Все члены выровнены по правилам HLSL packing:
  - `float` / `uint` / `int` → 4 байта, выравнивание 4
  - `float2` / `uint2` → 8 байт, выравнивание 8
  - `float3` / `uint3` → 12 байт, выравнивание 16!
  - `float4` / `uint4` → 16 байт, выравнивание 16
  - `float4x4` → 64 байта, выравнивание 16
- Нет «дыр» в packing — каждый член должен следовать без неявного padding
- Если `float3` идёт после `float` — HLSL добавит padding! Нужно явное поле `_pad`

## Red Flags

```cpp
// CRITICAL: float3 после float — неявный padding!
CBUFFER(BadCB, CBSLOT_RENDERER_MISC)
{
    float x;       // 4 bytes (offset 0)
    float3 normal; // HLSL добавит 12 bytes padding! offset = 16, не 4
};
// sizeof = 32 вместо ожидаемых 16!

// CRITICAL: Новый CBUFFER на занятом слоте без проверки
CBUFFER(MyNewSystemCB, CBSLOT_RENDERER_MISC) // Конфликт с MiscCB, PaintRadiusCB, PaintDecalCB, TerrainVirtualTextureCB!

// HIGH: Нет alignas(16)
struct MyCB // Должно быть: struct alignas(16) MyCB
{
    float4 data;
};
```

## Правильные паттерны

```cpp
// GOOD: Явный padding для float3
CBUFFER(GoodCB, 5)
{
    float3 position;   // 12 bytes (offset 0)
    float  intensity;  // 4 bytes  (offset 12) — заполняет дыру
    float4 color;      // 16 bytes (offset 16)
};
// sizeof = 32, всё выровнено

// GOOD: Использование _pad полей
struct alignas(16) RoadSDFCB
{
    float4 roadSDF_chunkBounds;       // 16
    float4 roadSDF_debugColor;        // 16
    float2 roadSDF_resolution;        // 8
    float2 roadSDF_worldSize;         // 8
    float  roadSDF_roadThickness;     // 4
    float  roadSDF_textureScale;      // 4
    float  roadSDF_sidewalkWidth;     // 4
    float  roadSDF_curbHeight;        // 4
    float4 roadSDF_asphaltColor;      // 16
    // ... и т.д.
};
```

---

# 4. Structured Buffer / GPU Buffer Audit

## 4.1 Типы GPU буферов в Wicked Engine

Wicked Engine использует bindless архитектуру — все буферы доступны через глобальные массивы:

| HLSL тип | C++ тип | Использование |
|---|---|---|
| `ByteAddressBuffer bindless_buffers[]` | GPUBuffer с BUFFER_RAW | Произвольный доступ, Load<T> |
| `Buffer<float4> bindless_buffers_float4[]` | GPUBuffer с SRV | Vertex buffers, instance data |
| `Buffer<uint> bindless_buffers_uint[]` | GPUBuffer с SRV | Index buffers |
| `Buffer<half4> bindless_buffers_half4[]` | GPUBuffer с SRV | Colors, compressed data |
| `RWByteAddressBuffer` | GPUBuffer с UAV | Compute shader output |
| `RWStructuredBuffer<T>` | GPUBuffer с UAV + BUFFER_STRUCTURED | Structured compute output |

## 4.2 Доступ к буферам

Все доступы идут через `descriptor_index()`:
```hlsl
// descriptor_index обеспечивает безопасность: max(0, x) — index 0 = null descriptor
Buffer<float4> buf = bindless_buffers_float4[descriptor_index(geometry.vb_pos_wind)];
```

Для non-uniform доступа (в циклах/ветвлениях) используется `NonUniformResourceIndex`:
```hlsl
Buffer<float4> buf = bindless_buffers_float4[NonUniformResourceIndex(descriptor_index(idx))];
```

## Что проверять

- `GPUBufferDesc.stride` совпадает с `sizeof(CppStruct)` для structured buffers
- `GPUBufferDesc.misc_flags` содержит `BUFFER_STRUCTURED` для structured buffers
- `GPUBufferDesc.misc_flags` содержит `BUFFER_RAW` для ByteAddressBuffer
- `GPUBufferDesc.bind_flags` содержит `SHADER_RESOURCE` для чтения
- `GPUBufferDesc.bind_flags` содержит `UNORDERED_ACCESS` для записи
- Индекс буфера хранится как `int` (не `uint`!) — `-1` означает «нет буфера»
- Проверяется `>= 0` перед доступом к буферу
- `descriptor_index()` вызывается для всех доступов
- `NonUniformResourceIndex` используется в циклах и ветвлениях

## Red Flags

```cpp
// CRITICAL: stride не совпадает с sizeof
desc.stride = sizeof(RoadSegmentGPU); // 80
// Но HLSL ожидает 5 x float4 = 80 — OK
// Если бы HLSL ожидал 4 x float4 = 64 — MISMATCH!

// CRITICAL: Нет BUFFER_STRUCTURED для structured buffer
desc.misc_flags = 0; // Должно быть: ResourceMiscFlag::BUFFER_STRUCTURED

// HIGH: Индекс буфера как uint — не может быть -1
uint bufferIndex; // Должно быть: int bufferIndex = -1;

// HIGH: Нет проверки >= 0 перед доступом
Buffer<float4> buf = bindless_buffers_float4[descriptor_index(idx)];
// Если idx == -1, descriptor_index вернёт 0 (null descriptor) — безопасно
// Но лучше явно проверять
```

## Правильные паттерны

```cpp
// GOOD: Полный GPUBufferDesc
wi::graphics::GPUBufferDesc desc;
desc.size = sizeof(RoadSegmentGPU) * maxSegments;
desc.bind_flags = wi::graphics::BindFlag::SHADER_RESOURCE |
                  wi::graphics::BindFlag::UNORDERED_ACCESS;
desc.misc_flags = wi::graphics::ResourceMiscFlag::BUFFER_STRUCTURED;
desc.stride = sizeof(RoadSegmentGPU);
desc.usage = wi::graphics::Usage::DEFAULT;

// GOOD: Индекс как int с -1 по умолчанию
int segmentBuffer = -1;

// GOOD: Проверка перед доступом в HLSL
[branch]
if (push.segmentBuffer >= 0)
{
    Buffer<RoadSegmentGPU> segments = bindless_buffers[descriptor_index(push.segmentBuffer)];
    // ...
}
```

---

# 5. HLSL Shader Audit

## 5.1 Compute Shader Dispatch

### Что проверять

- `[numthreads(X, Y, Z)]` указан и корректен
- Thread group size кратен 32 (warp) или 64 (wavefront) для оптимальной производительности
- Dispatch dimensions: `(resolution + blockSize - 1) / blockSize`
- Нет integer overflow при вычислении dispatch dimensions
- Indirect dispatch: буфер `IndirectDispatchArgs` корректно выровнен

### Red Flags

```hlsl
// BAD: Thread group не кратен warp size
[numthreads(7, 7, 1)] // 49 threads — не кратно 32!

// BAD: Неправильные dispatch dimensions
Dispatch(dispatchX, dispatchY, 1); // Если dispatchX = resolution / blockSize — missing +1!

// BAD: Hardcoded dispatch
[numthreads(8, 8, 1)]
// Но вызывается с Dispatch(1, 1, 1) — обрабатывает только 8x8 пикселей!
```

### Правильные паттерны

```hlsl
// GOOD: Thread group кратен 64
static const uint BLOCK_SIZE = 8;
[numthreads(BLOCK_SIZE, BLOCK_SIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    if (DTid.x >= push.resolution || DTid.y >= push.resolution) return;
    // ...
}

// C++ side:
const uint dispatch = (resolution + BLOCK_SIZE - 1) / BLOCK_SIZE;
device->Dispatch(dispatch, dispatch, 1, cmd);
```

## 5.2 Vertex / Pixel Shader

### Что проверять

- VS → PS semantic matching: `SV_Position`, `TEXCOORD`, `COLOR`
- Input layout C++ совпадает с VS input signature
- `SV_InstanceID` / `SV_VertexID` используются корректно
- Alpha test выполняется в PS: `clip(alpha - threshold)`
- Depth write отключён для transparent: `DepthWriteMask = ZERO`
- Blend state корректен для transparent/additive

## 5.3 Raytracing Shaders

### Что проверять

- `RayDesc` корректно заполнен: Origin, Direction, TMin, TMax
- `TMin > 0` для избежания self-intersection
- `CommitHit()` вызывается в `AnyHit` только когда нужно
- Payload структура совпадает между `TraceRay` и hit/miss шейдерами

---

# 6. Alignment & Packing Rules

## 6.1 HLSL Packing Rules (критически важно!)

HLSL использует следующие правила packing для cbuffer / structured buffer:

| Тип | Размер | Выравнивание |
|---|---|---|
| `bool`, `int`, `uint`, `float` | 4 | 4 |
| `int2`, `uint2`, `float2` | 8 | 8 |
| `int3`, `uint3`, `float3` | 12 | **16** |
| `int4`, `uint4`, `float4` | 16 | 16 |
| `float3x3` | 48 | 16 |
| `float4x4` | 64 | 16 |
| Массивы | N * element_size | **16** (каждый элемент выровнен на 16!) |

**Ключевое правило:** `float3` выравнивается на 16 байт! Это значит:

```hlsl
cbuffer Bad
{
    float  a;       // offset 0, size 4
    float3 b;       // offset 16! (не 4!) — 12 байт padding!
};
// sizeof = 32

cbuffer Good
{
    float3 a;       // offset 0, size 12
    float  b;       // offset 12, size 4 — без padding!
};
// sizeof = 16
```

## 6.2 C++ ↔ HLSL Matching

Для корректного matching C++ struct ↔ HLSL:

1. Используй `float4` вместо `float3` где возможно — избегаешь padding проблем
2. Если нужен `float3` — добавляй явный `_pad` после него
3. Проверяй `static_assert(sizeof(Struct) == EXPECTED, "...")`
4. Помни что HLSL массивы выравнивают каждый элемент на 16 байт!

### Red Flags

```cpp
// CRITICAL: HLSL float3 в C++ — XMFLOAT3 = 12 байт, но HLSL может добавить padding
struct Bad
{
    XMFLOAT3 position;  // 12 bytes
    float    intensity; // 4 bytes
    XMFLOAT2 uv;        // 8 bytes
};
// C++ sizeof = 24, но HLSL может ожидать 32 из-за float3 alignment!

// CRITICAL: Массив float3 в HLSL — каждый элемент на 16-байтной границе
struct BadArray
{
    float3 positions[4]; // HLSL: 4 * 16 = 64 bytes! (не 48!)
};
```

### Правильные паттерны

```cpp
// GOOD: Явный padding
struct RoadSegmentGPU
{
    float4 data0;  // xy = start XZ, zw = end XZ
    float4 data1;  // xy = control1 XZ, zw = control2 XZ
    float4 data2;  // x = width, y = curveStrength, z = roadType, w = flags
    float4 data3;  // x = startY, y = endY, z = ctrl1Y, w = ctrl2Y
    float4 data4;  // x = roadID, y = accumulatedLength, z = segmentLength, w = laneCount
};
static_assert(sizeof(RoadSegmentGPU) == 80);

// GOOD: Использование float4 вместо float3 + pad
struct alignas(16) ShaderScene
{
    float3 aabb_min;    // 12 bytes
    uint instanceCount; // 4 bytes — заполняет padding
    float3 aabb_max;    // 12 bytes
    uint geometryCount; // 4 bytes — заполняет padding
};
```

---

# 7. Bindless Resource Access Audit

## 7.1 Архитектура Bindless

Wicked Engine использует полностью bindless архитектуру. Все ресурсы доступны через глобальные массивы, объявленные в `globals.hlsli`:

**DX12:** `register(spaceN)` — каждый тип в своём space
**Vulkan:** `[[vk::binding(0, N)]]` — каждый тип в своём descriptor set

| Массив | Space/Binding | Тип ресурсов |
|---|---|---|
| `bindless_samplers[]` | space1 | SamplerState |
| `bindless_textures[]` | space2 | Texture2D |
| `bindless_buffers[]` | space3 | ByteAddressBuffer |
| `bindless_buffers_uint[]` | space4 | Buffer<uint> |
| `bindless_buffers_float4[]` | space11 | Buffer<float4> |
| `bindless_textures_half4[]` | space24 | Texture2D<half4> |
| `bindless_buffers_half4[]` | space28 | Buffer<half4> |

## 7.2 Доступ к ресурсам

Все доступы идут через `descriptor_index(int x)`:
```hlsl
inline uint descriptor_index(in int x)
{
    return max(0, x); // index 0 = null descriptor (безопасность)
}
```

## Что проверять

- Тип ресурса совпадает с типом массива: `Texture2D<half4>` → `bindless_textures_half4`
- `descriptor_index()` вызывается для ВСЕХ доступов
- `NonUniformResourceIndex()` используется когда индекс не uniform (в цикле, после ветвления)
- Индекс хранится как `int` (не `uint`!) — `-1` = нет ресурса
- Проверка `>= 0` перед доступом к опциональным ресурсам
- RW ресурсы используют `bindless_rwtextures_*` / `bindless_rwbuffers_*`

## Red Flags

```hlsl
// CRITICAL: Несовпадение типов
Texture2D<half4> tex = bindless_textures[descriptor_index(idx)];
// Должно быть: bindless_textures_half4 для half4!

// HIGH: Нет NonUniformResourceIndex в цикле
for (uint i = 0; i < count; i++)
{
    Texture2D<half4> tex = bindless_textures_half4[descriptor_index(textures[i])];
    // Должно быть: NonUniformResourceIndex(descriptor_index(textures[i]))
}

// HIGH: Индекс как uint — не может быть -1
uint texture_index; // Должно быть: int texture_index = -1;
```

---

# 8. GPU Data Structures Audit

## 8.1 Ключевые структуры движка

### ShaderGeometry (192 байта)
Содержит все vertex buffer индексы, material index, AABB, meshlet данные.
Все индексы — `int` с `-1` = нет ресурса.

### ShaderMeshInstance (~400+ байт)
Содержит transform, flags, color, emissive, lightmap, geometry offsets.
Использует `ShaderTransform` (48 байт = 3 x float4) для хранения 4x3 матрицы.

### ShaderMaterial (~480+ байт)
Содержит packed material properties + 15 ShaderTextureSlot.
Материалы используют packed uint2 для хранения half4 значений.

### ShaderEntity (80 байт)
Универсальная структура для lights, decals, envmaps, force fields, colliders.
Использует bit packing: `type8_flags8_range16`.

## Что проверять

- Все `int` поля с индексами инициализируются в `-1`
- Packed данные корректно pack/unpack: `pack_half4` ↔ `unpack_half4`
- `ShaderTransform` корректно создаётся из `XMFLOAT4X4` через `Create()`
- `float3` + `uint` паттерн используется для заполнения 16-байтных блоков

---

# 9. Shader Compilation & Pipeline State

## Что проверять

- Shader model: `cs_6_0` / `vs_6_0` / `ps_6_0` / `lib_6_3` (raytracing)
- `-enable-16bit-types` флаг для half precision
- `#pragma enable_d3d12_debug` в debug builds
- Pipeline state: correct blend state, rasterizer state, depth stencil state
- Root signature compatibility: push constants + CBUFFER slots + bindless spaces
- Shader compiler: DXC (не FXC!) для SM 6.0+

---

# 10. Project-Specific Systems Audit

## 10.1 RoadSDF System

- `RoadSegmentGPU` — 80 байт (5 x float4), stride совпадает
- `RoadSDFPushConstants` — 48 байт, ровно лимит
- `RoadSDFCB` — CBUFFER на CBSLOT_ROADSDF (slot 5)
- Compute: `roadSDF_generateCS.hlsl` — thread group 8x8

## 10.2 Citizens System

- `CitizenInstanceGPU` — 64 байта, 16-byte aligned
- `PathNodeGPU` — 16 байт
- `CitizensSimPushConstants` — 16 байт (много свободного места)
- Compute: `citizens_cS.hlsl`

## 10.3 Water System

- `WaterCell` — 16 байт (4 x float)
- `WaterSimulationPushConstants` — 48 байт
- `WaterRenderParams` — CBUFFER на CBSLOT_RENDERER_WATER (slot 5)
- Compute: `waterSimulationCS.hlsl`, `waterModificationCS.hlsl`

## 10.4 Snow System

- `SnowCell` — 16 байт (4 x float)
- `SnowSimulationPushConstants` — 48 байт
- `SnowMeltToWaterPushConstants` — 48 байт
- Compute: `snowSimulationCS.hlsl`, `snowModificationCS.hlsl`, `snowMeltToWaterCS.hlsl`

---

# Quick Shader Audit Checklist

При аудите шейдерного кода проверь:

| # | Check | Severity if Failed |
|---|---|---|
| 1 | `sizeof(PushConstants)` ≤ 48 байт | CRITICAL |
| 2 | PushConstants НЕ имеют `alignas(16)` | HIGH |
| 3 | CBUFFER структуры имеют `alignas(16)` | HIGH |
| 4 | CBUFFER bind slot не конфликтует с другими системами | CRITICAL |
| 5 | `float3` в struct имеет явный padding или следующий член заполняет дыру | CRITICAL |
| 6 | HLSL массивы: каждый элемент выровнен на 16 байт | CRITICAL |
| 7 | `static_assert(sizeof(Struct) == EXPECTED)` присутствует | HIGH |
| 8 | GPU buffer stride совпадает с `sizeof` C++ структуры | CRITICAL |
| 9 | `BUFFER_STRUCTURED` flag для structured buffers | HIGH |
| 10 | `BUFFER_RAW` flag для ByteAddressBuffer | HIGH |
| 11 | BindFlags комбинируются через `\|`, не `+` | CRITICAL |
| 12 | `descriptor_index()` для всех bindless доступов | HIGH |
| 13 | `NonUniformResourceIndex()` в циклах и ветвлениях | MEDIUM |
| 14 | Индексы ресурсов — `int` с `-1` = нет ресурса | HIGH |
| 15 | Thread group size кратен 32 или 64 | MEDIUM |
| 16 | Dispatch dimensions: `(resolution + blockSize - 1) / blockSize` | HIGH |
| 17 | Bounds checking в compute shader: `if (DTid.x >= resolution) return` | HIGH |
| 18 | Include guards в ShaderInterop заголовках | LOW |
| 19 | `#ifdef __cplusplus` / `#ifndef __cplusplus` для платформенно-зависимого кода | HIGH |
| 20 | Нет `uint64_t` в PushConstants | CRITICAL |
| 21 | Нет `float4x4` в PushConstants | CRITICAL |
| 22 | Нет массивов в PushConstants | CRITICAL |
| 23 | Shader model корректен: SM 6.0+, DXC compiler | MEDIUM |
| 24 | UAV barriers между dispatch passes | HIGH |
| 25 | RW resource clearing перед использованием | MEDIUM |
