# DriverCore

Модульное высокопроизводительное ECS-ядро на **Zig 0.16.0** с плоским **C-ABI SDK**, многопоточным планировщиком систем и поддержкой горячей перезагрузки (`hot-reload`) динамических пакетов (`.dll`).

---

## Архитектура

Ядро спроектировано как изолированный исполняемый хост (`DriverCore.exe`) и контракт `sdk`, не зависящий от конкретных графических, оконных, физических или игровых библиотек. Вся прикладная функциональность подключается извне в виде динамических пакетов.

| Модуль | Путь | Назначение |
| :--- | :--- | :--- |
| **`sdk`** | `sdk/root.zig` | Плоский C-ABI (`extern struct`, `callconv(.c)`): схемы пакетов, фаз, систем, запросов, буфер команд и встроенные API (`AllocatorApi`, `PackagesApi`, `CommandsApi`, `AppApi`) |
| **`entity_store`** | `src/entity_store/` | Хранилище мира (`World`), архетипы, страницы компонентов, ресурсы и отложенный буфер команд (`WorldCommands`) |
| **`entity_link`** | `src/entity_link/` | Связи между сущностями и автоматическая очистка ссылок на удалённые цели |
| **`entity_system`** | `src/entity_system/` | Регистрация фаз и систем как сущностей мира, двойная буферизация плана (`PLAN_FRONT` / `PLAN_BACK`) |
| **`threads`** | `src/threads/` | Граф выполнения (`Graph`), пул рабочих потоков (`ThreadManager`), привязка к потокам (`any`, `main_thread`, `fixed_worker`) |
| **`entity_pipeline`** | `src/entity_pipeline/` | Построение графа зависимостей систем по конфликтам чтения/записи и атомарное переключение планов выполнения |
| **`entity_package`** | `src/entity_package/` | Загрузка графа зависимостей DLL, топологическая сортировка запуска, `hot-reload` и выгрузка пакетов |
| **Хост** | `src/main.zig` | Точка входа, инициализация встроенных сервисов, главный цикл кадра с `dt` и барьером синхронизации |

---

## Сборка и тестирование

Требуется **Zig 0.16.0**.

```bash
# Сборка ядра в ReleaseFast
zig build -Doptimize=ReleaseFast

# Сборка с указанием корневого пакета по умолчанию
zig build -Doptimize=ReleaseFast -Dentry="path/to/entry.dll"

# Запуск юнит-тестов ядра и SDK
zig build test
```

---

## Запуск

Хост принимает путь к корневой динамической библиотеке пакета через аргумент командной строки либо через опцию сборки `-Dentry`:

```bash
# Передача корневого пакета через CLI (имеет приоритет над -Dentry)
./zig-out/bin/DriverCore.exe path/to/entry.dll

# Или через zig build run
zig build run -Doptimize=ReleaseFast -- path/to/entry.dll
```

---

## Контракт внешнего пакета (`sdk`)

Любой внешний модуль собирается как динамическая библиотека (`.dll`) с зависимостью от `sdk/root.zig` и экспортирует следующие C-ABI функции:

```zig
const sdk = @import("sdk");

export fn package(
    info: *sdk.PackageInfo,
    requires: *sdk.RequiresOut,
    imports: *sdk.ImportsOut,
    exports: *sdk.ExportsOut,
) callconv(.c) bool { ... }

export fn schedule(
    phases: *sdk.PhasesOut,
    systems: *sdk.SystemsOut,
) callconv(.c) bool { ... }

export fn init(imp: Imports.View, exp: Exports.View) callconv(.c) bool { ... }
export fn reload(imp: Imports.View, exp: Exports.View) callconv(.c) bool { ... }
export fn deinit(imp: Imports.View, exp: Exports.View) callconv(.c) void { ... }
```

### Жизненный цикл и инварианты

1. **Загрузка и старт:** ядро рекурсивно загружает зависимости из `RequireSchema`, выполняет топологическую сортировку по графу `exports -> imports` и вызывает `init` в порядке зависимостей.
2. **Барьер кадра:** после параллельного прохода `ThreadManager.run` выполняются `CommandsApi.flush`, очистка мёртвых связей, обработка запросов загрузки/перезагрузки/выгрузки пакетов и пересборка плана при изменении архетипов.
3. **Горячая перезагрузка (`reload`):** новая версия DLL загружается рядом со старой, обновляются импорты зависимых пакетов, пересобирается и переключается граф систем (`swapPlan`), и только после этого вызывается `deinit` и выгрузка старой DLL.
4. **Правила безопасности пакетов:**
   - Не кэшировать `std.mem.Allocator` внутри состояния пакета — хранить `sdk.AllocatorApi` и вызывать `.stdAllocator()` по месту использования.
   - Изменять состав сущностей и компонентов внутри систем только через `sdk.CommandsApi`.
   - Системы, работающие с очередью сообщений ОС или графическим контекстом, регистрировать с `.single_threaded = true` и `.affinity = .main_thread`.

---

## Лицензия

Все права защищены. Использование, копирование, распространение и модификация регулируются условиями файла [LICENSE](LICENSE).
