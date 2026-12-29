# Keep moon as the test runner. It buffers individual test events until the
# executable exits, so a stalled executable otherwise leaves no test name.
$ErrorActionPreference = "Stop"
$moon = (Get-Command moon.exe -CommandType Application).Source
$suite = Start-Process -FilePath $moon -ArgumentList "test --target native -j 4" -NoNewWindow -PassThru
if ($suite.WaitForExit(420000)) {
    exit $suite.ExitCode
}

# Only replay a test executable launched by this invocation, with the same
# test selection. Read its structured stderr events without logging payloads.
$root = (Resolve-Path "_build\native\debug\test").Path + "\"
$drivers = Get-CimInstance Win32_Process -Filter "ParentProcessId = $($suite.Id)" |
    Where-Object {
        $_.Name -like "*_test.exe" -and $_.ExecutablePath -and
        $_.ExecutablePath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
    }
if ($suite.HasExited) {
    exit $suite.ExitCode
}
$suite.Kill($true)
$suite.WaitForExit()
foreach ($driver in $drivers) {
    Write-Host "Timed out waiting for $($driver.Name). Replaying for diagnostics."
    $selection = $driver.CommandLine -replace '^\s*(?:"[^"]+"|\S+)\s+', ''
    $trace = Join-Path $env:RUNNER_TEMP "moon-test-$($driver.ProcessId).log"
    $probe = Start-Process -FilePath $driver.ExecutablePath -ArgumentList $selection -NoNewWindow -PassThru -RedirectStandardError $trace
    if (!$probe.WaitForExit(150000)) {
        $probe.Kill($true)
    }
    $probe.WaitForExit()
    $pending = @{}
    foreach ($line in Get-Content -LiteralPath $trace) {
        if ($line -notmatch '^\{"type":"(start|result)",') { continue }
        $testEvent = ConvertFrom-Json -InputObject $line
        $key = "$($testEvent.file) index $($testEvent.index)"
        if ($testEvent.type -eq "start") {
            $pending[$key] = $true
        } else {
            $pending.Remove($key)
            if ($testEvent.message) {
                Write-Host "Test diagnostic in $($driver.Name) - $key"
            }
        }
    }
    foreach ($key in $pending.Keys) {
        Write-Host "Unfinished in $($driver.Name) - $key"
    }
}
throw "Native tests did not complete in seven minutes."
