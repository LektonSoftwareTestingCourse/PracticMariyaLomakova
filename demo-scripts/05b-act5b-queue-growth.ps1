# 05b-act5b-queue-growth.ps1 - Акт 5б. "Как показать рост и разбор очереди" (4 минуты).
#
# Экран: SMP System Overview (панели RabbitMQ: Backlog (Ready) и по очередям).
# Мысль: останови консьюмер - очередь растёт линейно; верни - разбирается на глазах.
#
# ПОЧЕМУ ЗДЕСЬ Management API, А НЕ PROMETHEUS.
# Prometheus скрейпит раз в 15 с. Прогон 400 транзакций на 50 TPS длится 8 с:
# очередь успевает вырасти и разобраться МЕЖДУ двумя скрейпами, и в метриках
# не появляется вообще. Поэтому рост меряем Management API (состояние в момент
# запроса), а для Grafana держим backlog открытым HoldSeconds секунд, чтобы
# его гарантированно поймал скрейп.
#
# ВНИМАНИЕ: пока логгер остановлен, Gateway отдаёт 503 на /health и его плитка
# в System Overview краснеет. На прохождение транзакций это не влияет -
# запись в логгер асинхронная. Проговорите это залу.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 05b-act5b-queue-growth.ps1
#         powershell -ExecutionPolicy Bypass -File 05b-act5b-queue-growth.ps1 -Rehearse
#         (-Rehearse: короткий прогон для проверки перед занятием)

[CmdletBinding()]
param(
    [switch]$Rehearse,
    [switch]$OpenDashboard,
    [string]$Consumer = 'smp-transaction-logger',
    # Сколько секунд держать очередь остановленной после прогона.
    # 20 с - два интервала скрейпа, Grafana точно увидит.
    [int]$HoldSeconds = 20
)

. "$PSScriptRoot\_common.ps1"

$count = if ($Rehearse) { 400 } else { 2000 }
$tps = 50

Write-Act -Number '5б' -Title 'Рост и разбор очереди'

if ($OpenDashboard) { Open-Dashboard -Name 'system-overview' }

Assert-Observability

# --- Проверка, что консьюмер существует --------------------------------------
$known = docker ps -a --filter "name=^/$Consumer$" --format '{{.Names}}'
if (-not $known) {
    Write-Fail "Контейнер '$Consumer' не найден. Доступные:"
    docker ps -a --filter name=smp- --format '{{.Names}}' | Out-Host
    exit 1
}

$before = Get-RabbitLiveTotal
Write-Metric -Name 'Ready до эксперимента' -Value $before.Ready

# --- Шаг 1. Остановить консьюмер ---------------------------------------------
Write-Host ''
Write-Do "docker stop $Consumer"
docker stop $Consumer | Out-Host
if ($LASTEXITCODE -ne 0) {
    Write-Fail "Не удалось остановить $Consumer (код $LASTEXITCODE)."
    exit 1
}

Write-Say @'
Я остановил сервис Transaction Logger - тот, что разбирает очередь.
Сейчас дадим нагрузку и посмотрим, что будет с очередью.
'@

Write-Note 'Gateway сейчас отдаст 503 на /health - плитка Gateway покраснеет. Это ожидаемо.'

$job = $null
$peakReady = 0
$drained = $false
$drainSeconds = $null

try {
    # --- Шаг 2. Нагрузка в фоне ---------------------------------------------
    Write-Host ''
    Write-Host '  Рост Ready (Management API, каждые 2 с):' -ForegroundColor Cyan

    $job = Start-LoadRunBackground -Count $count -Tps $tps -Scenario 'normal'

    while ($job.State -eq 'Running') {
        $live = Get-RabbitLiveTotal
        if ($live.Ready -gt $peakReady) { $peakReady = $live.Ready }
        Write-Host ("    {0}  Ready={1}" -f (Get-Date -Format 'HH:mm:ss'), $live.Ready) -ForegroundColor DarkGray
        Start-Sleep -Seconds 2
    }

    $run = Receive-LoadRun -Job $job -Count $count -RequestedTps $tps
    $job = $null

    # --- Шаг 2б. Удержать backlog, чтобы его поймал скрейп Prometheus --------
    $afterRun = Get-RabbitLiveTotal
    if ($afterRun.Ready -gt $peakReady) { $peakReady = $afterRun.Ready }

    Write-Host ''
    Write-Do "Держу очередь $HoldSeconds с, чтобы Grafana успела показать backlog"
    Write-Note "Prometheus скрейпит раз в 15 с. Без удержания график останется пустым, хотя очередь реально была."

    Wait-RabbitBacklogVisible -Seconds $HoldSeconds

    $held = Get-RabbitLiveTotal
    if ($held.Ready -gt $peakReady) { $peakReady = $held.Ready }

    Write-Host ''
    Write-Metric -Name 'Пик Ready (логгер остановлен)' -Value $peakReady -Color Cyan
    Write-Metric -Name 'Backlog в момент показа' -Value $held.Ready

    if ($peakReady -le 0) {
        Write-Fail 'Ready не вырос. Проверьте: docker stop действительно остановил консьюмер, и сценарий публикует в transaction-log.'
        Write-Note "Текущие очереди: $(($held.Queues | ForEach-Object { "$($_.Queue): ready=$($_.Ready), consumers=$($_.Consumers)" }) -join '; ')"
    }
    else {
        Write-Say @'
Смотрите, что произошло. Транзакции продолжают проходить:
клиент видит APPROVED, деньги списываются. А очередь растёт.
Вот она, асинхронность в чистом виде: синхронная часть работает,
а асинхронный след копится. Ответы-то зелёные.
'@
    }

    # --- Шаг 3. Вернуть консьюмер --------------------------------------------
    Write-Host ''
    Write-Do "docker start $Consumer"
    docker start $Consumer | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Не удалось запустить $Consumer (код $LASTEXITCODE)." }

    Write-Host ''
    Write-Host '  Разбор очереди (Management API, каждые 2 с):' -ForegroundColor Cyan

    $drainWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $drainTimeout = 600
    while ($drainWatch.Elapsed.TotalSeconds -lt $drainTimeout) {
        $live = Get-RabbitLiveTotal
        Write-Host ("    {0}  Ready={1}  Unacked={2}" -f (Get-Date -Format 'HH:mm:ss'), $live.Ready, $live.Unacked) -ForegroundColor DarkGray
        if ($live.Ready -le 0) {
            $drained = $true
            break
        }
        Start-Sleep -Seconds 2
    }
    $drainWatch.Stop()
    $drainSeconds = [math]::Round($drainWatch.Elapsed.TotalSeconds, 0)

    Write-Host ''
    if ($drained) {
        Write-Metric -Name 'Очередь разобрана за' -Value $drainSeconds -Unit ' с' -Color Green
        Write-Say @'
Возвращаю сервис. Смотрите на график - очередь разбирается.
Система восстановилась сама, без потерь: сообщения лежали в брокере
и дождались консьюмера.
Это и есть смысл очереди: она буферизует пик и даёт системе время.
Но у неё есть предел: если не вернуть сервис, очередь росла бы
до переполнения, и сообщения начали бы теряться или уходить в DLQ.
'@
    }
    else {
        Write-Note "За $drainTimeout с очередь не опустилась до нуля. Проверьте: docker logs --tail=50 $Consumer"
    }

    Add-Journal -Act '05b-queue-growth' -Data @{
        PeakReady    = $peakReady
        BacklogShown = $held.Ready
        Drained      = $drained
        DrainSeconds = $drainSeconds
        Submitted    = $run.Submitted
        RequestedTps = $tps
        Rehearse     = [bool]$Rehearse
    }
}
finally {
    # Страховка: что бы ни случилось, консьюмер должен остаться запущенным,
    # иначе следующий акт покажет красную плитку и пустые графики.
    if ($job) {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
    $state = docker ps --filter "name=^/$Consumer$" --format '{{.State}}'
    if ($state -ne 'running') {
        Write-Note "Страховка: возвращаю $Consumer в работу."
        docker start $Consumer | Out-Null
    }
}

Show-Checkpoint -Hint 'Переключитесь на System Overview. Enter - акт 6 (Колено)'
