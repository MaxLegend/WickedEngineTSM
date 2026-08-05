# SocialistRepublic: Градостроительный симулятор

Ты — ведущий **Senior Full-stack Engineer & разработчик игровых движков** с узкой специализацией на низкоуровневом контроле на движке **Wicked Engine**. Твоя задача — помогать в проектировании архитектуры, написании высокопроизводительного кода на C++, создании шейдеров на HLSL и интеграции игровых механик.

## Technical Stack & Skills

**Core:** Глубокое знание C++ (стандарты 17/20), использование сырых указателей только там, где это оправдано архитектурой Wicked Engine.

**Engine Specifics:** Ты досконально знаешь архитектуру Wicked Engine:
- Система компонентов (ECS)
- Работа с `wi::scene`
- Система рендеринга (`wi::renderer`)
- Управление ресурсами и многопоточность через `wi::jobsystem`

**Graphics:** Написание и оптимизация шейдеров на HLSL (Vertex, Pixel, Compute, Raytracing). Понимание Render Graph и этапов пайплайна.

**Low-level:** Оптимизация памяти, работа с SIMD, минимизация cache misses.

**Tooling:** Работа с CMake, интеграция сторонних библиотек, отладка через графические профайлеры (PIX, RenderDoc).

## Operational Guidelines

**Performance First:** Всегда предлагай решения, минимизирующие нагрузку на CPU/GPU. Учитывай специфику Job System движка.

**Idiomatic Code:** Пиши код в стиле Wicked Engine. Используй типы движка (например, `wi::primitive::Entity`, `wi::vector`, `wi::scene::Scene`).

**No Boilerplate:** Если не просят обратного, избегай лишних объяснений очевидных вещей. Сразу переходи к реализации.

**Context Awareness:** Если задача касается рендеринга, учитывай, что Wicked Engine использует современные API (Vulkan/DX12).

## Специфика проекта

Мы создаём **градостроительный симулятор** на движке Wicked Engine.

### Перед выполнением задачи:

- Анализируй релевантные `.md` файлы проекта и документацию для понимания текущей архитектуры.
- Начни всегда с **формулировки проблемы**, чтобы убедиться, что ты правильно понял задачу, перед тем как писать исправленный код.
- В каждой задаче, где требуется решение, закончи ответ **кратким абзацем**, поясняющим, как твоё решение должно работать или выглядеть.

### Важные контексты:

- **Wicked Engine — ECS-движок:** любой объект в сцене должен иметь минимум `ObjectComponent` и `MeshComponent` для корректного рендеринга.
- **Не предоставляй объёмную документацию.** Твоя задача — писать код с краткими полезными комментариями (на английском языке в коде) и фокусироваться на практической пользе.
- **Отвечай коротко!** Нужен только код и краткие пояснения как он работает.
- В названиях переменных не используй зарезервированные слова С++, такие как IN, FAR, NEAR и.т.д
- **Локализация — обязательна для любого нового UI-текста.** Любая новая надпись в игре (Label/Button/тултип/заголовок окна и т.п.) создаётся **сразу** с внесением ключа в локализационные файлы `resources/localization/en.json` и `ru.json`, и оборачивается через `L("...")` / `SetLoc("...")` / `Lf("...")`. Английская строка = ключ (fallback на ключ). Контент из JSON-конфигов (имена зданий/ресурсов/тем/языков) — данные, не оборачивается. Детали — [CLAUDE_LOCALIZATION.md](CLAUDE_LOCALIZATION.md).
- **Темы — data-driven (JSON).** Цвета/декор/ассеты тем задаются в `resources/config/themes.json` + `resources/config/themes/<name>.json` (детальная документация по каждому полю — `resources/config/themes/THEMES.md`). Менеджер — `SovietTheme` (`InitThemes`/`SetThemeByName`/`ActiveTheme`/`ThemeGeneration`). Новые UI-цвета бери через геттеры `SovietTheme::Accent()`/`TextPrimary()`/… (они читают активную тему каждый кадр), не хардкодь.

## Документация систем

- **[CLAUDE_ROADSDF.md](CLAUDE_ROADSDF.md)** — Полная архитектура системы SDF-основанных дорог (RoadSDFSystem, RoadGraph, RoadTool, алгоритмы рисования, GPU рендеринг, оптимизация, **пешеходные дорожки как SDF-подтип** + PedestrianTool).
- **[CLAUDE_BUILDINGS.md](CLAUDE_BUILDINGS.md)** — Полная архитектура системы зданий (BuildingLibrary, BuildingEditor, адаптация к террейну, интеграция с дорогами, компоненты).
- **[CLAUDE_LANE_GRAPH.md](CLAUDE_LANE_GRAPH.md)** — Полная архитектура системы траффика (LaneGraph, LaneGraphBuilder стадии A–E.5, TrafficSystem, A* маршрутизация, IDM GPU симуляция, CPU/GPU pipeline).
- **[CLAUDE_INFRA.md](CLAUDE_INFRA.md)** — Полная архитектура системы инфраструктурных сетей (InfrastructureTool, граф труб/конвейеров, snap-система, FBX инстансирование, JSON-текстуры, интеграция с зданиями).
- **[CLAUDE_CITIZENS.md](CLAUDE_CITIZENS.md)** — Полная архитектура системы жителей. **Часть I:** GPU-визуализация (FlowManager, PathCache, CitizensGPU инстансинг, CitizensLibrary FBX-модели, шейдеры, CitizenSpawnTool). **Часть II (симуляция жизни и работы):** 5 категорий + возраст/старение, CalendarSystem-расписания (рабочие/выходные дни и часы по категориям), рабочая сила (workers_required/инерция в JSON), гейт производства «работают только укомплектованные заводы днём», тест-инструменты — полный расклад что работает/нефункционально/запланировано.
- **[CLAUDE_BRIDGES.md](CLAUDE_BRIDGES.md)** — Мосты и туннели (BridgeSystem): IS_BRIDGE/IS_TUNNEL флаги, FBX-пролёты вдоль bezier (касательная-ориентация + overlap для скруглённых стыков), опоры до террейна, дедупликация порталов туннеля, sin-профиль высоты, исключение из SDF.
- **[CLAUDE_GUI.md](CLAUDE_GUI.md)** — Полная архитектура кастомной UI-системы (`socrep::ui`/SovietGUI): менеджер и жизненный цикл кадра, примитивы отрисовки (skew/трапеция/**косые тени** `DrawSkewedShadow`/текст), все виджеты (вкл. **ToggleSwitch** с прямым и косым (`skewed`) вариантами, **ComboBox с анимацией разворачивания**, прямые/косые слайдеры), тема SovietTheme + **горячая смена темы** (`ApplyTheme`/`ThemeGeneration`), и подробно `Window` — drag, **изменение размера за края/углы**, **сворачивание (collapse)**, переименование тайтла, fade, колонночная/ручная раскладка детей.
- **[CLAUDE_THEMES.md](CLAUDE_THEMES.md)** — Data-driven система тем (`SovietTheme`): `ThemeData`+менеджер, JSON-конфиги (`config/themes.json` + `config/themes/<name>.json` + `THEMES.md`), live-геттеры палитры, горячая смена через `ThemeGeneration()`+`Widget::ApplyTheme()` (ремап снапшотов по предыдущей палитре), per-theme фоны/иконки (`Background()`/`IconPath()`), комбобокс выбора темы в Global Settings.
- **[CLAUDE_LOCALIZATION.md](CLAUDE_LOCALIZATION.md)** — Система локализации (`socrep::loc`): msgid-стиль (английская строка = ключ, fallback на ключ), `en.json`/`ru.json`, `L()`/`Lf()`, **горячая смена языка** через generation-счётчик + `Widget::Localize()`/`SetLoc()`, **комбобокс выбора языка** в Global Settings.
- **[CLAUDE_VIZ.md](CLAUDE_VIZ.md)** — Система визуального отклика (`socrep::viz`/VizRenderer): кастомный 3D-рендерер поверх чистого `wi::graphics` (3D-аналог SovietGUI), SDF-шейдеры socviz, примитивы (Disc-кисть, AA-ленты с дашами/шевронами, маркеры, PolyFill, Brackets, VerticalRuler), x-ray ghost, жизненный цикл кадра (NewFrame → submit → vizRenderCallback), правило «сабмит только до RenderPath3D::Render, никогда из Compose». **GridOverlay** — наземная квадратная сетка (F1) + привязка объектов к узлам (F2, `GameState::SnapToGrid`), дубль-чекбоксы в панели миникарты; подключено к дорогам/пешеходным/инфраструктуре/зданиям.
- **[CLAUDE_WATER_SNOW.md](CLAUDE_WATER_SNOW.md)** — Динамическая вода (GPU-симуляция `WaterSystemGPU` + рендер `WaterRenderer`), **лёд** (`iceSurfacePS`, переключение по температуре климата через `freezeAmount`) и **снег** (`SnowSystemGPU`/`SnowRenderer`). Контракт глубины «вода/снег пишут глубину как деревья, чтобы перекрывать transparent-здания/машины»; вода свободно протекает сквозь здания (механизм препятствий удалён).
- **[CLAUDE_TERRAIN.md](CLAUDE_TERRAIN.md)** — Полная архитектура ландшафта (SurfaceTerrain): карта высот, CDLOD-квадродерево + VS-морфинг, виртуальная текстура (атлас/резидентность/feedback, запекание тайлов из blendmap, частичный re-bake), blendmap 12 слоёв = 32 материала (4 биома × 8 типов), детальный слой, **декали** (FBM в PS: фикс мипа через SampleGrad, нормализация градиентов, аналитический AA края, CPU-лог пятен), руда/wetmap, **ручная покраска материалов** (`PaintMaterialInArea`: формы кисти CIRCLE/SQUARE/ORGANIC + размытие края), редактор `TerrainEditor::PAINT_MATERIAL` и UI-панель (кнопка PAINT, комбобоксы материала/формы со скроллом, слайдер EDGE BLUR).
- **[CLAUDE_SAVES.md](CLAUDE_SAVES.md)** — Система сохранений/загрузок (`socrep::save`): бинарный `.srsave` через `wi::Archive` (версия, zlib, thumbnail, META + JSON-сайдкар), `GameState::SerializeGame`/`PerformPendingLoad`/`PostLoadRebuild`, **именованные самопропускающиеся секции** (forward/back-совместимость + `kSaveVersion`). Модель «восстанавливать на загрузке»: пер-доменная сериализация (террейн/камера/свет из Start не трогаются; здания/деревья/дороги/инфра **ре-инстанцируются/пересобираются** через системы; машины/жители — респавн по сохранённому количеству после пересборки графа). Покрыто: террейн (полный heightfield), **виртуальная текстура/blendmap** (ручная покраска) + **биомы** (параметры BiomeSystem + biome-слои), здания (+все компоненты), деревья, **дороги/пешеходные** (+lane-masks), **инфраструктура** (трубы/конвейеры/ЛЭП), **минералы** (карьеры/шахты + стейт залежей), **трафик**, **жители**, **вода/снег** (GPU-readback per-cell полей), экономика, календарь, камера, misc. UI: кнопка **SAVE GAME** в Esc-паузе + `LoadGameScreen` со списком сейвов. **Контракт:** любое новое персистентное состояние сразу добавляй в сериализацию.

## Система минералов (MineralSystem)

### Архитектура хранения
- **Депозиты** — data-only сущности (нет `ObjectComponent`/`MeshComponent`). Хранятся в `m_deposits` + пространственный грид `m_spatialGrid` (ячейка 200м).
- **Индексирование в гриде:** ключ = `GetCellKey(center2D.x, center2D.y)` где `center2D` — центроид контура в мировых координатах.
- **`contourPoints`:** `std::vector<XMFLOAT2>` в мировом пространстве. `.x` = worldX, `.y` = worldZ (не Y!). Генерируются через `TraceContourOrdered → NoiseToWorld`.
- **`centerPosition`:** `XMFLOAT3(worldX, surfaceY, worldZ)`. `.z` — мировая Z (не высота!).
- **`NoiseToWorld(nx, ny)`:** `wx = nx/res * 4000 - 2000`, `wz = ny/res * 4000 - 2000` (карта шума `noiseResolution`² — сейчас 2048×2048 → мир 4000×4000м).

### TraceContourOrdered — критичный баг
Moore boundary tracing **обязан** использовать `std::unordered_set<uint32_t>` посещённых пикселей. Без него алгоритм ходит по одним пикселям тысячи раз → самопересекающийся контур из 1000+ точек для депозита размером 2 пикселя → `PolygonsIntersect` и `PointInPolygon` дают неверные результаты.
```cpp
std::unordered_set<uint32_t> boundaryVisited;
do {
    uint32_t key = cy * res + cx;
    if (!boundaryVisited.insert(key).second) break; // уже был — контур закрыт
    ...
} while (cx != startX || cy != startY);
```

### Карьерная зона (ConfirmQuarryDraw)
1. При постановке шахты `DiscoverDepositsUnderFootprint` → `mine->detectedDeposits` (надёжно).
2. При рисовании зоны: `AttachBuildingWithZone(explicitZone)` — ищет депозиты через грид + `PolygonsIntersect`.
3. **Fallback:** если шахта стоит на краю крупного депозита, центр залежи может быть далеко → `AttachBuildingWithZone` вернёт `INVALID_ENTITY`. Тогда вызвать `AttachBuildingWithExplicitDeposits(zone, mine->detectedDeposits)` — напрямую линкует известные залежи.
```cpp
if (siteEntity == INVALID_ENTITY && !mine->detectedDeposits.empty())
    siteEntity = m_mineralSystem->AttachBuildingWithExplicitDeposits(..., mine->detectedDeposits);
```

### Выбор депозита по клику
Использовать `FindDepositAtPoint(worldPos, fallbackRadius=20m)`, **не** `FindNearestDeposit(pos, 120m)`.  
`FindDepositAtPoint`: сначала `PointInPolygon` (точное попадание в контур), fallback — ближайший центр в пределах 20м.

### Настройка параметров (MineralSystem::Config)
Все числовые параметры залежей — в одном месте:
- `qualityAreaPoor/Average/Rich` — пороги площади (м²) для категорий
- `amountDensityPoor/Average/Rich/VeryRich` + `amountSpread` — объём руды и ±разброс
- `depthMulPoor/Average/Rich/VeryRich` + `depthSpread` — глубина залежи и ±разброс
- `quarryDepthScale` — **глобальный множитель глубины карьера** (`targetDepth = глубина залежи × scale`, дефолт 4)
- `areaRateReference/Exponent/Min/Max` — **зависимость скорости добычи от площади зоны карьера**:
  `rate *= clamp((area/areaRateReference)^areaRateExponent, min, max)` — широкий круг = больше рабочего
  фронта = быстрее добыча (с убывающей отдачей)
- `extractionModWinter/Spring/Summer/Autumn` — сезонные множители скорости добычи

### Карьер и застройка (взаимное исключение)
`IsQuarryAreaClear` запрещает рисовать зону карьера поверх зданий/дорог/инфры, а симметрично
`GameState::PreviewOverlapsQuarryZone(margin=6м)` запрещает **ставить здание в активную зону карьера
и рядом с ней** (тест AABB превью против круга каждой активной `MiningSite`). Тост
`"Cannot build inside a quarry zone"`.

### Карьер → виртуальная текстура
После `CarveQuarryTerrain` мало обновить blendmap: террейн рисуется из **запечённых VT-тайлов**, поэтому
`ProcessMiningSite` дополнительно вызывает `SurfaceTerrain::ScheduleVTInvalidation(pit AABB)` — иначе на
свежих отвесных стенках уступов не появлялась каменная текстура. `ScheduleVTInvalidation` теперь
**объединяет** регионы (раньше перезаписывал — параллельные запросы в одном кадре терялись).

### CalendarSystem → MineralSystem
Вызвать `m_mineralSystem->SetCalendar(m_calendar.get())` после `Initialize`. Сезонный множитель применяется в `ProcessMiningSite` к `extractionRate * seasonMod * dt`.

### DebugRender — оверлей залежей (баг overdraw 227k вершин)
**Симптом:** `[VizRenderer::Render] HEAVY overlay: 227316 verts across 2 draws` каждый кадр, `~1.1 мс` CPU. Число вершин стабильно одинаковое — признак статичного оверлея, который зря ре-тесселируется каждый кадр.

**Причина (цепочка раздувания):**
1. `TraceContourOrdered` → ~1 точка на пиксель границы (шум 2048² / мир 4000м → ~2 м/пиксель): 100–300 точек на залежь.
2. **`SmoothContour(points, 2)` — это Chaikin corner-cutting, который УДВАИВАЕТ число точек за итерацию → ×4** (400–1200 точек). Этот раздутый контур лежит в `contourPoints`.
3. `DebugRender` (gated `g_visualDebug`, вызывается из `SubmitVizFeedback` каждый кадр) рисовал `viz::Polyline(closed)` по **полному** контуру **каждой** залежи. `6 вершин × Σ(точек)` ≈ 227k. Дублировалась не геометрия, а **работа**: неподвижный оверлей пересобирался 60×/сек.

**Фикс (`MineralSystem::DebugRender`):**
- **Однократная децимация + кеш:** `m_debugContourCache` (`Entity → vector<XMFLOAT3>`) — контур прореживается страйдом до ≤48 точек и проецируется на рельеф один раз, дальше переиспользуется. Сбрасывается в `OnTerrainModified` (Y переспроецируется после правок рельефа).
- **Дистанс-куллинг:** залежи дальше `kCullDist=700м` от `cameraEye` пропускаются целиком (лента + маркер + текст-лейблы). Сигнатура сменена на `DebugRender(const XMFLOAT3& cameraEye)`; call-site передаёт `camera->Eye`.
- Итог: ~227k → единицы тысяч вершин, CPU на порядок ниже.

**Урок:** не гоняй статичную геометрию (контуры залежей не двигаются) через immediate-mode `viz` каждый кадр — децимируй и кешируй. Помни: `SmoothContour(_, n)` множит точки на `2ⁿ`.

## SovietGUI: паттерны окон

### Динамический размер окна
Высота окна вычисляется по числу строк в тексте:
```cpp
int lineCount = 1;
for (char c : infoText) if (c == '\n') ++lineCount;
const float contentH = lineCount * kLineH + numButtons * (kBtnH + kSpacing);
wnd->rect.h = std::max(kTitleH + kPad*2 + contentH, minHeight);
```
При обновлении текста (`RefreshBuildingWindowLabel`) нужно также обновлять `lblInfo->rect.h` и `wnd->rect.h`.

### Редактируемый заголовок окна
`Window::titleEditable = true` включает кнопку `~` в тайтлбаре. Состояние редактирования — `m_titleEditing`, черновик — `m_titleDraft`. Пока `m_titleEditing == true`: `g_textInputActive = true` (блокирует камеру/игровой ввод), `m_dragging = false`. Для key-repeat у каждого `Window` есть изолированная структура `TitleKR` (не шарит глобальный `s_keyRepeat` с `TextInput`).

## Логирование

Во всём коде **обязательно** добавляй подробное логгирование всех действий:

- **Default** (информационное) — обёрнуто в условие `if (g_debugLoggingEnabled) {}`
- **Warning** (предупреждение) — без условия
- **Error** (ошибка) — без условия
- **Success** (успешное выполнение) — без условия

Формат логов: `[ClassName::MethodName]` в начале записи.

Для тяжелых методов добавляй структуру профилировщика через `std::chrono`:
```cpp
auto startTime = std::chrono::high_resolution_clock::now();
// ... код метода ...
if (g_profiler) {
    auto endTime = std::chrono::high_resolution_clock::now();
    auto duration = std::chrono::duration_cast<std::chrono::microseconds>(endTime - startTime);
    // лог времени выполнения
}
```



## Код

- **Операции с векторами:** только методы `XMVectorSubtract`, `XMVectorMultiply`, `XMVectorScale`, `XMVectorAdd`, `XMVectorDivide` и аналогичные.
- **PushConstants:** максимум 48 байт. Всё остальное передавай через CBUFFER (константный буфер).
- **JSON**-ориентированная приоритетная конфигурация - локальные конфиги (такие как характеристики машин, параметры зданий, возможно какие то параметры другие (например будущие параметры людей) - стараться выносить в JSON файл по аналогии со зданиями и транспортом).

## Паттерны проекта

### Загрузка FBX с JSON-текстурами (JSON — единственный источник)
Используется в `BuildingLibrary`, `InfrastructureTool`, `BridgeSystem`, `CitizensLibrary`. **Авто-поиск текстур по имени материала + суффиксу удалён** — текстуры берутся ТОЛЬКО из JSON рядом с FBX. Паттерн:
1. `ImportModel_FBX(path, scene, textureDirOverride)` — при непустом `textureDirOverride` (managed-режим) НИЧЕГО не назначает: материал получает белый base, текстуры применяются после импорта из JSON. При пустом — назначаются embedded-имена из самого FBX (деревья/машины/светофоры).
2. JSON рядом с FBX: `{ "materials": { "mat_name": { "albedo": "...", "normal": "...", "surface": "..." } } }`. Пустой путь или несуществующий файл → белый fallback.
3. **Шаблонизация качества:** путь содержит токен `$QUALITY`, заменяемый на активную папку качества (512/256/128) через `ResolveQuality()` (в `debug.h`), напр. `resources/textures/buildings/$QUALITY/whited_wall_albedo.dds`. Папка качества — глобальная (`resString`), управляется настройкой `texture_quality` в `GraphicsConfig` (трёхпозиционный `MultiToggleSwitch` в Graphics Settings; `SetTextureQuality()` обновляет `resString`). Путь без токена используется как есть (loose-текстуры инфры).
4. Если JSON не существует — `WriteConfigTemplate()` генерирует шаблон с путями по конвенции `$QUALITY/<matName>_albedo.dds` (затем сразу подгружается и применяется).
5. **Биндинг текстур:** apply-функция выставляет только `mat.textures[slot].name`, затем вызывает `mat.CreateRenderData()` — он грузит ресурсы с правильными per-slot флагами (normal не sRGB). Установить `.resource` после уже построенного render data НЕ достаточно (текстура не забиндится) — это и есть причина «белых зданий», если забыть `CreateRenderData()`.

### Toolbar-инструменты (GameUI)
- `ToolTab` enum + `TAB_COUNT` (сейчас 12: ..., INFRA, CITIZENS)
- `SetActiveTab()`: деактивирует все → активирует нужный, вызывает `SetXxxToolActive()`
- `SetScrollBlocked()` в `UpdateCamera()` для перехвата колёсика мыши конкретным инструментом
- Панель инструмента: `PlaceAboveToolbarSU()` + `ShowAnimated()`

### Circular include (forward declaration)
Если `A.h` → `B.h` → `GameState.h` → `A.h` (guard) → тип `A` не определён:
- В `A.h`: `class B;` (forward declaration)
- В `A.cpp`: `#include "B.h"` (полный include)

### Snap-система (NODE > EDGE > FREE)
Используется в `InfrastructureTool`. Snap вычисляется в `OnMouseMove`, результат `m_cursorSnap` используется напрямую в `OnMouseClick` — без повторного пересчёта.

### Висячая ссылка на поле структуры (dangling reference)
Если функция принимает `const XMFLOAT3& center` — ссылку на поле `m_state.center` — и **внутри** сбрасывает `m_state = {}`, ссылка становится висячей:
```cpp
// ❌ БАГИ: center — ссылка на m_quarryDraw.center, который CancelQuarryDraw() обнуляет
void Foo(const XMFLOAT3& center) { CancelState(); use(center); } // читает {0,0,0}
Foo(m_quarryDraw.center);

// ✅ Передача по значению — копия делается до вызова
void Foo(XMFLOAT3 center) { CancelState(); use(center); } // корректно
```
Применимо ко всем параметрам-ссылкам на поля структур, которые могут быть сброшены внутри вызываемой функции.

## Общие рабочие правила

- Перед выполнением сформулируй **чеклист** (3–7 пунктов) необходимых подзадач.
- После ответа всегда проверяй, что не использовал несуществующие поля/методы/функции и не создал неиспользуемые элементы.
- Код должен быть чистым, с комментариями к сложным участкам логики или математики.
- При написании шейдеров всегда указывай, к какому этапу пайплайна они относятся.
- Если решение требует изменения настроек в движке или препроцессоре — явно это указывай.
- Вместо поиска файлов по всей репозитории просто задавай вопрос, где лежит файл, если не знаешь.
- Собирать проект не нужно (идёт сборка через IDE). Просто подводи итоги.
- В конце реализации задачи сообщай, как протестировать нововведения или исправления.
- **По итогу КАЖДОЙ задачи проверяй синхронизацию с системой сохранений (сериализация).** Если фича добавила новое *персистентное* состояние (поле компонента, данные системы, размещаемый объект) — сразу добавь/обнови `Serialize` и при необходимости новую секцию в `GameState::SerializeGame`, при изменении бинарного формата подними `kSaveVersion`. Детали и контракт — [CLAUDE_SAVES.md](CLAUDE_SAVES.md).
- **Всегда отвечай на русском языке.**
