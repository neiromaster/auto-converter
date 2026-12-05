. .\includes\Write-Log.ps1

# === Запуск FFmpeg с прогрессом и остановкой по Esc: возвращает код выхода, $null — если остановили по Esc ===
function Invoke-FfmpegWithProgress {
    param(
        [string]$InputFile,
        [string]$OutputFile,
        [string[]]$Arguments,
        [string]$FFmpegPath
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FFmpegPath
    $psi.Arguments = $Arguments -join " "
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    try {
        $proc.Start() | Out-Null

        $TotalDuration = $null
        $StartTime = Get-Date
        $Speed = 0
        $Cancelled = $false

        $errorReader = $proc.StandardError.BaseStream
        $errorBuffer = New-Object System.IO.StreamReader($errorReader)

        while (-not $proc.HasExited) {
            if (-not [System.Console]::IsInputRedirected -and [System.Console]::KeyAvailable) {
                $key = [System.Console]::ReadKey($true)
                if ($key.Key -eq [System.ConsoleKey]::Escape) {
                    Write-Log "🛑 Принудительная остановка конвертации (Esc)..." -Red
                    $proc.Kill()
                    $Cancelled = $true

                    # Пауза, чтобы система успела освободить файл
                    Start-Sleep -Milliseconds 500

                    if (Test-Path -LiteralPath $OutputFile) {
                        Write-Log "🗑️ Удаление временного файла: $OutputFile" -Pale
                        try {
                            Remove-Item -LiteralPath $OutputFile -Force -ErrorAction Stop
                        }
                        catch {
                            Write-Log "⚠️ Не удалось удалить временный файл: $OutputFile. Ошибка: $($_.Exception.Message)" -Red
                        }
                    }

                    break
                }
            }


            if (-not $errorBuffer.EndOfStream) {
                $line = $errorBuffer.ReadLine()
                if ($line -match "Duration:\s*(\d{2}:\d{2}:\d{2}\.\d{2})") {
                    $TotalDuration = [timespan]::Parse($matches[1])
                }
                if ($line -match "time=(\d{2}:\d{2}:\d{2}\.\d{2})") {
                    $CurrentTime = [timespan]::Parse($matches[1])
                    if ($TotalDuration.TotalSeconds -gt 0) {
                        $Percent = [Math]::Min(99.9, ($CurrentTime.TotalSeconds / $TotalDuration.TotalSeconds) * 100)
                        $Elapsed = (Get-Date) - $StartTime
                        if ($Elapsed.TotalSeconds -gt 0) {
                            $Speed = $CurrentTime.TotalSeconds / $Elapsed.TotalSeconds
                        }
                        $Remaining = [TimeSpan]::FromSeconds(($TotalDuration.TotalSeconds - $CurrentTime.TotalSeconds) / $Speed)
                        Write-Progress -Activity "Конвертируем: $(Split-Path $InputFile -Leaf)" `
                            -Status ("{0:F1}% | {1:F2}x | осталось {2:mm\:ss}" -f $Percent, $Speed, $Remaining) `
                            -PercentComplete $Percent
                    }
                }
            }

            Start-Sleep -Milliseconds 200
        }

        if (-not $Cancelled) {
            $proc.WaitForExit()
        }

        Write-Progress -Activity "Конвертация" -Completed

        if ($Cancelled) {
            return $null
        }
        return $proc.ExitCode
    }
    catch {
        Write-Log "❌ Ошибка во время конвертации: $_" -Red
        return $null
    }
    finally {
        if (-not $proc.HasExited) {
            $proc.Kill()
        }
        $proc.Dispose()
    }
}

# === Конвертация с CUDA (с поддержкой остановки по Esc); если аппаратный путь упал — повтор с программным масштабированием ===
function Convert-VideoWithProgress {
    param(
        [string]$InputFile,
        [string]$OutputFile,
        [string]$DecoderCommand = $null,
        [int]$ScaleWidth = 0,
        [int]$ScaleHeight = 0,
        [int]$VideoWidth = 0,
        [int]$VideoHeight = 0,
        [int]$QP = 30,
        [string]$FFmpegPath
    )

    $decoder = @()
    if ($DecoderCommand) {
        $decoder = $DecoderCommand.Split(" ")
    }

    $fitToCanvas = {
        param([int]$Width, [int]$Height)
        "scale=${Width}:${Height}:force_original_aspect_ratio=decrease:force_divisible_by=2,pad=${Width}:${Height}:(ow-iw)/2:(oh-ih)/2,setsar=1,format=nv12"
    }

    $hardwareFilter = "scale_cuda=format=nv12"
    $softwareFilter = "format=nv12"
    if ($ScaleWidth -gt 0 -and $ScaleHeight -gt 0) {
        $hardwareFilter = "scale_cuda=w=${ScaleWidth}:h=${ScaleHeight}:format=nv12"
        $softwareFilter = & $fitToCanvas $ScaleWidth $ScaleHeight
    }
    elseif ($VideoWidth -gt 0 -and $VideoHeight -gt 0) {
        $softwareFilter = & $fitToCanvas $VideoWidth $VideoHeight
    }

    $mapping = @("-map", "0:v:0", "-map", "0:a:0")
    $encoding = @(
        "-c:v", "h264_nvenc",
        "-preset", "p5",
        "-rc", "constqp",
        "-qp", "$QP",
        "-c:a", "aac",
        "-b:a", "128k",
        "-sn",
        "-movflags", "+faststart",
        "-f", "matroska",
        "-y",
        "`"$OutputFile`""
    )

    $attempts = @(
        @{ Label = "🚀"; Arguments = @("-hwaccel", "cuda", "-hwaccel_output_format", "cuda") + $decoder + @("-i", "`"$InputFile`"") + $mapping + @("-vf", "`"$hardwareFilter`"") + $encoding }
        @{ Label = "🔁"; Arguments = $decoder + @("-i", "`"$InputFile`"") + $mapping + @("-vf", "`"$softwareFilter`"") + $encoding }
    )

    foreach ($attempt in $attempts) {
        Write-Log "$($attempt.Label) FFmpeg: $($attempt.Arguments -join ' ')" -Pale

        $exitCode = Invoke-FfmpegWithProgress -InputFile $InputFile -OutputFile $OutputFile -Arguments $attempt.Arguments -FFmpegPath $FFmpegPath

        if ($exitCode -eq 0) {
            return $true
        }
        if ($null -eq $exitCode) {
            return $false
        }
        if ($attempt.Label -eq "🚀") {
            Write-Log "⚠️ Аппаратное масштабирование не удалось (код $exitCode), повторяю с программным..."
        }
    }

    return $false
}
