# Building System Architecture

Полное описание системы управления зданиями в проекте SocialistRepublic.

---

## 📋 Содержание

1. [Обзор системы](#обзор-системы)
2. [Основные компоненты](#основные-компоненты)
3. [Структуры данных](#структуры-данных)
4. [Рабочий процесс](#рабочий-процесс)
5. [Библиотека зданий](#библиотека-зданий)
6. [Редактор зданий](#редактор-зданий)
7. [Адаптация к террейну](#адаптация-к-террейну)
8. [Интеграция с дорогами](#интеграция-с-дорогами)
9. [Thumbnail система](#thumbnail-система)
10. [Шахты и MineralSystem интеграция](#шахты-и-mineralsystem-интеграция)
11. [UI: информационные окна зданий](#ui-информационные-окна-зданий)

---

## Обзор системы

**BuildingSystem** — это комплексная система управления зданиями в городском симуляторе. Система включает:

- **BuildingLibrary** — загрузка и инстанцирование шаблонов зданий из JSON конфигов
- **BuildingEditor** — редактор для размещения, выбора, удаления и модификации зданий
- **BuildingComponent** — ECS-компоненты для хранения параметров зданий (тип, износ, стоимость)
- **BuildingRoadConnector** — интеграция с системой дорог (определение доступности зданий)
- **BuildingThumbnailRenderer** — предпросмотр зданий в UI
- **Ground Adaptation** — автоматическое приспособление зданий к террейну (сглаживание и фундамент)

**Ключевые особенности:**

- ECS-интеграция с Wicked Engine
- Многоуровневые иерархии моделей (FBX)
- Footprint grid для коллизий и проверки размещения
- Автоматическое выравнивание по террейну
- Двусторонняя индексация здание↔дорога

---

## Модульные здания («типовое строительство»)

Жилые типовые дома собираются из секций-модулей как **один логический ECS-объект** (пикается/сносится/сохраняется как единое здание). Управляется ключом `modular` в `resources/config/buildings.json`; уникальные (не типовые) проекты остаются одиночным FBX (`modular` отсутствует).

**Файлы:** `world/buildings/ModularBuildingComponent.h` (новый компонент), `BuildingLibrary.{h,cpp}` (загрузка модулей + сборка), `world/tools/BuildingEditor.{h,cpp}` (суб-режим наращивания), `GameState.cpp` (менеджер/диспетч/callbacks/сейв), `GameUI.cpp` (кнопка **Extend**).

### JSON
```jsonc
{ "name": "panel_house", "display_name": "Panel House", "type": "RESIDENTIAL",
  "modular": {                              // наличие блока = здание модульное
    "single":  "…/testA.fbx",               // базовая одиночная секция (= base prefab, thumbnail, ghost)
    "row":     "…/testA.fbx",               // рядовая (прямое продолжение)
    "end_left":"…/testA.fbx", "end_right":"…/testA.fbx",   // торцевые (лево/право)
    "corner_left":"…/testA.fbx", "corner_right":"…/testA.fbx" }, // угловые (поворот влево/вправо)
  "residential": { "apartment_count": 4, "max_residents": 30, … } }   // ПЕР-СЕКЦИЮ
```
Каждый kind грузится как отдельный внутренний префаб `"<name>::<kind>"` (SINGLE == сам base). Внутренние модули **не** показываются в меню строительства (`CreateBuildingSelectionUI` фильтрует по наличию `BuildingConfig`). Пустой путь kind → fallback на SINGLE.

### Модель данных (`ModularBuildingComponent`)
Полилиния ячеек на целочисленной сетке в локальной системе здания: `sections[]` = `{gx, gz, kind, yawQuad}`, `spacing` = ширина SINGLE по локальной X (шаг тайлинга), `anchor` = center-bottom bbox ячейки (0,0). **Kind выводится из полилинии** (`DeriveModularKinds`), хранятся только ячейки+ориентация: концы → `END_LEFT`(front)/`END_RIGHT`(back), прямые внутренние → `ROW`, изломы 90° → `CORNER_*` (знак векторного произведения in×out). n==1 → `SINGLE`.

### Сборка (`BuildingLibrary`)
- `Instantiate(name)` при `cfg.modular` → `InstantiateModular`: пустой root (Building+Residential+Modular компоненты) + одна SINGLE-секция. `PlaceBuilding` не менялся (копирует трансформ превью в root; obstacle/flatten по base-префабу single).
- `RebuildModularVisual(root)`: `DeriveModularKinds` → снести старые секции (`m_modularSectionChildren`) → для каждой секции `InstantiateVisual("<name>::<kind>")`, локальный трансформ `L = T(desiredCB) · Ry(yaw) · T(-mcb)`, `Component_Attach(sec, root, true)`. Секции шарят per-kind меш/материал (GPU-инстансинг).

### Наращивание (суб-режим, `BuildingEditor`)
Выбор здания → кнопка **Extend** (только модульные, жилые) → `BeginModularExtend(root)`. Пока активно, инструмент здания перехвачен (нет обычной постановки/выбора), окно скрыто. Покадрово `UpdateModularExtend`: raycast террейна → локальные grid-коорды → ближний конец → кандидат-ячейка. **Прямо/поворот выбирается автоматически по курсору**: перпендикулярное смещение за торец > 0.5 клетки → угол в ту сторону (полилиния изгибается, старый конец автоматически станет `CORNER_*`), иначе прямое продолжение. Ghost = END-модуль в кандидат-ячейке. ЛКМ — коммит (`insert`/`push_back` → `RebuildModularVisual`), ESC — выход. На коммите: **суммирование жителей** (`ResidentialComponent.maxResidents/apartmentCount += пер-секцию`, callback → `CitizensSystem::SettleResidents(mix)`), flatten новой ячейки, пересбор комбинированного obstacle (`UpdateModularObstacle`: объединённый world-AABB + собственная footprint-сетка root-local для road-collision/воды), re-register raycast-whitelist (id секций сменились).

### Сохранения (v7)
`ModularBuildingComponent` дописан опциональным полем в запись здания `SerializeBuildings` (после resourceComponentMgr). На загрузке: `Instantiate` даёт single-заглушку → `readOpt` восстанавливает полилинию → `RebuildModularVisual` пересобирает корпус; `PostLoadRebuild`→`RegisterPlacedBuilding` для модульных зовёт `UpdateModularObstacle`. Старые сейвы (`<7`) секцию пропускают (jump-position выравнивает поток).

### Ограничения v1
Перпендикулярный офсет угловых секций реализован обобщённо через разницу bbox (для одинаковых testA-модулей = 0 — заменить реальными моделями single/row/end/corner для точной подгонки стыков). Foundation/contact-shadow строятся только под первой (single) секцией. Превью показывает только новый торец, сам угловой модуль — после коммита.

---

## LOD (уровни детализации) — здания и машины

4 уровня: **LOD0 = полная модель**, LOD1/2/3 — упрощённые. Пути к моделям LOD указываются в JSON (`"lods": [lod1, lod2, lod3]`). Если файла нет — **цветной куб-фоллбэк** (LOD0 красный, LOD1 оранжевый, LOD2 голубой, LOD3 фиолетовый), чтобы переключение было видно ещё до появления реальных LOD-мешей. Общий конфиг — `debug.h`: `g_lodEnabled`, `g_buildingLodDist[3]`, `g_vehicleLodDist[3]`, `g_lodFallbackColor[4][4]`, хелпер `SelectLodLevel(dist, t[3])`. Переключение — покадрово `GameState::UpdateLOD()` (в главном цикле после трафика), по дистанции камеры до объекта.

**Здания (переключение renderable):** `LODComponent` на корне (`levelObjects[4]`, рантайм-только, НЕ сериализуется — пересобирается в `Instantiate`/`RebuildModularVisual`). Уровень 0 = детальная иерархия (или секции модульного); уровни 1..3 = либо инстанс упрощённого префаба (`cfg.lodPrefab[k]`, грузится в `Initialize` как `"<name>#lodK"`), либо один общий цветной куб (`m_lodCubeMesh[3]`, unit-cube, масштабируется под bbox). `BuildLODForBuilding` создаёт уровни (1..3 скрыты `SetRenderable(false)`); `UpdateLOD` включает объекты активного уровня, гасит остальные (запись только при смене уровня). Модульные здания — всегда куб по комбинированному bbox (форма динамична). Скрытые LOD-объекты исключены из пикинга (`IsRenderable()`-гейт в `RaycastBuildingsOnly`/`RaycastFromMouse`).

**Текстуринг LOD-моделей — общий JSON с родителем.** `LoadPrefab(prefabName, modelPath, iconPath, configModelPath)` получил 4-й параметр: путь, из которого берётся `<name>.json` для текстур (по умолчанию — сам `modelPath`). Для уровней `lods[]` LOD-загрузка (`BuildingLibrary::Initialize`) вызывает `LoadPrefab(lodName, path, "", cfg.model)` — `configModelPath = cfg.model` заставляет её читать **тот же** JSON, что и полная модель, вместо поиска `<lod-путь>.json` рядом с LOD-фбх. Раньше при отсутствии отдельного JSON для LOD-модели генерировался новый шаблон (`WriteConfigTemplate`) с путями по конвенции `<matName>_albedo.dds`, которые почти никогда не совпадали с реальными файлами → LOD-уровни рендерились с белым fallback-материалом. Требование для корректной работы: **LOD-меш должен использовать те же имена материалов**, что и полная модель (обычная практика при decimate/ретопологии с сохранением материалов) — тогда `ApplyBuildingTextures` находит совпадение по имени и подставляет те же текстуры. Отдельный `<lod-путь>.json` для LOD-уровней теперь никогда не создаётся.

**Машины (свап meshID):** `VehicleType.lodMesh[4]` (0 = полный меш). `BuildLODMeshes` строит уровни 1..3: merged-меш из FBX (`"lods"` в JSON рядом с моделью) или цветной куб размера машины. `TrafficSystem::UpdateLOD(cameraEye)` меняет `ObjectComponent.meshID` инстанса по дистанции (трек `VehicleInstance.activeLod`). Куб для FBX-типа = реальные габариты (scale 1), для процедурного = unit (instanceScale несёт габариты) — свап масштабно-консистентен.

**Debug UI:** окно **LOD** в DEBUG-лаунчере — чекбокс «Enable LOD» + секции **BUILDINGS** и **VEHICLES**, по 3 слайдера дистанций (пишут в `g_*LodDist[]` в рантайме).

---

## ⛔ ОБЯЗАТЕЛЬНОЕ ПРАВИЛО: фиксированный набор типов зданий

`BuildingType` — это **категория поведения**, а НЕ название здания. Список типов **ЗАКРЫТ**. Не добавляй новые значения enum под каждое новое здание — различай здания через `display_name` (JSON) и параметры конфига (ресурсы, штат, ёмкости). «powerplant» и «gold_factory» — оба `FACTORY`; «bank» — `RESIDENTIAL`.

| Тип | Назначение |
|---|---|
| `RESIDENTIAL` | Жилой дом — хранилище жителей (популяция/возрастная гистограмма). |
| `FACTORY` | Завод — потребляет входные ресурсы, производит выходные (скорость `ratePerHour` в ед/игр.час). Все производства (золото, электростанция и т.д.) — это `FACTORY`. |
| `MINE` | Шахта — добывает ресурс из `MiningSite`, на котором стоит. |
| `SHOP` | Магазин — раздаёт ресурсы жителям по потребностям *(заглушка)*. |
| `STORAGE` | Хранилище — принимает излишки продукции по правилам фазы/whitelist/одно-типности (см. «Склады» ниже). |
| `EDUCATION` | Образование — детсад/школа/университет; жители по возрасту ходят в ближайшее (ёмкость мест), см. [CLAUDE_CITIZENS.md](CLAUDE_CITIZENS.md). |
| `EMERGENCY` | Экстренные службы (скорая/пожарные/милиция/безопасность) *(заглушка)*. |
| `CULTURAL` | Культура/отдых жителей *(заглушка)*. |

Новое здание = новый JSON-entry (`name`, `display_name`, `model`, существующий `type`, параметры). Новый ТИП заводить только если у поведения нет ни одной подходящей категории И появляется отдельная система под него — тогда расширять и эту таблицу.

**JSON-конфиг (`resources/config/buildings.json`):**
```jsonc
// FACTORY: вход→выход, rate = ед/игр.час (ResourceComponent)
{ "name": "refinery", "display_name": "Gold Refinery", "type": "FACTORY",
  "workers_required": 4,
  "resources": { "inputs": [{ "resource_id": "dore_alloy", "rate": 60 }],
                 "outputs": [{ "resource_id": "gold_ingot", "rate": 10 }] } }
// STORAGE (по фазе): принимает ЛЮБОЙ ресурс своей категории. SOLID — мультитип;
// LIQUID/GAS/UNIQUE — одно-тип (блокируется на первом ресурсе до полного опустошения).
{ "name": "warehouse", "display_name": "Solid Warehouse", "type": "STORAGE",
  "storage": { "category": "SOLID", "capacity": 5000 } }
// STORAGE (whitelist): принимает ТОЛЬКО перечисленные ресурсы (слоты предсоздаются).
{ "name": "treasury", "display_name": "Treasury", "type": "STORAGE",
  "storage": { "category": "UNIQUE",
               "resources": [ { "resource_id": "gold_ingot", "capacity": 100000 } ] } }
// EDUCATION: subtype = kindergarten|school|university; education.capacity = мест учащихся.
{ "name": "school", "display_name": "School", "type": "EDUCATION",
  "subtype": "school", "education": { "capacity": 200 } }
```
`worker_inertia_days > 0` — продолжать работу без штата N дней (электростанция). `workers_required` опускается → 0 (без персонала).

### Склады (STORAGE) — правила приёма
`StorageComponent` (`BuildingComponent.h`) хранит `phase` (категория ресурса: SOLID/LIQUID/GAS/UNIQUE), `singleType` (одно-типность), `whitelist` (опц. список конкретных id) и динамические `slots`. Наполняются НЕ через сеть, а глобальным overflow в `EconomySystem::CollectIntoWarehouse` (излишки продукции выше `kWarehouseKeep` производителя). Правила приёма — `StorageComponent::AcceptsResource(id, phase)`:
- **По фазе** (whitelist пуст): принимает любой ресурс, у которого `ResourceDefinition.category == phase`. SOLID — много слотов; LIQUID/GAS/UNIQUE — `singleType`: пока слот непуст, другой ресурс не берётся; при опустошении слот удаляется (`PruneEmptyDynamicSlots`) → можно перезаблокироваться.
- **Whitelist** (задан `storage.resources[]`): принимает ТОЛЬКО эти id (фаза игнорируется), их слоты предсоздаются. `gold_ingot` — резерв золота (наполняется `DepositGold`, не overflow'ом). Поля правил config-derived (из JSON на `Instantiate`), в сейв пишутся только `slots` (формат не менялся).

---

## Основные компоненты

### 1. **BuildingComponent** (ECS компоненты)

**Файл:** `src/headers/world/buildings/BuildingComponent.h`

Три основных компонента хранят данные о зданиях в ECS:

#### BuildingComponent (базовая информация)

```cpp
// FIXED set — см. правило выше. Тип = категория поведения, не имя.
enum class BuildingType : uint32_t {
    NONE = 0, RESIDENTIAL, FACTORY, MINE, SHOP, STORAGE, EDUCATION, EMERGENCY, CULTURAL
};

struct BuildingComponent {
    BuildingType type = BuildingType::NONE;  // Категория поведения
    std::string  name;                       // Отображаемое имя (JSON "display_name", != type)
    float wear = 0.0f;                        // Износ (0..1)
    uint32_t constructionYear = 0;            // Год постройки
    float cost = 0.0f;                        // Стоимость постройки (деньги)
    bool isActive = true;                     // On/off переключатель
    int32_t workersRequired = 0;              // Взрослых нужно для работы
    float workerInertiaDays = 0.0f;           // Сколько дней работать без штата (электростанция)

    void Serialize(wi::Archive& archive, wi::ecs::EntitySerializer& seri);
};
```

**Имя ≠ тип:** `display_name` хранится в `BuildingComponent.name` (из JSON, fallback = `name`-id) и показывается первой строкой окна информации. Канонический `BuildingLibrary::GetBuildingTypeName(type)` (static) — единственный источник строк типов; `GameState`/`GameUI` делегируют ему.

#### ResidentialComponent (жилые здания)

```cpp
struct ResidentialComponent {
    int32_t apartmentCount = 0;        // Кол-во квартир
    float heatingQuality = 0.0f;       // Качество отопления (0..1)
    bool hasHeating = false;           // Есть ли отопление
    
    void Serialize(wi::Archive& archive, wi::ecs::EntitySerializer& seri);
};
```

#### FactoryComponent (производство)

```cpp
struct FactoryComponent {
    std::string inputResource;         // Ресурс на входе (уголь, железо и т.д.)
    std::string outputResource;        // Ресурс на выходе (пластик, сталь и т.д.)
    float productionRate = 0.0f;       // Скорость производства (ед./сек)
    
    void Serialize(wi::Archive& archive, wi::ecs::EntitySerializer& seri);
};
```

---

### 2. **BuildingLibrary** (управление шаблонами)

**Файл:** `src/headers/world/buildings/BuildingLibrary.h`

Главный класс для управления шаблонами зданий. Загружает конфигурацию из JSON и создаёт инстансы.

#### BuildingPrefab (шаблон здания)

```cpp
struct BuildingPrefab {
    wi::ecs::Entity rootEntity;        // Корневая сущность шаблона в prefabScene
    std::string name;                  // Название (например, "residential_1")
    wi::primitive::AABB bounds;        // AABB всех mesh-компонентов
    
    // Convex hull footprint (выпуклая оболочка основания)
    // Проецирует все вершины mesh на XZ в локальном пространстве корня
    std::vector<XMFLOAT2> footprintHull;
    
    // === Footprint Grid (растеризованная сетка занятости) ===
    struct FootprintGrid {
        float originX = 0.f, originZ = 0.f;  // Min угол сетки в локальных координатах
        float cellSize = 0.5f;                // Размер ячейки (метры)
        int cols = 0, rows = 0;               // Размеры сетки
        std::vector<uint8_t> cells;           // Row-major, 1=занята ячейка
        
        bool IsValid() const;
        
        // Проверка занятости с учётом padding (расширения поиска)
        bool IsOccupied(float localX, float localZ, float padding = 0.f) const;
    } footprintGrid;
};
```

**Footprint Grid:**

Служит для быстрой проверки, занята ли область под зданием:

- Каждая ячейка = 0.5м x 0.5м
- Растеризуется из выпуклой оболочки (footprintHull)
- Используется для коллизий с террейном (и потенциально с другими зданиями)
- Padding параметр позволяет проверять область вокруг точки

#### BuildingConfig (конфигурация из JSON)

```cpp
struct BuildingConfig {
    std::string name;                  // Имя в JSON
    std::string model;                 // Путь к FBX модели
    std::string type;                  // Строка типа ("residential", "factory" и т.д.)
    
    // === Базовые параметры ===
    float cost = 0.f;                  // Стоимость постройки
    uint32_t constructionYear = 2025;  // Год постройки
    
    // === Для жилых зданий ===
    int apartmentCount = 0;
    bool hasHeating = false;
    float heatingQuality = 0.f;
    
    // === Для фабрик ===
    std::string inputResource;
    std::string outputResource;
    float productionRate = 0.f;
};
```

#### Ключевые методы BuildingLibrary

```cpp
class BuildingLibrary {
public:
    // Инициализация из JSON конфига
    bool Initialize(const std::string& jsonConfigPath);
    
    // Получить все доступные шаблоны
    const std::vector<BuildingPrefab>& GetPrefabs() const;
    
    // === Создание инстансов ===
    
    // Полная копия с компонентами и иерархией
    wi::ecs::Entity Instantiate(const std::string& name, wi::scene::Scene& targetScene);
    
    // Только визуальные компоненты (mesh, material)
    wi::ecs::Entity InstantiateVisual(const std::string& name, wi::scene::Scene& targetScene);
    
    // Ghost (полупрозрачная предпросмотр) для превью размещения
    wi::ecs::Entity InstantiateGhost(const std::string& name, wi::scene::Scene& targetScene);
    
    // Регистрация компонент-менеджеров для автоматического прикрепления компонентов
    void SetComponentManagers(
        wi::ecs::ComponentManager<BuildingComponent>* buildingMgr,
        wi::ecs::ComponentManager<ResidentialComponent>* residentialMgr,
        wi::ecs::ComponentManager<FactoryComponent>* factoryMgr
    );
    
    // Сбор использованных материалов (для оптимизации)
    void CollectUsedMaterials(const wi::scene::Scene& srcScene, 
                              wi::ecs::Entity rootEntity,
                              std::unordered_set<wi::ecs::Entity>& usedMaterials) const;
};
```

---

### 3. **BuildingEditor** (редактор зданий)

**Файл:** `src/headers/world/tools/BuildingEditor.h`

Инструмент для интерактивного размещения, выделения и удаления зданий.

#### Управление превью: поворот и отражение

| Ввод | Действие |
|------|----------|
| Колесо | Поворот шагом **11.25°** (`ROTATION_STEP_COARSE = π/16`) |
| **Shift** + колесо | Поворот шагом **5.625°** (`ROTATION_STEP_FINE = π/32`) |
| **R** | Поворот на **90°** (`ROTATION_STEP_QUARTER`) |
| **T** | **Отражение** здания (зеркало по локальной оси X) |

Оба шага колеса — точные делители 90° (8 и 16 шагов), а угол считается «округлить-на-решётку, потом
шагнуть» (`snapRotate`), поэтому смешивание грубого и точного шага никогда не даёт дрейф: 90/180/270
всегда достижимы ровно.

**Отражение** = `scale_local.x = -1` (локальный флип **до** yaw: в Wicked `world = S·R·T`). Отрицательный
масштаб инвертирует winding треугольников, а движок выбирает rasterizer-state **по мешу/материалу**, не
по инстансу → меши префаба помечаются `SetDoubleSided(true)` (`MakeHierarchyDoubleSided`), иначе
отражённое здание отсекалось бы back-face culling'ом. Флаг ставится на превью (в т.ч. при смене префаба
в режиме зеркала) и на поставленную копию. Футпринт/`worldToLocal` инвертируются автоматически (обратная
матрица), поэтому коллизии и grid-lookup работают без правок.

> **Конфликт клавиш:** `T` — ещё и debug-хоткей теста добычи в `GameState`; он гейтится через
> `!m_buildingEditor->IsPlacingBuilding()`.

#### PlacedBuildingObstacle (препятствие здания)

```cpp
struct PlacedBuildingObstacle {
    wi::primitive::AABB worldAABB;          // Coarse AABB для быстрых проверок
    XMFLOAT4X4 worldToLocal;                // Матрица трансформации мир→локальное
    
    // Указатель на grid шаблона (безопасен, т.к. библиотека существует дольше)
    const BuildingLibrary::BuildingPrefab::FootprintGrid* grid = nullptr;
};
```

#### Ключевые методы

```cpp
class BuildingEditor {
public:
    BuildingEditor(SurfaceTerrain& terrain, 
                   GameState& gameState,
                   wi::ecs::Entity cameraEntity,
                   BuildingLibrary& buildingLib,
                   CameraController* camCtrl = nullptr);
    
    // === Основные операции ===
    void RemovePreview();              // Убрать ghost превью
    void PlaceBuilding();              // Разместить здание (создать из превью)
    void RemoveBuilding();             // Удалить выбранное здание
    void SelectBuilding();             // Выбрать здание под курсором
    
    // === Raycast ===
    wi::ecs::Entity RaycastBuildingsOnly(const wi::primitive::Ray& ray);
    
    // === Debug ===
    void DrawDebugFootprint();         // Визуализировать footprint
    void DrawDebugAABB();              // Визуализировать AABB
    
    // === Параметры ===
    bool IsTerrainFlattenEnabled() const;
    bool IsFoundationEnabled() const;
    bool IsDemolishMode() const;
    
    void SetTerrainFlattenEnabled(bool v);
    void SetFoundationEnabled(bool v);
    void SetDemolishMode(bool v);
    
    // === Состояние ===
    bool IsPlacingBuilding() const;
    std::string GetSelectedBuildingName() const;
    wi::ecs::Entity GetPreviewEntity() const;
    wi::ecs::Entity GetSelectedObject() const;
    wi::ecs::Entity GetSelectedEntity() const;
    
    void SetSelectedBuildingName(const std::string& name);
    void SetIsPlacingBuilding(bool isPlacing);
    void SetEntityPreview(wi::ecs::Entity entity);
    void SetEntitySelected(wi::ecs::Entity entity);
    
    // === Callbacks для интеграции с дорогами ===
    using PlacedCallback = std::function<void(wi::ecs::Entity, const XMFLOAT3&)>;
    using RemovedCallback = std::function<void(wi::ecs::Entity)>;
    
    void SetPlacedCallback(PlacedCallback cb);   // После размещения здания
    void SetRemovedCallback(RemovedCallback cb); // При удалении здания
    
    // === Получить размещённые препятствия ===
    const std::unordered_map<wi::ecs::Entity, PlacedBuildingObstacle>&
        GetPlacedObstacles() const;
};
```

#### Ground Adaptation (адаптация к террейну)

```cpp
struct FootprintAnalysis {
    float aboveGroundRatio = 0.f;      // Часть здания, которая выше terrein
    float minGroundY = 0.f;            // Минимальная высота terrein под зданием
    float buildingBottomY = 0.f;       // Низ здания
    
    std::vector<XMFLOAT2> worldHull;   // Выпуклая оболочка в миру (XZ)
    XMFLOAT2 aabbMin, aabbMax;         // AABB оболочки (XZ)
    
    XMMATRIX worldToLocal;             // Для grid lookup
    const BuildingLibrary::BuildingPrefab::FootprintGrid* grid;
    
    XMFLOAT4X4 buildingWorldMatrix;    // Матрица здания в миру
    XMFLOAT2 localExtentMin, localExtentMax;  // Локальные границы (с padding)
    float localBottomY;                // Локальный Y низа здания
};

// Анализ footprint под зданием
FootprintAnalysis AnalyzeFootprint(const std::vector<XMFLOAT2>& worldHull,
                                   float buildingBottomY) const;

// Сглаживание terrein под зданием
void FlattenTerrainUnderBuilding(const FootprintAnalysis& fa);

// Покраска "голой земли" (SPECIAL_DIRT) по footprint'у — независимо от
// flatten/foundation, вызывается всегда при установке здания и при росте
// модульной секции. Плавно затухает к внешнему краю сглаживающего кольца
// (см. CLAUDE_TERRAIN.md §5c, PaintMaterialWithPredicate).
void PaintGroundUnderBuilding(const FootprintAnalysis& fa);

// Общий core/ring для FlattenTerrainUnderBuilding + PaintGroundUnderBuilding —
// расширяется под разрешение террейна (см. §Параметры ниже).
void GetFootprintPadding(float& outCorePadding, float& outRing) const;

// Создание фундамента
wi::ecs::Entity SpawnFoundationMesh(const FootprintAnalysis& fa);

// Полная адаптация (сглаживание + фундамент)
void ApplyBuildingGroundAdaptation(wi::ecs::Entity placedEntity,
                                   const wi::primitive::AABB& localBounds,
                                   const XMFLOAT4X4& worldMatrix,
                                   float rotationY);
```

**Константы адаптации:**

```cpp
static constexpr float FOOTPRINT_PADDING   = 0.6f;   // Расширение для сглаживания (м/сторона)
static constexpr float ABOVE_GROUND_THRESH = 0.5f;   // Порог для определения "в воздухе"
static constexpr int   FOOTPRINT_SAMPLES   = 7;      // Сетка семплирования (7x7)
static constexpr float FOUNDATION_BURIAL   = 0.3f;   // Погружение фундамента (м)
```

---

### 4. **BuildingRoadConnector** (интеграция с дорогами)

**Файл:** `src/headers/world/buildings/BuildingRoadConnector.h`

Двусторонняя индексация между зданиями и узлами дорожной сети. Определяет доступность зданий.

#### Ключевые методы

```cpp
class BuildingRoadConnector {
public:
    void Initialize(roads::RoadGraph* graph, BuildingEditor* editor);
    
    // === Event handlers (вызываются из BuildingEditor и RoadSDFSystem) ===
    
    // При размещении здания
    void OnBuildingPlaced(wi::ecs::Entity entity, const XMFLOAT3& worldPos);
    
    // При удалении здания
    void OnBuildingRemoved(wi::ecs::Entity entity);
    
    // При изменении графа дорог (вызывает callback RoadSDFSystem)
    void OnRoadGraphChanged();
    
    // === Queries ===
    
    // Road узлы, доступные из здания
    const std::vector<uint32_t>& GetConnectedNodes(wi::ecs::Entity entity) const;
    
    // Здания, имеющие доступ к дорожному узлу
    std::vector<wi::ecs::Entity> GetBuildingsAtNode(uint32_t nodeId) const;
    
    // Имеет ли здание хотя бы один доступный узел
    bool IsConnected(wi::ecs::Entity entity) const;
    
    // === Статистика ===
    size_t GetConnectedBuildingCount() const;  // Зданий с дорогой доступом
    size_t GetOrphanCount() const;             // Зданий без дороги доступа
    size_t GetTotalBuildingCount() const;      // Всего отслеживаемых зданий
    
    // === Debug ===
    void DebugDraw() const;                    // Визуализировать соединения
    void DrawPreviewConnection(const XMFLOAT3& worldPos) const; // Preview при размещении
    bool IsDebugDrawEnabled() const;
    void SetDebugDraw(bool v);
    
    // === Конфигурация ===
    void SetConnectionRadius(float r);        // Макс. расстояние до узла
    float GetConnectionRadius() const;
    
    void SetMaxConnectionsPerBuilding(int n);  // Макс. узлов на здание
    int GetMaxConnectionsPerBuilding() const;
};
```

#### Внутренние структуры

```cpp
private:
    // Cached позиции для переподключения при изменении графа
    std::unordered_map<wi::ecs::Entity, XMFLOAT3> m_buildingPositions;
    
    // Двусторонний индекс
    std::unordered_map<wi::ecs::Entity, std::vector<uint32_t>> m_buildingToNodes;
    std::unordered_map<uint32_t, std::vector<wi::ecs::Entity>> m_nodeToBuildings;
    
    // Параметры подключения
    float m_radius = 25.0f;           // Радиус поиска узлов
    int m_maxConnections = 5;         // Макс. узлов на здание
    bool m_debugDraw = true;
```

---

### 5. **BuildingThumbnailRenderer** (предпросмотр)

**Файл:** `src/headers/world/buildings/BuildingThumbnailRenderer.h`

Асинхронный рендер миниатюр зданий для UI.

```cpp
class BuildingThumbnailRenderer {
public:
    void Start(BuildingLibrary& library);  // Начать рендеринг всех зданий
    void Update();                         // Одна миниатюра за кадр
    bool IsComplete() const;               // Все ли отренданы
    
    wi::Resource GetThumbnail(const std::string& buildingName) const;
    
private:
    struct ThumbnailEntry {
        std::string name;
        wi::graphics::Texture renderTarget;  // RT для рендеринга
        wi::graphics::Texture depthBuffer;   // Depth буфер
        wi::Resource texture;                // Итоговая текстура для UI
        bool rendered = false;
    };
    
    std::vector<ThumbnailEntry> m_entries;
    static constexpr uint32_t THUMBNAIL_SIZE = 128;  // 128x128 пиксель
};
```

**Особенности:**

- Асинхронный рендеринг (одна миниатюра в кадр, чтобы не упасть FPS)
- Сортирует по расстоянию от камеры для правильного Z-ordering
- Использует орто-камеру для консистентного превью

---

## Структуры данных

### JSON Конфигурация

Пример `buildings_config.json`:

```json
{
  "buildings": [
    {
      "name": "residential_1",
      "model": "assets/models/residential_1.fbx",
      "type": "residential",
      "cost": 50000,
      "constructionYear": 2020,
      "apartmentCount": 20,
      "hasHeating": true,
      "heatingQuality": 0.8
    },
    {
      "name": "factory_1",
      "model": "assets/models/factory_1.fbx",
      "type": "factory",
      "cost": 200000,
      "constructionYear": 2015,
      "inputResource": "coal",
      "outputResource": "electricity",
      "productionRate": 100.5
    }
  ]
}
```

### ECS Иерархия

Структура размещённого здания в сцене:

```
RootEntity (ObjectComponent, TransformComponent)
├── MeshEntity (MeshComponent, MaterialComponent)
├── MeshEntity2 (MeshComponent, MaterialComponent)
└── ...
+ BuildingComponent
+ [ResidentialComponent | FactoryComponent | ...]  // Если есть
```

При размещении:

```
Placed Building
├── Visual Tree (из Instantiate)
├── Foundation Mesh (если enabled)
└── Selection Quads (если выбрано)
```

---

## Рабочий процесс

### 1. Инициализация библиотеки

```cpp
BuildingLibrary library;
library.Initialize("data/buildings_config.json");

// Регистрация компонент-менеджеров для автозаполнения
library.SetComponentManagers(
    scene.CreateComponentManager<BuildingComponent>(),
    scene.CreateComponentManager<ResidentialComponent>(),
    scene.CreateComponentManager<FactoryComponent>()
);
```

### 2. Инициализация редактора

```cpp
BuildingEditor editor(terrain, gameState, cameraEntity, library, cameraCtrl);

// Callbacks интеграции с дорогами
BuildingRoadConnector roadConnector;
roadConnector.Initialize(&roadSystem.GetGraph(), &editor);

editor.SetPlacedCallback([&roadConnector](wi::ecs::Entity entity, const XMFLOAT3& pos) {
    roadConnector.OnBuildingPlaced(entity, pos);
});

editor.SetRemovedCallback([&roadConnector](wi::ecs::Entity entity) {
    roadConnector.OnBuildingRemoved(entity);
});

// После RebuildGraph() дорог
roadSystem.SetGraphChangedCallback([&roadConnector]() {
    roadConnector.OnRoadGraphChanged();
});
```

### 3. Размещение здания

```cpp
// В UI: выбрать тип здания
editor.SetSelectedBuildingName("residential_1");
editor.SetIsPlacingBuilding(true);

// Каждый кадр: обновить превью
wi::primitive::Ray ray = GetMouseRay();
wi::ecs::Entity previewEntity = library.InstantiateGhost("residential_1", scene);
editor.SetEntityPreview(previewEntity);

// При клике: разместить
editor.PlaceBuilding();  // Вызывает PlacedCallback

// Система автоматически:
// 1. Сопоставляет건물 с новой сущностью
// 2. Вычисляет footprint analysis
// 3. Сглаживает террейн
// 4. Создаёт фундамент
// 5. Подключает к дорогам
```

### 4. Выбор и удаление

```cpp
// Raycast
wi::ecs::Entity clickedBuilding = editor.RaycastBuildingsOnly(ray);

if (clickedBuilding != wi::ecs::INVALID_ENTITY) {
    editor.SetEntitySelected(clickedBuilding);
}

// Удаление
if (deletePressed && editor.GetSelectedEntity() != wi::ecs::INVALID_ENTITY) {
    editor.SetEntityToRemove(editor.GetSelectedEntity());
    editor.RemoveBuilding();  // Вызывает RemovedCallback
}
```

### 5. Интеграция с дорогами

```cpp
// Запрос: какие здания доступны из узла сети?
uint32_t roadNodeId = 42;
auto buildingsAtNode = roadConnector.GetBuildingsAtNode(roadNodeId);

// Запрос: какие дороги доступны из здания?
wi::ecs::Entity building = GetPlayerBuilding();
const auto& connectedNodes = roadConnector.GetConnectedNodes(building);

// Статистика
size_t connectedCount = roadConnector.GetConnectedBuildingCount();
size_t orphanCount = roadConnector.GetOrphanCount();
```

---

## Библиотека зданий

### Процесс загрузки

```
JSON Config
    ↓
ParseBuildingType() — преобразовать строку в enum
    ↓
LoadFBXModel() — загрузить 3D модель
    ↓
CreatePrefab() — создать шаблон с:
    • Root entity
    • AABB
    • Footprint convex hull
    • Footprint grid (растеризация)
    ↓
BuildingPrefab готов к инстанцированию
```

### Типы инстанцирования

#### Instantiate (полный)
- Копирует всю иерархию (mesh, material, transform)
- Прикрепляет BuildingComponent и специализированные компоненты
- Используется при финальном размещении

#### InstantiateVisual (только визуал)
- Только mesh и material
- Быстрее (меньше копирования)
- Для preview, где не нужны компоненты

#### InstantiateGhost (preview)
- Полупрозрачный материал (alpha = 0.5)
- Используется при размещении для показа места

---

## Редактор зданий

### Ground Adaptation (адаптация к террейну)

#### Проблема
При размещении здания на неровном террейне:
- Часть здания может находиться в воздухе
- Часть может вонзиться в землю

#### Решение

**Шаг 1: Анализ**
```cpp
// Семплирование terrein под зданием (7x7 сетка)
for (int i = 0; i < 7; i++)
    for (int j = 0; j < 7; j++)
        sampleHeight = terrain.GetHeightAt(samplePos);
```

**Шаг 2: Сглаживание (если enabled)**
```cpp
// Если aboveGroundRatio > ABOVE_GROUND_THRESH:
// Применить Гаусс сглаживание к террейну с padding FOOTPRINT_PADDING
FlattenTerrainUnderBuilding(footprintAnalysis);
```

**Шаг 3: Фундамент (если enabled)**
```cpp
// Создать mesh фундамента:
// • Размер: footprint.aabbMin — footprint.aabbMax
// • Высота: от (minGround - FOUNDATION_BURIAL) до minGround
// • Terrain-conforming верхняя поверхность

wi::ecs::Entity foundation = SpawnFoundationMesh(footprintAnalysis);
m_foundationMap[placedEntity] = foundation;  // Кеш для удаления
```

**Шаг 4: Покраска земли (голая земля под зданием, независимо от Шага 2/3)**
```cpp
// "Dirt" (SPECIAL_DIRT) по той же форме footprint'а — grid.IsOccupied,
// либо convex-hull point-in-polygon fallback (см. CLAUDE_TERRAIN.md §5c).
PaintGroundUnderBuilding(footprintAnalysis);
```
**Важно:** покраска НЕ жёсткая маска 0/1 — плавно затухает от `paintInner` (=
`corePadding+m_footprintPaintExpand`, полная сила) до `outerBoundary` (= `corePadding+ring`,
ноль), где `outerBoundary` **обязан** совпадать с внешним краем сглаживающего кольца Шага 2
(`SculptHeightField`'а band `[corePadding, corePadding+ring]`) — иначе текстурный край рвётся
посреди ската и выглядит как приклеенный декаль (см. CLAUDE_TERRAIN.md §5c). `corePadding`/`ring`
берутся из общего `GetFootprintPadding()` — единственного места, которое ОБА шага (2 и 4) обязаны
использовать, чтобы их границы не разъезжались.

**Низкое разрешение террейна (`meshDownsample` большой):** `GetFootprintPadding()` гарантирует
`corePadding ≥ meshXZScale*1.2` и `ring ≥ meshXZScale*1.5` — без этого угол здания мог попасть
строго между двумя вершинами меша (ни одна не помечена «под зданием»), и рельеф там оставался
нетронутым — угол здания «повисал в воздухе» или проваливался. Блюр-кернел `K` Шага 2 тоже
расширяется (`ceil(ring/xzScale)`), когда сработало это уширение — иначе бокс-блюр не успевает
дотянуться до всей увеличенной ленты за `m_flattenSmoothIters` проходов.

#### Параметры

```cpp
FOOTPRINT_PADDING   = 0.6f;    // м с каждой стороны
ABOVE_GROUND_THRESH = 0.5f;    // 50% выше = сглаживать
FOOTPRINT_SAMPLES   = 7;       // 7x7 проверка
FOUNDATION_BURIAL   = 0.3f;    // м ниже min terrain
m_footprintPaintEnabled = true; // вкл/выкл покраску земли (Шаг 4)
m_footprintPaintExpand  = 0.5f; // доп. отступ покраски сверх flatten-контура (м)
```

---

## Интеграция с дорогами

### Двусторонний индекс

```
Building Entity
    ↓
ConnectBuilding(entity, worldPos)
    ↓
FindNearbyNodes(pos) → [nodeId1, nodeId2, ...]  // Max 5 узлов в radius 25м
    ↓
m_buildingToNodes[entity] = [nodeId1, nodeId2, ...]
m_nodeToBuildings[nodeId1].push_back(entity)
m_nodeToBuildings[nodeId2].push_back(entity)
```

### Подключение к рёбрам дорог (не только к узлам)

**Проблема:** раньше здание присоединялось только к **узлам** графа (`RoadNode` — концы master-сегментов/перекрёстки). На vehicle-графе узлы стоят лишь на концах сегментов, поэтому здание у **середины** длинного прямого сегмента не находило узла в зоне → становилось «orphan», хотя дорога проходит вплотную.

**Решение:** детект **ребра** (центрлинии сегмента). `BuildingRoadConnector` получает указатель на список сегментов (`SetRoadSegments(&RoadSDFSystem::GetAllSegments())`, выставляется в `BuildingRoadConnectorInit`). `FindAccessNodes` объединяет:
1. **узлы в зоне** (как раньше) — перекрёстки/концы рядом со зданием;
2. **конечные узлы рёбер, проходящих через зону**: для каждой подключаемой дорожной центрлинии (`IsConnectableVehicleSegment`: `IS_MASTER_LANE` & !`IS_PEDESTRIAN`/`IS_BRIDGE`/`IS_TUNNEL` — одна чистая центрлиния на дорогу) считается ближайшая точка к центру здания (`ClosestPointOnSegmentCenterline`, безье/прямая). Если она в ориентированной зоне — её **концы** мапятся на узлы графа по позиции (`FindNearestNode`, допуск = `width*0.5 + 3м`, чтобы достать боковые узлы полос). Узлы могут лежать **далеко за** зоной — это и есть «наикратчайший путь здание→дорога».

> **Важно:** vehicle-граф `m_graph` строится из **полосных** сегментов — master-полосы исключены (`RoadSDFSystem::RebuildGraph`), их центр-узлы слились бы с узлами полос. Поэтому master даёт только геометрию центрлинии, а узел берётся `FindNearestNode` по концам (а не по индексу сегмента).

Результат дедуплицируется, сортируется по XZ-расстоянию до центра, режется до `m_maxConnections`.

**Пешеходный граф — настоящее спур-РЕБРО «дверь → тротуар»** (`AttachPedestrianEdge`). Раньше пешеходный коннект разрезал ближайшее ребро тротуара и делал узлом здания сам узел-разрез `nP` **на тротуаре** — житель фактически телепортировался на тротуар (ребра «дверь→тротуар» не было). Теперь коннект строит **полноценное ребро графа**:
1. Проекция центра здания на ближайшее ребро тротуара в зоне → узел привязки `nP` (существующий конец / переиспользованный узел-разрез / свежий De-Casteljau split ребра тротуара — как раньше).
2. Добавляется **узел-порог `nD` в центре здания** (`graph->AddNode(center)`, leaf, никогда не мержится — у каждого здания своя дверь).
3. Добавляется **спур-ребро `nD──nP`** (`ConnectSegmentToNodes` + прямые 1/3-2/3 безье-CP, чтобы житель шёл по прямой дверь→тротуар).
   Узлом здания (`GetPedestrianNodes()[0]`) становится `nD`. `PathCache`/`AgentManager` теперь реально ведут жителя от двери по спуру на сеть.

**ID-пространства стабов (disjoint!):** `kPedStubSegBase=0x60000000` — куски тротуара после split (attachable), `kPedDoorstepSpurBase=0x68000000` — сам спур (в поиске рёбер `seg >= kPedDoorstepSpurBase` **пропускается**, чтобы другое здание не прицепилось к чужому спуру). Общий `m_pedStubSegCounter` сбрасывается на каждый `OnRoadGraphChanged` (граф пересобран с нуля). Узел привязки `nP` кешируется в `m_buildingPedAttachNode[entity]` — только для визуализации спура (транзиентно, не сериализуется). Узловые альтернаты в зоне (`FindPedestrianNodesInZone`) сохранены как дополнительные A*-сиды (nD всегда первый).

**Зоны-визуализации (аналог дорог).** У здания две ориентированные зоны (крутятся с footprint): дорожная (`DrawOrientedAccessZone`, зелёная/красная, margin `kZoneMargin=5м`) и **пешеходная** (`DrawOrientedPedestrianZone`, голубая/оранжевая, margin `kPedZoneMargin=14м`). Каждая — свой чекбокс в окне здания («Road zone» / «Ped zone»; третий — «Walk reach» walkshed) → `SetZoneVisible`/`SetPedZoneVisible`, рисуются в `SubmitAccessZones`/`SubmitPedAccessZones`. Пешеходная зона + спур `nD──nP` рисуются вместе. Обе зоны + оба линка (дорога зелёный, тропа голубой) показываются и в превью размещения (`DrawPreviewConnection`).

**Перф:** attach зовётся на размещении/`OnRoadGraphChanged` (не каждый кадр). Превью (каждый кадр) и `DebugDraw` бесаллокационны: дорога — `ClosestRoadEdgePointInZone`, тропа — `ClosestPedestrianEdgePointInZone` (нарисованные `IS_PEDESTRIAN` master-центрлинии в `m_segments`) ∪ `NearestNodeInZone` (ловит авто-тротуары, живущие только в графе). Степень `nP` растёт до 3+ от спура, но пешеходный граф **не** грузится на GPU (`UpdateGPUBuffer` только для vehicle `m_graph`) → на SDF-blend/рендер это не влияет.

Сохранения не меняются: пешеходные соединения (nD/спур/nP) детерминированно пересобираются на `OnRoadGraphChanged` / при загрузке из сегментов+графа.

### Переподключение при изменении графа

Когда `RoadSDFSystem::RebuildGraph()` завершится:

```cpp
// RoadSDFSystem вызывает callback:
roadSystem.SetGraphChangedCallback([&connector]() {
    connector.OnRoadGraphChanged();  // Переподключить все здания
});

// BuildingRoadConnector::OnRoadGraphChanged():
// 1. Очистить все стареющие индексы
// 2. Для каждого известного здания:
//    FindNearbyNodes(cachedPosition)
//    Переобновить индексы
```

---

## Thumbnail система

### Процесс

```
BuildingThumbnailRenderer::Start(library)
    ↓
Создать ThumbnailEntry для каждого здания
    ↓
Инициализировать RenderTarget (128x128)
    ↓
BuildingThumbnailRenderer::Update() (каждый кадр)
    ↓
Если не rendered:
    RenderBuilding(entry)  // Одна миниатюра за кадр
        ↓
        Инстансировать InstantiateVisual()
        ↓
        Установить камеру (орто, по bounds)
        ↓
        Render в RT
        ↓
        Сохранить как wi::Resource
        ↓
        Отметить rendered = true
    ↓
При всех rendered: IsComplete() = true
```

### Использование

```cpp
// В UI при отрисовке меню выбора здания:
wi::Resource thumbnail = thumbRenderer.GetThumbnail("residential_1");
DrawImage(thumbnail);  // 128x128 превью
```

---

## Debug Visualization

### BuildingEditor

```cpp
// Включить визуализацию
editor.DrawDebugFootprint();   // Boundary edges footprint'а под зданием
editor.DrawDebugAABB();        // AABB каждого размещённого здания

// Отображает:
// • Green: выпуклая оболочка основания
// • Red: граница grid'а
// • Yellow: selected здание
```

### BuildingRoadConnector

```cpp
roadConnector.SetDebugDraw(true);
roadConnector.DebugDraw();  // Каждый кадр в Render()

// Отображает:
// • Green lines: от здания к подключённым узлам
// • Red spheres: orphan buildings (без дорог доступа)

// При размещении:
roadConnector.DrawPreviewConnection(previewWorldPos);
// • Green sphere: ближайший узел в радиусе
// • Red sphere: если вне радиуса
```

---

## Полный пример workflow

```cpp
// === ИНИЦИАЛИЗАЦИЯ ===
BuildingLibrary library;
library.Initialize("data/buildings_config.json");

BuildingEditor editor(terrain, gameState, cameraEntity, library, camCtrl);
BuildingRoadConnector roadConnector;
roadConnector.Initialize(&roadSystem.GetGraph(), &editor);

// Callbacks
editor.SetPlacedCallback([&](wi::ecs::Entity entity, const XMFLOAT3& pos) {
    roadConnector.OnBuildingPlaced(entity, pos);
});

editor.SetRemovedCallback([&](wi::ecs::Entity entity) {
    roadConnector.OnBuildingRemoved(entity);
});

roadSystem.SetGraphChangedCallback([&]() {
    roadConnector.OnRoadGraphChanged();
});

// === UI: выбор здания ===
std::string selectedBuilding = uiMenu.GetSelectedBuildingName();
editor.SetSelectedBuildingName(selectedBuilding);
editor.SetIsPlacingBuilding(true);

// === ГЛАВНЫЙ ЦИКЛ ===
while (appRunning) {
    // Обновить превью при движении мыши
    wi::primitive::Ray ray = GetMouseRay();
    XMFLOAT3 terrainHit = RaycastTerrainHeight(ray);
    
    // Удалить старый preview
    editor.RemovePreview();
    
    // Создать новый
    wi::ecs::Entity previewEntity = library.InstantiateGhost(selectedBuilding, scene);
    SetEntityPosition(previewEntity, terrainHit);
    editor.SetEntityPreview(previewEntity);
    
    // Debug preview соединения с дорогами
    roadConnector.DrawPreviewConnection(terrainHit);
    
    // При клике: разместить
    if (mouseClicked) {
        editor.PlaceBuilding();
        
        // Система автоматически:
        // 1. Применит адаптацию к terrein
        // 2. Вызовет OnBuildingPlaced callback
        // 3. BuildingRoadConnector подключит здание к дорогам
    }
    
    // Выбор здания (raycast)
    if (rightClick) {
        wi::ecs::Entity clicked = editor.RaycastBuildingsOnly(ray);
        if (clicked != wi::ecs::INVALID_ENTITY) {
            editor.SetEntitySelected(clicked);
        }
    }
    
    // Удаление
    if (deletePressed && editor.GetSelectedEntity() != wi::ecs::INVALID_ENTITY) {
        editor.SetEntityToRemove(editor.GetSelectedEntity());
        editor.RemoveBuilding();
        
        // Система автоматически:
        // 1. Удалит фундамент (если есть)
        // 2. Удалит selection quads
        // 3. Вызовет OnBuildingRemoved callback
        // 4. BuildingRoadConnector отключит здание от дорог
    }
    
    // Debug визуализация
    editor.DrawDebugFootprint();
    editor.DrawDebugAABB();
    roadConnector.DebugDraw();
    
    // Render
    RenderScene();
}

// === QUERIES (для игровой логики) ===

// Какие здания доступны из этого узла дороги?
uint32_t roadNode = 42;
auto accessibleBuildings = roadConnector.GetBuildingsAtNode(roadNode);

// Какие узлы доступны из здания?
wi::ecs::Entity myFactory = GetFactoryBuilding();
const auto& connectedNodes = roadConnector.GetConnectedNodes(myFactory);

// Здание подключено к дорогам?
bool hasAccess = roadConnector.IsConnected(myFactory);

// Статистика для UI
size_t connected = roadConnector.GetConnectedBuildingCount();
size_t orphans = roadConnector.GetOrphanCount();
```

---

## Резюме

BuildingSystem объединяет:

1. **Данные** (BuildingComponent + JSON конфиг)
2. **Библиотеку** (шаблоны, инстанцирование)
3. **Редактирование** (размещение, адаптация к terrein, выбор, удаление)
4. **Интеграцию** (двусторонние связи с дорогами через BuildingRoadConnector)
5. **UI** (thumbnail preview, selection)

Система предназначена для интерактивного размещения разнообразных зданий в городе с автоматической интеграцией в существующую инфраструктуру дорог.

---

## Шахты и MineralSystem интеграция

**Файлы:** `src/headers/world/buildings/BuildingComponent.h`, `src/headers/world/systems/MineralSystem.h`, `src/cpp/GameState.cpp`, `src/cpp/world/systems/MineralSystem.cpp`

### Компоненты шахты

#### MineExtractionMethod

```cpp
enum class MineExtractionMethod : uint8_t {
    QUARRY       = 0,  // Открытый карьер — модифицирует террейн
    UNDERGROUND  = 1   // Шахтный ствол — без модификации террейна
};
```

#### MineComponent

```cpp
struct MineComponent {
    MineExtractionMethod         extractionMethod  = MineExtractionMethod::QUARRY;
    float                        extractionRate    = 5.0f;    // руда/сек
    float                        maxStockpile      = 200.0f;  // макс. буфер
    wi::ecs::Entity              linkedSite        = wi::ecs::INVALID_ENTITY; // MiningSite
    std::vector<wi::ecs::Entity> detectedDeposits; // залежи под footprint (при размещении)
};
```

`detectedDeposits` заполняется при размещении шахты через `DiscoverDepositsUnderFootprint()` — содержит все залежи под footprint здания. `linkedSite` остаётся `INVALID_ENTITY` до тех пор, пока игрок не нарисует зону карьера.

#### Изменения BuildingComponent

```cpp
struct BuildingComponent {
    BuildingType type = BuildingType::NONE;
    float wear = 0.0f;
    uint32_t constructionYear = 0;
    float cost = 0.0f;
    bool isActive = true;  // НОВОЕ: универсальный on/off для любого здания

    void Serialize(wi::Archive& archive, wi::ecs::EntitySerializer& seri);
};
```

`isActive` сериализуется. Для шахты при переключении дополнительно синхронизируется `MiningSite::isActive`.

---

### Workflow размещения шахты

```
PlacedCallback (BuildingType::MINE)
    ↓
DiscoverDepositsUnderFootprint(footprintXZ)
    • Сканирует пространственную сетку MineralSystem
    • PolygonsIntersect(footprint, deposit.contourPoints)
    • Открывает новые залежи (isDiscovered = true)
    • Возвращает все найденные entity (включая ранее открытые)
    ↓
mine->detectedDeposits = результат
mine->linkedSite = INVALID_ENTITY   // зона ещё не нарисована
    ↓
Игрок открывает info window → видит список залежей
    ↓
Нажимает "Draw Zone"
    ↓
ActivateQuarryDraw(mineEntity)      // запускает режим рисования
    ↓
Первый ЛКМ → установить центр круга
Второй ЛКМ (radius > 5м) → ConfirmQuarryDraw(center, radius)
    ↓
AttachBuildingWithZone(mineEntity, circlePolygon, OPEN_PIT)
    ↓
MiningSite создан, linkedDeposits заполнен
ResourceComponent.outputs[resourceId].rate = extractionRate
```

---

### QuarryDrawState

Хранится внутри `GameState`:

```cpp
struct QuarryDrawState {
    bool            active        = false;
    wi::ecs::Entity mineEntity    = wi::ecs::INVALID_ENTITY;
    bool            hasCenter     = false;
    XMFLOAT3        center        = {};
    float           previewRadius = 0.0f;
};
QuarryDrawState m_quarryDraw;
```

**Методы GameState (публичные):**

```cpp
void ActivateQuarryDraw(wi::ecs::Entity mineEntity);
void CancelQuarryDraw();
void ConfirmQuarryDraw(const XMFLOAT3& center, float radius);
bool IsQuarryDrawActive() const { return m_quarryDraw.active; }
```

**Обновление в `Update()`:**

```cpp
if (m_quarryDraw.active && !(m_ui && m_ui->IsPointerOverGUI())) {
    // terrain raycast каждый кадр
    if (!m_quarryDraw.hasCenter) {
        // preview: крест-курсор на террейне
        if (LMB pressed) m_quarryDraw.hasCenter = true;
    } else {
        // preview: оранжевый круг + жёлтая точка в центре
        m_quarryDraw.previewRadius = length(hitPos_xz - center_xz);
        if (LMB pressed && previewRadius > 5.0f)
            ConfirmQuarryDraw(center, previewRadius);
    }
    if (ESC pressed) CancelQuarryDraw();
}
```

Preview рисуется в `Compose()` через `wi::renderer::DrawLine` (RenderableLine).

**`ConfirmQuarryDraw`:**

```cpp
void GameState::ConfirmQuarryDraw(const XMFLOAT3& center, float radius) {
    // Если уже есть linkedSite — открепить старый
    if (mine->linkedSite != INVALID_ENTITY)
        m_mineralSystem->DetachBuilding(mineEntity);

    // Строим 24-вершинный круговой полигон
    std::vector<XMFLOAT2> zone; // 24 сегмента
    for (int i = 0; i < 24; i++) {
        float a = i * (2π/24);
        zone.push_back({center.x + cosf(a)*radius, center.z + sinf(a)*radius});
    }

    // Прикрепить зону к шахте
    wi::ecs::Entity siteEnt = m_mineralSystem->AttachBuildingWithZone(
        mineEntity, zone, MiningSiteType::OPEN_PIT,
        mine->extractionRate, mine->maxStockpile);

    if (siteEnt != INVALID_ENTITY) {
        mine->linkedSite = siteEnt;
        // Настроить ResourceComponent.outputs
        // ...
        m_ui->RefreshBuildingWindowLabel(mineEntity);
    }
}
```

---

### MineralSystem: новые публичные методы

#### DiscoverDepositsUnderFootprint

```cpp
std::vector<wi::ecs::Entity> MineralSystem::DiscoverDepositsUnderFootprint(
    const std::vector<XMFLOAT2>& footprint)
```

- Вычисляет AABB footprint → итерирует ячейки пространственной сетки
- `PolygonsIntersect(footprint, deposit.contourPoints)` для каждого кандидата
- Открывает залежи (`deposit.isDiscovered = true`)
- Возвращает все найденные entity (включая ранее открытые)

#### AttachBuildingWithZone

```cpp
wi::ecs::Entity MineralSystem::AttachBuildingWithZone(
    wi::ecs::Entity buildingEntity,
    const std::vector<XMFLOAT2>& explicitZone,
    MiningSiteType method,
    float extractionRate = 5.0f,
    float maxStockpile   = 200.0f)
```

- Не вычисляет зону автоматически (в отличие от `AttachBuilding`)
- Использует `explicitZone` напрямую как полигон MiningSite
- `CreateMiningSite(explicitZone, method)` → заполняет `linkedDeposits` через свою пространственную проверку
- Регистрирует `m_buildingToSite[buildingEntity] = siteEntity`

---

### Исправление PolygonsIntersect (3-way robust)

**Проблема:** оригинальная версия проверяла только вхождение вершин одного полигона в другой — не обнаруживала случаи, когда нарисованный круг целиком охватывает залежу или когда рёбра пересекаются без вхождения вершин.

**Решение:** 3-уровневая проверка:

```cpp
// 1. Вершины A в полигоне B
for (const auto& p : a) if (PointInPolygon(p, b)) return true;

// 2. Вершины B в полигоне A
for (const auto& p : b) if (PointInPolygon(p, a)) return true;

// 3. Центроиды (критично: игрок рисует круг с центром = центр залежи)
if (PointInPolygon(PolygonCentroid(a), b)) return true;
if (PointInPolygon(PolygonCentroid(b), a)) return true;

// 4. Пересечение рёбер O(n*m)
for (size_t i = 0, ip = na-1; i < na; ip=i++)
    for (size_t j = 0, jp = nb-1; j < nb; jp=j++)
        if (SegmentsIntersect2D(a[ip], a[i], b[jp], b[j])) return true;

return false;
```

`SegmentsIntersect2D` — cross-product тест: два отрезка AB и CD пересекаются, если C и D находятся по разные стороны прямой AB **и** A и B по разные стороны прямой CD.

---

## UI: информационные окна зданий

**Файлы:** `src/headers/ui/GameUI.h`, `src/cpp/ui/GameUI.cpp`

### Расширение BuildingWindow

```cpp
struct BuildingWindow {
    wi::ecs::Entity entity = wi::ecs::INVALID_ENTITY;
    std::shared_ptr<socrep::ui::Window> wnd;
    std::shared_ptr<socrep::ui::Label>  lblInfo;
    std::shared_ptr<socrep::ui::Button> btnAction;        // действие (жильцы и т.д.)
    std::shared_ptr<socrep::ui::Button> btnToggleActive;  // НОВОЕ: Active/Inactive для всех зданий
    std::shared_ptr<socrep::ui::Button> btnDrawQuarry;    // НОВОЕ: Draw Zone только для MINE
    bool hasAction = false;
};
```

`RefreshBuildingWindowLabel` перенесена в **публичную** секцию `GameUI` — вызывается из `GameState::ConfirmQuarryDraw` после успешного создания зоны.

---

### Кнопка Active/Inactive (все здания)

Видна для любого `BuildingComponent`. Управляет `BuildingComponent::isActive`:

```cpp
bw->btnToggleActive->text = bld->isActive ? "Active" : "Inactive";
bw->btnToggleActive->onClick = [this, capturedEntity]() {
    auto* bc = scene.GetComponent<BuildingComponent>(capturedEntity);
    bc->isActive = !bc->isActive;

    // Для шахты — синхронизировать MiningSite::isActive
    if (bc->type == BuildingType::MINE) {
        auto* mine = scene.GetComponent<MineComponent>(capturedEntity);
        if (mine && mine->linkedSite != INVALID_ENTITY) {
            auto* site = mineralSystem->GetMiningSite(mine->linkedSite);
            if (site) site->isActive = bc->isActive;
        }
    }
    RefreshBuildingWindowLabel(capturedEntity);
};
```

---

### Кнопка Draw Zone (только MINE)

```cpp
bw->btnDrawQuarry->text = (mine->linkedSite == INVALID_ENTITY) ? "Draw Zone" : "Redraw Zone";
bw->btnDrawQuarry->onClick = [this, capturedEntity]() {
    m_gameState->ActivateQuarryDraw(capturedEntity);
    // Закрыть info window пока режим рисования активен
    auto it = m_buildingWindows.find(capturedEntity);
    if (it != m_buildingWindows.end())
        it->second->wnd->HideAnimated();
};
```

---

### RefreshBuildingWindowLabel

Синхронизирует тексты всех кнопок при повторном открытии или после изменений:

```cpp
void GameUI::RefreshBuildingWindowLabel(wi::ecs::Entity entity) {
    auto* bld = scene.GetComponent<BuildingComponent>(entity);
    if (!bld) return;

    // Текст переключателя
    bw->btnToggleActive->text = bld->isActive ? "Active" : "Inactive";

    // Текст кнопки зоны (только MINE)
    if (bld->type == BuildingType::MINE) {
        auto* mine = scene.GetComponent<MineComponent>(entity);
        bool hasZone = mine && mine->linkedSite != INVALID_ENTITY;
        bw->btnDrawQuarry->text = hasZone ? "Redraw Zone" : "Draw Zone";
    }

    // Обновить основной lblInfo
    bw->lblInfo->text = BuildBuildingInfoString(entity);
}
```

---

### BuildBuildingInfoString (блок шахты)

Для `BuildingType::MINE` строка включает:

```
[MINE]
Method: Quarry
Rate: 5.0 u/s
Stockpile: 0 / 200

Detected deposits:
  • Coal (SOLID) — Rich
  • Iron Ore (SOLID) — Average

Zone: Active  [rate: 5.0, buff: 12.3/200]
```

- Если `detectedDeposits` пуст — `"No deposits under footprint"`
- Если `linkedSite == INVALID_ENTITY` — `"Zone: not drawn"`
- Если сайт есть — `"Zone: Active/Paused [rate: X, buff: Y/Z]"`

---

### Двойной клик по месторождению

При двойном клике мышью выполняется:

1. `RaycastFromMouse()` → проверка зданий (whitelist по entity)
2. Если ничего не найдено → raycast по террейну → `FindNearestDeposit(hitPos, 120.0f)`
3. Если найдено открытое (`isDiscovered`) месторождение → `ShowEntityDetailsWindow(depositEntity)`

Info window месторождения (`kWndH = 360`, `lblInfo->rect.h = 160`) показывает:

```
[MINERAL DEPOSIT]
Name: Coal
Phase: SOLID
Quality: Rich
Reserve: 4500 / 5000  (90%)
Status: Active
```
