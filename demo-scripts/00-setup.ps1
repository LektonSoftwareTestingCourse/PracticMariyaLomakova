# 00-setup.ps1 - подготовка стенда перед демо (за 10 минут до занятия).
#
# Что делает:
#   1. поднимает стек с профилем observability;
#   2. ждёт, пока сервисы станут healthy;
#   3. проверяет Gateway, Grafana, Prometheus, RabbitMQ;
#   4. создаёт пул карт (если его нет);
#   5. прогревает систему (иначе акт 2 "warmup" не сработает);
#   6. печатает список вкладок, которые нужно открыть заранее.
#
# Запуск:
#   powershell -ExecutionPolicy Bypass -File 00-setup.ps1
#   powershell -ExecutionPolicy Bypass -File 00-setup.ps1 -SkipWarmup

[CmdletBinding()]
param(
    # Пропустить прогрев - нужен, если хотите показать warmup честно на холодной JVM.
    [switch]$SkipWarmup,

    # Не поднимать стек (он уже запущен).
    [switch]$SkipCompose
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '0' -Title 'Подготовка стенда'

# --- 1. Стек -----------------------------------------------------------------
if ($SkipCompose) {
    Write-Note 'Подъём стека пропущен (-SkipCompose).'
}
else {
    Write-Do "docker compose --profile observability up -d  (в $($script:PracticDir))"
    Push-Location $script:PracticDir
    try {
        docker compose --profile observability up -d
        if ($LASTEXITCODE -ne 0) {
            throw "docker compose вернул код $LASTEXITCODE. Смотрите вывод выше: чаще всего это занятый порт 5432 (остановите чужой postgres) или не запущен Docker Desktop."
        }
    }
    finally {
        Pop-Location
    }
}

# --- 2. Состояние контейнеров ------------------------------------------------
Write-Do 'docker ps --filter name=smp-'
docker ps --filter name=smp- --format "table {{.Names}}\t{{.Status}}" | Out-Host
if ($LASTEXITCODE -ne 0) {
    Write-Fail 'docker ps не выполнился - проверьте, что Docker Desktop запущен.'
}

# --- 3. Ожидание готовности --------------------------------------------------
Write-Host ''
Write-Host '  Ожидание готовности сервисов:' -ForegroundColor Cyan

$checks = @(
    @{ Name = 'Prometheus'; Url = "$($script:Urls.Prometheus)/-/ready" }
    @{ Name = 'Grafana';    Url = "$($script:Urls.Grafana)/api/health" }
    @{ Name = 'Gateway';    Url = "$($script:Urls.Gateway)/health" }
    @{ Name = 'Card Mgmt';  Url = "$($script:Urls.CardMgmt)/health" }
    @{ Name = 'Terminal';   Url = "$($script:Urls.Terminal)/health" }
    @{ Name = 'RabbitMQ UI'; Url = $script:Urls.RabbitUi }
)

$failed = @()
foreach ($check in $checks) {
    if (-not (Wait-Endpoint -Url $check.Url -Name $check.Name -TimeoutSec 180)) {
        $failed += $check.Name
    }
}
if ($failed.Count -gt 0) {
    Write-Fail "Не поднялись: $($failed -join ', '). Смотрите: docker compose logs --tail=100 <сервис>"
    exit 1
}

# --- 4. Пул карт -------------------------------------------------------------
Write-Host ''
Write-Do 'Создаю пул карт'

# 5000 карт на весь демо-прогон. Считано так: все акты вместе прогоняют
# ~15 000 транзакций, значит на карту приходится ~3 транзакции. Генератор
# даёт до 10 000 карт за вызов (GENERATOR_MAX_COUNT), поэтому 5000 - безопасно.
# Прежние 50 карт кончались после первого же длинного акта: средний платёж
# 255 тыс. при балансе 1-50 млн, и карта выбивала свой баланс за 4-200 транзакций.
$cardPool = 5000

# Не генерируем пул повторно. 00b-reset-data.ps1 уже создаёт 5000 карт с
# выровненным балансом (EvenBalance), и вторая генерация размывала бы его
# случайными балансами: пул становился 10000 карт, min-баланс падал до ~50 тыс.,
# и в прогонах возвращался код 51. Проверка - прямым запросом в БД, как в
# 00b-reset-data.ps1; при недоступности БД считаем, что карт нет.
$existingCards = 0
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $raw = docker exec smp-postgres psql -U smp_user -d smp_db -t -A -c 'select count(*) from cards' 2>$null
    if ($LASTEXITCODE -eq 0 -and $raw) { $existingCards = [int]$raw }
}
finally {
    $ErrorActionPreference = $prevEap
}

$generated = $null
$generatedCount = 0
if ($existingCards -ge $cardPool) {
    Write-Note "Пул карт уже есть ($existingCards шт.) - генерация пропущена, балансы не тронуты."
}
else {
    $cardsBody = @{
        count = $cardPool
        bins  = @('400000', '400001', '400002', '400003', '400004')
    } | ConvertTo-Json -Compress

    try {
        $generated = Invoke-RestMethod `
            -Method Post `
            -Uri "$($script:Urls.CardMgmt)/api/cards/generate" `
            -ContentType 'application/json; charset=utf-8' `
            -Body $cardsBody `
            -TimeoutSec 60
        # Ответ - объект { generated, cards[] }: в журнал и на экран нужно
        # только число, а не дамп всех карт.
        $generatedCount = if ($null -ne $generated.generated) { $generated.generated } else { $cardPool }
        Write-Metric -Name 'Сгенерировано карт' -Value $generatedCount
    }
    catch {
        Write-Fail "Не удалось сгенерировать карты: $($_.Exception.Message)"
        Write-Note 'Если эндпоинт отвечает 409/400, карты уже есть - это не блокер.'
    }
}

# --- 5. Прогрев --------------------------------------------------------------
Write-Host ''
if ($SkipWarmup) {
    Write-Note 'Прогрев пропущен (-SkipWarmup): акт 2 покажет эффект на холодной JVM.'
}
else {
    Write-Do 'Прогрев: 1000 транзакций на 10 TPS (100 с - прогон длиннее окна rate[60s])'
    $null = Invoke-LoadRun -Count 1000 -Tps 10 -Scenario 'normal'
    Write-Note 'Стенд прогрет. На занятии акт 2 показывайте как "вот что было на холодной системе" - с цифрами из demo-script.md.'
}

# --- 6. Вкладки --------------------------------------------------------------
Write-Host ''
Write-Host '  Откройте вкладки заранее (порядок = порядок показа):' -ForegroundColor Cyan
$order = @(
    @{ N = 1; Title = 'System Overview';        Key = 'system-overview' },
    @{ N = 2; Title = 'Gateway';                Key = 'gateway-observability' },
    @{ N = 3; Title = 'Terminal-simulator';     Key = 'terminal-simulator-observability' },
    @{ N = 4; Title = 'RabbitMQ Queues';        Key = 'rabbitmq-queues' },
    @{ N = 5; Title = 'RabbitMQ UI (резерв)';   Key = 'rabbitmq-ui' }
)
foreach ($item in $order) {
    Write-Host ("    {0}. {1,-24} {2}" -f $item.N, $item.Title, $script:Dashboards[$item.Key]) -ForegroundColor Gray
}

Write-Host ''
Write-Note 'В каждом дашборде выставьте Time range = Last 15 minutes и Refresh = 5s, иначе графики стоят на месте.'
Write-Note 'Открыть все вкладки разом: powershell -ExecutionPolicy Bypass -File 09-open-dashboards.ps1'

# --- 7. Снимок исходных метрик ----------------------------------------------
Write-Host ''
Write-Do 'Фиксирую исходное состояние метрик'
Add-Journal -Act '00-setup' -Data @{
    ServicesUp = (Get-ServiceUp | ForEach-Object { "$($_.Service)=$($_.Up)" }) -join '; '
    ExternalTpsTotal = Get-ExternalTpsTotal
    CardsGenerated = if ($generatedCount -gt 0) { $generatedCount } else { "пропущено (уже $existingCards)" }
}

Write-Host ''
Write-Host '  Стенд готов к демо.' -ForegroundColor Green
