# 07-act7-generator-ceiling.ps1 - Акт 7. "Генератор - тоже система" (3 минуты).
#
# Экран: терминал + Terminal-simulator Observability.
# Мысль: у генератора нагрузки свой потолок. Просим 200 TPS - факт не удваивается.
#
# Скрипт делает замер на двух уровнях (100 и 200 TPS) и считает отношение
# "факт / запрошено". Если при удвоении запроса факт почти не растёт -
# упёрлись в потолок генератора, а не в систему.
#
# ОСТОРОЖНО: на 200 TPS rate limiter Gateway (100 токенов на IP) начнёт
# отсекать запросы и вернёт 429. Это спроектированная защита, не дефект.
# Если не хотите этой темы на демо - запускайте с -MaxTps 100.
#
# Запуск: powershell -ExecutionPolicy Bypass -File 07-act7-generator-ceiling.ps1
#         powershell -ExecutionPolicy Bypass -File 07-act7-generator-ceiling.ps1 -MaxTps 100

[CmdletBinding()]
param(
    # По 2000 на точку: на 100 TPS это 20 с, на 200 TPS - 10 с. Окно rate[60s]
    # на панели всё равно размажет, но акт 7 смотрит на ответ ГЕНЕРАТОРА
    # (сколько он реально отправил), а не на панель, поэтому длины хватает.
    [int]$Count = 2000,
    [int]$BaseTps = 100,
    [int]$MaxTps = 200,
    [switch]$OpenDashboard
)

. "$PSScriptRoot\_common.ps1"

Write-Act -Number '7' -Title 'Генератор - тоже система'

if ($OpenDashboard) { Open-Dashboard -Name 'terminal-simulator-observability' }

Assert-Observability

function Measure-CeilingPoint {
    param([int]$Requested)

    Write-Host ''
    Write-Host ("  --- Запрос {0} TPS ---" -f $Requested) -ForegroundColor Cyan
    $run = Invoke-LoadRun -Count $Count -Tps $Requested -Scenario 'normal'

    # Ответы 429 приходят почти мгновенно и завышают "фактический" TPS:
    # это не нагрузка на систему, а отказы rate limiter'а. Полезный TPS -
    # только те запросы, что реально прошли в систему.
    $effective = $run.ActualTps
    if ($run.RateLimited -gt 0 -and $run.ElapsedMs -gt 0) {
        $effective = [math]::Round(($run.Submitted - $run.RateLimited) / ($run.ElapsedMs / 1000.0), 1)
    }

    return [pscustomobject]@{
        Requested     = $Requested
        Actual        = $run.ActualTps
        EffectiveTps  = $effective
        Ratio         = $run.TpsRatio
        RateLimited   = $run.RateLimited
        ElapsedMs     = $run.ElapsedMs
    }
}

$basePoint = Measure-CeilingPoint -Requested $BaseTps
$maxPoint  = Measure-CeilingPoint -Requested $MaxTps

# --- Сводка ------------------------------------------------------------------
Write-Host ''
Write-Host '  Сравнение:' -ForegroundColor Cyan
Write-Host ("    {0,-12} {1,-12} {2,-14} {3,-12} {4}" -f 'Запрошено', 'Факт TPS', 'Полезный TPS', 'Факт/запрос', '429') -ForegroundColor Gray
Write-Host ("    {0,-12} {1,-12} {2,-14} {3,-12} {4}" -f "$($basePoint.Requested)", "$($basePoint.Actual)", "$($basePoint.EffectiveTps)", ("x" + $basePoint.Ratio), "$($basePoint.RateLimited)") -ForegroundColor Gray
Write-Host ("    {0,-12} {1,-12} {2,-14} {3,-12} {4}" -f "$($maxPoint.Requested)", "$($maxPoint.Actual)", "$($maxPoint.EffectiveTps)", ("x" + $maxPoint.Ratio), "$($maxPoint.RateLimited)") -ForegroundColor Gray

# Если rate limiter сработал, "сырой" факт TPS завышен мгновенными 429,
# и сравнение по нему прячет потолок (замерено: gain 1.65 при 633 отказах).
# По загрязнённой точке считаем рост по полезному TPS.
$useEffective = ($basePoint.RateLimited -gt 0 -or $maxPoint.RateLimited -gt 0)
$baseForGain = if ($useEffective) { $basePoint.EffectiveTps } else { $basePoint.Actual }
$maxForGain  = if ($useEffective) { $maxPoint.EffectiveTps } else { $maxPoint.Actual }

$tpsGain = if ($baseForGain -gt 0) {
    [math]::Round($maxForGain / $baseForGain, 2)
}
else {
    $null
}

Write-Host ''
Write-Metric -Name 'Запрос вырос в' -Value ("x" + [math]::Round($MaxTps / $BaseTps, 1))
Write-Metric -Name 'Факт вырос в'   -Value ("x" + $tpsGain) -Color Cyan
if ($useEffective) {
    Write-Note 'Рост посчитан по полезному TPS (без ответов 429): они не нагружают систему.'
}

$ceilingHit = ($null -ne $tpsGain -and $tpsGain -lt 1.3)
if ($ceilingHit) {
    Write-Host ''
    Write-Host '  РЕЗУЛЬТАТ: факт почти не вырос при удвоении запроса - упёрлись в потолок генератора.' -ForegroundColor Yellow
}
if ($maxPoint.RateLimited -gt 0) {
    Write-Note "Rate limiter Gateway отсек $($maxPoint.RateLimited) запросов. В .env: TRANSACTIONS_RATE_LIMIT_CAPACITY=100 и REFILL_PER_SECOND=100 - сто токенов на IP."
}

# Реплика строится из фактических чисел: при -MaxTps 100 говорить про
# "двести TPS" было бы неправдой. И слово "потолок" произносим только
# когда он реально зафиксирован, иначе лектор говорит неправду вслух.
if ($ceilingHit) {
    $sayCeiling = @"
Финальный акт. Прошу $MaxTps транзакций в секунду. Система даёт $maxForGain -
при $BaseTps давала $baseForGain. Запрос вырос в $([math]::Round($MaxTps / $BaseTps, 1)) раза,
а факт - только в $tpsGain. Потолок.
Почему - смотрим в код генератора. Внутри главного цикла сабмита стоит
Thread.sleep(1000 / tps). При $MaxTps TPS это sleep на $([math]::Round(1000 / $MaxTps, 1)) миллисекунд.
Но гранулярность системного таймера Windows - пятнадцать с половиной миллисекунд.
Значит sleep(5) и sleep(15) спят примерно одинаково.
"@
}
else {
    $sayCeiling = @"
Финальный акт. Прошу $MaxTps транзакций в секунду, получаю $maxForGain полезных.
Запрос вырос в $([math]::Round($MaxTps / $BaseTps, 1)) раза, факт - в $tpsGain.
Потолок генератора на этих уровнях не подтвердился: либо система ещё держит,
либо замер зашумлён (смотрите колонку 429 и заметку про rate limiter выше).
"@
}
Write-Say $sayCeiling

Write-Say @'
Вот главный урок лекции в живом виде: генератор нагрузки - тоже система,
и у него тоже есть потолок. Если бы я не проверил, я бы решил,
что нашёл деградацию СМП. А на самом деле я измерил свой собственный инструмент.
На Linux этот же код дал бы сто TPS.
'@

Write-Host ''
Write-Note 'Студенты на практике 8 наступят на эти же грабли. Если поставить tps=100 и увидеть провал throughput - это дефект стенда, а не системы.'

Add-Journal -Act '07-generator-ceiling' -Data @{
    BaseTps         = $BaseTps
    BaseActualTps   = $basePoint.Actual
    MaxTps          = $MaxTps
    MaxActualTps    = $maxPoint.Actual
    MaxEffectiveTps = $maxPoint.EffectiveTps
    TpsGain         = $tpsGain
    RateLimited     = $maxPoint.RateLimited
    CeilingDetected = $ceilingHit
}

Show-Checkpoint -Hint 'Переключитесь на System Overview. Enter - финал'
