Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$exe = Join-Path $root "out\TURZX.SideScreen.exe"
$out = Join-Path $root "out\side-screen-http-preview.png"

powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root "TestSideScreenApp.ps1") | Out-Host

$process = $null
$fixtureId = [Guid]::NewGuid().ToString('N')
$fixture = Join-Path $root "out\http-fixture-$fixtureId.py"
$ready = Join-Path $root "out\http-ready-$fixtureId.txt"
try {
    # Bind an isolated port and publish it only after the first complete sample.
    @'
import json
from pathlib import Path
import sys
import threading
import time
from urllib.request import ProxyHandler, build_opener

sys.path.insert(0, sys.argv[1])
import metrics_agent

with metrics_agent.create_server("127.0.0.1", 0) as server:
    serving = threading.Thread(target=server.serve_forever, daemon=True)
    serving.start()
    health_url = f"http://127.0.0.1:{server.server_port}/health"
    opener = build_opener(ProxyHandler({}))
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        try:
            with opener.open(health_url, timeout=.5) as response:
                if json.load(response)["sequence"] > 0:
                    break
        except OSError:
            pass
        time.sleep(.05)
    else:
        raise RuntimeError("Isolated metrics server never published a snapshot")

    ready = Path(sys.argv[2])
    pending = ready.with_suffix(".tmp")
    pending.write_text(str(server.server_port), encoding="ascii")
    pending.replace(ready)
    serving.join()
'@ | Set-Content -LiteralPath $fixture -Encoding UTF8
    $process = Start-Process -FilePath python -ArgumentList @(
        ('"{0}"' -f $fixture), ('"{0}"' -f $root), ('"{0}"' -f $ready)
    ) -WindowStyle Hidden -PassThru
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $ready)) {
        if ($process.HasExited -or [DateTime]::UtcNow -ge $deadline) {
            throw 'Isolated HTTP fixture did not start.'
        }
        Start-Sleep -Milliseconds 100
    }
    $port = [int](Get-Content -LiteralPath $ready -Raw)

    Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    & $exe --metrics-url "http://127.0.0.1:$port/snapshot" --timeout-ms 5000 --output $out
    if ($LASTEXITCODE -ne 0) {
        throw "SideScreen exe failed with exit code $LASTEXITCODE"
    }

    $preview = Get-Item -LiteralPath $out
    if ($preview.Length -le 0) {
        throw "HTTP preview file is empty: $out"
    }

    Write-Host ("OK {0} bytes -> {1}" -f $preview.Length, $preview.FullName)
}
finally {
    if ($process -and !$process.HasExited) {
        Stop-Process -Id $process.Id -Force
        $process.WaitForExit()
    }
    Remove-Item -LiteralPath $fixture, $ready, ([IO.Path]::ChangeExtension($ready, '.tmp')) -Force -ErrorAction SilentlyContinue
}
