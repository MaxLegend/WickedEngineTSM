# CLAUDE_INFRA.md — Система инфраструктурных сетей (InfrastructureTool)

## Обзор

`InfrastructureTool` — интерактивный инструмент ручного рисования транспортных сетей ресурсов поверх террейна. Поддерживает три типа сетей: газовые трубы, жидкостные трубы, конвейеры.

```
Клик по террейну / снэп к существующей ноде / снэп к ребру
        ↓
InfrastructureTool::OnMouseClick()
        ↓
Создать/переиспользовать InfraNode (с пассивным авто-коннектом к зданию)
        ↓
PlaceSegment() → InfraEdge + InfraSegment
        ↓
SpawnModelInstances() — N ECS-инстансов FBX-модели вдоль отрезка
```

**Файлы:**
- `src/headers/world/infra/InfrastructureTool.h`
- `src/cpp/world/infra/InfrastructureTool.cpp`
- `resources/models/infra/` — FBX-модели и JSON-конфиги текстур
- `resources/textures/infra/` — текстуры материалов

---

## 1. Типы и перечисления

```cpp
enum class InfraSegmentType : uint8_t {
    NONE      = 0,
    GAS_PIPE  = 1,   // ресурс: газ
    LIQ_PIPE  = 2,   // ресурс: жидкость
    CONVEYOR  = 3,   // ресурс: твёрдые (сыпучие)
    ELECTRIC  = 4    // нематериальный: электричество; is_pole_mode=true → SpawnElectricSegment
};

enum class InfraEditMode : uint8_t {
    DRAW        = 0,
    DELETE_INFR = 1   // DELETE_INFR (не DELETE — конфликт с Windows макросом)
};
```

---

## 2. Структуры данных

### InfraNode — узел графа

```cpp
struct InfraNode {
    uint32_t         id;
    XMFLOAT3         pos;
    wi::ecs::Entity  linkedBuilding;  // INVALID_ENTITY если не привязан к зданию
    InfraSegmentType nodeType;        // NONE = универсальная (здание / legacy)
};
```

Нода создаётся при каждом клике в свободном пространстве или при сплите ребра. Если позиция попадает в `BUILDING_LINK_RADIUS` от центра AABB здания — `linkedBuilding` заполняется автоматически (пассивный авто-коннект, без примагничивания курсора). Для ELECTRIC-сегментов ноды создаются на каждом столбе (`SpawnElectricSegment`).

### InfraEdge — ребро графа

```cpp
struct InfraEdge {
    uint32_t         id;
    uint32_t         fromNode;
    uint32_t         toNode;
    InfraSegmentType type;
};
```

Одно ребро = один логический участок трубы/конвейера между двумя нодами.

### InfraSegment — визуальный участок

```cpp
struct InfraSegment {
    InfraSegmentType type;
    XMFLOAT3         from, to;
    wi::ecs::Entity  fromBuilding, toBuilding;
    std::vector<wi::ecs::Entity> modelEntities; // pipe pieces или pole obj entities
    std::vector<wi::ecs::Entity> wireEntities;  // процедурные провода (только для pole-mode)
};
```

Трубы/конвейеры: `modelEntities` — N равных FBX-инстансов по `SEGMENT_LENGTH` метров.
Электрические столбы (`isPoleMode=true`): `modelEntities` — вертикальные столбы через `poleSpacing` м; `poleNodeIds` — ID промежуточных графовых нод (1 на каждый столб кроме первого/последнего); `wireGpuOffset/Count` — GPU-провода.

### InfraSnapResult — результат снэппинга курсора

```cpp
struct InfraSnapResult {
    enum class Type { FREE, NODE, EDGE };
    Type     type   = Type::FREE;
    XMFLOAT3 pos;         // эффективная позиция после снэпа + height offset
    uint32_t nodeId;      // для NODE snap
    uint32_t edgeId;      // для EDGE snap
    float    edgeT;       // параметр [0,1] вдоль ребра для EDGE snap
};
```

---

## 3. Константы

```cpp
static constexpr float SEGMENT_LENGTH       = 2.0f;   // длина sub-piece (м)
static constexpr float NODE_SNAP_RADIUS     = 2.5f;   // притягивание к ноде (м) — 3D сфера
static constexpr float EDGE_SNAP_RADIUS     = 3.0f;   // притягивание к ребру (м) — 3D сфера
static constexpr float BUILDING_LINK_RADIUS = 2.7f;   // радиус авто-коннекта к зданию (м)
static constexpr float MODEL_XY_SCALE       = 100.0f; // масштаб XY инстансов (FBX в см → Unity units)
```

`MODEL_XY_SCALE` — поправочный коэффициент для FBX, экспортированного в сантиметрах. Меняется в заголовке.

---

## 4. Snap-система (приоритеты)

`TrySnapCursor()` срабатывает каждый кадр в `OnMouseMove()`:

```
1. NODE snap  — если существующая нода совместимого типа ближе NODE_SNAP_RADIUS (3D сфера)
2. EDGE snap  — если ближайшая точка на ребре того же типа ближе EDGE_SNAP_RADIUS (3D сфера)
               [отключён только для ELECTRIC; GAS/LIQUID/CONVEYOR — снэп к ребру + SplitEdge]
3. FREE       — свободная позиция террейна
```

**Высотный офсет** (`m_heightOffset`) применяется **до** вызова `TrySnapCursor()` — позиция поиска уже возвышена, поэтому детект выполняется в объёме (сфера вокруг курсора с учётом высоты). Это позволяет корректно привязываться к приподнятым трубам.

**Тип-фильтрация нод:**
- Нода совместима, если `nodeType == NONE` (универсальная / привязанная к зданию) ИЛИ `nodeType == текущий тип`
- ELECTRIC видит только ELECTRIC-ноды и NONE-ноды (здания)
- GAS_PIPE видит только GAS_PIPE-ноды и NONE-ноды (здания)
- Аналогично для LIQ_PIPE и CONVEYOR

**Тип-фильтрация рёбер:** EDGE-snap проверяет только рёбра с `edge.type == m_segmentType`.

После вычисления `m_cursorSnap` в `OnMouseMove`, именно он используется в `OnMouseClick` — повторного пересчёта нет.

---

## 5. Размещение сегмента

### Алгоритм OnMouseClick

```
1. Взять m_cursorSnap (уже с height offset)
2. FindBuildingInRange(effectivePos) → nearBuilding
3. Определить clickedNodeId:
   - NODE snap  → reuse snap.nodeId
   - EDGE snap  → SplitEdge() → новая нода в точке снэпа + унаследовать linkedBuilding
   - FREE       → FindOrCreateNode()
4. Если не рисуем → начать: записать startPos, startNodeId
5. Если рисуем → PlaceSegment(startPos → effectivePos) + chain (startPos = effectivePos)
6. RMB → CancelDrawing()
```

### SplitEdge

При EDGE-snap инструмент разрезает существующее ребро пополам, вставляя новую ноду:

```
Edge A→B
        ↓ SplitEdge(edgeId, t, splitPos)
Edge A→mid  +  Edge mid→B
```

Тип нового ребра `mid→B` наследуется от исходного ребра.

---

## 6. Колёсико мыши: высота (чистое) + радиус скругления (Ctrl)

Инструмент перехватывает колёсико мыши в режиме DRAW — камера не зумируется. Колесо **маршрутизируется по модификатору** через `socrep::input` (см. `InputManager`), поэтому высота и радиус не конфликтуют:

| Ввод | Действие |
|------|----------|
| Колесо (без модификатора) | `AdjustHeight` — высотный офсет над террейном, ±1 м/нотч, клэмп `[-50,+50]` |
| **Ctrl + колесо** | `AdjustCornerRadius` — радиус скругления угла, ±1 м/нотч, клэмп `[0,40]` (только GAS/LIQ; см. `TypeSupportsRounding`) |

```cpp
// GameState::Update() — чтение скролла через менеджер (разные модификаторы → нет коллизии):
const int ctrlScroll  = socrep::input::ScrollDir(socrep::input::Mod::Ctrl);
const int plainScroll = socrep::input::ScrollDir(socrep::input::Mod::None);
if (infraDraw && ctrlScroll && m_infraTool->CurrentTypeSupportsRounding())
    m_infraTool->AdjustCornerRadius(ctrlScroll);   // Ctrl+wheel → радиус (трубы)
else if (plainScroll)
    m_infraTool->AdjustHeight(plainScroll);         // wheel → высота

// GameState::UpdateCamera(): камера-зум блокируется на весь DRAW
bool infraScrollConsumed = m_infraToolActive && m_infraTool &&
    m_infraTool->GetEditMode() == socrep::infra::InfraEditMode::DRAW;
m_cameraController->SetScrollBlocked(... || infraScrollConsumed);
// + сам камера-зум реагирует только на Scroll(Mod::None) → Ctrl-колесо его не трогает нигде.
```

```cpp
void  AdjustHeight(int steps);          // ±1 м за нотч, клэмп [-50, +50]
void  ResetHeight();
float GetHeightOffset() const;
void  AdjustCornerRadius(int steps);    // ±1 м за нотч, клэмп [0, 40] (0 = без скругления)
float GetCornerRadius() const;          // дефолт 6 м
static bool TypeSupportsRounding(InfraSegmentType); // true только для GAS_PIPE/LIQ_PIPE
```

**Конвейеры (`CONVEYOR`) и ЛЭП (`ELECTRIC`) никогда не скругляются** — `RoundPreviousCorner` и места его вызова гейтятся через `TypeSupportsRounding`. `m_cornerRadius` — runtime-настройка инструмента (как arc-radius у дорог).

### 6.1. Скругление ЛОГИЧЕСКОЕ, а не декоративное (дуга = отдельный сегмент)

Раньше фаска только перерисовывала FBX-куски, а граф (и tool-граф, и `ResourceGraph`) сохранял узел **в точке излома** — дуга была чистой декорацией. Теперь излом действительно заменяется дугой:

```
было:   A ──► corner ──► C          (узел в изломе, дуга «поверх»)
стало:  A ──► P1 ~~arc~~► P2 ──► C  (узел излома ПЕРЕЕХАЛ в P1, дуга — свой сегмент)
```

- `ComputeCornerArc(inFrom, corner, nextPos, radius)` / `ComputeCornerArcFromTangents(P1, corner, P2)` — **чистые** солверы (`CornerArc{p1,p2,points}`), без побочных эффектов. Радиус автоматически ужимается, чтобы касательные влезли в оба прогона (`maxD = 0.45·min(lenIn,lenOut)`).
- `RoundPreviousCorner`: подрезает предыдущий сегмент до P1 (`prev.to = P1`), **двигает** его конечную ноду в P1, пересобирает его ресурс-ребро (`ClearSegmentResourceLinks` + `BuildResourceEdge`), создаёт ноду в P2 и кладёт **отдельный арочный сегмент** `PlaceArcSegment` (свой `InfraEdge`, свои FBX-куски по хордам, своё ресурс-ребро). Новый сегмент чертится уже от P2.
- **Отказ в развилке:** если конечная нода предыдущего сегмента инцидентна более чем одному ребру (`CountEdgesAtNode != 1`), скругление не применяется — двигать общий узел нельзя.
- **Дуга = ОДНО ресурс-ребро** P1→P2 (а не цепочка хорд): `transportDelay` в `ResourceGraph` задаётся per-edge, поэтому цепочка из 10 хорд стоила бы 10× задержки прямого участка.
- `InfraSegment`: `isArc`, `arcCorner`, `arcPoints`. Удаление арочного сегмента — обычный `DeleteSegmentAt` (свои `resourceLinks` и `edgeId`).
- **Превью живое:** `OnDrawGizmos` каждый кадр решает ту же `ComputeCornerArc` от текущего `m_cornerRadius` — видно и саму дугу, и подрезаемый «хвост» предыдущего прогона, и обе касательные точки (будущие узлы). Ctrl+колесо меняет картинку немедленно.
- **Сериализация:** per-segment пишутся `isArc` + `arcCorner` (`kSaveVersion >= 12`), на загрузке дуга восстанавливается через `ComputeCornerArcFromTangents` — **не зависит** от текущего радиуса инструмента. Старые сейвы грузятся как прямые прогоны.

В гизмо отрисовывается вертикальная линия от земли до курсора с тиками каждый метр.

---

## 7. Инстансирование моделей (SpawnModelInstances)

```
dist = |to - from|
N = round(dist / SEGMENT_LENGTH)        // кол-во sub-pieces
subLen = dist / N

Для каждого i in [0..N):
    центр = from + dir * ((i + 0.5) / N)
    rotation = quaternion(right=X, up=Y, forward=dir)
    scale = (MODEL_XY_SCALE, MODEL_XY_SCALE, subLen / SEGMENT_LENGTH)
    → CreateEntity + TransformComponent + ObjectComponent(meshID=template)
```

Модель ориентирована вдоль локальной оси **+Z**. `scale.z` растягивает её ровно на `subLen`.

Если FBX не загружен или отсутствует — `modelEntities` заполняется `INVALID_ENTITY`, а `OnDrawGizmos` рисует debug-линии вместо моделей.

---

## 8. Загрузка FBX и JSON-текстуры

### EnsureModelLoaded

Ленивая загрузка при первом использовании каждого типа:

```
resources/models/infra/gas_pipe.fbx      → m_meshTemplateGas
resources/models/infra/liquid_pipe.fbx   → m_meshTemplateLiq
resources/models/infra/conveyor.fbx      → m_meshTemplateConveyor
```

Шаблонная root-entity сдвигается в `y = -10000` чтобы не быть видимой.

Передаётся `textureDirOverride = "resources/textures/infra/"` в `ImportModel_FBX` — авто-алгоритм ищет текстуры по имени материала в этой папке.

### JSON-конфиг текстур

По паттерну `BuildingLibrary`. Файл лежит рядом с FBX: `gas_pipe.json`.

```json
{
    "materials": {
        "gas_pipe_mat": {
            "albedo":  "steel_albedo.dds",
            "normal":  "steel_normal.dds",
            "surface": "steel_surface.dds"
        }
    }
}
```

Ключ — имя материала **внутри FBX**. Значения — пути **относительно** `resources/textures/infra/`. Пустая строка = не переопределять (auto-алгоритм уже сработал).

**При первом запуске** (если JSON не существует): `WriteConfigTemplate()` автоматически генерирует шаблон со всеми именами материалов из FBX — достаточно заполнить пути в текстовом редакторе.

```cpp
// Structs:
struct InfraMatTexConfig   { std::string albedo, normal, surface; };
struct InfraModelJsonConfig { std::unordered_map<std::string, InfraMatTexConfig> materials; };

// Helpers (private, static):
static std::string ConfigPathFromModel(const std::string& modelPath);
static InfraModelJsonConfig LoadModelJsonConfig(const std::string& jsonPath);
static void WriteConfigTemplate(const wi::scene::Scene&, const std::unordered_set<wi::ecs::Entity>&, const std::string& jsonPath);
void ApplyModelTextures(const std::unordered_set<wi::ecs::Entity>&, const std::string& texDir, const InfraModelJsonConfig&);
```

---

## 9. Gizmo (OnDrawGizmos)

Всегда активен пока `m_active == true`:

| Элемент | Описание |
|---------|----------|
| Debug-линии | Для сегментов без модели (FBX не загружен) |
| Точки на концах сегментов | Сферы радиусом 0.3м в цвете типа |
| Зоны зданий | Кольца `BUILDING_LINK_RADIUS * 0.5` вокруг зданий; ярче при курсоре в зоне |
| NODE snap | Белая сфера 0.8м на snap-позиции |
| EDGE snap | Голубая сфера 0.5м на snap-позиции |
| Preview-линия | Пунктирная линия от start до курсора с тиками каждый sub-piece |
| Start-якорь | Сфера 0.5м на начальной точке |
| Height indicator | Вертикальная линия + тики 1м при `heightOffset != 0` и FREE snap |
| Cursor dot | Сфера цвета типа (DELETE: красный круг радиусом 12м) |

Цвета типов: GAS_PIPE — жёлтый, LIQ_PIPE — синий, CONVEYOR — коричневый.

---

## 10. Удаление сегмента

В режиме `DELETE_INFR`: клик удаляет ближайший `InfraSegment` по 2D-расстоянию до **ближайшей точки на сегменте** (не до середины), радиус `PICK_RADIUS=4м` — поэтому кликабельна вся линия трубы, а не только её центр. Гизмо — компактный красный курсор-крест (прежний круг-«область» 12м убран). Все `modelEntities` сегмента удаляются через `scene.Entity_Remove()`.

**Очистка InfraTool-графа:**
1. Удаляется прямое ребро сегмента (`edgeId`)
2. Удаляются все «фантомные» рёбра — рёбра, не принадлежащие ни одному оставшемуся сегменту (артефакты `SplitEdge`)
3. Прунятся сиротские ноды — ноды без ссылок в оставшихся рёбрах
4. Промежуточные pole-ноды ELECTRIC сегментов (без рёбер) защищены от прунинга через `poleNodeIds` — они удаляются только вместе со своим сегментом

**Очистка ЛОГИЧЕСКОГО `ResourceGraph` (обязательна — иначе текут стейл-продюсеры/потребители):** каждый сегмент в `BuildResourceEdge` запоминает, что он создал, в `InfraSegment::resourceLinks` (`{graph, fromNode, toNode, edgeFwd, edgeRev}`). При удалении ровно эти направленные рёбра убираются (`RemoveEdge`), а нода-конец прунится (`RemoveNode`) только если у неё **не осталось** рёбер (узел-развилка, обслуживающий другие сегменты, выживает). Без этого `DeleteSegmentAt` чистил только свои ноды/рёбра + FBX, а ресурс-граф накапливал ноды/рёбра. `resourceLinks` — runtime-only (не сериализуется; восстанавливается на загрузке через повторный `PlaceSegment`).

---

## 11. Интеграция с GameState

```cpp
// GameState.h:
std::unique_ptr<socrep::infra::InfrastructureTool> m_infraTool;
bool m_infraToolActive = false;

void InfrastructureToolInit();
void SetInfraToolActive(bool);
socrep::infra::InfrastructureTool* GetInfraTool();

// GameState::Load():
InfrastructureToolInit();  // после TrafficSystemInit()

// GameState::Update() — блок инфра:
if (m_infraToolActive && m_infraTool && !pointerOnGui) {
    float scroll = wi::input::GetPointer().z;
    if (scroll != 0.f) m_infraTool->AdjustHeight(scroll > 0.f ? 1 : -1);
    // raycast → OnMouseMove / OnMouseClick
}

// GameState::UpdateCamera():
bool infraScrollConsumed = m_infraToolActive && m_infraTool &&
    m_infraTool->GetEditMode() == socrep::infra::InfraEditMode::DRAW;
m_cameraController->SetScrollBlocked(... || infraScrollConsumed);

// Render / post-render:
if (m_infraTool && m_infraToolActive) m_infraTool->OnDrawGizmos();
```

---

## 12. Интеграция с GameUI

```cpp
// ToolTab enum:
enum class ToolTab { ..., TRAFFIC, INFRA, CITIZENS, COUNT };
// TAB_COUNT = 12

// Toolbar: кнопка "INF" (11-я)
// Panel: 520×80px, 4 кнопки:
//   [GAS PIPE] [LIQUID] [CONVEYOR] [DELETE (danger=true)]
//   + статусная подпись снизу

// Callbacks кнопок:
//   GAS/LIQ/CON → SetSegmentType() + SetEditMode(DRAW) + CancelDrawing()
//   DELETE      → SetEditMode(DELETE_INFR)
//   После → UpdateInfraToolUI() → selected=true на активной кнопке
```

---

## 13. Структура файлов

```
resources/
├── models/infra/
│   ├── gas_pipe.fbx          ← модель (ось +Z = длина, ~2м)
│   ├── gas_pipe.json         ← JSON-конфиг текстур
│   ├── liquid_pipe.fbx
│   ├── liquid_pipe.json
│   ├── conveyor.fbx
│   └── conveyor.json
└── textures/infra/
    ├── steel_albedo.dds
    ├── steel_normal.dds
    ├── steel_surface.dds
    └── ...

src/
├── headers/world/infra/
│   └── InfrastructureTool.h
└── cpp/world/infra/
    └── InfrastructureTool.cpp
```

---

## 14. Зависимости и включение

`InfrastructureTool.h` содержит только `class BuildingEditor;` (forward declaration) — полный include `BuildingEditor.h` только в `.cpp`. Это разрывает круговую зависимость:

```
InfrastructureTool.h  →  (forward) BuildingEditor
InfrastructureTool.cpp → BuildingEditor.h → GameState.h → InfrastructureTool.h (guard)
```

Если бы `InfrastructureTool.h` включал `BuildingEditor.h`, то цепочка `BuildingEditor.h` → `GameState.h` → `InfrastructureTool.h` вызывала бы ошибку `C3083: infra: symbol following "::" must be a type`.

---

## 15. Pole-mode (столбы + провода)

Если в `infra_segments.json` у типа `is_pole_mode: true`, `SpawnModelInstances` делегирует в `SpawnElectricSegment`:

```
SpawnElectricSegment:
  numPoles = ceil(dist / pole_spacing) + 1  (минимум 2)
  Для каждого столба:
    polePos = lerp(from, to, i/(N-1))
    attachWorld = polePos + wire_attach_local  (world metres)
    → ObjectComponent + TransformComponent (scale=1 если proc, MODEL_XY_SCALE если FBX)
  Для каждой пары [i, i+1]:
    → BuildWireMesh(attachPoints[i], attachPoints[i+1], sag, radius)
```

`BuildWireMesh` создаёт entity + **per-wire material** (`ALPHAMODE_BLEND`) + начальную геометрию (prism). Заполняет `WireRenderInstance` для дальнейшего трекинга через `UpdateWires()`.

**LOD и billboard** управляются `UpdateWires(camPos, screenH, fovY)` — вызывать каждый кадр из game loop:

| Расстояние до камеры | Геометрия |
|---|---|
| `< WIRE_PRISM_DIST` (15 м) | Треугольная призма (3-D) |
| `≥ WIRE_PRISM_DIST` | Крест из двух квад-стрипов, повёрнутых ±45° к камере |

**Billboard**: оба стрипа поворачиваются вокруг оси провода так, что каждый виден под углом 45° к направлению взгляда → `cos(45°) ≈ 0.707` заполнения с любого горизонтального направления. Rebuild только при `camMoved > WIRE_REBUILD_DIST` (1 м) или при смене LOD.

**Alpha fade**: при `screenWidthPx < WIRE_FADE_PX` (2.5 пкс) ширина фиксируется, а прозрачность материала снижается пропорционально — `baseColor.w = max(WIRE_MIN_ALPHA, screenWidthPx / WIRE_FADE_PX)`. GPU-буфер не пересоздаётся.

```cpp
// GameState::Update() — обязательно вызывать каждый кадр:
if (m_infraTool)
    m_infraTool->UpdateWires(cameraPos, screenHeight, fovYRad);
```

**Точка подключения провода** — автоматически из FBX если есть `connectorN`-меши, иначе `wire_attach_local` из JSON.

**Auto-connector алгоритм:** После `ImportModel_FBX` система сканирует все новые именованные entities. Объекты с именами `connector1`, `connector2`, ... `connectorN` (строгий нижний порядок, только цифры в суффиксе) → `PoleConnectorEntry`. Позиция = `translation_local` + опционально центроид вершин (если объект — меш, а не null). `ObjectComponent` коннекторов удаляется (они не рендерятся). При размещении сегмента — каждый connectorN формирует отдельный **канал проводов**: `connector1[pole_i] → connector1[pole_i+1]`, аналогично для connector2 и т.д. Итого `(numPoles-1) * numChannels` wire-мешей на сегмент.

**Fallback-цилиндр**: если FBX не найден и `is_pole_mode=true` → `CreateCylinderMesh(0.3f, wireAttachLocal.y, 8)`. Флаг `m_modelIsProcedural[typeKey]=true` → scale столба = 1.0 (не MODEL_XY_SCALE).

**Удаление**: `DeleteSegmentAt` сначала удаляет `meshID` из каждого wire entity, затем сам wire entity.

---

## 16. Известные ограничения (v1)

- Нет сериализации/десериализации графа
- Симуляция потока реализована: PlaceSegment → BuildResourceEdge → ResourceGraph → ResourceDistributionSystem
- Промежуточные pole-ноды ELECTRIC внутри одного сегмента не образуют рёбра между собой — сегмент = одно ребро FROM→TO; детальная топология «столб-за-столбом» не отражена в ResourceGraph.

### 16.1. Единая сеть: дедупликация ресурс-узлов (BuildResourceEdge)

`BuildResourceEdge` объединяет **свободные** (relay / pole / branch) концы по позиции через `FindNearestNode(pos, kNodeMergeDist=2.0м)` (< `NODE_SNAP_RADIUS`), а **здание-концы** — через `FindNodeForBuilding` (с адоптацией совпадающего relay-узла: проставляется `linkedBuilding`). Без этого каждый `PlaceSegment` плодил НОВЫЙ ресурс-узел в той же точке → цепочка «электростанция → relay → потребитель» распадалась на два несвязанных ребра (поток не шёл через узел), а вторая электростанция, подключённая к общему столбу, попадала в отдельную компоненту и не суммировалась. После дедупликации сеть — одна связная компонента: `DistributeResourcesInNetwork` перебирает ВСЕХ производителей компоненты, поэтому несколько электростанций складывают мощность, а relay-узлы маршрутизируют (через `FindPath`).

### 16.1.1. Горячий коннект здания к существующей инфре (`RebindBuilding`)

`void InfrastructureTool::RebindBuilding(wi::ecs::Entity building)` — пере-усыновляет **все незалинкованные** узлы (и в tool-графе, и в каждом `ResourceGraph`), чьё ближайшее здание по `FindBuildingInRange` == `building`: проставляет им `linkedBuilding = building`, помечает затронутые графы `MarkDirty()` + `OnNetworkChanged`, и всегда вызывает `MarkAllCachesDirty()`. Зачем: `ResourceDistributionSystem::RebuildCacheIfDirty` классифицирует продюсеров/консьюмеров **строго по `ResourceNode::linkedBuilding`**, а связь ставится только в момент рисования сегмента (`BuildResourceEdge`→`resolveNode`). Поэтому здание, поставленное **после** уже существующей трубы/конвейера, или здание со **сменённым оборудованием** не подхватывалось сетью — пока этот метод не пере-усыновит узлы.

Вызывается из:
- `GameState` PlacedCallback (после `OnBuildingPlaced`) — здание, поставленное рядом с готовой нодой, сразу входит в сеть.
- `GameUI` при смене оборудования (вместе с `InstallEquipment` + `MarkAllCachesDirty`).
- `GameState::PostLoadRebuild` для **всех** зданий: инфра-секция реплеит сегменты ДО восстановления obstacles (`RegisterPlacedBuilding`), поэтому на загрузке все концы становятся free-relay → этот проход возвращает заводам их сетевые связи.

### 16.2. Коннект к зданиям: ориентированный footprint + запрет пересечения типов

- `FindBuildingInRange` ищет здание не кругом от центра AABB, а по **ориентированному footprint**: точка переводится в локальный фрейм здания (`obstacle.worldToLocal`) и проверяется `grid->IsOccupied(lx, lz, BUILDING_LINK_RADIUS)`. Зона коннекта повторяет форму и **поворачивается вместе со зданием**; работает для всех построек (fallback — расширенный мировой AABB при отсутствии грида). Гизмо рисует ту же ориентированную зону (`PolyFill` повёрнутого прямоугольника `grid bounds + link radius`).
- `SegmentCrossesOtherType` (строгий 2D cross-test в XZ): `OnMouseClick` отклоняет постановку сегмента, если он пересекает существующий сегмент **другого** типа (одинаковые типы пересекаться могут). Касание в общем узле здания не считается пересечением.

### 16.3. Единая система передачи + НАПРАВЛЕННАЯ маршрутизация (вход↔выход)

Газовая, жидкостная и конвейерная сети — это **один и тот же механизм передачи**, что и электричество: `ResourceGraph` + `ResourceDistributionSystem` (пакеты `ResourceInTransit`, маршрутизация `FindPath`, разнос по компонентам связности).

**Направленность выводится из ролей вход/выход** (никаких портов и действий игрока). В каждой связной компоненте раздаётся **каждый** ресурс, у которого внутри есть и источник (чей-то активный `output`), и сток (чей-то активный `input`):

```cpp
// ResourceDistributionSystem::Update — для ЛЮБОГО графа:
for (auto& comp : cache.components)
    for (const std::string& rid : comp.resourceIds)   // resourceIds = выходы производителей
        DistributeResourcesInNetwork(graph, comp, rid, dt); // no-op, если нет потребителя rid
```

- Здание автоматически **источник** для своих выходов и **сток** для входов — для одного и того же ресурса оно не бывает и тем и другим.
- `DistributeResourcesInNetwork` ничего не делает, если у ресурса нет производителя ИЛИ потребителя в компоненте → «полу-присутствующий» ресурс (выход завода, у которого на этой сети нет потребителя) просто не течёт.
- **Так работают производственные цепочки:** на одном связном конвейере `iron_ore` течёт шахта→плант, а `iron_concentrate` — плант→металлургия, бок о бок. Развилка-завод (вход на одном конвейере, выход на другом) больше не «схлопывает» поток.
- Несколько несвязанных сетей работают параллельно и независимо (раздача строго по-компонентно).

**Слияние сетей разрешено свободно** — поскольку ресурсы маршрутизируются направленно (источник→сток), соединение шахты с плантом несёт ровно то, у чего есть и выход, и вход. Прежний build-time запрет (`WouldMergeIncompatibleNetworks`) и однотипная типизация (`ComponentCommittedResource`/`GetNetworkResource`/`DynamicResourceTypeManager`) **удалены/не используются** — они конфликтовали с цепочками.

> Компромисс модели: одна связная сеть может нести несколько ресурсов (но только те, что реально текут источник→сток). Жёсткое «одна труба = один ресурс» при необходимости добавляется отдельно через per-resource порты.

### 16.4. Окно информации о сети (INFO-режим)

Кнопка **INFO** в инфра-панели → `InfraEditMode::INFO_INFR`. Клик по сегменту → `InfrastructureTool::QuerySegmentNetwork` (ближайший сегмент → ресурс-узел) → `ResourceDistributionSystem::GetNetworkStats(graph, nodeId)` (обход компоненты: узлы/рёбра/пакеты, **несомые ресурсы = выходы∩входы**, суммарная скорость источников) → колбэк `GameUI::ShowInfraGraphInfoWindow`. Окно показывает id сети, что несёт, статус (Delivering/Idle), скорость, число узлов/связей/источников/потребителей/пакетов. (Live-оверлей потока убран по запросу.)

## 17. Тип-система нод (`InfraNode::nodeType`)

| Значение | Смысл |
|----------|-------|
| `NONE` | Универсальная нода — к ней может подключаться любой тип инфраструктуры. Используется для здание-привязанных нод и нод до введения типизации. |
| `GAS_PIPE` | Нода газовой трубы |
| `LIQ_PIPE` | Нода жидкостной трубы |
| `CONVEYOR` | Нода конвейера |
| `ELECTRIC` | Нода ЛЭП (в т.ч. промежуточные столбы) |

`AddNode` автоматически выставляет `nodeType = NONE` если `linkedBuilding != INVALID_ENTITY`.

`InfraSegment::poleNodeIds` — вектор ID промежуточных ELECTRIC-нод без рёбер. Заполняется в `SpawnElectricSegment`, используется в `DeleteSegmentAt` для защиты от преждевременного прунинга.
