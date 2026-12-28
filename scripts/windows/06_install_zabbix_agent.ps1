<#
.SYNOPSIS
  06_install_zabbix_agent.ps1 - install + configure Zabbix Agent 2 (7.0 LTS)
  on DC01/DC02 (WIN-CL01 optional - only reports while on the IT segment).

.DESCRIPTION
  Run elevated on the target machine. The MSI must already be present
  (-MsiPath); this script never downloads anything.

  Agent runs ACTIVE checks only:
    ServerActive=10.10.10.1   (EDGE01 zabbix-server)
    NO 'Server=' line         (that would enable passive checks -> needs
                               inbound 10050, which the firewall denies)
    NO 'StartAgents'          (Agent 2 does not use it)

  Custom item: ad.repl.fails -> count of failing replication links via
  repadmin /showrepl <host> /csv  (-1 when repadmin itself fails).

  After running, configure in the Zabbix UI:
    * host interface: agent (active), DNS 10.10.10.1
    * item: ad.repl.fails (Zabbix agent active) + trigger on non-zero
    * services to monitor: NTDS, DNS, DHCPServer, Netlogon, DFSR, W32Time
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MsiPath,
    [string]$ServerActive = '10.10.10.1'
)
$ErrorActionPreference = 'Stop'

if (-not (Test-Path $MsiPath)) { throw "MSI not found: $MsiPath" }

# --- 1. Install Agent 2 ---
$installed = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                          'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' `
             -ErrorAction SilentlyContinue | Where-Object DisplayName -match 'Zabbix Agent 2'
if ($installed) {
    Write-Host "Zabbix Agent 2 already installed ($($installed.DisplayName)) - skipping MSI"
} else {
    Write-Host "Installing $MsiPath ..."
    # SERVER= is required at install time (msiexec exits 1603 without it);
    # the config rewrite below then removes 'Server=' for active-only checks.
    $p = Start-Process msiexec.exe -ArgumentList "/i `"$MsiPath`" /qn SERVER=$ServerActive" -Wait -PassThru
    if ($p.ExitCode -notin 0,3010) { throw "msiexec failed: exit $($p.ExitCode)" }
    if ($p.ExitCode -eq 3010) { Write-Warning 'Reboot required (3010) - reboot, then re-run this script to configure.' }
}

# --- 2. Locate install + config ---
$agentDir = Get-ChildItem 'C:\Program Files' -Directory -Filter 'Zabbix Agent*' -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
if (-not $agentDir) { $agentDir = 'C:\Program Files\Zabbix Agent 2' }
$exe   = Join-Path $agentDir 'zabbix_agent2.exe'
$conf  = Join-Path $agentDir 'zabbix_agent2.conf'
if (-not (Test-Path $conf)) {
    # MSI may drop config under conf.d/ - find it
    $conf = (Get-ChildItem $agentDir -Recurse -Filter 'zabbix_agent2.conf' -ErrorAction SilentlyContinue |
             Select-Object -First 1 -ExpandProperty FullName)
}
if (-not $conf -or -not (Test-Path $conf)) { throw "zabbix_agent2.conf not found under $agentDir" }
Write-Host "Agent dir: $agentDir`nConfig:   $conf"

# --- 3. Helper script for the replication item ---
$helper = Join-Path $agentDir 'ad_repl_fails.ps1'
@'
# ad_repl_fails.ps1 - prints the number of failing AD replication links.
# 0 = healthy, -1 = repadmin itself failed.
$hostName = $env:COMPUTERNAME
try {
    $csv = & repadmin /showrepl $hostName /csv 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $csv) { Write-Output -1; exit 0 }
    $rows = @($csv | ConvertFrom-Csv)
    $fails = 0
    foreach ($r in $rows) {
        foreach ($p in $r.PSObject.Properties) {
            if ($p.Name -match 'fail|result' -and "$($p.Value)" -match '^\d+$' -and [int]$p.Value -gt 0) {
                $fails++; break
            }
        }
    }
    Write-Output $fails
} catch { Write-Output -1 }
'@ | Set-Content -Path $helper -Encoding UTF8

# --- 4. Agent config (idempotent) ---
$cfg = Get-Content $conf -Raw
$set = {
    param($text,$pattern,$value)
    if ($text -match $pattern) { $text -replace $pattern,$value }
    else { "$text`n$value" }
}
$cfg = & $set $cfg '(?m)^#?\s*ServerActive=.*' "ServerActive=$ServerActive"
$cfg = & $set $cfg '(?m)^#?\s*HostnameItem=.*' 'HostnameItem=system.hostname'
# 'Server=' enables passive checks - must NOT exist
$cfg = $cfg -replace '(?m)^Server=.*\r?\n',''
# 'StartAgents' does not exist in Agent 2 - strip if a stale config has it
$cfg = $cfg -replace '(?m)^#?\s*StartAgents=.*\r?\n',''
# UserParameter for AD replication health
$up = "UserParameter=ad.repl.fails,powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$helper`""
# Replace any existing ad.repl.fails line - appending would duplicate the key
$cfg = $cfg -replace '(?m)^UserParameter=ad\.repl\.fails=[^\r\n]*\r?\n?', ''
$cfg = $cfg.TrimEnd() + "`n$up`n"
# UTF-8 WITHOUT BOM - a BOM makes zabbix_agent2 fail parsing line 1
[IO.File]::WriteAllText($conf, $cfg, (New-Object System.Text.UTF8Encoding $false))
Write-Host "Config updated: ServerActive=$ServerActive, HostnameItem=system.hostname, ad.repl.fails"

# --- 5. Validate + restart + test ---
Write-Host 'Validating config (zabbix_agent2 -T)...'
& $exe -c $conf -t ad.repl.fails
if ($LASTEXITCODE -ne 0) { Write-Warning "agent config test returned $LASTEXITCODE - check $conf" }
$svc = Get-Service 'Zabbix Agent 2' -ErrorAction SilentlyContinue
if ($svc) {
    try {
        Stop-Service 'Zabbix Agent 2' -Force -ErrorAction Stop
        Start-Service 'Zabbix Agent 2' -ErrorAction Stop
    } catch { Write-Warning "service restart failed: $($_.Exception.Message) - reboot may be needed" }
}
Get-Service 'Zabbix Agent 2' -ErrorAction SilentlyContinue | Format-Table Name,Status,StartType -Auto

Write-Host 'DONE'
Write-Host @"
Next steps (Zabbix UI via SSH tunnel):
  ssh -L 8080:127.0.0.1:80 labadmin@127.0.0.1 -p 2222   then http://localhost:8080
  * Add host $env:COMPUTERNAME, interface: Zabbix agent (active), server 10.10.10.1
  * Create item 'ad.repl.fails' (type: Zabbix agent, key: ad.repl.fails)
    trigger: last() <> 0 -> replication problem
  * Add services: NTDS, DNS, DHCPServer, Netlogon, DFSR, W32Time
"@
