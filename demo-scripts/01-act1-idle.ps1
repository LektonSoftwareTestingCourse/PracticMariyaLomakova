# 01-act1-idle.ps1 - Акт 1. "Покой" (1 минута).
#
# Экран: SMP System Overview.
# Мысль: запомнить исходную картину - External TPS = 0, P95 пусто.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 01-act1-idle.ps1

[CmdletBinding()]
param([switch]$OpenDashboard)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '1' -Title 'Покой'

if ($OpenDashboard) { Open-Dashboard -Name 'system-overview' }

Write-Say @'
Перед нами система в покое. Семь сервисов - все зелёные.
Смотрим на два ключевых индикатора: External TPS - ноль, P95 Latency - пусто.
Запомним эту картину, к ней вернёмся в конце.
'@

Assert-Observability

# Если перед актом была нагрузка (прогрев из 00-setup.ps1 или предыдущий
# прогон), окно rate[60s] ещё держит её "хвост", и акт показывает не покой,
# а остаток нагрузки (замерено: External TPS = 10 сразу после прогрева).
# Ждём, пока окно очистится.
$idleDeadline = (Get-Date).AddSeconds(150)
while ($true) {
    $tpsNow = Get-ExternalTps
    if ($null -eq $tpsNow -or $tpsNow -lt 0.5) { break }
    if ((Get-Date) -ge $idleDeadline) {
        Write-Note "Покоя не дождались за 150 с (External TPS = $([math]::Round($tpsNow,1))). Продолжаю как есть."
        break
    }
    Write-Host ("    ждём покоя: External TPS = {0}, окно rate = {1} с" -f [math]::Round($tpsNow, 1), $script:RateWindow) -ForegroundColor DarkGray
    Start-Sleep -Seconds 10
}

Write-Host '  Метрики покоя:' -ForegroundColor Cyan

$services = Get-ServiceUp
foreach ($svc in $services) {
    if ($svc.Up) {
        Write-Metric -Name $svc.Service -Value 'up' -Color Green
    }
    else {
        Write-Metric -Name $svc.Service -Value 'DOWN' -Color Red
    }
}

Write-Host ''
$tps = Get-ExternalTps
$p95 = Get-GlobalP95

# Нет трафика - нет серии: rate() по пустому счётчику возвращает ничего.
# Для панели "покой" это и есть ноль, поэтому подменяем null на 0.
$tpsShown = if ($null -eq $tps) { 0 } else { [math]::Round($tps, 1) }

Write-Metric -Name 'External TPS (через Gateway)' -Value $tpsShown -Color Cyan
Write-Metric -Name 'P95 Latency (Global)' -Value $p95 -Unit ' мс'

if ($null -ne $tps -and $tps -gt 1) {
    Write-Note "External TPS = $([math]::Round($tps,1)). Если сейчас идёт нагрузка - дождитесь паузы или подождите минуту: окно rate = $($script:RateWindow) с."
}
if ($null -ne $p95) {
    Write-Note "P95 не пусто ($p95 мс), потому что в окне $($script:RateWindow) с ещё есть запросы. Через минуту без нагрузки панель опустеет."
}

Write-Say @'
Верхний ряд - семь зелёных плиток: сервисы живы.
External TPS ноль, P95 пусто - система ничего не делает.
Эти два числа - точка отсчёта для всего демо.
'@

Add-Journal -Act '01-idle' -Data @{
    ExternalTps   = $tpsShown
    GlobalP95Ms   = $p95
    ServicesUp    = ($services | Where-Object Up).Count
    ServicesTotal = $services.Count
}

Show-Checkpoint -Hint 'Остаёмся на System Overview. Enter - акт 2 (Warmup)'
