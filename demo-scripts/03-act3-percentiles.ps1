# 03-act3-percentiles.ps1 - Акт 3. "Перцентили" (3 минуты).
#
# Экран: Gateway Observability, панель Latency Percentiles (p50/p95/p99).
# Мысль: среднее врёт, требования фиксируем в перцентилях.
#
# Этот акт - база для сравнения. Запомните p95: в акте 6 он вырастет в разы.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 03-act3-percentiles.ps1

[CmdletBinding()]
param(
    # ВАЖНО ПРО ДЛИНУ ПРОГОНА.
    # Панель "External TPS" считает rate(...[60s]) - скользящее среднее за
    # минуту. Прогон из 500 транзакций на 25 TPS длится 20 с, то есть занимает
    # лишь треть окна. Оставшиеся 40 с - нули, и панель честно показывает
    # 500/60 = 8 req/s вместо 25. Раньше стояло 400 - выходило ~6 req/s.
    # При 2000 транзакциях прогон идёт 80 с, окно заполняется целиком, и
    # панель сходится с фактом: замерено 24.76 req/s при фактических 24.7.
    # То же касается перцентилей: histogram_quantile тоже считается по окну.
    [int]$Count = 2000,
    [int]$Tps = 25,
    [switch]$OpenDashboard
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '3' -Title 'Перцентили: база 25 TPS'

if ($OpenDashboard) { Open-Dashboard -Name 'gateway-observability' }

Assert-Observability

Write-Do "База: $Count транзакций на $Tps TPS"
$run = Invoke-LoadRun -Count $Count -Tps $Tps -Scenario 'normal'

Write-Host ''
Write-Host '  Перцентили Gateway (окно 60 с):' -ForegroundColor Cyan

$p50 = Get-Percentile -Application 'gateway' -Quantile 0.50
$p95 = Get-Percentile -Application 'gateway' -Quantile 0.95
$p99 = Get-Percentile -Application 'gateway' -Quantile 0.99
$avg = Get-AverageLatency -Application 'gateway'

Write-Metric -Name 'p50 (медиана)' -Value $p50 -Unit ' мс'
Write-Metric -Name 'p95'           -Value $p95 -Unit ' мс' -Color Cyan
Write-Metric -Name 'p99'           -Value $p99 -Unit ' мс'
Write-Metric -Name 'среднее'       -Value $avg -Unit ' мс' -Color DarkGray

Write-Host ''
if ($null -ne $avg -and $null -ne $p95 -and $p95 -gt 0) {
    $ratio = [math]::Round($avg / $p95, 2)
    Write-Note "Среднее / p95 = $ratio. Чем меньше отношение, тем сильнее среднее прячет хвост."
}

# Реплика строится из фактических чисел стенда (как в акте 7), иначе она
# противоречит экрану: зашитые цифры репетиции (p50 19, p95 44) расходились
# с реальными (p50 37, p95 61).
$sayPercentiles = @"
Подали $Tps транзакций в секунду. Смотрите на три линии.
Нижняя - p50, медиана: типичный пользователь ждёт $p50 миллисекунд.
Средняя - p95: $p95 миллисекунд. Верхняя - p99: $p99.
Система здорова, все метрики в норме.
"@
Write-Say $sayPercentiles

Write-Say @'
А теперь важное. Если бы я показал вам среднее - оно выглядело бы нормально.
Но среднее скрывает хвост: девяносто девять быстрых запросов и один медленный
дают красивое среднее. Поэтому требования фиксируем в перцентилях:
не "среднее меньше двух секунд", а "p95 меньше двух секунд".
Запомните p95. Сейчас сравним.
'@

Add-Journal -Act '03-percentiles' -Data @{
    RequestedTps = $Tps
    Submitted    = $run.Submitted
    ActualTps    = $run.ActualTps
    P50Ms        = $p50
    P95Ms        = $p95
    P99Ms        = $p99
    AvgMs        = $avg
}

Show-Checkpoint -Hint 'Переключитесь на System Overview (акт 4 - External TPS). Enter - дальше'
