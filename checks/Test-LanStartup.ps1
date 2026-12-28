#Requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lan-network.ps1')
$cases = 0
function Assert($Value) { if (-not $Value) { throw 'LAN assertion failed' } }
function Reject([scriptblock]$Body,[string]$Pattern) {
    try { & $Body | Out-Null } catch { if ($_.Exception.Message -notmatch $Pattern) { throw }; return }
    throw 'Unsafe LAN selection accepted'
}
$nic = [pscustomobject]@{InterfaceIndex=3;HardwareInterface=$true;Virtual=$false;Status='Up';Name='arbitrary physical name';InterfaceGuid='physical-guid'}
$route = [pscustomobject]@{InterfaceIndex=3;DestinationPrefix='0.0.0.0/0';NextHop='10.2.3.1';State='Alive'}
$ip = [pscustomobject]@{InterfaceIndex=3;IPAddress='10.2.3.8';PrefixLength=24;AddressState='Preferred';SkipAsSource=$false}
$current = Select-LanAdapter @($nic) @($route) @($ip)
Assert ($current.address -eq '10.2.3.8' -and $current.subnet -eq '10.2.3.0/24' -and $current.subnet_mask -eq '255.255.255.0');$cases++
Reject { Select-LanAdapter @($nic) @() @($ip) } 'No eligible';$cases++
$virtual = [pscustomobject]@{InterfaceIndex=4;HardwareInterface=$false;Virtual=$true;Status='Up';Name='not name filtered';InterfaceGuid='virtual'}
$virtualRoute = [pscustomobject]@{InterfaceIndex=4;DestinationPrefix='0.0.0.0/0';NextHop='172.20.0.1';State='Alive'}
$virtualIp = [pscustomobject]@{InterfaceIndex=4;IPAddress='172.20.0.2';PrefixLength=16;AddressState='Preferred';SkipAsSource=$false}
Assert ((Select-LanAdapter @($nic,$virtual) @($route,$virtualRoute) @($ip,$virtualIp)).address -eq $ip.IPAddress);$cases++
$nic2 = [pscustomobject]@{InterfaceIndex=5;HardwareInterface=$true;Virtual=$false;Status='Up';Name='another physical';InterfaceGuid='other'}
$route2 = [pscustomobject]@{InterfaceIndex=5;DestinationPrefix='0.0.0.0/0';NextHop='192.168.2.1';State='Alive'}
$ip2 = [pscustomobject]@{InterfaceIndex=5;IPAddress='192.168.2.8';PrefixLength=24;AddressState='Preferred';SkipAsSource=$false}
Reject { Select-LanAdapter @($nic,$nic2) @($route,$route2) @($ip,$ip2) } 'Ambiguous';$cases++
Assert ((Select-LanAdapter @($nic,$nic2) @($route,$route2) @($ip,$ip2) '192.168.2.8').address -eq '192.168.2.8');$cases++
foreach ($address in @('127.0.0.1','169.254.1.1','8.8.8.8')) {
    $bad = [pscustomobject]@{InterfaceIndex=3;IPAddress=$address;PrefixLength=24;AddressState='Preferred';SkipAsSource=$false}
    Reject { Select-LanAdapter @($nic) @($route) @($bad) } 'No eligible';$cases++
}
$current.network_key = 'network-a'
$previous = @{network_key='network-a';subnet=$current.subnet;interface_id=$current.interface_id}
Assert (@(Compare-LanStartup $current.address $current.address $previous $current).Count -eq 0);$cases++
Assert ((@(Compare-LanStartup '10.2.3.9' $current.address $previous $current) -join '|') -match 'DHCP');$cases++
$changed = @{network_key='network-b';subnet=$current.subnet;interface_id=$current.interface_id}
Assert ((@(Compare-LanStartup $current.address $current.address $changed $current) -join '|') -match 'network');$cases++
Assert ((@(Compare-LanStartup $current.address '192.168.100.8' $previous $current) -join '|') -match 'identity');$cases++
$scratch = Join-Path $root ('checks\lan-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path (Join-Path $scratch '.state\lan') -Force
try {
    $envPath = Join-Path $scratch '.state\lan\lan.env'
    'LAN_BIND_ADDRESS=10.2.3.8' | Set-Content $envPath
    '{"address":"10.2.3.8"}' | Set-Content (Join-Path $scratch '.state\lan\lan.json')
    $hash = (Get-FileHash $envPath).Hash
    function Get-LanAdapter { throw 'Ambiguous LAN fixture' }
    $warnings = @()
    Warn-LanStartup $scratch -WarningVariable warnings -WarningAction SilentlyContinue
    Assert ($warnings.Count -eq 1 -and $warnings[0].ToString() -match 'Ambiguous');$cases++
    Assert ((Get-FileHash $envPath).Hash -eq $hash);$cases++
    function Get-LanAdapter { return $current }
    $warnings = @()
    Warn-LanStartup $scratch -WarningVariable warnings -WarningAction SilentlyContinue
    Assert ($warnings.Count -eq 0);$cases++
    'LAN_BIND_ADDRESS=10.2.3.9' | Set-Content $envPath
    $warnings = @()
    Warn-LanStartup $scratch -WarningVariable warnings -WarningAction SilentlyContinue
    Assert ($warnings.Count -eq 1 -and $warnings[0].ToString() -match 'DHCP');$cases++
    foreach ($name in @('Access.ps1','Setup.ps1','Qwen4.ps1','lan-network.ps1')) {
        $tokens=$null;$errors=$null
        $null=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root $name),[ref]$tokens,[ref]$errors)
        Assert ($errors.Count -eq 0)
    }
    [pscustomobject]@{result='pass';cases=$cases;scope='isolated mocked LAN discovery/warnings; no network changes or services'} | ConvertTo-Json
} finally {
    foreach ($file in Get-ChildItem (Join-Path $scratch '.state\lan') -File) { Remove-Item -LiteralPath $file.FullName }
    Remove-Item -LiteralPath (Join-Path $scratch '.state\lan')
    Remove-Item -LiteralPath (Join-Path $scratch '.state')
    Remove-Item -LiteralPath $scratch
}
