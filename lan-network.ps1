#Requires -Version 7.2
Set-StrictMode -Version Latest

function Select-LanAdapter {
    param([object[]]$Adapters, [object[]]$Routes, [object[]]$Addresses, [string]$Address)
    $candidates = @()
    foreach ($nic in $Adapters) {
        if (-not $nic.HardwareInterface -or $nic.Virtual -or [string]$nic.Status -ne 'Up') { continue }
        $gateways = @($Routes | Where-Object {
            $_.InterfaceIndex -eq $nic.InterfaceIndex -and $_.DestinationPrefix -eq '0.0.0.0/0' -and
            $_.NextHop -ne '0.0.0.0' -and [string]$_.State -notin @('Dead','2')
        } | Select-Object -ExpandProperty NextHop -Unique)
        if ($gateways.Count -ne 1) { continue }
        foreach ($unicast in $Addresses) {
            if ($unicast.InterfaceIndex -ne $nic.InterfaceIndex -or $unicast.SkipAsSource -or
                [string]$unicast.AddressState -notin @('Preferred','4') -or
                ($Address -and $unicast.IPAddress -ne $Address)) { continue }
            $ip = $null
            if (-not [Net.IPAddress]::TryParse($unicast.IPAddress,[ref]$ip) -or
                $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { continue }
            $bytes = $ip.GetAddressBytes()
            if (-not ($bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
                ($bytes[0] -eq 192 -and $bytes[1] -eq 168))) { continue }
            $prefix = [int]$unicast.PrefixLength
            if ($prefix -lt 1 -or $prefix -gt 32) { continue }
            $mask = @(for ($i = 0; $i -lt 4; $i++) {
                $bits = [math]::Max(0,[math]::Min(8,$prefix - $i*8))
                if ($bits -eq 0) { 0 } else { 256 - [math]::Pow(2,8-$bits) }
            })
            $network = @(for ($i = 0; $i -lt 4; $i++) { $bytes[$i] -band [int]$mask[$i] })
            $candidates += @{
                address = $ip.ToString(); subnet = "$($network -join '.')/$prefix"
                subnet_mask = $mask -join '.'; interface_index = $nic.InterfaceIndex
                interface_alias = $nic.Name; interface_id = [string]$nic.InterfaceGuid
                gateway = $gateways[0]
            }
        }
    }
    if ($candidates.Count -eq 0) {
        throw 'No eligible active physical default-route RFC1918 IPv4 LAN address. Check Wi-Fi/Ethernet connectivity; virtual/WSL/Docker/VPN and link-local addresses are excluded. No configuration changed.'
    }
    if ($candidates.Count -ne 1) {
        throw 'Ambiguous LAN: multiple eligible physical/default-route IPv4 addresses. Select the intended adapter with Access.ps1 -LanAddress; no address was chosen automatically.'
    }
    return $candidates[0]
}

function Get-LanAdapter {
    param([string]$Address)
    $candidate = Select-LanAdapter @(Get-NetAdapter -Physical -ErrorAction Stop) `
        @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop) `
        @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop) $Address
    $profiles = @(Get-NetConnectionProfile -InterfaceIndex $candidate.interface_index -ErrorAction Stop)
    if ($profiles.Count -ne 1) { throw 'LAN network profile is absent or ambiguous. Review Windows network settings; no configuration changed.' }
    $identity = "$($candidate.interface_id)|$($candidate.gateway)|$($profiles[0].Name)"
    $candidate.network_key = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
    return $candidate
}

function Compare-LanStartup {
    param([string]$BindAddress, [string]$IdentityAddress, $Previous, $Current)
    $reasons = @()
    if ($BindAddress -ne $Current.address -and $BindAddress -ne '127.0.0.1') { $reasons += 'DHCP/LAN bind address changed' }
    if ($IdentityAddress -ne $Current.address) { $reasons += 'HTTPS identity/client URL differs from current LAN address' }
    if ($Previous -and ($Previous.network_key -ne $Current.network_key -or
        $Previous.subnet -ne $Current.subnet -or $Previous.interface_id -ne $Current.interface_id)) {
        $reasons += 'network/adapter/subnet changed'
    }
    return @($reasons)
}

function Warn-LanStartup {
    [CmdletBinding()]
    param([string]$Root)
    $lan = Join-Path $Root '.state\lan'
    $envPath = Join-Path $lan 'lan.env'
    if (-not (Test-Path -LiteralPath $envPath)) { return }
    try {
        $values = @{}
        foreach ($line in Get-Content -LiteralPath $envPath) {
            if ($line -match '^(LAN_BIND_ADDRESS|LAN_BIND_PORT)=(.*)$') { $values[$Matches[1]] = $Matches[2] }
        }
        $current = Get-LanAdapter
        $configPath = Join-Path $lan 'lan.json'
        $identityAddress = if (Test-Path -LiteralPath $configPath) {
            (Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json).address
        } else { $null }
        $previousPath = Join-Path $lan 'network-observation.json'
        $previous = if (Test-Path -LiteralPath $previousPath) {
            Get-Content -Raw -LiteralPath $previousPath | ConvertFrom-Json
        } else { $null }
        $reasons = @(Compare-LanStartup $values['LAN_BIND_ADDRESS'] $identityAddress $previous $current)
        if ($reasons.Count) {
            Write-Warning ("LAN startup mismatch: " + ($reasons -join '; ') +
                ". Current candidate $($current.address). Review Access.ps1 -Stage Inspect and deliberately migrate LAN configuration. " +
                'Do not just start the proxy: Compose recreation, certificate IP SAN, client URL/CORS and scoped firewall may need approved updates. Nothing was rewritten.')
        }
    } catch {
        Write-Warning ("LAN startup check could not establish one safe address: " + $_.Exception.Message +
            ' Review Access.ps1 -Stage Inspect before enabling LAN; local model startup is unchanged.')
    }
}
