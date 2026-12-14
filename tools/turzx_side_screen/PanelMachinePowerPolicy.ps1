function Get-TurzxNativeSerialEndpoint {
    param([string]$Port)
    # Only current, started devnodes. Historical instances often retain their COM numbers.
    $devices = @(Get-HS2NativePresentDevices -InstancePatterns 'USB\VID_0525&PID_A4A7\*' |
        Where-Object { $null -ne $_ })
    if ($devices.Count -ne 1) { throw 'Expected one present, healthy TURZX endpoint.' }
    $instance = $devices[0].InstanceId
    $actual = Get-ItemPropertyValue -LiteralPath (
        'HKLM:\SYSTEM\CurrentControlSet\Enum\{0}\Device Parameters' -f $instance
    ) -Name PortName -ErrorAction Stop
    if ($actual -notmatch '^COM[1-9][0-9]*$' -or ($Port -and $actual -ine $Port) -or
        $actual -notin [IO.Ports.SerialPort]::GetPortNames()) {
        throw "TURZX serial port unavailable or different from pinned port '$Port'."
    }
    return [pscustomobject]@{ InstanceId = $instance; Port = $actual }
}

function Update-TurzxComputerScripts {
    param([string]$Text, [string]$Shell, [string]$Arguments, [string]$Port,
        [string]$BindingPath, [switch]$Uninstall, [switch]$PinPort)
    foreach ($section in @('Startup', 'Shutdown')) {
        $block = [regex]::Match($Text, "(?ims)^[ \t]*\[$section\][ \t]*(?:\r?\n|\z)(?<body>.*?)(?=^[ \t]*\[|\z)")
        $keys = [regex]'(?im)^[ \t]*(\d+)(CmdLine|Parameters)[ \t]*=([^\r\n]*)\r?\n?'
        $body = $block.Groups['body'].Value
        $entries = @{}
        foreach ($match in $keys.Matches($body)) {
            $index = [int]$match.Groups[1].Value
            if (-not $entries.ContainsKey($index)) { $entries[$index] = @{} }
            $entries[$index][$match.Groups[2].Value] = $match.Groups[3].Value
        }
        $retained = @($entries.Keys | Sort-Object | ForEach-Object { $entries[$_] } | Where-Object {
            $_['CmdLine'] -ine $Shell -or -not ([string]$_['Parameters']).StartsWith($Arguments, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($Uninstall -and $retained.Count -eq $entries.Count) { continue }
        if (-not $Uninstall) {
            $parameters = if ($section -eq 'Startup') { "$Arguments -Phase Boot -Port $Port" }
                else { "$Arguments -Phase Shutdown -Port $Port -BindingPath " + '"' + $BindingPath + '"' }
            if ($PinPort) { $parameters += ' -PinPort' }
            $retained += @{ CmdLine = $Shell; Parameters = $parameters }
        }
        $updatedBody = $keys.Replace($body, '')
        for ($index = 0; $index -lt $retained.Count; $index++) {
            $updatedBody += "$($index)CmdLine=$($retained[$index]['CmdLine'])" + [Environment]::NewLine
            $updatedBody += "$($index)Parameters=$($retained[$index]['Parameters'])" + [Environment]::NewLine
        }
        $updated = if ($updatedBody.Trim()) { "[$section]" + [Environment]::NewLine + $updatedBody }
            else { '' }
        $Text = if ($block.Success) { $Text.Remove($block.Index, $block.Length).Insert($block.Index, $updated) }
            else { ($Text.TrimEnd() + [Environment]::NewLine + $updated).TrimStart([char]13, [char]10) }
    }
    return $Text
}

function Set-TurzxMachinePowerPolicy {
    param([string]$Root, [string]$Port, [switch]$Uninstall, [switch]$PinPort)
    $scriptsDir = Join-Path $env:SystemRoot 'System32\GroupPolicy\Machine\Scripts'
    $payload = Join-Path $scriptsDir 'TURZX.PanelPower'
    $ini = Join-Path $scriptsDir 'scripts.ini'
    $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $payload 'Invoke-PanelMachinePower.ps1')
    $binding = if ($Root) { Join-Path $Root 'tools\turzx_side_screen\out\hs2-usb-topology-binding.json' } else { '' }
    $assets = @('Invoke-PanelMachinePower.ps1', 'PanelMachinePowerPolicy.ps1',
        'PanelDevicePolicy.ps1', 'HS2ActiveRecoveryPolicy.ps1', 'SideScreenDisplayPowerPolicy.ps1')
    $controller = 'TURZX.SideScreen.Power.exe'
    $rjcp = 'RJCP.SerialPortStream.dll'
    if (-not $Uninstall) {
        & (Join-Path $PSScriptRoot 'SetTurzxBrightness.ps1') -Root $Root -Port $Port -Brightness 0 -DryRun
        New-Item -ItemType Directory -Path $payload -Force | Out-Null
        foreach ($asset in $assets) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $asset) -Destination $payload -Force }
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot "out\$controller"), (Join-Path $Root $rjcp) -Destination $payload -Force
    }

    $old = ''
    $existed = [IO.File]::Exists($ini)
    if ($existed) { $old = [IO.File]::ReadAllText($ini, [Text.Encoding]::Unicode) }
    $updated = Update-TurzxComputerScripts $old $shell $action $Port $binding -Uninstall:$Uninstall -PinPort:$PinPort
    if ($updated -cne $old) {
        if (-not ('TurzxMachineGroupPolicy' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
[ComImport, Guid("EA502723-A23D-11D1-A7D3-0000F87571E3"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ILocalGroupPolicy {
    void New([MarshalAs(UnmanagedType.LPWStr)] string domain, [MarshalAs(UnmanagedType.LPWStr)] string name, uint flags);
    void OpenDSGPO([MarshalAs(UnmanagedType.LPWStr)] string path, uint flags);
    void OpenLocalMachineGPO(uint flags);
    void OpenRemoteMachineGPO([MarshalAs(UnmanagedType.LPWStr)] string name, uint flags);
    void Save([MarshalAs(UnmanagedType.Bool)] bool machine, [MarshalAs(UnmanagedType.Bool)] bool add, ref Guid extension, ref Guid editor);
}
public static class TurzxMachineGroupPolicy {
    public static void SaveScripts(bool add) {
        var policy = (ILocalGroupPolicy)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("EA502722-A23D-11D1-A7D3-0000F87571E3")));
        try {
            policy.OpenLocalMachineGPO(1); // Load existing registry policy before saving.
            var extension = new Guid("42B5FAAE-6536-11D2-AE5A-0000F87571E3");
            var editor = new Guid("40B6664F-4972-11D1-A7CA-0000F87571E3");
            policy.Save(true, add, ref extension, ref editor);
        }
        finally { Marshal.FinalReleaseComObject(policy); }
    }
}
"@
        }
        $powershellIni = Join-Path $scriptsDir 'psscripts.ini'
        $hasOtherScripts = (Test-Path -LiteralPath $powershellIni) -and
            (Select-String -LiteralPath $powershellIni -Pattern '^\s*\d+CmdLine\s*=' -Quiet)
        try {
            if ([string]::IsNullOrWhiteSpace($updated)) { [IO.File]::Delete($ini) }
            else { [IO.File]::WriteAllText($ini, $updated, [Text.Encoding]::Unicode) }
            [TurzxMachineGroupPolicy]::SaveScripts($hasOtherScripts -or $updated -match '(?im)^\s*\d+CmdLine\s*=')
        }
        catch {
            if ($existed) { [IO.File]::WriteAllText($ini, $old, [Text.Encoding]::Unicode) }
            else { [IO.File]::Delete($ini) }
            throw
        }
    }
    if (-not $Uninstall -or $updated -cne $old -or (Test-Path -LiteralPath $payload)) {
    }
    if (-not $Uninstall -or $updated -cne $old) {
        'N' | & (Join-Path $env:SystemRoot 'System32\gpupdate.exe') /Target:Computer /Wait:30
        if ($LASTEXITCODE -ne 0) { throw "Computer policy refresh failed: $LASTEXITCODE" }
    }
    if ($Uninstall -and (Test-Path -LiteralPath $payload)) {
        foreach ($asset in $assets + $controller + $rjcp + @('Boot.log', 'Shutdown.log')) {
            [IO.File]::Delete((Join-Path $payload $asset))
        }
        if (-not (Get-ChildItem -LiteralPath $payload -Force)) { [IO.Directory]::Delete($payload) }
    }
    Write-Host "TURZX computer policy hooks: $(if ($Uninstall) { 'removed' } else { 'installed (Startup, Shutdown)' })"
}
