<#
.SYNOPSIS
  Start/stop/snapshot helper for the TelcoLab VMs.

.DESCRIPTION
  Enforces boot order and RAM budget. Host has 16 GB total.
  Profiles keep simultaneous RAM <= ~8 GB:
    DCsOnly     : EDGE01 + DC01 + DC02              (~6 GB)  - daily driver
    Full        : all four                          (~12.5 GB) - close heavy apps
    ClientTest  : EDGE01 + DC01 + WIN-CL01          (~10 GB) - DC02 stays off
    FailoverTest: EDGE01 + DC01 + DC02 + WIN-CL01   (~12.5 GB) - DR-2 drill;
                  DC01 must be running first so it can be powered off mid-drill
    Infra       : EDGE01 only                       (~2 GB)

  -VMs overrides the profile set for any action (no need for -Profile Custom).
  NEVER touches VMs outside the lab list (kali-linux etc. untouched).

  Honors -WhatIf via SupportsShouldProcess: all VM-changing actions are
  wrapped in $PSCmdlet.ShouldProcess(...).

.EXAMPLE
  .\lab_control.ps1 -Action Start -Profile DCsOnly -Headless
  .\lab_control.ps1 -Action Start -Profile DCsOnly -WhatIf
  .\lab_control.ps1 -Action Snapshot -Name gate2-dc01-promoted -VMs DC01
  .\lab_control.ps1 -Action Stop -VMs DC02
  .\lab_control.ps1 -Action Stop -VMs DC01 -HardPowerOff   # outage drill only
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidateSet('Start','Stop','Savestate','Status','Snapshot','DeleteSnapshot')]
    [string]$Action,
    [ValidateSet('DCsOnly','Full','ClientTest','FailoverTest','Infra','Custom')][string]$Profile = 'DCsOnly',
    [string[]]$VMs = @(),
    [string]$Name = '',
    [switch]$Headless,
    [switch]$Force,
    [switch]$HardPowerOff
)

$VBoxManage = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
if (-not (Test-Path $VBoxManage)) { $VBoxManage = (Get-Command VBoxManage).Source }

$LabVMs    = @('EDGE01','DC01','DC02','WIN-CL01')
$BootOrder = @('EDGE01','DC01','DC02','WIN-CL01')

$Sets = @{
    DCsOnly      = @('EDGE01','DC01','DC02')
    Full         = @('EDGE01','DC01','DC02','WIN-CL01')
    ClientTest   = @('EDGE01','DC01','WIN-CL01')
    FailoverTest = @('EDGE01','DC01','DC02','WIN-CL01')
    Infra        = @('EDGE01')
    Custom       = $VMs
}
# -VMs wins over the profile whenever it is supplied.
$targets = if ($VMs.Count -gt 0) { $VMs } else { $Sets[$Profile] }
$targets = $targets | Where-Object { $LabVMs -contains $_ }
if ($targets.Count -eq 0) { throw 'No valid lab VMs selected.' }

if ($Profile -eq 'FailoverTest' -and -not $VMs -and $Action -eq 'Start') {
    # DR-2 needs DC01 running so the drill can power it off mid-test.
    $st = (& $VBoxManage showvminfo DC01 --machinereadable 2>$null |
           Select-String '^VMState=').ToString()
    if ($st -notmatch 'VMState="?running') {
        Write-Warning 'FailoverTest expects DC01 running during the drill - it will be powered off on purpose.'
    }
}

function VBox([string[]]$a) {
    & $VBoxManage @a
    if ($LASTEXITCODE -ne 0) { throw "VBoxManage failed ($LASTEXITCODE): $($a -join ' ')" }
}

function Get-VMState($v) {
    $line = (& $VBoxManage showvminfo $v --machinereadable 2>$null |
             Select-String '^VMState=').ToString()
    if ($line -match 'VMState="?([^"\r\n]+)') { return $Matches[1] }
    return $null
}

switch ($Action) {
    'Status' {
        foreach ($v in $LabVMs) {
            $state = Get-VMState $v
            if ($null -eq $state) { Write-Host "$v : NOT PROVISIONED"; continue }
            Write-Host ("{0,-10} {1}" -f $v, $state)
        }
    }
    'Start' {
        # preflight: warn if host free RAM < guests + 2 GB
        $os = Get-CimInstance Win32_OperatingSystem
        $freeGB = [math]::Round($os.FreePhysicalMemory/1MB,1)
        $needMB = 0
        foreach ($v in $targets) {
            $m = (& $VBoxManage showvminfo $v --machinereadable 2>$null |
                  Select-String '^memory=').ToString() -replace 'memory=',''
            $needMB += [int]$m
        }
        $needGB = [math]::Round($needMB/1024,1)
        Write-Host "Host free RAM: ${freeGB} GB | guests need ~${needGB} GB"
        if ($freeGB -lt ($needGB + 2) -and -not $Force) {
            throw "Not enough free RAM (${freeGB} GB free, need ~$($needGB+2) GB). Close apps or use -Force."
        }
        foreach ($v in ($BootOrder | Where-Object { $targets -contains $_ })) {
            $type = if ($Headless) {'--type','headless'} else {'--type','gui'}
            if ($PSCmdlet.ShouldProcess($v, 'start')) {
                Write-Host ">> starting $v"
                VBox (@('startvm',$v) + $type)
            }
        }
    }
    'Stop' {
        foreach ($v in $targets) {
            $what = if ($HardPowerOff) { 'poweroff (hard) - outage drill only' } else { 'acpipowerbutton' }
            if ($PSCmdlet.ShouldProcess($v, $what)) {
                Write-Host ">> $what $v"
                if ($HardPowerOff) {
                    VBox @('controlvm',$v,'poweroff')
                } else {
                    VBox @('controlvm',$v,'acpipowerbutton')
                }
            }
        }
    }
    'Savestate' {
        foreach ($v in $targets) {
            # savestate writes ~RAM-size .sav next to the .vbox - find the real
            # config dir instead of assuming C:
            $cfg = (& $VBoxManage showvminfo $v --machinereadable 2>$null |
                    Select-String '^CfgFile=').ToString() -replace 'CfgFile="?|"\r?\n?$',''
            $drive = if ($cfg -match '^([A-Za-z]):') { $Matches[1].ToUpper() + ':' } else { 'C:' }
            $disk = (Get-PSDrive $drive).Free
            $vmMem = [int]((& $VBoxManage showvminfo $v --machinereadable |
                        Select-String '^memory=') -replace 'memory=','')
            $needBytes = ($vmMem + 3072) * 1MB
            if ($disk -lt $needBytes -and -not $Force) {
                throw "$v savestate needs ~$(($needBytes)/1GB) GB free on $drive (have $([math]::Round($disk/1GB,1)) GB). Use -Force to override."
            }
            if ($PSCmdlet.ShouldProcess($v, 'savestate')) {
                Write-Host ">> savestate $v"
                VBox @('controlvm',$v,'savestate')
            }
        }
    }
    'Snapshot' {
        if (-not $Name) { throw '-Name required for Snapshot' }
        foreach ($v in $targets) {
            if ($PSCmdlet.ShouldProcess($v, "snapshot take $Name")) {
                Write-Host ">> snapshot $v : $Name"
                VBox @('snapshot',$v,'take',$Name)
            }
        }
    }
    'DeleteSnapshot' {
        if (-not $Name) { throw '-Name required for DeleteSnapshot' }
        foreach ($v in $targets) {
            if ($PSCmdlet.ShouldProcess($v, "snapshot delete $Name")) {
                Write-Host ">> delete snapshot $v : $Name"
                VBox @('snapshot',$v,'delete',$Name)
            }
        }
    }
}
