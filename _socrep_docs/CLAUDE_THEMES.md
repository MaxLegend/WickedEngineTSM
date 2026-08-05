# CLAUDE_THEMES.md — Data-driven система тем (`SovietTheme`)

Тема UI задаётся **данными (JSON)**, а не кодом. Применяется ко всему интерфейсу
(меню + внутриигровой UI) и **меняется на лету** — без перезапуска и без
пересоздания виджетов.

- **Код:** [`SovietTheme.h`](src/headers/ui/SovietTheme.h), [`SovietTheme.cpp`](src/cpp/ui/SovietTheme.cpp)
- **Конфиги:** `resources/config/themes.json` (список) + `resources/config/themes/<name>.json` (палитры)
- **Документация по полям темы:** `resources/config/themes/THEMES.md`

---

## 1. ThemeData + менеджер

`SovietTheme::ThemeData` хранит всё, что описывает одну тему: палитру
(`bgDeep/bgSurface/bgRaised`, `accent*`, `text*`, `borderColor/Glow`, `shadowColor`),
декор-дефолты (`buttonSkew`, `sliderKnobSkew`, `toggleKnobSkew`), и ассеты
(`backgrounds` — карта `экран→png`, `iconDir`).

Менеджер (свободные функции в `SovietTheme`):
| Функция | Назначение |
|---------|-----------|
| `InitThemes(configDir)` | читает `themes.json` + каждый `themes/<name>.json`, применяет сохранённую/дефолтную тему. Идемпотентна. Вызывается **один раз** в `SocialistRepublic::InitializeGameStates` (после локализации, до создания экранов). |
| `EnsureThemesLoaded()` | ленивый `InitThemes` (страховка в ctor `GameScreen2D`). |
| `SetThemeByName(name)` | переключение темы. **Бамп `ThemeGeneration()`** + запись `_selected.txt`. |
| `ActiveTheme()` | ссылка на активную `ThemeData` (Meyers-singleton, безопасно при static-init). |
| `PreviousPalette()` | палитра **до** последнего переключения (для ремапа снапшотов). |
| `AvailableThemes()` / `CurrentThemeName()` / `CurrentThemeIndex()` | для UI-выбора. |
| `ThemeGeneration()` | счётчик; растёт при `SetThemeByName`. |
| `Background(key)` / `IconPath(file)` | per-theme ассеты. |
| `RemapColor(c)` / `RemapF4(c)` | ремап цвета из роли `PreviousPalette()` в активную тему. |

**Встроенные фолбэки** `BuiltinLight()`/`BuiltinDark()` гарантируют рабочий UI
даже без JSON (повторяют исторические Light/Dark палитры). Любое отсутствующее
поле в `<name>.json` берётся из встроенного фолбэка.

## 2. Live-геттеры палитры

Все геттеры (`Accent()`, `BgDeep()`, `TextPrimary()`, `BorderColor()`, …) — `inline`
и читают `ActiveTheme()` **при каждом вызове**. Поэтому виджеты, которые в
`Render()` зовут геттеры (Button/CheckBox/Slider/ComboBox/…), следуют теме мгновенно.
**Новый UI-цвет всегда бери через геттер**, не хардкодь литералы.

## 3. Горячая смена темы (баг «тема не применяется к окошкам»)

Проблема: часть виджетов **снапшотит** цвет темы в конструкторе и не перечитывает
его: `Window::bodyColor` (= `BgDeep()`), `Label::color`, `ProgressBar::fillColor`.
При смене темы такие снапшоты оставались от старой темы.

Решение (зеркало системы локализации):
- `Widget::ApplyTheme()` (virtual) переразрешает снапшоты. `Window`/`Row` рекурсят в детей.
- `SovietGUI::Update` сравнивает `ThemeGeneration()` с `m_themeGen`; **первый кадр**
  просто синхронизирует (виджеты уже построены под активную тему, ремап не нужен),
  при последующем изменении гоняет `ApplyTheme()` по всем корневым виджетам.
- `RemapColor()` сопоставляет цвет с ролью в `PreviousPalette()` и подменяет на ту же
  роль в активной теме; нераспознанный (кастомный) цвет остаётся как есть. Так
  ремап не требует правок в ~35 call-site'ах `lbl->color = SovietTheme::…`.
- `Window::bodyThemed` (по умолч. `true`): тело окна следует теме (`bodyColor = BgDeep()`).
  Для фиксированного фона (напр. dim-оверлей паузы) — `SetBodyColor()` (ставит флаг `false`).

## 4. Per-theme фоны и иконки

- **Фоны меню:** экраны зовут `SetThemedBackground("main_menu", fallback)` →
  `SovietTheme::Background("main_menu")` (из активной темы) с фолбэком. Ключи:
  `main_menu`, `global_settings`, `graphics_settings`, `load_game`, `world_selection`,
  `world_settings`. **Хот-свап:** `SetThemedBackground` запоминает ключ+фолбэк, а
  `GameScreen2D::Update` ловит изменение `ThemeGeneration()` и переустанавливает фон —
  поэтому фон меняется на лету (как и цвета виджетов), без перезахода на экран.
- **Иконки:** `SovietTheme::IconPath("file.png")` = `iconDir + "/file.png"`. Тема может
  указать свой `iconDir` (отдельный набор иконок).

## 5. UI выбора темы

В `GlobalSettingsScreen` — `ComboBox` (items = `displayName` тем, parallel-вектор имён).
`onChange` зовёт `SetThemeByName()` и пере-устанавливает фон экрана. Рядом — `ComboBox`
выбора языка (заменил прежний `ToggleSwitch`). Смена темы: комбобокс → generation bump →
`ApplyTheme()` на следующем кадре → весь UI перекрашивается.

## 6. Добавить тему

1. `resources/config/themes/<name>.json` — палитра/декор/фоны (см. `THEMES.md`).
2. Дописать запись в `themes[]` в `resources/config/themes.json`.
3. Появится в комбобоксе автоматически.
