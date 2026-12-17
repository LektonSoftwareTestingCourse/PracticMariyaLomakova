# 08-final.ps1 - Финал демо (1 минута) + сводка по всем актам.
#
# Экран: SMP System Overview.
# Мысль: четыре вещи, увиденные вживую, и мостик к практике 8.
#
# Скрипт собирает цифры всех актов из журнала demo-run.log.json и печатает
# итоговую таблицу - удобно и для финальной реплики, и для отчёта.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 08-final.ps1

[CmdletBinding()]
param(
    [switch]$OpenDashboard,
    # Очистить журнал прогона и выйти - запускать перед следующим демо.
    [switch]$ClearJournal
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '8' -Title 'Финал'

if ($ClearJournal) {
    Clear-Journal
    exit 0
}

if ($OpenDashboard) { Open-Dashboard -Name 'system-overview' }

Write-Say @'
Итог демо. Мы увидели четыре вещи вживую:
warmup портит первые минуты,
среднее врёт и нужны перцентили,
асинхронный след показывает то, чего не видно в ответах,
и у системы есть колено - а у генератора свой потолок.
Завтра на практике вы повторите это сами: часть Б, пятьсот транзакций,
профиль observability, четыре метрики и интерпретация.
Только там вы будете ещё и оформлять отчёт с порогами.
'@

# --- Сводка по журналу -------------------------------------------------------
$journal = Read-Journal
if ($journal.Count -eq 0) {
    Write-Note 'Журнал пуст: акты запускались не через эти скрипты или журнал очищен.'
}
else {
    Write-Host '  Сводка по актам:' -ForegroundColor Cyan
    Write-Host ''

    foreach ($entry in ($journal | Sort-Object Act)) {
        Write-Host ("    [{0}] {1}" -f $entry.When, $entry.Act) -ForegroundColor Cyan
        foreach ($prop in ($entry.Data.PSObject.Properties | Sort-Object Name)) {
            $value = $prop.Value
            if ($null -eq $value) { $value = 'нет данных' }
            # Числа с плавающей точкой печатаем коротко: 16.3566... читать нельзя.
            if ($value -is [double] -or $value -is [decimal]) { $value = [math]::Round($value, 1) }
            Write-Host ("        {0,-26} {1}" -f $prop.Name, $value) -ForegroundColor Gray
        }
        Write-Host ''
    }
}

# --- Ключевые числа для реплики ---------------------------------------------
Write-Host '  Ключевые числа (если не совпадают с экраном - доверяйте экрану):' -ForegroundColor Cyan

$tpsNow = Get-ExternalTps
$tpsNowShown = if ($null -eq $tpsNow) { 0 } else { [math]::Round($tpsNow, 1) }

Write-Metric -Name 'External TPS' -Value $tpsNowShown -Color Cyan
Write-Metric -Name 'P95 Global'   -Value (Get-GlobalP95) -Unit ' мс'
Write-Metric -Name 'RabbitMQ Ready'   -Value (Get-PromScalar -Query 'sum(rabbitmq_queue_messages_ready)')
Write-Metric -Name 'RabbitMQ Unacked' -Value (Get-PromScalar -Query 'sum(rabbitmq_queue_messages_unacked)')

Write-Host ''
Write-Note "Журнал прогона: $($script:JournalPath)"
Write-Note 'Очистить журнал перед следующим демо: powershell -ExecutionPolicy Bypass -File 08-final.ps1 -ClearJournal (или Clear-Journal из _common.ps1)'
Write-Note 'Подробные цифры репетиции (эталон для сверки) - в rehearsal-demo-report.md рядом с demo-script.md.'
