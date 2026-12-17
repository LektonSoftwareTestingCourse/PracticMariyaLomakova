# 06-act6-knee.ps1 - Акт 6. "Колено" (5 минут) - кульминация.
#
# Экран: SMP System Overview (External TPS + P95 Latency Global + P95 by Service).
# Мысль: latency растёт нелинейно, throughput упирается в узкое место.
#
# Нагрузка идёт лестницей: 15 -> 20 -> 60 -> 120 TPS, ступень - минута.
# На графике видно плато (15-60 TPS) и излом (120 TPS): колено показывается
# вживую одним непрерывным подъёмом, а не сравнением двух разрозненных прогонов.
#
# Скрипт сравнивает p95 с базой из акта 3 (если журнал есть) и показывает
# p95 по каждому сервису - чтобы было видно, ГДЕ растёт.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 06-act6-knee.ps1
#         powershell -ExecutionPolicy Bypass -File 06-act6-knee.ps1 -NoLoad
#         (-NoLoad: не запускать прогон, только снять метрики после уже сделанного)

[CmdletBinding()]
param(
    # Ступени нагрузки в TPS, каждая длится $StepSeconds. Ступень ровно в
    # окно rate[60s]: перцентили на графике относятся к одной ступени и не
    # размываются соседями. Последняя ступень - за потолком системы, на ней
    # latency и ломается. Замеры 11.12.2026: 60 TPS прогретый стенд держит,
    # 120 TPS - уже за коленом (и рядом с потолком самого генератора, акт 7).
    [int[]]$Steps = @(15, 20, 60, 120),
    [int]$StepSeconds = 60,
    [switch]$NoLoad,
    [switch]$OpenDashboard
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '6' -Title 'Колено'

if ($OpenDashboard) { Open-Dashboard -Name 'system-overview' }

Assert-Observability

# База для сравнения - акт 3.
$baseline = $null
$journal = Read-Journal
$act3 = $journal | Where-Object { $_.Act -eq '03-percentiles' } | Select-Object -First 1
if ($act3) {
    $baseline = $act3.Data.P95Ms
    Write-Note "База из акта 3: p95 Gateway = $baseline мс при $($act3.Data.RequestedTps) TPS."
}
else {
    Write-Note 'Журнала акта 3 нет - сравнение будет только внутри этого акта. Для полной картины прогоните 03-act3-percentiles.ps1.'
}

$p95Before = Get-GlobalP95
Write-Metric -Name 'P95 Global до прогона' -Value $p95Before -Unit ' мс'
Write-Host ''

$stepResults = @()

if ($NoLoad) {
    Write-Note 'Прогон пропущен (-NoLoad): снимаю метрики по уже отработавшей нагрузке.'
    $requestedTps = $Steps[$Steps.Count - 1]
    $actualTps = Get-ExternalTps
}
else {
    Write-Say @"
Пойдём лестницей: $($Steps -join ', ') TPS - каждая ступень $StepSeconds секунд.
Следите за линией latency: сначала она держится на плато.
"@

    foreach ($stepTps in $Steps) {
        $count = $stepTps * $StepSeconds
        Write-Host ''
        Write-Host ("  --- Ступень {0} TPS x {1} с ({2} транзакций) ---" -f $stepTps, $StepSeconds, $count) -ForegroundColor Cyan
        $run = Invoke-LoadRun -Count $count -Tps $stepTps -Scenario 'normal'
        $stepResults += [pscustomobject]@{
            RequestedTps = $stepTps
            ActualTps    = $run.ActualTps
            Submitted    = $run.Submitted
        }
    }

    $requestedTps = $Steps[$Steps.Count - 1]
    $actualTps = $stepResults[$stepResults.Count - 1].ActualTps

    # Даём Prometheus собрать свежие значения, иначе перцентили придут из окна,
    # где ещё много "тихих" секунд, и колено будет выглядеть слабее, чем есть.
    Write-Host ''
    Write-Do 'Ждём 20 с, чтобы окно rate наполнилось данными последней ступени'
    Start-Sleep -Seconds 20
}

# --- Перцентили --------------------------------------------------------------
Write-Host ''
Write-Host '  Latency после нагрузки:' -ForegroundColor Cyan

$p95After = Get-GlobalP95
# База из акта 3 - это p95 GATEWAY, поэтому и после нагрузки для сравнения
# берём p95 Gateway, а не Global: иначе рост частично артефакт смены метрики
# (замерено: Global 103 мс против Gateway-базы 61 мс давал x1.7).
$p95AfterGateway = Get-Percentile -Application 'gateway'
$avgAfter = Get-AverageLatency -Application 'gateway'

Write-Metric -Name 'External TPS (факт)' -Value $actualTps -Color Cyan
Write-Metric -Name 'P95 Latency (Global)' -Value $p95After -Unit ' мс' -Color Cyan
Write-Metric -Name 'P95 Latency (Gateway)' -Value $p95AfterGateway -Unit ' мс' -Color Cyan
Write-Metric -Name 'Среднее Gateway' -Value $avgAfter -Unit ' мс' -Color DarkGray

$growth = $null
if ($null -ne $p95AfterGateway -and $null -ne $baseline -and $baseline -gt 0) {
    $growth = [math]::Round($p95AfterGateway / $baseline, 1)
    $growthColor = if ($growth -ge 1) { 'Yellow' } else { 'DarkGray' }
    Write-Metric -Name 'Рост p95 Gateway к базе' -Value ("x" + $growth) -Color $growthColor
}

Write-Host ''
Write-Host '  P95 по сервисам (кто именно тормозит):' -ForegroundColor Cyan

$services = @('gateway', 'switch', 'authorization', 'card-management', 'terminal-simulator', 'merchant-acquirer', 'transaction-logger')
$byService = @{}
foreach ($svc in $services) {
    $value = Get-Percentile -Application $svc -Quantile 0.95
    $byService[$svc] = $value
    $color = if ($null -ne $value -and $value -gt 300) { 'Yellow' } else { 'White' }
    Write-Metric -Name $svc -Value $value -Unit ' мс' -Color $color
}

# Реплика строится из фактических чисел стенда, иначе она противоречит экрану.
# Если p95 не вырос - говорить "рост в 0.1 раза" нельзя, это бессмыслица.
$growthText = if ($null -eq $growth) {
    'Сравните p95 до и после'
}
elseif ($growth -lt 1) {
    "Latency не выросла, а упала до $p95After мс - база из акта 3 снималась на загрязнённом стенде"
}
else {
    "Latency выросла в $growth раза"
}

$stepsText = $Steps -join ', '

$sayKnee = @"
Смотрим на систему после лестницы нагрузки: $stepsText TPS.
На последней ступени просили $requestedTps TPS - получили $actualTps.
А P95 Latency Gateway был $baseline миллисекунд на базовой нагрузке, стал $p95AfterGateway.
$growthText. Вот оно, колено.
"@
Write-Say $sayKnee

Write-Say @'
Смотрите на форму кривой. Первые ступени latency почти не росла - плато.
Потом излом и почти вертикаль. Это закон Литтла: пока ресурсов хватает,
запросы обслуживаются параллельно; как только насыщается узкий ресурс -
очередь растёт, и время ответа взлетает нелинейно.
'@

Write-Say @"
И обратите внимание, чего НЕ произошло. Внешний TPS вырос не пропорционально:
просили $requestedTps, получили $actualTps. Throughput замер -
система обслуживает примерно столько, сколько позволяет узкое место,
остальное стоит в очереди. Это и есть поведение за коленом.
"@

# --- Обязательные ремарки ----------------------------------------------------
Write-Host ''
Write-Note 'Если терминальный симулятор в панели высоко - значит панель считает по всем эндпоинтам, включая POST /api/simulator/terminal/run. Он синхронно ждёт весь прогон. В этом дашборде эндпоинт исключён из агрегатов.'
Write-Note 'Если цифры отличаются от репетиции - это нормально, стенд нестабилен по таймингам. Называйте порядок: "было десятки миллисекунд, стало сотни".'

if ($null -ne $byService['terminal-simulator'] -and $byService['terminal-simulator'] -gt 300) {
    Write-Fail "terminal-simulator показывает $($byService['terminal-simulator']) мс - похоже, панель без фильтра uri. Проверьте system-overview.json: должен быть uri!='/api/simulator/terminal/run'."
}

Write-Host ''
Write-Host '  Проверка насыщения ресурсов:' -ForegroundColor Cyan
$hikari = Get-PromScalar -Query 'hikaricp_connections_pending'
$cpu = Get-PromScalar -Query 'max(process_cpu_usage)'
Write-Metric -Name 'hikaricp pending' -Value $hikari
Write-Metric -Name 'max process cpu (доля)' -Value $cpu
Write-Note 'Низкий CPU и пустой пул ожиданий означают: узкое место не в процессоре и не в пуле соединений БД. Смотрите на панели JVM Memory и Gateway CPU в Gateway Observability.'

# Ступени кладём строками: 08-final.ps1 печатает свойства журнала как есть,
# и компактная строка читается в сводке лучше, чем вложенный объект.
$stepActualText = $null
if ($stepResults.Count -gt 0) {
    $stepActualText = ($stepResults | ForEach-Object { $_.ActualTps }) -join ' / '
}

Add-Journal -Act '06-knee' -Data @{
    Steps        = ($Steps -join '->') + " TPS x $StepSeconds с"
    StepActualTps = $stepActualText
    RequestedTps = $requestedTps
    ActualTps    = $actualTps
    P95BeforeMs  = $p95Before
    P95AfterMs   = $p95After
    P95AfterGatewayMs = $p95AfterGateway
    BaselineP95Ms = $baseline
    P95Growth    = $growth
    AvgGatewayMs = $avgAfter
    P95ByService = $byService
}

Show-Checkpoint -Hint 'Переключитесь на Terminal-simulator Observability. Enter - акт 7 (Генератор)'
