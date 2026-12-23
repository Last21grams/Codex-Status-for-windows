$ErrorActionPreference = 'Stop'
$env:SystemRoot = [Environment]::GetFolderPath('Windows')
$env:windir = $env:SystemRoot
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'CodexStatusWidget.ps1') -Raw
$title = 'Codex Widget Recovery Test ' + [guid]::NewGuid().ToString('N')
$native = [regex]::Match($source, "(?s)Add-Type -TypeDefinition @'\r?\n(.*?)\r?\n'@").Groups[1].Value
if (!$native) { throw 'Native widget window code was not found' }
Add-Type -TypeDefinition $native.Replace('CodexWidgetMemory', 'CodexWidgetRecoveryTest').Replace('Codex Status', $title)
$testRoot = Join-Path $env:TEMP ('codex-widget-recovery-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $testRoot)
$helperPath = Join-Path $testRoot 'helper.ps1'
$helperSource = @'
param([string]$ReadyPath, [switch]$Stall, [string]$MutexName)
$ErrorActionPreference = 'Stop'
if ($MutexName) { $mutex = [Threading.Mutex]::new($true, $MutexName) }
Add-Type -AssemblyName PresentationFramework
$window = [Windows.Window]::new()
$window.Title = '__TITLE__'
$window.Width = 100; $window.Height = 50
$window.Left = -10000; $window.Top = -10000
$window.ShowInTaskbar = $false
$window.Add_Loaded({
    [IO.File]::WriteAllText($ReadyPath, 'ready')
    if ($Stall) { [Threading.Thread]::Sleep(30000) }
})
[void]$window.ShowDialog()
'@
[IO.File]::WriteAllText($helperPath, $helperSource.Replace('__TITLE__', $title))
$helper = $null
$replacement = $null
try {
    foreach ($stall in @($false, $true)) {
        $ready = Join-Path $testRoot ('ready-' + $stall)
        $arguments = '-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "' + $helperPath + '" -ReadyPath "' + $ready + '"'
        if ($stall) { $arguments += ' -Stall' }
        $helper = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $arguments -WindowStyle Hidden -PassThru
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Path -LiteralPath $ready) -and $clock.Elapsed.TotalSeconds -lt 10 -and !$helper.HasExited) {
            Start-Sleep -Milliseconds 100
        }
        if (!(Test-Path -LiteralPath $ready)) { throw 'Test window did not initialize' }
        # Let the responsive fixture return from Loaded and start its dispatcher.
        Start-Sleep -Milliseconds 200
        $clock.Restart()
        $result = [CodexWidgetRecoveryTest]::RestoreExisting()
        if ($stall) {
            if ($result -ne 2 -or !$helper.HasExited -or $clock.Elapsed.TotalSeconds -gt 6) {
                throw "Unresponsive window did not recover: result=$result"
            }
            Write-Host 'PASS stalled widget is stopped within the recovery budget'
        } else {
            if ($result -ne 1 -or $helper.HasExited) { throw "Healthy window was not preserved: result=$result" }
            Write-Host 'PASS responsive widget is restored without restarting'
        }
        if (!$helper.HasExited) { $helper.Kill(); $helper.WaitForExit() }
        $helper.Dispose(); $helper = $null
    }
    if ([CodexWidgetRecoveryTest]::RestoreExisting() -ne 0) { throw 'Missing window should not trigger recovery' }
    Write-Host 'PASS missing window does not terminate a process'

    # Run the complete startup path against an isolated, stalled mutex owner.
    # Unique window/mutex/event names keep the user's real widget untouched.
    $mutexName = 'Local\' + $title.Replace(' ', '_')
    $ready = Join-Path $testRoot 'ready-integration'
    $arguments = '-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "' + $helperPath + '" -ReadyPath "' + $ready + '" -Stall -MutexName "' + $mutexName + '"'
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $helper = Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden -PassThru
    $clock.Restart()
    while (!(Test-Path -LiteralPath $ready) -and $clock.Elapsed.TotalSeconds -lt 10 -and !$helper.HasExited) { Start-Sleep -Milliseconds 100 }
    if (!(Test-Path -LiteralPath $ready)) { throw 'Integration fixture did not initialize' }
    $copyPath = Join-Path $testRoot 'widget.ps1'
    $copy = $source.Replace('Codex Status', $title).Replace('Local\CodexStatusWidget_9C9A89F2', $mutexName).Replace('Local\CodexStatusWidget_Wake_9C9A89F2', $mutexName + '_Wake')
    $copy = $copy.Replace('if ($Probe) {', "function Get-CodexAuthHeaders { return `$null }`r`nif (`$Probe) {")
    [IO.File]::WriteAllText($copyPath, $copy, [Text.UTF8Encoding]::new($true))
    $replacement = Start-Process -FilePath $powershell -ArgumentList ('-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "' + $copyPath + '" -SessionsRoot "' + (Join-Path $testRoot 'missing-sessions') + '"') -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $testRoot 'stderr.log')
    $clock.Restart()
    $reopened = $false
    while (!$reopened -and $clock.Elapsed.TotalSeconds -lt 12 -and !$replacement.HasExited) {
        Start-Sleep -Milliseconds 100
        $window = [CodexWidgetRecoveryTest]::FindWidgetWindow($title)
        if ($window -ne [IntPtr]::Zero) {
            $owner = [uint32]0
            [void][CodexWidgetRecoveryTest]::GetWindowThreadProcessId($window, [ref]$owner)
            $reopened = $owner -eq $replacement.Id
        }
    }
    if (!$reopened -or !$helper.HasExited) {
        Get-Content -LiteralPath (Join-Path $testRoot 'stderr.log')
        if (Test-Path (Join-Path $testRoot 'CodexStatusWidget-errors.log')) { Get-Content (Join-Path $testRoot 'CodexStatusWidget-errors.log') }
        throw "Full startup recovery failed: fixtureExited=$($helper.HasExited) replacementExited=$($replacement.HasExited) hwnd=$window owner=$owner replacement=$($replacement.Id)"
    }
    Write-Host 'PASS complete startup recovers the abandoned singleton mutex and opens a replacement window'
} finally {
    if ($replacement) {
        if (!$replacement.HasExited) { $replacement.Kill(); $replacement.WaitForExit() }
        $replacement.Dispose()
    }
    if ($helper) {
        if (!$helper.HasExited) { $helper.Kill(); $helper.WaitForExit() }
        $helper.Dispose()
    }
    # This directory was created above solely for these fixtures.
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
