param(
    [string]$Python = "python",
    [string]$OutputFile
)
$ErrorActionPreference = "Stop"
if ((Get-TimeZone).Id -ne "China Standard Time") { throw "Set triggers for your local timezone before installing." }
$exe = (Get-Command $Python -CommandType Application | Select-Object -First 1).Source
& $exe -B -c "import sys,lxml.html; assert sys.version_info >= (3,11)"
if ($LASTEXITCODE -ne 0) { throw "Python 3.11+ and lxml are required." }
$windowless = Join-Path (Split-Path $exe) "pythonw.exe"
if (Test-Path -LiteralPath $windowless) { $exe = $windowless }
$script = Join-Path $PSScriptRoot "messages\scheduled.py"
$arguments = '-B -X utf8 "' + $script + '"'
if ($OutputFile) {
    $target = [IO.Path]::GetFullPath($OutputFile)
    if ([IO.Path]::GetExtension($target) -ne ".html") { throw "Expected an HTML file." }
    $arguments += ' --output "' + $target + '"'
}
$action = New-ScheduledTaskAction -Execute $exe -Argument $arguments -WorkingDirectory $PSScriptRoot
$triggers = foreach ($hour in 8,12,15) {
    New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.AddHours($hour))
}
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 45) -RestartCount 2 -RestartInterval (New-TimeSpan -Minutes 10)
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName "JiangsuTenderBoard-zhh" -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Description "Refresh local Jiangsu tender board at 08:00, 12:00, 15:00 China time"
