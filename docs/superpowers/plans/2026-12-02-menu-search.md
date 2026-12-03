# Поиск по меню значков — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Хоткей открывает в шторке поиск по пунктам меню всех status items; Enter выполняет найденный пункт после строгой проверки.

**Architecture:** Чистые модели индекса, ранжирование и сопоставление пути — в `Domain/` (полностью покрыты unit-тестами). Хранение за портом `MenuIndexStore` (JSON-файл 0600). AX-чтение и выполнение — расширение актора `MenuBarScanner`; `AXObserver` и Carbon-хоткей — отдельные классы в `Infrastructure/` на main run loop. `MenuSearchController` (`@MainActor`, `Presentation/`) владеет индексом в памяти и связывает всё вместе; UI поиска — режим `ShelfPanelController` + отдельный `MenuSearchView`.

**Tech Stack:** Swift 6, AppKit, ApplicationServices (AX), Carbon (`RegisterEventHotKey`), XCTest. Без внешних зависимостей.

**Spec:** `docs/superpowers/specs/2026-12-02-menu-search-design.md`

## Global Constraints

- macOS 14.0 deployment target, Swift language mode 6, без новых зависимостей.
- Новые `.swift` файлы регистрируются в `NotchShelf.xcodeproj/project.pbxproj` вручную (synchronized groups не используются): `PBXFileReference`, `PBXBuildFile`, ссылка в children группы и в Sources build phase нужного таргета — по образцу `StatusItemClickPolicy.swift` (id `AA0011223344556677889931/32`). Новые id — уникальные 24-символьные hex.
- Все пользовательские строки через `L("…")` с русским ключом; перевод добавляется в `Resources/en.lproj/Localizable.strings` (и ключ в `ru.lproj`, если там есть соответствующий файл).
- Названия пунктов меню: только через `MenuBarScanner.safe()` (≤128 символов, без управляющих); сырые названия > 4096 байт отбрасываются. Названия никогда не попадают в логи, диагностический отчёт и тексты ошибок.
- Лимиты индекса: глубина 6, 128 пунктов на значок, 64 владельца (bundle ID) на диске.
- Хоткей по умолчанию ⌃⌥Space; никаких Input Monitoring / Screen Recording.
- Ничего не нажимается без Enter / клика по результату. Двусмысленность = отказ.
- Тесты новых функций — в новом файле `NotchShelfTests/MenuSearchTests.swift`. **Не** добавлять в `TestScaffold.swift`: там есть незакоммиченные правки пользователя. Коммитить только файлы своей задачи (`git add <paths>`, не `-A`); `Presentation/SettingsView.swift` и `NotchShelfTests/TestScaffold.swift` содержат чужие незакоммиченные изменения — при правке `SettingsView.swift` в Task 5 использовать `git add -p` и брать только свои hunks.
- Тестовая команда: `xcodebuild -project NotchShelf.xcodeproj -scheme NotchShelf -destination 'platform=macOS' -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO test -only-testing:NotchShelfTests/<Class>`.

## Review Focus

1. Пункт с изменившимся названием (Connect → Disconnect) — ничего не нажато, индекс значка обновлён, сообщение пользователю. Тест: Task 3 `testRenamedTargetIsRefused`, Task 8 `testRefusalRefreshesOwnerEntries`.
2. Приложение добавило/убрало второй значок после индексации, identifier нет — выполнение отказывает, а не открывает соседний значок. Тест: Task 3 `testPositionIdentityRequiresSameItemCount`.
3. Файл индекса повреждён, чужой версии или с правами шире 0600 — не читается, не перезаписывается молча, ошибка видна. Тест: Task 4 `testCorruptFileIsNotOverwritten`, `testFutureSchemaIsRefused`.
4. Пустой запрос, запрос из пробелов или из 10 000 символов — пустой результат без зависания. Тест: Task 2 `testBlankAndHugeQueries`.
5. Accessibility отозван во время работы — поиск закрывается с объяснением, observers сняты, индекс в памяти очищен, файл остаётся. Тест: Task 8 `testAccessibilityRevocationClearsMemoryOnly`.

---

### Task 1: Модель индекса + ADR 0006

**Files:**
- Create: `Domain/MenuIndex.swift`
- Create: `docs/adr/0006-menu-search-index.md`
- Modify: `docs/06-security-privacy.md` (раздел «Data minimization»)
- Create: `NotchShelfTests/MenuSearchTests.swift` (+ регистрация в pbxproj для таргета NotchShelfTests)

**Interfaces:**
- Produces:
  ```swift
  struct MenuItemIdentity: Codable, Equatable, Sendable {
      var axIdentifier: String?   // kAXIdentifierAttribute status item'а, ≤128
      var position: Int           // индекс в ExtrasMenuBar владельца
      var ownerItemCount: Int     // число значков владельца в момент индексации
  }
  struct MenuIndexEntry: Codable, Equatable, Sendable {
      var path: [String]          // от корня меню до пункта, каждый элемент safe()
      var positions: [Int]        // позиция у родителя на каждом уровне, count == path.count
      var enabled: Bool
      var checked: Bool
  }
  struct MenuIndexOwner: Codable, Equatable, Sendable {
      var bundleID: String
      var item: MenuItemIdentity
      var entries: [MenuIndexEntry]   // ≤128
      var observedAt: Date
      var lastExecutedAt: [String: Date]   // ключ: path.joined("\u{1F}")
  }
  struct MenuIndex: Codable, Equatable, Sendable {
      static let schemaVersion = 1
      static let maxPersistentOwners = 64, maxEntries = 128, maxDepth = 6
      var schemaVersion: Int
      var owners: [MenuIndexOwner]
      static let empty: MenuIndex
      var isValid: Bool
      func replacing(_ owner: MenuIndexOwner) -> MenuIndex   // заменяет запись с тем же bundleID+item
      func removing(bundleID: String) -> MenuIndex
      func persistable(excluding: Set<String>) -> MenuIndex  // без "pid:"-владельцев и исключённых, ≤64 по свежести observedAt
  }
  ```

- [ ] **Step 1: Write failing tests** в `MenuIndexTests`:
  - `testReplacingSwapsOnlySameItem`: два владельца одного bundleID с разными `position`; `replacing` для position 1 меняет только его.
  - `testPersistableDropsPidOwnersAndExcluded`: владельцы `"pid:42"`, `"a.app"`, `"b.app"`; `persistable(excluding: ["b.app"])` → только `"a.app"`.
  - `testPersistableKeepsNewest64`: 70 владельцев с возрастающим `observedAt` → 64, самый старый отсутствует.
  - `testValidityRejectsLimits`: `entries.count == 129` → `isValid == false`; `path.count == 7` → false; `positions.count != path.count` → false; bundleID с `/` → false (тот же набор символов, что `ShelfSettings.isValid`, плюс префикс `pid:` недопустим в персистентном индексе); `schemaVersion == 2` → false.
- [ ] **Step 2:** Run `-only-testing:NotchShelfTests/MenuIndexTests` → FAIL (типы не определены).
- [ ] **Step 3:** Реализовать `Domain/MenuIndex.swift` по интерфейсу.
- [ ] **Step 4:** Run → PASS.
- [ ] **Step 5:** ADR 0006 (контекст: гибридный индекс; решение: названия пунктов меню хранятся в `Application Support/<bundle id>/menu-index.json`, 0600, opt-out тумблером, очистка, исключения; последствия: расширение Data minimization). В `06-security-privacy.md` добавить пункт со ссылкой на ADR.
- [ ] **Step 6: Commit** `feat(search): menu index domain model and ADR 0006`.

### Task 2: Ранжирование

**Files:**
- Create: `Domain/MenuSearchRanking.swift`
- Test: `NotchShelfTests/MenuSearchTests.swift` (класс `MenuSearchRankingTests`)

**Interfaces:**
- Consumes: `MenuIndex`, `MenuIndexOwner`, `MenuIndexEntry` (Task 1).
- Produces:
  ```swift
  struct MenuSearchResult: Equatable, Sendable {
      let bundleID: String
      let item: MenuItemIdentity
      let entry: MenuIndexEntry
      let score: Int
  }
  enum MenuSearchRanking {
      static let maxQueryLength = 128, maxResults = 50
      static func rank(_ query: String, in index: MenuIndex, appNames: [String: String], now: Date) -> [MenuSearchResult]
  }
  ```
  Совпадение — регистронезависимая подпоследовательность (с `diacriticInsensitive`) по строке `appName + " " + path.joined(" ")`. Бонусы: начало слова, совпадение в последнем элементе пути, `lastExecutedAt` за последние 7 дней. Неактивные (`enabled == false`) пункты возвращаются, но ниже активных. Запрос обрезается до `maxQueryLength` после trim.

- [ ] **Step 1: Write failing tests:**
  - `testSubsequenceMatchesAcrossPath`: «tsdisc» находит `Tailscale › Disconnect`.
  - `testLeafMatchBeatsPathMatch`: для «pause» пункт `["Pause"]` выше `["Pause options", "Resume"]`.
  - `testRecentExecutionBoosts`: два равных пункта, у одного `lastExecutedAt = now - 1 day` → он первый.
  - `testDisabledRankBelowEnabled`.
  - `testBlankAndHugeQueries`: `""` и `"   "` → `[]`; запрос из 10 000 «a» на индексе 64×128 завершается и возвращает ≤ 50.
  - `testCaseAndDiacriticsInsensitive`: «ЁЛКА» находит «елка».
- [ ] **Step 2:** Run `MenuSearchRankingTests` → FAIL.
- [ ] **Step 3:** Реализовать.
- [ ] **Step 4:** Run → PASS.
- [ ] **Step 5: Commit** `feat(search): fuzzy ranking for menu index`.

### Task 3: Сопоставление значка и пути (чистая логика)

**Files:**
- Create: `Domain/MenuPathMatching.swift`
- Test: `MenuSearchTests.swift` (класс `MenuPathMatchingTests`)

**Interfaces:**
- Produces:
  ```swift
  struct LiveStatusItem: Equatable, Sendable { let candidateID: UUID; let identity: MenuItemIdentity }
  struct LiveMenuNode: Equatable, Sendable { let title: String; let enabled: Bool; let isMenuItem: Bool }
  enum MenuPathMatching {
      /// identifier, если есть у сохранённого и он единственный среди live; иначе position при равном ownerItemCount; иначе nil.
      static func resolve(_ stored: MenuItemIdentity, among live: [LiveStatusItem]) -> UUID?
      enum Step: Equatable { case descend(index: Int), refuse }
      /// Выбор узла на одном уровне: точное совпадение title (после safe) и isMenuItem; при нескольких совпадениях — тот, чья позиция == expectedPosition, иначе refuse; на последнем уровне дополнительно enabled.
      static func step(expectedTitle: String, expectedPosition: Int, isLeaf: Bool, children: [LiveMenuNode]) -> Step
  }
  ```

- [ ] **Step 1: Write failing tests:**
  - `testIdentifierWinsOverPosition`: сохранён `axIdentifier "x"`, position 0; live: id "x" на position 1 → его UUID.
  - `testPositionIdentityRequiresSameItemCount`: без identifier, сохранено `ownerItemCount 2`, live 3 значка → `nil`.
  - `testDuplicateIdentifierIsAmbiguous`: два live с одним identifier → `nil`.
  - `testRenamedTargetIsRefused`: ожидается «Connect», есть только «Disconnect» → `.refuse`.
  - `testDisabledLeafIsRefused`, `testDisabledSubmenuParentIsAllowed` (не лист — `enabled` не проверяется).
  - `testDuplicateTitlesUsePosition`: два «Open» на позициях 1 и 3, expectedPosition 3 → `.descend(3)`; expectedPosition 2 → `.refuse`.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Реализовать. **Step 4:** Run → PASS.
- [ ] **Step 5: Commit** `feat(search): strict status item and menu path matching`.

### Task 4: Порт и файловое хранилище

**Files:**
- Create: `Ports/MenuIndexStore.swift`, `Infrastructure/FileMenuIndexStore.swift`
- Test: `MenuSearchTests.swift` (класс `FileMenuIndexStoreTests`, временная директория в `FileManager.default.temporaryDirectory`)

**Interfaces:**
- Produces:
  ```swift
  enum MenuIndexStoreError: Error, Equatable { case unreadable, unsupportedVersion, insecurePermissions, writeFailed }
  protocol MenuIndexStore: Sendable {
      func load() throws -> MenuIndex      // нет файла → .empty
      func save(_ index: MenuIndex) throws // только isValid; атомарно; 0600
      func delete() throws                 // нет файла — не ошибка
  }
  final class FileMenuIndexStore: MenuIndexStore {
      init(directory: URL)                 // production: Application Support/<Bundle.main.bundleIdentifier>
      static func production() throws -> FileMenuIndexStore
  }
  ```
  Запись: JSON → временный файл в той же директории с `0600` → `replaceItemAt`. Директория создаётся с `0700`. Перед чтением проверяется, что это обычный файл (не симлинк), владелец — текущий uid, права без group/other; иначе `.insecurePermissions`. Размер файла ограничен 8 MiB → иначе `.unreadable`.

- [ ] **Step 1: Write failing tests:**
  - `testRoundTripAndPermissions`: save → load равен; `posix permissions == 0o600`.
  - `testMissingFileLoadsEmpty`.
  - `testCorruptFileIsNotOverwritten`: в файл записан мусор → `load` бросает `.unreadable`, содержимое файла не изменилось.
  - `testFutureSchemaIsRefused`: JSON с `schemaVersion 2` → `.unsupportedVersion`.
  - `testWorldReadableFileIsRefused`: chmod 0644 → `.insecurePermissions`.
  - `testSymlinkIsRefused`.
  - `testSaveRejectsInvalidIndex`: индекс с 129 пунктами → `.writeFailed`, файла нет.
  - `testDeleteIsIdempotent`.
- [ ] **Step 2:** FAIL. **Step 3:** Реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** `feat(search): file-backed menu index store`.

### Task 5: Настройки поиска

**Files:**
- Modify: `Ports/SettingsStore.swift` (`ShelfSettings`)
- Modify: `Presentation/SettingsView.swift` (новая секция «Поиск по меню»)
- Test: `MenuSearchTests.swift` (класс `MenuSearchSettingsTests`)

**Interfaces:**
- Produces в `ShelfSettings`:
  ```swift
  struct HotKey: Codable, Equatable, Sendable { var keyCode: UInt32; var carbonModifiers: UInt32 }
  var menuSearchEnabled = true
  var menuSearchHotKey = HotKey(keyCode: 49 /* kVK_Space */, carbonModifiers: UInt32(controlKey | optionKey))
  var menuIndexPersistenceEnabled = true
  var menuIndexExcludedBundleIDs: [String] = []
  ```
  Декодирование через `decodeIfPresent` с этими значениями по умолчанию (старые настройки читаются). `isValid`: `menuIndexExcludedBundleIDs` — те же правила, что `hiddenBundleIDs`; модификаторы ⊂ cmd|shift|option|control и непусты.
- Секция UI: тумблер «Поиск по меню», запись хоткея (поле, ловящее следующее нажатие в окне настроек через `NSEvent.addLocalMonitorForEvents`), тумблер «Сохранять индекс между запусками», кнопка «Очистить индекс», список исключённых приложений (выбор из обнаруженных `menuBarItems`), строка ошибки хоткея/хранилища. Модель настроек получает колбэки `onMenuSearchSettingsChanged`, `onClearMenuIndex` — их подключит Task 9.

- [ ] **Step 1: Write failing tests:**
  - `testOldSettingsDecodeWithSearchDefaults`: JSON без новых ключей → значения по умолчанию.
  - `testInvalidExcludedBundleIDRejected`.
  - `testHotKeyWithoutModifiersRejected`.
- [ ] **Step 2:** FAIL. **Step 3:** Реализовать модель и секцию. **Step 4:** PASS + полный `NotchShelfTests` проходит.
- [ ] **Step 5: Commit** (`git add -p Presentation/SettingsView.swift` — только свои hunks) `feat(search): menu search settings`.

### Task 6: AX-идентичность значков и снимок меню для индекса

**Files:**
- Modify: `Infrastructure/MenuBarScanner.swift`
- Test: `MenuSearchTests.swift` (класс `MenuSnapshotIndexTests`)

**Interfaces:**
- Consumes: Task 1 типы.
- Produces:
  - В `Candidate` новые поля со значениями по умолчанию (существующие тесты не меняются): `var identity = MenuItemIdentity(axIdentifier: nil, position: 0, ownerItemCount: 1)`. `scan` заполняет: `position` — индекс среди `AXMenuBarItem` владельца, `ownerItemCount` — их число, `axIdentifier` — `safe()` значения, если строка.
  - `MenuEntry` получает `let position: Int` (позиция среди детей родителя, включая разделители).
  - `nonisolated static func indexEntries(from menu: [MenuEntry]) -> [MenuIndexEntry]` — только листья: `children.isEmpty`, `!separator`, непустой заголовок (активные и неактивные), путь из заголовков, `positions` из `position`; ≤128; пустые заголовки пропускаются.
  - `func indexSnapshot(_ id: UUID) -> [MenuIndexEntry]` — `menuSnapshot` + `indexEntries`, **не** трогает `menuActions` (выделить общий `readMenu` без регистрации токенов через параметр `registerActions: Bool`).
  - `func indexSnapshot(menu element: AXUIElement) -> [MenuIndexEntry]` — то же от открытого `AXMenu` (для observer).
  - `func liveItems(bundleID: String) -> [LiveStatusItem]`.

- [ ] **Step 1: Write failing tests** (на `indexEntries`, без AX):
  - `testNestedLeavesBecomePaths`: `File › Recent › Doc` → path `["File","Recent","Doc"]`, positions из входа.
  - `testSeparatorsAndEmptyTitlesSkipped`.
  - `testEntryLimit`: 200 листьев → 128.
- [ ] **Step 2:** FAIL. **Step 3:** Реализовать. **Step 4:** PASS + существующие `MenuBarReportTests`, `LocalMenuSafetyTests`, `ShelfContextMenuTests` проходят.
- [ ] **Step 5: Commit** `feat(search): index snapshots and item identity in scanner`.

### Task 7: Наблюдатель открытия меню и глобальный хоткей

**Files:**
- Create: `Infrastructure/MenuOpenObserver.swift`, `Infrastructure/GlobalHotKey.swift`
- Test: `MenuSearchTests.swift` (класс `GlobalHotKeyTests` — только разбор/валидация)

**Interfaces:**
- Produces:
  ```swift
  @MainActor final class MenuOpenObserver {
      var onMenuOpened: ((pid_t, AXUIElement) -> Void)?
      func observe(pids: Set<pid_t>)   // добавляет/снимает AXObserver под ровно этот набор
      func stopAll()
  }
  @MainActor final class GlobalHotKey {
      enum RegistrationError: Error, Equatable { case conflict, failed(OSStatus) }
      var onPressed: (() -> Void)?
      func register(_ hotKey: ShelfSettings.HotKey) throws   // повторный вызов перерегистрирует
      func unregister()
      static func displayString(_ hotKey: ShelfSettings.HotKey) -> String  // "⌃⌥Space"
  }
  ```
  Observer: `AXObserverCreate` на pid, `kAXMenuOpenedNotification` на `AXUIElementCreateApplication(pid)`, источник в `CFRunLoopGetMain()` `.defaultMode`; refcon — `Unmanaged` слабой обёртки; callback уходит на main и игнорируется для pid вне текущего набора. Хоткей: `RegisterEventHotKey` + `InstallEventHandler` на `GetApplicationEventTarget()`; `eventHotKeyExistsErr` → `.conflict`.

- [ ] **Step 1: Write failing test** `testDisplayString`: ⌃⌥ + 49 → «⌃⌥Space»; ⌘⇧ + 0 (kVK_ANSI_A) → «⇧⌘A».
- [ ] **Step 2:** FAIL. **Step 3:** Реализовать оба класса. **Step 4:** PASS.
- [ ] **Step 5: Ручная проверка** (зафиксировать результат в отчёте задачи): временный debug-вызов не коммитится; хоткей срабатывает при активном другом приложении; открытие меню любого значка в строке меню приводит к колбэку с правильным pid.
- [ ] **Step 6: Commit** `feat(search): menu-open observer and global hotkey`.

### Task 8: MenuSearchController — жизненный цикл индекса

**Files:**
- Create: `Presentation/MenuSearchController.swift`
- Test: `MenuSearchTests.swift` (класс `MenuSearchControllerTests`, фейковые `MenuIndexStore` и источник снимков)

**Interfaces:**
- Consumes: Task 1–7.
- Produces:
  ```swift
  @MainActor protocol MenuSnapshotSource: AnyObject {
      func candidates() async -> [MenuBarScanner.Candidate]
      func indexSnapshot(_ id: UUID) async -> [MenuIndexEntry]
  }
  extension MenuBarScanner: MenuSnapshotSource  // через обёртку, т.к. scanner — actor
  @MainActor final class MenuSearchController {
      init(store: MenuIndexStore?, source: MenuSnapshotSource, settings: () -> ShelfSettings, now: @escaping () -> Date = Date.init)
      private(set) var index: MenuIndex
      private(set) var storageError: MenuIndexStoreError?
      func loadPersisted()                                   // при старте, если persistence включён
      func refreshFromCandidates() async                     // чтение без открытия для всех кандидатов
      func record(bundleID: String, item: MenuItemIdentity, entries: [MenuIndexEntry])  // из observer/«Открыть меню»/после отказа
      func search(_ query: String) -> [MenuSearchResult]
      func unindexedOwners() -> [MenuBarScanner.Candidate]   // кандидаты без записей, не исключённые
      func markExecuted(_ result: MenuSearchResult)
      func settingsChanged()                                 // persistence off → store.delete(); исключения → removing + save
      func clear()                                           // память + store.delete()
      func accessibilityRevoked()                            // память очищена, файл не трогается
  }
  ```
  Сохранение: после `record`/`markExecuted` с debounce 2 с, `persistable(excluding:)`. Ошибки хранилища → `storageError` (показывает Task 5 секция), без повторов.

- [ ] **Step 1: Write failing tests:**
  - `testRecordReplacesOwnerAndSavesPersistable` (через фейковый store, debounce инжектируемый/нулевой в тестах).
  - `testExcludedOwnerNeverRecorded`.
  - `testPersistenceOffDeletesFileKeepsMemory`.
  - `testClearDeletesBoth`.
  - `testAccessibilityRevocationClearsMemoryOnly`.
  - `testRefusalRefreshesOwnerEntries`: `record` с новыми entries после отказа — старый путь «Connect» исчезает из `search("connect")`, «Disconnect» появляется.
  - `testLoadFailureKeepsEmptyIndexAndReportsError`: store бросает `.unreadable` → `index == .empty`, `storageError == .unreadable`, `save` не вызывался.
- [ ] **Step 2:** FAIL. **Step 3:** Реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** `feat(search): menu index lifecycle controller`.

### Task 9: Выполнение пункта и «Открыть меню»

**Files:**
- Modify: `Infrastructure/MenuBarScanner.swift` (новое расширение `MenuBarScanner+Execute` можно вынести в `Infrastructure/MenuBarScanner+Execute.swift`)
- Modify: `Presentation/MenuSearchController.swift`, `Presentation/StatusItemController.swift`
- Test: `MenuSearchTests.swift` (класс `MenuExecutionPolicyTests` на чистые решения)

**Interfaces:**
- Produces:
  ```swift
  enum MenuExecutionOutcome: Equatable, Sendable {
      case performed
      case refused(refreshed: [MenuIndexEntry])  // путь не совпал; меню закрыто Esc
      case itemNotFound                           // resolve вернул nil
      case menuDidNotOpen
      case unavailable(String)                    // локализованная причина без названий пунктов
  }
  extension MenuBarScanner {
      /// Меню уже открыто (AXMenu-элемент дан); проходит путь через MenuPathMatching.step, открывает подменю AXPress, сверяет лист, нажимает.
      func perform(_ entry: MenuIndexEntry, in menu: AXUIElement) -> MenuExecutionOutcome
      func pressStatusItem(_ id: UUID) -> Bool
  }
  extension MenuSearchController {
      func execute(_ result: MenuSearchResult) async -> String   // сообщение для showActionStatus
      func openMenu(of candidate: MenuBarScanner.Candidate) async -> String
  }
  ```
  Поток `execute` (спецификация, раздел «Выполнение»):
  1. `resolve` по `liveItems(bundleID:)` → nil ⇒ «Значок изменился. Откройте его меню, чтобы обновить индекс.»
  2. Владелец скрыт в шторке ⇒ `revealTemporarily`; скрыт в секции строки меню ⇒ отказ «Раскройте секцию строки меню и повторите.» (решение плана: расширение секции из поиска не входит в первую версию).
  3. Подписка на ближайший `onMenuOpened` для pid с таймаутом 1 с → `pressStatusItem`; если меню не открылось и у владельца есть записи в индексе ⇒ синтетический клик через существующий `forwardClick`-путь (`performForwardedClick` выделить так, чтобы он не закрывал reveal до завершения выполнения); снова ждать 1 с; нет ⇒ `.menuDidNotOpen`.
  4. `perform` → `.refused(refreshed)` ⇒ `record(...)` и сообщение «Пункт изменился, индекс обновлён. Выберите пункт снова.»; `.performed` ⇒ `markExecuted`.
  5. `endTemporaryReveal()` в любом исходе; одновременно одна операция (общий `pressTask`).
  `openMenu`: `pressStatusItem` (с reveal для скрытых); меню остаётся открытым, поиск закрывается; запись придёт через observer.

- [ ] **Step 1: Write failing tests** на чистую функцию `MenuExecutionPolicy.nextAction(resolved: Bool, hiddenIn: HiddenPlace /* enum HiddenPlace { case visible, shelf, section } */, hasIndexedMenu: Bool, menuOpened: Bool, attempt: Int) -> Action` (`.refuseChanged`, `.refuseSection`, `.reveal`, `.press`, `.forwardClick`, `.giveUp`) — добавить её в `Domain/MenuPathMatching.swift`:
  - `testSectionHiddenRefuses`, `testForwardOnlyWhenMenuWasIndexed`, `testGiveUpAfterSecondAttempt`, `testUnresolvedRefusesBeforeAnyPress`.
- [ ] **Step 2:** FAIL. **Step 3:** Реализовать политику, `perform`, `pressStatusItem`, `execute`, `openMenu`. **Step 4:** PASS + весь `NotchShelfTests`.
- [ ] **Step 5: Ручная проверка** на 3 реальных приложениях (видимый значок, скрытый в шторке, значок с ленивым меню): выполнение, отказ после переименования (например, VPN Connect/Disconnect), «Открыть меню».
- [ ] **Step 6: Commit** `feat(search): strict execution of indexed menu items`.

### Task 10: UI поиска в шторке и подключение

**Files:**
- Create: `Presentation/MenuSearchView.swift`
- Modify: `Presentation/ShelfPanelController.swift`, `Presentation/StatusItemController.swift`, `App/AppMain.swift` (если создание контроллеров там)
- Modify: `Resources/en.lproj/Localizable.strings` (все новые строки задач 5–10), `README.md` (раздел «Поиск по меню»)
- Test: `MenuSearchTests.swift` (класс `MenuSearchViewTests`, `@MainActor`)

**Interfaces:**
- Consumes: `MenuSearchController` (Task 8–9), `GlobalHotKey`, `MenuOpenObserver` (Task 7), `ShelfSettings` поля (Task 5).
- Produces:
  ```swift
  @MainActor final class MenuSearchView: NSView {
      var onQueryChanged: ((String) -> Void)?
      var onExecute: ((MenuSearchResult) -> Void)?
      var onOpenMenu: ((MenuBarScanner.Candidate) -> Void)?
      var onCancel: (() -> Void)?
      func show(results: [MenuSearchResult], unindexed: [MenuBarScanner.Candidate], appNames: [String: String])
      var selectedIndex: Int { get }
  }
  extension ShelfPanelController {
      func showSearch(_ view: MenuSearchView)   // панель становится key (canBecomeKey в режиме поиска), раскрывается контур
      func hideSearch()
  }
  ```
  Строка результата: `App › … › Пункт`, ✓ для `checked`, серый и не выполняемый для `!enabled`. Группа «Ещё не изучено» с кнопкой «Открыть меню». ↑/↓, Enter, Esc; клик снаружи закрывает. Hover-закрытие шторки в режиме поиска не действует. VoiceOver: строки — `NSAccessibilityElement` с label из пути.
  Подключение в `StatusItemController`: при старте и изменении настроек — `GlobalHotKey.register` (ошибка → в секцию настроек), `MenuOpenObserver.observe(pids:)` по текущим кандидатам после каждого сканирования/обновления инвентаря, `onMenuOpened` → `scanner.indexSnapshot(menu:)` → `record`; при отзыве Accessibility — `MenuOpenObserver.stopAll()` и `MenuSearchController.accessibilityRevoked()`; без Accessibility хоткей открывает поиск с объяснением и кнопкой перехода (`requireAccessibility()`).

- [ ] **Step 1: Write failing tests:**
  - `testArrowAndEnterExecuteSelected`: 3 результата, ↓↓ Enter → `onExecute` со вторым… (индекс 2).
  - `testDisabledRowNotExecuted`: Enter на неактивном пункте не вызывает `onExecute`.
  - `testEscapeCancels`.
- [ ] **Step 2:** FAIL. **Step 3:** Реализовать view, режим панели, подключение, строки en, README. **Step 4:** PASS + весь `NotchShelfTests` + `build` Release.
- [ ] **Step 5: Ручная проверка:** экран с вырезом и без; хоткей при активном полноэкранном приложении; ввод текста в поле (панель получает клавиатуру); закрытие по Esc/клику снаружи; VoiceOver читает строки.
- [ ] **Step 6: Commit** `feat(search): menu search UI in the shelf`.
