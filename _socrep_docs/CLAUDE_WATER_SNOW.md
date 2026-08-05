# CLAUDE_WATER_SNOW.md — Динамическая вода, лёд и снег

Полная архитектура **динамической воды** (GPU-симуляция + рендер поверхности),
её зимнего варианта — **льда**, и **снежного покрова** (GPU-аккумуляция + рендер).

> Код C++: `src/cpp/world/systems/WaterSystemGPU.cpp`, `SnowSystemGPU.cpp`,
> `src/cpp/world/systems/rendering/WaterRenderer.cpp`, `SnowRenderer.cpp`.
> Шейдеры: `A:\Programming\WickedEngine\WickedEngine\shaders` (`water*`, `snow*`, `iceSurfacePS`).
> Точки вызова рендер-колбэков: `wiRenderPath3D.cpp` (кастомизированный движок).

---

## 1. Динамическая вода — симуляция (`WaterSystemGPU`)

Клеточная GPU-симуляция мелкой воды на регулярной сетке (по умолчанию из террейна,
`gridWidth×gridHeight`, `cellSize` пересчитывается под мировые границы террейна).

### GPU-ресурсы
- **Ping-pong буферы** `m_waterBufferCurrent` / `m_waterBufferPrevious` — `StructuredBuffer<WaterCell>`
  (`waterHeight`, `terrainHeight`, `velocityX`, `velocityZ`). Свопаются каждый кадр.
- **`m_terrainHeightBuffer`** — `StructuredBuffer<float>`, высоты террейна под каждой клеткой
  (read-only вход симуляции). CPU-кеш `m_terrainHeightCache` для частичных аплоадов.
- **`m_waterHeightTexture`** (`R32_FLOAT`) — мировая Y поверхности воды (для VS).
- **`m_waterFlowTexture`** (`R16G16B16A16_FLOAT`) — `x`=глубина, `y`=|velocity|, `zw`=velXZ (для PS).

### Кадровый цикл (`UpdateGPU`)
1. **Flush dirty terrain**: если террейн правился (`m_terrainDirty`), заливаются только грязные
   строки `m_terrainHeightCache` → `m_terrainHeightBuffer` (строки = непрерывный диапазон в flat-буфере).
2. **Модификации**: очередь `m_pendingModifications` (AddWater/RemoveWater) применяется
   `waterModificationCS` к **Previous** буферу (UAV).
3. **Симуляция**: `waterSimulationCS` читает Previous(+terrain), пишет Current. Push-константы —
   `WaterSimulationPushConstants` (gravity, damping, flowSpeed, evaporation, pressureMul, inertiaMul…).
4. **Буфер→текстуры**: `waterBufferToTextureCS` пишет `m_waterHeightTexture` + `m_waterFlowTexture`.
5. **Swap** Current↔Previous.
6. **Wetmap**: `waterWetmapUpdateCS` затемняет/глянцует террейн под водой (per-vertex `object.wetmap` UAV).

### Правки террейна
`OnTerrainModified(AABB)` → `UpdateTerrainHeightsInArea(center,radius,terrain)` — пересэмплит высоты
в радиусе в CPU-кеш и помечает строки dirty. Вода «узнаёт» о новом рельефе на следующем `UpdateGPU`.

### Здания НЕ существуют в водной сетке (важно)
Раньше был механизм препятствий: `RegisterBuildingObstacle` поднимал `m_terrainHeightCache` до уровня
крыши под футпринтом здания (вода обтекала здания), и `UpdateTerrainHeightsInArea` переприменял их
после правок рельефа. **Механизм удалён** — вода свободно протекает сквозь здания.
`RegisterBuildingObstacle` / `UnregisterBuildingObstacle` оставлены как **no-op** (сигнатуры нужны
вызовам в `BuildingEditor`), цикл переприменения в `UpdateTerrainHeightsInArea` убран, член
`m_buildingObstacles` удалён.

---

## 2. Динамическая вода — рендер (`WaterRenderer`)

Поверхность воды — **отдельный grid-mesh** (ECS `ObjectComponent`+`MeshComponent`, но
`SetRenderable(false)`), который рисуется **вручную** кастомным PSO из render-колбэка, а не движком.
Вершины — мировые XZ узлов сетки; Y берётся в VS из `m_waterHeightTexture`.

- **VS** `waterSurfaceVS.hlsl`: по `SV_VertexID` восстанавливает клетку, билинейно сэмплит высоту/глубину,
  сухие клетки (`waterDepth < 0.001`) уводит на far-плоскость (reversed-Z `pos.z=0`) — анти-«клифф» фикс.
- **Попиксельная кромка по РЕАЛЬНОМУ рельефу** (иначе видны квадраты сетки симуляции): в CB воды
  прокидывается сам CDLOD-heightmap (`terrainHeightmapIndex` + `terrainWorldMin/Size` +
  `terrainHeightMin/Max`, заполняются в `WaterRenderer::UpdateConstantBuffer` каждый кадр). PS считает
  `ppDepth = worldPos.y − terrainY(pixel)` вместо per-cell глубины из flow-текстуры → кромка следует
  рельефу пиксель-в-пиксель и **сразу учитывает правки террейна** (текстура патчится на месте при
  любом sculpt/карьере/flatten). Это же заменяет старый хак «сухую вершину — на far-плоскость»: на
  стене обрыва `terrainY > surfaceY` → `discard`. VS теперь роняет на far только вершины, у которых
  **нет воды и в 4-соседях** (дилатация на 1 клетку) — граничные треугольники живут, иначе резать
  попиксельно было бы нечего. Если heightmap недоступен (`index < 0`) — работает прежний путь.
- **UV выборки — по центрам текселей** (`(i+0.5)/dim`, было `i/(dim−1)`): вершина сетки соответствует
  клетке симуляции, а старая формула сдвигала любую билинейную выборку (высота/глубина/freeze) на
  полклетки — выравнивание «почти совпадало», но никогда точно.
- **PS** `waterSurfacePS.hlsl`: Seascape-волны (FBM-нормали), Beer-Lambert глубинный цвет,
  рефракция через `GetCamera().texture_refraction_index` (см. ниже), Fresnel-отражение неба+globalprobe,
  пена у берега, солнечный/лунный specular, туман. **`discard` для сухих/мелких клеток** (`ppDepth<0.001`).
- **CB** `WaterSurfaceParams` (slot `CBSLOT_RENDERER_WATER_SURFACE`): цвета, grid, время/волны,
  fresnel/reflection/refraction, foam, `biomeType`, `freezeAmount` (см. §3), bindless-индексы текстур.
- **Рефракция**: непосредственно перед отрисовкой воды движок делает `Postprocess_Downsample4x(rtMain→rtSceneCopy)`,
  и PS сэмплит `texture_refraction_index` — поэтому под водой виден текущий кадр непрозрачной сцены.
- **Биомы**: `SetBiomeType(0..3)` подбирает цвета/амплитуду волн (экв./троп./умер./поляр.).

### Жизненный цикл в кадре
Колбэки регистрируются в `GameState`:
- `customWaterUpdateCallback` → `UpdateConstantBuffer(cmd)` — резолв bindless-индексов + `UpdateBuffer` CB
  (вне рендер-пасса).
- `customWaterRenderCallback` → `Render(cmd)` — бинд CB/текстур/PSO + `DrawIndexed`.

В `wiRenderPath3D.cpp` они вызываются **после opaque-пасса, до transparent-пасса** (рядом с ocean/snow).
Снег — аналогично (`snowUpdateCallback`/`snowRenderCallback`).

### Z-тест: вода/снег ПИШУТ глубину (как деревья)
**Контракт глубины** (критично, легко сломать):
- Деревья — opaque ECS-объекты, рисуются в opaque-пассе и **пишут глубину** → вода (рисуется после)
  их корректно перекрывает.
- Здания/машины/инфраструктура — **alpha-материалы → transparent-пасс**, который идёт **после** воды/снега.
- Поэтому вода и снег **обязаны писать глубину** (`DepthWriteMask::ALL`, `depth_func=GREATER`, reversed-Z),
  чтобы позже рисуемая transparent-геометрия прошла depth-тест и её подводная/подснежная часть отсеклась.
  Раньше стоял `ZERO` (только чтение) → здания рисовались «сквозь» воду.
- Запись глубины безопасна, т.к. PS делает `discard` для пустых клеток → глубина пишется только там, где
  реально есть вода/снег. **Снежный PS НЕ должен иметь `[earlydepthstencil]`** — он форсирует запись
  глубины до шейдера, и `discard` не смог бы её отменить (вся сетка снега перекрыла бы террейн).

См. память [[water-snow-depth-write]].

---

## 3. Лёд — замёрзшая вода (per-cell, локальная температура)

Лёд — это та же динамическая вода: тот же grid-mesh, тот же VS, тот же **единый** PSO и pixel-шейдер
(`waterSurfacePS`). Замерзание считается **локально по клетке** (а не по температуре камеры) и
смешивается per-pixel — поэтому озеро в тёплом биоме остаётся водой, даже если камера в холодном.

### Два уровня: поле ТЕМПЕРАТУРЫ и фактическое состояние (с кулдауном)
- **Поле температуры** — `m_freezeFieldBuffer`, `StructuredBuffer<float>` низкого разрешения
  `WATER_FREEZE_FIELD_DIM=128`², хранит **сырую локальную температуру °C**. `WaterSystemGPU::UpdateFreezeField`
  (throttle ~1 с, `wi::jobsystem`): для каждой клетки → `ClimateSystem::GetTemperatureAt(worldPos)`
  (биом-смешанная локальная T + высотная коррекция). Заливается в `UpdateGPU` (STEP −1). Связь:
  `SetClimateSystem(climate)` в `WaterSystemInit`. Дефолт — нули (0 °C = жидко). **Каждый потребитель
  применяет свой порог**: динамическая вода `target = saturate((0 − T)/2)` (0 °C), океан `saturate((−20 − T)/4)`
  (−20 °C) — см. §3.5.
- **Состояние (с кулдауном)** — `WaterCell.freeze` `[0..1]`, живёт в симуляционном ping-pong буфере.
  **Это то, что реально видно и гейтит поток.** Считается **per-cell** (не глобально) в два шага STEP 7:
  1. **Адвекция (перемешивание по массе)**: оставшаяся вода хранит свой `freeze`, приток несёт `freeze`
     доноров (`massFreeze = (keptWater·myFreeze + Σ inflow·neighborFreeze) / newHeight`). Свежая жидкая
     вода (`freeze≈0`) **разбавляет** лёд, а не наследует `freeze=1` → новая/затёкшая вода **никогда не
     появляется мгновенно замёрзшей**. Добавление воды (`waterModificationCS`) тоже разбавляет freeze по
     массе. Сухая клетка → `freeze=0`.
  2. **Кулдаун**: `massFreeze` **догоняет** цель со скоростью `ICE_FREEZE_RATE`/`ICE_THAW_RATE` за
     `push.deltaTime` (уже масштабирован `CalendarSystem` → кулдаун в **игровом времени**, быстрее при
     перемотке) → постепенное замерзание/таяние.

### Симуляция: лёд не «дышит», не растекается и замерзает с задержкой
`waterSimulationCS` гейтит поток по **состоянию** `FreezeOutflowScale(freeze)` (1 при ≤0.4, 0 при ≥0.8):
- **Сток** клетки × `FreezeOutflowScale(myCell.freeze)` (замёрзшая ничего не отдаёт → не растекается,
  высота стабильна → не «дышит»).
- **Приток** от соседа × `FreezeOutflowScale(neighbor.freeze)` (замёрзший сосед не отдаёт). Океанский
  слив × `myFreezeScale`. Скорость потока → 0 у замёрзших клеток. **Испарение** (`evaporationRate`) ×
  `(1 − freeze)` → лёд не испаряется (полностью замёрзшая клетка — ноль).
- **STEP 7 (адвекция + кулдаун)**: freeze перемешивается по массе (приток жидкой воды разбавляет лёд),
  затем ползёт к `SampleFreezeField(target)` шагом `rate·deltaTime`; где сухо — `freeze=0`. Эмёрджентно:
  вода, разлитая/затёкшая в холод, стартует жидкой, какое-то время течёт (freeze низкий), потом
  **постепенно замерзает на месте** (freeze растёт → поток запирается). Новая вода поверх льда —
  разбавляет его, не появляется мгновенно замёрзшей.

> **VS не менялся**: вертикальных волн в нём нет (волны — это нормали в PS), а «дыхание» — это поток
> симуляции, который теперь заперт; высота берётся из текстуры и стабильна, когда поток гейтится.

### Рендер: per-pixel смешивание (`iceSurfaceHF.hlsli`)
Рендер читает **фактическое** состояние `freeze` из `.y` flow-текстуры (туда его пишет
`waterBufferToTextureCS` из `WaterCell.freeze`; канал был свободен — раньше там лежал неиспользуемый
velMag), hardware-bilinear → плавная граница. `waterSurfacePS` после discard сухих клеток:
`freeze≥0.999` → `ComputeIceSurface(...,1)`; `≤0.001` → `ComputeWaterSurface(...)`; иначе —
`lerp(water, ice, freeze)` (плавная граница). Туман применяется один раз поверх смешанного цвета.
Лёд вынесен в `iceSurfaceHF.hlsli::ComputeIceSurface` (вода — в `ComputeWaterSurface` в том же PS),
выборки гейтятся `[branch]` — клетки чисто-водяные/чисто-ледяные считают только своё.

- **Визуал льда** (дёшево, 2D world-space поля, без screen-raymarch): тёмное «тело» (deep→tint по FBM),
  **трещины** через voronoi F1/F2 (рёбра ячеек, органический warp, 2 масштаба), пузырьки воздуха,
  **снежные пятна** (покрытие растёт с `freeze`), Fresnel-отражение неба+globalprobe, солнечный блик.
- **Онсет**: малый `freeze` → тонкий прозрачный лёд (видна рефракция низа, мало трещин); `freeze→1` →
  плотный бело-голубой, трещиноватый, заснеженный.
- Свои `iceHash/iceValueNoise/iceFbm/iceVoronoiF1F2/iceCrackEdges` (движковая `noise_voronoi` даёт только
  F1, без F2 для рёбер).

### Биндинги
- **Цель**: freeze-**field** буфер → **register t2** только в `waterSimulationCS` (`BindResources(...,2,...)`
  в `UpdateGPU`). Рендер его НЕ читает.
- **Состояние**: `WaterCell.freeze` → `waterBufferToTextureCS` пишет в `.y` flow-текстуры → `waterSurfacePS`
  читает `texture_waterFlow...y`. (Поэтому в `WaterRenderer::Render` привязки freeze-буфера нет.)
- Скорости кулдауна `ICE_FREEZE_RATE`/`ICE_THAW_RATE` — константы в `waterSimulationCS.hlsl` (в единицах
  `push.deltaTime`, т.е. игрового времени). Константа `WATER_FREEZE_FIELD_DIM` — в `ShaderInterop_Water.h`
  (и продублирована под guard'ом в `ShaderInterop_WaterRendering.h`, т.к. полный include дал бы конфликт
  CBUFFER-имён в HLSL).

### 3.5. Морской лёд (static ocean, `oceanCDLOD_PS`)
Океан (CDLOD-плоскость в `SurfaceTerrain`) переиспользует **то же поле температуры** и **тот же** визуал
льда (`iceSurfaceHF::ComputeIceSurface`), но **порог −20 °C** (море замерзает только в сильный холод).
Кулдауна/потока у океана нет (статичная плоскость) — freeze считается прямо из локальной температуры,
граница плавная за счёт билинейной выборки поля.
- **Прокидка**: `GameState::WaterSystemInit` → `SurfaceTerrain::SetOceanFreezeSource(field, gridOrigin,
  gridSize, dim, -20, 4)` (поле из `WaterSystemGPU::GetFreezeFieldBuffer()`). Параметры кладутся в ocean CB
  (`CDLODOceanCB`: `oceanFreezeOrigin/Size/FieldDim/Point/Band`, `oceanTempFieldValid`); буфер биндится на
  **register t1** в `RenderOceanCDLOD`.
- **PS**: `SampleOceanTemp(worldXZ)` (билинейно) → `freeze = saturate((−20 − T)/4)` → при `freeze>0`
  `lerp(морская_вода, ComputeIceSurface(...), freeze)` перед туманом. `ComputeIceSurface` теперь принимает
  **явные параметры** (worldPos/V/screenPos/uv/depth/freeze + fresnel/reflection/specular своего CB) — не
  зависит от CB воды, поэтому работает и в ocean PS.
- Тёплый-биомный участок моря остаётся водой, полярный зимой (T < −20) — лёд, **независимо от камеры**.

### 3.6. Цвета (правки)
- **Динамическая (речная) вода**: в `ComputeWaterSurface` цвет `waterColor/deepWaterColor` лерпится 50% к
  приглушённо-зелёному `(0.10,0.17,0.14)` → бледнее + зеленоватый (пресная вода). **Только цвет.**
- **Лёд**: палитра `ICE_*` в `iceSurfaceHF.hlsli` сдвинута в **синий** (для воды и океана).
- **Морская вода**: цвет НЕ менялся (свои `oceanWaterColor/oceanDeepWaterColor` в ocean CB).

---

## 4. Снег (`SnowSystemGPU` + `SnowRenderer`)

Структурно — близнец воды.
- **Симуляция** (`SnowSystemGPU`): сетка аккумуляции (snowfallRate/meltRate, порог `minSnowDepth`),
  compute-шейдеры `snowSimulationCS`, `snowModificationCS`, `snowBufferToTextureCS`,
  `snowMeltToWaterCS` (таяние снега подаёт воду в `WaterSystemGPU`). Завязан на `ClimateSystem`
  (температура/осадки) и `WaterSystemGPU`.
- **Рендер** (`SnowRenderer`): свой grid-mesh + VS `snowSurfaceVS` + PS `snowSurfacePS` (тайловые
  albedo/normal/surface/displacement DDS — по умолчанию **polar-биомные** `biomes/polar/<res>/high_*`,
  либо процедурный fallback). **Opaque** (blend off). Пишет глубину (`DepthWriteMask::ALL`);
  `[earlydepthstencil]` убран (см. §2).
- **Per-pixel сглаживание краёв (как у воды)**: VS больше **не схлопывает** сухие вершины в `(0,0,0,0)` —
  проецирует их нормально и сдвигает clip-Z на reversed-Z far (`pos.z=0`), сохраняя пограничные
  треугольники. PS сэмплит глубину снега из flow-текстуры **per-pixel** (билинейно,
  `bindless_textures_float2[snowFlowTextureIndex]`, `sampler_linear_clamp`) → `ppDepth`, и `discard`
  по нему (`ppDepth<0.01`) + дизер на тонком крае. Грубый per-vertex дискард — только для **полностью
  сухих** треугольников (`input.snowDepth < -0.5`; сухие вершины несут `-1`), чтобы не вернуть фасеточную
  границу. Итог — гладкая iso-контурная кромка вместо ступенчатой по сетке.
- **Материал/цвет**: биом-DDS грузятся как `BC3_UNORM` (legacy DXT5, дефолтный SRV — gamma-storage),
  поэтому ручной `pow(albedo,2.2)` в PS **корректен** (линеаризация). Bleach-к-белому ослаблен
  (`lerp(0.08,0.30)` по глубине) + снижены спекуляр/Fresnel — иначе текстура «забеливалась» в плоский
  пересвет. `discard` для клеток без снега через `ppDepth` (см. выше).
- **Биомы**: `SetBiomeType(0..3)` — оттенок/блеск снега (цвета/спекуляр; пути текстур не меняет —
  снег всегда polar-look).
- **Логи**: «`Using fallback UNLIT shader`» в `CreateMaterial` (вода+снег) — **устаревшее**: меш
  `SetRenderable(false)`, рисуется вручную кастомным PSO, `MaterialComponent::shaderType` не используется
  (UNLIT — инертный плейсхолдер). Сообщение переведено в info под `g_debugLoggingEnabled`.

---

## 5. Шейдеры (сводка)

| Шейдер | Стадия | Назначение |
|---|---|---|
| `waterSimulationCS` (+freeze-гейтинг) / `waterModificationCS` / `waterBufferToTextureCS` / `waterWetmapUpdateCS` | CS | симуляция/модификация/копия в текстуры/wetmap воды |
| `waterSurfaceVS` / `waterSurfacePS` (+ `iceSurfaceHF.hlsli`) | VS/PS | поверхность воды **и** льда (per-cell freeze blend) |
| `oceanCDLOD_VS` / `oceanCDLOD_PS` (+ `iceSurfaceHF.hlsli`) | VS/PS | статический океан **+ морской лёд** (порог −20 °C, temp-поле на t1) |
| `snowSimulationCS` / `snowModificationCS` / `snowBufferToTextureCS` / `snowMeltToWaterCS` | CS | снег: аккумуляция/модификация/копия/таяние→вода |
| `snowSurfaceVS` / `snowSurfacePS` | VS/PS | поверхность снега |
| `ShaderInterop_Water.h` / `ShaderInterop_WaterWetmap.h` / `ShaderInterop_WaterRendering.h` | — | CB/push-структуры |

---

## 6. Тестирование

1. **Z-тест воды/снега**: поставить здание/машину наполовину в воду/снег — подводная/подснежная часть
   скрывается поверхностью, надводная видна (как у дерева). На суше (без воды) объекты не отсекаются
   (discard не пишет глубину пустых клеток).
2. **Вода сквозь здания**: поставить здание в реку/озеро — вода течёт сквозь футпринт, не обтекает
   (в логе `[WaterSystemGPU::RegisterBuildingObstacle] Disabled …` при `g_debugLoggingEnabled`).
3. **Лёд (локально)**: завести холодный биом рядом с тёплым; озеро в холодном биоме — лёд, в тёплом —
   вода, **независимо от позиции камеры**. На стыке — плавная граница. Полёт камеры между биомами не
   меняет состояние удалённого озера. Лог `[WaterSystemGPU::UpdateFreezeField] …` при `g_sdbg`.
4. **Лёд не «дышит»/не растекается**: на замёрзшем озере поверхность статична (нет ряби потока); разлить
   воду в тёплой зоне у границы холода — вода затекает в холод, замедляется и замерзает на месте, не
   растекаясь дальше.
5. **Кулдаун замерзания**: разлить воду прямо в холодный биом — она НЕ становится льдом мгновенно, а
   течёт ещё какое-то время и **постепенно** замерзает (≈20 с при дефолтном масштабе времени; быстрее при
   перемотке календаря). Симметрично: при потеплении лёд тает не мгновенно (`ICE_THAW_RATE`). Скорости —
   константы `ICE_FREEZE_RATE`/`ICE_THAW_RATE` в `waterSimulationCS.hlsl`.
6. **Морской лёд (−20 °C)**: в полярном биоме зимой (T < −20 °C) поверхность океана становится синим
   льдом; в тёплых биомах море остаётся водой. Граница плавная, не зависит от камеры. Лето/потепление —
   море снова вода.
7. **Цвета**: речная/озёрная вода стала бледнее и зеленоватее; морская вода — без изменений; лёд — синее.
8. **Сборка шейдеров**: изменены `waterSimulationCS.hlsl`, `waterBufferToTextureCS.hlsl`, `waterSurfacePS.hlsl`
   (freshwater-цвет), `iceSurfaceHF.hlsli` (явные параметры + синий лёд), `oceanCDLOD_PS.hlsl` (морской лёд),
   `ShaderInterop_Water.h`, `ShaderInterop_CDLODOcean.h` (поля freeze, CB 192→224),
   `snowSurfacePS.hlsl` — пересобрать шейдеры.
