# CLAUDE_VIZ.md — Система визуального отклика (socrep::viz)

Единый кастомный 3D-рендерер визуального отклика поверх чистого `wi::graphics` — 3D-аналог SovietGUI. Заменяет движковые дебаг-примитивы (`wi::renderer::DrawSphere/DrawLine/DrawBox`) на стилизованные AA-примитивы: мягкие диски-кисти, ленты с дашами/шевронами, билборд-маркеры, footprint-glow зданий, AABB-брекеты.

## Файлы

| Файл | Назначение |
|---|---|
| `src/headers/world/viz/VizRenderer.h` | API: стили, примитивы, синглтон `VizRenderer`, free-функции `socrep::viz::Disc/Ring/Line/...` |
| `src/cpp/world/viz/VizRenderer.cpp` | CPU-тесселяция, бакеты, PSO, AllocateGPU + draw |
| `WickedEngine/shaders/socviz_vS.hlsl` | VS: world→clip через `GetCamera().view_projection` |
| `WickedEngine/shaders/socviz_pS.hlsl` | PS: SDF-стилизация, AA через `fwidth`, даши/шевроны/пульс |
| `WickedEngine/shaders/ShaderInterop_SocViz.h` | Shape-константы + `SocVizPushConstants` (16 байт: time, globalOpacity) |
| `WickedEngine/wiRenderPath3D.h/.cpp` | **MODIFY**: `vizRenderCallback` — вызов после `DrawDebugWorld` внутри transparent-pass |

Шейдеры автокомпилируются при первом запуске (`LoadShader("socviz_vS.cso")` → исходник из `SHADERSOURCEPATH`, retry каждые 120 кадров). **Движок (WickedEngine_Windows.lib) нужно пересобрать** после изменения wiRenderPath3D.

## Жизненный цикл кадра (КРИТИЧНО)

```
GameState::Update()                 → viz.NewFrame(camera, dt, screenH)  // очищает бакеты
  ├ инструменты (HandleRoadSDFToolInput, TerrainEditor::Update, ...) → сабмиты
GameState::Render()
  ├ SubmitVizFeedback()             → все остальные сабмиты (ДО RenderPath3D::Render!)
  └ RenderPath3D::Render()          → vizRenderCallback → viz.Render(cmd)  // потребляет бакеты
GameState::Compose()                → сабмитить из Compose НЕЛЬЗЯ (очистится до отрисовки)
```

Сабмиты допустимы только между `NewFrame` (начало Update) и `RenderPath3D::Render()`. Поэтому `MineralSystem::DebugRender` перенесён из Compose в `SubmitVizFeedback`.

## Примитивы

- `Disc(center, radius, BrushStyle)` — мягкий диск-кисть по террейну: полупрозрачная заливка + яркий обод (`fillOpacity`, `rimWidth`). Кисти террейна/деревьев/воды/снега, зона карьера.
- `Ring(center, radius, thickness, Style, yBias, conform)` — кольцо по террейну (курсор дорог, зоны подключения).
- `Polyline(pts, n, width, LineStyle, closed)` / `Line` / `Bezier` — лента: плоская в XZ (`conform` — подгонка к террейну с сабдивизией 1.5 м) или `viewAligned` (к камере). `dashPeriod` (м), `scrollSpeed` (м/с — «бегущие муравьи»), `chevron` (стрелки направления вдоль +u), `minPixels` (экранный минимум толщины).
- `Marker(pos, size, MarkerShape, Style, softness, thickness, minPixels)` — билборд: DOT (глоу-точка), RING, DIAMOND, SQUARE, RETICLE (прицел выделения), CROSS.
- `Brackets(AABB, Style)` — уголки-брекеты по 8 углам (замена DrawBox).
- `PolyFill(hullXZ, n, BrushStyle, conform, flatY)` — заливка выпуклого XZ-контура с фезером края (подсветка footprint здания).
- `VerticalRuler(base, top, width, tickPeriod, Style)` — вертикальная линейка с штрихами (высота моста / глубина туннеля).

## GridOverlay — наземная сетка + привязка (F1/F2)

`socrep::viz::GridOverlay` (`world/viz/GridOverlay.h/.cpp`) — простой data-класс поверх `VizRenderer`, рисующий квадратную сетку по террейну. Член `GameState::m_gridOverlay`.

- **Состояние:** `visible` (показ), `snap` (привязка). Тогглы `ToggleVisible/ToggleSnap`. **F1** — показ, **F2** — привязка (`GameState::HandleGridHotkeys`, вызывается из `Update`). Дублирующие чекбоксы «Grid»/«Snap» в панели миникарты (`GameUI`, Row 4); `GameUI::SyncGridControls()` синхронизирует галочки при нажатии хоткеев.
- **`Config`:** `cellSize` (8 м — шаг узлов), `halfCells` (14 — окно ±ячеек), `majorEvery` (5 — мажорные линии), `yBias` (0.15 м), `sampleStep` (4 м — шаг сэмплинга высоты вдоль линии).
- **`Submit(focusX, focusZ, heightFn)`** — рисует только окно вокруг фокуса (`viz::Polyline`, высота сэмплится вручную → `conform=false`). Центр окна привязан к узлу → сетка мирово-стабильна; мажорные линии привязаны к индексу узла (`lround(coord/cell)%majorEvery`), а не к фокусу. Края окна плавно затухают (квадратный виньет по перпендикулярному расстоянию). Вызывается из `SubmitVizFeedback` с фокусом = точка террейна под центром экрана (raycast 0.5/0.5).
- **`Snap(x,z)`** — ближайший узел (чистый, без учёта флага).

### Привязка в инструментах
Узлы сетки — общие snap-цели. Точка входа: `GameState::SnapToGrid(x,z)` (вернёт узел при включённом F2, иначе исходную XZ) + `IsGridSnapEnabled()`. Паттерн: **сразу после raycast'а террейна** подтянуть курсор к узлу, *до* собственного снапа инструмента (NODE/EDGE дороги/инфры остаётся в приоритете — ищет рядом со snapped-точкой). Y пересчитывается на новой XZ:
```cpp
if (terrainHit && IsGridSnapEnabled()) {
    const XMFLOAT2 g = SnapToGrid(hit.x, hit.z);
    hit.x = g.x; hit.z = g.y; hit.y = GetTerrainHeightAt(g.x, g.y);
}
```
Подключено: дороги (`HandleRoadSDFToolInput`, режимы Draw+Edit), пешеходные (`HandlePedestrianToolInput`), инфраструктура (блок `m_infraTool` в `Update`), здания (`BuildingEditor::PlaceBuilding`, через `m_gameState`).

## Style

`color`, `blend` (ALPHA/ADDITIVE), `depth` (SCENE = depth-test GREATER / OVERLAY = поверх всего), `xray` (+`xrayOpacity` — перекрытые части рисуются бледно инверсным тестом LESS), `pulse` (GPU-пульс альфы).

## Бакеты и порядок отрисовки

SCENE_ALPHA → SCENE_ADD → GHOST (xray) → OVERLAY_ALPHA → OVERLAY_ADD. Один `AllocateGPU` на кадр, по одному `Draw` на непустой бакет. Premultiplied alpha (PS делает `rgb *= a`; blend src=ONE).

## Подводные камни

- **`socrep::viz::Blend` затеняет `wi::graphics::Blend`** — внутри namespace viz блендстейты квалифицировать полностью.
- Вершина = 36 байт (`VizVertex`), InputLayout: POSITION/TEXCOORD0(float4: u,v,p0,p1)/COLOR0(RGBA8)/TEXCOORD1(uint: shape|variant|flags).
- PushConstants 16 байт; время заворачивается на 3600 с.
- Провайдер высоты: `SetTerrainHeightProvider` (= `GameState::GetTerrainHeightAt`) — без него conform-примитивы используют fallback Y.
- `BuildingEditor` больше НЕ создаёт entity `selection_fill` — selection/hover рисуются per-frame (`SubmitSelectionViz`/`SubmitHoverViz`, кеш `BuildingVizData`).

## Что осталось на движковых линиях (dev-only, осознанно)

`TrafficDebugRenderer` (lane graph — тысячи линий, DEBUG-окно), глубокая графовая отладка в `RoadSDFDebug.cpp` (топология RoadGraph, chunk AABB, port rings, pedestrian graph), LOD-боксы CDLOD в `SurfaceTerrain.cpp`, 3D-текст (`DrawDebugText` — шрифтовая система движка).
