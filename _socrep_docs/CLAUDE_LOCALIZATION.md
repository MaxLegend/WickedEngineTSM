# CLAUDE_LOCALIZATION.md — Система локализации (`socrep::loc`)

Полноценная система локализации с **горячей сменой языка**. Источник истины —
**английский** (msgid-стиль: английская строка = ключ). Незнакомый ключ → fallback на
сам ключ (английский), поэтому игра никогда не показывает пустоту.

- **Файлы:** [`Localization.h`](src/headers/ui/Localization.h),
  [`Localization.cpp`](src/cpp/ui/Localization.cpp)
- **Языковые файлы:** `resources/localization/<code>.json` (плоский объект
  `"English" -> "перевод"` + блок `_meta`). Есть `en.json` (полный список ключей,
  идентичность) и `ru.json` (русский). `_selected.txt` хранит выбранный язык (sticky).

## API
```cpp
socrep::loc::Localization::Get().Initialize("resources/localization"); // при старте (SocialistRepublic::InitializeGameStates)
socrep::loc::L("Start Game");           // -> перевод (или сам ключ как fallback)
socrep::loc::Lf("Trees: {}", count);    // форматирование: каждый {} = следующий аргумент
socrep::loc::Generation();              // счётчик; растёт при SetLanguage
Localization::Get().SetLanguage("ru");  // горячая смена (++generation)
Localization::Get().Available();        // список языков (из _meta каждого .json)
```

## Горячая смена (hot-swap)
- `SetLanguage()` инкрементит `Generation()`.
- В `Widget` добавлены `locKey`/`locTooltipKey` + `SetLoc()/SetLocTooltip()` (запоминают
  ключ и **сразу** разрешают текст) + виртуальный `Localize()` (переразрешает поля из ключей;
  `Window`/`Row` рекурсят в детей).
- `SovietGUI::Update` сравнивает `Generation()` с `m_locGen`; при изменении гоняет
  `Localize()` по всем корневым виджетам → весь UI (меню + игра) обновляется мгновенно.

## Паттерны в call-site
- **Статичный текст** (хот-своп): `widget->SetLoc("English")` / `->SetLocTooltip("...")`.
- **Динамический текст** (пересобирается каждый кадр в Update): `lbl->text = Lf("Au: {} kg", n)`
  или `L(...)` напрямую — следует текущему языку без locKey.
- **Иконка-или-fallback:** `if (icon.IsValid()) b->text=""; else b->SetLoc(fallback);`
- **Контент** (имена зданий/ресурсов/ТС из JSON-конфигов, глифы `<`/`>`/`M`, диагностические
  enum-имена) **не** оборачивается — это данные, а не UI-хром.

## Переключатель языка
В `GlobalSettingsScreen` — `ComboBox`: items = display-имена всех установленных языков
(`Available()`), parallel-вектор кодов; `selectedIndex = CurrentIndex()`. `onChange` зовёт
`SetLanguage(code)` (generation bump), GUI переразрешает тайтл/кнопки на следующем кадре.
Рядом — комбобокс выбора **темы** (см. [CLAUDE_THEMES.md](CLAUDE_THEMES.md)).

## Добавить язык / ключ
- **Новый язык:** скопировать `en.json` → `<code>.json`, поменять `_meta`, перевести значения.
  Появится в переключателе автоматически (скан каталога в `Initialize`).
- **Новый ключ:** обернуть строку `L("...")`/`SetLoc("...")` и вписать её в `en.json`
  (идентичность) и переводы. Пропущенный ключ показывает английский (graceful).
