# 05-act5-backlog.ps1 - Акт 5. "Backlog в очереди" (3 минуты).
#
# Экран: RabbitMQ Queues - http://localhost:3001/d/rabbitmq-queues
# Мысль: синхронная часть здорова, а асинхронный след копит долг.
#
# Приём: прогон запускается в фоне, а скрипт каждые 2 секунды снимает
# Ready и Unacked. Так видно пик, который живёт всего несколько секунд.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 05-act5-backlog.ps1

[CmdletBinding()]
param(
    # Прогон длиннее окна rate[60s]: при 500 транзакциях на 100 TPS (5 с)
    # панели Ready/Unacked успевают поймать только один-два скрейпа.
    [int]$Count = 3000,
    [int]$Tps = 100,
    [switch]$OpenDashboard
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '5' -Title 'Backlog в очереди'

if ($OpenDashboard) { Open-Dashboard -Name 'rabbitmq-queues' }

Assert-Observability

Write-Say @'
Пока прогон идёт, смотрим на очереди в Grafana.
Ready - ноль, очередь пуста. Но Unacked поднимается.
Это сообщения, которые брокер выдал консьюмерам,
а те ещё не подтвердили обработку. То есть работа в полёте.
'@

# Ready/Unacked снимаем через Management API, а НЕ через Prometheus:
# Prometheus скрейпит раз в 15 с, и пик, живущий секунды, либо пропускается,
# либо "замирает" на одном скрейпе (замерено: Unacked=185 восемь строк подряд).
# Тот же приём, что и в 05b-act5b-queue-growth.ps1.
$readyBefore = (Get-RabbitLiveTotal).Ready
Write-Metric -Name 'Ready до прогона' -Value $readyBefore
Write-Host ''

$job = Start-LoadRunBackground -Count $Count -Tps $Tps -Scenario 'normal'

Write-Host ''
Write-Host '  Снимаю Ready и Unacked во время прогона (Management API, каждые 2 с):' -ForegroundColor Cyan

$readySamples = @()
$unackedSamples = @()
$deadline = (Get-Date).AddSeconds(600)

while ($job.State -eq 'Running' -and (Get-Date) -lt $deadline) {
    $live = Get-RabbitLiveTotal
    $ready = $live.Ready
    $unacked = $live.Unacked
    $stamp = Get-Date -Format 'HH:mm:ss'

    $readySamples += $ready
    $unackedSamples += $unacked

    Write-Host ("    {0}  Ready={1,-6} Unacked={2}" -f $stamp, $ready, $unacked) -ForegroundColor DarkGray
    Start-Sleep -Seconds 2
}

$run = Receive-LoadRun -Job $job -Count $Count -RequestedTps $Tps

$peakReady   = if ($readySamples.Count   -gt 0) { ($readySamples   | Measure-Object -Maximum).Maximum } else { $null }
$peakUnacked = if ($unackedSamples.Count -gt 0) { ($unackedSamples | Measure-Object -Maximum).Maximum } else { $null }

Write-Host ''
Write-Host '  Итог по очереди:' -ForegroundColor Cyan
Write-Metric -Name 'Пик Unacked'  -Value $peakUnacked -Color Cyan
Write-Metric -Name 'Пик Ready'    -Value $peakReady
Write-Metric -Name 'Утилизация консьюмеров' -Value (Get-PromScalar -Query 'max(rabbitmq_queue_consumer_utilisation)')

$verdict = if ($null -ne $peakReady -and $peakReady -gt 0) {
    'Ready рос - консьюмеры не успевали. Затор виден на графике.'
}
elseif ($null -ne $peakUnacked -and $peakUnacked -gt 0) {
    'Ready около нуля, но Unacked поднимался - консьюмеры успевали, работа шла "в полёте".'
}
else {
    'Очередь не реагировала. Проверьте, что сценарий публикует в transaction-log, и что окно дашборда = Last 15 minutes.'
}
Write-Note $verdict

Write-Say @'
Вот она, скрытая деградация из слайда пятнадцать.
Синхронная часть - ответы Gateway - ещё в норме.
А асинхронная уже копит долг: консьюмеры не успевают за продюсером.
Если бы я смотрел только на p95 ответов, я бы этого не увидел.
Третье звено - асинхронный след - единственный индикатор.
'@

Write-Host '  Три панели, объясняющие механику:' -ForegroundColor Cyan
Write-Host '    1. Публикация против потребления - разрыв между published и delivered+acked = скорость роста backlog.'
Write-Host '    2. Утилизация консьюмеров - 1.0 значит "загружен полностью, запаса нет".'
Write-Host '    3. DLQ - любое значение больше нуля это сообщения, которые не обработались.'

Write-Note 'Если backlog не вырос - это не провал демо, а правильный результат: система держит. Затор показывается приёмом из акта 5б.'

Add-Journal -Act '05-backlog' -Data @{
    RequestedTps      = $Tps
    Submitted         = $run.Submitted
    ActualTps         = $run.ActualTps
    PeakUnacked       = $peakUnacked
    PeakReady         = $peakReady
    ConsumerUtilisation = (Get-PromScalar -Query 'max(rabbitmq_queue_consumer_utilisation)')
}

Show-Checkpoint -Hint 'Остаёмся на RabbitMQ Queues. Enter - акт 5б (рост и разбор очереди)'
