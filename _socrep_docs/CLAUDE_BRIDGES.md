# CLAUDE_BRIDGES.md — Мосты и туннели (BridgeSystem)

## Обзор

Мосты (эстакады) и туннели — обычные `RoadSegment` в `RoadSDFSystem`, помеченные `IS_BRIDGE` / `IS_TUNNEL`. Логически они полностью часть `RoadGraph`/`LaneGraph` (трафик/A*/пешеходы без изменений). Дорожное покрытие рисуется через **SDF-поле** (вариант B): мост получает отдельную **deck-ленту** (ribbon mesh) на высоте дороги, использующую тот же road-материал → асфальт + разметка + per-type текстуры идентичны наземным дорогам.

```
RoadSDFSystem (m_segments + IS_BRIDGE/IS_TUNNEL)
   ├─ UpdateGPUBuffer: BRIDGE master ОСТАЁТСЯ в SDF; TUNNEL исключён
   └─ m_bridgeSystem: BridgeSystem
         ├─ BRIDGE → BuildDeckRibbon (ribbon mesh, road-материал)
         │            + BuildStructureMesh (свёртка профиля вдоль bezier, бетон/сталь)
         │            + PlacePillars
         └─ TUNNEL → PlaceTunnelPortals (только порталы на концах цепочки)
```

**Файлы:** `src/headers|cpp/world/roads2/BridgeSystem.{h,cpp}`; шейдер `WickedEngine/shaders/roadSDF_renderPS.hlsl`; профиль структуры `resources/models/bridges/overpass_profile.json`; FBX опоры/порталы `resources/models/bridges/` (иначе box-fallback).

## Ключевой механизм — вариант B (SDF на мосту)

SDF — 2D-поле по миру XZ: на одном XZ хранит **одну** высоту дороги (`roadHeight1` в G-канале). И наземный чанк, и deck-лента семплят один тексель. Разделение по высоте через **знаковый** discard в `roadSDF_renderPS` (секция 5b):
```hlsl
if (roadHeight1 - worldPos.y > 1.5f) discard; // дорога значительно ВЫШЕ пикселя = мост над головой
```
- наземный чанк под мостом: `roadHeight`(мост) − `worldPos.y`(террейн) ≫ 0 → дискард (нет призрака);
- deck-лента на высоте моста: совпадает → рисуется;
- обычная дорога: `roadHeight ≈ worldPos.y` (bezier≈террейн) → знаковая разница ~0 → рисуется (нет регрессии).

`BuildDeckRibbon`: тесселяция bezier (шаг `deckStepM≈2м`), left/right вершины на `±width/2`, **UV0 = (worldXZ − chunkAABB.min)/chunkSize** (та же конвенция, что у чанка → корректный семпл SDF), `subset.materialID = RoadSDFSystem::GetRoadMaterialEntity()` (общий материал: SDF-индекс, custom shader, per-type текстуры — всё наследуется). Winding/нормали совпадают с сеткой чанка.

**Туннель в SDF.** `UpdateGPUBuffer` исключает из SDF **все** `IS_TUNNEL`-сегменты — подземная дорога строго невидима (отрицательная высота ломает упаковку type в G; на концах цепочки стоят порталы). Терраморфинг под туннель не выполняется.

**Плавная Y-интерполяция.** `GenerateSegmentsFromPoints` больше НЕ перезаписывает Y контрольных точек линейной рампой — Y берётся из 3D-касательной (как и XZ). Соседние сегменты делят одну касательную в узле → C1-непрерывность по Y. Стык «горизонталь→подъём» скругляется в плавную вертикальную кривую, deck/structure-меш моста не рвётся на стыке.

## Мультиинструмент высоты и ручные съезды

Один **знаковый** `m_structureHeight` (клэмп [-40,+60]) задаёт всё: `GetStructureMode()` выводит режим — `>0` BRIDGE, `<0` TUNNEL, `0` GROUND. В режиме рисования высота крутится **`Shift`+колесом** через 0 (вверх=мост/насыпь, вниз=туннель/выемка) — `AdjustStructureHeight`. Колесо в draw-режиме теперь делится с камерой: **простое колесо = зум камеры**, модификаторы забирает инструмент (`roadScrollConsumed` в `UpdateCamera` блокирует зум **только при зажатом Ctrl/Shift**; `Ctrl`=кривизна/радиус дуги, `Ctrl+Shift`=полосы). Маршрутизация — точные chord'ы `socrep::input::ScrollDir(Mod::…)`. Combo STRUCTURE — readout + быстрый пресет (±6 м).

Высота **печётся в Y каждой точки при клике** (`GameState::snapCursorElevated`): курсор поднимается/опускается на `GetStructureHeight()` ДО снаппинга. Снэп к узлу (`SnapMode::NODE`) сохраняет высоту узла → съезды стыкуются с землёй. bezier интерполирует пандусы (ручные). Превью: сфера курсора поднята + вертикальный индикатор с тиками.

**Авто-детект моста по геометрии (`FinishRoadDrawing`).** `IS_BRIDGE`/`IS_TUNNEL` ставятся не только по флагу инструмента, но и по **клиренсу на КОНЦАХ** сегмента (порог 1.5м): любой приподнятый конец → BRIDGE, любой заглублённый → TUNNEL. Это чинит «продолжение моста по привязке, когда инструмент на земле» — раньше без флага сегмент уходил в SDF slice 0 и не получал деку. Концы (а не середина) — чтобы наземная дорога над оврагом (висит лишь серединой) осталась наземной. Дорога считается structural, если хоть один сегмент мост/туннель → террейн не режется.

**Ограничение наклона (`AddDrawingPoint` + превью).** `m_config.maxRoadSlope` (дефолт 0.40 ≈22°) клэмпит Y точки относительно предыдущей (`|dy| ≤ horiz·maxSlope`) → нельзя построить отвесный спуск с моста. Применяется **только в приподнятом контексте** (инструмент structure активен ИЛИ предыдущая точка выше террейна >1.5м), чтобы не мешать наземным дорогам на крутом рельефе. `UpdatePhantomCursor` зеркалит клэмп для согласованного превью.

## Структурный меш (BuildStructureMesh) — Path Deform

Подмостовая конструкция (коробчатая балка) — **единый процедурный меш**, построенный экструзией 2D-профиля поперечного сечения вдоль bezier (аналог Path Deform в 3ds Max). Заменил старый `PlaceDeckSpans` (N дискретных FBX-балок с Z-растяжкой): на кривых соседние инстансы шли под разными углами → зазоры/перекрытия на стыках. Теперь — непрерывная лента без швов.

**Алгоритм:**
1. `LoadStructureProfile()` (lazy, один раз): читает `overpass_profile.json` → `m_structureProfile.vertices` (пары `[lateral_m, vertical_m]`), создаёт **собственный PBR-материал** (бетон/сталь, double-sided) с текстурами albedo/normal/surface. Fallback `MakeFallbackProfile(5.5)` — трапецеидальная коробка, если JSON нет.
2. Arc-length сэмплинг bezier (`structStepM≈2м`, `ApproxBezierLength` 32 хорды).
3. На каждом сэмпле `SampleBezier` даёт Frenet-фрейм `{pos, fwd, right, up}` — **тот же helper, что у `BuildDeckRibbon`** (общий базис right/up → верх структуры совпадает с декой, без шва).
4. Кольцо вершин: `ring[i][j] = pos + right·(profile[j].x·latScale) + up·profile[j].y`. `latScale = halfW / профильный_полуразмер` — латераль профиля подгоняется под `seg.width·0.5·structWidthScale(0.96)`; вертикаль абсолютна.
5. Quad-сетка между кольцами (`closedLoop` → wrap-ребро last→first = потолок коробки под декой). Торцы закрывает `PlaceStructureCaps`/`BuildCapMesh` — fan от центроида торцевого кольца, но **только на концах цепочки** (стык с другим мостовым сегментом = внутренний → крышка соседа удаляется, своя не ставится; portal-style дедуп, эпсилон 0.25м, порядок добавления неважен). Лицевая сторона крышки наружу (cross-нормаль внутрь — конвенция боковых граней структуры).
6. UV в **world-length** (постоянная плотность текселей на любой длине): `u = perimeter·uvTile`, `v = arcLen·uvTile` (`uvTile` = тайлов/метр, дефолт 0.2).
7. Нормали — аккумуляция площадно-взвешенных треугольных нормалей + нормализация, затем **авто-ориентация наружу**: голосование `dot(normal, vertex − ringCenter)` по всем кольцам; если большинство граней смотрит внутрь — winding всех треугольников реверсится и нормали негуются (front-грани и шейдинг наружу). Робастно к любому порядку обхода точек в JSON. Материал double-sided как страховка.

Профиль масштабируется латерально, поэтому одна JSON-форма работает для любой ширины дороги. `structEntity`/`structMesh` хранятся в `BridgeVisual`; удаляются в `DestroyVisual`.

## Опоры / порталы
- `PlacePillars` — вертикальные опоры каждые `pillarSpacingM≈14м` вниз до `SurfaceTerrain::GetHeight` (FBX `bridge_pillar.fbx` или процедурный `CreatePillarMeshFromProfile` по `pillar_profile.json`). Нормали процедурных опор **негуются перед vote** (как в `BuildStructureMesh`) → front-грани наружу (раньше без негейта смотрели внутрь — пустой столб снаружи). Box-fallback 24-вершинный (пер-фейс нормали + UV). Общий helper `MakeTexturedMaterial` создаёт PBR-материал и для опор, и для структуры.
- `PlaceTunnelPortals` — портал строится **только на конце цепочки** (endpoint, не общий с другим туннельным сегментом; дедуп эпсилон 0.25м). Внутренние стыки между туннельными сегментами портала не получают. Портал — `BuildTunnelPortalMesh` (экструзия JSON-контура), ориентирован наружу (start t=0 → `−fwd`, end t=1 → `+fwd`). Объект+меш хранятся в `BridgeVisual::start/endPortal` + `start/endPortalMesh`. **Cube/FBX-fallback порталов удалён полностью** — порталы всегда из JSON-контура (с параметрическим П-fallback внутри `LoadPortalProfile`, если JSON нет).
- Геометрия строится только для **master**-полосы (traffic-полосы несут тот же флаг, но дубли не плодят).

## Высотная развязка перекрёстков (overpass/underpass)

Ложные перекрёстки моста с дорогой под ним отсекаются на нескольких уровнях:
- **`RoadSDFSystem::RebuildGraph`** (vehicle + T-junction): у `VehEdge` есть `structLayer` (0 ground / +1 bridge / −1 tunnel); пара рёбер с разным `structLayer` **никогда** не образует crossing (надёжнее порога высоты на пологих съездах). Плюс **раздельный порог совпадения высоты**: наземные пары — `VEH_SAME_HEIGHT_EPS=1.5м` (рельеф), а любая **структурная** пара (мост/туннель) — узкий `VEH_STRUCT_HEIGHT_EPS=0.5м`. Высота моста идёт шагом **1м**, поэтому даже мост высотой 1м не сливается с дорогой ниже/другим мостом на другой высоте. Применяется и к interior-crossing, и к T-junction.
- **Мосты вообще не образуют авто-перекрёстков** (`structLayer == 1` у любого из рёбер → `continue` и в interior-crossing, и в T-junction): два пролёта «крест-накрест» НЕ дают crossroad, а съезд не делает T-join на чужой эстакаде. Эстакады соединяются **только через привязку (общий узел-эндпоинт от снапа)** — иначе из-за неровностей рельефа на несоединённом стыке мост получился бы «ступенькой». Наземные дороги, проходящие под/над мостом, по-прежнему отсекаются разностью `structLayer`.
- **`RoadGraph`**: мёрдж узлов 3D (`XMVector3LengthSq`) — узлы на разной высоте не сливаются.
- **`LaneGraphBuilder::findOrAddCluster`**: Y-проверка ужесточена до `CLUSTER_HEIGHT_EPS=0.75м` (< одного 1м-шага моста). Радиус кластера 1.5м XZ → наземный рельеф там <0.75м даже на склоне, а общие/привязанные endpoints приколоты к идентичной Y → безопасно. Stage C union-find (6м XZ) намеренно **не** height-gated: на 6м перепад наземного рельефа достигает ~2м, и tight-проверка сломала бы наземные перекрёстки на склонах.
- **SDF (`roadSDF_generateCS`)**: при near-tie (`kTieEps=0.5м`) выбирается **нижняя** дорога → наземная дорога не «прорезается» эстакадой; deck рисует мост отдельно.

## Мост над мостом: запрет «крест-накрест» + динамические SDF-слои

**Правило клиренса (`RoadSDFConfig::minBridgeClearanceM`, дефолт 6м).** Эстакада может проходить НАД другой эстакадой только если вертикальный зазор в точке пересечения ≥ 6м; иначе «крест-накрест» **запрещён к постройке**.
- `RoadSDFSystem::BridgeCenterlineOverlapXZ(a,b,outYa,outYb)` — интерьерное XZ-пересечение центрлиний (хорда-хорда + near-parallel proximity), отсекает стыки-эндпоинты (param ~0/1, чтобы съезд-в-узел не считался пересечением); возвращает Y каждой дороги в точке.
- `BridgeCrossingViolates(newBridges, outClearance)` — true, если какой-то новый мост-мастер пересекает существующий мост-мастер с `|Δy| < minBridgeClearanceM`. Зовётся в `FinishRoadDrawing` (отказ построить дорогу, `return UINT32_MAX` + лог) и в `UpdatePhantomCursor` (флаг `m_previewBlocked`). Превью при блокировке — **красная** лента (`RoadSDFDebug`), клик в `GameState` блокируется + тост `"Bridge must clear the one below by 6 m"`.

**Динамические SDF-слои (`ComputeStructBand`, `RequiredSdfLayers`).** SDF — `Texture2DArray`. Слой 0 = земля; мост получает **stack-band = 1 + (число ДРУГИХ мостов, что пересекают его в XZ и проходят строго НИЖЕ в точке пересечения)**. Одиночный мост → слой 1 (как раньше, VRAM не растёт). Легальный мост-над-мостом → верхняя дека уходит в слой 2/3/… → поля не сливаются в «фантомный перекрёсток». `RequiredSdfLayers(region)` = `1 + max band` среди мостов, пересекающих регион, поэтому **доп.слои аллоцируются ТОЛЬКО для чанков с реальным стэком** (см. [CLAUDE_ROADSDF.md](CLAUDE_ROADSDF.md) §2e); потолок — `sdfLayerCount=5` (1 земля + до 4 стэков). И CS (пишет сегмент в `data5.x`-слой), и дека (`uvset_1.x = ComputeStructBand`), и `RequiredSdfLayers` зовут один и тот же `ComputeStructBand` → всегда согласованы. Band деривативен (не сериализуется). Когда новый мост меняет band у уже стоящей деки (вставка пролёта под чужой стэк), `BridgeBandSignatureChanged()` в `Update` ловит это и зовёт `RebuildAllStructuralVisuals()` (помимо ре-аллокации слоёв в `EnsureChunksForRoads`/`MaybeRefitChunkToRoads`).

**Стык эстакада→земля без «ступеньки» (`BuildDeckRibbon`, touchdown-бленд).** У основания рампы (клиренс < `deckGroundBlendM=0.75м`) верхняя грань деки притягивается к поверхности наземной дороги (`terrain + roadHeightOffset`), убирая микро-ступеньку от `deckYOffset`/конформа террейна. Бленд только на половине, что подходит к приземляющемуся концу (высокая арка с двумя поднятыми концами не трогается); полоса мала, чтобы дека шла по безье везде, кроме самого стыка (ограждения/структура не отрываются).

## Тангаж транспорта
`TrafficSystem::WriteTransform` строит ориентацию из полной 3D-касательной `LaneGraph::EvalTangent` (yaw+pitch, world-up референс убирает крен) → машины наклоняются вдоль уклона моста/туннеля.

## UI (панель дорог, `GameUI.cpp`)
- combo **STRUCTURE**: Ground / Bridge / Tunnel → `SetStructureMode`.
- combo edit-mode: Draw / Edit / **Delete Road** (режим 2).
- Дебаг-галочки (Debug lines/nodes) удалены.

## Инструмент удаления (per-segment, режим `m_sdfRoadEditMode==2`)
Наведение: `RoadPicker::PickFromRay` → подсветка bezier выбранного сегмента красным (`GameState`, `case 2`). ЛКМ → `RoadTool::DeleteSegmentSlice(segId)`: удаляет весь cross-section слайс (master + параллельные traffic-полосы того же `roadID` и того же арк-участка), граф перестраивается через `graphDirty`. BridgeSystem убирает deck/опоры по `OnSegmentRemoved`.

## Туннельный рамп (v2)

`CutTerrainForTunnelRamp(seg)` — при обнаружении ramp-сегмента:
- Arc-length LUT (64 хорды), 2 сэмпла/м вдоль bezier
- Каждый сэмпл: 6× `ModifyHeight(pos, flattenR, 1.0, FLATTEN)` + 3× `ModifyHeight(pos, featherR, 0.4, SMOOTH)`
- `flattenR = road_halfW + tunnelRampCutExtraR (1.8м)`, `featherR = flattenR + road_halfW*0.5`
- После всех сэмплов: `UpdateBlendmapCPUInArea` + `FlushBlendmapGPU`

`BuildTunnelPortalMesh(pos, right, up, pfwd, roadHalfW)` — **экструзия JSON-контура** (как профиль моста), а не 3 box-а:
- `LoadPortalProfile()` (lazy) читает `resources/models/bridges/tunnel_portal_profile.json`: `profile` — замкнутый вогнутый П-контур `[lateral_m, vertical_m]`; `openingHalfWidth` — координата края проёма; `depth` — толщина вдоль дороги; `material` — бетон.
- Латераль контура масштабируется на `roadHalfW / openingHalfWidth` → проём всегда по ширине дороги; высоты абсолютны.
- Контур экструдируется вдоль `pfwd` на `±depth/2`: боковые стенки (quad на ребро контура, нормаль наружу от центроида) + 2 торцевые крышки (триангуляция `EarClipPolygon` ear-clipping, фронт→`+pfwd`, тыл→`−pfwd`).
- Материал double-sided (страховка от winding). Fallback — параметрический П из `BridgeConfig`, если JSON нет.
- Поле `BridgeVisual::rampPortalEntity/rampPortalMesh` хранит созданный entity.

Конфиг (`BridgeConfig`): `tunnelPortalH=5.5м`, `tunnelPortalPillarW=0.9м`, `tunnelPortalBeamH=0.65м`, `tunnelPortalThick=1.5м`, `tunnelRampCutExtraR=1.8м`.

## Ограничения (v2)
- SDF теперь различает стэк мостов через **слои массива** (`ComputeStructBand`): мост-над-мостом на разной высоте рисуется в разных слоях. Лимит — `sdfLayerCount=5` (стэк выше 4 мостов сливается в верхний слой). Туннель-под-туннелем по-прежнему не различается (туннели вне SDF).
- Очень низкий мост (подъём < ~1.5м): наземный призрак может не скрыться (порог дискарда 1.5м).
- При удалении внутреннего туннельного сегмента портал на новообразованном конце не восстанавливается автоматически.
- Ramp-детект работает только если `m_terrain` установлен; без террейна ramp-сегменты попадают в старый FBX-путь.
