# Road SDF System Architecture

Полное описание системы SDF-основанной дорог в проекте SocialistRepublic.

---

## 📋 Содержание

1. [Обзор системы](#обзор-системы)
2. [Основные компоненты](#основные-компоненты)
3. [Структура данных](#структура-данных)
4. [Рабочий процесс](#рабочий-процесс)
5. [Алгоритмы рисования](#алгоритмы-рисования)
6. [Рендеринг и GPU](#рендеринг-и-gpu)
7. [Взаимодействие с инструментами](#взаимодействие-с-инструментами)
8. [Оптимизация производительности](#оптимизация-производительности)

---

## Обзор системы

**RoadSDFSystem** — это высокопроизводительная система построения дорог на основе Signed Distance Fields (SDF). Система позволяет:

- **Построение дорог** в реальном времени используя три алгоритма: FREEFORM, ARC, CIRCLE
- **SDF-рендеринг** дорожных сегментов с поддержкой множества типов дорог
- **Интеграция с террейном** через синхронизацию высот и микроскульптирование
- **Редактирование дорог** через RoadTool (выделение, удаление, драг-энд-дроп)
- **Граф-топология** дорожной сети (узлы, соединения, развязки)

**Ключевые особенности:**

- Chunked SDF для оптимизации памяти и пропускной способности GPU
- Безопасное слияние дорог через вычисляемые узлы
- Кривые Безье для построения гладких дорог
- Drag throttle для оптимизации при перемещении узлов
- Поддержка различных типов дорог (асфальт, бетон, булыжник и т. д.)

---

## Основные компоненты

### 1. **RoadSDFSystem** (главный класс)

**Файл:** `src/headers/world/roads2/RoadSDFSystem.h`

Главный класс, управляющий всей системой дорог. Содержит:

#### Ключевые методы:

```cpp
// Инициализация
void Initialize(wi::scene::Scene &scene, const RoadSDFConfig &config);
void Shutdown();

// Управление сегментами
uint32_t AddSegment(const RoadSegment &segment);
void RemoveSegment(uint32_t segmentId);
void UpdateSegment(uint32_t segmentId, const RoadSegment &segment);

// Интерфейс рисования
void BeginRoadDrawing(RoadType type, uint32_t laneCount);
void AddDrawingPoint(const XMFLOAT3 &worldPos);
uint32_t FinishRoadDrawing();

// Управление алгоритмом рисования
void SetDrawingAlgorithm(DrawingAlgorithm algo);
void AdjustArcRadius(float deltaMeter);

// Оптимизация при драге
void SetDragThrottle(bool active);  // Управление throttle режимом

// Update и рендеринг
void Update(wi::graphics::CommandList cmd);
void ForceFullUpdate(wi::graphics::CommandList cmd);
```

#### Внутреннее состояние:

```cpp
std::vector<RoadSegment> m_segments;          // Все сегменты дорог
RoadGraph m_graph;                             // Топология сети
std::unique_ptr<RoadSDFChunk> m_globalChunk;   // Единая SDF-текстура

bool m_isDrawing;                              // Флаг: идёт ли рисование
std::vector<XMFLOAT3> m_drawingPoints;         // Опорные точки при рисовании
float m_drawingCurvature;                      // Кривизна (0..1)
```

---

### 2. **RoadGraph** (топология сети)

**Файл:** `src/headers/world/roads2/RoadGraph.h`

Управляет структурой графа дорожной сети.

#### RoadNode (вершина графа)

```cpp
struct RoadNode {
    uint32_t id;
    XMFLOAT3 position;                    // Мировая позиция
    std::vector<uint32_t> connectedSegments;  // ID подключённых сегментов
    
    enum Type { ENDPOINT, TURN, T_JUNCTION, CROSSROAD, COMPLEX };
    Type GetType() const;
};
```

**Типы узлов:**
- `ENDPOINT` (1 соединение) — тупик
- `TURN` (2 соединения) — поворот или продолжение
- `T_JUNCTION` (3 соединения) — T-перекрёсток
- `CROSSROAD` (4 соединения) — 4-путный перекрёсток
- `COMPLEX` (5+ соединений) — сложное пересечение

#### Методы RoadGraph:

```cpp
uint32_t AddNode(const XMFLOAT3& position);
void RemoveNode(uint32_t nodeId);
RoadNode* GetNode(uint32_t nodeId);

// Слияние близких узлов для "разумного" соединения
void MergeCloseNodes(float mergeDistance = 1.0f);

// Пересчёт графа из всех сегментов
void RebuildFromSegments(const std::vector<RoadSegment>& segments, float nodeSnapDistance);

// GPU буфер для compute-шейдеров
const wi::graphics::GPUBuffer& GetNodeBuffer() const;
```

---

### 3. **RoadSegment** (сегмент дороги)

**Файл:** `src/headers/world/roads2/RoadSDFSystem.h`

CPU-сторонняя репрезентация сегмента дороги (часть кривой Безье).

```cpp
struct RoadSegment {
    XMFLOAT3 startPos;              // Начало сегмента
    XMFLOAT3 endPos;                // Конец сегмента
    XMFLOAT3 controlPoint1;         // Контрольная точка Безье 1
    XMFLOAT3 controlPoint2;         // Контрольная точка Безье 2
    
    float width = 3.0f;             // Ширина дороги (метры)
    float curveStrength = 0.0f;     // 0 = прямая, 1 = полная кривая Безье
    
    uint32_t roadID;                // ID дорожной цепи (для определения последовательности)
    float accumulatedLength;        // Расстояние от начала дорожной цепи
    float segmentLength;            // Длина этого сегмента
    
    uint32_t laneCount = 2;         // Всего полос (lanesPerDir * 2)
    uint32_t laneIndex = 0;         // Индекс этой полосы
    
    RoadType type;                  // Тип дороги (асфальт, бетон и т. д.)
    RoadFlags flags;                // Флаги (односторонняя, тротуар и т. д.)
};
```

#### RoadType (тип дороги)

```cpp
enum class RoadType : uint32_t {
    DIRT = 0,          // Грунтовка
    GRAVEL = 1,        // Гравийная
    CRUSHED = 2,       // Щебёночная
    PANEL = 3,         // Панельная
    COBBLESTONE = 4,   // Мощёная камнем
    ASPHALT = 5,       // Асфальтовая
    CONCRETE = 6       // Бетонная
};
```

#### RoadFlags (флаги сегмента)

```cpp
enum class RoadFlags : uint32_t {
    NONE = 0,
    ONE_WAY = 1 << 0,        // Односторонняя дорога
    HAS_SIDEWALK = 1 << 1,   // Есть тротуар
    HAS_MARKING = 1 << 2,    // Есть разметка
    IS_MASTER_LANE = 1 << 3  // Центральная полоса (используется для расчётов)
};
```

---

### 4. **RoadSDFChunk** (тайл SDF)

**Файл:** `src/headers/world/roads2/RoadSDFSystem.h`

Представляет один тайл SDF-текстуры с интеграцией в ECS Wicked Engine.

```cpp
struct RoadSDFChunk {
    // === ECS ИНТЕГРАЦИЯ ===
    wi::ecs::Entity entity;           // Основной объект сцены
    wi::ecs::Entity meshEntity;       // Mesh-сущность для рендеринга
    wi::ecs::Entity materialEntity;   // Material-сущность
    
    // === ДАННЫЕ ТАЙЛА ===
    int2 chunkCoord;                  // Координаты тайла
    wi::graphics::Texture sdfTexture; // SDF texture (R32F)
    wi::graphics::Texture sdfBlendTexture; // Blend data для множественных типов
    
    wi::graphics::Texture gradientTexture; // Gradient для визуализации
    wi::primitive::AABB worldAABB;    // AABB в мировых координатах
    
    bool isDirty;                     // Нужно пересчитать SDF
    std::vector<uint32_t> segmentIndices; // Какие сегменты влияют на этот тайл
    
    // === MESH ===
    uint32_t m_gridVertsX, m_gridVertsZ;  // Размеры сетки вершин
    float m_roadCellSizeX, m_roadCellSizeZ; // Размер ячейки
    bool m_meshDirty;
    uint32_t m_dirtyVertexFirst, m_dirtyVertexCount; // Диапазон для частичного апдейта
};
```

#### Ключевые методы:

```cpp
// ECS интеграция
void CreateSceneEntities(wi::scene::Scene &scene, const std::string &chunkName);
void DestroySceneEntities(wi::scene::Scene &scene);

// Mesh обновления
void UpdateMeshHeightsFromTerrain(wi::scene::Scene &scene, 
                                   SurfaceTerrain *terrain,
                                   const wi::primitive::AABB *modifiedArea);
void FlushMeshChanges(wi::scene::Scene &scene);

// Нормали
void RecalculateNormals(wi::scene::MeshComponent *meshComp);
void RecalculateNormalsPartial(wi::scene::MeshComponent *meshComp,
                               uint32_t minGX, uint32_t minGZ,
                               uint32_t maxGX, uint32_t maxGZ);

// Текстуры
void ApplyRoadTextures(wi::scene::Scene &scene,
                       const RoadTexturePaths &texPaths,
                       float textureScale);
```

---

### 5. **RoadTool** (редактор)

**Файл:** `src/headers/world/roads2/RoadTool.h`

Инструмент для интерактивного редактирования дорог (выделение, удаление, драг).

#### Операции:

```cpp
// Выделение
void OnClick(const wi::primitive::Ray& ray);
void OnRelease();
const RoadSelection& GetSelection() const;

// Удаление
void DeleteSelected();  // Удаляет выбранный сегмент или узел

// Delete-тул (edit mode 2): per-click удаление "среза" (см. DeleteSegmentSlice) +
// SHIFT+drag box-select — удаляет ВСЕ сегменты, чей AABB пересекает выделенный
// прямоугольник (XZ, без учёта Y — ловит мосты/тоннели на любой высоте).
void DeleteSegmentSlice(uint32_t pickedSegmentId);
void DeleteSegmentsInBox(const XMFLOAT3& worldMin, const XMFLOAT3& worldMax);

// Драг узлов
void StartNodeDrag(const RoadSelection& selection);
void UpdateNodeDrag(const XMFLOAT3& worldPos);
void EndNodeDrag();

// Драг контрольных точек Безье
void StartControlPointDrag(const ControlPointHit& hit);
void UpdateControlPointDrag(const XMFLOAT3& worldPos);
void EndControlPointDrag();

// Привязка к сетке (snap)
XMFLOAT3 GetSnappedCursorPos(const XMFLOAT3& rawWorldPos, bool shiftHeld);
```

**Box-select удаление (SHIFT+drag, GameState `case 2` в `HandleRoadSDFToolInput`).** Одиночный hover-pick (`RoadPicker::PickFromRay` → `DeleteSegmentSlice`) иногда не может зацепить сегмент — например «призрачный» визуальный обрывок, который ещё рендерится на SDF-поле, но уже выпал из графа (граф детерминированно пересобирается из **живых** сегментов при каждом `RebuildGraph`, поэтому расхождение возможно только если сам сегмент почему-то не попадает под обычный пик, а не из-за раздельного хранения). SHIFT+удержание ЛКМ в DELETE-режиме стартует драг прямоугольника (мировые XZ от точки нажатия до текущего курсора, гизмо — `viz::PolyFill` заливка + `viz::Polyline` контур, пульсирующий красный); отпускание ЛКМ коммитит: `RoadTool::DeleteSegmentsInBox` проходит **все** `m_segments` (включая нестандартные флаги/типы — не только `IS_MASTER_LANE`) и удаляет любой, чей `GetAABB()` пересекается с прямоугольником по X и Z (Y игнорируется — это top-down area-select, ловит и мосты/тоннели). Как и `DeleteSegmentSlice`, ручного `RebuildGraph()`/orphan-node surgery не делает — `RemoveSegment` помечает `m_graphDirty`, пересборка графа подхватывается автоматически в `Update()`. ESC во время драга отменяет без удаления.

**Снап к строящейся дороге (loop closure / self-join).** `GetSnappedCursorPos` сначала (приоритет 0) проверяет курсор против **текущей рисуемой ломаной** (`m_system->GetDrawingPreviewPoints()`) — причём не только против её **вершин**, но и против **рёбер** между ними (проекция курсора на отрезок), поэтому можно цепляться к **телу** строящейся дороги, а не только попадать точно в вершину. Исключается незакоммиченный сегмент: последняя вершина (= старт текущего сегмента) и последнее ребро (сразу за курсором) — иначе курсор «примёрз» бы сразу после клика. Радиус снапа — `max(nodeSnapRadius, laneWidth·2)` (≈ ширина дороги, не тесные 3 м), чтобы реально срабатывал. Затем уже идут построенные дороги (узлы → рёбра → параллель). 3-D дистанция → высотно-осознанно (мост не цепляет наземную точку под ним). Снап ставит `SnapMode::NODE` (та же подсветка/удержание высоты, что и узлы построенных дорог); на финише совпавшие старт/конец мерджатся `RebuildGraph`/`MergeCloseNodes` → петля замыкается.

#### Режимы редактирования узлов:

```cpp
enum class NodeEditMode {
    INDEPENDENT = 0,  // Каждый узел полосы движется отдельно
    LINKED = 1        // Master-узел тащит все параллельные узлы в синхроне
};
```

---

### 6. **RoadPicker** (система выбора)

**Файл:** `src/headers/world/roads2/RoadPicker.h`

Raycast-система для выбора сегментов и узлов.

```cpp
class RoadPicker {
public:
    static RoadPicker& Instance();
    
    // Ray-pick: AABB для сегментов, sphere для узлов
    RoadSelection PickFromRay(const XMFLOAT3& rayOrigin,
                              const XMFLOAT3& rayDir,
                              RoadSDFSystem& system);
    
    // Выбор контрольной точки Безье
    ControlPointHit PickControlPoint(const XMFLOAT3& rayOrigin,
                                     const XMFLOAT3& rayDir,
                                     RoadSDFSystem& system,
                                     float pickRadius = 2.5f);
    
    // Screen-space pick (преобразует в ray)
    RoadSelection PickFromScreen(const XMFLOAT2& screenPos,
                                 const XMMATRIX& viewProj,
                                 uint32_t screenWidth,
                                 uint32_t screenHeight,
                                 RoadSDFSystem& system);
};
```

---

### 7. **RoadSDFRenderer** (рендеринг GPU)

**Файл:** `src/headers/world/roads2/RoadSDFSystem.h` (класс RoadSDFRenderer)

Управляет вычислительными шейдерами для генерации SDF.

```cpp
class RoadSDFRenderer {
public:
    static void Initialize();
    static void Shutdown();
    
    // Обновление constant-буфера для CS
    static void UpdateConstantBuffer(wi::graphics::CommandList cmd,
                                     const RoadSDFConfig &config,
                                     const RoadSDFChunk &chunk);
    
    // Dispatch compute shader для генерации SDF
    static void DispatchSDFGeneration(wi::graphics::CommandList cmd,
                                      RoadSDFSystem &system,
                                      RoadSDFChunk &chunk);
    
    // Dispatch compute shader для генерации mesh
    static void DispatchMeshGeneration(wi::graphics::CommandList cmd,
                                       RoadSDFSystem &system,
                                       RoadSDFChunk &chunk,
                                       wi::graphics::GPUBuffer &vertexBuffer,
                                       wi::graphics::GPUBuffer &indexBuffer);
};
```

---

### 8. **RoadSDFConfig** (конфигурация)

```cpp
struct RoadSDFConfig {
    // === SDF ПАРАМЕТРЫ ===
    uint32_t chunkResolution = 256;    // Разрешение SDF-текстуры (256x256)
    float chunkWorldSize = 512.0f;     // Мировой размер тайла (512м x 512м)
    float sminK = 12.0f;                // Параметр smooth-min для SDF слияния
    
    // === СНАППИНГ И УЗЛЫ ===
    float nodeSnapDistance = 2.0f;     // Расстояние для слияния узлов
    
    // === ДОРОЖНЫЕ ПАРАМЕТРЫ ===
    float defaultRoadWidth = 6.0f;     // Ширина дороги по умолчанию (метры)
    float laneWidth = 3.0f;            // Ширина полосы (метры)
    uint32_t defaultLanesPerDir = 1;   // Полос в одну сторону
    float sidewalkWidth = 2.0f;        // Ширина тротуара
    float curbHeight = 0.15f;          // Высота бордюра
    float roadThickness = 0.2f;        // Толщина выдавливания
    float textureScale = 0.1f;         // Масштаб текстур
    
    // === MESH И РЕНДЕРИНГ ===
    uint32_t meshGridResolution = 256; // Разрешение mesh-сетки
    bool enableMeshGeneration = true;
    bool enableGradientTexture = true;
    bool enableDebugVisualization = true;
    
    // === КРИВИЗНА ===
    float curveSmoothness = 0.9f;      // Степень гладкости Catmull-Rom
    float edgeSharpness = 0.0f;        // Острота краёв
    float markingWidth = 0.0f;         // Ширина разметки
    
    // === ТЕРРЕЙН ===
    float terrainSmoothStrength = 0.35f; // Мощь микроскульптирования (0..1)
    uint32_t terrainSmoothPasses = 3;    // Кол-во проходов сглаживания
    float roadHeightOffset = 0.08f;      // Смещение высоты дороги
    
    // === ОПТИМИЗАЦИЯ ===
    uint32_t dragUpdateInterval = 3;   // Апдейт SDF каждые N кадров при драге
    uint32_t maxSegments = 4096;
    
    // === АЛГОРИТМЫ РИСОВАНИЯ ===
    DrawingAlgorithm drawingAlgorithm = DrawingAlgorithm::FREEFORM;
    float arcBendRadius = 30.0f;       // Радиус кривизны для ARC режима
    int circleSegmentCount = 32;       // Фасеты для круговой дороги
};
```

---

## Структура данных

### GPU Структуры

#### RoadSegmentGPU (размер: зависит от версии)

Структура, передаваемая на GPU для compute-шейдеров:

```cpp
struct RoadSegmentGPU_v2 {
    float4 data0;  // xy = start XZ, zw = end XZ
    float4 data1;  // xy = control1 XZ, zw = control2 XZ
    float4 data2;  // x = width, y = curveStrength, z = roadType, w = flags
    float4 data3;  // x = startY, y = endY, z = ctrl1Y, w = ctrl2Y
    float4 data4;  // x = startNodeID, y = endNodeID, z = reserved, w = reserved
};
```

#### RoadNodeGPU

```cpp
struct RoadNodeGPU {
    float4 positionAndType;    // xyz = position, w = node type
    float4 connectionData;     // x = connection count, y = total width, z,w = reserved
};
```

---

## Рабочий процесс

### 1. Инициализация системы

```cpp
RoadSDFSystem roadSystem;
RoadSDFConfig config;
config.chunkResolution = 256;
config.chunkWorldSize = 512.0f;

roadSystem.Initialize(scene, config);
roadSystem.SetTerrainGenerator(terrainPtr);
```

### 2. Рисование дороги (FREEFORM режим)

```cpp
// Начало рисования
roadSystem.BeginRoadDrawing(RoadType::ASPHALT, 2);  // 2 полосы

// Добавление опорных точек (клики мышкой)
roadSystem.AddDrawingPoint(XMFLOAT3(10, 100, 20));
roadSystem.AddDrawingPoint(XMFLOAT3(20, 100, 50));
roadSystem.AddDrawingPoint(XMFLOAT3(40, 100, 80));

// Регулировка кривизны (колесо мыши)
roadSystem.AdjustDrawingCurvature(0.1f);  // Увеличить кривизну

// Завершение рисования
uint32_t roadID = roadSystem.FinishRoadDrawing();
```

### 3. Обновление системы

```cpp
// Каждый кадр в Update()
wi::graphics::CommandList cmd = wi::graphics::GetDevice()->BeginCommandList();
roadSystem.Update(cmd);
```

### 4. Редактирование дорог (RoadTool)

```cpp
RoadTool editor;
editor.Initialize(&roadSystem, terrainPtr);

// Клик на дороге
wi::primitive::Ray ray = CalculateRayFromMouse();
editor.OnClick(ray);

// Отпуск мыши
editor.OnRelease();

// Если выбран узел, начать драг
if (editor.HasSelection()) {
    editor.StartNodeDrag(editor.GetSelection());
    
    // При движении мыши
    XMFLOAT3 snappedPos = editor.GetSnappedCursorPos(mouseWorldPos, shiftHeld);
    editor.UpdateNodeDrag(snappedPos);
    
    // При отпуске
    editor.EndNodeDrag();
}

// Удаление выбранного
if (keyDelete) {
    editor.DeleteSelected();
}
```

### 5. Синхронизация с террейном

```cpp
// Когда террейн изменился
wi::primitive::AABB modifiedArea = GetTerrainModifiedArea();
roadSystem.OnTerrainModified(modifiedArea);

// Система автоматически:
// 1. Отметит затронутые чанки как dirty
// 2. Обновит высоты mesh-вершин
// 3. Пересчитает нормали
// 4. Сгладит террейн под дорогами
```

---

## Алгоритмы рисования

### 1. FREEFORM (по умолчанию)

**Описание:** Многоточечная полилиния с сглаживанием Catmull-Rom.

**Процесс:**
1. Пользователь кликает N точек
2. Система строит N-1 кривых Безье (Catmull-Rom интерполяция)
3. Каждая кривая генерирует один или несколько RoadSegment

```cpp
std::vector<RoadSegment> GenerateSegmentsFromPoints(
    const std::vector<XMFLOAT3> &points,
    RoadType type, float width, uint32_t roadID
);
```

**Параметры:**
- `curveSmoothness` (0..1) — степень гладкости, регулируется колесом мыши

### 2. ARC (дуговой режим) — **основной режим по умолчанию**

**Описание:** Многоточечная ломаная (как FREEFORM), но углы — прямые отрезки, соединённые **круговым филетом фиксированного радиуса** (стиль Workers & Resources). `DrawingAlgorithm::ARC` теперь дефолт в `RoadSDFConfig` и в комбобоксе ALGORITHM (вместо FREEFORM).

**Процесс (`GenerateArcSegments`):** для каждого внутреннего угла `[A,C,B]` ставятся точки касания `T1/T2` на расстоянии `tanLen` от `C` вдоль рёбер; отрезок `T1→T2` — кубический безье-филет.

**Минимальный радиус (анти-самопересечение).** `R = max(m_arcRadius, minRadius)`, где `minRadius = fullRoadWidth·2/3` (полная ширина = `laneCount·laneWidth`; для 2 полос / 6 м → **4 м**). Внутренняя кромка поворота не может «вывернуться», т.к. радиус центрлинии всегда > полуширины.

**Фикс инверсии филета.** `tanLen` зажимается длиной ребра (`≤ 0.45·min(edgeIn,edgeOut)`), но плечо безье берётся из **эффективного** радиуса `effR = tanLen/tan(α/2)`, а НЕ из сырого `R`. Иначе при упоре `tanLen` в клэмп растущий `R` продолжал раздувать плечо → контрольные точки уходили за касательные → филет «выворачивался назад» (баг «после радиуса 12 скругление идёт в обратную сторону»).

```cpp
std::vector<RoadSegment> GenerateArcSegments(
    const std::vector<XMFLOAT3> &points,
    RoadType type, float width, uint32_t roadID
);
```

**Параметры:**
- `m_arcRadius` — радиус филета (Ctrl+колесо), снизу ограничен `minRadius`, **сверху — `MaxUsefulArcRadius()`**.

**Верхний клемп радиуса (`MaxUsefulArcRadius`).** `tanLen=min(R·tan(α/2), min(capIn,capOut))` насыщается по длине рёбер, поэтому `AdjustArcRadius`/`SetArcRadius` клампят `m_arcRadius` к `MaxUsefulArcRadius()` — для **текущей** геометрии (placed points + phantom) это `max` по углам от `min(capIn,capOut)/tan(α/2)` (радиус, на котором филет упирается в ребро). Дорога полностью замирает только когда **все** углы насыщены → берётся максимум; тост показывает `(max)` при достижении предела.

Два жёстких ограничения убирают «бесконечный» рост числа в уведомлениях (баг «дорога уже одна дуга, а метраж растёт»):
- **Абсолютный потолок `RoadSDFConfig::arcRadiusMax` (по умолчанию 500 м).** У пологого угла `tan(α/2)` крошечный → сырой геометрический предел `edge/tan(α/2)` — тысячи метров, хотя визуально дорога уже не меняется. Финальный результат клампится к `[minRadius, arcRadiusMax]`, поэтому колесо (и тост `Arc radius: N m`) не растёт за потолок.
- **Конечный fallback вместо прежнего `2000`.** Когда ни один внутренний угол не ограничивает (прямой превью из 2 точек, либо только near-straight углы), потолок = **длина самого длинного нарисованного ребра** (филет не может быть полезнее ребра, на котором стоит), а не безусловное число. Порог near-straight приведён к `0.01` рад — как в `GenerateArcSegments`.

> Не добавляет персистентного состояния: `m_arcRadius` — транзиентное состояние инструмента, `arcRadiusMax` — глобальный конфиг. Сериализация не меняется.

### 3. CIRCLE (круговой режим)

**Описание:** Создание круговой дороги из центра + точки радиуса.

**Процесс:**
1. Первый клик — центр круга
2. Второй клик — точка на окружности (определяет радиус)
3. Генерируется замкнутая полилиния (polygon)

```cpp
std::vector<RoadSegment> GenerateCircleSegments(
    const std::vector<XMFLOAT3> &points,
    RoadType type, float width, uint32_t roadID
);
```

**Параметры:**
- `circleSegmentCount` — количество фасетов многоугольника

---

## Рендеринг и GPU

### Compute Shaders

#### RoadSDF Generation CS

**Задача:** Генерация SDF текстуры для одного чанка.

**Input:**
- `SegmentBuffer` — структурированный буфер всех RoadSegment
- `segmentIndices[]` — какие сегменты влияют на этот чанк
- `config` — constant buffer с параметрами

**Output:**
- `sdfTexture` — R32F текстура SDF

**Алгоритм:**
```
Для каждого пикселя в SDF-текстуре:
  1. Преобразовать пиксель → мировая позиция
  2. Для каждого сегмента:
     - Вычислить расстояние до кривой Безье
     - Применить smooth-min (sminK параметр)
  3. Записать SDF значение (отрицательное внутри дороги)
```

#### Mesh Generation CS

**Задача:** Генерация вершин mesh-сетки дороги из SDF.

**Input:**
- `sdfTexture` — генерируемая SDF текстура
- `terrainHeightData` — высоты террейна

**Output:**
- `vertexBuffer` — вершины с позициями и нормалями
- `indexBuffer` — индексы треугольников

**Алгоритм:**
```
Для каждой вершины сетки:
  1. Вычислить высоту из террейна + roadHeightOffset
  2. Вычислить нормаль через gradient SDF
  3. Если point on road: применить микроскульптирование
```

### Material System

Дороги используют шейдеры с текстурами:

```cpp
struct RoadTexturePaths {
    std::string albedo;           // Diffuse map (DDS)
    std::string normal;           // Normal map (DDS)
    std::string displacement;     // Displacement map (DDS)
    std::string surface;          // Roughness/Metalness/AO (DDS)
};
```

#### Конфиг текстур — `resources/config/roads.json`

Пути к текстурам дорог **не хардкодятся** (раньше лежали в `GameState::RoadSDFSystemInit`). Загрузка — `socrep::roads::LoadRoadTextureConfig(config)` (объявлена в `RoadSDFSystem.h`, реализация в `RoadSDFSystem.cpp`), вызывается из `RoadSDFSystemInit` **до** `Initialize`.

```jsonc
{
  "texture_scale": 1.0,
  "global": {                    // слоты материала дорожного чанка (ApplyRoadTextures)
    "albedo": "resources/textures/roads/$QUALITY/asphalt_albedo.dds",
    "normal": "...", "surface": "...", "displacement": "...",
    "roadmark_albedo": "...",    // текстура разметки (OCCLUSIONMAP)
    "intersection_normal": "...", "intersection_surface": "..."
  },
  "types": {                     // покрытие по типу дороги; ключи = имена RoadType
    "ASPHALT": { "albedo": "...", "normal": "...", "surface": "..." },
    "GRAVEL":  { ... }           // DIRT / CRUSHED / PANEL / COBBLESTONE / CONCRETE — пустые
  }
}
```

- **Токен `$QUALITY`** остаётся в строке до момента реальной загрузки текстуры и разворачивается через `ResolveQuality()` в двух местах: `RoadSDFChunk::ApplyRoadTextures` (глобальные слоты) и `RoadSDFSystem::BuildRoadTypeTextureBuffer` (per-type). Раньше папка качества склеивалась в `GameState` один раз навсегда — теперь смена `texture_quality` подхватывается при следующей пересборке материала/буфера. Путь без токена берётся как есть (гравий пока лежит в корне `roads/`).
- **Дефолты встроены в загрузчик** и пишутся ДО парсинга: нет файла / нет секции / нет поля → остаётся прежнее значение, игра не падает (лог Warning/Error).
- Ключи `types` обязаны совпадать с именами `RoadType`; тип без `albedo` рендерится глобальным `BASECOLORMAP` (именно поэтому незаполненные типы выглядели асфальтом).
- Персистентного состояния не добавляет — сериализация не меняется.

---

## Взаимодействие с инструментами

### RoadTool Integration

RoadTool работает как фасад над RoadSDFSystem:

```
UI Input
   ↓
RoadTool (OnClick, UpdateNodeDrag и т. д.)
   ↓
RoadPicker (raycast)
   ↓
RoadSDFSystem (UpdateSegment, RebuildGraph)
   ↓
RoadGraph (обновление топологии)
   ↓
SurfaceTerrain (микроскульптирование)
```

### Graph Changed Callback

После `RebuildGraph()`, система вызывает callback:

```cpp
roadSystem.SetGraphChangedCallback([]() {
    // Например, перестроить дорожные соединения зданий
    BuildingRoadConnector::UpdateAllBuildings();
});
```

---

## Оптимизация производительности

### 1. Drag Throttle (DragThrottle)

**Проблема:** Во время драга узла SDF пересчитывается каждый кадр (дорого).

**Решение:** Throttle режим

```cpp
editor.StartNodeDrag(selection);
roadSystem.SetDragThrottle(true);  // Включить throttle

// SDF обновляется только каждые dragUpdateInterval кадров
while (dragging) {
    editor.UpdateNodeDrag(cursorPos);
    roadSystem.Update(cmd);  // Throttled Update
}

roadSystem.SetDragThrottle(false);  // Выключить throttle
editor.EndNodeDrag();
```

**Параметры:**
- `dragUpdateInterval` — апдейт SDF каждые N кадров (по умолчанию 3)
- Граф НЕ пересчитывается во время drag (пересчет при `EndNodeDrag`)

### 2. Chunked SDF

**Идея:** Одна большая SDF-текстура может быть затратной. Вместо этого:

- Одна глобальная текстура (или несколько чанков)
- Каждый чанк покрывает 512м x 512м мира
- Грязные чанки пересчитываются incrementally

```cpp
std::unique_ptr<RoadSDFChunk> m_globalChunk;

void MarkChunksDirty(const wi::primitive::AABB &affectedArea);
void UpdateDirtyChunks(wi::graphics::CommandList cmd);
```

### 2b. Адаптивное разрешение SDF (плотность текселей)

Единая глобальная SDF-текстура растягивается на **весь** террейн, поэтому при фиксированном `chunkResolution` плотность текселей падает с ростом карты. Карта высот 2048px при `xzScale=4`/`meshDownsample=2` даёт мир **~8184 м**; на 4096 текселях это лишь **~2 м/тексель** → дорога 6 м занимает <3 текселей, её SDF-ядро тоньше текселя → поле читается **рваной пунктирной линией** (а на огромных картах дорога буквально рвётся).

**Фикс:** `RebuildGlobalChunk` выводит `chunkResolution` из размаха **покрытия** (не всей карты), держа `sdfTargetMetersPerTexel` (≈1 м/тексель), с клэмпом `[sdfMinResolution, sdfMaxResolution]` (округление до кратного `ROAD_SDF_GROUPSIZE`). Поля в `RoadSDFConfig` (`sdfAdaptiveResolution`/`sdfTargetMetersPerTexel`/`sdfMin/MaxResolution`). Пересчитывается и при `RebuildTerrain` (смена `xzScale`). Чтобы оплатить рост VRAM, `sdfBlendTexture` (хранит только скаляр `jb∈[0,1]`) — `R16G16B16A16_FLOAT` вместо `RGBA32F` (вдвое легче; 4 канала под `RWTexture2D<float4>`). Основная `sdfTexture` остаётся `RGBA32F` (точность упаковки height+type в G). `sdfMaxResolution=8192` ≈ 2.1 ГБ — потолок VRAM.

### 2c. bbox-fit покрытия SDF/меша (память ∝ дорогам, не карте)

Глобальный SDF/меш покрывает не весь террейн, а **bounding box всех дорог + pad**, поэтому VRAM трекает площадь дорог, а не размер карты (пустые поля не оплачиваются). Ключевое: `worldAABB` чанка **выравнивается по сетке вершин террейна** (`RebuildGlobalChunk`: snap наружу к кратным `meshXZScale` от `m_terrainWorldAABB._min`), поэтому дорожный меш остаётся точным подгридом террейна (вершины совпадают 1:1 → дорога по-прежнему льнёт к рельефу), а CS/dirty-rect/мосты/UV — всё считается от `worldAABB`, так что больше ничего трогать не надо. Меш строится подгридом (`terrainMeshVertsX/Z` из размаха), поэтому ужимается и геометрия.

- `ComputeRoadCoverageAABB(pad)` — union AABB не-туннельных сегментов + pad, клэмп к террейну; пусто → маленький дефолт-бокс в центре (пустая карта ≈ 40 МБ вместо 1.7 ГБ).
- `MaybeRefitChunkToRoads()` (в `Update`, после `RebuildGraph`, при `m_gpuBufferDirty` и НЕ во время рисования/драга): дёшево считает bbox; **перестраивает чанк только при росте за пределы покрытия** (гистерезис: триггер по `kRoadCoverMargin`, ребилд с `kRoadCoverRefitPad`) или сильной усадке. Перестройка пересоздаёт ECS-сущности чанка → меняется material entity и AABB, поэтому следом `RebuildAllStructuralVisuals()` пере-эмитит deck-ленты мостов (их UV/материал запечены от чанка; `RebuildVisual` идемпотентен через `DestroyVisual`).
- Сохранения не трогаем: покрытие детерминированно из сегментов (на загрузке рефит восстановит его сам).
- Для очень больших карт с дорогами «по всей площади» bbox = вся карта (экономии нет) — там правильное решение чанкинг (§2d).

### 2d. Фикс-грид чанкинг (память только там, где дороги; швы через apron)

`sdfChunkingEnabled` (в `RoadSDFConfig`) переключает на сетку тайлов фикс-размера: `m_globalChunk` (один) → `std::unordered_map<uint64_t, unique_ptr<RoadSDFChunk>> m_chunks`. SDF-текстура аллоцируется **только для тайлов, где есть дороги** → два города в разных углах (или тонкое шоссе через карту) платят только за занятые тайлы, не за их прямоугольную оболочку.

**Швы без артефактов (apron).** Геометрия тайлов — стык-в-стык (общие граничные вершины, без z-fight). Текстура тайла покрывает `тайл + apron` (`ChunkTextureAABB`); CS (видит **все** сегменты) заполняет кайму продолжением дороги соседа. UV меша мапит геометрию в покрытие текстуры (`sdfWorldAABB`), поэтому билинейная выборка у кромки достаёт реальные тексели каймы. Соседние текстуры перекрываются на `2×apron` с идентичным SDF → бесшовно.

**Ключевые сущности:**
- `RoadSDFChunk` несёт `worldAABB` (геометрия) + `sdfWorldAABB` (покрытие текстуры = геом+apron) + **свой** dirty-rect (`sdfDirtyRectValid`+min/max). `DispatchSDFGeneration` берёт разрешение/AABB/rect из чанка (`sdfTexture.desc.width`), не из системы.
- `ChunkCoordX/Z` / `ChunkKey` / `ChunkTileAABB` / `ChunkTextureAABB` — сетка (origin = `m_terrainWorldAABB._min`, шаг `m_chunkTileWorld`, кратный `meshXZScale` → меш тайла = точный подгрид террейна).
- `EnsureChunksForRoads()` (в `Update` при изменении дорог, не в чанкинг-офф): по AABB не-туннельных master-сегментов (+margin с apron) собирает занятые тайлы, создаёт недостающие (`BuildChunkObject(geom, tex, res=texSpan/target)`), удаляет опустевшие.
- `BakeChunk(chunk)` — пер-чанковый бейк (барьеры→clear-if-full→`DispatchSDFGeneration`→барьеры→синк дескрипторов в **свой** материал). `UpdateDirtyChunks` грузит узлы графа **один раз** и циклом печёт дирти-чанки.
- `ActiveChunks()` — единый итератор ({m_globalChunk} в офф, либо все тайлы); используется в `Update`/`OnTerrainModified`/`Shutdown`/`SetShaderDebugMode`/`UploadRoadTypeTextureBuffer`/`SetConfig`/`DrawChunks`. Запрос по позиции — `ChunkAtWorld`.
- `MarkChunksDirty` в чанкинге помечает перекрытые тайлы на **полный** ре-бейк (тайлы малы, dirty-rect не нужен).

**Пер-чанковый junction-blend (стадия 4).** Скрытие UV-шва на перекрёстках работает и в чанкинге: у каждого тайла **свой** road-type буфер (`RoadSDFChunk::roadTypeBuffer`) = копия общих per-type индексов (0..6) + `entry[7]` = blend-индекс **этого** тайла. `UploadRoadTypeTextureBuffer` в чанкинге заливает буфер на тайл и ставит `userdata.w` материала тайла; одиночный режим — прежний общий буфер. (Перф-резерв: CS тайла пока перебирает **все** сегменты; пер-чанковый `segmentIndices`-куллинг — будущая оптимизация, на корректность не влияет.)

**Мосты в чанкинге (стадия 4).** Deck-лента берёт материал/покрытие **тайла, в котором лежит** (по середине сегмента): `GetRoadMaterialEntityAt(pos)`/`GetRoadChunkAABBAt(pos)`. При изменении набора тайлов `EnsureChunksForRoads` зовёт `RebuildAllStructuralVisuals()` — мост, построенный в `OnSegmentAdded` до создания своего тайла (fallback), пере-эмитится с корректным тайлом. Мост короче тайла (обычный случай) — точно; мост, перекрывающий полную границу тайла, сэмплит один тайл+apron (редкий edge-case).

Сохранения не меняются (тайлы детерминированно пересобираются из сегментов на загрузке). Отладка пересечений — `g_sdfChunkDiag` (§ `LogChunkCrossings`). Низкоуровневый флаг — `RoadSDFConfig::sdfChunkingEnabled` (выводится из `sdfCoverageMode`, см. §2e).

### 2e. Три режима покрытия (`SdfCoverageMode`) + per-chunk slice count (фикс VRAM)

**Выбор стратегии покрытия** — `RoadSDFConfig::sdfCoverageMode` (источник истины; `sdfChunkingEnabled` нормализуется из него = `CHUNKED`):
- **`STATIC_FULL_MAP`** — один чанк сразу на **всю карту**, размер фиксируется при инициализации (`RebuildGlobalChunk(m_terrainWorldAABB)`) и **не рефитится** → постоянное, предсказуемое потребление VRAM (исходное поведение). `MaybeRefitChunkToRoads` в этом режиме покрытие не трогает, только пере-аллоцирует при смене числа слоёв (появился/исчез мост).
- **`PARTIAL_EXPANDING`** — один чанк по bbox дорог (+pad), растёт/сжимается (§2c).
- **`CHUNKED`** — сетка тайлов (§2d, дефолт).

Переключение в рантайме — `RoadSDFSystem::SetCoverageMode(mode)` (комбо-кнопки **SDF COVERAGE** в окне ROAD DEBUG): сносит текущие чанки и пересобирает под новый режим через `RebuildCoverageForMode()` (общий хвост `SetTerrainGenerator`), затем `RebuildAllStructuralVisuals()`. Покрытие детерминированно из сегментов → сохранения не меняются (режим — глобальная настройка, не персистится).

**Фикс VRAM: per-chunk число array-слоёв (+ динамический стэк мостов).** SDF-текстура — `Texture2DArray`: слой 0 = земля, слой 1+ = мосты по **stack-band** (`ComputeStructBand` = `1 + число мостов, пересекающих сегмент в XZ и идущих НИЖЕ`; одиночный мост → band 1, мост-над-мостом → band 2/3/…). Раньше **каждый** чанк аллоцировал `array_size = sdfLayerCount (=2)` и диспатчился с `Z = sdfLayerCount`, поэтому на безмостовых сетях слой 1 был пустым, но занимал **столько же VRAM, сколько слой 0** → ровно ×2 (именно это превратило исходные ~1.5 ГБ в ~3 ГБ). Теперь:
- `RequiredSdfLayers(regionXZ)` → `1`, либо `1 + max(ComputeStructBand)` среди `IS_BRIDGE`-сегментов, пересекающих регион (клэмп к `sdfLayerCount=5`). `RebuildGlobalChunk`/`BuildChunkObject` задают `array_size` из неё → доп.слои под стэк аллоцируются **только в чанках с реальным мост-над-мостом** (без стэка чанк с мостом — ровно 2 слоя).
- `DispatchSDFGeneration` диспатчит `Z = chunk.sdfTexture.desc.array_size` (НЕ глобальный `sdfLayerCount`) — ground-only чанк диспатчит только слой 0, сегменты других band (`segBand==slice`) просто не пишутся.
- Появление/исчезновение моста (или стэка) над чанком меняет требуемое число слоёв → `EnsureChunksForRoads` пересоздаёт тайл (`relayered`), `MaybeRefitChunkToRoads` — одиночный чанк. Смена band у **уже стоящей** деки без смены числа слоёв ловится `BridgeBandSignatureChanged()` → `RebuildAllStructuralVisuals()`.
- Итог: ~×2 экономии VRAM на безмостовых дорогах; одиночные мосты = 2 слоя (как раньше); стэк платит за слой ровно там, где стоит. Правило клиренса (мост-над-мостом ≥ `minBridgeClearanceM=6м`, иначе запрет постройки) — в [CLAUDE_BRIDGES.md](CLAUDE_BRIDGES.md).

### 3. Partial Mesh Updates

Вместо полной пересчета всей mesh-сетки:

```cpp
struct RoadSDFChunk {
    bool m_meshDirty;
    uint32_t m_dirtyVertexFirst;    // Начальный индекс грязного диапазона
    uint32_t m_dirtyVertexCount;    // Кол-во грязных вершин
};

void FlushMeshChanges(wi::scene::Scene &scene);  // Апдейт только грязного диапазона
```

### 4. Terrain Smooth Integration

Вместо полного пересчета террейна, используется микроскульптирование:

```cpp
float terrainSmoothStrength = 0.35f;  // 0..1, низкое значение = только микро-бугры
uint32_t terrainSmoothPasses = 3;     // Несколько проходов Гаусса
```

### 4a. Гравийная обочина (терекстура, SurfaceTerrain special material)

`SmoothTerrainUnderSegments` (тот же проход, что и микросглаживание) дополнительно красит
гравий (`SPECIAL_GRAVEL`, см. CLAUDE_TERRAIN.md §5b) вдоль centerline через
`PaintMaterialInArea` — независимо от сглаживания высоты, отдельным (более редким) набором
арк-семплов: `paintRadius = halfWidth + terrainShoulderPaintWidth`, шаг сэмплирования —
`max(paintRadius, 1.0)` м (соседние CIRCLE-стемпы с шагом ≤ радиуса перекрывают друг друга без
дыр, но не переусердствуют — сама дорога рисуется отдельным SDF-мешем поверх, так что плотность
именно ПОД дорогой не важна, важен только выступ-«обочина» за её пределами). Терраин никогда не
красит гравий процедурно — только эта дорожная логика и ручная кисть.

```cpp
bool  terrainShoulderPaintEnabled  = true;
float terrainShoulderPaintWidth    = 1.5f;  // доп. радиус сверх half road width (м)
float terrainShoulderPaintStrength = 1.0f;  // 0..1 сила на стемп
```

---

## Junction patch — заплатка по форме стыка SDF

**Проблема.** UV дорожной поверхности (`U1` = длина дуги ближайшего сегмента, `V1` = его боковое смещение) непрерывна только **внутри одной** дороги. На пересечении принадлежность текселя перескакивает между рукавами → текстура закручивается (классический артефакт SDF-перекрёстка: «волны» в центре).

**Решение (без отдельного меша, целиком в CS+PS).** Форму заплатки задаёт **сам SDF**, а не радиус. Владелец текселя выбирается в CS сравнением `segDist`, поэтому:

| Признак | Смысл | Для чего |
|---|---|---|
| `\|d₁ − d₂\| ≈ 0` | **SDF-медиаль** между двумя разными дорогами = буквально поверхность разрыва UV | узкая органическая **лента**, на которой (и только на ней) текстуры перетайливаются |
| `d₂ < 0` | тексель лежит **внутри второй дороги тоже** = точная область перекрёстка | гасит бордюр/тротуар/разметку ровно по контуру пересечения |

Круг из кластеризации остался только **внешним гейтом** (чтобы лента не поползла вдоль двух параллельно идущих дорог), формой он больше не является. Раньше круг был грубой оценкой «где-то тут UV плохая» и накрывал массу совершенно чистой дороги — читалось как большой штамп поверх перекрёстка.

### CPU: `RoadGraph::UpdateGPUBuffer` — кластеризация перекрёстков

Граф строится из **traffic-полос**, поэтому один физический перекрёсток даёт целую **решётку** узлов (по узлу на каждое пересечение полос: 6×2 полосы → 12 узлов в полосе 3×15 м). Если загружать их по одному, CS ставит несколько перекрывающихся дисков с прыгающим якорем UV — та самая закрутка, которую диск должен скрывать. Узлы **кластеризуются в одну** запись:

- **Связная (single-linkage) кластеризация через union-find**, а не агломерация вокруг центроида: `i` и `j` объединяются, если расстояние ≤ `max(link_i, link_j)`, `link = fullWidth·0.6` (мин. 2 м). Центроид вытянутой решётки узлов широкой дороги отстоит от крайних рядов дальше любого пер-узлового радиуса — именно поэтому центроидная версия рвала перекрёсток неравнозначных дорог на **несколько** заплаток. Транзитивная связность проходит решётку целиком при любой конфигурации.

```cpp
struct RoadNodeGPU {           // 32 байта
    float4 positionAndType;    // xyz = ЦЕНТР перекрёстка (центроид кластера)
    float4 junctionData;       // x = rFull (jb=1 внутри), y = rFade (jb=0 снаружи),
                               // z = ориентация патча (рад), w = размер тайла (м)
};
```

- **Радиус — из ДВУХ самых широких РАЗНЫХ дорог кластера** (`w1`, `w2`): область перекрёстка — прямоугольник `w1×w2`, его описанный радиус `rCore = 0.5·√(w1² + w2²)`. Итог: `rFull = max(spread + tile·0.5, rCore)·1.03`, `rFade = rFull + max(tile·0.5, 0.75)`. Считать радиус от одной «самой широкой» дороги нельзя: на 6-полосная × 2-полосная это давало ~13 м вместо нужных ~9.5 и заплатка уезжала далеко по узкой дороге.
- **Ширина считается по всей проезжей части:** рёбра графа — полосы, у них `width` = одна полоса, поэтому берётся `width·laneCount`. У каждого узла хранится список рукавов `(roadID → полная ширина)`, объединяемый по кластеру.
- **Ориентация и тайл** — от **доминирующего master-сегмента** (самый широкий, проходящий через центроид; при равенстве — с меньшим индексом → стабильно между перестройками графа). Пешеходные/зебры/мосты/тоннели из кандидатов на доминирование исключены. `tile = master.width / laneCount` = ширина полосы — ровно период тайлинга дорожной UV.
- **Заплатки гарантированно не пересекаются.** Финальный проход сливает любые два круга с `d < rFade₁ + rFade₂` в минимальный охватывающий круг (UV-кадр наследуется от более широкой дороги), итеративно до отсутствия пересечений. Владельца текселя CS выбирает по минимальному `d/rFade`; на перекрытии двух кругов этот выбор переключается вдоль медианы — и два штампа «съезжают» друг относительно друга. Непересекающиеся круги убирают отказ **по построению**: точка внутри круга доказуемо вне всех остальных (`d_j ≥ d_ij − d_i ≥ rFade_j`).

### GPU: `roadSDF_generateCS` → `outputSDF2`

В основном цикле по мастер-сегментам дополнительно трекаются **две ближайшие дороги** (по `roadID`, не по сегменту: соседние сегменты одной дороги иначе дали бы ложную «вторую дорогу»). Маски **не** запекаются — хранится сырое `d₂`, потому что `d₁` у PS уже есть (`sdfSample.r`), а это освобождает канал под тип покрытия:

| Канал | Содержимое | Выборка |
|---|---|---|
| `R` | `d₂` — SDF ближайшей дороги с **другим** `roadID`, метры (`ROAD_JUNCTION_FAR = 500` = нет такой). Гейт от кластеров вложен сюда аддитивно: `d₂ + (1−gate)·30 м` | linear |
| `G/B` | аффинная координата (U, V) **в тайлах** относительно центра перекрёстка: `U = dot(rel,dir)/tile`, `V = −dot(rel,perp)/tile` (знак согласован с `V = −signedLateral/width + 0.5`). Значения малы → без потерь в fp16 | linear |
| `A` | `jt1 + jt2·8` — типы **ближайшей** и пересекающей дорог (макс. 54; больше → данных нет, напр. заливка `ClearUAV`) | **POINT** (тип не интерполируем) |

> `sdfBlendTexture` очищается значением `ROAD_JUNCTION_FAR`, а не нулём: ноль означал бы «вторая дорога проходит ровно здесь» и штамповал бы маски по всей нетронутой площади.

### GPU: `roadSDF_renderPS`

Все три маски выводятся из пары `(d₁, d₂)`, обе величины линейно интерполируются → границы гладкие:

```hlsl
float dGap   = max(jd2 - d1, 0);                             // 0 на медиали
float jbTex  = 1 - smoothstep(0.4*h, h, dGap);               // лента ремонта UV
float jbZone = 1 - smoothstep(-1, 0, jd2);                   // область перекрёстка
float jbType = (jType2 != roadType) ? 0.5*(1 - smoothstep(0, h, dGap)) : 0;
```
- **`jbTex`** — только здесь `albedo`/`normal`/`surface` пересэмплируются по `patchUV = float2(jUV.y, jUV.x)·texScale` (раскладка та же, что у `roadUV1`); для нормали строится **свой** TBN (`TBN_patch`) из производных `jUV`.
- **`jbZone`** — гасит `curbMask`/`sidewalkMask`/разметку. Затемнённые края дороги доходят **до самого контура перекрёстка**.
- **`jbType`** — кроссфейд к покрытию пересекающей дороги (асфальт ↔ гравий/бетон/грунт): её `albedo`/`normal`/`surface` берутся из того же per-type буфера по индексу `jType2` и сэмплятся по `patchUV`. Диапазон `0..0.5`, потому что PS всегда рисует ближайшую дорогу (`d₁ ≤ d₂`): на медиали 50/50, а зеркальная половина приходит с другой стороны. Если у второго типа текстур нет (`albedoIdx < 0`), `jbType` обнуляется — иначе перекрёсток выцветал бы в белый фолбэк.

Без `jbType` граница покрытий шла бы по **point**-сэмплу `roadType` — ступеньками в один тексель SDF (≈1 м).

> **Критично: базовый тип берётся из `jt1`, а НЕ из `roadType` основной SDF** (`coverageType = jValid ? jType1 : roadType`). `bestType`, который упаковывается в основную SDF, выбирается **tie-preferred** правилом мостов (`kTieEps = 0.5 м` + «предпочесть нижнюю дорогу»), а вес смешивания считается из RAW `d₁/d₂`. В полосе ±0.5 м вдоль медиали (где высоты двух наземных дорог почти равны и сравнение шумит) владелец скачет по текселям, из-за чего в отдельных текселях выполнялось `jType2 == roadType` → смешивание там обнулялось. Это и была **мозаика ровно в один тексель** на стыке покрытий. Пара `(jt1, jt2)` приходит из одного RAW-трекинга, что и вес → рассогласования нет. Побочный бонус: `jt1` не проходит через упаковку `intH + type·0.01 + fracH·0.001`, поэтому исчезает и старый класс артефактов «случайные квадраты чужого типа».

> Известное ограничение: фаза тайлинга ленты не привязана к фазе главной дороги (абсолютный `U` в тайлах — сотни единиц, не помещается в fp16-текстуру блендов). Разрыв не исчезает полностью, а размазывается по ширине ленты. Точная привязка потребовала бы хранить `U mod (1/texScale)` и форсировать ре-бейк SDF при смене `textureScale`.

> Сериализация не меняется: буфер узлов детерминированно пересобирается из сегментов (`UpdateDirtyChunks` → `MarkGpuBufferDirty` + `UpdateGPUBuffer`), персистентного состояния патч не добавляет.

---

## Пример полного workflow

```cpp
// === ИНИЦИАЛИЗАЦИЯ ===
RoadSDFSystem roads;
RoadSDFConfig config;
roads.Initialize(scene, config);
roads.SetTerrainGenerator(terrain);

RoadTool editor;
editor.Initialize(&roads, terrain);

// === ГЛАВНЫЙ ЦИКЛ ===
while (appRunning) {
    // Обработка ввода
    if (mouseClicked) {
        Ray ray = GetMouseRay();
        editor.OnClick(ray);
    }
    
    if (hasSelection && mouseDragging) {
        roads.SetDragThrottle(true);
        
        XMFLOAT3 snapped = editor.GetSnappedCursorPos(mousePos, shiftHeld);
        editor.UpdateNodeDrag(snapped);
    }
    
    if (mouseReleased) {
        editor.OnRelease();
        roads.SetDragThrottle(false);
    }
    
    // Удаление
    if (deletePressed) {
        editor.DeleteSelected();
    }
    
    // Рисование новых дорог
    if (drawMode) {
        if (clickOneTerrain) {
            roads.BeginRoadDrawing(RoadType::ASPHALT, 2);
        }
        
        if (clickAddPoint) {
            roads.AddDrawingPoint(snappedPos);
        }
        
        if (wheelRotated) {
            roads.AdjustDrawingCurvature(wheelDelta);
        }
        
        if (rightClick) {
            roads.FinishRoadDrawing();
        }
    }
    
    // UPDATE
    wi::graphics::CommandList cmd = device->BeginCommandList();
    roads.Update(cmd);
    
    // DRAW
    DrawRoads();
    DrawDebugViz();
    
    device->SubmitCommandList(cmd);
}
```

---

## Интеграция с BuildingRoadConnector

После `RebuildGraph()`, система может уведомить другие системы:

```cpp
roads.SetGraphChangedCallback([]() {
    // Графт всех узлов изменился, перестроить дорожные соединения зданий
    for (auto building : buildings) {
        building->UpdateRoadConnections(roadSystem.GetGraph());
    }
});
```

---

## Debug Visualization

```cpp
// Включить визуализацию в конфиге
config.enableDebugVisualization = true;

// Каждый кадр
roads.DrawDebugVisualization();

// Получить информацию
std::string info = roads.GetDebugInfo();  // Кол-во сегментов, узлов и т. д.
```

**Отображаемое:**
- Сегменты дорог (цветные линии по типам)
- Узлы (сферы)
- Контрольные точки Безье
- Чанки SDF (перекрытие)
- Preview при рисовании

---

## Резюме

RoadSDFSystem — это комплексная система, объединяющая:

1. **Математику** (Catmull-Rom, Bezier, SDF, smooth-min)
2. **GPU программирование** (compute shaders, текстуры)
3. **Структуры данных** (граф, сегменты, чанки)
4. **UI/UX** (RoadTool, drag, snap, modes)
5. **Интеграцию** (ECS, terrein, building connector)
6. **Оптимизацию** (chunking, throttle, partial updates)

Система предназначена для создания высокопроизводительных, гибких дорожных сетей в реальном времени.

---

## Адаптивное подразбиение центрлинии (terrain conform)

После постройки наземная дорога подразбивается, чтобы каждый короткий кубик мог независимо подогнать Y к рельефу (`ConformSegmentHeightsToTerrain`). Раньше `SubdivideCenterlineByLength` **безусловно** резал каждый сегмент на `ceil(len/maxLen)` равных частей — даже на идеально ровной поверхности (лишние узлы, плотнее граф).

**`SubdivideCenterlineAdaptive`** (`RoadSDFSystem.cpp`) режет **только там, где это нужно**: для кандидата `[t0,t1]` воспроизводится тот же least-squares Y-fit, что и в `ConformSegmentHeightsToTerrain`, и измеряется остаточное `max|кривая − террейн|`. Если оно ≤ `terrainConformDeviationTol` (0.25м) — кусок остаётся целым; иначе он делится пополам и обе половины проверяются рекурсивно (флор по длине `terrainConformMinSegLen=6м`, потолок глубины 8). Итог: ровный участок → **1 сегмент**, гребень/впадина → ровно столько «коленей», сколько надо — **количество сегментов определяется автоматически**. XZ-форма воспроизводится точно (де Кастельжо). При отсутствии террейна — fallback на старый length-split.

Применяется в `FinishRoadDrawing` (наземные дороги; мосты/туннели по-прежнему пропускаются через `structuralPreview`) и в `AddPedestrianPath`.

## Инструменты тонкой настройки движения (edit modes 3 / 4)

Дорожная панель (`CreateSDFRoadToolUI`) содержит ряд квадратных иконочных кнопок edit-режима. После **Delete** добавлены две новые (`SetRoadEditMode(3/4)` → `GameState::m_sdfRoadEditMode`):

### Lane-Reverse (mode 3, иконка `lane_reverse.png`)
Реверс направления движения **одной** traffic-полосы. По умолчанию снап к рёбрам traffic-полос: `RoadSDFSystem::FindNearestTrafficLane(worldPos, …)` находит ближайший IS_TRAFFIC_LANE-сегмент → `(roadID, laneIndex)`. Подсветка — широкая (3 параллельные линии) заливка вдоль всей полосы + стрелки текущего направления. ЛКМ → `ReverseTrafficLane(roadID, laneIndex)` (XOR `RoadFlags::LANE_REVERSED` на всех сегментах полосы) → `NotifyGraphChanged()` (перестройка LaneGraph + перекрёстков, БЕЗ пересчёта SDF/меша). Позволяет, например, на 4-полосной дороге сделать 3+1 или все 4 в одну сторону. См. [CLAUDE_LANE_GRAPH.md](CLAUDE_LANE_GRAPH.md).

### Junction-tuning (mode 4, иконка `junction_edit.png`)
Снап к **входящим** lane-нодам перекрёстка (ENTRY-ноды с исходящими TURN-рёбрами). Наведение подсвечивает ноду (сфера) + её текущие дуги поворотов. **ПКМ** открывает временный popup (SovietGUI `Window`, см. [CLAUDE_GUI.md](CLAUDE_GUI.md)) с 4 чекбоксами **Straight / Turn left / Turn right / U-turn** (по умолчанию все включены). Снятие галочки переписывает per-lane маску (`RoadSDFSystem::SetLaneManeuverMask`) и перестраивает граф — соответствующие TURN-рёбра из этой полосы исчезают. Popup закрывается крестиком или кликом вне него.

> `RoadFlags::LANE_REVERSED = 1<<9`. Маски манёвров хранятся в `m_laneManeuverMasks` (разреженно, ключ `MakeLaneJunctionKey` по квантованной позиции въезда → переживают перестройку графа).

## Пешеходные дорожки (SDF-подтип дорог)

Пешеходные дорожки (тротуары) — это **подтип дорожного сегмента**, а НЕ отдельная лента-меш. Они рисуются на **том же SDF-поле** и проходят через тот же compute-пайплайн, что и дороги, но образуют отдельный пешеходный граф.

**Файлы:** `src/headers/world/roads2/PedestrianTool.h`, `src/cpp/world/roads2/PedestrianTool.cpp`, плюс методы в `RoadSDFSystem`.

### Флаг IS_PEDESTRIAN

```cpp
enum class RoadFlags : uint32_t {
    ...
    REVERSED        = 1 << 5,
    IS_PEDESTRIAN   = 1 << 6   // пешеходный подтип
};
```

Пешеходный сегмент помечается `IS_MASTER_LANE | IS_PEDESTRIAN`:
- **`IS_MASTER_LANE`** → попадает в SDF-буфер (`UpdateGPUBuffer`) и рендерится как поверхность на SDF-поле с текстурами выбранного `RoadType` (тот же шейдер, что у дорог).
- **`IS_PEDESTRIAN`** → исключается из дорожного (vehicle) графа в `RebuildGraph` и **не** авто-офсетится в пешеходном графе; вместо этого даёт ребро по своей **центральной линии**.

> Пешеходные сегменты НЕ имеют traffic-lane двойников → не попадают в LaneGraph, машины их не видят. Markings не рисуются (флаг `HAS_MARKING` снят).

### Публичный API RoadSDFSystem

```cpp
// Строит IS_PEDESTRIAN master-сегменты из путевых точек через GenerateSegmentsFromPoints
// (та же математика Catmull-Rom → кубический безье, что у дорог). Возвращает roadID.
uint32_t AddPedestrianPath(const std::vector<XMFLOAT3>& points, float width, RoadType type);

// Удаляет всю дорожку (все сегменты одного roadID), ближайшую к worldPos.
void RemovePedestrianPathAt(const XMFLOAT3& worldPos, float radius = 6.0f);

// Удаляет все пешеходные сегменты.
void ClearPedestrianPaths();
```

`AddPedestrianPath`: `m_nextRoadID++` → `GenerateSegmentsFromPoints` → пометить флаги/width/type → `AddSegment` (триггерит SDF + граф dirty) → `SmoothTerrainUnderSegments` + `OnTerrainModified` → `RebuildGraph`.

### Пешеходный граф (m_pedestrianGraph)

Граф строится в `RebuildGraph` в три фазы (как и раньше):
1. **Авто-офсет** от обычных дорожных master-сегментов (по краям, ±`laneWidth·laneCount/2`, обе стороны) — пропускает `IS_PEDESTRIAN`.
2. **`InjectPedestrianSegmentEdges`** — для каждого `IS_PEDESTRIAN` master-сегмента добавляет ребро по центральной линии с Безье-CP сегмента. **Концы (`attachEndpoint`)**: сначала мердж к соседней ноде (радиус `MERGE_R=2 м`); если ноды нет — **T-образное расщепление ближайшего ребра** графа (радиус `kEdgeSnapR≈6 м`, интерьер `t∈(0.05,0.95)`, De Casteljau-сплит + вставка общей ноды) → тропинка реально врезается в СЕРЕДИНУ ребра тротуара; иначе свежая (изолированная) нода. Промежуточные сэмплы — только мердж/новая нода. Manual seg-ID в диапазоне `0x40000000+`. **Почему расщепление обязательно:** узлы авто-тротуара стоят лишь на концах дорожных сегментов, а `PedestrianTool` EDGE-снепом кладёт конец тропинки на середину ребра — там `FindNearestNode(2 м)` ничего не находит, а X-детектор (фаза 3) T-стык игнорирует (нужно пересечение внутренностей ОБОИХ рёбер) → без сплита тропинка и присоединённое к ней здание оставались недостижимым островком (жители не могли дойти).
3. **Вставка узлов пересечений** (XZ-тесселяция всех рёбер) — связывает пешеходные центрлайны с авто-офсетами и друг с другом (только X-пересечения внутренностей; T-стыки концов покрывает `attachEndpoint` в фазе 2).

Граф используется `PathCache` (citizens) для A* маршрутизации. См. [CLAUDE_CITIZENS.md](CLAUDE_CITIZENS.md).

### PedestrianTool

Интерактивный инструмент рисования (по образцу `InfrastructureTool`):

| Поле / метод | Назначение |
|---|---|
| `m_snapAlongRoads` | Галочка: ON → точка смещается к краю дороги (параллельный офсет); OFF → свободное рисование |
| `m_width` (3.0 м по умолчанию) | Ширина SDF-сегмента (на 2 м/тексель тонкие полосы алиасятся) |
| `m_matType` | Тип дороги для текстур |
| `m_algorithm` (`DrawingAlgorithm`, дефолт `FREEFORM`) | Те же 4 инструмента построения, что и у дорог: FREEFORM/ARC/CIRCLE/RECTANGLE (см. ниже) |
| `m_arcRadius` (3.0 м по умолчанию) | Радиус филета в режиме ARC — **своё** состояние, НЕ шарится с `RoadSDFSystem::m_arcRadius` дорожного тула |
| `m_editMode` | `DRAW` / `DELETE_PED` / `CROSSWALK` |
| `TrySnap()` | **Высший приоритет — снеппинг к самому пешеходному графу** (`ClosestPedestrianNode`/`ClosestPedestrianEdge`), затем к дорогам |
| `OnMouseClick` | FREEFORM/ARC: ЛКМ — добавить точку, ПКМ — финиш. CIRCLE/RECTANGLE: **двухклик** (1-й клик — центр/угол, 2-й — радиус/противоположный угол, коммит сразу). ESC/ПКМ (в 2-клик режиме) — отмена |
| `OnDrawGizmos` | FREEFORM — превью кривой Безье (`ComputeBezierCPs` + tessellation). ARC/CIRCLE/RECTANGLE — **точный (WYSIWYG)** превью через `RoadSDFSystem::GenerateDrawnSegments` (та же генерация, что построит `FinishPath`), нарисованный лентой краёв ширины `m_width` |

**Снеппинг только к дорогам И к пешеходному графу** (узлы/рёбра): `ClosestPointOnRoads` (master-сегменты, с офсетом к краю), `ClosestPedestrianNode`, `ClosestPedestrianEdge` (реконструкция рёбер по общим segId + тесселяция Безье, грубый culling).

**Инструменты построения (ARC/CIRCLE/RECTANGLE — те же, что у дорог).** `RoadSDFSystem::GenerateDrawnSegments(points, type, width, roadID, algorithm, arcRadius)` — публичная (const) обёртка над приватными генераторами `GenerateCircleSegments`/`GenerateRectangleSegments`/`GenerateArcSegments`/`GenerateSegmentsFromPoints` (те же, что использует `FinishRoadDrawing` для дорог), БЕЗ lane fan-out/UV-выравнивания/мостов — тропинка всегда одна полоса. Используется и `AddPedestrianPath` (коммит), и гизмо-превью `PedestrianTool` (WYSIWYG). Для ARC генератор читает **шаренное** состояние дорожного тула (`m_arcRadius`/`m_drawingLaneCount`) — `GenerateDrawnSegments` временно подменяет их (`m_arcRadius=arcRadius параметр`, `m_drawingLaneCount=1`) на время вызова и восстанавливает, чтобы рисование тропинки не читало и не портило радиус/полосность дорожного тула. Персистентного состояния не добавляет — `m_algorithm`/`m_arcRadius` в `PedestrianTool` транзиентны (как и `m_arcRadius`/`drawingAlgorithm` у дорожного тула), сериализация не меняется.

### UI: вкладка ROADS (двухкнопочный режим)

Вкладка ROADS больше **не** авто-активирует рисование дорог. В панели сверху — сегментированный ряд **[Roads] [Pedestrian]** (`GameUI::SelectRoadSubMode`):
- `mode 0` (Roads) → `SetSDFRoadToolActive(true)`.
- `mode 1` (Pedestrian) → `SetPedestrianToolActive(true)` (деактивирует дорожный тул внутри) + подпанель (snap-along, ширина, материал, delete, clear).
- `mode -1` (landing) → ни один тул не активен.
- **Повторный клик** по активной кнопке (`m_roadSubMode == X ? -1 : X`) → landing, кнопка «отжимается» (`selected=false`).

### GameState

```cpp
std::unique_ptr<socrep::roads::PedestrianTool> m_pedestrianTool;
bool m_pedestrianToolActive = false;
void PedestrianToolInit();          // после InfrastructureToolInit
void SetPedestrianToolActive(bool); // взаимоисключающе с дорожным тулом
void HandlePedestrianToolInput();   // вызывается в UpdateRoadSDFSystem до Update(cmd)
```

Гизмо рисуется в `Render()` рядом с `m_infraTool->OnDrawGizmos()`.

### Известные особенности (v1)

- SDF использует smooth-min слияние всех master-сегментов → тротуар рядом с дорогой может «сливаться» с ней в SDF. Допустимо.
- При финише дорожки `RebuildGraph` триггерит `m_onGraphChanged` (lane graph + citizens path cache). Так как пешеходные сегменты исключены из vehicle-графа, lane graph детерминированно идентичен → машины не ломаются.
- В road EDIT-режиме `RoadTool` теоретически может выделить пешеходный master-сегмент (edge-case, не критично).

## Пешеходные переходы (crosswalks) + фикс «прямых линий»

### Модель ребра пешеходного графа = «два узла с общим `segId`» → segId ДОЛЖЕН быть у ровно 2 узлов
Все потребители пешеходного графа (`PathCache::ComputePath` A*, `DrawPedestrianGraph`, `BuildingRoadConnector::SubmitPedestrianReach` walkshed, `PedestrianTool::ClosestPedestrianEdge`, `SplitPedestrianEdgeNear`) реконструируют рёбра как «узлы, разделяющие один `segId`». Если один `segId` попадает в **3+ узлов** — граф читает это как **полную клику** (все пары соединены), у клик-пар нет сохранённых CP → рисуются **прямыми** → «пешеходы соединяются прямыми непонятным образом» + телепорты в A*.

**Баг (исправлен):** инъекция тропинок (`InjectPedestrianSegmentEdges`) и doorstep-стабы зданий (`AttachPedestrianEdge`) обе использовали базу `0x40000000` → при сосуществовании нарисованной тропинки и здания segId совпадал → клика. **Разведены непересекающиеся ID-пространства:**

| Диапазон | Назначение |
|---|---|
| `[0, size*2)` | авто-офсет тротуаров (`i*2 + side`) |
| `[size*2+2, …)` | суб-рёбра пересечений (crossing split) |
| `0x40000000+` | инъекция нарисованных тропинок (`IS_PEDESTRIAN`) |
| `0x50000000+` | crosswalk split — суб-рёбра тротуара от разреза (`kCrosswalkSegBase`) |
| `0x58000000+` | сам перпендикуляр-переход (`kCrosswalkLinkBase`, в отладке — белый) |
| `0x60000000+` | doorstep-стабы зданий (`kPedStubSegBase`) |

### Флаг `IS_CROSSWALK = 1<<10`
Переход — короткий персистентный `RoadSegment` (`startPos`=левый край, `endPos`=правый), помеченный **только** `IS_CROSSWALK` (НЕ master). Исключён из SDF (`UpdateGPUBuffer` берёт master/traffic), из автомобильного графа (`RebuildGraph` теперь скипает `masterFlag|crosswalkFlag`) и из lane-графа. Сериализуется штатным циклом сегментов (флаг переживает сейв); отдельная секция не нужна.

### `RoadSDFSystem::InjectCrosswalkEdges()` (последняя фаза пешеходного `RebuildGraph`)
1. **Авто-переходы:** тесселированное XZ-пересечение центрлиний ground-master дорог. На каждом перекрёстке для КАЖДОГО подходящего плеча ставится перпендикуляр, отступив `min(halfW+2, len·0.4)` от точки пересечения (чистая «зебра» на каждом рукаве; чистые углы «дорога-в-дорогу» пропускаются). Derived — не персистятся.
2. **Ручные переходы:** каждый `IS_CROSSWALK`-сегмент → `(startPos, endPos)`.
3. **Применение:** `SplitPedestrianEdgeNear(L)` / `(R)` разрезают ОБА тротуара в точках L/R (De Casteljau, узел ON тротуаре), затем связываются мост-ребром (`kCrosswalkLinkBase`). Дедуп по квантованной середине.

### Ручной инструмент — `PedEditMode::CROSSWALK` в `PedestrianTool`
Кнопка **«Zebra»** в панели пешеходов (`m_uiPedBtnCross`). Снап к пешеходному графу/дорогам (как у рисования). ЛКМ → `RoadSDFSystem::AddCrosswalkAt(snapPos)` (ищет ближайший road master, спанит оба тротуара, создаёт персистентный `IS_CROSSWALK`-сегмент → `RebuildGraph`). ПКМ → `RemoveCrosswalkAt`. Гизмо — белая перпендикулярная «зебра»-планка вдоль касательной дороги.

> Переходы пока graph-only (наземной зебра-текстуры на SDF нет — это следующий шаг). В отладочном оверлее пешеходного графа (`drawPedestrianGraph`) они рисуются белым.
