# CLAUDE_SAVES.md — Система сохранений/загрузок

Полное бинарное сохранение состояния игры поверх движкового сериализатора
`wi::Archive`. Реализация — `socrep::save` (`src/headers/save/SaveManager.h`,
`src/cpp/save/SaveManager.cpp`) + оркестрация в `GameState` (`SerializeGame` /
`PerformPendingLoad` / `PostLoadRebuild`).

> **КОНТРАКТ (важно):** по итогу **каждой** задачи проверяй, не появилось ли новое
> *персистентное* состояние (поле компонента, данные системы), и **сразу**
> синхронизируй его с сериализацией. Любое изменение бинарного формата —
> увеличивай `socrep::save::kSaveVersion`. См. раздел «Как добавить систему».

---

## Формат файла `.srsave`

Один самодостаточный бинарный файл через `wi::Archive` (write-mode, версия архива
93, zlib-компрессия). Раскладка:

| Блок | Содержимое |
|------|-----------|
| **Archive header** | версия + thumbnail (несжатый — дёшево читается `PeekThumbnail`) |
| **META** | `WriteMetaBlock`: magic `"SRSAVE"`, `kSaveVersion`, displayName, unix-время, playtime, heightmapPath, игровая дата, сводка (зданий/золото) |
| **DATA** | `GameState::SerializeGame`: движковая сцена не используется целиком — каждая система пишется в **именованную секцию** с jump-позицией |

Рядом кладётся `<slug>.srmeta` — крошечный JSON-сайдкар (дублирует META) для
мгновенного списка сейвов без распаковки DATA. Источник истины — `.srsave`.

Каталог сейвов — `saves/` (создаётся по требованию). Имя — слаг от displayName
(`MakeSlugFileName`, авто-уникализация суффиксом).

### Обратная совместимость
- Собственный `kSaveVersion` (поле в META) гейтит формат DATA.
- Каждая секция в DATA обёрнута парой `WriteUnknownJumpPosition` /
  `PatchUnknownJumpPosition`. На чтении секции **диспетчеризуются по имени**: известная
  — читается и доезжает `Jump` до конца секции (терпит недочитку); неизвестная
  (старее/новее) — **пропускается** через `Jump`. Поэтому добавление новой секции не
  ломает старые сейвы, а старый загрузчик переживёт новый сейв.
- **Секции append-only:** новые добавляй в КОНЕЦ списка в `SerializeGame`.

---

## Поток Save

1. Esc → пауза (`GameUI::CreatePauseMenu`) → кнопка **SAVE GAME** → `ShowSaveDialog`.
2. Диалог: поле имени (дефолт = мир + игровая дата) + SAVE/CANCEL → `DoSaveGame`.
3. `socrep::save::Write(gs, fileName, displayName)`:
   - `wi::Archive ar; ar.SetCompressionEnabled(true);`
   - thumbnail из `gs.GetLastPostprocessRT()` (если валиден) — **до** записи данных
     (он сбрасывает позицию архива);
   - `WriteMetaBlock` → `gs.SerializeGame(ar)` → `ar.SaveFile(saves/<slug>.srsave)`;
   - `WriteSidecar` (`.srmeta`).

## Поток Load

1. Главное меню → **Load Game** → `LoadGameScreen` (`Enumerate()` читает сайдкары).
2. Клик **Load** на слоте → `gs->SetSelectedHeightmapPath(meta.heightmapPath)` →
   `gs->RequestLoadGame(SlotPath)` → `gs->Load()` → `ActivatePath(gs)`.
3. `GameState::Start()` инициализирует мир (террейн из heightmap, все системы — пустые).
4. В `Update`, **один раз после warmup** (`PerformPendingLoad`): открыть архив (read),
   `ReadMetaBlock`, `SerializeGame(ar)` (read), затем `PostLoadRebuild`.

**Почему после warmup:** все системы (GPU-террейн, дороги и т.п.) уже
проинициализированы, прежде чем их состояние перезаписывается.

---

## Архитектура: «восстанавливать на загрузке»

Движковый `Scene::Serialize` **не используется целиком**: он создаёт свой
внутренний `EntitySerializer` (ремап entity при чтении) и тащит за собой
scene-сущности террейна/камеры/света → слепой `Clear()` + re-serialize сломал бы
живой `m_meshEntity` террейна (CDLOD пишет в его `MeshComponent` каждый кадр).

Вместо этого — **пер-доменная сериализация**: террейн/камера/свет из `Start()`
остаются нетронутыми, а размещённый контент **пересоздаётся** через игровые
системы. Это устраняет проблему ремапа entity и дублирования.

- **Здания** — не из сцены, а ре-инстанцируются: на каждое здание хранится
  `{prefabId, трансформ корня, данные компонентов}`. На загрузке
  `BuildingLibrary::Instantiate(prefabId)` создаёт визуал + дефолтные компоненты, затем
  компоненты **перезаписываются** сохранёнными значениями. `prefabId` штампуется в
  `BuildingComponent::prefabId` при инстанцировании. Препятствия/связи с дорогами
  перерегистрируются в `PostLoadRebuild` (`BuildingEditor::RegisterPlacedBuilding`) —
  террейн НЕ выравнивается заново (его heightfield уже сохранён с выравниванием).
- **Деревья** — `{prefab name, трансформ}` на дерево; на загрузке `ClearAll()` +
  `TreesLibrary::InstantiateInstance(name)`. Prefab на сохранении восстанавливается из
  `ObjectComponent.meshID` через `TreesLibrary::GetPrefabNameByMeshEntity`.
- **Террейн** — сохраняется **весь отредактированный heightfield** (`m_heightmapData`,
  vector<uint16_t>): скульпт + выравнивание под зданиями + карьерные ямы. На загрузке
  данные подменяются и помечается полный dirty (`m_cdlodHeightmapDirty` +
  `m_cdlodTreeDirty` на весь экстент) → GPU-CDLOD-текстура и CPU-квадродерево
  пересобираются за следующие кадры. `GetHeight`/`RaycastFast` верны сразу (читают CPU).

---

## Покрытие систем

| Система | Статус | Что сохраняется |
|---|---|---|
| **Камера** | ✅ | поза (eye/yaw/pitch) через `CameraController::TeleportTo` |
| **Календарь** | ✅ | дата, время, time-scale, сезон, расписания + override'ы |
| **Экономика** | ✅ | свободное золото `m_gold` (хранимое — в `StorageComponent` зданий) |
| **Террейн (высоты)** | ✅ | полный отредактированный heightfield |
| **Виртуальная текстура / blendmap** | ✅ | все 12 CPU-слоёв (4 base + 4 variant + 4 biome) — ручная покраска материалов; на загрузке полная перезаливка GPU-blendmap + re-bake VT |
| **Биомы** | ✅ | параметры `BiomeSystem` (~17) + biome-слои blendmap; биом-расклад больше не перегенерируется поверх сохранённого |
| **Здания** | ✅ | prefab + трансформ + все компоненты (Building/Residential/Factory/Mine/Storage/Resource) |
| **Деревья** | ✅ | каждое дерево (prefab + трансформ) |
| **Misc** | ✅ | playtime, режим оплаты `m_payWithGold`, foundation-текстуры |
| **Дороги / пешеходные** | ✅ | `m_segments` (дороги + пешеходные) + lane-masks + `m_nextRoadID`; на загрузке re-add сегментов → SDF/меши/мосты/граф/lane-graph пересобираются штатной dirty-машиной |
| **Инфраструктура** | ✅ | `{type, from, to, isArc, arcCorner}` на сегмент (`kSaveVersion=12`); на загрузке re-drive `PlaceSegment` (узлы/рёбра/FBX/провода/ресурс-рёбра), здания линкуются по позиции. **Скруглённый угол — отдельный арочный сегмент**: восстанавливается из своих касательных точек + `arcCorner` (`ComputeCornerArcFromTangents`), не зависит от текущего радиуса инструмента. Сейвы < v12 грузятся как прямые прогоны |
| **Минералы (карьеры/шахты)** | ✅ | mining sites (zone + depth/buffer/state); на загрузке `CreateMiningSite` (re-link залежей + overlay), шахты перелинкуются через old-site-id |
| **Минералы (залежи)** | ✅ | runtime-стейт (amount/discovered/exhausted) по матчу центра; геометрия регенерируется из seed |
| **Трафик (машины)** | ✅ респавн | гистограмма типов; на загрузке после пересборки lane-graph — `SpawnRandom` (плотность/микс типов; точные позиции не сохраняются) |
| **Жители** | ✅ респавн + население | число тест-walkers + **население по зданиям** (возрасты жителей, keyed по мировой позиции дома; `kSaveVersion=3`). На загрузке `PostLoadRebuild` ре-регистрирует ВСЕ здания в `CitizensSystem` (раньше не делалось) и восстанавливает жителей ближайшему дому через `RestoreBuildingPopulation`. Работает для активного бэкенда (индивидуальный/legacy — см. [CLAUDE_CITIZENS.md](CLAUDE_CITIZENS.md) §0) |
| **Вода** (`WaterSystemGPU`) | ✅ | per-cell поле (`WaterCell`×grid) через **один GPU-readback** на запись; на загрузке `UpdateBuffer` в оба ping-pong буфера |
| **Снег** (`SnowSystemGPU`) | ✅ | per-cell поле (`SnowCell`×grid), аналогично воде (readback/upload) |
| **Климат** | ⚙️ деривативно | пересчитывается из календаря+биома, не сохраняется |

> **Динамические агенты** (машины/жители) — модель «респавн»: сохраняется количество
> (и микс типов машин), а сами агенты пересоздаются в `PostLoadRebuild` ПОСЛЕ
> форс-пересборки графа дорог (`RoadSDFSystem::RebuildGraph` → callback →
> `RebuildLaneGraph` + пешеходный граф). Точные позиции/маршруты не переживают
> пересборку lane-graph, но плотность и тип-микс — да.

> **Порядок загрузки** важен: terrain → **blendmap** → buildings → minerals → roads →
> infra → trees → traffic → citizens → **water → snow** → misc; затем `PostLoadRebuild`
> (re-link шахт → `RebuildGraph` → респавн агентов). Карьерные ямы и правки рельефа
> сохраняются через heightfield независимо от добычи.
>
> **Вода/снег (GPU-readback):** сохранение исполняется в `m_ui->Update` — ДО
> `UpdateSimulationGPU` этого кадра, поэтому активных командных списков нет, и
> синхронный `BeginCommandList → CopyResource(readback, bufferCurrent) →
> SubmitCommandLists → WaitForGPU → memcpy(mapped_data)` безопасен (короткий стелс GPU,
> один раз). На загрузке (тоже до записи кадра, в `PerformPendingLoad`) — `UpdateBuffer`
> в **оба** ping-pong буфера (`*BufferCurrent`/`*BufferPrevious`) + `WaitForGPU`. При
> несовпадении размеров сетки/stride апдейт пропускается (остаётся пустое поле).
>
> **Виртуальная текстура:** `blendmap` — отдельная секция (append-only), чтобы старые
> сейвы (без неё) грузились без сбоев. На чтении restore 12 CPU-слоёв → полный патч →
> `m_blendmapCopyDirty`+`m_pendingVTInvalidate` потребляются штатным per-frame
> `UpdateVirtualTexturesGPU` (копия в `m_virtualTexture->blendmap` + `InvalidateAllResidentVTTiles`).
> Покраска генерится один раз в `CreateMesh`, при загрузке не перегенерируется (restore
> идёт после warmup и перекрывает её).

---

## Как добавить систему в сохранение

1. Добавь `void Serialize(wi::Archive& ar)` в класс системы (ветка по
   `ar.IsReadMode()`; пиши/читай поля симметрично; включи `wiArchive.h`).
2. Для контейнеров пиши сначала `(uint64_t)size`, затем элементы.
3. Добавь **в КОНЕЦ** списка `sections` в `GameState::SerializeGame` пару
   `{ "имя", [&]{ if (m_sys) m_sys->Serialize(ar); } }`.
4. Производное/динамическое (меши, lane-graph, агенты, GPU-поля) — НЕ сериализуй;
   пересобери/респавни в `GameState::PostLoadRebuild`.
5. Сущности: scene-сущности не переживают ремап между сценой и системами —
   пересоздавай размещённый контент через систему и связывай по стабильным ключам
   (позиция/имя/prefab), а не по сырым entity-id.
6. Если изменил бинарную раскладку существующей секции — подними `kSaveVersion` и
   обработай старую версию (или положись на самопропуск секции).

## Ключевые файлы
- `src/headers/save/SaveManager.h`, `src/cpp/save/SaveManager.cpp` — формат, META,
  Enumerate/Write/Delete, thumbnail.
- `src/cpp/GameState.cpp` — `SerializeGame`, `SerializeCamera/Buildings/Trees/Misc`,
  `PerformPendingLoad`, `PostLoadRebuild`; хук в `Update` (playtime + отложенная загрузка).
- `src/cpp/ui/GameUI.cpp` — кнопка SAVE GAME + диалог сохранения.
- `src/cpp/screens/LoadGameScreen.cpp` — список сейвов, Load/Delete.
- Пер-системные `Serialize`: `CalendarSystem`, `EconomySystem`, `SurfaceTerrain`,
  `TreesSystem` (+ `BuildingComponent::prefabId`, `TreesLibrary::GetPrefabNameByMeshEntity`,
  `BuildingEditor::RegisterPlacedBuilding`).
