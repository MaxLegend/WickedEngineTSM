---
name: cpp-code-audit
description: Comprehensive C++ code audit skill for SocialistRepublic project on Wicked Engine. Covers memory safety, ECS correctness, GPU/rendering, threading, performance, error handling, logging, API architecture, and shader interop. Use when reviewing, auditing, or refactoring C++ code in the project.
---

# C++ Code Audit Skill — SocialistRepublic / Wicked Engine

Систематический чеклист аудита C++ кода градостроительного симулятора на Wicked Engine.
Каждый раздел содержит: что проверять, типичные red flags, примеры.

---

# When to Use

Use this skill when:

- Reviewing existing C++ code for bugs and issues
- Auditing a system before refactoring
- Performing code review on pull requests
- Debugging mysterious crashes or performance issues
- Validating new code against project standards
- Checking shader interop correctness

---

# When NOT to Use

Do not use this skill for:

- Writing new code from scratch — use cpp-core-guidelines instead
- Pure HLSL shader code — this covers C++/shader boundary only
- Asset files, textures, configuration files
- Build system files like CMakeLists.txt

---

# Audit Workflow

При аудите файла/системы проходи по разделам последовательно.
Для каждого найденного issue указывай severity:

| Severity | Meaning |
|---|---|
| CRITICAL | Crash, data corruption, GPU device removal, undefined behavior |
| HIGH | Resource leak, race condition, incorrect results |
| MEDIUM | Performance degradation, missing error handling |
| LOW | Style violation, missing logging, minor inconsistency |

---

# 1. Memory & Resource Safety

## Что проверять

- Все ли `GPUBuffer` создаются через `device->CreateBuffer()` с проверкой результата
- Освобождаются ли GPU-ресурсы в `Shutdown()` / деструкторе
- Нет ли dangling pointers на `Scene*`, `CalendarSystem*`, другие системы
- Правильно ли используется `m_initialized` как guard
- Нет ли raw `new`/`delete` — только `std::unique_ptr`, `std::make_unique`
- `reserve()` вызывается перед циклами `push_back`
- Векторы не растут в hot path без `reserve`

## Red Flags

```cpp
// BAD: Нет проверки CreateBuffer
device->CreateBuffer(&desc, nullptr, &m_buffer);
// Если CreateBuffer вернёт false — m_buffer невалиден, но код продолжит

// BAD: Dangling pointer
m_scene = &scene;  // Кто владеет scene? Что если scene уничтожена?

// BAD: Вектор растёт в hot path
for (auto& item : items) {
    m_stagingInstances.push_back(item);  // Нет reserve!
}
```

## Правильные паттерны

```cpp
// GOOD: Проверка CreateBuffer с early return
if (!device->CreateBuffer(&desc, nullptr, &m_segmentBuffer)) {
    wi::backlog::post("[System::Init] Failed to create buffer!",
                      wi::backlog::LogLevel::Error);
    m_scene = nullptr;
    return;
}

// GOOD: Reserve перед заполнением
m_stagingInstances.reserve(config.maxInstances);

// GOOD: Shutdown очищает все ресурсы
void System::Shutdown() {
    m_segmentBuffer = {};  // GPUBuffer имеет RAII
    m_scene = nullptr;
    m_initialized = false;
}
```

---

# 2. ECS & Scene Correctness

## Что проверять

- Проверяется ли валидность `Entity` перед доступом к компонентам
- Не обращается ли код к компонентам удалённых сущностей
- `ObjectComponent` + `MeshComponent` присутствуют для рендерируемых объектов
- Правильно ли используются `wi::scene::Scene::Component_*` контейнеры
- Entity creation через `wi::ecs::CreateEntity()` — не ручная генерация ID

## Red Flags

```cpp
// BAD: Доступ к компоненту без проверки существования Entity
auto& transform = scene.transforms.Get(entity);

// BAD: Использование Entity после удаления
scene.Entity_Remove(building);  // building удалён
// ... позже где-то:
m_buildings.push_back(building);  // Использование удалённой Entity!
```

## Правильные паттерны

```cpp
// GOOD: Проверка валидности Entity
if (!scene.transforms.Contains(entity)) {
    wi::backlog::post("[System] Entity invalid, skipping",
                      wi::backlog::LogLevel::Warning);
    return;
}

// GOOD: Безопасное создание рендерируемого объекта
auto entity = wi::ecs::CreateEntity();
scene.objects.Create(entity);
scene.meshes.Create(entity);
```

---

# 3. GPU / Rendering Audit

## Что проверять

- `GPUBufferDesc` заполнен полностью: size, bind_flags, misc_flags, stride, usage
- `BindFlag` комбинируются через побитовое ИЛИ, не через сложение
- UAV-буферы имеют `BindFlag::UNORDERED_ACCESS`
- Structured buffers имеют `BUFFER_STRUCTURED` + правильный stride
- Raw buffers имеют `BUFFER_RAW`
- `CommandList` передаётся корректно через все вызовы GPU-операций
- Нет записи в GPU-буфер из CPU без staging или `UpdateBuffer`
- Dispatch имеет правильные thread group dimensions — кратные 64 или 256

## Red Flags

```cpp
// BAD: Неполный GPUBufferDesc
wi::graphics::GPUBufferDesc desc;
desc.size = bufferSize;
// Забыли: bind_flags, misc_flags, stride, usage!

// BAD: BindFlag через сложение вместо побитового ИЛИ
desc.bind_flags = wi::graphics::BindFlag::SHADER_RESOURCE +
                  wi::graphics::BindFlag::UNORDERED_ACCESS;
// Должно быть: bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS

// BAD: CPU-доступ к GPU-буферу напрямую
auto* data = static_cast<Vertex*>(m_gpuBuffer.map);  // DEFAULT usage!
```

## Правильные паттерны

```cpp
// GOOD: Полный GPUBufferDesc
wi::graphics::GPUBufferDesc desc;
desc.size = sizeof(MyStruct) * maxCount;
desc.bind_flags = wi::graphics::BindFlag::SHADER_RESOURCE |
                  wi::graphics::BindFlag::UNORDERED_ACCESS;
desc.misc_flags = wi::graphics::ResourceMiscFlag::BUFFER_STRUCTURED;
desc.stride = sizeof(MyStruct);
desc.usage = wi::graphics::Usage::DEFAULT;

// GOOD: Staging buffer для CPU->GPU
device->CreateBuffer(&desc, nullptr, &m_stagingBuffer);
device->UpdateBuffer(&m_stagingBuffer, cpuData, dataSize, cmd);
```

---

# 4. Threading & Job System

## Что проверять

- Нет ли data race при доступе к shared state из `wi::jobsystem` callbacks
- Мьютексы используются там, где shared state модифицируется из нескольких потоков
- `wi::jobsystem::Execute` не захватывает references на локальные переменные
- `CommandList` не используется одновременно из нескольких потоков без синхронизации
- Нет блокирующих операций внутри jobsystem tasks — это убивает параллелизм
- `wi::jobsystem::Wait` используется корректно — не изнутри другой задачи

## Red Flags

```cpp
// BAD: Data race — m_activeFlows модифицируется без мьютекса
wi::jobsystem::Execute(ctx, [&](wi::jobsystem::JobArgs args) {
    m_activeFlows.push_back(newFlow);  // Race condition!
});

// BAD: Захват reference на локальную переменную в job
std::vector<Result> results;
wi::jobsystem::Execute(ctx, [&](wi::jobsystem::JobArgs args) {
    results[args.jobIndex] = Compute();  // results может быть уничтожен!
});
```

## Правильные паттерны

```cpp
// GOOD: Каждая задача работает со своим куском данных
wi::jobsystem::Execute(ctx, [&](wi::jobsystem::JobArgs args) {
    // Каждый jobIndex пишет в свой элемент — нет data race
    output[args.jobIndex] = Compute(input[args.jobIndex]);
});

// GOOD: Wait снаружи задач
wi::jobsystem::Execute(ctx, bigJob);
wi::jobsystem::Wait(ctx);  // Ждём завершения
```

---

# 5. Performance

## Что проверять

- `reserve()` вызывается перед заполнением векторов
- Нет лишних аллокаций в hot path — каждый кадр, каждый Update
- Staging buffers переиспользуются, а не создаются каждый кадр
- Compute shader dispatch throttled при необходимости — как drag throttle в RoadSDFSystem
- Нет `std::chrono` вызовов в hot path без условия `g_profiler`
- SIMD-операции используются для массовых вычислений — `XMVector*`
- Cache-friendly layout данных — SoA вместо AoS для массовых операций
- Нет виртуальных вызовов в inner loops

## Red Flags

```cpp
// BAD: Аллокация каждый кадр
void Update(float dt) {
    std::vector<Instance> instances;  // Аллокация каждый кадр!
    for (auto& citizen : m_citizens) {
        instances.push_back(citizen.ToGPU());
    }
}

// BAD: Строка создаётся каждый кадр для лога
wi::backlog::post("Update: " + std::to_string(count));  // Без g_debugLoggingEnabled!

// BAD: Не-SIMD векторная математ
XMFLOAT3 a, b;
XMFLOAT3 result;
result.x = a.x + b.x;  // Скалярно!
result.y = a.y + b.y;
result.z = a.z + b.z;
```

## Правильные паттерны

```cpp
// GOOD: Переиспользуемый буфер-член класса
void Update(float dt) {
    m_stagingInstances.clear();  // Не аллоцирует — reserve уже был
    for (auto& citizen : m_citizens) {
        m_stagingInstances.push_back(citizen.ToGPU());
    }
}

// GOOD: SIMD векторная математ
XMVECTOR a = XMLoadFloat3(&aFloat3);
XMVECTOR b = XMLoadFloat3(&bFloat3);
XMVECTOR result = XMVectorAdd(a, b);

// GOOD: Профилировщик под условием
if (g_profiler) {
    auto endTime = std::chrono::high_resolution_clock::now();
    auto duration = std::chrono::duration_cast<std::chrono::microseconds>(endTime - startTime);
    wi::backlog::post("[System::Update] Took " + std::to_string(duration.count()) + "us");
}
```

---

# 6. Error Handling & Graceful Degradation

## Что проверять

- Проверяются ли возвращаемые значения `CreateBuffer`, `LoadShader`, `GetDevice()`
- После ошибки: логируется ли она с `LogLevel::Error`
- После ошибки: переходит ли система в безопасное состояние — `m_initialized = false`
- Не падает ли вся система при ошибке одной подсистемы
- `nullptr` проверки на все внешние указатели — `scene`, `device`, `calendar`
- Нет ли silent failures — ошибка произошла, но никто об этом не узнал
- Graceful degradation: если GPU-часть не инициализирована, CPU-логика продолжает работать

## Red Flags

```cpp
// BAD: Silent failure — CreateBuffer не проверяется
device->CreateBuffer(&desc, nullptr, &m_buffer);
m_initialized = true;  // Даже если CreateBuffer вернул false!

// BAD: Краш при nullptr
void Update(float dt) {
    m_calendar->GetDay();  // m_calendar может быть nullptr!
}

// BAD: Ошибка проглочена
if (!device->CreateBuffer(&desc, nullptr, &m_buffer)) {
    // Ничего не сделано — ни лога, ни установки флага
}
```

## Правильные паттерны

```cpp
// GOOD: Полная обработка ошибки
wi::graphics::GraphicsDevice* device = wi::graphics::GetDevice();
if (!device) {
    wi::backlog::post("[System::Init] No graphics device!",
                      wi::backlog::LogLevel::Error);
    return;  // Early return, m_initialized остаётся false
}

if (!device->CreateBuffer(&desc, nullptr, &m_buffer)) {
    wi::backlog::post("[System::Init] Failed to create buffer!",
                      wi::backlog::LogLevel::Error);
    return;
}

// GOOD: Graceful degradation
void Update(float dt) {
    if (!m_initialized) return;  // Безопасный пропуск

    // CPU-логика работает даже если GPU не инициализирован
    m_flowManager.Update(dt);

    // GPU-часть проверяется отдельно
    if (m_gpu.IsInitialized()) {
        m_renderer.Update(dt);
    }
}

// GOOD: Nullptr guard
if (!m_calendar) {
    wi::backlog::post("[System::Update] Calendar is null, skipping",
                      wi::backlog::LogLevel::Warning);
    return;
}
```

---

# 7. Logging & Debugging

## Что проверять

- Формат логов: `[ClassName::MethodName]` в начале каждой записи
- Информационные логи обёрнуты в `if (g_debugLoggingEnabled) {}`
- Warning, Error, Success — без условия
- Тяжёлые методы имеют профилировщик через `std::chrono` под `if (g_profiler)`
- Нет `std::endl` — только `'\n'` в потоках
- Логи не создают лишних аллокаций в hot path

## Red Flags

```cpp
// BAD: Информационный лог без условия
wi::backlog::post("[System::Update] Processing " + std::to_string(count));
// Каждый кадр! Без g_debugLoggingEnabled!

// BAD: Неправильный формат лога
wi::backlog::post("Error: buffer creation failed");
// Должно быть: [ClassName::MethodName]

// BAD: Профилировщик без условия
auto startTime = std::chrono::high_resolution_clock::now();
// ... hot path код ...
auto endTime = std::chrono::high_resolution_clock::now();
// std::chrono вызовы каждый кадр без g_profiler guard
```

## Правильные паттерны

```cpp
// GOOD: Информационный лог под условием
if (g_debugLoggingEnabled) {
    wi::backlog::post("[RoadSDFSystem::Update] Segments: " + std::to_string(count));
}

// GOOD: Error лог без условия
wi::backlog::post("[CitizensGPU::Init] Failed to create instance buffer!",
                  wi::backlog::LogLevel::Error);

// GOOD: Профилировщик под условием
auto startTime = std::chrono::high_resolution_clock::now();
// ... код метода ...
if (g_profiler) {
    auto endTime = std::chrono::high_resolution_clock::now();
    auto duration = std::chrono::duration_cast<std::chrono::microseconds>(endTime - startTime);
    wi::backlog::post("[System::Method] Took " + std::to_string(duration.count()) + "us");
}
```

---

# 8. API & Architecture

## Что проверять

- Каждый `Initialize()` имеет парный `Shutdown()`
- `Shutdown()` безопасен при повторном вызове — idempotent
- `Initialize()` проверяет `m_initialized` — защита от двойной инициализации
- Деструктор вызывает `Shutdown()`
- `Update()` / `Render()` проверяют `m_initialized` перед работой
- Подсистемы инициализируются в правильном порядке
- Нет циклических зависимостей между системами
- Указатели на другие системы хранятся как non-owning — `System*` без delete

## Red Flags

```cpp
// BAD: Shutdown не безопасен при повторном вызове
void Shutdown() {
    device->DestroyBuffer(m_buffer);  // Crash если Shutdown() вызван дважды!
}

// BAD: Нет проверки двойной инициализации
void Initialize(Scene* scene) {
    m_scene = scene;
    // Если вызвать дважды — утечка предыдущих ресурсов
}

// BAD: Owning raw pointer
class System {
    SubSystem* m_sub;  // Кто владеет? new в Initialize, но delete где?
};
```

## Правильные паттерны

```cpp
// GOOD: Idempotent Shutdown
void Shutdown() {
    if (!m_initialized) return;  // Безопасный повторный вызов

    m_segmentBuffer = {};
    m_scene = nullptr;
    m_initialized = false;
}

// GOOD: Guard от двойной инициализации
void Initialize(Scene& scene) {
    if (m_initialized) {
        wi::backlog::post("[System::Init] Already initialized, skipping",
                          wi::backlog::LogLevel::Warning);
        return;
    }
    // ... инициализация ...
    m_initialized = true;
}

// GOOD: Non-owning pointer + unique_ptr для owned
class System {
    wi::scene::Scene* m_scene = nullptr;              // Non-owning
    std::unique_ptr<SubSystem> m_ownedSub;             // Owning
};
```

---

# 9. Shader Interop

## Что проверять

- C++ struct в `ShaderInterop_*.h` точно соответствует HLSL cbuffer/structured buffer
- Alignment: HLSL float3 выравнен на 16 байт, float2 — на 8 байт
- Padding: HLSL добавляет padding автоматически — C++ struct должен иметь явный padding
- PushConstants: максимум 48 байт — всё остальное через CBUFFER
- `sizeof(CppStruct)` совпадает с ожидаемым размером в HLSL
- Типы совпадают: `uint32_t` ↔ `uint`, `XMFLOAT3` ↔ `float3`, `XMFLOAT4X4` ↔ `float4x4`
- Structured buffer stride совпадает с `sizeof` C++ структуры

## Red Flags

```cpp
// BAD: Несовпадение alignment
struct MyCBUFFER {       // HLSL ожидает:
    XMFLOAT3 position;   // float3 — 16 bytes с padding
    float intensity;     // float  — 4 bytes
    XMFLOAT2 uv;         // float2 — 8 bytes
};
// sizeof = 32, но HLSL может ожидать 48 из-за padding rules!

// BAD: PushConstants > 48 байт
struct PushData {
    XMFLOAT4X4 mvp;      // 64 bytes — ПРЕВЫШЕНИЕ!
};

// BAD: Несовпадение stride
desc.stride = sizeof(VertexGPU);  // 32 bytes
// Но HLSL struct весит 28 bytes из-за packing rules
```

## Правильные паттерны

```cpp
// GOOD: Явный padding для HLSL совместимости
struct RoadSegmentGPU {
    XMFLOAT3 start;       // 12 bytes
    float _pad0;          // 4 bytes — explicit padding
    XMFLOAT3 end;         // 12 bytes
    float _pad1;          // 4 bytes — explicit padding
    float width;          // 4 bytes
    uint32_t type;        // 4 bytes
};
static_assert(sizeof(RoadSegmentGPU) == 48, "Must match HLSL layout");

// GOOD: PushConstants ≤ 48 байт
struct PushConstants {
    XMFLOAT3 cameraPos;   // 12
    float deltaTime;      // 4
    uint32_t segmentCount;// 4
    uint32_t frameIndex;  // 4
    XMFLOAT2 _pad;        // 8
};
static_assert(sizeof(PushConstants) <= 48, "PushConstants exceed 48 byte limit");

// GOOD: CBUFFER для больших данных
// PushConstants — только индекс/offset
// Сам данные — через GPUBuffer с CBUFFER
```

---

# Quick Audit Checklist

При аудите файла/системы проверь:

| # | Check | Severity if Failed |
|---|---|---|
| 1 | Все `CreateBuffer`/`CreateTexture` результаты проверяются | CRITICAL |
| 2 | `GetDevice()` результат проверяется на nullptr | CRITICAL |
| 3 | Нет dangling pointers на внешние системы | HIGH |
| 4 | `m_initialized` guard во всех публичных методах | HIGH |
| 5 | `Shutdown()` idempotent и вызывается из деструктора | HIGH |
| 6 | Нет data races в `wi::jobsystem` callbacks | CRITICAL |
| 7 | `reserve()` перед `push_back` в hot path | MEDIUM |
| 8 | GPUBufferDesc заполнен полностью | HIGH |
| 9 | BindFlags комбинируются через `\|`, не `+` | HIGH |
| 10 | PushConstants ≤ 48 байт | CRITICAL |
| 11 | C++ struct ↔ HLSL alignment совпадает | CRITICAL |
| 12 | Логи в формате `[Class::Method]` | LOW |
| 13 | Debug логи под `g_debugLoggingEnabled` | MEDIUM |
| 14 | Профилировщик под `g_profiler` | LOW |
| 15 | Нет silent failures — все ошибки логируются | HIGH |
| 16 | Graceful degradation при ошибке подсистемы | MEDIUM |
| 17 | Entity валидность проверяется перед доступом к компонентам | HIGH |
| 18 | Нет raw new/delete — только smart pointers | MEDIUM |
| 19 | SIMD для векторной математики — `XMVector*` | MEDIUM |
| 20 | Нет виртуальных вызовов в inner loops | LOW |
