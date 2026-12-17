# Скрипты демо к практике 8, модуль 8 (Windows / PowerShell)

Обёртки для bash-команд из [`demo-script.md`](../demo-script.md). Один акт — один скрипт.
Каждый скрипт сам печатает реплику лектора (`> ...`), снимает метрики из Prometheus
и складывает результат в журнал прогона.

## Зачем это нужно

В `demo-script.md` команды записаны в bash-стиле (heredoc, `curl ^`, `$__rate_interval`).
На Windows это работает плохо:

| Проблема в bash-варианте | Как решено здесь |
|---|---|
| `curl` в PowerShell — алиас `Invoke-WebRequest`, `-d` не поддерживается | `Invoke-RestMethod` с `ConvertTo-Json` |
| `{{.Names}}\t{{.Status}}` — PowerShell съедает `{}` | готовый `--format` с `-f`, вывод через `Out-Host` |
| `"$__rate_interval"` — переменная Grafana, снаружи не существует | окно `rate(...[60s])` — то же самое, но явно |
| `Thread.sleep`-потолок виден только при замере «факт / запрос» | скрипт считает отношение и сравнивает два уровня TPS |
| Заданный TPS легко принять за факт | `Invoke-LoadRun` всегда печатает `Отношение к заданному` |

## Быстрый старт

```powershell
cd testing-course-internal\materials\module-08\demo-scripts

# Интерактивное меню — рекомендуется на занятии
powershell -ExecutionPolicy Bypass -File demo.ps1

# Или всё подряд, без остановок
powershell -ExecutionPolicy Bypass -File demo.ps1 -RunAll

# Отдельный акт
powershell -ExecutionPolicy Bypass -File 03-act3-percentiles.ps1 -OpenDashboard
```

### Самый простой способ — `demo.cmd`

```cmd
demo.cmd
demo.cmd -RunAll
```

[`demo.cmd`](demo.cmd) — тонкая обёртка: двойной клик по `.ps1` открывает файл
в блокноте, а не запускает его. Обёртка сама вызывает `powershell.exe` с
`-ExecutionPolicy Bypass` и держит окно открытым при ошибке.

Файл намеренно в **ASCII**: `cmd.exe` читает `.cmd` в кодовой странице консоли
(CP866), и UTF-8 с кириллицей превращается в мусор, ломающий разбор команд.

### Если PowerShell блокирует скрипты

Симптом: `File ... cannot be loaded because running scripts is disabled`.

```powershell
# разово для текущего пользователя
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned

# или без изменения политики - только для этого запуска
powershell -NoProfile -ExecutionPolicy Bypass -File .\demo.ps1
```

## Состав

| Файл | Акт | Что делает |
|---|---|---|
| [`demo.cmd`](demo.cmd) | — | ASCII-обёртка для запуска двойным кликом |
| [`demo.ps1`](demo.ps1) | — | меню: список актов, запуск, «прогнать всё» |
| [`_common.ps1`](_common.ps1) | — | конфиг, PromQL-хелперы, прогон симулятора, журнал, оформление |
| [`00-setup.ps1`](00-setup.ps1) | 0 | поднимает стек, ждёт healthy, создаёт карты, прогревает |
| [`00b-reset-data.ps1`](00b-reset-data.ps1) | 0б | сброс данных БД для воспроизводимых цифр |
| [`01-act1-idle.ps1`](01-act1-idle.ps1) | 1 | покой: External TPS = 0, P95 пусто |
| [`02-act2-warmup.ps1`](02-act2-warmup.ps1) | 2 | warmup: перцентили до/после первого прогона |
| [`03-act3-percentiles.ps1`](03-act3-percentiles.ps1) | 3 | база 25 TPS: p50 / p95 / p99 против среднего |
| [`04-act4-external-tps.ps1`](04-act4-external-tps.ps1) | 4 | сверяет прирост счётчика Gateway с отправленными 1:1 |
| [`05-act5-backlog.ps1`](05-act5-backlog.ps1) | 5 | прогон в фоне, пик Ready / Unacked |
| [`05b-act5b-queue-growth.ps1`](05b-act5b-queue-growth.ps1) | 5б | стоп консьюмера → рост очереди → старт → разбор |
| [`06-act6-knee.ps1`](06-act6-knee.ps1) | 6 | колено: лестница 15→120 TPS, рост p95 к базе, p95 по сервисам |
| [`07-act7-generator-ceiling.ps1`](07-act7-generator-ceiling.ps1) | 7 | потолок генератора: 100 TPS против 200 TPS |
| [`08-final.ps1`](08-final.ps1) | 8 | финал + сводка по журналу (`-ClearJournal` — очистка) |
| [`09-open-dashboards.ps1`](09-open-dashboards.ps1) | — | открыть все вкладки Grafana в порядке показа |
| [`10-snapshot-metrics.ps1`](10-snapshot-metrics.ps1) | — | снимок метрик в `.md` и `.json` (план Б) |

## Параметры, которые стоит знать

| Скрипт | Параметр | Смысл |
|---|---|---|
| `00b-reset-data.ps1` | `-Level Data` | TRUNCATE операционных таблиц, ~2 с (по умолчанию) |
| `00b-reset-data.ps1` | `-Level Full` | пересоздать схему + Flyway заново, ~60 с |
| `00b-reset-data.ps1` | `-EvenBalance 20000000` | одинаковый баланс у активных карт (по умолчанию) |
| `00b-reset-data.ps1` | `-WhatIf` | показать план, ничего не менять |
| `00-setup.ps1` | `-SkipWarmup` | не греть стенд — тогда акт 2 покажет warmup честно |
| `00-setup.ps1` | `-SkipCompose` | стек уже запущен, не поднимать |
| `02-act2-warmup.ps1` | `-Count` / `-Tps` | по умолчанию 100 / 10 |
| `03-act3-percentiles.ps1` | `-Count` / `-Tps` | по умолчанию 500 / 25 |
| `05-act5-backlog.ps1` | `-Count` / `-Tps` | по умолчанию 500 / 100 |
| `05b-act5b-queue-growth.ps1` | `-Rehearse` | короткий прогон (400 вместо 2000) для проверки перед занятием |
| `06-act6-knee.ps1` | `-Steps` / `-StepSeconds` | ступени нагрузки, по умолчанию 15,20,60,120 TPS × 60 с |
| `06-act6-knee.ps1` | `-NoLoad` | не запускать прогон, только снять метрики |
| `07-act7-generator-ceiling.ps1` | `-MaxTps 100` | не поднимать до 200 — избежать 429 от rate limiter |
| `10-snapshot-metrics.ps1` | `-Label after-100tps` | метка в имени файла снимка |

## Что скрипты берут из стенда

Все адреса — значения по умолчанию из [`Practic/.env`](../../../../Practic/.env):

| Сервис | Адрес |
|---|---|
| Gateway | `http://localhost:8080` |
| Card Management | `http://localhost:8081` |
| Terminal Simulator | `http://localhost:8085` |
| Prometheus | `http://localhost:9090` |
| Grafana | `http://localhost:3001` |
| RabbitMQ UI | `http://localhost:15672` |

Если порты изменены — поправьте `$script:Urls` в [`_common.ps1`](_common.ps1).

## Воспроизводимость: зачем сбрасывать данные

Без сброса каждый прогон идёт на других данных, и «колено» нечем сравнивать.
Три конкретные причины, замеренные на стенде 02.12.2026:

| Что деградирует | Механика | Наблюдение |
|---|---|---|
| `cards.available_balance` | каждый `APPROVED` вычитает сумму из баланса, обратно не возвращается | из 900 карт 106 имели баланс < 100 000 и давали код `51` |
| `limit_usage` | строки `(pan, usage_date)` накапливают `daily_amount` / `monthly_amount`, очистка транзакций их не трогает | 23 156 строк — на каждую карту и день |
| `transactions` | растёт монотонно, меняется объём индексов и время записи | 26 319 строк |

Замер эффекта: прогон `500 транзакций / 25 TPS` до сброса дал **433 APPROVED + 67 DECLINED (`51`)**, после сброса с `-EvenBalance 5000000` — **500 APPROVED, 0 DECLINED**. Доля отказов перестала быть случайной величиной.

### Два уровня, а не «дропнуть всё»

Полный дроп базы — рабочее решение, но дорогое: теряются справочники, которые
создаются миграциями (`bin_issuers`, `merchants`, `terminals`, `acquirer_fee`), и
приходится ждать рестарта восьми Java-сервисов. При этом 95% нестабильности
даёт дрейф балансов, а он лечится `TRUNCATE` за две секунды.

| Уровень | Что делает | Время | Когда нужен |
|---|---|---|---|
| `Data` (по умолчанию) | `TRUNCATE` семи операционных таблиц, справочники и Flyway history на месте | ~2 с | перед каждым демо и каждым замером |
| `Full` | `DROP SCHEMA public CASCADE` → рестарт сервисов → Flyway накатывает миграции | ~60 с | если схема разъехалась, миграции менялись или нужен абсолютно чистый старт |

`Data` не требует перезапуска сервисов: HikariCP держит живые соединения, а
`TRUNCATE` не меняет структуру, поэтому коннекты остаются валидными.

> **Важно про `Full`.** После `DROP SCHEMA` пулы соединений указывают на
> исчезнувшие объекты, поэтому рестарт сервисов обязателен. Имена контейнеров
> скрипт находит по префиксу: compose создаёт `smp-terminal-simulator-1`, и
> жёстко прописанное `smp-terminal-simulator` молча пропустилось бы.

### Что именно чистится и что остаётся

| Очищается (уровень `Data`) | Остаётся всегда |
|---|---|
| `reservation_rollbacks`, `reservations` | `bin_issuers` — BIN-справочник из миграции |
| `limit_usage` — суточные аккумуляторы | `merchants`, `terminals`, `acquirer_fee` |
| `outbox_event`, `card_notifications` | все `*_schema_history` (Flyway) |
| `transactions`, `cards` | последовательности `rrn_seq`, `acquirer_fee_seq` |

`cards` чистится целиком, а не «обновляется баланс»: иначе остались бы карты
в статусах `INACTIVE` / `BLOCKED` от прошлых прогонов и разбавляли бы выборку.

### Как встроить в подготовку

```powershell
# 1. Сброс + свежий пул карт (5000) с фиксированным балансом 20 млн
powershell -ExecutionPolicy Bypass -File 00b-reset-data.ps1

# 2. Подъём и прогрев (стек уже работает, поэтому -SkipCompose)
powershell -ExecutionPolicy Bypass -File 00-setup.ps1 -SkipCompose -SkipWarmup

# 3. Демо
powershell -ExecutionPolicy Bypass -File demo.ps1
```

В меню это пункты `r` (быстрый сброс) и `R` (полный).

> **Для практики 8.** Студентам тот же приём нужен, чтобы `load-report.md`
> был воспроизводим: без сброса `p95` и доля отказов зависят от того, сколько
> раз до этого гоняли нагрузку. Формулировка для отчёта: «перед прогоном
> выполнена очистка операционных таблиц, пул карт 5000, баланс 20 000 000,
> прогретые первые 1000 транзакций отброшены».

## PromQL внутри скриптов

Выражения повторяют панели дашборда один в один, иначе цифры на экране и в
терминале разойдутся.

| Метрика | Выражение |
|---|---|
| External TPS | `sum(rate(http_server_requests_seconds_count{application="gateway",uri="UNKNOWN"}[60s]))` |
| P95 Global | `histogram_quantile(0.95, sum(rate(http_server_requests_seconds_bucket{uri!="/api/simulator/terminal/run"}[60s])) by (le))` |
| P95 по сервису | `histogram_quantile(0.95, sum by (le) (rate(..._bucket{application="X",uri!="/api/simulator/terminal/run"}[60s])))` |
| RabbitMQ Ready | `sum(rabbitmq_queue_messages_ready)` |
| RabbitMQ Unacked | `sum(rabbitmq_queue_messages_unacked)` |

Фильтр `uri!="/api/simulator/terminal/run"` обязателен: этот эндпоинт синхронно
ждёт весь прогон, и без фильтра панель рисует p95 в секунды — это не latency,
а длительность команды. Подробности — в «Ловушке панели P95 Latency by Service»
в [`demo-script.md`](../demo-script.md).

## Журнал прогона

Каждый акт дописывает запись в `demo-run.log.json` (рядом со скриптами).
`08-final.ps1` читает его и печатает сводку «акт → цифры» — удобно и для
финальной реплики, и как черновик `load-report.md`.

Файл создаётся при первом запуске. Повторный запуск акта перезаписывает его
запись, в сводке остаётся по одной строке на акт. Перед новым демо:
`10-snapshot` не нужен, достаточно `powershell -File demo.ps1` → `c`.

## План Б

| Симптом | Что делать |
|---|---|
| `Prometheus недоступен` | `cd Practic; docker compose --profile observability up -d` |
| В акте 1 `External TPS` не ноль | подождите минуту: окно `rate` = 60 с, старая нагрузка ещё в окне |
| `docker` не найден | запустите Docker Desktop, дождитесь статуса Running |
| Акт 5б оставил логгер остановленным | скрипт возвращает консьюмер в `finally`; проверить: `docker ps --filter name=smp-transaction-logger` |
| Grafana не открылась | `10-snapshot-metrics.ps1` даёт цифры в терминал и файл |
| Кончились балансы карт, коды `51` | `00-setup.ps1` перегенерирует пул карт |

## Требования

- Windows PowerShell 5.1 или PowerShell 7+ — файлы сохранены в **UTF-8 с BOM**,
  иначе кириллица в консоли 5.1 превращается в кракозябры.
- Запущенный Docker Desktop со стеком СМП (профиль `observability`).
- Свободные порты 8080–8085, 3001, 9090, 15672.
