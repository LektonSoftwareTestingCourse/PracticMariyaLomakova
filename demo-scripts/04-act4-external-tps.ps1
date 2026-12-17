# 04-act4-external-tps.ps1 - Акт 4. "External TPS: задали 25 - получили 25" (1,5 минуты).
#
# Экран: SMP System Overview, панель External TPS.
# Мысль: панель считает внешние транзакции, а не сумму внутренних вызовов.
#
# Скрипт делает три вещи:
#   1. снимает абсолютный счётчик Gateway до прогона;
#   2. запускает 400 транзакций и ждёт, пока Prometheus соберёт данные;
#   3. сверяет прирост счётчика с числом отправленных транзакций (должно быть 1:1).
#
# Запуск: powershell -ExecutionPolicy Bypass -File 04-act4-external-tps.ps1

[CmdletBinding()]
param(
    # 2000 транзакций на 25 TPS - это 80 с, то есть прогон ДЛИННЕЕ окна
    # rate[60s] на панели External TPS. При 400 транзакциях (16 с) панель
    # усредняет прогон по пустым секундам окна и показывает ~6 req/s вместо 25.
    # Подробности - в комментарии к 03-act3-percentiles.ps1.
    [int]$Count = 2000,
    [int]$Tps = 25,
    [switch]$OpenDashboard
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '4' -Title 'External TPS: задали 25 - получили 25'

if ($OpenDashboard) { Open-Dashboard -Name 'system-overview' }

Assert-Observability

Write-Say @'
Обратите внимание на верхнюю левую панель.
Задал двадцать пять транзакций в секунду - панель показывает двадцать четыре и семь.
Один к одному.
'@

Write-Host '  Шаг 1. Абсолютный счётчик Gateway до прогона' -ForegroundColor Cyan
$before = Get-ExternalTpsTotal
Write-Metric -Name 'Счётчик (uri=UNKNOWN)' -Value $before

Write-Host ''
Write-Host '  Шаг 2. Прогон' -ForegroundColor Cyan
$run = Invoke-LoadRun -Count $Count -Tps $Tps -Scenario 'normal'

# Счётчик читаем напрямую с actuator Gateway (мгновенно, без лага скрейпа),
# поэтому для сравнения пауза не нужна. Пауза оставлена только для того,
# чтобы панель Grafana (скрейп раз в 15 с) успела показать прогон.
Write-Host ''
Write-Host '  Шаг 3. Ждём скрейп Prometheus для панели (16 с)' -ForegroundColor Cyan
Start-Sleep -Seconds 16

$after = Get-ExternalTpsTotal
$delta = if ($null -ne $before -and $null -ne $after) { $after - $before } else { $null }

Write-Metric -Name 'Счётчик после прогона' -Value $after
Write-Metric -Name 'Прирост счётчика'        -Value $delta
Write-Metric -Name 'Отправлено транзакций'   -Value $run.Submitted

Write-Host ''
if ($null -ne $delta -and $delta -eq $run.Submitted) {
    Write-Host '  РЕЗУЛЬТАТ: прирост совпадает 1:1 - панель показывает внешние транзакции точно.' -ForegroundColor Green
}
elseif ($null -ne $delta) {
    Write-Host "  РЕЗУЛЬТАТ: расхождение $($delta - $run.Submitted). Проверьте фильтр uri в панели." -ForegroundColor Yellow
}
else {
    Write-Fail 'Счётчик не прочитался: Prometheus не вернул серию. Проверьте таргет gateway на /targets.'
}

Write-Say @'
Это важно, потому что раньше панель называлась Total RPS и суммировала вызовы
всех сервисов. Один ваш запрос проходит Gateway, Switch, Authorization,
Card Management, Transaction Logger - и учитывался шесть раз.
Вы бы видели сто пятьдесят там, где реально двадцать пять.
Теперь это External TPS: сколько транзакций реально приходит снаружи.
'@

Write-Note 'Если спросят "как устроено": WebFlux-шлюз не строит route-шаблон для проксируемых запросов, поэтому внешние POST /api/transactions попадают в метрику с uri="UNKNOWN", а /health и /actuator/prometheus - со своими uri.'

Add-Journal -Act '04-external-tps' -Data @{
    RequestedTps   = $Tps
    Submitted      = $run.Submitted
    ActualTps      = $run.ActualTps
    CounterDelta   = $delta
    MatchOneToOne  = ($null -ne $delta -and $delta -eq $run.Submitted)
}

Show-Checkpoint -Hint 'Остаёмся на System Overview. Enter - акт 5 (Backlog)'
