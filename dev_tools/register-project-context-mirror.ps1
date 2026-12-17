[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$MyDriveRoot,
    [string]$GitExecutable
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$taskName = 'Yasnomera Project Context Mirror'
$syncScript = Join-Path $PSScriptRoot 'sync-project-context.ps1'
$launcherSource = Join-Path $PSScriptRoot 'project-context-mirror-launcher.cs'
$powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$service = Join-Path $env:LOCALAPPDATA 'Yasnomera\ProjectContextMirror'
$MyDriveRoot = [IO.Path]::GetFullPath($MyDriveRoot).TrimEnd('\')
if ($MyDriveRoot -notmatch '^G:\\[^\\"]+$') { throw 'Expected a My Drive folder directly under G:.' }

function Assert-PlainPath([string]$Path) {
    $parent = [IO.Path]::GetDirectoryName($Path)
    if ($parent) { Assert-PlainPath $parent }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing reparse point: $Path"
    }
}

function Test-TaskOwner([string]$UserId) {
    if ($UserId -eq $identity.User.Value) { return $true }
    try {
        $account = [Security.Principal.NTAccount]::new($UserId)
        return $account.Translate([Security.Principal.SecurityIdentifier]).Value -eq $identity.User.Value
    } catch { return $false }
}

function Read-MirrorTask {
    $tasks = @(Get-ScheduledTask | Where-Object { $_ -and $_.TaskName -eq $taskName })
    if ($tasks.Count -gt 1 -or ($tasks.Count -eq 1 -and $tasks[0].TaskPath -ne '\')) {
        throw "Ambiguous task '$taskName'. Inspect Task Scheduler before migrating."
    }
    $tasks
}

Assert-PlainPath $syncScript
Assert-PlainPath $launcherSource
Assert-PlainPath $service
$hash = (Get-FileHash -LiteralPath $syncScript -Algorithm SHA256).Hash
$runner = Join-Path $service "runner-$hash.ps1"
$launcherHash = (Get-FileHash -LiteralPath $launcherSource -Algorithm SHA256).Hash
$launcher = Join-Path $service "launcher-$launcherHash.exe"
Assert-PlainPath $runner
Assert-PlainPath $launcher

$prefix = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File'
$existing = Read-MirrorTask
$oldXml = $null
$oldGit = $null
$oldScript = $null

if ($existing) {
    $existing | Select-Object TaskName, TaskPath, State, Actions, Triggers, Principal | Format-List | Out-Host
    $actions = @($existing.Actions)
    $launcherPattern = '^' + [regex]::Escape($service + '\launcher-') + '[A-F0-9]{64}\.exe$'
    if ($existing.State -in @('Running', 'Disabled') -or $actions.Count -ne 1 -or
        ($actions[0].Execute -ine $powerShell -and $actions[0].Execute -notmatch $launcherPattern) -or
        -not (Test-TaskOwner $existing.Principal.UserId) -or
        $existing.Principal.LogonType -ne 'Interactive' -or $existing.Principal.RunLevel -ne 'Limited') {
        throw "Unexpected task configuration for '$taskName'. Inspect it before migrating."
    }
    $oldXml = Export-ScheduledTask -TaskName $taskName -TaskPath '\'
    $legacyPattern = '^' + [regex]::Escape($prefix) +
        ' "([A-Za-z]:\\[^"]+\\dev_tools\\sync-project-context\.ps1)" -MyDriveRoot "' +
        [regex]::Escape($MyDriveRoot) + '"$'
    $installedPattern = '^' + [regex]::Escape($prefix + ' "' + $service + '\runner-') +
        '[A-F0-9]{64}\.ps1" -MyDriveRoot "' + [regex]::Escape($MyDriveRoot) + '" -GitExecutable "([^"]+)"$'
    if ($actions[0].Arguments -match $installedPattern) {
        $oldGit = $Matches[1]
    } elseif ($actions[0].Execute -ieq $powerShell -and $actions[0].Arguments -match $legacyPattern) {
        $oldScript = $Matches[1]
    } else {
        throw "Unrecognized existing action for '$taskName'. Inspect it before migrating."
    }
}

if (-not $GitExecutable) {
    $GitExecutable = if ($oldGit) { $oldGit } else { (Get-Command git.exe -CommandType Application).Source }
}
$git = [IO.Path]::GetFullPath($GitExecutable)
if ($git.Contains('"') -or -not (Test-Path -LiteralPath $git -PathType Leaf)) {
    throw "Git is unavailable at '$git'. Supply the full path with -GitExecutable."
}
if ($oldScript) {
    Assert-PlainPath $oldScript
    $oldRepo = Split-Path -Parent (Split-Path -Parent $oldScript)
    $oldOrigin = & $git -C $oldRepo config --local --get remote.origin.url
    if ($LASTEXITCODE -ne 0 -or $oldOrigin -cne 'https://github.com/Porfhub/my_calculator.git') {
        throw 'The previous action is not backed by the expected Yasnomera checkout.'
    }
}

New-Item -ItemType Directory -Path $service -Force | Out-Null
if (-not (Test-Path -LiteralPath $runner)) { [IO.File]::Copy($syncScript, $runner, $false) }
if ((Get-FileHash -LiteralPath $runner -Algorithm SHA256).Hash -ne $hash) { throw 'Installed script failed SHA-256 verification.' }

if (-not (Test-Path -LiteralPath $launcher)) {
    $build = Join-Path $service ('build-' + [guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($build) | Out-Null
    $compiled = Join-Path $build ([IO.Path]::GetFileName($launcher))
    try {
        Add-Type -Path $launcherSource -OutputAssembly $compiled -OutputType WindowsApplication
        [IO.File]::Move($compiled, $launcher)
    } finally {
        [IO.File]::Delete($compiled)
        [IO.Directory]::Delete($build, $false)
    }
}

# Verify the same launcher and arguments used by the scheduled action.
$arguments = '{0} "{1}" -MyDriveRoot "{2}" -GitExecutable "{3}"' -f $prefix, $runner, $MyDriveRoot, $git
$trial = Start-Process -FilePath $launcher -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru
if ($trial.ExitCode -ne 0) { throw "Initial mirror verification failed (exit $($trial.ExitCode)). See sync.log in $service." }

$current = Read-MirrorTask
if ([bool]$existing -ne [bool]$current -or ($current -and (
    $current.State -in @('Running', 'Disabled') -or
    (Export-ScheduledTask -TaskName $taskName -TaskPath '\') -cne $oldXml))) {
    throw 'Task changed during installation. Retry after inspecting its configuration.'
}

if ($current) {
    $action = $current.Actions[0]
    if ($action.Execute -ine $launcher -or $action.Arguments -cne $arguments) {
        $backup = Join-Path $service ("task-before-" + [guid]::NewGuid().ToString('N') + '.xml')
        Assert-PlainPath $backup
        [IO.File]::WriteAllText($backup, $oldXml, [Text.Encoding]::Unicode)
        if ([IO.File]::ReadAllText($backup) -cne $oldXml) { throw 'Task backup verification failed.' }
        Write-Host "Previous task XML saved to $backup"
        $action.Execute = $launcher
        $action.Arguments = $arguments
        Set-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action | Out-Null
    }
} else {
    $action = New-ScheduledTaskAction -Execute $launcher -Argument $arguments
    $triggers = @(
        (New-ScheduledTaskTrigger -AtLogOn -User $identity.Name),
        (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15))
    )
    $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Description 'One-way verified Markdown mirror from GitHub main to My Drive.' | Out-Null
}
Get-ScheduledTask -TaskName $taskName -TaskPath '\' | Select-Object TaskName, State, Actions, Triggers, Principal
