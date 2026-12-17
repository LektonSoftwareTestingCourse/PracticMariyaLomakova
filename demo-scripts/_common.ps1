# _common.ps1 - общие настройки и функции для демо-скриптов практики 8 (модуль 8).
#
# Не запускается напрямую. Подключается из скриптов актов строкой:
#     . "$PSScriptRoot\_common.ps1"
#
# Здесь собрано всё, что повторяется в актах: адреса стенда, запуск прогона
# симулятора, чтение метрик из Prometheus, единое оформление вывода и журнал
# прогона (чтобы в финале показать сводку по всем актам).

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# --- Пути -------------------------------------------------------------------
# Скрипт лежит в <repo>/demo-scripts, поэтому корень репозитория (там находятся
# docker-compose.yaml и .env) - один уровень вверх.
$script:PracticDir = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:JournalPath = Join-Path $PSScriptRoot 'demo-run.log.json'

# --- Адреса стенда (значения по умолчанию из Practic/.env) -------------------
$script:Urls = [ordered]@{
    Gateway     = 'http://localhost:8080'
    CardMgmt    = 'http://localhost:8081'
    Switch      = 'http://localhost:8082'
    Terminal    = 'http://localhost:8085'
    Prometheus  = 'http://localhost:9090'
    Grafana     = 'http://localhost:3001'
    RabbitUi    = 'http://localhost:15672'
}

$script:Dashboards = [ordered]@{
    'system-overview'                 = "$($script:Urls.Grafana)/d/system-overview"
    'gateway-observability'           = "$($script:Urls.Grafana)/d/gateway-observability"
    'terminal-simulator-observability' = "$($script:Urls.Grafana)/d/terminal-simulator-observability"
    'transaction-logger-observability' = "$($script:Urls.Grafana)/d/transaction-logger-observability"
    'authorization-observability'     = "$($script:Urls.Grafana)/d/authorization-observability"
    'rabbitmq-queues'                 = "$($script:Urls.Grafana)/d/rabbitmq-queues"
    'rabbitmq-ui'                     = "$($script:Urls.RabbitUi)/#/queues"
}

# Окно агрегации для PromQL. Скрейп Prometheus идёт раз в 15 с, поэтому
# окно короче минуты даёт рваные графики.
$script:RateWindow = 60

# Канонический список сервисов СМП. Метрика up отдаёт ещё и rabbitmq, но в
# демо "семь сервисов" - это ровно этот список, и порядок здесь осмысленный.
$script:ServiceNames = @(
    'gateway'
    'switch'
    'authorization'
    'card-management'
    'terminal-simulator'
    'merchant-acquirer'
    'transaction-logger'
)

# --- Оформление вывода -------------------------------------------------------

function Write-Act {
    param(
        [Parameter(Mandatory)][string]$Number,
        [Parameter(Mandatory)][string]$Title
    )
    Write-Host ''
    Write-Host ('=' * 72) -ForegroundColor DarkCyan
    Write-Host ("  АКТ $Number. $Title") -ForegroundColor Cyan
    Write-Host ('=' * 72) -ForegroundColor DarkCyan
}

function Write-Say {
    <#
        Реплика лектора: то, что нужно проговорить вслух. Печатается с отступом,
        чтобы в терминале визуально отличалось от технического вывода.
    #>
    param([Parameter(Mandatory)][string]$Text)
    Write-Host ''
    foreach ($line in ($Text -split "`n")) {
        Write-Host "  > $line" -ForegroundColor Gray
    }
    Write-Host ''
}

function Write-Do {
    <# Что делает лектор прямо сейчас (действие, а не реплика). #>
    param([Parameter(Mandatory)][string]$Text)
    Write-Host "  [действие] $Text" -ForegroundColor Yellow
}

function Write-Note {
    param([Parameter(Mandatory)][string]$Text)
    Write-Host "  [заметка] $Text" -ForegroundColor DarkYellow
}

function Write-Metric {
    <# Строка метрики: имя - значение, выровнено по колонкам. #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][object]$Value,
        [string]$Unit = '',
        [string]$Color = 'White'
    )

    # Ноль - это значение, а не отсутствие данных. Проверять нужно именно тип:
    # PowerShell приводит пустую строку к нулю, поэтому наивное
    # ($Value -eq '') считает 0 отсутствием данных и печатает "нет данных".
    $isEmptyString = ($Value -is [string]) -and ([string]::IsNullOrEmpty($Value))
    $shown = if ($null -eq $Value -or $isEmptyString) { 'нет данных' } else { "$Value$Unit" }

    Write-Host ("    {0,-34} {1}" -f $Name, $shown) -ForegroundColor $Color
}

function Write-Fail {
    param([Parameter(Mandatory)][string]$Text)
    Write-Host "  [ошибка] $Text" -ForegroundColor Red
}

function Open-Dashboard {
    <# Открывает дашборд Grafana в браузере по умолчанию. #>
    param([Parameter(Mandatory)][string]$Name)
    if (-not $script:Dashboards.Contains($Name)) {
        throw "Неизвестный дашборд '$Name'. Доступны: $($script:Dashboards.Keys -join ', ')"
    }
    $url = $script:Dashboards[$Name]
    Write-Do "Открываю дашборд: $url"
    Start-Process $url | Out-Null
}

# --- Прогон симулятора -------------------------------------------------------

function Invoke-LoadRun {
    <#
        Запускает прогон через генератор терминалов и возвращает сводку.
        Синхронный вызов: метод /run отвечает только после обработки всех
        транзакций, поэтому строка ниже "висит" на всё время прогона - это норма.
    #>
    param(
        [int]$Count = 500,
        [int]$Tps = 25,
        [string]$Scenario = 'normal',
        [int]$TimeoutSec = 900
    )

    $body = @{ count = $Count; scenario = $Scenario; tps = $Tps } | ConvertTo-Json -Compress
    Write-Do "Прогон: $Count транзакций, запрошено $Tps TPS, сценарий '$Scenario'"

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $response = Invoke-RestMethod `
            -Method Post `
            -Uri "$($script:Urls.Terminal)/api/simulator/terminal/run" `
            -ContentType 'application/json; charset=utf-8' `
            -Body $body `
            -TimeoutSec $TimeoutSec
    }
    catch {
        $watch.Stop()
        throw "Прогон не выполнился за $($watch.Elapsed.TotalSeconds.ToString('0')) с: $($_.Exception.Message). Проверьте, что контейнер smp-terminal-simulator запущен и отвечает на $($script:Urls.Terminal)/health"
    }
    $watch.Stop()

    $summary = ConvertTo-RunSummary `
        -Response $response `
        -Count $Count `
        -RequestedTps $Tps `
        -FallbackElapsedSec $watch.Elapsed.TotalSeconds

    Write-RunSummary -Run $summary
    return $summary
}

function ConvertTo-RunSummary {
    <#
        Превращает ответ симулятора в сводку. Вынесено отдельно, потому что
        одинаково нужно и для синхронного, и для фонового прогона.
    #>
    param(
        [Parameter(Mandatory)]$Response,
        [Parameter(Mandatory)][int]$Count,
        [Parameter(Mandatory)][int]$RequestedTps,
        [Parameter(Mandatory)][double]$FallbackElapsedSec
    )

    $codes = @{}
    $rateLimited = 0
    $networkFailures = 0

    foreach ($tx in $Response.transactions) {
        $code = if ([string]::IsNullOrEmpty($tx.responseCode)) { 'нет кода' } else { $tx.responseCode }
        if ($codes.ContainsKey($code)) { $codes[$code]++ } else { $codes[$code] = 1 }

        # 429 приходит не кодом авторизации, а текстом сетевой ошибки:
        # rate limiter Gateway отсекает запрос до маршрутизации.
        if ($tx.declineReason -and $tx.declineReason -match '429') { $rateLimited++ }
        if ([string]::IsNullOrEmpty($tx.responseCode)) { $networkFailures++ }
    }

    $elapsedSec = if ($null -ne $Response.elapsedMs -and $Response.elapsedMs -gt 0) {
        $Response.elapsedMs / 1000.0
    }
    else {
        $FallbackElapsedSec
    }

    return [pscustomobject]@{
        RequestedCount  = $Count
        RequestedTps    = $RequestedTps
        Submitted       = $Response.totalSubmitted
        Approved        = $Response.approved
        Declined        = $Response.declined
        ElapsedMs       = $Response.elapsedMs
        ActualTps       = [math]::Round($Response.totalSubmitted / $elapsedSec, 1)
        TpsRatio        = [math]::Round(($Response.totalSubmitted / $elapsedSec) / $RequestedTps, 2)
        Codes           = $codes
        RateLimited     = $rateLimited
        NetworkFailures = $networkFailures
    }
}

function Start-LoadRunBackground {
    <#
        Запускает прогон в отдельном процессе PowerShell и сразу возвращает
        объект задания. Нужно актам, где важно смотреть на метрики ВО ВРЕМЯ
        прогона: /run синхронный и иначе заблокировал бы консоль до конца.
    #>
    param(
        [int]$Count = 500,
        [int]$Tps = 100,
        [string]$Scenario = 'normal'
    )

    $body = @{ count = $Count; scenario = $Scenario; tps = $Tps } | ConvertTo-Json -Compress
    $url = "$($script:Urls.Terminal)/api/simulator/terminal/run"

    Write-Do "Фоновый прогон: $Count транзакций, запрошено $Tps TPS"

    return Start-Job -ScriptBlock {
        param($Url, $Body)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $response = Invoke-RestMethod -Method Post -Uri $Url `
            -ContentType 'application/json; charset=utf-8' -Body $Body -TimeoutSec 900
        $watch.Stop()
        [pscustomobject]@{ Response = $response; Seconds = $watch.Elapsed.TotalSeconds }
    } -ArgumentList $url, $body
}

function Receive-LoadRun {
    <# Дожидается фонового прогона и возвращает сводку. #>
    param(
        [Parameter(Mandatory)]$Job,
        [Parameter(Mandatory)][int]$Count,
        [Parameter(Mandatory)][int]$RequestedTps
    )

    $null = Wait-Job -Job $Job -Timeout 900
    if ($Job.State -ne 'Completed') {
        Stop-Job -Job $Job
        Remove-Job -Job $Job -Force
        throw "Фоновый прогон не завершился за 900 с (состояние: $($Job.State))."
    }

    $payload = Receive-Job -Job $Job
    Remove-Job -Job $Job -Force

    $summary = ConvertTo-RunSummary `
        -Response $payload.Response `
        -Count $Count `
        -RequestedTps $RequestedTps `
        -FallbackElapsedSec $payload.Seconds

    Write-RunSummary -Run $summary
    return $summary
}

function Write-RunSummary {
    param([Parameter(Mandatory)]$Run)

    Write-Host ''
    Write-Metric -Name 'Отправлено'        -Value $Run.Submitted
    Write-Metric -Name 'Одобрено'          -Value $Run.Approved  -Color Green
    Write-Metric -Name 'Отклонено'         -Value $Run.Declined  -Color DarkYellow
    Write-Metric -Name 'Длительность'      -Value $Run.ElapsedMs -Unit ' мс'
    Write-Metric -Name 'Фактический TPS'   -Value $Run.ActualTps -Color Cyan
    Write-Metric -Name 'Отношение к заданному' -Value ("x" + $Run.TpsRatio)

    if ($Run.Codes.Count -gt 0) {
        $codesText = ($Run.Codes.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '
        Write-Metric -Name 'Коды ответов' -Value $codesText
    }
    if ($Run.RateLimited -gt 0) {
        Write-Note "Rate limiter Gateway отсек $($Run.RateLimited) запросов (429). Это защита, а не дефект."
    }
    if ($Run.NetworkFailures -gt 0) {
        Write-Note "Сетевых сбоев без кода ответа: $($Run.NetworkFailures)."
    }

    # Код 51 - недостаточно средств. Массовые 51 означают исчерпанный пул карт,
    # и тогда перцентили считаются по отказам, а не по нормальному потоку.
    $balanceDeclines = if ($Run.Codes.ContainsKey('51')) { $Run.Codes['51'] } else { 0 }
    if ($balanceDeclines -gt 0 -and $Run.Approved -lt ($Run.Submitted * 0.9)) {
        Write-Note "Код 51 (недостаточно средств) у $balanceDeclines транзакций. Пул карт исчерпан - перегенерируйте: 00-setup.ps1 или POST /api/cards/generate."
    }

    # Заданный TPS ниже по факту - главный сигнал "генератор уперся в потолок".
    if ($Run.TpsRatio -lt 0.85) {
        Write-Note "Факт ниже запроса на $([math]::Round((1 - $Run.TpsRatio) * 100))% - либо колено системы, либо потолок генератора."
    }
}

# --- Метрики из Prometheus ---------------------------------------------------

function Get-PromScalar {
    <# Одно число по запросу. null, если серии нет (панель пуста). #>
    param([Parameter(Mandatory)][string]$Query)
    $encoded = [uri]::EscapeDataString($Query)
    try {
        $resp = Invoke-RestMethod -Uri "$($script:Urls.Prometheus)/api/v1/query?query=$encoded" -TimeoutSec 20
    }
    catch {
        throw "Prometheus недоступен ($($script:Urls.Prometheus)). Поднимите профиль observability: docker compose --profile observability up -d"
    }
    if (-not $resp.data.result -or $resp.data.result.Count -eq 0) { return $null }
    return [double]$resp.data.result[0].value[1]
}

function Get-PromVector {
    <# Набор серий: массив объектов с полями Labels (хэш) и Value. #>
    param([Parameter(Mandatory)][string]$Query)
    $encoded = [uri]::EscapeDataString($Query)
    $resp = Invoke-RestMethod -Uri "$($script:Urls.Prometheus)/api/v1/query?query=$encoded" -TimeoutSec 20
    if (-not $resp.data.result) { return @() }
    $items = foreach ($row in $resp.data.result) {
        [pscustomobject]@{ Labels = $row.metric; Value = [double]$row.value[1] }
    }
    return @($items)
}

function Expand-RateWindow {
    <#
        Подставляет окно rate в шаблон запроса.

        Через оператор -f этого делать нельзя: фигурные скобки в PromQL
        ({application="gateway"}) PowerShell воспринимает как плейсхолдеры
        формата и падает с "Input string was not in a correct format".
        Поэтому окно вставляется простой заменой токена.
    #>
    param([Parameter(Mandatory)][string]$Template)
    return $Template.Replace('__WINDOW__', [string]$script:RateWindow)
}

function Get-ExternalTps {
    <# Ровно то же выражение, что и на панели "External TPS (через Gateway)". #>
    $q = Expand-RateWindow 'sum(rate(http_server_requests_seconds_count{application="gateway",uri="UNKNOWN"}[__WINDOW__s]))'
    return Get-PromScalar -Query $q
}

function Get-ExternalTpsTotal {
    <#
        Абсолютный счётчик внешних транзакций Gateway (для проверки 1:1 с
        числом отправленных).

        Читается напрямую с /actuator/prometheus Gateway, а НЕ из Prometheus.
        Prometheus скрейпит раз в 15 с, поэтому значение из него отстаёт от
        реальности на целый интервал скрейпа: сравнение "до/после" захватывало
        хвост предыдущего прогона и давало ложное расхождение (замерено: +314
        на прогоне 2000 транзакций). Actuator отдаёт счётчик на момент запроса.

        Суммируются все статусы (200 и 429): каждый отправленный запрос даёт
        ровно один ответ, поэтому полная сумма сопоставима с totalSubmitted.
    #>
    try {
        $response = Invoke-WebRequest `
            -Uri "$($script:Urls.Gateway)/actuator/prometheus" `
            -UseBasicParsing -TimeoutSec 10
    }
    catch {
        throw "Gateway actuator недоступен ($($script:Urls.Gateway)/actuator/prometheus): $($_.Exception.Message)"
    }

    $total = 0.0
    foreach ($line in ($response.Content -split "`n")) {
        if ($line -match '^http_server_requests_seconds_count\{[^}]*uri="UNKNOWN"[^}]*\}\s+(\S+)') {
            $total += [double]::Parse($Matches[1], [System.Globalization.CultureInfo]::InvariantCulture)
        }
    }
    return $total
}

function Get-Percentile {
    <#
        Перцентиль latency по сервису. По умолчанию исключён синхронный
        /api/simulator/terminal/run: его длительность - это время всего прогона,
        а не latency запроса, и он тянет p95 в секунды.
    #>
    param(
        [Parameter(Mandatory)][string]$Application,
        [double]$Quantile = 0.95,
        [switch]$IncludeRunEndpoint
    )

    $uriFilter = if ($IncludeRunEndpoint) { '' } else { ',uri!="/api/simulator/terminal/run"' }
    $template = 'histogram_quantile(__QUANTILE__, sum by (le) (rate(http_server_requests_seconds_bucket{application="__APP__"__URIFILTER__}[__WINDOW__s])))'
    $q = Expand-RateWindow $template
    $q = $q.Replace('__QUANTILE__', $Quantile.ToString([System.Globalization.CultureInfo]::InvariantCulture))
    $q = $q.Replace('__APP__', $Application).Replace('__URIFILTER__', $uriFilter)

    $seconds = Get-PromScalar -Query $q
    if ($null -eq $seconds) { return $null }
    return [math]::Round($seconds * 1000, 0)
}

function Get-AverageLatency {
    <# Среднее по сервису - только для того, чтобы показать, как оно прячет хвост. #>
    param([Parameter(Mandatory)][string]$Application)

    $sumQ = Expand-RateWindow 'sum(rate(http_server_requests_seconds_sum{application="__APP__",uri!="/api/simulator/terminal/run"}[__WINDOW__s]))'
    $cntQ = Expand-RateWindow 'sum(rate(http_server_requests_seconds_count{application="__APP__",uri!="/api/simulator/terminal/run"}[__WINDOW__s]))'
    $sumQ = $sumQ.Replace('__APP__', $Application)
    $cntQ = $cntQ.Replace('__APP__', $Application)

    $sum = Get-PromScalar -Query $sumQ
    $cnt = Get-PromScalar -Query $cntQ
    if ($null -eq $sum -or $null -eq $cnt -or $cnt -eq 0) { return $null }
    return [math]::Round(($sum / $cnt) * 1000, 0)
}

function Get-GlobalP95 {
    $q = Expand-RateWindow 'histogram_quantile(0.95, sum(rate(http_server_requests_seconds_bucket{uri!="/api/simulator/terminal/run"}[__WINDOW__s])) by (le))'
    $seconds = Get-PromScalar -Query $q
    if ($null -eq $seconds) { return $null }
    return [math]::Round($seconds * 1000, 0)
}

function Get-ServiceUp {
    <#
        Состояние сервисов по метрике up - верхний ряд зелёных плиток.
        Возвращается ровно $script:ServiceNames в его порядке: метрика up
        отдаёт ещё и rabbitmq, но в демо "семь сервисов" - это список ниже.
        #>
    $rows = Get-PromVector -Query 'up{application=~".+"}'
    $byName = @{}
    foreach ($row in $rows) {
        $byName[$row.Labels.application] = ($row.Value -eq 1)
    }

    $result = foreach ($name in $script:ServiceNames) {
        [pscustomobject]@{
            Service = $name
            Up      = if ($byName.ContainsKey($name)) { $byName[$name] } else { $false }
        }
    }
    return @($result)
}

function Get-RabbitBacklog {
    <# Сводка очередей: Ready, Unacked, consumer utilisation. #>
    [pscustomobject]@{
        Ready       = (Get-PromScalar -Query 'sum(rabbitmq_queue_messages_ready)')
        Unacked     = (Get-PromScalar -Query 'sum(rabbitmq_queue_messages_unacked)')
        Utilisation = (Get-PromScalar -Query 'max(rabbitmq_queue_consumer_utilisation)')
        ByQueue     = @(Get-PromVector -Query 'sum by (queue) (rabbitmq_queue_messages_ready)')
    }
}

function Get-RabbitQueuesLive {
    <#
        Живые значения очередей из Management API RabbitMQ, а не из Prometheus.

        Зачем: Prometheus скрейпит раз в 15 с. Backlog, который вырос и
        разобрался между двумя скрейпами, в метриках не появится вообще -
        в акте 5б это ровно тот случай. Management API отдаёт состояние
        в момент запроса, поэтому им и надо мерить рост.

        Grafana при этом всё равно показывает скрейпы раз в 15 с - поэтому
        в акте 5б backlog надо ещё и "подержать", иначе график его не поймает.
    #>
    param(
        [string]$User = 'smp',
        [string]$Password = 'smp'
    )

    $pair = '{0}:{1}' -f $User, $Password
    $auth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($pair))
    $headers = @{ Authorization = "Basic $auth" }

    try {
        $api = Invoke-RestMethod -Uri "$($script:Urls.RabbitUi)/api/queues" -Headers $headers -TimeoutSec 10
    }
    catch {
        throw "RabbitMQ Management API недоступен ($($script:Urls.RabbitUi)). Проверьте, что контейнер smp-rabbitmq запущен и логин/пароль smp/smp."
    }

    $items = foreach ($queue in $api) {
        [pscustomobject]@{
            Queue     = $queue.name
            Ready     = [int]$queue.messages_ready
            Unacked   = [int]$queue.messages_unacknowledged
            Consumers = [int]$queue.consumers
        }
    }

    return @($items | Sort-Object Queue)
}

function Get-RabbitLiveTotal {
    <# Суммарные Ready и Unacked по всем очередям, живым запросом. #>
    $queues = Get-RabbitQueuesLive
    $ready = ($queues | Measure-Object -Property Ready -Sum).Sum
    $unacked = ($queues | Measure-Object -Property Unacked -Sum).Sum
    return [pscustomobject]@{ Ready = [int]$ready; Unacked = [int]$unacked; Queues = $queues }
}

function Wait-RabbitBacklogVisible {
    <#
        Ждёт, пока backlog продержится достаточно долго, чтобы его поймал
        скрейп Prometheus (15 с) и показал график Grafana.

        Пока консьюмер остановлен, backlog не меняется - достаточно просто
        подождать. Это превращает акт 5б из "моргнуло и исчезло" в
        "зал видит, как очередь стоит".
    #>
    param(
        [int]$Seconds = 20,
        [scriptblock]$OnTick
    )

    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $live = Get-RabbitLiveTotal
        if ($OnTick) { & $OnTick $live }
        else {
            Write-Host ("    {0}  Ready={1}  Unacked={2}" -f (Get-Date -Format 'HH:mm:ss'), $live.Ready, $live.Unacked) -ForegroundColor DarkGray
        }
        Start-Sleep -Seconds 3
    }
}

function Watch-Metric {
    <#
        Пока прогон идёт в фоне, снимает значение метрики каждые $IntervalSec
        и возвращает пик. Нужно для Unacked/Ready: они живут секунды.
    #>
    param(
        [Parameter(Mandatory)][string]$Query,
        [int]$DurationSec = 60,
        [int]$IntervalSec = 2
    )

    $samples = @()
    $deadline = (Get-Date).AddSeconds($DurationSec)
    do {
        $value = Get-PromScalar -Query $Query
        if ($null -ne $value) {
            $samples += [pscustomobject]@{ At = (Get-Date); Value = $value }
            Write-Host ("    {0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), [math]::Round($value, 2)) -ForegroundColor DarkGray
        }
        Start-Sleep -Seconds $IntervalSec
    } while ((Get-Date) -lt $deadline)

    $peak = if ($samples.Count -gt 0) { ($samples | Measure-Object -Property Value -Maximum).Maximum } else { $null }
    return [pscustomobject]@{ Samples = $samples; Peak = $peak }
}

# --- Проверки готовности -----------------------------------------------------

function Test-HttpOk {
    param(
        [Parameter(Mandatory)][string]$Url,
        [int]$TimeoutSec = 3
    )
    try {
        Invoke-WebRequest -Uri $Url -TimeoutSec $TimeoutSec -UseBasicParsing | Out-Null
        return $true
    }
    catch {
        return $false
    }
}

function Wait-Endpoint {
    <# Ждёт, пока эндпоинт начнёт отвечать. Возвращает $true при успехе. #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [string]$Name = $Url,
        [int]$TimeoutSec = 180
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    Write-Host "    ждём $Name ..." -NoNewline
    while ((Get-Date) -lt $deadline) {
        if (Test-HttpOk -Url $Url) {
            Write-Host ' готово' -ForegroundColor Green
            return $true
        }
        Write-Host '.' -NoNewline
        Start-Sleep -Seconds 3
    }
    Write-Host ' не дождались' -ForegroundColor Red
    return $false
}

function Assert-Observability {
    <# Быстрая проверка, что Prometheus и Grafana живы. #>
    if (-not (Test-HttpOk -Url "$($script:Urls.Prometheus)/-/ready")) {
        throw "Prometheus не отвечает на $($script:Urls.Prometheus). Запустите: cd $($script:PracticDir); docker compose --profile observability up -d"
    }
    if (-not (Test-HttpOk -Url "$($script:Urls.Grafana)/api/health")) {
        throw "Grafana не отвечает на $($script:Urls.Grafana). Запустите: cd $($script:PracticDir); docker compose --profile observability up -d"
    }
}

# --- Журнал прогона ----------------------------------------------------------

function Add-Journal {
    <#
        Дописывает результат акта в demo-run.log.json. Повторный запуск акта
        перезаписывает его запись - в финале остаётся по одной строке на акт.
    #>
    param(
        [Parameter(Mandatory)][string]$Act,
        [Parameter(Mandatory)][hashtable]$Data
    )

    $entries = @()
    if (Test-Path $script:JournalPath) {
        try {
            $raw = Get-Content -Raw -Path $script:JournalPath
            if ($raw.Trim()) {
                $parsed = $raw | ConvertFrom-Json
                $entries = @($parsed)
            }
        }
        catch {
            Write-Note "Журнал $($script:JournalPath) повреждён, начинаю заново."
            $entries = @()
        }
    }

    $entries = @($entries | Where-Object { $_.Act -ne $Act })
    $record = [pscustomobject]@{ Act = $Act; When = (Get-Date -Format 'HH:mm:ss'); Data = $Data }
    $entries = @($entries) + $record

    ($entries | ConvertTo-Json -Depth 6) | Set-Content -Path $script:JournalPath -Encoding UTF8
}

function Read-Journal {
    if (-not (Test-Path $script:JournalPath)) { return @() }
    $raw = Get-Content -Raw -Path $script:JournalPath
    if (-not $raw.Trim()) { return @() }
    return @($raw | ConvertFrom-Json)
}

function Clear-Journal {
    if (Test-Path $script:JournalPath) { Remove-Item $script:JournalPath -Force }
    Write-Note "Журнал прогона очищён: $($script:JournalPath)"
}

function Show-Checkpoint {
    <#
        Пауза между актами: лектор переключает экран, зал смотрит на графики.
        Enter - дальше, q - выход.
    #>
    param([string]$Hint = 'Переключите экран и нажмите Enter, чтобы продолжить (q - выход)')
    Write-Host ''
    Write-Host "  $Hint" -ForegroundColor DarkGray -NoNewline
    $answer = Read-Host
    if ($answer -eq 'q') {
        Write-Host '  Остановлено по команде лектора.' -ForegroundColor Yellow
        exit 0
    }
}
