# CLAUDE_CITIZENS.md — Система жителей (CitizensSystem)

> ⚠️ **ДВА БЭКЕНДА.** `CitizensSystem` — фасад над **двумя** реализациями жителей, выбор — компиляционным флагом `SOCREP_CITIZENS_INDIVIDUAL` (`CitizensTypes.h`, дефолт `1`). Подробности — раздел **«0. Два бэкенда»** ниже. **Части I и II этого документа описывают ЗАКОНСЕРВИРОВАННЫЙ legacy-бэкенд** (популяционно-флоу модель), который по умолчанию неактивен; новый индивидуальный бэкенд — раздел 0.

## 0. Два бэкенда (актуально)

`CitizensSystem` диспетчеризует между двумя моделями жителей. Оба класса компилируются; активный выбирается макросом, ветвление — `if constexpr (kUseIndividualBackend)` в фасаде.

```cpp
// CitizensTypes.h
#define SOCREP_CITIZENS_INDIVIDUAL 1   // 1 = новый индивидуальный (дефолт), 0 = legacy
static constexpr bool kUseIndividualBackend = (SOCREP_CITIZENS_INDIVIDUAL != 0);
```

| | **INDIVIDUAL (новый, дефолт)** — `AgentManager` | **LEGACY / CONSERVED** — `FlowManager` (+`AgeHistogram`) |
|---|---|---|
| Единица | `CitizenAgent` — **каждый человек = отдельный объект** | `AgeHistogram` (счётчики по годам) + `CitizenFlow` (N людей с общим progress) |
| Инстансы | **1 человек = 1 GPU-инстанс** (пока идёт) | разреженная выборка (`instanceDensity=0.01`, 100 чел = 1 ходок) |
| Движение | CPU-интеграция per-agent по `PathCache::EvalPath`, **clamp на прибытии** (без `frac`-зацикливания, без «банды») | `citizens_cS` (компьют) вдоль тесселированных путей, `frac()`-петля |
| GPU-вход | `CitizensGPU::UpdateInstancesDirect` (готовые позиции, **без компьюта**) | `CitizensGPU::UpdateGPU` (UploadPaths + GenerateInstances + dispatch) |
| Детерминизм | человек строго в одном месте/точке пути | агрегат, не индивиды |

**Общее для обоих (не дублируется):** `PathCache` (A* + `EvalPath`), `CitizensLibrary` (5 FBX-моделей по категориям), `CitizensRenderer` (один `DrawInstanced` на визуальный тип через `GetTypeRanges()`), шейдеры `citizens_vS/pS` + `ShaderInterop_Citizens.h`. **Шейдеры новый бэкенд НЕ менял** — пишет тот же `CitizenInstanceGPU` (pos/heading/visualType).

**Новый бэкенд `AgentManager`** (`citizens/AgentManager.{h,cpp}`, `CitizenAgent.h`) повторяет весь геймплей-контракт Части II (категории/возраст, расписания-календарь, рабочая сила/operability/инерция/гейт производства, старение, демография, reachability «NO ROAD», пенсионеры-wander, тест-ходоки), но на индивидах.

**Образование (реализовано в `AgentManager`).** Дети/школьники/студенты назначаются в **ближайшее** (по XZ-расстоянию, `FindNearestEducation` через `BuildingRoadConnector::GetBuildingPosition`) EDUCATION-здание своего вида (`EducationKind` из JSON `subtype`) со **свободным местом** (`education.capacity`, 0 = без лимита; `AssignEducation` заполняет ближайшие, переполнение → следующему). По расписанию своей категории (`UpdateWorkforce` диспатчит ВСЕ категории, не только WORK) идут туда пешком (`visualType` = категория → своя модель) и вечером домой. Ёмкость прокинута `OnBuildingPlaced(..., eduCapacity)`; посещаемость деривативна от агентов → отдельной сериализации не требует. **Гейта по укомплектованности учителями НЕТ** — `FindNearestEducation`/`AssignEducation` проверяют только `education.capacity` (места для учеников) и pedestrian-доступность, НИКОГДА `workersPresent`/`operating` (это отдельный adult-workforce счётчик учителей ниже) — дети идут в школу безусловно, независимо от штата.

**Reachability для образования — пешеходный граф, не автомобильный (баг, исправлено).** `FindNearestEducation` проверяет доступность через `BuildingRoadConnector::GetPedestrianNodes()` (НЕ `GetConnectedNodes()`, который возвращает узлы АВТОМОБИЛЬНОГО графа). Раньше использовалась не та функция — дом/школа, доступные только через пешеходную дорожку без автодороги поблизости, всегда считались «недостижимыми» на этапе назначения, хотя реальный путь (`PathCache`, тоже пешеходный граф) прекрасно резолвился бы. Итог — дети/школьники/студенты никогда не получали `dest` и не выходили из дома. Работники (`AssignWorkers`) этой предварительной проверки не делают — их reachability резолвится позже, на `DispatchCommuters`, через тот же `PathCache`, поэтому баг проявлялся только у образования.

**Взрослые работают в образовании (учителя).** У EDUCATION-зданий есть `workers_required` (техперсонал/generic) + `skilled_required` (учителя, quality=teacher) — обычный adult-workforce как у завода (`AssignWorkers`, бар `Staff` + `Qualified staff`). Это ОТДЕЛЬНО от учеников: у школы **три** GPU-счётчика присутствия — `gpuIndex` (generic-штат, dest=WORK), `skilledGpuIndex` (учителя, dest=WORK+skilledRole) и `eduGpuIndex` (ученики, dest=SCHOOL/KINDERGARTEN/UNIVERSITY). Все заполняются шейдером `citizens_sim_cS` по правилу «GOING && progress≥1» → присутствие считается ТОЛЬКО по факту физического прихода. (Из-за 3 индексов/здание `CitizensGPUConfig::maxWorkplaces` = 6144.)

**Пол / образование / профессии / расселение (v3-демография, `AgentManager` + `CitizensTypes`).**
- **Пол:** каждый агент — `Gender {MALE,FEMALE}` (50/50 при спавне). В городской статистике — «Мужчины/Женщины». Роды идут по **фертильным парам** (min(мужчин, женщин) среди взрослых дома, не `livesWithParents`) с шансом `kBirthChancePerCouple`/год — однополый дом или дом без свободных взрослых детей не рожает.
- **Образование (`EducationLevel {NONE,SECONDARY,HIGHER}`):** дети/школьники — NONE; при **окончании школы** (`ApplyEducationTransitions`, переход через `schoolMax`) → SECONDARY + ролл «студент vs сразу работать» (база `kStudentChance=0.20`, ×`m_studentChanceModifier` — хук под внутренние политики). Категория в student-диапазоне решается флагом `isStudent` через `ResolveCategory`, НЕ чистым возрастом. **Окончание университета** (переход через `studentMax` у студента) → HIGHER + случайная профессия из `m_universityQualifications` (пока {ENGINEER,TEACHER} равновероятно; задел под подтипы университета). Не-студент = обычный взрослый со средним, идёт работать. Seed сразу даёт ~`kStudentChance` взрослых с высшим+профессией (чтобы на старте были инженеры/учителя).
- **Профессии (`Qualification {NONE,ENGINEER,TEACHER,…}`, расширяемо):** здание в JSON объявляет `skilled_required` + `qualification`. `AssignWorkers` — 2 фазы: **A** квалиф-слоты заполняются ТОЛЬКО совпадающей профессией (teacher ≠ engineer), **B** generic-слоты — любым оставшимся взрослым (в т.ч. непристроенным профи). Флаг `CitizenAgent::skilledRole` роутит присутствие в generic- либо skilled-счётчик.
- **Расселение (`RehouseOverflow`, в начале `ReassignAll`):** дом `pop>capacity` → лишние **взрослые** переезжают в ближайший свободный жилой дом в радиусе `kRehouseRadius≈350м`; кому некуда — флаг `livesWithParents` (в статистике «Взрослые с родителями», размножаться не могут). Само-корректирующийся: флаг сбрасывается и переставляется каждый прогон.
- **Частичная эффективность:** здание работает, если пришёл **хотя бы один** сотрудник (`operating = present≥1 ‖ inertia`); выход масштабируется `GetWorkplaceProductivity = (generic+skilled present)/(required)` (см. `SetProductivityQuery`). Электростанция на инерции (никого) → полный выход.
- **Сохранения:** per-resident запись выросла с age-only до `CitizenSaveRecord{age,gender,education,qualification,isStudent,livesWithParents}` (`GetBuildingCitizens`/`RestoreBuildingCitizens`, `kSaveVersion=4`; v3-сейвы читаются с ре-деривацией полей из возраста). `skilled_required`/`qualification` — config-производные (ре-штампуются `BuildingLibrary::Instantiate` из JSON), НЕ сериализуются.

**Присутствие только по прибытию (детерминизм).** Житель в каждый момент строго в одном состоянии: дома / в пути / на месте (`AT_DESTINATION`). Счётчики рабочих/учеников/учителей растут ТОЛЬКО когда объект реально дошёл (GPU present-counter или CPU-скан `AT_DESTINATION`), а не в момент назначения. `EducationStatus.present` = прибывшие ученики.

**Свободное время взрослых (`DispatchAdultWander`/`IsAdultFreeTimeNow`).** Взрослые не блуждают бесцельно: утром идут на работу, стоят там до конца смены, вечером возвращаются. Свободное окно открывается ЧЕРЕЗ `kAdultCommuteBufferHours` после конца работы (чтобы успели дойти домой) и длится `kAdultFreeHours` — тогда они гуляют как пенсионеры (LEISURE-петля), сохраняя `CitizenAgent::job` (постоянное рабочее место); утренний гудок восстанавливает `dest=job`. Пенсионеры гуляют весь свой дневной интервал.

**«Гуляют» = ходьба по графу, НЕ визит в конкретное здание (исправлено).** `RetargetWander` раньше звал `PickRandomReachable`, который выбирал случайное здание из `m_workplaces`/`m_residentialCapacity` (в т.ч. заводы/школы) и строил путь до него — визуально пенсионер шёл ровно туда же, куда и работники/ученики. Теперь `RetargetWander` → `PickRandomWanderNode` берёт случайный узел **пешеходного графа напрямую** (`PathCache::GetPedestrianGraph()->GetAllNodes()`, тот же приём, что и у тестовых ходоков CITIZENS-вкладки, `CitizensSystem::SpawnTestWalkerAtNode`) и строит A*-путь `GetOrComputePathIdByNodes(homeNode, targetNode)` — маршрут получается «блуждающим» через реальные перекрёстки, а не целенаправленным визитом в здание. Цель хранится в новом поле `CitizenAgent::wanderNode` (НЕ `dest` — `dest` при блуждании всегда `INVALID`, чтобы гуляющий никогда не засчитывался «присутствующим» ни в одном здании). Единственное отличие от тестовых ходоков — гуляющий не зациклен навечно: в конце свободного окна (`DispatchPensionerWander`/`DispatchAdultWander(false)`) его насильно разворачивают домой обратным путём `GetOrComputePathIdByNodes(wanderNode, homeNode)`.

**Прогулка = PING-PONG «туда-обратно», НЕ frac-телепорт (исправлено).** На GPU (`kUseGpuCitizenSim`) движение считает шейдер, и раньше LEISURE-прогулка использовала флаг `CITIZEN_AGENT_LOOP` (frac-петля) — дойдя до `wanderNode` (часто это **тупик**, конец дороги), гуляющий телепортировался обратно к дому и шёл тот же путь заново («деспавн на тупике»). Теперь LEISURE-прогулка помечается новым флагом `CITIZEN_AGENT_PINGPONG` (`ShaderInterop_Citizens.h`): `progress` идёт 0..2 (0..1 туда, 1..2 назад, затем wrap), на обратном ходе `dir` инвертируется — человек **доходит до конца и разворачивается**, а не исчезает. `CITIZEN_AGENT_LOOP` оставлен только для тестовых ходоков (CITIZENS-вкладка). `COMMUTING_HOME` (возврат в конце окна) — по-прежнему одноразовый clamp-путь, не ping-pong. CPU-путь (`UpdateAgentMovement`) разворачивает явно (reach wanderNode → обратный путь), как и раньше.

> **ПРАВИЛО UI:** любой статистический параметр жителей (население, штат, посещаемость, коммьютеры и т.п.) в окне здания показывается **прогресс-баром** (`GameUI::MetricKind`), а не текстом. Текст — только для качественных подписей (Kind/Status). Фасадные методы `GetWorkforceStatus`/`GetResidentialCommuters`/`IsWorkplace`/`ComputeStats`/`ComputeBuildingStats`/`SettleResidents`/… роутятся на активный бэкенд — UI (`GameUI`) их не различает.

**Сохранения (rebuild-on-load):** население пишется **по мировой позиции дома** в секции `citizens` (`GetBuildingPopulation`/`RestoreBuildingPopulation`, `kSaveVersion=3`); `PostLoadRebuild` ре-регистрирует ВСЕ здания в системе жителей (раньше не делалось!) и восстанавливает жителей ближайшему дому. Детали — [CLAUDE_SAVES.md](CLAUDE_SAVES.md).

**GPU-зеркало: НЕ дёргать полный ребилд из `ReassignAll` (баг «ходьба по кругу», исправлено).** `WriteAgentToGpu` всегда пишет `progress=0` — это правильно для агента, которого только что реально отправили в путь, но КАТАСТРОФИЧНО, если вызвать его для агента, который уже неделю идёт/присутствует: он визуально телепортируется обратно к началу пути и «стартует» заново. `MarkGpuRebuild()` (полный ре-врайт ВСЕХ агентов) обязателен только когда реально меняется размер/порядок `m_agents` (добавление/удаление жителей — `SeedPopulation`/`RestoreBuildingPopulation`/`UnregisterBuilding`, они дёргают его сами) или когда `CitizensGPU::ResetGpuPaths()` физически стёр буфер тесселяции (`OnGraphRebuilt`, дёргает сам). **`AgeOneYear()` дёргает ребилд ТОЛЬКО если население реально изменилось** (были смерти/рождения — сдвиг индексов); в год без смертей/рождений (частый случай в стабильном городе) индексы `m_agents` не меняются, поэтому ребилд пропускается и переписываются лишь те агенты, у кого сменилась категория/visualType (`WriteAgentToGpu(idx)`) — все остальные, кто идёт, сохраняют GPU-`progress`. Раньше `AgeOneYear` дёргал `MarkGpuRebuild()` КАЖДЫЙ год → на быстром старении/`Mon/s` все ходоки визуально «стартовали заново» каждый год (баг «деспавн-респавн по кругу»).

**Смена категории при старении → сброс устаревшего назначения (исправлено).** `AssignWorkers`/`AssignEducation` перераспределяют только `AT_HOME`-агентов, а `DispatchCommuters` диспатчит по `destType` БЕЗ учёта категории. Поэтому ребёнок, повзрослевший до школьника (`CHILD→SCHOOLCHILD`), сохранял `job/dest/destType = kindergarten` и утренним гудком «CHILD» продолжал ходить в детсад вечно. Фикс: `ReassignAll` первым делом зовёт `ClearStaleAssignments()` — для КАЖДОГО жителя сверяет `ExpectedCategoryForJob(a.job)` с `a.category`; при расхождении (перешёл границу возраста / здание-`job` исчезло) обнуляет `job/dest/destType/pathId/skilledRole` и ставит `AT_HOME`, чтобы тот же прогон переназначил его по НОВОЙ категории. Дёшево: no-op для всех, у кого категория совпадает с работой (срабатывает только в год перехода). То же чинит `ADULT→PENSIONER` (сбрасывает работу → уходит гулять) и `STUDENT→ADULT` (универ → работа).

**Негативный кеш путей (спам «No path» + O(N²) A* каждый кадр — исправлено).** `PathCache::Path` получил флаг `unreachable`: если A* не нашёл маршрут между парой узлов (рассоединённые компоненты пешеходного графа), результат кешируется как «недостижимо» и НЕ пересчитывается на каждый запрос. Раньше `valid=false` означало сразу и «инвалидирован, пересчитай», и «недостижимо» — недостижимые пары гнали A* + Warning-лог КАЖДЫЙ кадр (сотни строк `[PathCache::ComputePath] No path…`). Негативный кеш сбрасывается целиком в `OnGraphRebuilt` (топология сменилась → пара снова достойна попытки). Логи провала A* и успешных пар убраны под `g_debugLoggingEnabled`. **Важно:** это устраняет спам/нагрузку, но НЕ делает недостижимое достижимым — если житель реально не может дойти (дом на изолированном «островке» пешеходного графа), он остаётся дома. Реальная достижимость зависит от связности пешеходного графа (тротуары вдоль дорог + нарисованные дорожки + переходы). **Концы нарисованных тропинок теперь T-образно врезаются в ближайшее ребро графа через расщепление** (`RoadSDFSystem::InjectPedestrianSegmentEdges` → `attachEndpoint`, радиус ~6 м) — раньше конец тропинки, упёртый в СЕРЕДИНУ ребра тротуара, не находил там ноды (`FindNearestNode(2 м)`) и не расщеплял ребро → тропинка (и присоединённая к ней школа) висела изолированным островком; X-детектор пересечений такой T-стык тоже игнорирует (нужно пересечение внутренностей ОБОИХ рёбер). См. [CLAUDE_ROADSDF.md](CLAUDE_ROADSDF.md). **`ReassignAll()` больше НЕ вызывает `MarkGpuRebuild()`** — каждая реальная смена состояния (диспетч AT_HOME-агента) уже сама пишет свой индекс через `WriteAgentToGpu`/`Dispatch*`, так что бланковый ребилд был не нужен и лишь портил всех, кто уже был в пути, при КАЖДОМ размещении здания/правке населения/смене оборудования — именно поэтому на первом (самом «строительном») дне ходоки визуально «зацикливались»/дёргались обратно домой.

**GPU-заливка: ТОЛЬКО изменённые индексы, НЕ диапазон `[min,max]` (баг «постановка здания телепортирует всех домой» — исправлено).** `WriteAgentToGpu` всегда пишет в зеркало `progress=0` (живой прогресс держит GPU). Раньше `SyncToGpu` заливал непрерывный диапазон `[dirtyLo,dirtyHi]` — при частичном ре-диспатче (напр. постановка ОДНОГО здания диспатчит разрозненное подмножество) диапазон накрывал идущих агентов, которых НЕ передиспатчили, и их живой GPU-`progress` затирался нулём из зеркала → они телепортировались в начало пути (домой) + счётчик присутствия (штат завода/школы/электростанции) обнулялся. Фикс: зеркало копит **список изменённых индексов** `m_gpuDirty`; `SyncToGpu` сортирует+дедупит его и заливает только эти агенты, слипая соседние в непрерывные раны. Утренний гудок (диспатч всей категории) → один большой ран; постановка здания → несколько мелких. Идущие мимо агенты не трогаются и сохраняют прогресс.

**Вместимость образования — строгий cap по стоячему `job` (баг «120 детей в садик на 60 мест» — исправлено).** `AssignEducation` раньше считал занятость `eduEnrolled` только по агентам «в пути» (`state != AT_HOME`), а назначал всех `AT_HOME` заново — но в GPU-sim ученик после диспатча НИКОГДА не возвращается в `AT_HOME` на CPU, а назначенный-но-ещё-дома не попадал НИ в один подсчёт, и садик переполнялся. Фикс: `eduEnrolled` пересчитывается по стоячему `job` у ВСЕХ агентов (совпадает ли `ExpectedCategoryForJob(job)` с категорией), а назначаются только те, у кого `job == INVALID` (нет места). Занятость видна ровно один раз на место → жёсткий cap. Уже устроенный ученик место сохраняет (без пере-оптимизации к более близкой школе — исключает churn и переполнение).

**Расписание = ТОЧНО как в UI-диаграмме (сдвиг «+1 час» убран).** `kCommuteBufferHours` теперь `0` (было `1`): окно прогулки = `[workEnd, workEnd+restHours]`, «домой спать» ровно в `workEnd+restHours` — совпадает со «Sleep»-границей day-shape диаграммы (раньше буфер сдвигал возврат домой на час позже: «сон с 22:00, а домой в 23:00»). Плюс **утренний гудок восстанавливает `dest=job` для ВСЕХ категорий** (не только взрослых): гуляющий (`destType=LEISURE`) на момент старта учёбы/работы теперь возвращается на свой маршрут, а не продолжает гулять («утром вместо школы гуляют, потом идут домой» — фикс). UI календаря: 3 слайдера заменены на **перетаскиваемый day-shape MultiSlider** (как возрастные пороги демографии) — 3 ручки = wake / work-end / rest-end, `workHours`/`restHours` выводятся из промежутков.

**`GetResidentsAtHome(building)`** (`AgentManager`/фасад `CitizensSystem`) — количество жителей дома **физически СЕЙЧАС** (`state == AT_HOME`), отдельно от общего `Population` (total). Поскольку каждый житель — отдельный агент строго в одном состоянии, это прямой подсчёт без риска «клонирования»: как только человек уходит на работу/учёбу, он перестаёт считаться «дома» автоматически. UI: вторая прогресс-полоса **«At home»** в окне жилого дома, сразу под `Population`.

### GPU-симуляция (под-режим индивидуального бэкенда, `SOCREP_CITIZENS_GPU_SIM`, дефолт 1)

Внутри индивидуального бэкенда вся **per-frame** работа вынесена на GPU (цель — миллионы). Флаг `SOCREP_CITIZENS_GPU_SIM` (`CitizensTypes.h`): `1` = GPU-симуляция, `0` = CPU-эвал (`BuildInstances`/`UpdateInstancesDirect`, fallback/отладка). `kUseGpuCitizenSim = kUseIndividualBackend && SOCREP_CITIZENS_GPU_SIM`.

| | GPU-sim (дефолт) | CPU-эвал (`=0`) |
|---|---|---|
| Движение/позиция | `citizens_sim_cS` (per-agent, clamp/frac) | CPU `UpdateAgentMovement` + `PathCache::EvalPath` |
| Видимость/сборка | GPU-компакция (atomics) `citizens_sim/args/scatter_cS` → `DrawInstancedIndirect` на тип | CPU `BuildInstances` + sort + `UpdateInstancesDirect` |
| Укомплектование | GPU-счётчик `g_workplacePresent` → readback-ring → `ConsumeStaffingFromGpu` | CPU-скан `AT_DESTINATION` |
| LOD | distance-cull в шейдере (`lodFarDist`, дальние не рисуются; sim/staffing всё равно считаются) | нет |
| Масштаб | миллионы (`maxAgents`, дефолт 5M; ~640МБ VRAM) | сотни тысяч |

**Конвейер (3 dispatch'а/кадр, `CitizensGPU::SimulateAndCompact`):** `citizens_sim_cS` (продвинуть progress, эвал позиции/heading, LOD, счёт по типам, staffing-atomic) → `citizens_args_cS` (префикс-суммы → `g_typeBase` + indirect `g_drawArgs` (RAW) + сброс курсоров) → `citizens_scatter_cS` (компакция видимых в пер-типовые сегменты). Рендер — `DrawInstancedIndirect` на визуальный тип (`citizens_gpu_vS` добавляет `g_typeBase[visualType]`). Шейдеры: репо WickedEngine `shaders/citizens_{sim,args,scatter}_cS.hlsl`, `citizens_gpu_vS.hlsl`, `+ShaderInterop_Citizens.h` (`AgentGPU`).

**CPU `AgentManager` = только решения.** Держит `m_agents` (CPU) + `m_agentsGPU` зеркало (1:1). На смене решения (спавн/гудок/реассайн) пишет `WriteAgentToGpu(i)` (резолвит путь через `CitizensGPU::EnsureGpuPath` — пути дедупятся по `pathId`, буфер мал) + dirty-диапазон; `SyncToGpu(cmd)` заливает дельту перед dispatch'ами. Движения/`BuildInstances`/CPU-скана штата **нет**. `ConsumeStaffingFromGpu` читает present-счётчик (1–2 кадра задержки). Гудки — батч-фронты (2×/день), редкие O(N) аплоады (хитч, не падение FPS). **Камера** прокидывается `CitizensSystem::SetCameraEye` (LOD).

**Ключевая модель состояний (GPU):** агент `ACTIVE` пока идёт; `GOING` = путь к назначению (для staffing-present при `progress≥1`); `LOOP` = пенсионеры/тест-ходоки (frac, всегда видимы). «Прибыл на работу» = `GOING`+`progress≥1` (невидим, но в present-счётчике). Дневной цикл — 2-фазный тоггл на гудках (нет per-agent сигнала прибытия с GPU).

**Чтобы вернуть legacy:** `SOCREP_CITIZENS_INDIVIDUAL` → `0` + ребилд. **CPU-путь индивидов:** `SOCREP_CITIZENS_GPU_SIM` → `0`. Файлы legacy помечены `// [LEGACY / CONSERVED ...]`.

---

## Обзор (ЗАКОНСЕРВИРОВАНО — legacy population/flow backend)

`CitizensSystem` — фасад над подсистемой жителей. Жители — это **GPU-инстансы** (не одна ECS-сущность на человека, в отличие от машин), анимируемые compute-шейдером вдоль кэшированных путей по **пешеходному графу**.

```
FlowManager (потоки здание→здание)        PathCache (A* по пешеходному графу)
        \                                  /
         CitizensSystem::UpdateGPU → CitizensGPU (инстансы + compute citizens_cS)
                                              ↓
                              CitizensRenderer (инстансинг FBX-моделей)
                                              ↑
                                       CitizensLibrary (FBX-модели по образцу VehicleLibrary)
```

**Файлы:**
- `src/headers/world/systems/CitizensSystem.h` + `.cpp` — фасад
- `src/headers/world/systems/citizens/` — `FlowManager`, `PathCache`, `CitizensGPU`, `CitizensGPUConfig`, `CitizensTypes`, `CitizensLibrary`, `CitizenSpawnTool`, `AgeHistogram`
- `src/headers/world/systems/rendering/CitizensRenderer.h` + `.cpp`
- Шейдеры (репо WickedEngine): `shaders/citizens_vS.hlsl`, `citizens_pS.hlsl`, `citizens_cS.hlsl`, `shaders/ShaderInterop_Citizens.h`

---

## 1. Инициализация

```cpp
void Initialize(Scene*, CalendarSystem*, RoadGraph* roadGraph,
                RoadGraph* pedestrianGraph, BuildingRoadConnector*);
```

- `PathCache.Initialize(roadGraph)` + `SetPedestrianGraph(pedestrianGraph)` — **жители ходят по пешеходному графу** (`RoadSDFSystem::GetPedestrianGraph()`), а не по дорожному.
- `FlowManager.Initialize(calendar)` + connector + pathCache.
- `CitizensGPU.Initialize` (буферы инстансов/путей, compute citizens_cS).
- **`CitizensLibrary.Initialize` + загрузка моделей** (`resources/models/citizens/*.fbx`, fallback — процедурный бокс-человек).
- `CitizensRenderer.Initialize(&gpu, &library)`.

Вызывается из `GameState::CitizensSystemInit()` (после `BuildingRoadConnectorInit`). Сразу после — создаётся `CitizenSpawnTool`.

---

## 2. CitizensLibrary — FBX-модели (зеркало VehicleLibrary)

Загружает визуальные типы жителей из FBX, мержит сабмеши в **де-индексированный** вертекс-буфер `CitizenVertex` на тип. До `VISUAL_TYPE_COUNT = 8` типов.

```cpp
struct CitizenModelType {
    std::string             name;
    wi::graphics::GPUBuffer vertexBuffer;          // де-индексированный CitizenVertex (SRV)
    uint32_t                vertexCount = 0;
    int                     albedoDescriptor = -1; // bindless SRV index, -1 = палитра
    bool                    isProcedural = false;
};

int LoadOrFallback(name, fbxPath, targetHeightM, fallbackColor);
int LoadProceduralPerson(name, heightM, color);
```

**Отличие от VehicleLibrary:** машины — одна ECS-сущность на инстанс (общий меш). Жители — GPU-инстансинг, поэтому библиотека отдаёт **де-индексированный вертекс-буфер** (pos/normal/uv по `SV_VertexID`), а не `MeshComponent`.

**`BuildVertsFromFBX`:** импорт FBX → `Merge` в `m_prefabScene` → bake вершин в root-relative пространство (с winding-flip при negative determinant) → **нормализация к росту** (scale к `targetHeightM`, ноги в y=0, центр по XZ) → albedo-дескриптор из первого материала с BASECOLORMAP.

Fallback `LoadProceduralPerson` — бокс-человек ~0.4×0.3×высота, ноги в y=0, `albedoDescriptor=-1` (палитра в PS).

---

## 3. CitizensGPU — инстансы и compute

### CitizenInstanceGPU (64 байта, зеркало ShaderInterop_Citizens.h)

```cpp
float posX, posY, posZ;
float progress;            // 0..1 вдоль пути
uint  pathNodeOffset, pathNodeCount;
float pathTotalLength;
uint  instanceSeed, visualType;   // visualType 0..7 → модель
float speed, lateralOffset;
float heading;             // yaw (радианы) — пишется compute, читается VS
float padding[4];
```

### UpdateGPU

```cpp
void UpdateGPU(cmd, dt, gameTimeScale, const std::vector<CitizenFlow>& flows, const PathCache&);
```

1. `UploadPaths` — тесселяция Безье каждого ребра (`BEZIER_TESS=8`) → `g_pathNodes`.
2. `GenerateInstances` — на каждый flow `count·instanceDensity` инстансов; `visualType = Hash(i*31) % 8`; стартовая позиция через CPU Безье-эвал.
3. **Сортировка `m_stagingInstances` по `visualType`** + расчёт `m_typeRanges[8]` (`{baseInstance, count}`) → `GetTypeRanges()`.
4. Upload + dispatch `citizens_cS` (256 threads): движение по `progress`, лат-офсет, `heading = atan2(dir.x, dir.z)`.

> **Важно:** реальное продвижение жителей даёт `flow.progress` (advances в `FlowManager`/тест-цикле), GPU re-seed'ит инстансы каждый кадр от `flow.progress`. Compute добавляет суб-кадровое смещение + heading.

---

## 4. CitizensRenderer — пер-типовой инстансинг FBX

```cpp
void Render(cmd):
    bind instance SRV @ t10
    for vt in [0..8):
        range = gpu.GetTypeRanges()[vt]; if (range.count==0) continue
        type = library.GetType(vt % libCount)
        bind type.vertexBuffer @ t11
        PushConstants{ albedoTextureIndex, instanceOffset = range.baseInstance }
        DrawInstanced(type.vertexCount, range.count, 0, 0)
```

PSO: `il=nullptr` (вершины из SRV), TRIANGLELIST, reversed-Z depth. Если библиотека пуста — рендер пропускается (всегда есть ≥1 процедурный тип).

**Смещение инстанса через push-constant** (`instanceOffset`), т.к. `SV_InstanceID` в D3D12 НЕ учитывает `StartInstanceLocation` — поэтому `DrawInstanced(..., startInstance=0)`, а VS делает `g_instances[iid + push.instanceOffset]`.

### Шейдеры

| Шейдер | Изменение |
|---|---|
| `citizens_cS.hlsl` | Пишет `inst.heading = atan2(dir.x, dir.z)` |
| `citizens_vS.hlsl` | Читает `g_vertices` (t11) по `SV_VertexID`, поворот вокруг Y по `heading`, сдвиг в `inst.pos` |
| `citizens_pS.hlsl` | Если `albedoTextureIndex >= 0` → `bindless_textures[...].Sample(sampler_linear_wrap, uv)`, иначе палитра по `visualType` |
| `ShaderInterop_Citizens.h` | `CitizenVertex {pos,normal,uv}` (32B), `CitizensRenderPushConstants {albedoTextureIndex, instanceOffset}` |

> После правки шейдеров нужна их рекомпиляция (сборка через IDE).

---

## 5. Тестовые режимы (CitizenSpawnTool + вкладка CITIZENS)

### PathCache: маршрут по узлам

```cpp
// A* по пешеходному графу между двумя ЯВНЫМИ узлами (для тест-ходоков).
uint32_t GetOrComputePathIdByNodes(uint32_t startNode, uint32_t endNode);
```

### CitizensSystem: тест-API

Синтетические `CitizenFlow` (`m_testFlows`) домешиваются к реальным потокам в `UpdateGPU` (`m_combinedFlows`). `Update(dt)` продвигает их `progress` (~1.4 м/с, зацикленно).

```cpp
uint32_t FindNearestPedestrianNode(worldPos, maxDist = 30);
bool     SpawnTestWalkerAtNode(uint32_t startNode);   // A* к случайному достижимому узлу
void     SpawnTestWalkerAtCursor(worldPos);
void     SpawnRandomTestWalkers(int count);
void     ClearTestWalkers();
size_t   GetTestWalkerCount();
```

### CitizenSpawnTool (курсорный)

По образцу `VehicleSpawnTool`: `UpdateCursor` снеппит к ближайшему узлу пешеходного графа, `HandleClick` → `SpawnTestWalkerAtNode`. Гизмо — зелёная сфера на snap-узле.

### UI: вкладка CITIZENS (`ToolTab::CITIZENS`, TAB_COUNT=12)

Панель `m_uiCitizensWnd`:
- **Spawn @ cursor** — тогглит `CitizenSpawnTool` (ЛКМ по карте спавнит ходока).
- **Random walkers (N)** — слайдер N + спавн случайных маршрутов по пешеходному графу.
- **Clear walkers** — удаляет тест-потоки.

Тесты проверяют взаимодействие жителей с **дорогами** (пешеходный граф вдоль дорог), **зданиями** (реальные потоки `FlowManager`) и **пешеходными дорожками** (рисованные SDF-сегменты → центрлайн-рёбра графа).

### GameState

```cpp
std::unique_ptr<socrep::citizens::CitizenSpawnTool> m_citizenSpawnTool;
void HandleCitizenSpawnToolInput();   // вызов в Update при активном туле
// DrawDebug — в Render(); деактивация — в GameUI::SetActiveTab (deactivate-all блок)
```

---

## 6. Связь с дорогами / пешеходным графом

- Пешеходный граф (`RoadSDFSystem::m_pedestrianGraph`) автогенерируется параллельно дорогам + дополняется **пешеходными дорожками** (SDF-подтип, см. [CLAUDE_ROADSDF.md](CLAUDE_ROADSDF.md)).
- При изменении дорог `m_onGraphChanged` → `CitizensSystem::OnRoadChanged(center, radius)` → `PathCache::InvalidateArea` → активные потоки перепрокладываются на следующем тике.
- `OnBuildingPlaced` / `OnBuildingRemoved` → `FlowManager` регистрирует residential/workplace и распределяет потоки.

---

## 7. Известные ограничения (v1)

- Текстуры жителей: PS сэмплит первый albedo из FBX (bindless), иначе палитра по `visualType`. Multi-material per-mesh текстурирование и JSON-override — будущая доработка.
- Тест-ходоки зациклены (`progress` wrap), не деспавнятся по достижении цели.
- `instanceDensity` (0.01) переводит `flow.count` в число инстансов (count=100 → 1 ходок).

---

# ЧАСТЬ II — Полная симуляция жизни и работы граждан (v2)

Этот раздел описывает систему **после** интеграции категорий, возраста, календаря-расписаний и рабочей силы в производственную цепочку. Часть I выше описывает GPU-визуализацию (рендер ходоков) — она **отдельна** от демографо-экономической модели ниже и пока соединена с ней слабо (см. «Нефункционально»).

## II.1. Карта систем и поток данных

```
                 CalendarSystem (время, дни недели, расписания по категориям)
                        │ время суток / рабочий день / рабочие часы (ADULT)
                        ▼
BuildingLibrary (JSON) ──placed──► BuildingComponent{workersRequired, workerInertiaDays}
   resources/config/buildings.json          │
                        ┌───────────────────┘ OnBuildingPlaced(type, capacity, inertiaDays)
                        ▼
CitizensSystem ── m_ageRanges ──► FlowManager
   ├─ AgeHistogram на жилое здание (возраст по годам 0..100)
   ├─ ComputeStats / ComputeBuildingStats (демография по категориям)
   ├─ UpdateWorkforce(dt)  ← КАЖДЫЙ КАДР: раздаёт взрослый пул по рабочим местам
   │     → WorkplaceInfo{workersPresent, operating, lastStaffedDay, inertiaDays}
   └─ IsWorkplaceOperating(entity)
                        │  (через лямбду-запрос)
                        ▼
ResourceDistributionSystem::UpdateBuildingStock
   m_canOperate(entity)?  → если нет: здание НЕ потребляет вход и НЕ производит выход в этот тик
```

Ключевая идея интеграции: **производство (`ResourceComponent`) гейтится булевым запросом операбельности**, который вычисляется системой жителей из календаря и наличия взрослых.

## II.2. Граждане: категории и возраст

- **5 категорий** `CitizenCategory` (CitizensTypes.h): `CHILD, SCHOOLCHILD, STUDENT, ADULT, PENSIONER`. Порядок — контракт (== `visualType` == порядок загрузки моделей).
- **Возрастные пороги** настраиваемые: `CitizenAgeRanges{childMax=7, schoolMax=18, studentMax=24, adultMax=55}`. `CategoryFromAge(age, ranges)`. Редактируются мультислайдером в окне **CIT** (второй тулбар) — границы двигаются, люди мгновенно перетекают между категориями в статистике.
- **Хранение возраста:** `AgeHistogram` (массив `countByYear[0..100]`) на каждое жилое здание (`FlowManager::m_ageHistograms`). Индивидуальных сущностей-людей нет — это популяционная (гистограммная) модель.
- **Старение:** `CitizensSystem::Update` ловит смену игрового года (`m_lastCalendarYear` vs `calendar->GetYear()`) → `FlowManager::AgeOneYear()` (сдвиг гистограммы + смертность по возрастной кривой + рождения ~1.5%). Категории людей меняются по мере роста возраста.
- **Статистика:** `ComputeStats()` (город) и `ComputeBuildingStats(entity)` (здание) — total, по категориям, средний возраст, средний по категории. Источник — сумма/одно `AgeHistogram` + текущие `m_ageRanges`.

## II.3. Календарь и расписания

- **Время:** `CalendarSystem` — `m_timeOfDay` (0..24), день/месяц/год, сезон, `m_timeScale`. `hoursPassed = dt * timeScale / 3600` за кадр.
- **Дни недели:** `DayOfWeek()` (0=Пн..6=Вс), `IsWeekendDefault` (Сб/Вс). `GetAbsoluteDay()` / `GetGameDayFractional()` — монотонный номер дня (для инерции/таймингов).
- **Расписания по категориям:** `CategorySchedule{workStartHour, workHours, restHours, dayOverrides}`, массив `m_schedules[5]` (индекс = категория). `IsWorkingDay(cat,y,m,d)` = override по дате ИЛИ дефолт (не выходной Сб/Вс).
- **UI окна календаря** (кнопка Calendar под миникартой): сетка месяца (ЛКМ — toggle рабочий/выходной, ПКМ — меню Study/Work day / Day off / Auto), навигация [текущий месяц .. +1 год], прошедшие дни неактивны; ComboBox категории; слайдеры рабочих/часов отдыха (для детей/школьников/студентов подписи «Study», для взрослых/пенсионеров «Work»).
- **Часы отдыха ограничены остатком суток (исправлено, `GameUI::RefreshCalendarHourControls`).** Слайдер «Rest hours» раньше имел фиксированный `vmax=24` независимо от `workHours` — можно было выставить, например, 12ч работы + 20ч отдыха (сумма 32 > 24), и «Sleep» (`24 - workHours - restHours`) тихо обрезался до 0 через `std::max(0, …)`, маскируя переполнение. Теперь `vmax` слайдера отдыха пересчитывается динамически как `24 - workHours` при каждом рефреше (смена рабочих часов/категории), а сохранённое значение `restHours` тоже подрезается, если рабочий блок вырос и «съел» часть бюджета отдыха. Модель: сначала распределяется рабочее время (как раньше), затем ОСТАТОК суток слайдер делит между «Rest» и подразумеваемым «Sleep» — сумма никогда не может превысить 24ч.
- **Скорость времени:** ряд кнопок — Pause/Slow/Fast (cap 3600), и экстра-скорости **Day/s** (~1 игровой день/реальную сек) и **Mon/s** (~1 месяц/сек, для теста старения).

## II.4. Рабочая сила и работа предприятий — ГЛАВНАЯ ИНТЕГРАЦИЯ

**Параметр зданий (JSON):** `workers_required` (взрослых нужно для работы; 0 = без персонала) и `worker_inertia_days` (сколько дней работать без людей — только электростанция). Парсятся `BuildingLibrary` → `BuildingComponent.workersRequired/workerInertiaDays` → передаются в `FlowManager::RegisterWorkplace(type, workersRequired, inertiaDays)`.

**Рабочая сила зависит от установленного оборудования.** У `EquipmentPreset` (JSON `resources.equipment[]`) есть свои `workers_required` / `worker_inertia_days` (`-1` = наследовать базовые значения здания). `BuildingLibrary::InstallEquipment` штампует штат комплекта в `BuildingComponent` и через `SetWorkforceChangedCallback` зовёт `GameState`, который **пере-регистрирует workplace** (`CitizensSystem::OnBuildingPlaced` → `RegisterWorkplace`) под новый штат. Снятие комплекта (idle) → 0 работников. Значение сериализуется (`BuildingComponent::workersRequired`), поэтому выбор переживает сейв. Тяжёлая линия = больше людей, лёгкая = меньше (пример — `processing_plant` в `buildings.json`: coal 6, gold/iron 5, copper 4, lime 3).

**Назначения (`AssignWorkers`, в `ReassignAll`):** взрослые из домов назначаются на рабочие места **критичные-первыми** (электростанция с инерцией) детерминированно; на каждое назначение создаётся WORK-поток `home→workplace` в `AT_HOME` с `pathId` по пешеходному графу + флагом `reachable`. `ReassignAll` вызывается при застройке/сносе (`CitizensSystem::OnBuildingPlaced/Removed`).

**Дневной цикл коммьюта (edge-triggered, КАЖДЫЙ день):** `UpdateWorkforce` ловит фронты рабочего окна ADULT (`IsAdultWorkTimeNow`, `m_wasWorkTime`):
- **Утренний гудок** (окно открылось) → `DispatchWorkersToWork`: каждый WORK-поток `AT_HOME` разрешает путь `home→work` (`GetOrComputePathId`) и идёт `COMMUTING` (видимый ходок). Дошёл (`UpdateFlowStates`: `progress≥1`) → `AT_DESTINATION`.
- **Вечерний гудок** (окно закрылось) → `DispatchWorkersHome`: `COMMUTING/AT_DESTINATION` → `COMMUTING_HOME` по обратному пути `work→home` (форвард-прогресс, корректный heading) → дошёл → `AT_HOME`. Вечерний возврат **визуализируется**.
- Пути разрешаются только на фронтах (не каждый кадр) → дёшево, нет спама. Застройка в рабочее время → `ReassignAll` сразу зовёт `DispatchWorkersToWork`.

**НЕТ ТЕЛЕПОРТА / reachability:** если пешеходного пути `home→work` нет, поток остаётся `AT_HOME` (`reachable=false`), на работе не считается. Рабочее место: `workersReachable` = Σ count достижимых назначений; `roadBlocked = (assigned > workersReachable)` → в окне статус **«NO ROAD (can't reach work)»**.

**Арриваль-стаффинг (каждый кадр, дёшево):** `workersPresent[wp] = Σ count` WORK-потоков в `AT_DESTINATION` (дошедшие, НЕ пул). `staffedNow = workersPresent >= workersRequired`. `operating = staffedNow || (inertiaDays>0 && dayNum-lastStaffedDay<=inertiaDays)`. Завод набирает штат по мере прихода и теряет вечером.

**Окно жилого дома — «где сейчас жители»:** `GetResidentialCommuters(res)` → список `{workplace, count, state, reachable}`; UI показывает по **имени** здания: `4 @ Coal Mine - working / commuting / returning / home / NO ROAD`. (Тестовые кнопки «Add/Request citizens» удалены.)

**Гейт производства (единый запрос `GameState::IsBuildingOperable(e)`):** `= building.isActive && CitizensSystem::IsWorkplaceOperating(e)`. Один и тот же запрос инъектируется в **обе** системы — `ResourceDistributionSystem::SetOperabilityQuery(λ)` (заводы) и `MineralSystem::SetOperabilityQuery(λ)` (шахты). В `UpdateBuildingStock` неоперабельное здание пропускается → не потребляет вход и не производит выход. Запас (stock) сохраняется и продолжает развозиться сетью.

**Состояние производства (`ResourceComponent::opState`, enum `ProductionState`):** перевычисляется КАЖДЫЙ кадр в `UpdateBuildingStock` → мгновенно реагирует на подключение инфраструктуры/смену смены:
- `STOPPED` — не работает: off-switch / нет людей / ночь / отключено от сети.
- `PENDING` — **есть люди и здание операбельно, но не хватает входных ресурсов** (ждёт поставки). Это и есть «электростанция укомплектована, но нет угля».
- `WORKING` — производит в этот тик (или источник без входов).

Окно здания (`[Workforce] → Status:`) читает `opState` → показывает `WORKING / RUNNING (inertia) / PENDING (no resources) / STOPPED / OFF`. Окна обновляются **каждый кадр** (без троттлинга), поэтому статус мгновенный.

**Гейт шахты:** `MineralSystem::Update` пропускает `ProcessMiningSite`, если `m_operabilityQuery(site.linkedBuilding)` ложен → шахта **добывает только когда укомплектована** (как заводы). `MiningSite.linkedBuilding` проставляется во всех трёх `AttachBuilding*`. Уже добытая руда в буфере продолжает развозиться логистикой.

**Поведение, которое из этого вытекает:**
- Завод работает **только днём в рабочие часы и только если хватило взрослых**. Ночью — стоп.
- Если взрослых меньше, чем сумма `workers_required` — часть заводов простаивает (электростанция получает людей первой).
- **Электростанция** благодаря `worker_inertia_days=3` продолжает работать ночью и несколько дней при нехватке людей, но если её не укомплектовать дольше инерции — останавливается.
- Пометка дня «выходным» для взрослых в календаре → в этот день заводы не работают (электростанция — на инерции).

**Текущие значения JSON** (модест, под тест с одним домом): power 4 (+inertia 3), mine/gold_factory/processing/enrichment/refinery по 4. Меняются в `resources/config/buildings.json`.

## II.5. Тест-инструменты

- **Окно жилого здания:** ComboBox категории + «Seed 20 (replace)» → `SeedBuildingPopulation` (заполняет `AgeHistogram` возрастами категории/смесью) + `ReassignAll`. Показывает разбивку по категориям, средний возраст, «Working/Unemployed».
- **Окно производства:** блок `[Workforce]` — `Workers: present/required`, `Status: WORKING / RUNNING (inertia) / PENDING (no resources) / STOPPED / OFF` (читается из `opState`), строка инерции.
- **Окно CIT** (второй тулбар): городская демография + мультислайдер возрастных порогов.
- **Скорость Mon/s:** прокрутить годы и увидеть старение/смену категорий.

## II.6. Что РАБОТАЕТ (функционально)

- Категории по возрасту, настраиваемые пороги, живой пересчёт демографии.
- Старение населения по игровым годам (сдвиг + смертность + рождения).
- Календарь: дни недели, выходные/рабочие дни по категориям (+override дат), рабочие/часы отдыха.
- **Только взрослые работают**; гейт производства по укомплектованности + рабочим часам + рабочему дню; ночная остановка; инерция электростанции.
- **Реальный дневной цикл коммьюта (edge-triggered, каждый день).** Утром ходоки идут из дома на работу (`COMMUTING`), вечером — обратно домой (`COMMUTING_HOME` по обратному пути, корректный heading). Оба направления визуализируются. `workersPresent` = Σ count дошедших (`AT_DESTINATION`), **а не мгновенный пул** → завод набирает штат по мере прихода, теряет вечером (электростанция — на инерции). Детали — II.4.
- **Reachability (нет телепорта).** Нет пешеходного пути → житель остаётся дома, рабочее место показывает «NO ROAD (can't reach work)».
- **Окно жилого дома** показывает текущее местоположение работников по имени здания (`4 @ Coal Mine - working`).
- **Шахты гейтятся рабочей силой** (`MineralSystem` слушает тот же `IsBuildingOperable`): без людей/ночью добыча стоит.
- **Состояние `PENDING`**: укомплектованное здание без входных ресурсов видно как «PENDING (no resources)». Статус мгновенный.
- JSON-конфигурация людей в зданиях.
- Тест-заселение (Seed), статистика, экстра-скорости времени.

## II.7. Что НЕФУНКЦИОНАЛЬНО / частично

- **`visualType` модели жителя — от destination-категории потока** (всегда `ADULT` для рабочих), а не от возраста конкретного жителя.
- **Школьники/дети — потоки назначаются** в ближайшее `EDUCATION`, но коммьют-планировщик гоняет только WORK-потоки (детский коммьют не визуализируется; систем образования ещё нет).
- **Экстремальная скорость `Mon/s`:** рабочее окно может быть короче кадра → дневной фронт иногда пропускается (коммьют/штат на этой скорости нестабильны; на Pause/Slow/Fast/Day-s — корректно).
- Сериализация `BuildingComponent` расширена (имя + workforce-поля) → старые сейвы несовместимы.

## II.8. Что ЗАПЛАНИРОВАНО / НЕ СДЕЛАНО

- **Школьники/студенты/дети — реальные визуализированные потоки** в EDUCATION по их расписанию.
- **Частичная производительность** при неполном штате (сейчас бинарно: укомплектован/нет). Можно масштабировать `ratePerHour` на `workersPresent/workersRequired`.
- **Зарплаты/деньги/довольство**, миграция, безработица как геймплейные петли.
- Per-instance возраст в GPU-буфере для возрастных моделей.

## II.9. Что НУЖНО УЛУЧШАТЬ

- Эмпирическая калибровка `timeScale` (множитель ~30× из-за поведения `dt` движка) — вынести в явный «реальные секунды на игровой день».
- `ReassignAll` при каждой застройке перестраивает все потоки/пути — для крупного города нужен инкрементальный пересчёт.

## II.10. Ключевые файлы (v2)

| Слой | Файл |
|---|---|
| Время/расписания | `world/systems/CalendarSystem.{h,cpp}` |
| Категории/возраст/конфиг | `world/systems/citizens/CitizensTypes.h` |
| Демография/рабочая сила | `world/systems/citizens/FlowManager.{h,cpp}`, `AgeHistogram.{h,cpp}` |
| Фасад жителей | `world/systems/CitizensSystem.{h,cpp}` |
| Параметр людей в здании | `world/buildings/BuildingComponent.h`, `BuildingLibrary.{h,cpp}`, `resources/config/buildings.json` |
| Гейт производства | `resources/ResourceDistribution.{h,cpp}` (`SetOperabilityQuery`), `GameState.cpp` (лямбда) |
| UI | `ui/GameUI.cpp` (окно здания `[Workforce]`, окно календаря, окно CIT, кнопки времени), `ui/CalendarWidget.{h,cpp}`, `ui/soviet/SovietGUI.*` (`MultiSlider`) |
