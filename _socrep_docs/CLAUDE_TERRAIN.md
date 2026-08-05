# CLAUDE_TERRAIN.md — Система ландшафта (SurfaceTerrain)

Полная архитектура генерации и рендеринга ландшафта: карта высот, CDLOD, виртуальные
текстуры, blendmap-материалы, детальный слой, декали, руда, wetmap, ручная покраска
материалов и редактор кистей.

> Все шейдеры живут в `A:\Programming\WickedEngine\WickedEngine\shaders`.
> Код — в `src/cpp/world/SurfaceTerrain.cpp` (+ `CDLODQuadTree.cpp`, `tools/TerrainEditor.cpp`,
> `systems/TerrainDecalSystem.cpp`).

---

## 1. Карта высот (heightmap)

- **Формат:** `std::vector<uint16_t> m_heightmapData` — 16-бит нормализованные высоты
  (`m_heightmapWidth × m_heightmapHeight`). Загрузка: `LoadHeightmap(path)`.
- **Мировая высота:** `worldY = lerp(bottomLevel, topLevel, rawNorm)`, где `rawNorm = h/65535`.
- **Мировая XZ:** карта центрирована в начале координат. Шаг между пикселями меша —
  `meshXZScale = xzScale * meshDownsample`. `halfWidth = (meshW-1)*meshXZScale*0.5`.
- **Запрос высоты на CPU:** `GetHeight(worldX, worldZ)` и `RaycastFast(ray, outHit)` —
  **обязаны зеркалить шейдерный `SampleHeight`** (полноразрешающий CDLOD), а не
  даунсэмплированный меш, иначе курсор «уплывает» при `xzScale/meshDownsample` ≠ 1
  (см. [[terrain-raycast-matches-gpu-cdlod]]).

### Config (`SurfaceTerrain::Config`)
| Поле | Назначение |
|---|---|
| `heightmapPath` | путь к карте высот |
| `xzScale` | метры на пиксель карты высот |
| `bottomLevel` / `topLevel` | мин/макс мировая высота (−55 / 380) |
| `meshDownsample` | прореживание CPU-меша (CDLOD рендерит полное разрешение) |
| `textureResolution` | разрешение виртуальной текстуры (4096) |
| `materialTilingScale` | сколько раз DDS тайлится по террейну (32) |
| `tessellationFactor`, `lodRangeMultiplier` | параметры LOD |
| `oceanLevelY` | мировой Y статичного океана (LOW-зона якорится сюда) |

---

## 2. Меш и «юбка» (skirt)

`CreateMesh()` строит сетку вершин из карты высот + боковые стенки и нижнюю крышку
(`m_skirtTop/Bottom*`, `m_bottomCapCenterVertexIndex`) для закрытого объёма (тени/вода).
При активном CDLOD ECS-меш скрыт — рендерится только GPU CDLOD. Нормали:
`ComputeTerrainNormals` (finite differences). Подробно про наземные дороги, использующие
этот меш — [[road-surface-spline-ribbon]].

---

## 3. CDLOD (Continuous Distance-Dependent LOD)

**Файлы:** `CDLODQuadTree.{h,cpp}`, `shaders/ShaderInterop_CDLODTerrain.h`,
`terrainCDLOD_VS.hlsl`, `terrainCDLOD_PS.hlsl`, `terrainCDLOD_ShadowVS.hlsl`.

- **Квадродерево** (`CDLODQuadTree`): `Build(...)` строит per-LOD min/max-Y карты
  (`m_minMaxMaps[CDLOD_LOD_COUNT]`) для AABB frustum-cull. `SelectLODs(camera, frustum,
  lodRanges, morphZoneRatio)` рекурсивно выбирает узлы → `m_selectedNodes` (`CDLODNodeData`).
  `RebuildPartial(...)` обновляет min/max после правки рельефа в заданном пиксельном прямоугольнике.
- **Константы:** `CDLOD_LOD_COUNT=8`, `CDLOD_GRID_DIM=32` (33×33 вершины на узел),
  `CDLOD_MAX_NODES=4096`.
- **Узел** (`CDLODNodeData`): `worldOffset`, `nodeSize`, `morphStart/End`, `lodLevel`.
- **VS** (`terrainCDLOD_VS.hlsl`): один общий плоский грид инстансируется per-node.
  `SampleHeight(worldXZ)` сэмплит `g_heightmap` (R16_UNORM SRV из `m_cdlodHeightmapTex`).
  CDLOD-морфинг (`MorphVertex`) подтягивает нечётные вершины к чётным по `morphK` (3D-дистанция).
  Нормали — finite differences с шагом `s = max(xzScale, nodeSize/GRID_DIM)` (бесшовно между LOD).
  Выход: `worldPos`, `terrainUV ∈ [0,1]` (по всему террейну), `normal`.
- **CB** (`CDLODTerrainCB`, slot `CBSLOT_CDLOD_TERRAIN=7`): lodRanges, world-bounds,
  `heightMin/Max`, `xzScale`, `vtMaterialTilingScale`, индексы VT-резидентности/blendmap/wetmap,
  `terrainDiagMode`.
- **Heightmap GPU-патч:** правки рельефа дёшево заливаются в `m_cdlodHeightmapTex` в render-фазе
  (`UploadCDLODBuffers`), CPU-квадродерево перестраивается отдельным флагом `m_cdlodTreeDirty`
  (нельзя шарить флаг с GPU-консьюмером — иначе stale cull-AABB).

---

## 4. Виртуальная текстура (Sparse Virtual Texture)

**Файлы:** `SurfaceTerrainTypes.h` (`VirtualTextureAtlas`, `VirtualTexture`),
`terrainVirtualTextureUpdateCS*.hlsl`, `ShaderInterop_Terrain.h` (push/CB).

### Атлас и резидентность
- `VirtualTextureAtlas`: 4 карты (`maps[BASECOLOR/NORMAL/SURFACE/EMISSIVE]`, каждая —
  `texture` + `texture_raw_block` UAV для BC-записи), общий `tile_pool`, физические тайлы
  (`physical_tiles`, LRU по `free_frames`).
- `Residency`: `feedbackMap` (PS пишет нужный LOD через `InterlockedMin`), `residencyMap`
  (виртуальный→физический тайл), `requestBuffer`/`allocationBuffer` (+CPU-readback),
  `pageBuffer` (+CPU-upload).
- **SVT-константы** (из `ShaderInterop.h`): `SVT_TILE_SIZE`, `SVT_TILE_SIZE_PADDED`,
  `SVT_TILE_BORDER`, `SVT_PACKED_MIP_*`.

### Кадровый цикл VT
1. **PS feedback** (`terrainCDLOD_PS`): по `ddx/ddy(terrainUV)` считает `lod`, пишет
   `InterlockedMin(g_feedbackMap, lod)`.
2. `CopyVirtualTexturePageStatusGPU` → `WritebackTileRequestsGPU` → readback.
3. `UpdateVirtualTexturesCPU()`: читает запросы, аллоцирует/освобождает физ-тайлы (LRU),
   формирует `update_requests` + `pageBuffer`.
4. `UpdateVirtualTexturesGPU(cmd)`: обновляет residency, затем **запекает тайлы** —
   для каждого `map_type` диспатчит `terrainVirtualTextureUpdateCS[_normalmap/_surfacemap/_emissivemap]`
   c `TerrainVirtualTexturePush` (offset/write_offset/write_size/resolution_rcp/blendmap/material-buffer).
   Хвостовые мипы тайла пакуются в `SVT_PACKED_MIP_OFFSETS`.

### Запекание тайла (`terrainVirtualTextureUpdateCS.hlsl`)
- Один поток = 4×4 блок BC. Читает **blendmap** (12 слоёв, см. §5) в точке `uv`, считает
  `uv2 = (uv.x, 1-uv.y) * vtMaterialTilingScale` (WRAP-сэмплинг DDS).
- Смешивает **4 биома × 8 типов = 32 материала**: `material_lookup_index = biome*8 + surface`.
  Веса нормализуются (surface вместе, biome вместе). Слои 12+ — сплайн-материалы (для дорог).
- Варианты пишутся: BC1 (albedo/emissive), BC5 (normal RG), BC3 (surface = R:AO G:rough B:metal A).

### Трипланарная проекция (CB `vtTriplanarEnabled`/`vtTriplanarSharpness`)
Планарная проекция сверху вниз (`uv2`) растягивает текселы на крутых склонах. Триплан проецирует
материал по 3 мировым осям и блендит по геометрической нормали (хелперы `TP_*` в шейдере). Данные:
worldY + slope берутся из **CDLOD-heightmap** (`CB.heightmapIndex`, заполняется в `UploadCDLODBuffers`),
формула высоты идентична `terrainCDLOD_VS::SampleHeight` → бейк совпадает с рендером. Тайлинг всех
осей — `triFreq = vtMaterialTilingScale/terrainWorldSizeX` (изотропно по вертикали). **Инвариант:**
Y-проекция == старый `uv2`, оси с весом ~0 пропускаются `[branch]` → плоская земля бит-в-бит как
раньше, за ту же стоимость. **Меняется в тайле → смена параметра = полный ре-бейк VT**
(`SurfaceTerrain::SetTriplanarEnabled/SetTriplanarSharpness` → `InvalidateVirtualTextureArea` по всем
bounds; блендмап не трогается, ручная покраска выживает). Runtime-дебаг, **не сериализуется**
(деф. on/6.0). Нормали — RG-блендинг 3 проекций (дешёвая аппроксимация detail-пертурбации).

### 4a. Укрупнение тайлов по дистанции (COARSE VT STEP)
`lod` в PS — непрерывный (из `ddx/ddy(terrainUV)`), поэтому мип растёт на целую ступень при каждом
удвоении экранной плотности текселей: при городской камере это укрупнение тайла каждые несколько
десятков метров отъезда, и каждая ступень заново замыливает нормаль/AO из VT → рельеф «меняет высоту».
Механизм сводит цепочку к **двум уровням** (CB `vtCoarseDistStart/End/vtCoarseLod`, PS-side → live,
без ре-бейка):
- `camDist ≤ vtCoarseDistStart` — авто-LOD без изменений (ближний план как раньше);
- `camDist ≥ vtCoarseDistEnd` — один запиненный крупный мип на всю даль;
- между ними — узкий smoothstep-кроссфейд; дробный `vtLod` бесплатно даёт плавный переход, т.к.
  `ResolveVT` уже лерпит мип N↔N+1 по `frac(lod)` (шва нет, лишних выборок нет).

**Только огрубление:** дальняя ступень = `max(autoLod, vtCoarseLod)`. Атлас читается через
`SampleLevel` (своей мип-цепочки нет), поэтому пин мипа **резче** требуемой минификации дал бы
алиасинг/мерцание на горизонте — за дистанцией, где авто-LOD обгоняет `vtCoarseLod`, побеждает авто.
Блок стоит **до** записи feedback, поэтому резидентность тоже запрашивается по укрупнённому мипу
(меньше резидентных тайлов на дали). `vtForcedLod` (жёсткий дебаг-оверрайд) по-прежнему бьёт всё.
Дефолты `260 м / 340 м / mip 3`; `SetVtCoarseDistanceRange`/`SetVtCoarseLod`, слайдеры **VT COARSE
START/END/MIP** в TERRAIN DEBUG → LOD TUNING; `END = 0` возвращает старую непрерывную рампу.
Runtime-настройка, **не сериализуется** (как `vtLodBias`/detail-leash).

### Частичное обновление при правках
- `UpdateBlendmapCPUInArea(worldPos, radius)` — пересчитывает **процедурный** blendmap в радиусе
  (высота/уклон/биом + шум) и помечает dirty-прямоугольники.
- `RebuildBlendmapPatch()` — собирает патч-текстуру (12 слоёв) из dirty-области сессии.
- `UpdateVirtualTexturesGPU` копирует патч в GPU-blendmap, затем `InvalidateVirtualTextureArea`
  ставит re-bake затронутых резидентных тайлов. `FlushBlendmapGPU()` (на отпускание ЛКМ)
  планирует инвалидацию по world-bounds сессии.
- Сессии: `BeginPaintSession()` → `m_session*Dirty*` → `FlushBlendmapGPU()`.

---

## 5. Blendmap и 32 материала

- **CPU-хранилище** (`m_meshWidth × m_meshHeight`, R8 на слой):
  `m_blendmapLayers[0..3]` = base/slope/low/high,
  `m_blendmapVariantLayers[0..3]` = их варианты,
  `m_biomeBlendmapLayers[0..3]` = equatorial/tropical/temperate/polar.
- **GPU:** `m_virtualTexture->blendmap` — `Texture2DArray` (12 слоёв), `R8_UNORM`.
- **Соответствие surface-слот → слой blendmap → CPU-массив** (критично для §8):

| surf_idx | смысл | слой blendmap | CPU-массив |
|---|---|---|---|
| 0 | base | 0 | `m_blendmapLayers[0]` |
| 1 | base_var | 4 | `m_blendmapVariantLayers[0]` |
| 2 | slope | 1 | `m_blendmapLayers[1]` |
| 3 | slope_var | 5 | `m_blendmapVariantLayers[1]` |
| 4 | low | 2 | `m_blendmapLayers[2]` |
| 5 | low_var | 6 | `m_blendmapVariantLayers[2]` |
| 6 | high | 3 | `m_blendmapLayers[3]` |
| 7 | high_var | 7 | `m_blendmapVariantLayers[3]` |

  → `array = (surf & 1) ? variant : base`, `index = surf / 2`.
- **Материалы** (`CreateMaterials`): 4 биома × 8 типов = 32 `MaterialComponent`
  (`SHADERTYPE_PBR_TERRAINBLENDED`), текстуры `resources/textures/world/biomes/<biome>/<res>/<type>_{albedo,normal,surface,disp}.dds`.
  Имя материала `m` (0..31): `biome = m/8`, `type = m%8`.

### 5a. Вариант биома — ПУСТЫНЯ (переиспользование текстур, без новых загрузок)
С шансом `Config::desertChance` (деф. 0.35) каждый «горячий» биом (**equatorial/tropical**) в игре
становится пустыней. Реализация — **подмена индекса материала на этапе сборки буфера**, а не новые
текстуры: VT-запекание (`UpdateVirtualTexturesGPU`) и detail-буфер PS (`UploadCDLODBuffers`) читают
`m_materialEntities[RemapMaterialForDesert(i)]` вместо `[i]`. Для пустынного биома:
`base → Equatorial LOW` (его `low_albedo` = песок), `base_var → Tropical LOW_V` (песчаная вариация);
`slope/low/high` остаются своими (скалы/обрывы). Blendmap **не меняется** — на равнинах доминирует
`base`, поэтому поверхность читается как песок.
- **Флаги** `m_biomeIsDesert[4]` **выводятся** (`RecomputeDesertFlags`) из `biomeSystem.latitude_offset`
  (уже per-game-random и сохраняется в §-blendmap) хешем — стабильны при ребилде геометрии
  (offset сэмплится один раз) и воспроизводятся на загрузке; **отдельная сериализация/бамп версии не нужны**.
  Пересчёт вызывается в `Initialize`, в конце read-ветки `SerializeBlendmap` и в `RebakeBlendmapsFull`.

### 5b. Специальные материалы (гравий/голая земля/песок) — вне биом-сетки
3 материала **вне** 32-сетки биомов, **никогда не генерируются процедурно** (`UpdateBlendmapCPUInArea`
их не трогает) — появляются **только** через кисть (`PaintMaterialInArea`) или явный вызов из игрового
кода (будущие: обочины дорог, карьеры и т.п.). Как и обычные 32 материала — 4 карты (albedo/normal/
surface/disp), `SHADERTYPE_PBR_TERRAINBLENDED`.

- **Индексация:** `enum SPECIAL_MATERIAL_TYPE { SPECIAL_GRAVEL=0, SPECIAL_DIRT=1, SPECIAL_SAND=2,
  SPECIAL_MATERIAL_COUNT=3 }` (`SurfaceTerrainTypes.h`). `materialIndex` для `PaintMaterialInArea` =
  `TOTAL_MATERIAL_COUNT + SPECIAL_xxx` (32/33/34). `GRAND_MATERIAL_COUNT = 35`.
- **Blendmap:** `BLENDMAP_LAYER_COUNT = 15` (было 12) — слои 12/13/14 = gravel/dirt/sand,
  CPU-хранилище `m_specialBlendmapLayers` (параллельно `m_biomeBlendmapLayers`).
- **Механизм — переиспользование "сплайн-слоёв" (12+) шейдера.** `terrainVirtualTextureUpdateCS.hlsl`
  уже умел блендить материалы из слоёв 12+ поверх 32-сетки (задумывалось для дорог, для
  `SurfaceTerrain` не использовалось — "no splines"); теперь эти 3 слоя используются для
  гравия/земли/песка. **Partition of unity:** цвет 32-сетки домножается на
  `grid_scale = 1 - saturate(w_gravel+w_dirt+w_sand)` **перед** добавлением спец-слоёв, иначе
  полностью закрашенный спец-материал складывался бы поверх грид-цвета (пересвет), а не заменял его.
  Тот же приём (свой `gridScale`) — в детальном слое `terrainCDLOD_PS.hlsl` (близкий план,
  прямой DDS-семплинг) и в выборе доминантного материала для POM.
- **Текстуры:** `resources/textures/world/special/<res>/{gravel,dirt,sand}_{albedo,normal,surface,disp}.dds`
  (плоская папка без под-биомов — по аналогии с `world/ore/<res>/...`, не с `world/biomes/<biome>/...`).
- **Покраска (`PaintMaterialInArea`):** при `materialIndex>=32` — one-hot **только** среди 3 спец-слоёв,
  грид-слои (biome/surface) **не трогаются** (не занулены) — если спец-вес уйдёт в 0, из-под него
  проступит исходный процедурный материал без правки рельефа. Обратное: покраска обычного грид-материала
  **зануляет** все 3 спец-слоя в той же кисти (полная замена).
- **Детальный слой/POM:** `m_detailMaterialIndexBuf` расширен 32→`GRAND_MATERIAL_COUNT` (35 uint).
  Спец-материалы участвуют в выборе доминантного материала для parallax наравне с грид-материалами
  (сравнение весов уже с учётом `gridScale`).
- **Сериализация:** `kSaveVersion=9` — `SerializeBlendmap(ar, loadedVersion)` пишет спец-слои всегда,
  читает их только при `loadedVersion>=9` (старые сейвы просто не красили ничего — корректный дефолт,
  т.к. `CreateBlendmaps()` уже занулил `m_specialBlendmapLayers` до чтения).
- **UI:** комбобокс материала кисти (`GameUI::CreateTerrainToolUI`) — 32 грид + 3 спец-пункта
  (`L("Gravel")`/`L("Dirt")`/`L("Sand")`, ключи переиспользованы с пикером типа дорог — то же слово,
  тот же смысл, новых записей в `en.json`/`ru.json` не потребовалось).
- **Фолбэк без текстур:** если `_albedo.dds` не найден (папка `resources/textures/world/special/`
  ещё не создана/не заполнена), движковый дефолт `baseColor` — сплошной белый `(1,1,1,1)`, который
  печётся в VT-тайл как есть и читается как «наклейка» на фоне текстурированного ландшафта, хотя
  блендинг весов при этом корректен. `CreateMaterials` ставит правдоподобный плоский tint (серый/
  коричневый/песочный) через `mat.SetBaseColor(...)` только если `!has_basecolor` — как только
  появится настоящий DDS, ветка перестаёт срабатывать и цвет идёт от текстуры.

### 5c. Автопокраска по footprint/трассе — `PaintMaterialWithPredicate`
`PaintMaterialInArea` красит только круглой/квадратной/органик кистью вокруг точки. Для точной
формы (контур здания, лента дороги) — `PaintMaterialWithPredicate(worldMinX..worldMaxX,
materialIndex, strength, weightFn)`: сканирует AABB в mesh-пространстве, на каждый пиксель
вызывает `weightFn(worldX, worldZ) → [0,1]` и красит с силой `strength*weightFn`. Сама открывает/
закрывает paint-сессию (`BeginPaintSession`/`RebuildBlendmapPatch`/`FlushBlendmapGPU`), если её не
открыл вызывающий — иначе правка осела бы на CPU без выгрузки на GPU.

**`weightFn` обязан быть непрерывным (не bool!) на границе.** Первая версия принимала
`std::function<bool(float,float)>` (жёсткая маска 0/1 без затухания) — result: покрашенный
патч выглядел как приклеенный декаль поверх ландшафта, а не как часть смешанного грунта, ОСОБЕННО
на боковом уклоне у здания, где сглаживание высоты (см. §Ground Adaptation в CLAUDE_BUILDINGS.md)
плавно тянется от `corePadding` до `corePadding+ring`, а текстура резко обрывалась на
полпути этого ската. Сигнатура сменена на `std::function<float(float,float)>` — вызывающий обязан
сам посчитать плавное затухание (smoothstep) от `paintInner` (полная сила) до `outerBoundary`
(ноль), причём **`outerBoundary` должен совпадать с тем местом, где рельеф уже вернулся к
естественному** — иначе текстурный край снова окажется на скате. `BuildingEditor::
PaintGroundUnderBuilding` — образцовая реализация (hull-ветка: точная дистанция до ребра
полигона). Используется зданиями (footprint) — дороги/тропы красят через `PaintMaterialInArea`
(у него уже есть штатное сглаживание кромки кисти `edgeSoftness`, эта проблема их не касалась).

**Grid-ветка НЕ использует `FootprintGrid::IsOccupied(padding)` — критичный баг.**
`FootprintGrid` строится (`BuildingLibrary::LoadPrefab`) **без запаса за пределами меша**
(`originX/Z = bmin`, `cols/rows` ровно под `bmax-bmin`, ни клетки наружу). `IsOccupied` при
`padding`, выходящем за эти границы, зажимает диапазон поиска `[c0..c1]x[r0..r1]` по
`[0,cols-1]x[0,rows-1]` — вырождается в «содержит ли крайняя строка/столбец занятую клетку»,
что почти всегда true независимо от истинного расстояния. Изначальная реализация делала бинарный
поиск по `padding` через `IsOccupied` (нужна строгая монотонность по всему диапазону
`[paintInner, outerBoundary]`) — из-за вырождения поиск схлопывался почти мгновенно, покраска
получалась ПОЛНОСТЬЮ БЕЗ затухания (тот самый «декаль» с идеально чёткой границей, несмотря на
корректный smoothstep-код). **Фикс:** прямое вычисление дистанции до ближайшей занятой клетки
(`distToGrid` — сканирует окрестность `±ceil(outerBoundary/cellSize)` клеток, каждую клетку
бордер-чекает индивидуально против `[0,rows)/[0,cols)`, вне диапазона = корректно «не занято», а
не повторный тест крайней клетки) — честное монотонное поле расстояний независимо от того,
насколько `outerBoundary` выходит за пределы меша. `FlattenTerrainUnderBuilding` по-прежнему
использует `IsOccupied` как одиночный порог (не бинарный поиск) — теоретически той же болезни
подвержен на очень узких/маленьких зданиях с широким `ring`, но не переделан в этом проходе
(не давал наблюдаемой поломки).

---

## 6. Детальный слой (close-up DDS)

В `terrainCDLOD_PS.hlsl`: при малом VT-LOD (камера близко) VT-разрешение упирается в
`vtVirtualImageDim/vtMaterialTilingScale`. Детальный слой сэмплит DDS **напрямую**
(`SampleGrad`) по тем же blendmap-весам (`vtDetailBlendmapDesc` + `vtDetailMaterialBufDesc`),
фейдит по `detailFade = 1 - saturate((lod - vtDetailBlendStart)/(vtDetailBlendEnd - vtDetailBlendStart))`.
Так как читает тот же blendmap — **ручная покраска (§8) видна и здесь автоматически**.
- **Трипланар (PS-side, live).** Detail тоже проецируется трипланарно (struct `DetailTriProj` +
  хелперы `DetailTriColor`/`DetailTriNormal`), **той же схемой, что VT-бейк** (`triFreq`, изотропная
  вертикаль) → near/far поля бесшовны через `detailFade`. `worldPos`/`N` берутся прямо из VS (heightmap
  не нужен). Каждая проекция несёт свои `ddx/ddy` для правильного мипа `SampleGrad`; веса из `N` через
  CB `vtTriplanarEnabled/Sharpness`. Градиенты мировых осей считаются **вне** ветки (деривативы в
  uniform-flow), сам блендинг гейтится флагом. **Порядок:** триплан строится ПОСЛЕ POM (Y-проекция несёт
  parallax-offset; POM активен только там, где Y доминирует — плоскость — и невидим на обрывах). В
  отличие от VT — **не требует ре-бейка** (читает CB каждый кадр).

---

## 7. Декали террейна (TerrainDecalSystem)

**Файлы:** `systems/TerrainDecalSystem.{h,cpp}`, `systems/rendering/TerrainDecalRenderer.*`,
`ShaderInterop_TerrainDecal.h`, блок DECAL в `terrainCDLOD_PS.hlsl` (активный путь — вычисляет
FBM прямо в PS, без mask-текстуры; `terrainDecalMaskCS.hlsl` — legacy compute-путь запекания
маски в текстуру, был удалён как мёртвый код по итогам аудита CLAUDE_INSTRUCTION_AUDIT.md).

- **Конфиг:** `TerrainDecalConfig{ noiseSeed, noiseOctaves, layers[] }`; слой —
  `albedoPath/normalPath`, **`tileScale`**, `opacity`, `noiseFrequency`, `noiseSeedOffset`,
  `noiseThreshold`, `noiseEdgeSoftness`. Задаётся в `GameState::TerrainDecalInit`
  (CB slot `CBSLOT_TERRAIN_DECAL=9`, ≤ `TERRAIN_DECAL_MAX_LAYERS=8`).
- **`tileScale` (НЕ абсолютные метры).** Тайлинг декали **привязан к материальному тайлу
  террейна** (как снег): `materialWorldTile = terrainWorldSizeX / vtMaterialTilingScale`,
  `decalTile = materialWorldTile * tileScale` (1.0 = плотность как у земли). Следует за
  слайдером MATERIAL TILING вживую. Прежнее абсолютное `worldTileSize` (12 м) → `tileScale=1.5`.
- **Рендер (PS):** для каждого слоя FBM от **центрированного** `worldXZ = worldPos.xz`
  (C0-непрерывен на швах LOD-морфа), маска `smoothstep(threshold±width)`, блендится в albedo/normal.
- **Гейт по anti-tiling режиму:** блок декалей активен только при `antiTilingMode ∈ {2,4}` (см. §7a).

### Исправленные артефакты (важно)
1. **Мип декали.** Был `decalMip = clamp(lod,0,7)` — LOD **виртуальной текстуры**, не связанный
   с тайлингом декали → неверный мип → алиасинг/мерцание вдали. Теперь:
   `SampleGrad(decalUV, decalDx, decalDy)`, где `decalDx = duvdx*worldSpan/decalTile` —
   **настоящий мипмаппинг по собственным градиентам декали**.
2. **Ненормализованные градиенты FBM.** `TerrainDecal_GradVec` возвращал вектор длиной
   `[0..√2]` → пятнистая неравномерная амплитуда. Теперь — единичный вектор через угол
   (`cos/sin`), пятна ровные.
3. **Субпиксельный край маски.** Добавлен аналитический AA: `aaWidth = max(noiseEdgeSoftness,
   fwidth(noiseVal))` — граница пятна не уже пикселя на любой дистанции (нет crawl/shimmer).
4. **Блочный «сдвиг с чёткой обрезкой» вдали от центра (точность хэша).** `GradVec` использовал
   гигантские константы `frac(p*443.9/397.3/491.2)` — при больших координатах (углы карты,
   `worldUV∈[0,8км]`) произведение переполняло мантиссу float32, `frac()` квантовался → шум
   «ступенчатый» с жёсткими краями, ползущими за камерой. **Фикс:** (а) координата шума
   **центрирована** (`worldPos.xz`, ±half-extent вместо `[0,span]`); (б) константы хэша малые
   (`0.1031/0.1030/0.0973`, Hoskins-style) — `frac` точен при любой координате, оставшаяся
   величина координатно-**независима**. Идентично в HLSL `GradVec` и CPU-зеркале `CpuGradNoise`.

### Мипы и логирование
- `LoadLayerTextures()` логирует `mip_levels` и предупреждает, если у декали нет мип-цепочки
  (тогда `SampleGrad` не даст AA — нужен ре-экспорт DDS с мипами).
- `LogDecalPlacement()` — CPU-зеркало FBM (`CpuFBM`/`CpuGradNoise`, синхронны с шейдером, **в т.ч.
  малые константы хэша**): семплит маску 128×128 по **центрированным** мировым XZ, логирует на слой:
  **% покрытия, центроид, bbox, поквадрантное покрытие** `[NW/NE/SW/SE]`, `tileScale`, `freq`.
  **+ отчёт о точности хэша:** `maxHashInput`/`fracBits` на краю карты — WARNING, если `<8` бит
  (риск блочности при экстремальных `noiseFrequency/octaves`). Вызывается из `Initialize`/`SetConfig`.

### 7a. Anti-tiling режимы (`SurfaceTerrain::SetAntiTilingMode`, CB `antiTilingMode`)
Рантайм-переключатель в TERRAIN DEBUG (цикл `< Prev`/`Next >`), всё **PS-side → вживую, без
re-bake**. По умолчанию `4` (всё включено). 5 режимов (поле CB `antiTilingMode`):
- **0 OFF** — чистый тайлинг (референс): без макро, декалей, dual-freq.
- **1 A — макро-вариация цвета** (`TerrainMacroTint`): albedo × два низкочастотных FBM
  (яркость ~600 м + warm/cool ~1400 м) от центрированного `worldXZ`. Ломает однородность тона.
- **2 B — слои декалей** (§7).
- **3 C — detail dual-frequency** (в detail-слое §6): второй `SampleGrad` материала на масштабе
  `×0.41` (негармонично) + лерп по ~33 м FBM-маске → растворяет явный период вблизи.
- **4 A+B+C** — всё вместе.

Плумбинг зеркалит `terrainDiagMode`: `Set/GetAntiTilingMode` → `cb.antiTilingMode` в
`UploadCDLODBuffers` → булевы гейты `atMacro/atDecals/atDetail` в `terrainCDLOD_PS`. **Не
сериализуется** (как `terrainDiagMode`/`vtLodBias` — runtime-отладка, сброс на дефолт при старте).

---

## 8. Ручная покраска материалов (`PaintMaterialInArea`)

Форсирует blendmap к одному из 35 материалов (32 биом-сетки + 3 спец-материала §5b),
**игнорируя процедурные правила** высоты/уклона («нарисовать песок высоко в горах»). При следующей
правке рельефа область грид-материала пересчитается процедурно как обычно
(`UpdateBlendmapCPUInArea`) — спец-материалы правка рельефа НЕ трогает (только повторная покраска).

```cpp
enum class BrushShape { CIRCLE, SQUARE, ORGANIC };
void PaintMaterialInArea(const XMFLOAT3& worldPos, float radius, int materialIndex /*0..GRAND_MATERIAL_COUNT-1*/,
                         BrushShape shape, float edgeSoftness /*0..1*/,
                         float strength /*0..1*/, float organicVariability /*0..1*/);
```

- `materialIndex < 32 → biome = idx/8, surf = idx%8`. Per-pixel: маска кисти `s` (0..1),
  затем one-hot блендинг — все 8 surface-весов и 4 биом-веса тянутся к цели через
  `lerp(current, target, s)` (см. таблицу §5); те же 3 спец-слоя зануляются (см. §5b).
  `materialIndex >= 32 → specialIdx = idx-32`: one-hot среди 3 спец-слоёв, грид-слои не трогаются.
- **Формы кисти** (нормированная дистанция `t`, 0 центр → 1 край):
  - `CIRCLE` — радиальная `t = dist/radius`.
  - `SQUARE` — чебышёв `t = max(|dx|,|dz|)/radius`.
  - `ORGANIC` — радиус «дышит» по углу (4 синуса с фазами от хеша центра кисти) → неровный
    природный контур.
- **Размытие края** `edgeSoftness`: `s = 1 - smoothstep(1-edgeSoftness, 1, t)` (0 = резкая
  граница, 1 = сильное перо).
- **Сила** `strength`: общий множитель маски `s *= strength` (0 → лёгкий подмес материала,
  накапливается за несколько кликов; 1 → полная замена в центре).
- **Вариативность органической кисти** `organicVariability` (только `ORGANIC`):
  масштабирует амплитуду «дыхания» контура (`0` → ровный круг, `1` → рваный) **и** добавляет
  неоднородную внутреннюю плотность через value-noise FBM (`PaintFBM2`, ~4 ячейки на радиус):
  при высоком значении внутри пятна появляются «дыры»/прорежения → бесформенное пятно.
- **Конвейер:** переиспользует dirty-tracking / `RebuildBlendmapPatch` / `FlushBlendmapGPU` →
  **частичный re-bake затронутых VT-тайлов**, как при деформации. Многопоточно (`wi::jobsystem`).

---

## 9. Редактор и UI

**Файлы:** `tools/TerrainEditor.{h,cpp}`, `ui/GameUI.cpp` (`CreateTerrainToolUI`), `ui/soviet/SovietGUI.*`.

- `TerrainEditor::Tool`: `NONE, RAISE, LOWER, SMOOTH, FLATTEN, EXTRUDE, INTRUDE,
  LEVEL_TO_CENTER, **PAINT_MATERIAL**`.
- `ApplyTool()`: для `PAINT_MATERIAL` — рейкаст → `PaintMaterialInArea(...)` → return
  (без деформации/защиты застройки). Остальные режимы → `ModifyHeight` + `UpdateBlendmapCPUInArea`.
- `Update()`: `BeginPaintSession` (нажатие) → `ApplyTool` + `RebuildBlendmapPatch` (применение) →
  `FlushBlendmapGPU` (отпускание). Кисть-viz — зелёный диск для PAINT.
- **Single-click режим** (`m_singleClickMode`): применяет инструмент **один раз на нажатие**
  (`applyThisFrame = justPressed`) вместо каждого кадра; флаг редактирования латчится на
  всё удержание, чтобы release-flush сработал. Распространяется на все кисти террейна.
- Параметры кисти материала: `SetPaintMaterialIndex / SetBrushShape / SetEdgeSoftness /
  SetPaintStrength / SetOrganicVariability / SetSingleClickMode`.

### Панель террейна (SovietGUI)
- Верхний ряд: BRUSH (Raise/Lower/Smooth/Flatten) + слайдеры Radius/Power/Smoothness.
- Чекбоксы: «Protect Trees» + «Single Click».
- Ряд A (**MATERIAL PAINT**): квадратная кнопка `PAINT` (иконка `resources/ui/icons/paint_material.png`,
  fallback на текст), `ComboBox` материала (32 «Biome / Type» + 3 спец §5b: Gravel/Dirt/Sand,
  **колесо-прокрутка**, `maxVisibleRows` чтобы не уходить за край экрана), `ComboBox` формы
  (Circle/Square/Organic).
- Ряд B (слайдеры настройки): `EDGE BLUR` (0..1), `STRENGTH` (0.05..1), `ORGANIC VAR` (0..1).
- Колбэки `GameUI → GameState → TerrainEditor`: `OnPaintMaterialIndexChanged`,
  `OnBrushShapeChanged`, `OnEdgeSoftnessChanged`, `OnPaintStrengthChanged`,
  `OnOrganicVariabilityChanged`, `OnSingleClickModeChanged`. Кнопка PAINT переиспользует
  `OnTerrainToolSelected(PAINT_MATERIAL)` (тоггл + подсветка).
- **Прокрутка ComboBox** добавлена в `SovietGUI` (поле `m_scroll`, `gui.scrollDelta`) —
  аддитивно, для списков ≤ `maxVisible` поведение прежнее. Курсор над открытым дропдауном
  считается «над GUI» (`ConsumesPointer`/`m_overlayUnderPointer`) → камера не зумится колесом
  ([`SetScrollBlocked`](src/cpp/GameState.cpp) учитывает `IsPointerOverGUI()`).

---

## 10. Прочие слои PS

- **Ore overlay** (`ShaderInterop_CDLODOre.h`): slope-gated, маска депозита (R8 в terrain-UV),
  до `ORE_MAX_LAYERS=8`, параллакс по displacement. Рендерится после декалей. См.
  систему минералов в основном `CLAUDE.md`.
- **Wetmap** (`terrainCDLOD_WetmapUpdateCS.hlsl`, `ShaderInterop_CDLODWetmap.h`): UV-space
  «мокрость» от воды, тёмная/глянцевая поверхность + фейк-отражение в PS.
- **Diag-режимы** (`terrainDiagMode` 0–14): albedo/normals/AO/roughness/lighting isolation —
  переключаются в TERRAIN DEBUG (см. [[ui-debug-and-minimap-rework]]).

---

## 11. Ссылки на шейдеры

| Шейдер | Стадия | Назначение |
|---|---|---|
| `terrainCDLOD_VS.hlsl` | VS | морфинг грида, высота, нормали, terrainUV |
| `terrainCDLOD_PS.hlsl` | PS | VT-сэмпл + детальный слой + **декали** + руда + wetmap + PBR |
| `terrainCDLOD_ShadowVS.hlsl` | VS | глубина для теней |
| `terrainCDLOD_PrepassVS.hlsl` | VS | депс-онли Z-prepass террейна (см. [[custom-terrain-depth-prepass]]) |
| `terrainVirtualTextureUpdateCS.hlsl` (+`_normalmap/_surfacemap/_emissivemap`) | CS | запекание тайлов VT из blendmap |
| `terrainCDLOD_WetmapUpdateCS.hlsl` | CS | обновление wetmap |
| `terrainDepthSnapshotCS.hlsl` | CS | копирует `depthBuffer_Main` (реальный HW depth, записанный Z-prepass'ом террейна) в обычную SRV/UAV-текстуру `terrainDepthSnapshot`; диспатчится на graphics-очереди сразу после Z-prepass, чтобы дать compute-очереди (AO/SSR/SSGI) доступ без кросс-queue зависимости на сам depth-stencil (движковый код, `wiRenderer.cpp`) |
| `terrainDepthPatchCS.hlsl` | CS | патчит цепочку `depthBuffer_Copy`/`rtLinearDepth` (все 5 мипов) из Visibility_Prepare реальной глубиной террейна там, где resolve по primitiveID видел «небо» (кастомный CDLOD-террейн не пишет primitiveID); диспатчится на compute-очереди между Visibility_Prepare и RenderAO/SSR/SSGI, читает `terrainDepthSnapshot`; reversed-Z: патчит только через max()-сравнение, никогда не понижая глубину (движковый код, `wiRenderer.cpp`) |
| `ShaderInterop_CDLODTerrain.h` / `_Terrain.h` / `_TerrainDecal.h` / `_CDLODOre.h` / `_TerrainEditor.h` | — | CB/push/структуры |

---

## 12. Тестирование нововведений

1. **Декали:** в логе после старта искать `[TerrainDecalSystem::LogDecalPlacement]` (покрытие/центроид/bbox)
   и `... mips=N` (предупреждение, если N≤1). Визуально — отлёт камеры: пятна мха больше не
   мерцают/не алиасят на дистанции, края ровные. Для отладки маски — `DECAL_DEBUG_VISUAL 1/2` в PS.
2. **Покраска:** вкладка Terrain → кнопка **PAINT** (подсветится зелёным) → выбрать материал и форму,
   подвинуть EDGE BLUR → ЛКМ по рельефу. Лог `[SurfaceTerrain::PaintMaterialInArea] ...` (при `g_sdbg`).
   Проверить все 3 формы и крайние значения размытия (0 = резко, 1 = мягко). Покрасить песок «в горах»,
   затем поднять рельеф рядом — затронутая правкой область должна вернуться к процедурному материалу.
3. **ComboBox-прокрутка:** открыть список материалов, колесом прокрутить до 35-го — все доступны.
4. **Спец-материалы (§5b):** выбрать Gravel/Dirt/Sand → покрасить пятно. Должно полностью ЗАМЕНИТЬ
   исходный цвет (не пересвечиваться поверх старого — проверка `grid_scale`/`gridScale` нормализации),
   и в упор (детальный слой), и издали (VT). Затем покрасить рядом любой обычный (biome/type) материал —
   пятно спец-материала должно полностью исчезнуть. Поднять/опустить рельеф под пятном спец-материала —
   оно должно ОСТАТЬСЯ (в отличие от грид-материалов, спец-слои процедурная генерация не трогает).
   Сохранить/загрузить игру — покраска должна восстановиться (`kSaveVersion=9`).
