# Run with powershell.exe or pwsh. Only OS boundaries are fixtures.
$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot '../app/MultiSessionAIManager/Resources/msam-metrics.ps1'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $source), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($function in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
function Assert-Equal($actual, $expected, $label) {
    if ($actual -ne $expected) { throw "$label : expected $expected, got $actual" }
}
$script:failSensors = $false
function Get-PhysicalDisk {
    @([pscustomobject]@{DeviceId='0'; UniqueId='drive-a'; FriendlyName='SSD A'; Size=200GB},
      [pscustomobject]@{DeviceId='1'; UniqueId='pool-member'; FriendlyName='SSD B'; Size=300GB})
}
function Get-Disk {
    [pscustomobject]@{Number=4; UniqueId='drive-a'} # DeviceId is NOT a disk number.
}
function Get-Partition { param($DiskNumber) if ($DiskNumber -eq 4) { [pscustomobject]@{DiskNumber=4} } }
function Get-Volume {
    [CmdletBinding()] param([Parameter(ValueFromPipeline=$true)]$Partition)
    process {
        [pscustomobject]@{DriveType='Fixed'; DriveLetter='C'; FileSystemLabel='System'; Size=100GB; SizeRemaining=18GB; UniqueId='vol-c'}
        if (!$Partition) {
            [pscustomobject]@{DriveType='Fixed'; DriveLetter='D'; FileSystemLabel='Pool'; Size=200GB; SizeRemaining=80GB; UniqueId='vol-d'}
        }
    }
}
function Get-StorageReliabilityCounter {
    [CmdletBinding()] param([Parameter(ValueFromPipeline=$true)]$Disk)
    process { if ($script:failSensors) { throw 'Access denied' }; [pscustomobject]@{Temperature=42} }
}
$result = Get-Disks
Assert-Equal $result.physicalDisks.Count 2 'physical inventory'
Assert-Equal $result.physicalDisks[0].totalGB 200 'hardware size'
Assert-Equal $result.physicalDisks[0].availableGB 18 'matched volume free'
Assert-Equal $result.physicalDisks[0].temperature 42 'sensor'
Assert-Equal $result.physicalDisks[1].availableGB $null 'pool free is not allocated to a member'
Assert-Equal $result.disks[0].volumes.Count 2 'logical volumes'
Assert-Equal $result.disks[0].volumes[0].isCriticalMount $true 'system mount'
Assert-Equal $result.disks[0].volumes[1].isCriticalMount $false 'data mount'
$script:failSensors = $true
$result = Get-Disks
Assert-Equal $result.physicalDisks.Count 2 'sensor failure retains inventory'
Assert-Equal $result.physicalDisks[0].temperature $null 'missing temperature is not zero'
function Get-CimInstance {
    [CmdletBinding()] param($ClassName)
    @([pscustomobject]@{Name='0,10'; PercentProcessorTime=90; PercentUserTime=80; PercentPrivilegedTime=10},
      [pscustomobject]@{Name='_Total'; PercentProcessorTime=99},
      [pscustomobject]@{Name='0,2'; PercentProcessorTime=10; PercentUserTime=8; PercentPrivilegedTime=2})
}
$cpu = Get-CPUActivity
Assert-Equal ($cpu.perCoreUsage -join ',') '10,90' 'numeric processor order'
Assert-Equal $cpu.utilization 50 'total CPU capacity'
function Get-CimInstance {
    [CmdletBinding()] param($ClassName)
    switch ($ClassName) {
        'Win32_Processor' { [pscustomobject]@{LoadPercentage=25; NumberOfLogicalProcessors=1} }
        'Win32_OperatingSystem' {
            [pscustomobject]@{FreePhysicalMemory=4MB; TotalVisibleMemorySize=8MB; LastBootUpTime=(Get-Date).AddDays(-1)}
        }
        'Win32_PerfFormattedData_Counters_ProcessorInformation' {
            [pscustomobject]@{Name='0,0'; PercentProcessorTime=25; PercentUserTime=20; PercentPrivilegedTime=5}
        }
        'Win32_VideoController' { [pscustomobject]@{Name='Fixture GPU'} }
    }
}
function Get-NetAdapter { param([switch]$Physical) @() }
function Get-Counter { [CmdletBinding()] param($Counter) throw 'GPU counters unavailable in fixture' }
function Get-Command { [CmdletBinding()] param($Name) $null }
$payload = Get-Metrics | ConvertFrom-Json
if ($payload.cpu.perCoreUsage -isnot [array]) { throw 'Single-core payload must serialize perCoreUsage as a JSON array' }
Assert-Equal $payload.cpu.perCoreUsage.Count 1 'single-core count'
Assert-Equal $payload.cpu.perCoreUsage[0] 25 'single-core load'
# No card that can be told apart: the display adapter by name, as before.
Assert-Equal $payload.gpu.modelName 'Fixture GPU' 'a lone display adapter keeps its name'
Assert-Equal $payload.gpu.utilizationAvailable $false 'no counters, no load'
Assert-Equal @($payload.gpu.devices).Count 1 'a lone display adapter is a list of one'

# --- Graphics cards ---------------------------------------------------------
# A host with two cards showed one: the first line nvidia-smi printed was taken
# for the whole machine, under the power of all of them.
$realDirectXAdapters = ${function:Get-DirectXAdapters}
$script:smiRows = $null          # $null: no NVIDIA tool on the machine
$script:smiExit = 0
$script:counterSamples = $null   # $null: Windows gives no GPU counters
$script:adapters = @()
$script:controllers = @()
function Invoke-FixtureSmi { $global:LASTEXITCODE = $script:smiExit; $script:smiRows }
function Get-Command {
    [CmdletBinding()] param($Name)
    if ($null -ne $script:smiRows) { [pscustomobject]@{Source='Invoke-FixtureSmi'} }
}
function Get-Counter {
    [CmdletBinding()] param($Counter)
    if ($null -eq $script:counterSamples) { throw 'GPU counters unavailable in fixture' }
    [pscustomobject]@{CounterSamples=$script:counterSamples}
}
function Get-DirectXAdapters { $script:adapters }
function Get-CimInstance {
    [CmdletBinding()] param($ClassName)
    switch ($ClassName) {
        'Win32_Processor' { [pscustomobject]@{LoadPercentage=25; NumberOfLogicalProcessors=1} }
        'Win32_OperatingSystem' {
            [pscustomobject]@{FreePhysicalMemory=4MB; TotalVisibleMemorySize=8MB; LastBootUpTime=(Get-Date).AddDays(-1)}
        }
        'Win32_PerfFormattedData_Counters_ProcessorInformation' {
            [pscustomobject]@{Name='0,0'; PercentProcessorTime=25; PercentUserTime=20; PercentPrivilegedTime=5}
        }
        'Win32_VideoController' { $script:controllers }
    }
}
function New-Sample($instance, $value) { [pscustomobject]@{InstanceName=$instance; CookedValue=$value} }
function New-Adapter([int]$low, $name, [int]$vendor, [double]$bytes) {
    [pscustomobject]@{Key=('luid_0x00000000_0x{0:x8}' -f $low); Name=$name; VendorId=$vendor; DedicatedMiB=$bytes / 1MB}
}
$times = [char]0x00D7
$card = 'NVIDIA GeForce RTX 5060 Ti'

# Two cards of one maker: both are listed, each with its own figures.
$script:smiRows = @("0, 10, 38, 1024, 16311, 7.50, $card", "1, 90, 71, 12288, 16311, 151.25, $card")
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 2 'both cards'
Assert-Equal $gpu.devices[0].index 0 'first card number'
Assert-Equal $gpu.devices[1].index 1 'second card number'
Assert-Equal $gpu.devices[0].usagePercent 10 'first card load'
Assert-Equal $gpu.devices[1].usagePercent 90 'second card load'
Assert-Equal $gpu.devices[1].temperature 71 'second card temperature'
Assert-Equal $gpu.devices[1].memoryUsed 12288 'second card memory'
Assert-Equal $gpu.devices[0].powerWatts 7.5 'first card power'
Assert-Equal $gpu.devices[1].powerWatts 151.25 'second card power'
Assert-Equal $gpu.modelName "2 $times $card" 'two cards of a kind are named once'
Assert-Equal $gpu.usagePercent 50 'the machine shows the average load'
Assert-Equal $gpu.temperature 71 'the machine shows the hottest card'
Assert-Equal $gpu.memoryUsed 13312 'memory in use is added up'
Assert-Equal $gpu.memoryTotal 32622 'memory is added up'
Assert-Equal $gpu.powerWatts 158.75 'power is added up'
$json = Get-Metrics
$payload = $json | ConvertFrom-Json
Assert-Equal $payload.gpu.devices.Count 2 'both cards reach the app'
Assert-Equal $payload.gpu.devices[1].modelName $card 'second card name reaches the app'
Assert-Equal $payload.power.gpuWatts 158.75 'GPU power is the sum'
Assert-Equal $payload.power.totalWatts 158.75 'total power still follows the cards'

# One card is itself, and still a list in the JSON.
$script:smiRows = @("0, 45, 62, 8192, 16384, 120.5, $card")
$json = Get-Metrics
if ($json -notmatch '"devices":\[\{') { throw "One card must serialize as a JSON array: $json" }
$payload = $json | ConvertFrom-Json
Assert-Equal $payload.gpu.modelName $card 'one card keeps its plain name'
Assert-Equal $payload.gpu.usagePercent 45 'one card load'
Assert-Equal $payload.gpu.powerWatts 120.5 'one card power'

# A card that reports nothing, and a line that is no card.
$script:smiRows = @("0, 80, 60, 100, 16311, 90, $card", 'Unable to determine the device handle for GPU1',
                    '2, [N/A], [N/A], [N/A], [N/A], [N/A], NVIDIA Tesla K80')
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 2 'a line that is no card is left out'
Assert-Equal $gpu.devices[1].utilizationAvailable $false 'a silent card has no load'
Assert-Equal $gpu.devices[1].powerWatts $null 'a silent card has no power figure'
Assert-Equal $gpu.usagePercent 80 'a silent card does not lower the average'
Assert-Equal $gpu.powerWatts 90 'power of the cards that report it'

# A second card of another maker is read from Windows' own counters. The
# NVIDIA card is not listed twice, nor the software renderer, nor a card that
# was taken out and left its entry behind.
$script:smiRows = @("0, 10, 38, 1024, 16311, 7.50, $card")
$script:adapters = @(
    (New-Adapter 0xc2f3 $card 0x10DE 16GB),
    (New-Adapter 0xd001 'Intel(R) UHD Graphics 770' 0x8086 128MB),
    (New-Adapter 0xbeef 'Microsoft Basic Render Driver' 0x1414 0),
    (New-Adapter 0x9999 'AMD Radeon RX 580' 0x1002 8GB))
$script:counterSamples = @(
    (New-Sample 'pid_4_luid_0x00000000_0x0000C2F3_phys_0_eng_0_engtype_3D' 40),
    (New-Sample 'pid_4_luid_0x00000000_0x0000D001_phys_0_eng_0_engtype_3D' 12),
    (New-Sample 'pid_9_luid_0x00000000_0x0000D001_phys_0_eng_0_engtype_3D' 8),
    (New-Sample 'pid_9_luid_0x00000000_0x0000D001_phys_0_eng_1_engtype_VideoDecode' 5),
    (New-Sample 'pid_9_luid_0x00000000_0x0000BEEF_phys_0_eng_0_engtype_3D' 77),
    (New-Sample 'luid_0x00000000_0x0000D001_phys_0' 64MB),
    (New-Sample 'luid_0x00000000_0x0000C2F3_phys_0' 1GB))
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 2 'the NVIDIA card and the other maker''s card'
Assert-Equal $gpu.devices[1].modelName 'Intel(R) UHD Graphics 770' 'the other card by its own name'
Assert-Equal $gpu.devices[1].usagePercent 20 'a card is as busy as its busiest engine, all programs together'
Assert-Equal $gpu.devices[1].utilizationAvailable $true 'the other card has a load'
Assert-Equal $gpu.devices[1].memoryUsed 64 'the other card memory in use'
Assert-Equal $gpu.devices[1].memoryTotal 128 'the other card memory'
Assert-Equal $gpu.devices[1].powerWatts $null 'Windows has no power figure for a card'
Assert-Equal $gpu.devices[0].usagePercent 10 'the NVIDIA card keeps the figures of its own tool'
Assert-Equal $gpu.modelName "$card + Intel(R) UHD Graphics 770" 'different cards are named one by one'
Assert-Equal $gpu.usagePercent 15 'average over both makers'
Assert-Equal $gpu.powerWatts 7.5 'power of the card that reports it'

# Without the NVIDIA tool every card comes from Windows, in a steady order.
$script:smiRows = $null
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 2 'both live hardware adapters'
Assert-Equal $gpu.devices[0].modelName $card 'the NVIDIA card through Windows'
Assert-Equal $gpu.devices[0].usagePercent 40 'its load through Windows'
Assert-Equal $gpu.devices[0].memoryUsed 1024 'its memory through Windows'
Assert-Equal $gpu.devices[0].memoryTotal 16384 'its size through Windows'
Assert-Equal $gpu.devices[1].modelName 'Intel(R) UHD Graphics 770' 'then the other card'

# Without the counters a second card is still named.
$script:smiRows = @("0, 10, 38, 1024, 16311, 7.50, $card")
$script:counterSamples = $null
$script:controllers = @(
    [pscustomobject]@{Name=$card; PNPDeviceID='PCI\VEN_10DE&DEV_2D04&SUBSYS_00000000&REV_A1\4&0&0&0008'},
    [pscustomobject]@{Name='AMD Radeon RX 580'; PNPDeviceID='PCI\VEN_1002&DEV_67DF&SUBSYS_00000000&REV_E7\4&0&0&0010'},
    [pscustomobject]@{Name='Microsoft Remote Display Adapter'; PNPDeviceID='SWD\REMOTEDISPLAYENUM\RDPIDD_INDIRECTDISPLAY&SESSIONID_0002'})
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 2 'the NVIDIA card once, the other card by name, no remote display'
Assert-Equal $gpu.devices[1].modelName 'AMD Radeon RX 580' 'the card Windows only names'
Assert-Equal $gpu.devices[1].utilizationAvailable $false 'a card that is only named has no load'
Assert-Equal $gpu.usagePercent 10 'the average is of the cards with a load'

# A card without its maker's driver is known to no tool and no counter:
# Windows' device list still names it, also when the card is an NVIDIA one.
$script:controllers = @(
    [pscustomobject]@{Name=$card; PNPDeviceID='PCI\VEN_10DE&DEV_2D04&SUBSYS_00000000&REV_A1\4&0&0&0008'; InfFilename='oem12.inf'},
    [pscustomobject]@{Name='Microsoft Basic Display Adapter'; PNPDeviceID='PCI\VEN_10DE&DEV_1B81&SUBSYS_00000000&REV_A1\4&0&0&0010'; InfFilename='display.inf'})
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 2 'a card on the basic driver is listed next to the NVIDIA card'
Assert-Equal $gpu.devices[1].modelName 'Microsoft Basic Display Adapter' 'named as Windows names it'
Assert-Equal $gpu.devices[1].utilizationAvailable $false 'a card without a driver has no load'
# ... and next to a card that the counters know, without naming that one twice.
$script:adapters = @((New-Adapter 0xd001 'Intel(R) UHD Graphics 770' 0x8086 128MB))
$script:counterSamples = @((New-Sample 'pid_4_luid_0x00000000_0x0000d001_phys_0_eng_0_engtype_3D' 12))
$script:controllers += [pscustomobject]@{Name='Intel(R) UHD Graphics 770'; PNPDeviceID='PCI\VEN_8086&DEV_A780&SUBSYS_00000000&REV_04\3&0&0&10'; InfFilename='oem7.inf'}
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 3 'the NVIDIA card, the card from the counters, the card without a driver'
Assert-Equal (@($gpu.devices | ForEach-Object { $_.modelName }) -join ' | ') "$card | Intel(R) UHD Graphics 770 | Microsoft Basic Display Adapter" 'each card once'
# A localized Windows names the basic driver differently; its file is the same.
$script:controllers[1].Name = 'Microsoft-Basisanzeigeadapter'
Assert-Equal (Get-Gpus).devices[2].modelName 'Microsoft-Basisanzeigeadapter' 'the basic driver is known by its file'
$script:counterSamples = $null
$script:controllers = @(
    [pscustomobject]@{Name=$card; PNPDeviceID='PCI\VEN_10DE&DEV_2D04&SUBSYS_00000000&REV_A1\4&0&0&0008'},
    [pscustomobject]@{Name='AMD Radeon RX 580'; PNPDeviceID='PCI\VEN_1002&DEV_67DF&SUBSYS_00000000&REV_E7\4&0&0&0010'},
    [pscustomobject]@{Name='Microsoft Remote Display Adapter'; PNPDeviceID='SWD\REMOTEDISPLAYENUM\RDPIDD_INDIRECTDISPLAY&SESSIONID_0002'})

# The NVIDIA tool is there but fails: its cards are named by Windows.
$script:smiExit = 9
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 2 'both cards by name when the tool fails'
Assert-Equal $gpu.devices[0].modelName $card 'the NVIDIA card by name'
Assert-Equal $gpu.utilizationAvailable $false 'no load without tool and counters'
$script:smiExit = 0

# A virtual machine: one display adapter, under everything Windows counts.
$script:smiRows = $null
$script:adapters = @((New-Adapter 0xbeef 'Microsoft Basic Render Driver' 0x1414 0))
$script:counterSamples = @((New-Sample 'pid_9_luid_0x00000000_0x0000beef_phys_0_eng_0_engtype_3D' 77),
                           (New-Sample 'pid_7_luid_0x00000000_0x0000beef_phys_0_eng_1_engtype_3D' 60))
$script:controllers = @([pscustomobject]@{Name='Microsoft Hyper-V Video'; PNPDeviceID='VMBUS\{DA0A7802}\{5620E0C7}'})
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 1 'a virtual machine has its one display adapter'
Assert-Equal $gpu.modelName 'Microsoft Hyper-V Video' 'named as Windows names it'
Assert-Equal $gpu.usagePercent 100 'everything counted, never above 100'

# A lone adapter on the basic driver is still one adapter under everything
# Windows counts, as it always was: there are no cards to tell apart.
$script:controllers = @([pscustomobject]@{Name='Microsoft Basic Display Adapter'; PNPDeviceID='PCI\VEN_1234&DEV_1111&SUBSYS_00000000&REV_02\3&0&0&10'; InfFilename='display.inf'})
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 1 'a lone adapter is one adapter'
Assert-Equal $gpu.utilizationAvailable $true 'a lone adapter keeps the load Windows counts'
Assert-Equal $gpu.usagePercent 100 'the load of everything Windows counts'

# A server: the management controller's display chip is not a graphics card.
$script:smiRows = @("0, 10, 38, 1024, 16311, 7.50, $card")
$script:controllers = @(
    [pscustomobject]@{Name=$card; PNPDeviceID='PCI\VEN_10DE&DEV_2D04&SUBSYS_00000000&REV_A1\4&0&0&0008'; InfFilename='oem12.inf'},
    [pscustomobject]@{Name='Microsoft Basic Display Adapter'; PNPDeviceID='PCI\VEN_1A03&DEV_2000&SUBSYS_00000000&REV_41\5&0&0&0000'; InfFilename='display.inf'})
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 1 'a management controller adds no card'
Assert-Equal $gpu.modelName $card 'the one real card keeps its plain name'
$script:smiRows = $null

# No display adapter at all.
$script:controllers = @()
$script:counterSamples = $null
$gpu = Get-Gpus
Assert-Equal $gpu.devices.Count 0 'no adapter, no card'
Assert-Equal $gpu.modelName '' 'no adapter, no name'
if ((Get-Metrics) -notmatch '"devices":\[\]') { throw 'No card must serialize as an empty JSON array' }

# The stand-in for the NVIDIA tool set an exit code; it is not this script's.
$global:LASTEXITCODE = 0
Write-Output 'Windows metrics fixtures passed (inventory, pooled storage, sensors, logical cores, graphics cards).'

# --- This machine -----------------------------------------------------------
# The fixtures above cannot show that the registry's adapter ids are written
# the way the counters write them. On Windows, ask the machine itself.
if ($env:OS -eq 'Windows_NT') {
    foreach ($stub in 'Get-Counter', 'Get-CimInstance', 'Get-Command', 'Get-NetAdapter', 'Get-PhysicalDisk',
                      'Get-Disk', 'Get-Partition', 'Get-Volume', 'Get-StorageReliabilityCounter') {
        Remove-Item "function:$stub"
    }
    Set-Item function:Get-DirectXAdapters $realDirectXAdapters
    $adapters = @(Get-DirectXAdapters)
    $counters = Get-GpuCounters
    Write-Output ("This machine: {0} adapter entries ({1}); counters: {2}" -f $adapters.Count,
        (@($adapters | ForEach-Object { $_.Name + ' ' + $_.Key }) -join ', '),
        $(if ($null -eq $counters) { 'none' } else { 'load for ' + (@($counters.Load.Keys) -join ', ') + '; memory for ' + (@($counters.Used.Keys) -join ', ') }))
    if ($null -ne $counters -and $adapters.Count -gt 0) {
        $known = @($adapters | Where-Object { $counters.Load.ContainsKey($_.Key) -or $counters.Used.ContainsKey($_.Key) })
        if ($known.Count -eq 0) { throw 'No adapter entry carries an id that the counters use' }
        Write-Output ("Counters and registry agree on: " + (@($known | ForEach-Object { $_.Name }) -join ', '))
    } elseif ($env:GITHUB_ACTIONS -eq 'true') {
        throw 'The test machine is known to have GPU counters and adapter entries; neither was read'
    }
    $real = Get-Metrics | ConvertFrom-Json
    if ($null -eq $real.gpu -or $null -eq $real.gpu.modelName) { throw 'A real reading has no GPU section' }
    Write-Output ("A real reading: GPU '{0}', load {1} (available: {2}), {3} card(s)" -f $real.gpu.modelName,
        $real.gpu.usagePercent, $real.gpu.utilizationAvailable, @($real.gpu.devices).Count)
}
