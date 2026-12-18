[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'dev_tools\project-context-mirror-launcher.cs'
$testDir = Join-Path ([IO.Path]::GetTempPath()) ('Yasnomera mirror ' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($testDir) | Out-Null
$launcher = Join-Path $testDir 'launcher.exe'
$script = Join-Path $testDir 'check child.ps1'
try {
    Add-Type -Path $source -OutputAssembly $launcher -OutputType WindowsApplication
    $executable = [IO.File]::ReadAllBytes($launcher)
    $subsystem = [BitConverter]::ToUInt16($executable, [BitConverter]::ToInt32($executable, 60) + 92)
    if ($subsystem -ne 2) { throw 'The launcher must use the Windows GUI subsystem.' }

    $payload = @'
param([string]$MyDriveRoot, [string]$GitExecutable)
$ErrorActionPreference = 'Stop'
Add-Type -Name ConsoleProbe -Namespace YasnomeraMirror -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();'
if ([YasnomeraMirror.ConsoleProbe]::GetConsoleWindow() -ne [IntPtr]::Zero) { exit 90 }
if ($MyDriveRoot -cne 'G:\Мой диск' -or $GitExecutable -cne 'C:\Git Programs\cmd\git.exe') { exit 91 }
exit 23
'@
    [IO.File]::WriteAllText($script, $payload, [Text.UTF8Encoding]::new($true))
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -MyDriveRoot "G:\Мой диск" -GitExecutable "C:\Git Programs\cmd\git.exe"' -f $script
    $result = Start-Process -FilePath $launcher -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru
    if ($result.ExitCode -ne 23) { throw "Expected a console-free child and exit 23. Actual exit $($result.ExitCode)." }
    'Launcher regression check passed.'
} finally {
    [IO.File]::Delete($script)
    [IO.File]::Delete($launcher)
    [IO.Directory]::Delete($testDir, $false)
}