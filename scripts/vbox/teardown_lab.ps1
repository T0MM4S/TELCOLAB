<#
.SYNOPSIS
  Safe teardown of the TelcoLab. ONLY touches the 4 lab VMs.

.DESCRIPTION
  Steps: poweroff -> unregistervm --delete (removes .vbox + snapshots) ->
  optionally delete the lab folder. kali-linux and any other VMs untouched.
  ISOs/scripts are preserved unless -DeleteISOs is passed.

  Refuses to run -DeleteFolder unless the lab root folder is literally named
  'TelcoLab' - a guard against pointing at the wrong directory.

  Honors -WhatIf via SupportsShouldProcess: all VM-changing and file-deleting
  actions are wrapped in $PSCmdlet.ShouldProcess(...).

.EXAMPLE
  .\teardown_lab.ps1                 # remove VMs, keep scripts/docs/ISOs
  .\teardown_lab.ps1 -WhatIf          # preview actions without executing
  .\teardown_lab.ps1 -DeleteFolder   # nuclear: remove everything under TelcoLab
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$LabRoot = (Resolve-Path "$PSScriptRoot\..\..").Path,
    [switch]$DeleteFolder,
    [switch]$DeleteISOs
)
$ErrorActionPreference = 'Stop'

if ((Split-Path $LabRoot -Leaf) -ne 'TelcoLab') {
    throw "Refusing to run: LabRoot leaf is '$((Split-Path $LabRoot -Leaf))', expected 'TelcoLab'."
}

$VBoxManage = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
if (-not (Test-Path $VBoxManage)) { $VBoxManage = (Get-Command VBoxManage).Source }

$LabVMs = @('EDGE01','DC01','DC02','WIN-CL01')

foreach ($v in $LabVMs) {
    $exists = & $VBoxManage list vms | Select-String -SimpleMatch "`"$v`""
    if (-not $exists) { Write-Host "$v : not present, skip"; continue }
    # poweroff if running
    $running = & $VBoxManage list runningvms | Select-String -SimpleMatch "`"$v`""
    if ($running) {
        if ($PSCmdlet.ShouldProcess($v, 'poweroff')) {
            Write-Host ">> poweroff $v"
            & $VBoxManage controlvm $v poweroff
            Start-Sleep -Seconds 3
        }
    }
    if ($PSCmdlet.ShouldProcess($v, 'unregister --delete')) {
        Write-Host ">> unregister $v --delete"
        & $VBoxManage unregistervm $v --delete
        if ($LASTEXITCODE -ne 0) { throw "unregistervm $v failed ($LASTEXITCODE)" }
    }
}

if ($DeleteISOs) {
    $isoDir = Join-Path $LabRoot 'isos'
    if (Test-Path $isoDir) {
        if ($PSCmdlet.ShouldProcess($isoDir, 'delete ISOs')) {
            Remove-Item "$isoDir\*" -Force
            Write-Host "ISOs deleted"
        }
    }
}

if ($DeleteFolder) {
    $ans = Read-Host "Delete ENTIRE lab folder $LabRoot ? (type DELETE)"
    if ($ans -eq 'DELETE') {
        if ($PSCmdlet.ShouldProcess($LabRoot, 'remove lab folder')) {
            Remove-Item $LabRoot -Recurse -Force
            Write-Host "Lab folder removed."
        }
    } else { Write-Host "Folder kept." }
}

Write-Host "Teardown complete. Other VMs (kali-linux etc.) were not touched."
