# demo.ps1 - интерактивное меню демо к практике 8 (модуль 8).
#
# Одна точка входа: показывает акты в правильном порядке, запускает нужный
# скрипт и возвращается в меню. Так на занятии не нужно помнить имена файлов.
#
# Запуск: powershell -ExecutionPolicy Bypass -File demo.ps1
#
# Прямой запуск отдельного акта (если меню мешает):
#   powershell -ExecutionPolicy Bypass -File 03-act3-percentiles.ps1 -OpenDashboard

[CmdletBinding()]
param(
    # Запустить полный прогон подряд, без остановок между актами.
    [switch]$RunAll,
    # Не открывать дашборды автоматически.
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'

$acts = @(
    [pscustomobject]@{ N = '0';  File = '00-setup.ps1';                  Title = 'Подготовка стенда (за 10 мин до занятия)'; Time = '3 мин' }
    [pscustomobject]@{ N = '1';  File = '01-act1-idle.ps1';              Title = 'Покой';                                    Time = '1 мин' }
    [pscustomobject]@{ N = '2';  File = '02-act2-warmup.ps1';            Title = 'Warmup';                                   Time = '3 мин' }
    [pscustomobject]@{ N = '3';  File = '03-act3-percentiles.ps1';       Title = 'Перцентили (база 25 TPS)';                 Time = '3 мин' }
    [pscustomobject]@{ N = '4';  File = '04-act4-external-tps.ps1';      Title = 'External TPS: задали 25 - получили 25';    Time = '1,5 мин' }
    [pscustomobject]@{ N = '5';  File = '05-act5-backlog.ps1';           Title = 'Backlog в очереди';                        Time = '3 мин' }
    [pscustomobject]@{ N = '5б'; File = '05b-act5b-queue-growth.ps1';    Title = 'Рост и разбор очереди (сильный приём)';    Time = '4 мин' }
    [pscustomobject]@{ N = '6';  File = '06-act6-knee.ps1';              Title = 'Колено (кульминация)';                     Time = '5 мин' }
    [pscustomobject]@{ N = '7';  File = '07-act7-generator-ceiling.ps1'; Title = 'Генератор - тоже система';                 Time = '3 мин' }
    [pscustomobject]@{ N = '8';  File = '08-final.ps1';                  Title = 'Финал + сводка по актам';                  Time = '1 мин' }
)

$tools = @(
    [pscustomobject]@{ N = 'r';  File = '00b-reset-data.ps1';      Title = 'Сброс данных стенда (стабильные цифры)' }
    [pscustomobject]@{ N = 'R';  File = '00b-reset-data.ps1';      Title = 'Полный сброс: пересоздать схему БД + Flyway' }
    [pscustomobject]@{ N = 's';  File = '10-snapshot-metrics.ps1'; Title = 'Снимок метрик в файл (план Б / заготовка отчёта)' }
    [pscustomobject]@{ N = 'd';  File = '09-open-dashboards.ps1';  Title = 'Открыть все дашборды' }
    [pscustomobject]@{ N = 'c';  File = '08-final.ps1';            Title = 'Очистить журнал прогона (запуск с -ClearJournal)' }
)

function Show-Menu {
    Clear-Host
    Write-Host ''
    Write-Host '  ДЕМО К ЛЕКЦИИ 15 - нагрузочное тестирование и производительность конвейера' -ForegroundColor Cyan
    Write-Host '  ' + ('-' * 74) -ForegroundColor DarkCyan
    Write-Host ''
    Write-Host '   Акт   Название                                                Длительность' -ForegroundColor DarkGray
    foreach ($act in $acts) {
        Write-Host ("   {0,-5} {1,-57} {2}" -f $act.N, $act.Title, $act.Time)
    }
    Write-Host ''
    Write-Host '   Инструменты:' -ForegroundColor DarkGray
    foreach ($tool in $tools) {
        Write-Host ("   {0,-5} {1}" -f $tool.N, $tool.Title)
    }
    Write-Host ''
    Write-Host '   a     Прогнать всё подряд (0 -> 8)' -ForegroundColor Yellow
    Write-Host '   q     Выход' -ForegroundColor DarkGray
    Write-Host ''
}

function Invoke-ActScript {
    param(
        [Parameter(Mandatory)][string]$File,
        [string[]]$ExtraArgs = @()
    )

    $path = Join-Path $PSScriptRoot $File
    if (-not (Test-Path $path)) {
        Write-Host "  Файл не найден: $path" -ForegroundColor Red
        Start-Sleep -Seconds 2
        return
    }

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $path) + $ExtraArgs
    & powershell.exe @argList
    $actExitCode = $LASTEXITCODE

    if ($actExitCode -ne 0) {
        Write-Host ''
        Write-Host "  [акт завершился с кодом $actExitCode]" -ForegroundColor Red
    }

    Write-Host ''
    Write-Host '  [акт завершён] Нажмите Enter, чтобы вернуться в меню' -ForegroundColor DarkGray -NoNewline
    # Тот же null-guard: EOF на этом приглашении не должен ронять меню.
    $null = Read-Host
}

function Invoke-RunAll {
    # Журнал чистим до прогона, иначе финальная сводка смешает записи
    # этого прогона с записями прошлых (Add-Journal перезаписывает только
    # те акты, что реально запускались).
    Remove-Item (Join-Path $PSScriptRoot 'demo-run.log.json') -Force -ErrorAction SilentlyContinue

    $extra = if ($NoBrowser) { @() } else { @('-OpenDashboard') }

    foreach ($item in $acts) {
        $path = Join-Path $PSScriptRoot $item.File
        Write-Host ''
        Write-Host ("  Запускаю акт {0}: {1}" -f $item.N, $item.Title) -ForegroundColor Cyan
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path @extra
        if ($LASTEXITCODE -ne 0) {
            Write-Host ("  Акт {0} завершился с кодом {1}. Останавливаюсь." -f $item.N, $LASTEXITCODE) -ForegroundColor Red
            return
        }
    }
    Write-Host '  Все акты пройдены.' -ForegroundColor Green
}

if ($RunAll) {
    Invoke-RunAll
    exit 0
}

while ($true) {
    Show-Menu

    # Read-Host возвращает $null, когда stdin закрыт (перенаправленный ввод,
    # запуск из задачи, Ctrl+Z). Вызов .Trim() на $null роняет скрипт с
    # InvokeMethodOnNull - поэтому проверяем явно и выходим по EOF.
    $rawChoice = Read-Host '  Выберите акт'
    if ($null -eq $rawChoice) {
        Write-Host ''
        Write-Host '  Ввод завершён (EOF) - выходим из меню.' -ForegroundColor DarkGray
        exit 0
    }
    $choice = $rawChoice.Trim()

    switch ($choice) {
        'q' { exit 0 }
        'a' { Invoke-RunAll }
        # switch в PowerShell регистронезависим: ввод 'R' попадает в ветку 'r'
        # первой, и отдельная ветка 'R' недостижима. Различаем через -ceq.
        'r' {
            if ($choice -ceq 'R') { Invoke-ActScript -File '00b-reset-data.ps1' -ExtraArgs @('-Level', 'Full') }
            else { Invoke-ActScript -File '00b-reset-data.ps1' }
        }
        's' { Invoke-ActScript -File '10-snapshot-metrics.ps1' }
        'd' { Invoke-ActScript -File '09-open-dashboards.ps1' }
        'c' { Invoke-ActScript -File '08-final.ps1' -ExtraArgs @('-ClearJournal') }
        '0' { Invoke-ActScript -File '00-setup.ps1' }
        '1' { Invoke-ActScript -File '01-act1-idle.ps1' -ExtraArgs @('-OpenDashboard') }
        '2' { Invoke-ActScript -File '02-act2-warmup.ps1' -ExtraArgs @('-OpenDashboard') }
        '3' { Invoke-ActScript -File '03-act3-percentiles.ps1' -ExtraArgs @('-OpenDashboard') }
        '4' { Invoke-ActScript -File '04-act4-external-tps.ps1' -ExtraArgs @('-OpenDashboard') }
        '5' { Invoke-ActScript -File '05-act5-backlog.ps1' -ExtraArgs @('-OpenDashboard') }
        '5б' { Invoke-ActScript -File '05b-act5b-queue-growth.ps1' -ExtraArgs @('-OpenDashboard') }
        '6' { Invoke-ActScript -File '06-act6-knee.ps1' -ExtraArgs @('-OpenDashboard') }
        '7' { Invoke-ActScript -File '07-act7-generator-ceiling.ps1' -ExtraArgs @('-OpenDashboard') }
        '8' { Invoke-ActScript -File '08-final.ps1' -ExtraArgs @('-OpenDashboard') }
        default {
            Write-Host "  Неизвестная команда: '$choice'" -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }
    }
}
