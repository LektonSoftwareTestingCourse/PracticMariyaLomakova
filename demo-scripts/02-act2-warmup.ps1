# 02-act2-warmup.ps1 - Акт 2. "Warmup" (3 минуты).
#
# Экран: Gateway Observability, панель Latency Percentiles.
# Мысль: первые секунды прогона - мусор. JIT, пулы соединений, кэши холодные.
#
# ВАЖНО: чтобы эффект был виден, стенд должен быть ХОЛОДНЫМ по этому сервису.
# Если 00-setup.ps1 уже прогрел систему, показывайте акт как "вот что было" -
# цифры есть в demo-script.md (34 TPS против 56 TPS на одинаковых параметрах).
#
# Запуск: powershell -ExecutionPolicy Bypass -File 02-act2-warmup.ps1

[CmdletBinding()]
param(
    # 1000 транзакций на 10 TPS - это 100 с, то есть прогон ДЛИННЕЕ окна
    # rate[60s] на панелях. При 100 транзакциях (10 с) перцентили считались
    # по окну, где ещё 90 секунд тишины, и эффект прогрева размывался.
    # Кроме того, длинный прогон даёт JIT время выйти на плато - именно это
    # и надо показать: запустить акт дважды и сравнить второй прогон с первым.
    [int]$Count = 1000,
    [int]$Tps = 10,
    [switch]$OpenDashboard
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '2' -Title 'Warmup'

if ($OpenDashboard) { Open-Dashboard -Name 'gateway-observability' }

Assert-Observability

Write-Say @'
Первый прогон всегда в мусорку. Смотрим на Latency Percentiles справа.
Стартовали - линия p99 ушла вверх, хотя мы подали всего десять TPS.
Это не деградация, это разогрев.
'@

Write-Do 'Снимаю перцентили ДО прогона (чтобы было с чем сравнить)'
$p95Before = Get-Percentile -Application 'gateway' -Quantile 0.95
$avgBefore = Get-AverageLatency -Application 'gateway'
Write-Metric -Name 'p95 до' -Value $p95Before -Unit ' мс'
Write-Metric -Name 'среднее до' -Value $avgBefore -Unit ' мс'

Write-Host ''
$run = Invoke-LoadRun -Count $Count -Tps $Tps -Scenario 'normal'

Write-Host ''
Write-Host '  Снимаю перцентили сразу ПОСЛЕ (окно rate = 60 с, поэтому это ещё смесь)' -ForegroundColor Cyan
$p95After = Get-Percentile -Application 'gateway' -Quantile 0.95
$avgAfter = Get-AverageLatency -Application 'gateway'
Write-Metric -Name 'p95 после' -Value $p95After -Unit ' мс'
Write-Metric -Name 'среднее после' -Value $avgAfter -Unit ' мс'

Write-Say @'
JIT-компилятор ещё не оптимизировал горячие методы, пулы соединений пустые,
кэши холодные. Через несколько секунд линия падает.
В отчёт этот участок не идёт - его отбрасывают.
'@

Write-Note 'Запустите этот акт ВТОРОЙ раз подряд: на прогретом стенде p95 будет заметно ниже, а фактический TPS - выше. Это и есть наглядное доказательство, что первый прогон - разогрев.'

Write-Note 'Цифры в реплике ниже - из репетиции (34 и 56 TPS). Если на экране другие - называйте вслух те, что видны.'

Write-Say @'
Насколько это критично: в репетиции два прогона с одинаковыми параметрами -
сто TPS, пятьсот транзакций - дали тридцать четыре и пятьдесят шесть TPS.
Разница только в прогреве. Поэтому warmup обязателен,
иначе ваши метрики невоспроизводимы.
'@

Write-Note 'Практический вывод для практики 8: в отчёте указывайте, был ли прогрев, и отбрасывайте первые 30-60 с из расчёта перцентилей.'

Add-Journal -Act '02-warmup' -Data @{
    RequestedTps = $Tps
    Submitted    = $run.Submitted
    ActualTps    = $run.ActualTps
    P95BeforeMs  = $p95Before
    P95AfterMs   = $p95After
    AvgBeforeMs  = $avgBefore
    AvgAfterMs   = $avgAfter
}

Show-Checkpoint -Hint 'Остаёмся на Gateway Observability. Enter - акт 3 (Перцентили)'
