#Requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$WarningPreference='SilentlyContinue'
$root=Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'wsl-setup.ps1')
$architecturePolicy=(Get-Command Get-WslArchitecture).ScriptBlock
$receiver=${function:Receive-WslInstaller}
$nativeCommand=${function:Invoke-DockerCommand}
$memoryAssessment=${function:Get-WslMemoryAssessment}
$scratch=Join-Path $PSScriptRoot ('wsl-test-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $scratch
$passed=[Collections.Generic.List[string]]::new()
$allCommands=[Collections.Generic.List[object]]::new()
function Check([string]$Name,[scriptblock]$Body) {
    try { & $Body; $passed.Add($Name) } catch { throw "WSL case '$Name': $($_.Exception.Message)" }
}
function Equal($Actual,$Expected) { if ($Actual -cne $Expected) { throw "WSL assertion failed: $Actual != $Expected" } }
function Reject([scriptblock]$Body,[string]$Pattern) {
    try { & $Body | Out-Null } catch { if ($_.Exception.Message -notmatch $Pattern) { throw }; return }
    throw 'Expected WSL failure missing.'
}
function Reset {
    $script:administrator=$true
    $script:build='28000'
    $script:memoryKiB=64MB
    $script:firmware=$true
    $script:slat=$true
    $script:hypervisor=$false
    $script:boot=[datetime]'2026-01-01T00:00:00Z'
    $script:features=@{'Microsoft-Windows-Subsystem-Linux'='Enabled';VirtualMachinePlatform='Enabled'}
    $script:version='3.0.5.0'
    $script:versionExit=0
    $script:versionTimeout=$false
    $script:versionMalformed=$false
    $script:versionText=$null
    $script:default=2
    $script:defaultExit=0
    $script:enableExit=0
    $script:failSecond=$false
    $script:statusExit=0
    $script:installerExit=0
    $script:installerOld=$false
    $script:signatureMode='valid'
    $script:signatureCalls=0
    $script:hashCalls=0
    $script:hashMismatch=$false
    $script:hashChanged=$false
    $script:installations=0
    $script:commands=[Collections.Generic.List[object]]::new()
    $script:state=Join-Path $scratch ([guid]::NewGuid().ToString('N'))
    $null=New-Item -ItemType Directory -Path $script:state
}
function Test-WslAdministrator { $script:administrator }
function Get-WslArchitecture([string]$Architecture='Arm64',[bool]$Windows=$true) {
    & $architecturePolicy $Architecture $Windows
}
function Get-WslExecutable { 'WSL-MOCK-NO-EXECUTION' }
function Get-WslDefaultVersion { $script:default }
function Get-WslMemoryAssessment([long]$WindowsBytes,[string]$Path) {
    if (-not $Path) { $Path=Join-Path $script:state '.wslconfig' }
    & $memoryAssessment $WindowsBytes $Path
}
function Get-CimInstance([string]$ClassName,[string]$Filter) {
    switch($ClassName) {
        'Win32_OperatingSystem' { [pscustomobject]@{BuildNumber=$script:build;ProductType=1;LastBootUpTime=$script:boot;TotalVisibleMemorySize=$script:memoryKiB} }
        'Win32_Processor' { [pscustomobject]@{VirtualizationFirmwareEnabled=$script:firmware;SecondLevelAddressTranslationExtensions=$script:slat} }
        'Win32_ComputerSystem' { [pscustomobject]@{HypervisorPresent=$script:hypervisor} }
        'Win32_OptionalFeature' {
            $name=[regex]::Match($Filter,"Name='([^']+)'").Groups[1].Value
            [pscustomobject]@{InstallState=$(if($script:features[$name] -eq 'Enabled'){1}else{2})}
        }
        default {throw 'Unexpected live host query'}
    }
}
function New-DockerPrivateDirectory([string]$Path) { $null=New-Item -ItemType Directory -Path $Path }
function Receive-WslInstaller([uri]$Url,[string]$Path) {
    Equal $Url.AbsoluteUri (Get-WslInstaller arm64).url
    'SYNTHETIC-MSI-NEVER-EXECUTED' | Set-Content -LiteralPath $Path
}
function Get-AuthenticodeSignature {
    $script:signatureCalls++
    [pscustomobject]@{Status=$(if($script:signatureMode -eq 'unsigned' -or
        ($script:signatureMode -eq 'changed' -and $script:signatureCalls -gt 1)){'NotSigned'}else{'Valid'});
        SignerCertificate=[pscustomobject]@{Subject=$(if($script:signatureMode -eq 'impostor'){
            'CN=Microsoft Corporation, O=Microsoft Corporation impostor'}else{'CN=Microsoft Corporation, O=Microsoft Corporation, C=US'})}}
}
function Get-FileHash {
    $script:hashCalls++
    [pscustomobject]@{Hash=$(if($script:hashMismatch -or ($script:hashChanged -and $script:hashCalls -gt 1)){
        '0'*64}else{(Get-WslInstaller arm64).sha256})}
}
function Invoke-DockerCommand([string]$File,[string[]]$Arguments,[int]$TimeoutSeconds=15) {
    $script:commands.Add([pscustomobject]@{file=$File;arguments=$Arguments;timeout=$TimeoutSeconds})
    $allCommands.Add([pscustomobject]@{file=$File;arguments=$Arguments;timeout=$TimeoutSeconds})
    $exitCode=0;$output='';$timedOut=$false
    if($File -eq 'WSL-MOCK-NO-EXECUTION'){
        switch($Arguments[0]){
            '--version' {
                $exitCode=$script:versionExit;$timedOut=$script:versionTimeout
                $output=if($script:versionText){$script:versionText}elseif($script:versionMalformed){'invalid metadata'}else{"WSL version: $($script:version)`nKernel version: 6.6.0"}
            }
            '--set-default-version' {
                Equal $Arguments[1] '2';$exitCode=$script:defaultExit
                if($exitCode -eq 0){$script:default=2}
            }
            '--status' { $exitCode=$script:statusExit }
            default {throw 'Distro/service/unknown operation forbidden'}
        }
    } elseif($File.EndsWith('dism.exe')){
        $name=[regex]::Match(($Arguments -join ' '),'/FeatureName:([^ ]+)').Groups[1].Value
        if($Arguments -contains '/Get-FeatureInfo'){$output="State : $($script:features[$name])"}
        elseif($Arguments -contains '/Enable-Feature'){
            Equal ($Arguments -contains '/NoRestart') $true
            $exitCode=$script:enableExit
            if($script:failSecond -and $name -eq 'VirtualMachinePlatform'){$exitCode=1}
            if($exitCode -eq 0){$script:features[$name]='Enabled'}
            elseif($exitCode -eq 3010){$script:features[$name]='Enable Pending'}
        }else{throw 'Unexpected DISM operation'}
    } elseif($File.EndsWith('msiexec.exe')){
        Equal ($Arguments -contains '/norestart') $true
        Equal ($Arguments -contains 'REBOOT=ReallySuppress') $true
        $script:installations++;$exitCode=$script:installerExit
        if($exitCode -eq 0 -and -not $script:installerOld){$script:version='3.0.5.0';$script:versionExit=0}
    }else{throw 'Live process execution forbidden'}
    [pscustomobject]@{ExitCode=$exitCode;Output=$output;TimedOut=$timedOut}
}
try {
    Reset
    Check 'native architecture policy rejects unsupported platform' {
        Equal (Get-WslArchitecture 'Arm64' $true) 'arm64'
        Equal (Get-WslArchitecture 'X64' $true) 'x64'
        Reject {Get-WslArchitecture 'X86' $true} 'ARM64 or x64'
        Reject {Get-WslArchitecture 'Arm64' $false} 'Windows 11'
    }
    Reset
    Check 'unsupported Windows or insufficient usable RAM stops before mutations' {
        $script:build='19045'
        Reject {Install-WslPrerequisites $script:state} 'Windows 11'
        $script:build='28000';$script:memoryKiB=7MB
        Reject {Install-WslPrerequisites $script:state} '8 GiB'
        Equal $script:commands.Count 0
    }
    Reset
    Check 'ready inspection/apply preserves install and default' {
        Equal (Get-WslSnapshot $script:state).compatible $true
        Equal (Install-WslPrerequisites $script:state).ready $true
        Equal $script:installations 0
        Equal @($script:commands|Where-Object {$_.arguments -contains '/Enable-Feature' -or $_.arguments -contains '--set-default-version'}).Count 0
    }
    Check 'official HTTPS URL policy rejects before network' {
        foreach($url in @('http://github.com/microsoft/WSL/releases/download/3.0.5/wsl.3.0.5.0.arm64.msi',
            'https://unapproved.invalid/wsl.msi','https://github.com/unapproved/WSL/releases/download/3.0.5/wsl.3.0.5.0.arm64.msi')){
            Reject { & $receiver ([uri]$url) (Join-Path $script:state 'never.msi') } 'official pinned HTTPS'
        }
        Equal (Test-Path (Join-Path $script:state 'never.msi')) $false
    }
    Check 'shared process helper decodes a bounded UTF16 test child, not real WSL' {
        $exe=Join-Path $script:state 'wsl.exe'
        Copy-Item -LiteralPath (Join-Path $env:windir 'System32\cmd.exe') -Destination $exe
        $result=& $nativeCommand $exe @('/u','/c','echo WSL version: 3.0.5.0') 5
        Equal $result.ExitCode 0
        Equal $result.Output.Trim() 'WSL version: 3.0.5.0'
    }
    Check 'localized/NUL-interleaved version accepted without localized label dependency' {
        $script:versionText="Versi$([char]0xF3)n de WSL: 3.0.5.0"
        Equal (Get-WslVersion).ToString() '3.0.5.0'
        $script:versionText=('WSL version: 3.0.5.0'.ToCharArray() | ForEach-Object {[string]$_+"`0"}) -join ''
        Equal (Get-WslVersion).ToString() '3.0.5.0'
    }
    Reset
    Check 'disabled features enabled once with no reboot or distro operation' {
        $script:features['Microsoft-Windows-Subsystem-Linux']='Disabled';$script:features.VirtualMachinePlatform='Disabled'
        Equal (Install-WslPrerequisites $script:state).ready $true
        Equal @($script:commands|Where-Object {$_.arguments -contains '/Enable-Feature'}).Count 2
        Equal (Install-WslPrerequisites $script:state).ready $true
        Equal @($script:commands|Where-Object {$_.arguments -contains '/Enable-Feature'}).Count 2
    }
    Reset
    Check 'firmware off diagnosis before mutations' {
        $script:firmware=$false
        Reject {Install-WslPrerequisites $script:state} 'firmware|Firmware'
        Equal $script:commands.Count 0
    }
    Reset
    Check 'unknown firmware/SLAT explicit; active hypervisor still metadata only' {
        $script:firmware=$null;$script:slat=$null
        Reject {Get-WslHost} 'off or unknown'
        $script:hypervisor=$true
        Equal ((Get-WslHost).virtualization -match 'runtime still') $true
    }
    Reset
    Check 'nonadmin apply rejects before changes; inspect allowed' {
        $script:administrator=$false
        Reject {Install-WslPrerequisites $script:state} 'administrator'
        Equal $script:commands.Count 0
        Equal (Get-WslSnapshot $script:state).compatible $true
    }
    Reset
    Check 'feature restart tracked until actual new boot; rerun does not install' {
        $script:features.VirtualMachinePlatform='Disabled';$script:enableExit=3010
        Equal (Install-WslPrerequisites $script:state).restart_required $true
        $script:features.VirtualMachinePlatform='Enabled'
        Equal (Install-WslPrerequisites $script:state).restart_required $true
        Equal $script:installations 0
        $script:boot=$script:boot.AddDays(1)
        Equal (Test-WslPrerequisites $script:state).ready $true
    }
    Reset
    Check 'pending unrelated servicing state never overwritten' {
        $script:features.VirtualMachinePlatform='Disable Pending'
        Equal (Install-WslPrerequisites $script:state).restart_required $true
        Equal @($script:commands|Where-Object {$_.arguments -contains '/Enable-Feature'}).Count 0
    }
    Reset
    Check 'feature failure has no ready receipt' {
        $script:features.VirtualMachinePlatform='Disabled';$script:enableExit=5
        Reject {Install-WslPrerequisites $script:state} 'failed/timed out'
        Equal (Test-Path (Join-Path $script:state 'wsl-prerequisites.json')) $false
    }
    Reset
    Check 'partial feature failure cannot erase prior restart requirement' {
        $script:features['Microsoft-Windows-Subsystem-Linux']='Disabled'
        $script:features.VirtualMachinePlatform='Disabled'
        $script:enableExit=3010;$script:failSecond=$true
        Reject {Install-WslPrerequisites $script:state} 'DISM enablement failed'
        Equal (Get-Content -Raw (Join-Path $script:state 'wsl-prerequisites.json')|ConvertFrom-Json).restart_required $true
        $script:features['Microsoft-Windows-Subsystem-Linux']='Enabled'
        $script:features.VirtualMachinePlatform='Enabled'
        Equal (Install-WslPrerequisites $script:state).restart_required $true
        Equal $script:installations 0
    }
    Reset
    Check 'legacy runtime installs only signed hash-pinned MSI, then verifies' {
        $script:version='1.0.0';$script:default=1
        Equal (Install-WslPrerequisites $script:state).ready $true
        Equal $script:installations 1
        Equal $script:signatureCalls 2
        Equal $script:hashCalls 2
        Equal $script:default 2
        Equal @(Get-ChildItem $script:state -Directory -Filter 'wsl-temp-*').Count 0
    }
    foreach($mode in @('unsigned','impostor','changed')){
        Reset;$script:version='1.0.0';$script:signatureMode=$mode
        Check "invalid signer $mode never executes" {
            Reject {Install-WslPrerequisites $script:state} 'Authenticode'
            Equal $script:installations 0
        }
    }
    foreach($changed in @($false,$true)){
        Reset;$script:version='1.0.0';$script:hashMismatch=-not $changed;$script:hashChanged=$changed
        Check "public hash/recheck failure changed=$changed" {
            Reject {Install-WslPrerequisites $script:state} 'SHA256'
            Equal $script:installations 0
        }
    }
    foreach($exit in @(1602,-1)){
        Reset;$script:version='1.0.0';$script:installerExit=$exit
        Check "MSI failure/timeout $exit explicit" {
            Reject {Install-WslPrerequisites $script:state} 'installation failed/timed out'
            Equal (Test-Path (Join-Path $script:state 'wsl-prerequisites.json')) $false
        }
    }
    Reset
    Check 'MSI restart does not set default or claim ready' {
        $script:version='1.0.0';$script:installerExit=3010;$script:default=1
        Equal (Install-WslPrerequisites $script:state).restart_required $true
        Equal $script:default 1
    }
    Reset
    Check 'post-install version mismatch fails' {
        $script:version='1.0.0';$script:installerOld=$true
        Reject {Install-WslPrerequisites $script:state} 'did not meet minimum'
    }
    Reset
    Check 'version command unavailable is explicit and bootstraps only on apply' {
        $script:versionExit=1
        Equal (Get-WslSnapshot $script:state).compatible $false
        Equal $script:installations 0
        Equal (Install-WslPrerequisites $script:state).ready $true
    }
    Reset
    Check 'version timeout/malformed records never silently install' {
        $script:versionTimeout=$true
        Reject {Install-WslPrerequisites $script:state} '15s'
        $script:versionTimeout=$false;$script:versionMalformed=$true
        Reject {Install-WslPrerequisites $script:state} 'unrecognized version'
        Equal $script:installations 0
    }
    Reset
    Check 'status failure no success record' {
        $script:statusExit=-1
        Reject {Test-WslPrerequisites $script:state} 'status failed/timed out'
        Equal (Test-Path (Join-Path $script:state 'wsl-prerequisites.json')) $false
    }
    Reset
    Check 'system-only elevation defers per-user default to original caller' {
        $script:default=1
        Equal (Install-WslPrerequisites $script:state -SystemOnly).scope 'system-only'
        Equal $script:default 1
        $script:administrator=$false
        Equal (Complete-WslUserPrerequisites $script:state).ready $true
        Equal $script:default 2
    }
    Reset
    Check 'user-default failure preserves prior selection' {
        $script:default=1;$script:defaultExit=-1
        Reject {Complete-WslUserPrerequisites $script:state} 'default-version change failed/timed out'
        Equal $script:default 1
    }
    Reset
    Check 'feature timeout fails explicitly and future compatible versions retained' {
        $script:features.VirtualMachinePlatform='Disabled';$script:enableExit=-1
        Reject {Install-WslPrerequisites $script:state} 'failed/timed out'
        $script:features.VirtualMachinePlatform='Enabled';$script:enableExit=0;$script:version='4.0.0.0'
        Equal (Install-WslPrerequisites $script:state).ready $true
        Equal $script:installations 0
    }
    Reset
    Check 'memory assessment preserves existing global config and unrelated settings' {
        $path=Join-Path $script:state '.wslconfig'
        $content="[wsl2]`nmemory=16GB`nprocessors=6`n[experimental]`nsparseVhd=true"
        $content|Set-Content -LiteralPath $path
        $before=Get-Content -Raw -LiteralPath $path
        $memory=Get-WslMemoryAssessment 64GB $path
        Equal $memory.configured_limit_bytes 16GB
        Equal (@($memory.notes|Where-Object {$_ -match 'below Qwen4'}).Count -gt 0) $true
        Equal (Get-Content -Raw -LiteralPath $path) $before
        '[wsl2]','memory=invalid'|Set-Content -LiteralPath $path
        Equal (Get-WslMemoryAssessment 64GB $path).estimated_ceiling_bytes $null
        "[wsl2] # preserved comment`nmemory=16GB`n"|Set-Content -LiteralPath $path
        Equal (Get-WslMemoryAssessment 64GB $path).estimated_ceiling_bytes 16GB
        "[wsl2]`nmemory=100GB`n"|Set-Content -LiteralPath $path
        Equal ((Get-WslMemoryAssessment 64GB $path).notes -join ' ' -match 'exceeds Windows usable memory') $true
    }
    $operator=Join-Path $scratch 'operator'
    $null=New-Item -ItemType Directory -Path $operator
    foreach($file in @('WSL.ps1','wsl-setup.ps1','docker-setup.ps1','Setup.ps1','webui-build.ps1')){
        Copy-Item -LiteralPath (Join-Path $root $file) -Destination (Join-Path $operator $file)
    }
    $shim=@'
function Test-WslAdministrator { $false }
function Get-WslSnapshot { param($State)
    [pscustomobject]@{scope='fixture-inspect';memory=[pscustomobject]@{notes=@()}}
}
function Complete-WslUserPrerequisites { param($State)
    'original-caller-completed'|Set-Content -LiteralPath (Join-Path $PSScriptRoot 'completed')
    [pscustomobject]@{ready=$true;restart_required=$false}
}
function Start-Process { param($FilePath,$Verb,[switch]$PassThru,$ArgumentList)
    if($Verb -ne 'RunAs'){throw 'Unexpected elevation'}
    $ArgumentList|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $PSScriptRoot 'elevation.json')
    $exitCode=[int](Get-Content -LiteralPath (Join-Path $PSScriptRoot 'exit-code'))
    $process=[pscustomobject]@{ExitCode=$exitCode}
    $process|Add-Member ScriptMethod WaitForExit {
        param($Timeout)
        if($Timeout -ne 3600000){throw 'Unbounded elevation wait'}
        $this.ExitCode -ne 999
    }
    $process|Add-Member ScriptMethod Refresh {}
    $process|Add-Member ScriptMethod Dispose {}
    $process
}
'@
    Add-Content -LiteralPath (Join-Path $operator 'wsl-setup.ps1') -Value $shim
    $wrapper=Join-Path $operator 'WSL.ps1'
    '0'|Set-Content -LiteralPath (Join-Path $operator 'exit-code')
    Check 'actual Inspect entrypoint and Setup alias reach read-only snapshot' {
        Equal (@(& $wrapper -Stage Inspect)[0].scope) 'fixture-inspect'
        Equal (@(& (Join-Path $operator 'Setup.ps1') -Stage InspectWSL)[0].scope) 'fixture-inspect'
        Equal (Test-Path (Join-Path $operator 'elevation.json')) $false
    }
    Check 'actual nonadmin Apply does not silently succeed or elevate' {
        Reject {& $wrapper -Stage Apply} 'administrator'
        Equal (Test-Path (Join-Path $operator 'elevation.json')) $false
    }
    Check 'actual explicit elevation runs system-only child then caller completion' {
        & $wrapper -Stage Apply -Elevate|Out-Null
        $args=Get-Content -Raw (Join-Path $operator 'elevation.json')|ConvertFrom-Json
        Equal ($args -contains '-SystemOnly') $true
        Equal (Get-Content (Join-Path $operator 'completed')) 'original-caller-completed'
    }
    Check 'actual elevation restart/failure never completes caller user config' {
        Remove-Item -LiteralPath (Join-Path $operator 'completed')
        '3010'|Set-Content -LiteralPath (Join-Path $operator 'exit-code')
        & $wrapper -Stage Apply -Elevate|Out-Null
        Equal $LASTEXITCODE 3010
        Equal (Test-Path (Join-Path $operator 'completed')) $false
        '1602'|Set-Content -LiteralPath (Join-Path $operator 'exit-code')
        Reject {& $wrapper -Stage Apply -Elevate} 'Elevated Apply failed'
        Equal (Test-Path (Join-Path $operator 'completed')) $false
        '999'|Set-Content -LiteralPath (Join-Path $operator 'exit-code')
        Reject {& $wrapper -Stage Apply -Elevate} 'exceeded one hour'
        Equal (Test-Path (Join-Path $operator 'completed')) $false
    }
    Check 'all native operations bounded and no distro/Docker/host reset commands' {
        Equal ($allCommands.Count -gt 0) $true
        foreach($command in $allCommands){
            Equal ($command.timeout -gt 0 -and $command.timeout -le 600) $true
            Equal (@($command.arguments|Where-Object {$_ -in @('--set-version','--unregister','--shutdown','--terminate','--install')}).Count) 0
        }
    }
    [pscustomobject]@{result='pass';cases=$passed.Count;names=@($passed);
        scope='isolated mocks plus bounded UTF16 echo child; no real features/elevation/installers/WSL/Docker/host changes'}|ConvertTo-Json -Depth 4
} finally {
    foreach($file in Get-ChildItem -LiteralPath $scratch -Recurse -File -Force){Remove-Item -LiteralPath $file.FullName}
    foreach($dir in Get-ChildItem -LiteralPath $scratch -Recurse -Directory -Force|Sort-Object {$_.FullName.Length} -Descending){Remove-Item -LiteralPath $dir.FullName}
    Remove-Item -LiteralPath $scratch
}
