# 09-open-dashboards.ps1 - открыть все дашборды демо в браузере сразу.
#
# Порядок вкладок = порядок показа по demo-script.md.
# Запускать за пару минут до занятия, потом в каждом дашборде выставить
# Time range = Last 15 minutes и Refresh = 5s.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 09-open-dashboards.ps1

[CmdletBinding()]
param(
    # Открыть только основные (без RabbitMQ UI и дашбордов "на случай вопроса").
    [switch]$OnlyMain
)

. "$PSScriptRoot\_common.ps1"

$sequence = @(
    @{ Title = 'SMP System Overview';   Key = 'system-overview' }
    @{ Title = 'Gateway';               Key = 'gateway-observability' }
    @{ Title = 'Terminal-simulator';    Key = 'terminal-simulator-observability' }
    @{ Title = 'RabbitMQ Queues';       Key = 'rabbitmq-queues' }
    @{ Title = 'RabbitMQ UI (резерв)';  Key = 'rabbitmq-ui' }
)

if (-not $OnlyMain) {
    $sequence += @(
        @{ Title = 'Transaction-logger (запас)'; Key = 'transaction-logger-observability' }
        @{ Title = 'Authorization (запас)';      Key = 'authorization-observability' }
    )
}

Write-Act -Number '9' -Title 'Открываю дашборды'

$opened = 0
foreach ($item in $sequence) {
    $url = $script:Dashboards[$item.Key]
    Write-Host ("  {0,-30} {1}" -f $item.Title, $url) -ForegroundColor Gray
    Start-Process $url | Out-Null
    $opened++

    # Пауза, чтобы браузер успел открыть вкладку в нужном порядке.
    Start-Sleep -Milliseconds 700
}

Write-Host ''
Write-Host "  Открыто вкладок: $opened" -ForegroundColor Green
Write-Note 'В каждом дашборде: Time range = Last 15 minutes, Refresh = 5s.'
Write-Note 'RabbitMQ UI: логин smp / smp.'
