param([switch]$loop)
$MetricsVersion = '2.7.0'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)

function Get-Disks {
    $volumes = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 'Fixed' -and $_.Size -gt 0 })
    $vols = @()
    $totalGB = 0.0
    $usedGB = 0.0
    foreach ($vol in $volumes) {
        $id = if ($vol.DriveLetter) { $vol.DriveLetter + ':' } else { $vol.UniqueId }
        $name = if ($vol.FileSystemLabel) { $vol.FileSystemLabel } else { 'Local Disk' }
        $mountPoint = if ($vol.DriveLetter) { $vol.DriveLetter + ':\' } else { '' }
        $tGB = 0.0
        $uGB = 0.0
        if ($vol.Size -gt 0) {
            $tGB = [math]::Round($vol.Size / 1GB, 2)
            $uGB = [math]::Round(($vol.Size - $vol.SizeRemaining) / 1GB, 2)
        }
        $totalGB += $tGB
        $usedGB += $uGB
        $vols += @{
            id = $id
            name = $name
            mountPoint = $mountPoint
            totalGB = $tGB
            usedGB = $uGB
            availableGB = [double]$vol.SizeRemaining / 1GB
            isCriticalMount = $mountPoint -eq 'C:\'
        }
    }
    
    $physical = @()
    $temperatures = @()
    $osDisks = @(Get-Disk -ErrorAction SilentlyContinue)
    foreach ($device in @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Sort-Object DeviceId)) {
        $temperature = $null
        try {
            $counter = $device | Get-StorageReliabilityCounter -ErrorAction Stop
            if ($counter.Temperature -gt 0 -and $counter.Temperature -lt 150) {
                $temperature = [double]$counter.Temperature
            }
        } catch {}
        $free = $null
        # DeviceId and disk number are different identifiers. Match stable IDs;
        # a Storage Spaces member must never inherit the virtual pool's free space.
        $matches = @($osDisks | Where-Object { $device.UniqueId -and $_.UniqueId -eq $device.UniqueId })
        if ($matches.Count -eq 1) {
            try {
                $mounted = @(Get-Partition -DiskNumber $matches[0].Number -ErrorAction Stop |
                    Get-Volume -ErrorAction Stop | Where-Object { $_.Size -gt 0 } |
                    Sort-Object UniqueId -Unique)
                if ($mounted.Count -gt 0) {
                    $free = [double](($mounted | Measure-Object SizeRemaining -Sum).Sum) / 1GB
                }
            } catch {}
        }
        $id = 'physical:' + $device.DeviceId
        $model = if ($device.FriendlyName) { [string]$device.FriendlyName } else { $id }
        $physical += @{
            id = $id; model = $model; volumes = @(); temperature = $temperature
            totalGB = [double]$device.Size / 1GB; availableGB = $free
        }
        if ($null -ne $temperature) {
            $temperatures += @{id=$id; model=$model; temperature=$temperature}
        }
    }

    return @{
        platform = 'win32'
        physicalDisks = $physical
        temperatures = $temperatures
        usagePercent = if ($totalGB -gt 0) { [math]::Round(($usedGB / $totalGB) * 100, 2) } else { 0.0 }
        totalGB = $totalGB
        usedGB = $usedGB
        disks = @(
            @{
                id = "win_disks"
                model = "Windows Disks"
                volumes = $vols
            }
        )
    }
}

function Get-CPUActivity {
    try {
        # CIM class/property names are stable on localized Windows installations.
        $cores = @(Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -ErrorAction Stop |
            Where-Object { $_.Name -match '^\d+,\d+$' } |
            Sort-Object @{Expression={ [int]($_.Name -split ',')[0] }}, @{Expression={ [int]($_.Name -split ',')[1] }})
        if ($cores.Count -gt 0) {
            $values = @($cores | ForEach-Object { [math]::Min(100, [math]::Max(0, [double]$_.PercentProcessorTime)) })
            return @{
                perCoreUsage = $values
                utilization = ($values | Measure-Object -Average).Average
                userUsage = ($cores | Measure-Object PercentUserTime -Average).Average
                systemUsage = ($cores | Measure-Object PercentPrivilegedTime -Average).Average
            }
        }
    } catch {}
    return $null
}

function ConvertTo-GpuNumber {
    param($Text)
    # nvidia-smi writes "[N/A]" for a figure a card does not report.
    $value = 0.0
    if ([double]::TryParse(([string]$Text).Trim(), [System.Globalization.NumberStyles]::Float,
            [System.Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
        return $value
    }
    return $null
}

function New-GpuDevice {
    param([string]$Name, $Load = $null, $Temperature = $null, $MemoryUsed = $null, $MemoryTotal = $null, $Power = $null)
    # One graphics card. Memory is in MiB, as nvidia-smi gives it.
    return @{
        index = 0
        modelName = $Name
        usagePercent = if ($null -ne $Load) { [math]::Round([math]::Min(100.0, [math]::Max(0.0, [double]$Load)), 2) } else { 0.0 }
        utilizationAvailable = ($null -ne $Load)
        temperature = if ($null -ne $Temperature) { [double]$Temperature } else { 0.0 }
        memoryUsed = if ($null -ne $MemoryUsed) { [math]::Round([double]$MemoryUsed, 2) } else { 0.0 }
        memoryTotal = if ($null -ne $MemoryTotal) { [math]::Round([double]$MemoryTotal, 2) } else { 0.0 }
        powerWatts = if ($null -ne $Power) { [double]$Power } else { $null }
    }
}

function Get-NvidiaGpus {
    # One line per card, in the driver's own order. The name comes last: it is
    # the one field that may hold a comma.
    $devices = @()
    try {
        $smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
        if ($smi) {
            $rows = @(& $smi.Source --query-gpu=index,utilization.gpu,temperature.gpu,memory.used,memory.total,power.draw,name --format=csv,noheader,nounits 2>$null)
            if ($LASTEXITCODE -eq 0) {
                foreach ($row in $rows) {
                    $parts = ([string]$row) -split ',\s*', 7
                    if ($parts.Count -lt 7 -or $parts[0].Trim() -notmatch '^\d+$') { continue }
                    $devices += New-GpuDevice -Name $parts[6].Trim() -Load (ConvertTo-GpuNumber $parts[1]) `
                        -Temperature (ConvertTo-GpuNumber $parts[2]) -MemoryUsed (ConvertTo-GpuNumber $parts[3]) `
                        -MemoryTotal (ConvertTo-GpuNumber $parts[4]) -Power (ConvertTo-GpuNumber $parts[5])
                }
            }
        }
    } catch {}
    return $devices
}

function Get-DirectXAdapters {
    # Windows keeps one entry per graphics adapter, with the id (LUID) its
    # performance counters name the adapter by. An adapter that is gone leaves
    # its entry behind, so the caller keeps only those the counters know.
    $adapters = @()
    try {
        foreach ($key in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\DirectX' -ErrorAction Stop)) {
            $entry = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $entry -or $null -eq $entry.AdapterLuid -or -not $entry.Description) { continue }
            $luid = [int64]$entry.AdapterLuid
            $adapters += [pscustomobject]@{
                Key = 'luid_0x{0:x8}_0x{1:x8}' -f (($luid -shr 32) -band [int64]4294967295), ($luid -band [int64]4294967295)
                Name = ([string]$entry.Description).Trim()
                VendorId = [int]$entry.VendorId
                DedicatedMiB = [double]$entry.DedicatedVideoMemory / 1MB
            }
        }
    } catch {}
    return $adapters
}

function Get-GpuCounters {
    # Windows' own GPU counters, the ones Task Manager shows. An instance is
    # named after its adapter: "pid_4_luid_0x00000000_0x0000c2f3_phys_0_eng_3_engtype_3D"
    # for the load of one engine, "luid_0x00000000_0x0000c2f3_phys_0" for memory.
    $paths = '\GPU Engine(*)\Utilization Percentage', '\GPU Adapter Memory(*)\Dedicated Usage'
    $samples = @()
    try {
        $samples = @(Get-Counter $paths -ErrorAction Stop | Select-Object -ExpandProperty CounterSamples)
    } catch {
        try {
            $samples = @(Get-Counter $paths[0] -ErrorAction Stop | Select-Object -ExpandProperty CounterSamples)
        } catch { $samples = @() }
    }
    if ($samples.Count -eq 0) { return $null }
    $engines = @{}
    $used = @{}
    $everything = 0.0
    foreach ($sample in $samples) {
        $instance = ([string]$sample.InstanceName).ToLowerInvariant()
        if ($instance -notmatch '(luid_0x[0-9a-f]+_0x[0-9a-f]+)') { continue }
        $adapter = $Matches[1]
        $value = [double]$sample.CookedValue
        if ($instance -match '_eng_(\d+)') {
            $engine = $adapter + ' ' + $Matches[1]
            $engines[$engine] = [double]$engines[$engine] + $value
            $everything += $value
        } else {
            $used[$adapter] = [double]$used[$adapter] + $value / 1MB
        }
    }
    # A card is as busy as its busiest engine (3D, video decode, compute...).
    $load = @{}
    foreach ($engine in @($engines.Keys)) {
        $adapter = ($engine -split ' ')[0]
        if (-not $load.ContainsKey($adapter) -or $engines[$engine] -gt $load[$adapter]) {
            $load[$adapter] = $engines[$engine]
        }
    }
    return @{ Load = $load; Used = $used; Everything = [math]::Min(100.0, $everything) }
}

function Get-WindowsGpus {
    param($Counters, [bool]$SkipNvidia)
    # Every hardware adapter Windows is counting for right now, whoever made it.
    $devices = @()
    if ($null -eq $Counters) { return $devices }
    $seen = @{}
    foreach ($adapter in @(Get-DirectXAdapters | Sort-Object Key)) {
        if ($adapter.VendorId -eq 0x1414) { continue }                  # Microsoft's software renderer
        if ($SkipNvidia -and $adapter.VendorId -eq 0x10DE) { continue } # nvidia-smi has said more about these
        if ($seen.ContainsKey($adapter.Key)) { continue }
        $hasLoad = $Counters.Load.ContainsKey($adapter.Key)
        if (-not $hasLoad -and -not $Counters.Used.ContainsKey($adapter.Key)) { continue }
        $seen[$adapter.Key] = $true
        $load = $null
        if ($hasLoad) { $load = $Counters.Load[$adapter.Key] }
        $devices += New-GpuDevice -Name $adapter.Name -Load $load -MemoryUsed $Counters.Used[$adapter.Key] `
            -MemoryTotal $adapter.DedicatedMiB
    }
    return $devices
}

function Get-VideoControllerGpus {
    param([bool]$SkipNvidia, [bool]$OnlyUndriven)
    # The cards in the machine's slots as Windows' device list names them, with
    # no figures: for a card that neither the counters nor a maker's tool know.
    $devices = @()
    try {
        foreach ($controller in @(Get-CimInstance Win32_VideoController -ErrorAction Stop)) {
            $id = [string]$controller.PNPDeviceID
            if ($id -notlike 'PCI\*' -or -not $controller.Name) { continue }
            # A server's management controller has a display chip of its own
            # (ASPEED, Matrox): a screen for the remote console, not a card.
            if ($id -like '*VEN_1A03*' -or $id -like '*VEN_102B*') { continue }
            # A card without its maker's driver runs on Windows' basic one
            # (display.inf). The NVIDIA tool does not list such a card, and the
            # counters have it under the software renderer.
            $undriven = ($controller.InfFilename -eq 'display.inf') -or ($controller.Name -like 'Microsoft Basic*')
            if ($OnlyUndriven -and -not $undriven) { continue }
            if ($SkipNvidia -and -not $undriven -and $id -like '*VEN_10DE*') { continue }
            $devices += New-GpuDevice -Name ([string]$controller.Name)
        }
    } catch {}
    return $devices
}

function Get-GpuSummary {
    param($Devices)
    # The machine's one GPU figure, made of all its cards: the average load of
    # the cards that report one, the hottest card, memory and power added up.
    # `devices` keeps each card's own figures for the app to list.
    $cards = @($Devices | Where-Object { $null -ne $_ })
    $gpu = @{
        usagePercent = 0.0; modelName = ''; utilizationAvailable = $false; cores = 0
        temperature = 0.0; memoryUsed = 0.0; memoryTotal = 0.0; powerWatts = $null
        devices = $cards
    }
    if ($cards.Count -eq 0) { return $gpu }
    $names = @()
    $counts = @{}
    $loads = @()
    $watts = @()
    $index = 0
    foreach ($card in $cards) {
        $card.index = $index
        $index++
        $name = [string]$card.modelName
        if (-not $counts.ContainsKey($name)) { $names += $name; $counts[$name] = 0 }
        $counts[$name]++
        if ($card.utilizationAvailable) { $loads += [double]$card.usagePercent }
        if ($null -ne $card.powerWatts) { $watts += [double]$card.powerWatts }
        if ($card.temperature -gt $gpu.temperature) { $gpu.temperature = [double]$card.temperature }
        $gpu.memoryUsed += [double]$card.memoryUsed
        $gpu.memoryTotal += [double]$card.memoryTotal
    }
    # "2 x Card A + Card B", in the order the cards are numbered.
    $gpu.modelName = @($names | ForEach-Object {
        if ($counts[$_] -gt 1) { '{0} {1} {2}' -f $counts[$_], [char]0x00D7, $_ } else { $_ }
    }) -join ' + '
    if ($loads.Count -gt 0) {
        $gpu.usagePercent = [math]::Round(($loads | Measure-Object -Average).Average, 2)
        $gpu.utilizationAvailable = $true
    }
    if ($watts.Count -gt 0) { $gpu.powerWatts = [math]::Round(($watts | Measure-Object -Sum).Sum, 2) }
    return $gpu
}

function Get-Gpus {
    $devices = @(Get-NvidiaGpus)
    $nvidia = $devices.Count -gt 0
    $counters = Get-GpuCounters
    $others = @(Get-WindowsGpus -Counters $counters -SkipNvidia $nvidia)
    # The device list names a card the same way or not quite, so it is asked
    # for everything only where the counters knew no card, and otherwise just
    # for cards that have no driver of their own.
    $devices += $others
    $named = @(Get-VideoControllerGpus -SkipNvidia $nvidia -OnlyUndriven ($others.Count -gt 0))
    if ($devices.Count -gt 0 -or $named.Count -gt 1) { $devices += $named }
    if ($devices.Count -eq 0) {
        # No cards to tell apart (a virtual machine, a remote display, a lone
        # adapter on the basic driver): the first display adapter by name,
        # under everything Windows counts.
        $name = ''
        try {
            $first = Get-CimInstance Win32_VideoController | Select-Object -First 1
            if ($null -ne $first) { $name = [string]$first.Name }
        } catch {}
        $load = $null
        if ($null -ne $counters) { $load = $counters.Everything }
        if ($name) {
            $devices += New-GpuDevice -Name $name -Load $load
        } elseif ($null -ne $load) {
            $gpu = Get-GpuSummary @()
            $gpu.usagePercent = [math]::Round($load, 2)
            $gpu.utilizationAvailable = $true
            return $gpu
        }
    }
    return Get-GpuSummary $devices
}

function Get-Metrics {
    $processors = Get-CimInstance Win32_Processor
    $cpuLoad = ($processors | Measure-Object -Property LoadPercentage -Average).Average
    $coreCount = ($processors | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
    if ($null -eq $cpuLoad) { $cpuLoad = 0 }
    $activity = Get-CPUActivity
    if ($null -ne $activity) { $cpuLoad = $activity.utilization }
    
    $mem = Get-CimInstance Win32_OperatingSystem | Select-Object FreePhysicalMemory, TotalVisibleMemorySize,LastBootUpTime
    $memTotal = 0.0
    $memUsed = 0.0
    if ($mem.TotalVisibleMemorySize -gt 0) {
        $memTotal = [math]::Round($mem.TotalVisibleMemorySize / 1MB, 2)
        $memUsed = [math]::Round(($mem.TotalVisibleMemorySize - $mem.FreePhysicalMemory) / 1MB, 2)
    }
    
    $gpu = Get-Gpus
    $gpuPowerWatts = $gpu.powerWatts

    $batteryPowerWatts = $null
    try {
        $batt = Get-CimInstance -Namespace root\WMI -ClassName BatteryStatus -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($batt -and $batt.Discharging -and $batt.DischargeRate -gt 0) {
            $batteryPowerWatts = [math]::Round([double]$batt.DischargeRate / 1000.0, 2)
        }
    } catch {}

    $totalWatts = $null
    $powerSource = "none"
    if ($null -ne $batteryPowerWatts) {
        $totalWatts = $batteryPowerWatts
        $powerSource = "battery"
    } elseif ($null -ne $gpuPowerWatts) {
        $totalWatts = $gpuPowerWatts
        $powerSource = "nvml"
    }

    $networkCounters = @{}
    try {
        foreach ($adapter in (Get-NetAdapter -Physical | Where-Object Status -eq 'Up')) {
            $stats = $adapter | Get-NetAdapterStatistics
            $networkCounters[$adapter.InterfaceGuid.ToString()] = @{
                received = [double]$stats.ReceivedBytes; sent = [double]$stats.SentBytes
            }
        }
    } catch {}

    $data = @{
        cpu = @{
            temperature = 0.0
            powerWatts = $null
            utilization = [math]::Round($cpuLoad, 2)
            perCoreUsage = @(if ($activity) { $activity.perCoreUsage })
            systemUsage = if ($activity) { [double]$activity.systemUsage } else { 0.0 }
            userUsage = if ($activity) { [double]$activity.userUsage } else { 0.0 }
            idleUsage = [math]::Round(100.0 - $cpuLoad, 2)
            efficiencyCoreUsage = 0.0
            performanceCoreUsage = 0.0
            uptime = ('{0} days, {1} hours' -f ((Get-Date)-$mem.LastBootUpTime).Days, ((Get-Date)-$mem.LastBootUpTime).Hours)
            coreCount = [int]$coreCount
            freqAllCores = 0
            freqEfficiency = 0
            freqPerformance = 0
            history = @()
            topProcesses = @()
            loadAverage1m = 0.0
            loadAverage5m = 0.0
            loadAverage15m = 0.0
        }
        memory = @{
            usagePercent = if ($memTotal -gt 0) { [math]::Round(($memUsed / $memTotal) * 100, 2) } else { 0.0 }
            total = $memTotal
            used = $memUsed
            app = $memUsed
            wired = 0.0
            compressed = 0.0
            free = if ($memTotal -gt 0) { [math]::Round($memTotal - $memUsed, 2) } else { 0.0 }
            swap = 0.0
        }
        disk = Get-Disks
        gpu = $gpu
        power = @{
            totalWatts = $totalWatts
            cpuWatts = $null
            gpuWatts = $gpuPowerWatts
            source = $powerSource
        }
        networkCounters = $networkCounters
    }
    
    return $data | ConvertTo-Json -Depth 10 -Compress
}

do {
    $out = Get-Metrics
    [Console]::WriteLine($out)
    [Console]::Out.Flush()
    if ($loop) {
        Start-Sleep -Seconds 2
    }
} while ($loop)
