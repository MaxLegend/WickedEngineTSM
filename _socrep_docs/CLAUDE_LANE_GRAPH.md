# CLAUDE_LANE_GRAPH.md — Система траффика: LaneGraph, Builder, TrafficSystem

## Обзор

Система траффика состоит из трёх уровней:

```
RoadSDFSystem (геометрия дорог, RoadGraph)
        ↓  LaneGraphBuilder::Build()
LaneGraph (граф полос для маршрутизации)
        ↓  TrafficSystem
VehicleInstance (CPU-состояние) + GPU compute (IDM + Bezier)
```

**LaneGraph** — это **второй граф** поверх `RoadGraph`. `RoadGraph` хранит топологию дорог по центральной линии; `LaneGraph` хранит направленный граф для каждой полосы движения. Именно по `LaneGraph` ищет маршрут A* и двигаются машины.

---

## 1. LaneGraph — структуры данных

### LaneNode
```cpp
struct LaneNode {
    LaneNodeId id;
    XMFLOAT3   position;          // позиция в мире
    XMFLOAT3   tangent;           // единичный вектор направления движения
    uint32_t   roadGraphNodeId;   // к какому кластеру привязан (UINT32_MAX = mid-road)
    uint32_t   roadId, laneIndex, laneCount;
    bool       isEntry;           // true = входящий в перекрёсток, false = исходящий
    bool       isOneWay;
    std::vector<LaneEdgeId> outgoingEdges, incomingEdges;
};
```

### LaneEdge
```cpp
struct LaneEdge {
    LaneEdgeId   id;
    LaneNodeId   fromNode, toNode;
    LaneEdgeType type;      // STRAIGHT_LANE | TURN | LANE_CHANGE
    Maneuver     maneuver;  // STRAIGHT | LEFT | RIGHT | U_TURN
    XMFLOAT3     p0, p1, p2, p3;  // кубический безье
    float        length;           // приближённая длина дуги
    float        width;
    uint32_t     sourceSegmentId;  // RoadSegment (только STRAIGHT_LANE)
    uint32_t     roadGraphNodeId;  // RoadNode-хост (только TURN)
    uint32_t     roadId, laneIndex, laneCount;
    bool         forwardDir;       // true = по направлению сегмента
};
```

### LaneEdgeType
| Тип | Описание |
|-----|----------|
| `STRAIGHT_LANE` | 1:1 с IS_TRAFFIC_LANE RoadSegment, кубический безье по полосе |
| `TURN` | Сгенерированный безье внутри перекрёстка |
| `LANE_CHANGE` | Поперечное ребро между серединами соседних полос |

### Направленность полос
На **двусторонней дороге** с `N` полосами:
- `laneIndex < N/2` → едут в обратную сторону (`forwardDir = false`)
- `laneIndex >= N/2` → едут в прямую сторону (`forwardDir = true`)

На **односторонней** (`IS_ONE_WAY`): все полосы `forwardDir = true`.

---

## 2. LaneGraphBuilder — этапы построения

Вход: `const RoadSDFSystem& roadSystem`, выход: заполненный `LaneGraph`.

### Stage A — Anchor clusters (кластеры якорей)

**Шаг 1.** Все endpoint'ы IS_TRAFFIC_LANE сегментов добавляются как кластеры. Кластер — это пространственная группа точек в радиусе `CLUSTER_RADIUS = 1.5m`. Отслеживается `endpointSeededClusters`.

**Шаг 2.** Из `RoadGraph` берутся ноды с `isCrossing == true` — это точки реальных пересечений двух дорог, вычисленные `RoadSDFSystem::RebuildGraph` через тесселяцию (VEH_TESS=10). Каждая такая нода добавляется как crossing-кластер.

> ⚠️ До исправления (Stage A bug): использовался `FindLaneCrossing` с 32 сэмплами. При длине безье ~200м шаг = 6.25м > DETECT_RADIUS=1.5м → пересечения пропускались. Теперь используются точные позиции из `RoadGraph`.

### Stage B — Segment splitting и создание нод

Для каждого IS_TRAFFIC_LANE сегмента:
1. Собираются все кластеры, на которые проецируется данный безье (`FindBezierClosestT` с `BEZIER_PROBE_SAMPLES=512`, допуск `DETECT_RADIUS=1.5m`)
2. Сегмент разбивается по t-параметрам проекций → набор `SplitPoint`
3. Каждый под-сегмент `[t0, t1]` вычисляется через de Casteljau → `SubBezier`
4. Создаются `LaneNode` через `getOrCreateLaneNode(clusterId, isEntry, pos, tangent)`

Нода `isEntry=false` — исходящая из кластера (в direction движения).  
Нода `isEntry=true` — входящая в кластер.

### Stage B.5 — Passthrough merge

На каждом кластере для одной и той же (cluster, roadId, laneIndex) тройки может существовать и входящая, и исходящая нода. Они сливаются в одну через `MergeNodes`, чтобы машина проезжала через кластер без TURN-ребра.

### Stage B.6 — End-to-end continuation merge (продление дороги)

Две дороги, примагниченные **торец-к-торцу**, должны слиться в **единый граф**, а не образовать перекрёсток. Для каждого endpoint-кластера, объединяющего **ровно две** дороги (не crossing, не T-стык: `endpointSeeded && !crossingSeeded && roads==2`), каждая **входящая** (incoming-only) полоса одной дороги сливается с **исходящей** (outgoing-only) полосой ДРУГОЙ дороги, у которой совпадает направление движения (`dot(tangent) > 0.5` ≈ ±60°, пространственно совпадают в одном кластере). `MergeNodes(ENTRY→EXIT)` → полоса A втекает прямо в полосу B.

Слитые кластеры → `continuationClusters`. Поскольку прямая и обратная полосы стыка (~3 м) объединяются Stage C в один junction с 2 roadId, такой junction (`continuationJunctions`, все его кластеры из `continuationClusters`) **исключается** из port-ring (Stage D-ML), approach-нод (Stage D.0) и классических TURN-рёбер (Stage D) — иначе вернулся бы ложный перекрёсток (например U-turn между сквозными полосами). Машины едут насквозь по слитым STRAIGHT_LANE-рёбрам. Перекрёстки, T-стыки и стыки 3+ дорог остаются настоящими junction'ами.

### Stage C — Union-Find junction grouping

Кластеры в радиусе `INTERSECTION_RADIUS=6.0m` объединяются в один логический перекрёсток (union-find). Это нужно, чтобы обе полосы одной дороги у пересечения были в одном junction.

### Stage D.0 — Approach node insertion

Перед генерацией TURN-рёбер на каждом реальном перекрёстке (2+ дороги) вставляются **approach** и **departure** узлы на `APPROACH_DIST = 3m` до/после кластера пересечения:

- **Approach node** (before crossing): входящее STRAIGHT_LANE ребро разбивается на [from → approach] + [approach → entry_at_crossing]. Маппинг: `entryToApproach[entry] = approach`.
- **Departure node** (after crossing): исходящее ребро разбивается на [exit_at_crossing → departure] + [departure → to]. Маппинг: `exitToDeparture[exit] = departure`.

Stage D использует эти ноды вместо crossing-нод при вызове `addTurnEdge`. Хорд TURN-дуги теперь соединяет точки на двух разных ногах развязки — всегда направлен в сторону фактического поворота, полностью устраняя backward-chord петли для крайних полос.

### Stage D — TURN edges

Для каждого junction'а генерируются TURN-рёбра между исходящими (EXIT) нодами одной дороги и входящими (ENTRY) нодами другой. Логика **зависит от полосности обеих дорог**:

#### Однополосные направления (классическая 2-полосная дорога) — `IsAllowedTurn` + штраф
`IsAllowedTurn` задаёт **куда** приходит поворот, но **не запрещает** поворот из «не той» полосы (иначе машина петляет 270° вместо одного поворота). Дисциплина полос — через **штраф в A\*** (`TurnLanePenalty` = `offset × 10`, 0 из идеальной полосы), записанный в `LaneEdge::lanePenalty`:
- **LEFT** → крайняя левая полоса цели (штраф `offsetFromLeft × 10`)
- **RIGHT** → крайняя правая полоса цели (штраф `offsetFromRight × 10`)
- **U_TURN** → крайняя левая, та же дорога (из любой полосы; на тупике — тоже из любой)
- **STRAIGHT** — совпадение `offsetFromLeft` (штраф 0)

#### Многополосные направления (≥2 полос/напр. с **обеих** сторон) — `IsAllowedTurnStrict`, строгая дисциплина
Релаксированное правило при многих полосах порождало **комбинаторный взрыв** перекрёстных дуг (на крестовине 6×6 — 72 ноды, ~1600 TURN-рёбер «любая→крайняя»), и A\* проскакивал перекрёсток зигзагом через соседние ноды (`RIGHT → 0м → U_TURN`) вместо единой дуги. Для многополосных применяется **строгая дисциплина «своей полосы»**: каждая входная полоса соединяется **ровно с одной** полосой цели — своей. `lanePenalty = 0` (нет «не той» полосы). Смещение сохраняется со стороны **внутреннего радиуса** поворота, чтобы концентрические дуги не пересекались:
- **LEFT** / **STRAIGHT** / **U_TURN** → сохраняют `offsetFromLeft` (lane k → lane k)
- **RIGHT** → сохраняет `offsetFromRight` (curb→curb)
- при разном числе полос source-offset клампится в диапазон цели (слияние)

Чтобы попасть в нужную полосу цели, машина перестраивается **до** перекрёстка (Stage E.5 LC-рёбра на подъезде), а сам перекрёсток проезжает строго по своей полосе. При равном числе полос обе формулы дают тождество `offsetFromLeft`. Однополосные/смешанные (6×2) junction'ы остаются на старом релаксированном правиле без изменений.

**Геометрия дуги (только строгие повороты) — чистая дуга по ДВУМ точкам.** Многополосные строгие повороты строят безье **только** из точки въезда (`p0`/`fromTan`) и точки выезда (`p3`/`toTan`) — **без «третьей точки»**. Раньше U-turn протягивался через центроид кластера перекрёстка (`jCentroid`), из-за чего длина одинаковых разворотов скакала (11↔23 м) и арки искажались. Теперь длина ручки чисто из хорды и угла поворота:
`h = (2/3)·chord·tan(θ/4)/sin(θ/2)`, `θ = angle(fromTan, toTan)` (точная касательная дуга). Для U-turn (`θ≈180°`) → `h = (2/3)·chord` с минимальным полом `UTURN_MIN_H=4м` (константа, не точка). Backward-chord fallback и `jCentroid` в строгой ветке **не используются**. 2-полосные дороги сохраняют прежний алгоритм арки (`jCentroid` + backward-chord) без изменений.

### Stage D-ML — PORT-RING для ВСЕХ реальных перекрёстков (крестовины И стыки концами)

Используется для **любого реального перекрёстка (2+ дороги)** — независимо от числа полос И от способа соединения:
- **безье-крестовины** (дороги идут крест-накрест, `crossingSeeded`);
- **стыки концами — T-/Y-образные** (дороги соединяются «встык» концами в одном узле, endpoint-snap). Раньше они шли в Stage D1, который оставлял **узел в центре** перекрёстка (висячие entry/exit-ноды + approach-суп от D.0). Теперь они идут тем же port-ring: внутренние кластер-ноды осиротевают (их рёбра ретаргетятся на порты), в центре **нет ноды** — только ENTRY/EXIT-порты на границе диска, соединённые двухточечными дугами того же offsetFromLeft.

Множество — `portRingJunctions`; для них D.0, D и D1 **пропускаются**. **Исключения** (остаются на других путях): continuation-junction'ы (2 совмещённые дороги, уже слитые насквозь Stage B.6); single-lane taps (Stage D-SL); тупики (1 дорога → классический U-turn). При равном/разном числе полос работает одинаково (offset-клампинг).

> Для 1-полосных-на-направление дорог (классическая 2-полосная) `offsetFromLeft ≡ 0`, поэтому same-offset соединение порт↔порт даёт ту же связность «любой→любой», что и старый D1, но **без центральной ноды**. Для многополосных — строгая дисциплина «своей полосы», как на крестовинах.

**Идея: внутри перекрёстка НЕТ нод.** Каждая полоса режется по границе диска перекрёстка на **ENTRY-порт** (полоса входит) и **EXIT-порт** (полоса выходит); вся внутренность (все crossing-под-рёбра) выбрасывается. Затем каждый entry-порт соединяется чистой **двухточечной дугой** с каждым exit-портом **той же полосы** (`offsetFromLeft`, клампинг) во **всех** дорогах перекрёстка — straight/left/right/U-turn определяются углом тангенсов.

Алгоритм на junction:
1. **Центр C** = центроид interior-crossing-нод; **радиус** `R = clamp(maxDist(C, crossNode) + 3м, 5..25)`.
2. **Классификация** STRAIGHT_LANE-рёбер, инцидентных interior-нодам (членство в junction через union-find `find()`):
   - `out→in` = **approach** (входит), `in→out` = **departure** (выходит), `in→in` = **interior**.
3. **Approach** обрезается по диску (`findDiskCrossT`, entering) → ENTRY-порт; **departure** → EXIT-порт (`roadGraphNodeId = UINT32_MAX`).
4. **Interior**-рёбра «убиваются»: `fromNode = toNode = INVALID_LANE_NODE` → после `RebuildAdjacency()` выпадают из смежности (A\* их не видит, внутренность изолирована). Граф append-only, поэтому удаления нет — рёбра нейтрализуются по нодам.
5. Для каждой пары (entry-порт k, exit-порт k) — `addTurnEdge(..., strictOwnLane=true)` (двухточечная дуга, `lanePenalty=0`).

Так структурно исчезают «срезы» через соседние ноды: после дуги машина уже на EXIT-порте (выезжает), цепочки `U_TURN→0м→RIGHT` внутри перекрёстка невозможны. Дебаг-рендер скрывает рёбра с `INVALID`-нодами и осиротевшие ноды.

Маневры классифицируются по углу между входящим и исходящим тангенсом:
- `|dAngle| < 30°` → STRAIGHT
- `30° < dAngle < 150°` → LEFT
- `-150° < dAngle < -30°` → RIGHT
- `|dAngle| > 150°` → U_TURN

**U-turn на перекрёстке** генерируется как одиночный безье-арк через `addTurnEdge` с `Maneuver::U_TURN`. Функция определяет ветку U-turn по `tDot < -0.5f` и строит арк, огибающий центр перекрёстка (`B(0.5) ≈ crossing centroid`). Отображается **magenta** в дебаге; штраф в A\* = 20m.

**Гейт U-turn (только реальные перекрёстки).** Развороты разрешены **только** на настоящих перекрёстках (2+ разные дороги) и на тупиках (классический путь). В port-ring (шаг 6) считается число уникальных `roadId` среди портов (`jDistinctRoads`); если оно `== 1`, junction — это **самопересечение одной дороги** (например «горловина» разворотной петли на шоссе), и `Maneuver::U_TURN` там **пропускается** (`if (mvr == U_TURN && !allowUTurn) continue;`). Straight/left/right на таком самопересечении остаются. Это убирает россыпь паразитных сиреневых U-turn, которые алгоритм рисовал на петлях. Тупики (single-road dead-end) сохраняют U-turn в классической ветке Stage D.

### Stage D-SL — Single-lane road taps (exit / merge ramps)

Однополосная дорога (`laneCount==1`: её master-полоса И есть traffic-полоса), которая **заканчивается** на другой дороге — это съезд/примыкание, а **не** перекрёсток. Прогон через port-ring неверен: union-find затягивает весь многополосный пучок в диск, port-ring убивает interior → **исчезают все lane-change сплайны** на этом участке, а на рампу приходят повороты со **всех** полос.

**Детект (`singleLaneTapJunctions`):** junction, где ровно ОДНА многополосная дорога проходит насквозь (`multiThrough.size()==1`, `roadThrough.size()<=2`) и есть однополосная дорога, которая здесь **терминируется** (узел не passthrough). Такие junction'ы **исключаются** из port-ring (D-ML), D.0, классического D и D1.

**Обработчик (Stage D-SL):** для терминала `S` однополосной дороги ищется **ближайший** lane-узел ДРУГОЙ дороги на **том же уровне** (`sameLevel`) и с правильной ролью потока; создаётся **РОВНО ОДИН** поворот (съезд: сквозная_полоса→рампа; примыкание: рампа→сквозная_полоса). Сквозная дорога остаётся passthrough → её lane-change сплайны целы. Настоящая крестовина multi×multi (2+ многополосных сквозных) или однополосная, просто **пересекающая** дорогу (нет терминала), остаются на port-ring.

### Уровневый guard поворотов (ground ↔ bridge)

Внутри `addTurnEdge` (единая точка для D / D1 / port-ring / D-SL / dead-end) поворот **отклоняется**, если узлы на разных структурных уровнях: `|clearance(N) − clearance(M)| > LEVEL_CLEARANCE_EPS (0.75м)`, где `clearance = node.Y − terrain.GetHeight(node.xz)`. Клиренс **инвариантен к уклону** (наземная дорога держит ~`roadHeightOffset` на любом склоне → крутые наземные крестовины НЕ ломаются), но мост с шагом 1м отличается на ≥1м → дека никогда не пристыкуется к дороге внизу. При этом **низ рампы моста** имеет тот же ~`roadHeightOffset`, поэтому легитимный съезд моста на землю работает. Это устраняет «повороты по воздуху» (земля↔мост) на любом пути генерации. Дополнительно `findOrAddCluster` использует `CLUSTER_HEIGHT_EPS=0.75м` (абсолютный Y, радиус 1.5м XZ) — не сливает мост и землю в один кластер ещё на Stage A.

### Stage D1 — Direct-connection TURN edges (Snap-to-Line) — только continuation-остаток

Исторически: кластеры из endpoint-ов сегментов (не crossing) с нодами от 2+ дорог (snap-примыкание) получали TURN-рёбра напрямую, без ПДД-фильтра — но **через центральную ноду кластера**.

**Теперь T-/Y-стыки концами идут в port-ring.** Любой endpoint-snap junction (2+ дороги), попавший в `portRingJunctions`, **пропускается** в D1 (`if (portRingJunctions.count(find(dcId))) continue;`) и обрабатывается port-ring без центральной ноды. D1 фактически обслуживает только **continuation-кластеры** (Stage B.6 слил 2 совмещённые дороги; они НЕ port-ring, т.к. `continuationJunctions`), где единственное ребро D1 — U-turn между двумя сквозными полосами.

**T-стык на сплайне (snap to edges):** если кластер endpoint-seeded **И** crossing-seeded одновременно (`crossingSeededClusters`) — это конец дороги, севший на интерьер сплайна другой. Такой кластер **исключается** из `directClusters` и идёт в crossing-путь (port-ring). Crossing-нода создаётся в `RoadSDFSystem::RebuildGraph` отдельным проходом детекции endpoint-на-интерьере-ребра.

### Per-lane направление и маски манёвров (инструменты Lane-Reverse / Junction)

Два UI-инструмента дорожной панели тонко настраивают полосный граф **без изменения геометрии** — оба только триггерят перестроение LaneGraph (`RoadSDFSystem::NotifyGraphChanged()` → callback → `RebuildLaneGraph`).

**Lane-Reverse (edit mode 3, флаг `RoadFlags::LANE_REVERSED`).** Реверс направления **одной** traffic-полосы вдоль всей дороги: `RoadSDFSystem::ReverseTrafficLane(roadID, laneIndex)` XOR-ит `LANE_REVERSED` на всех её IS_TRAFFIC_LANE-сегментах. В Stage B билдер применяет флаг к расчёту направления:
```cpp
bool forward = IsOneWay(seg) ? !IsReversed(seg) : (seg.laneIndex >= halfCount);
if (IsLaneReversed(seg)) forward = !forward;   // Lane-Reverse tool
```
Это переворачивает STRAIGHT_LANE-ребро (from/to + тангенс) и `edge.forwardDir`. Позволяет произвольный сплит (3 вперёд + 1 назад, или все 4 в одну сторону). Инструмент снапится к ближайшей traffic-полосе (`FindNearestTrafficLane`).
> ⚠️ Ограничение: `CalcLaneDirInfo` всё ещё выводит `offsetFromLeft` из `laneIndex`, поэтому для **частично** реверснутой многополосной дороги дисциплина полос (offset-matching в port-ring) и пары Stage E.5 могут быть неоптимальны (связность сохраняется, направление верное).

**Junction maneuver mask (edit mode 4).** Per-lane битовая маска разрешённых манёвров на **въезде** в перекрёсток. Хранится разреженно в `RoadSDFSystem::m_laneManeuverMasks`, ключ — `MakeLaneJunctionKey(roadID, laneIndex, entryPos)` (квант 2 м по XZ → переживает перестройки, т.к. геометрия стабильна). Биты — `socrep::roads::ManeuverPermit::{STRAIGHT,LEFT,RIGHT,U_TURN}`; отсутствие ключа ⇒ `ALL` (по умолчанию все разрешены).

Фильтр применяется в **единой точке `addTurnEdge`** (покрывает D / D1 / port-ring / D-SL / dead-end):
```cpp
uint8_t mask = roadSystem.GetLaneManeuverMask(N->roadId, N->laneIndex, N->position);
if ((mask & ManeuverPermitBit(mvr)) == 0) return;  // манёвр запрещён для этой полосы
```
`N` — всегда from-нода поворота (entry-порт / approach / dead-end), её позиция = ключ маски, и именно её снапит UI-инструмент (RMB → popup с 4 чекбоксами). Снятие галочки убирает соответствующие TURN-рёбра из этой полосы при следующем билде.

### Stage E — Junction lane-change edges

Для каждого junction'а: ноды одной дороги, идущие в одном направлении, сортируются по laneIndex. Соседние полосы (diff=1) соединяются **двунаправленными** `LaneEdgeType::TURN, Maneuver::STRAIGHT` рёбрами (нулевой штраф в A*).

### Stage E.5 — Multi-point diagonal lane-change edges

Без этой стадии смена полос возможна только у перекрёстков. Stage E.5 добавляет перестроение **в любом месте** многополосной дороги через равномерное дробление рёбер и диагональные LANE_CHANGE рёбра:

1. **Snapshot позиций** всех STRAIGHT_LANE рёбер (до мутаций)
2. **Группировка** по `(roadId, forwardDir)` → по `laneIndex`. **Исключаются под-рёбра ВНУТРИ перекрёстка** (`isInsideIntersection`: оба конца ребра в одном union-find junction с 2+ дорогами) — иначе диагональные LANE_CHANGE рёбра крест-накрест перечеркивают перекрёсток. Перестроение — только на открытой дороге между перекрёстками.
3. **Поиск параллельных пар** (|laneIndex diff|=1, start/end в пределах 10м)
4. **Pre-compute N** для каждого ребра: `N = max(1, floor(length / 30м))`. Среднее ребро (участвующее в двух парах) получает `N = max(N_левая, N_правая)`.
5. **Разбивка** каждого ребра на N равных частей через `SubBezier`:
   - N-1 внутренних узлов с `roadGraphNodeId = UINT32_MAX`
   - Первый под-сегмент: in-place мутация ребра (p1/p2/p3/toNode/length)
   - Остальные N-1 под-сегментов: новые рёбра
   - `splitCache[eid]` = вектор из N+1 node ID: `[node0, node1, ..., nodeN]`
6. **Диагональные LANE_CHANGE рёбра** для каждого шага `i = 0..N-1`:
   - A[i] → B[i+1] (диагональ вперёд)
   - B[i] → A[i+1] (диагональ вперёд)
7. **`RebuildAdjacency()`** — полная перестройка списков смежности

```
До Stage E.5 (пара полос A и B):

  Полоса A:  [A0] ─────────────────────── [A3]
  Полоса B:  [B0] ─────────────────────── [B3]

После Stage E.5 (N=3):

  Полоса A:  [A0] ── [A1] ── [A2] ── [A3]
               ╲         ╲         ╲
                ╲         ╲         ╲       ← диагонали A[i]→B[i+1]
  Полоса B:  [B0] ── [B1] ── [B2] ── [B3]
                   ╲         ╲         ╲    ← диагонали B[i]→A[i+1]
```

**Правило «одна полоса за шаг»:** машина, прибыв в B[1] из A[0], может взять диагональ в C[2] (следующая полоса) — но не в C[1]. Это автоматически запрещает перескок через полосу за один маневр.

Стоимость в A*: `+20м` за каждое LANE_CHANGE ребро. Длина самого ребра ≈ lane_width + STEP_forward.

---

## 3. TrafficSystem — CPU/GPU pipeline

### Инициализация
```cpp
TrafficSystem::Initialize(Scene*, LaneGraph*, VehicleLibrary*)
```
Вызывается один раз. При перестройке дорог: `OnLaneGraphRebuilt()` сбрасывает флаг `m_edgesUploaded`.

### A* маршрутизация

```cpp
std::vector<LaneEdgeId> FindRoute(LaneNodeId start, LaneNodeId goal, float cruiseSpeed = 13.9f)
std::vector<LaneEdgeId> FindChainedRoute(std::vector<LaneNodeId> waypoints, float cruiseSpeed = 13.9f)
```

A* минимизирует **время в пути (секунды)**, а не расстояние. Стоимость ребра:
```
cost = edge.length / effectiveSpeed     // время свободного хода с учётом загрузки
     + maneuverPenaltySec(maneuver)      // только если TURN
     + lanePenalty / cruiseSpeed         // off-lane поворот (м → сек)
     + 2.0f                              // только если LANE_CHANGE
```
- `effectiveSpeed = freeSpeed · 1/(1 + 2·x³)`, где `x = load/capacity` — загрузка ребра (`m_edgeLoad[edgeId]`, обновляется каждый кадр в `UpdateEdgeLoad`), `capacity ≈ length/7м`. На TURN `freeSpeed = cruiseSpeed·0.45`.
- `cruiseSpeed` = `VehicleType::maxSpeed` машины (передаётся из всех call-site'ов). **Быстрая машина охотнее берёт скоростной объезд; забитое короткое ребро проигрывает длинному свободному.**
- Эвристика: `euclid(node, goal) / cruiseSpeed` (секунды, допустимая — нижняя граница, т.к. повороты/загрузка только добавляют время).

Штрафы манёвров (в **секундах**):
| Манёвр | Штраф |
|--------|-------|
| STRAIGHT | 0 |
| RIGHT | 1.0 s |
| LEFT | 2.5 s |
| U_TURN | 0 (×0.5 от времени арки) |

> **U_TURN**: время арки умножается на 0.5 — разворот всегда предпочтительнее объезда квартала, когда нужен реверс (эвристика гарантирует, что он не берётся зря). Значения в `TrafficSystem.cpp → maneuverPenaltySec` / `edgeTimeSec`.

### CPU Update (каждый кадр)
```
Update(dt):
  1. ApplyReadback()       — GPU → CPU: ТОЛЬКО speed (distanceOnEdge интегрируется на CPU)
  1b. CPU position integ.  — distanceOnEdge += speed·dt·timeScale (плавно; readback ring даёт ступеньки)
  2. HandleEdgeTransitions() — при dist >= length-0.3m: advance routeIdx, switch edge
  3. PruneDespawned()      — удаление машин DESPAWN_PENDING
  4. UpdateEdgeLoad()      — счётчик машин на ребре (для A* congestion)
     ComputeLeadVehicles() — зазор: продольно + конус + конфликт-проход + бампер
  5. BuildGPUStaging()     — pack VehicleInstanceGPU[]
  6. WriteTransform()      — обновление ECS TransformComponent
```

> **Позиция машины — CPU source of truth** (`distanceOnEdge += speed·dt·timeScale` в Update). GPU тоже интегрирует distance, но readback идёт через кольцо из `GetBufferCount()` буферов (race-free), и обратное чтение GPU-distance давало бы ступенчатое движение. Из readback берётся только `speed` (результат IDM, меняется медленно — лаг кольца незаметен). См. `traffic-cpu-position-integration` memory.

### HandleEdgeTransitions
При `distanceOnEdge >= edge.length - 0.3m`:
- Если `routeIdx + 1 < route.size()` → перейти на `route[routeIdx+1]`, `distanceOnEdge = 0`
- Если маршрут закончен → `DESPAWN_PENDING`
- Если маршрута нет → заморозить (`distanceOnEdge = length - 0.31m`)

### ComputeLeadVehicles
Зазор до лидера для IDM считается в проходы:
1. **Продольно по ребру** — группировка по `currentEdge`, сортировка по `distanceOnEdge`, `leadDistance = nextVehicle.distanceOnEdge - v.distanceOnEdge` (точный зазор вдоль дуги). Если лидера нет — `9999`.
2. **Пространственный передний конус** («горизонтальный» детект) — равномерная сетка (ячейка 22м) по мировым XZ. Для каждой машины ищется ближайшая впереди среди **всех** машин: `fwd = dot(Δ, forward) ∈ (0.3, 22м)`, поперечное `|lat| < 2.4м` (меньше шага полос ~3м), **сонаправленная** (`forward·forward > 0.25`). Берётся `min` с продольным зазором. Ловит лидера на **следующем** ребре, на **целевой полосе** при перестроении и «подрезание».
2.5. **Конфликт-проход (перекрёстки/слияния)** — тот же grid, но **противоположное** условие (`forward·forward < 0.25` — только пересекающиеся/встречные пути, которые проход 2 игнорирует). При пересечении траекторий машина с **меньшим приоритетом** получает виртуального остановленного лидера (`leadDistance=fwd, leadSpeed=0`) → IDM тормозит её до точки конфликта. Приоритет — **тотальный порядок**: STRAIGHT ≻ TURN/LANE_CHANGE, тай-брейк по `entity id` ⇒ **без дедлоков** (высшая машина в любом цикле не уступает, проезжает, разрывает конфликт). Это устраняет «проезд сквозь друг друга» на перекрёстках.
3. **Бампер-к-бамперу** — из зазора центр-в-центр вычитается длина корпуса (`CAR_LENGTH=4.5м`), чтобы машины держали дистанцию, а не накладывались.

> Позиция/курс для конуса берутся из `EvalEdge`/`EvalTangent` текущего ребра (как в `WriteTransform`). Сетка — O(N) на кадр.

### GPU Update
```cpp
UpdateGPU(CommandList cmd, float dt, float timeScale)
```
1. Если `!m_edgesUploaded`: загружает LaneEdgeGPU[] (все рёбра LaneGraph) → `g_edges`
2. Пакует `VehicleInstanceGPU[]` → `g_vehicles`
3. Dispatches `vehicle_sim_cS.hlsl` (numthreads=256)
4. Issues readback для следующего кадра

---

## 4. GPU симуляция — vehicle_sim_cS.hlsl

**Стадия пайплайна:** Compute Shader

### Входные буферы
- `RWStructuredBuffer<VehicleInstanceGPU> g_vehicles` — read-write, 64B на машину
- `StructuredBuffer<LaneEdgeGPU>          g_edges`    — read-only, 64B на ребро

### Алгоритм (IDM — Intelligent Driver Model, Treiber 2000)

```
a = a_max * (1 - (v/v0)^4 - (s*/s)^2)

s* = s0 + v*T + v*Δv / (2*sqrt(a*b))
```

Параметры:
| Константа | Значение | Описание |
|-----------|----------|----------|
| `IDM_MIN_GAP` | 2.0 m | s0 — минимальная дистанция до лидера |
| `IDM_TIME_HEADWAY` | 1.5 s | T — безопасный временной интервал |
| `IDM_DELTA` | 4.0 | Показатель свободного потока |

Флаги `VehicleInstanceGPU.flags`:
- Bit 0: `alive`
- Bit 1: `on TURN`
- Bit 2: `must_stop` (красный свет / уступи) → аварийное торможение до конца ребра

### Позиционирование
```hlsl
float t   = saturate(distanceOnEdge / edge.length);
float3 pos = BezEval3(edge, t);    // кубический безье
float  yaw = atan2(tangent.x, tangent.z); // heading в XZ-плоскости
```

---

## 5. GPU структуры данных

### VehicleInstanceGPU (64 байта)
```cpp
float posX, posY, posZ, heading;
float speed, targetSpeed, distanceOnEdge, edgeLength;
uint  edgeIndex, acceleration, braking, flags;  // (acceleration/braking как float)
float leadDistance, leadSpeed, pad0, pad1;
```

### LaneEdgeGPU (64 байта)
```cpp
float p0X, p0Y, p0Z, length;
float p1X, p1Y, p1Z, pad0;
float p2X, p2Y, p2Z, pad1;
float p3X, p3Y, p3Z, pad2;
```

### VehicleSimPushConstants (≤48 байт)
```cpp
uint  instanceCount;
float deltaTime, timeScale;
uint  edgeCount;
```

---

## 6. VehicleInstance и VehicleType

### VehicleState (CPU)
| Состояние | Описание |
|-----------|----------|
| `DRIVING` | Движение по маршруту |
| `TURNING` | На TURN-ребре |
| `BRAKING_FOR_LEAD` | IDM-торможение за лидером |
| `YIELDING` | Уступает |
| `LANE_CHANGING` | На LANE_CHANGE-ребре |
| `DESPAWN_PENDING` | Ожидает удаления |

### VehicleType (статические характеристики)
Все значения хранятся в SI (m/s, m/s²). JSON-значения конвертируются при загрузке:
- `maxSpeed` m/s (JSON: `max_speed_kmh ÷ 3.6`)
- `acceleration` m/s²
- `braking` m/s²
- `turnRadiusMin` m
- `curbWeightKg`, `fuelTankL`
- `instanceScale` — масштаб для процедурных мешей (1×1×1 для FBX)

---

## 7. Связь с RoadSDFSystem / RoadGraph

```
RoadSDFSystem::RebuildGraph()
  → VehEdge intersection detection (тесселяция VEH_TESS=10)
  → m_graph.AddNode(c.pos)
  → node.isCrossing = true     ← используется Stage A
  → edgeCrossMap для разбивки сегментов

LaneGraphBuilder::Build()
  Stage A: roadSystem.GetGraph().GetAllNodes() фильтр isCrossing==true
         → точные позиции пересечений = те же красные сферы в RoadSDFDebug
```

`RoadSDFSystem::GetGraph()` возвращает `const RoadGraph&` — доступен из билдера через заголовочный файл.

---

## 8. Полезные константы (LaneGraphBuilder.cpp)

| Константа | Значение | Назначение |
|-----------|----------|------------|
| `CLUSTER_RADIUS` | 1.5 m | Дедупликация якорей |
| `INTERSECTION_RADIUS` | 6.0 m | Группировка кластеров в junction |
| `DETECT_RADIUS` | 1.5 m | Допуск проекции кластера на безье |
| `BEZIER_PROBE_SAMPLES` | 512 | Сэмплов для `FindBezierClosestT` |
| `MIN_SUBEDGE_LENGTH` | 0.05 m | Фильтр вырожденных под-рёбер |
| `PAIR_DIST_SQ` *(E.5)* | 100 m² | Макс. смещение параллельных полос |

---

## 9. Spawn / Despawn

```cpp
// Spawn без маршрута — останется у конца ребра
Entity SpawnVehicle(int typeIndex, LaneEdgeId edgeId, float t = 0.0f);

// Spawn с готовым A*-маршрутом
Entity SpawnVehicleWithRoute(int typeIndex, const std::vector<LaneEdgeId>& route);

// Случайный spawn (5 попыток A* на машину)
uint32_t SpawnRandom(int typeIndex, uint32_t count);

// Ближайшая исходящая нода (isEntry=false) к позиции
LaneNodeId FindNearestExitNode(const XMFLOAT3& worldPos, float maxDist = 80.0f);
```

---

## 10. Пример полного flow создания маршрута

```cpp
// 1. Перестроить LaneGraph после изменения дорог
LaneGraphBuildStats s = LaneGraphBuilder::Build(roadSystem, laneGraph);

// 2. Сообщить TrafficSystem о перестройке
trafficSystem.OnLaneGraphRebuilt();

// 3. Найти стартовую ноду рядом с точкой A
LaneNodeId startNode = trafficSystem.FindNearestExitNode(posA, 80.0f);

// 4. Найти целевую ноду рядом с точкой B
LaneNodeId goalNode = trafficSystem.FindNearestExitNode(posB, 80.0f);

// 5. A* маршрут
auto route = trafficSystem.FindRoute(startNode, goalNode);

// 6. Spawn
trafficSystem.SpawnVehicleWithRoute(typeIdx, route);

// 7. Per-frame update
trafficSystem.Update(dt);
trafficSystem.UpdateGPU(cmd, dt, timeScale);
```

---

## 11. Известные ограничения

- **Смена полос** (`LANE_CHANGE`) — это диагональное безье-ребро (Stage E.5); машина едет по нему напрямую (`EvalEdge`/`EvalTangent`), как по обычному ребру. Поперечное смещение и поворот заложены в геометрию безье — отдельного blend нет. Видимый трансформ (позиция и поворот) ставит CPU `WriteTransform`; pos/heading из шейдера не читаются обратно.
- **A* не перепрокладывает маршрут** при блокировке — машина просто тормозит (IDM). Re-routing должен вызываться явно через `SpawnVehicleWithRoute`.
- **Светофоры** не реализованы. Флаг `must_stop` (bit 2) в `VehicleInstanceGPU.flags` зарезервирован под них.
- При **перестройке дорог** все машины необходимо удалить (`DespawnAll()`) до вызова `Build()`.
