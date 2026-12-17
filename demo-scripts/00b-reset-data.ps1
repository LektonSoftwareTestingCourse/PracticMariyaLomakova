# 00b-reset-data.ps1 - привести стенд к воспроизводимому состоянию перед демо.
#
# ЗАЧЕМ. Без сброса каждый следующий прогон идёт на других данных:
#   - available_balance уменьшается каждым APPROVED, поэтому карта, которая
#     вчера давала 0%, сегодня даёт код 51 (INSUFFICIENT_FUNDS);
#   - limit_usage копит daily_amount/monthly_amount по (pan, usage_date)
#     и не сбрасывается очисткой транзакций;
#   - transactions растёт (26k строк на 02.12) - меняется объём индексов.
#
# Результат: доли APPROVED/DECLINED плавают между прогонами, и «колено»
# становится нечем сравнивать. Сброс убирает эту переменную.
#
# ДВА УРОВНЯ.
#   -Level Data (по умолчанию) - TRUNCATE операционных таблиц, справочники и
#       Flyway history остаются. ~2 с, сервисы перезапускать не нужно.
#       Этого достаточно для стабильных метрик.
#   -Level Full - DROP SCHEMA public CASCADE, затем рестарт Java-сервисов,
#       и Flyway накатывает схему заново. ~60 с, но даёт ровно то же
#       состояние, что чистый `down -v` + `up`, только без пересборки
#       образов и без потери справочников из кода миграций.
#
# Запуск:
#   powershell -ExecutionPolicy Bypass -File 00b-reset-data.ps1
#   powershell -ExecutionPolicy Bypass -File 00b-reset-data.ps1 -Level Full
#   powershell -ExecutionPolicy Bypass -File 00b-reset-data.ps1 -WhatIf

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('Data', 'Full')]
    [string]$Level = 'Data',

    # После сброса сгенерировать пул карт. 0 - не генерировать.
    # 5000 карт: все акты демо вместе прогоняют ~15 000 транзакций, то есть
    # ~3 транзакции на карту. При пуле 500 на карту приходилось ~30 платежей
    # по ~255 тыс. - часть карт выбивала баланс и давала код 51.
    [int]$GenerateCards = 5000,

    # Выровнять баланс активных карт. 0 - оставить случайный разброс
    # генератора (1M..50M).
    # 20 млн на карту: при ~3 транзакциях по 255 тыс. запас более чем 25-кратный,
    # поэтому отказов по недостатку средств за демо не будет вообще.
    # Дневной лимит (5-30 млн) при этом остаётся рабочим ограничителем.
    [long]$EvenBalance = 20000000,

    [string]$Container = 'smp-postgres',
    [string]$DbUser = 'smp_user',
    [string]$DbName = 'smp_db'
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '0б' -Title "Сброс данных стенда (уровень: $Level)"

# --- Проверка контейнера -----------------------------------------------------
$running = docker ps --filter "name=^/$Container$" --format '{{.Names}}'
if (-not $running) {
    Write-Fail "Контейнер '$Container' не запущен. Сначала 00-setup.ps1."
    exit 1
}

function Invoke-Psql {
    <#
        Запускает psql в контейнере и возвращает вывод как массив строк.

        ПОЧЕМУ ЗДЕСЬ $ErrorActionPreference = 'Continue'.
        psql пишет в stderr не только ошибки, но и NOTICE - например
        "drop cascades to 18 other objects" при DROP SCHEMA. PowerShell 5.1
        при 'Stop' заворачивает любую строку stderr нативной команды в
        NativeCommandError и роняет скрипт, хотя команда выполнилась успешно.
        Поэтому приоритет ошибок понижается локально, а успех определяется
        ТОЛЬКО по коду возврата $LASTEXITCODE.
    #>
    param(
        [Parameter(Mandatory)][string]$Sql,
        [switch]$TuplesOnly
    )

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $psqlArgs = @('-U', $DbUser, '-d', $DbName, '-v', 'ON_ERROR_STOP=1')
        if ($TuplesOnly) { $psqlArgs += @('-t', '-A') }
        $psqlArgs += @('-c', $Sql)

        $output = & docker exec $Container psql @psqlArgs 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }

    if ($exitCode -ne 0) {
        throw "SQL завершился с кодом $exitCode`:$([Environment]::NewLine)$(($output | Out-String).Trim())"
    }
    return @($output | ForEach-Object { $_.ToString() })
}

function Invoke-Sql {
    <# Выполняет SQL и печатает вывод psql как есть. #>
    param(
        [Parameter(Mandatory)][string]$Sql,
        [switch]$Quiet
    )

    $output = Invoke-Psql -Sql $Sql
    if (-not $Quiet) { $output | Out-Host }
    return $output
}

function Invoke-SqlScalar {
    <#
        Возвращает ОДНО значение без заголовков и рамки.

        Обычный `psql -c` печатает таблицу с шапкой ("?column?" и разделители),
        поэтому парсить его для чисел нельзя. -t убирает заголовки и обрамление,
        -A убирает выравнивание. Результат - чистая строка значения.
    #>
    param([Parameter(Mandatory)][string]$Sql)

    $output = Invoke-Psql -Sql $Sql -TuplesOnly
    return (($output | Out-String).Trim())
}

function Get-SafeTableCount {
    <#
        Количество строк в таблице или маркер отсутствия.

        Нужен для снимка "ДО": при повторном запуске -Level Full сразу после
        предыдущего полного сброса схема может быть ещё пуста, и наивный
        select count(*) упал бы с "relation does not exist" до начала работы.
    #>
    param([Parameter(Mandatory)][string]$Table)

    $exists = Invoke-SqlScalar -Sql "select to_regclass('public.$Table') is not null"
    if ($exists -ne 't') { return 'нет таблицы' }

    return (Invoke-SqlScalar -Sql "select count(*) from $Table")
}

function Get-SafeBalanceRange {
    <# min/max баланса активных карт или маркер отсутствия таблицы. #>
    $exists = Invoke-SqlScalar -Sql "select to_regclass('public.cards') is not null"
    if ($exists -ne 't') {
        return [pscustomobject]@{ Min = 'нет таблицы'; Max = 'нет таблицы'; Spent = 'нет таблицы' }
    }

    $min = Invoke-SqlScalar -Sql "select coalesce(min(available_balance), 0) from cards where status = 'ACTIVE'"
    $max = Invoke-SqlScalar -Sql "select coalesce(max(available_balance), 0) from cards where status = 'ACTIVE'"
    $spent = Invoke-SqlScalar -Sql "select count(*) from cards where status = 'ACTIVE' and available_balance < 100000"

    return [pscustomobject]@{ Min = $min; Max = $max; Spent = $spent }
}

# --- Снимок ДО ---------------------------------------------------------------
Write-Host '  Состояние ДО сброса:' -ForegroundColor Cyan

$beforeCards = Get-SafeTableCount -Table 'cards'
$beforeTx = Get-SafeTableCount -Table 'transactions'
$balances = Get-SafeBalanceRange

Write-Metric -Name 'Карты' -Value $beforeCards
Write-Metric -Name 'Транзакции' -Value $beforeTx
Write-Metric -Name 'Баланс активных: min' -Value $balances.Min
Write-Metric -Name 'Баланс активных: max' -Value $balances.Max

# Оценка деградации: сколько активных карт уже не могут провести платёж.
if ($balances.Spent -match '^\d+$' -and [long]$balances.Spent -gt 0) {
    Write-Note "Карт с балансом меньше 100 000: $($balances.Spent). Именно они дают код 51 и портят долю отказов между прогонами."
}

Write-Host ''
Write-Do "Применяю сброс (уровень $Level)"

# --- Уровень Data ------------------------------------------------------------
if ($Level -eq 'Data') {
    Write-Do 'TRUNCATE операционных таблиц (справочники и Flyway history сохраняются)'

    # reservations и reservation_rollbacks связаны FK - чистим вместе.
    # cards чистим полностью: иначе останутся карты с нулевым балансом,
    # а генератор добавит новые поверх старых.
    $truncate = @'
TRUNCATE TABLE
    reservation_rollbacks,
    reservations,
    limit_usage,
    outbox_event,
    card_notifications,
    transactions,
    cards
RESTART IDENTITY CASCADE;
'@

    if ($PSCmdlet.ShouldProcess("$DbName (Data)", 'TRUNCATE операционных таблиц')) {
        $null = Invoke-Sql -Quiet -Sql $truncate
        Write-Host '    операционные таблицы очищены' -ForegroundColor Green
    }
}

# --- Уровень Full ------------------------------------------------------------
if ($Level -eq 'Full') {
    Write-Do 'DROP SCHEMA public CASCADE + пересоздание схемы'
    Write-Note 'Flyway накатит миграции заново при старте сервисов - это и есть чистое состояние.'

    if ($PSCmdlet.ShouldProcess("$DbName (Full)", 'DROP SCHEMA public CASCADE')) {
        $null = Invoke-Sql -Quiet -Sql 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;'
    }

    # Flyway создаёт объекты от имени пользователя БД, поэтому права нужны сразу.
    $null = Invoke-Sql -Quiet -Sql "GRANT ALL ON SCHEMA public TO $DbUser;"

    Write-Do 'Перезапуск Java-сервисов (схема исчезла, HikariCP-пулы держат мёртвые коннекты)'

    # Имена контейнеров НЕ хардкодим: compose создаёт smp-terminal-simulator-1,
    # когда сервис поднят через scale, и жёсткое имя молча пропускается.
    # Ищем по префиксу среди запущенных.
    $servicePrefixes = @(
        'card-management',
        'authorization',
        'transaction-logger',
        'merchant-acquirer',
        'switch',
        'gateway',
        'terminal-simulator',
        'notification'
    )

    $runningSmp = docker ps --filter name=smp- --format '{{.Names}}'
    $services = @(
        foreach ($prefix in $servicePrefixes) {
            $runningSmp | Where-Object { $_ -match "^smp-$prefix(-\d+)?$" }
        }
    )

    if ($services.Count -eq 0) {
        Write-Fail 'Не найден ни один контейнер Java-сервисов. Проверьте: docker ps --filter name=smp-'
        exit 1
    }

    Write-Note "Перезапускаю: $($services -join ', ')"
    if ($PSCmdlet.ShouldProcess('Java-сервисы', 'docker restart')) {
        docker restart @services | Out-Host
    }

    Write-Host ''
    Write-Host '  Ждём, пока Flyway накатит миграции и сервисы станут healthy:' -ForegroundColor Cyan
    $checks = @(
        @{ Name = 'Gateway';   Url = "$($script:Urls.Gateway)/health" },
        @{ Name = 'Card Mgmt'; Url = "$($script:Urls.CardMgmt)/health" },
        @{ Name = 'Terminal';  Url = "$($script:Urls.Terminal)/health" }
    )
    $failed = @()
    foreach ($check in $checks) {
        if (-not (Wait-Endpoint -Url $check.Url -Name $check.Name -TimeoutSec 240)) {
            $failed += $check.Name
        }
    }
    if ($failed.Count -gt 0) {
        Write-Fail "Не поднялись: $($failed -join ', '). Смотрите: docker logs --tail=100 smp-card-management"
        exit 1
    }

    # Справочники BIN создаются миграцией V5.2 - после DROP они вернулись.
    $bins = Invoke-SqlScalar -Sql 'select count(*) from bin_issuers'
    Write-Metric -Name 'bin_issuers восстановлены' -Value $bins
    if ($bins -eq '0') {
        Write-Fail 'bin_issuers пуст - миграция V5.2 не накатилась. Генерация карт упадёт.'
        exit 1
    }
}

# --- Пул карт ----------------------------------------------------------------
if ($GenerateCards -gt 0) {
    Write-Host ''
    Write-Do "Генерация пула карт: $GenerateCards"

    $binsList = Invoke-SqlScalar -Sql "select string_agg(bin, ',' order by bin) from bin_issuers"
    $binArray = @($binsList -split ',')

    $body = @{ count = $GenerateCards; bins = $binArray } | ConvertTo-Json -Compress

    if ($PSCmdlet.ShouldProcess('Card Management', "сгенерировать $GenerateCards карт")) {
        try {
            $null = Invoke-RestMethod `
                -Method Post `
                -Uri "$($script:Urls.CardMgmt)/api/cards/generate" `
                -ContentType 'application/json; charset=utf-8' `
                -Body $body `
                -TimeoutSec 120
            Write-Host "    сгенерировано $GenerateCards карт (BIN: $($binArray -join ', '))" -ForegroundColor Green
        }
        catch {
            Write-Fail "Генерация не удалась: $($_.Exception.Message)"
            Write-Note 'Проверьте: docker logs --tail=50 smp-card-management'
            exit 1
        }
    }
}

# --- Выравнивание балансов ---------------------------------------------------
if ($EvenBalance -gt 0) {
    Write-Host ''
    Write-Do "Выравнивание баланса активных карт: $EvenBalance"

    # Смысл: у генератора разброс 1M..50M, поэтому доля отказов по балансу
    # зависит от случайной выборки. Фиксированный баланс убирает эту случайность.
    if ($PSCmdlet.ShouldProcess('cards', "UPDATE available_balance = $EvenBalance")) {
        $null = Invoke-Sql -Quiet -Sql "UPDATE cards SET available_balance = $EvenBalance WHERE status = 'ACTIVE';"
        Write-Host '    балансы выровнены' -ForegroundColor Green
    }
}

# --- Очистка очередей --------------------------------------------------------
Write-Host ''
Write-Do 'Проверка очередей RabbitMQ'

try {
    $live = Get-RabbitLiveTotal
    foreach ($queue in $live.Queues) {
        $state = if ($queue.Ready -eq 0) { 'пусто' } else { "!!! $($queue.Ready) сообщений" }
        Write-Host ("    {0,-26} ready={1,-6} consumers={2}  {3}" -f $queue.Queue, $queue.Ready, $queue.Consumers, $state)
    }

    $noConsumers = @($live.Queues | Where-Object { $_.Consumers -eq 0 -and $_.Queue -notlike '*-dlq' })
    if ($noConsumers.Count -gt 0 -and $Level -eq 'Full') {
        # После рестарта консьюмеры подключаются не мгновенно - даём им время
        # и показываем фактическое состояние, а не пугаем пустотой.
        Write-Note 'Консьюмеры ещё не подключились после рестарта - ждём 15 с.'
        Start-Sleep -Seconds 15
        $live = Get-RabbitLiveTotal
        foreach ($queue in $live.Queues) {
            Write-Host ("    {0,-26} ready={1,-6} consumers={2}" -f $queue.Queue, $queue.Ready, $queue.Consumers)
        }
    }

    $stale = @($live.Queues | Where-Object { $_.Ready -gt 0 -and $_.Consumers -eq 0 })
    if ($stale.Count -gt 0) {
        Write-Note 'Сообщения лежат в очередях без консьюмеров - это остатки прошлых прогонов. После рестарта сервисов они разберутся сами.'
    }
}
catch {
    Write-Note "Management API RabbitMQ недоступен ($($_.Exception.Message)). Пропускаю - на метрики это не влияет."
}

# --- Снимок ПОСЛЕ ------------------------------------------------------------
Write-Host ''
Write-Host ''
Write-Host '  Состояние ПОСЛЕ сброса:' -ForegroundColor Cyan

$afterCards = Invoke-SqlScalar -Sql "select count(*) from cards where status = 'ACTIVE'"
$afterTx = Invoke-SqlScalar -Sql 'select count(*) from transactions'
$afterMin = Invoke-SqlScalar -Sql "select coalesce(min(available_balance), 0) from cards where status = 'ACTIVE'"
$afterMax = Invoke-SqlScalar -Sql "select coalesce(max(available_balance), 0) from cards where status = 'ACTIVE'"

Write-Metric -Name 'Активных карт' -Value $afterCards -Color Green
Write-Metric -Name 'Транзакций' -Value $afterTx -Color Green
Write-Metric -Name 'Баланс активных: min' -Value $afterMin
Write-Metric -Name 'Баланс активных: max' -Value $afterMax

Add-Journal -Act '00b-reset' -Data @{
    Level        = $Level
    ActiveCards  = $afterCards
    Transactions = $afterTx
    EvenBalance  = $EvenBalance
    Generated    = $GenerateCards
}

Write-Host ''
Write-Host '  Стенд в воспроизводимом состоянии.' -ForegroundColor Green
Write-Note 'Дальше: 00-setup.ps1 -SkipCompose -SkipWarmup для прогрева, затем демо.'
