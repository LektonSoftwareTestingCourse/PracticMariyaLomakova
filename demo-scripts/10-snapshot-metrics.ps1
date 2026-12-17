# 10-snapshot-metrics.ps1 - снимок метрик стенда в файл.
#
# Зачем: резерв для плана Б. Если на занятии Grafana не открылась, показать
# цифры можно по снимку. Плюс это заготовка для load-report.md в практике 8.
#
# Что собирает: состояние сервисов, External TPS, перцентили по всем сервисам,
# очереди RabbitMQ. Пишет markdown и json рядом со скриптами.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 10-snapshot-metrics.ps1
#         powershell -ExecutionPolicy Bypass -File 10-snapshot-metrics.ps1 -Label after-100tps

[CmdletBinding()]
param(
    # Метка снимка - попадёт в имя файла, чтобы различать "до" и "после".
    [string]$Label = 'snapshot',
    # Куда писать файлы. Пустое значение - рядом со скриптами.
    # Явно, а не в default параметра: при запуске через -File значение
    # $PSScriptRoot в блоке param ещё не определено и приходит пустым.
    [string]$OutDir = ''
)

. "$PSScriptRoot\_common.ps1"

if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = $PSScriptRoot }

Write-Act -Number '10' -Title "Снимок метрик ($Label)"

Assert-Observability

$services = Get-ServiceUp
$byService = [ordered]@{}
foreach ($svc in $services) {
    $byService[$svc.Service] = @{
        Up    = $svc.Up
        P50Ms = (Get-Percentile -Application $svc.Service -Quantile 0.50)
        P95Ms = (Get-Percentile -Application $svc.Service -Quantile 0.95)
        AvgMs = (Get-AverageLatency -Application $svc.Service)
    }
}

$backlog = Get-RabbitBacklog

$snapshot = [ordered]@{
    Label            = $Label
    TakenAt          = (Get-Date).ToString('s')
    ExternalTps      = (Get-ExternalTps)
    ExternalTpsTotal = (Get-ExternalTpsTotal)
    GlobalP95Ms      = (Get-GlobalP95)
    Services         = $byService
    RabbitMq         = [ordered]@{
        Ready       = $backlog.Ready
        Unacked     = $backlog.Unacked
        Utilisation = $backlog.Utilisation
    }
}

# --- Вывод в консоль ---------------------------------------------------------
Write-Host '  Сервисы:' -ForegroundColor Cyan
foreach ($name in $byService.Keys) {
    $item = $byService[$name]
    $state = if ($item.Up) { 'up  ' } else { 'DOWN' }
    Write-Host ("    {0,-22} {1}  p50={2,-6} p95={3,-6} avg={4}" -f $name, $state, $item.P50Ms, $item.P95Ms, $item.AvgMs)
}

Write-Host ''
$tpsShown = if ($null -eq $snapshot.ExternalTps) { 0 } else { [math]::Round($snapshot.ExternalTps, 1) }
Write-Metric -Name 'External TPS'  -Value $tpsShown -Color Cyan
Write-Metric -Name 'P95 Global'    -Value $snapshot.GlobalP95Ms -Unit ' мс'
Write-Metric -Name 'RabbitMQ Ready'   -Value $snapshot.RabbitMq.Ready
Write-Metric -Name 'RabbitMQ Unacked' -Value $snapshot.RabbitMq.Unacked

# --- Запись файлов -----------------------------------------------------------
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $OutDir "metrics-$Label-$stamp.json"
$mdPath   = Join-Path $OutDir "metrics-$Label-$stamp.md"

($snapshot | ConvertTo-Json -Depth 8) | Set-Content -Path $jsonPath -Encoding UTF8

$lines = @(
    "# Снимок метрик: $Label",
    '',
    "- Время: $($snapshot.TakenAt)",
    "- External TPS: $($snapshot.ExternalTps)",
    "- P95 Global: $($snapshot.GlobalP95Ms) мс",
    "- RabbitMQ Ready: $($snapshot.RabbitMq.Ready), Unacked: $($snapshot.RabbitMq.Unacked)",
    '',
    '| Сервис | up | p50, мс | p95, мс | avg, мс |',
    '|---|---|---:|---:|---:|'
)
foreach ($name in $byService.Keys) {
    $item = $byService[$name]
    $lines += "| $name | $($item.Up) | $($item.P50Ms) | $($item.P95Ms) | $($item.AvgMs) |"
}
$lines | Set-Content -Path $mdPath -Encoding UTF8

Write-Host ''
Write-Host "  Записано: $mdPath" -ForegroundColor Green
Write-Host "  Записано: $jsonPath" -ForegroundColor Green

Add-Journal -Act "10-snapshot-$Label" -Data @{
    Markdown    = $mdPath
    Json        = $jsonPath
    ExternalTps = $snapshot.ExternalTps
    GlobalP95Ms = $snapshot.GlobalP95Ms
}
