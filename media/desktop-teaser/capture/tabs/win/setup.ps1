powercfg /change monitor-timeout-ac 0; powercfg /change standby-timeout-ac 0
Set-NetFirewallProfile -All -Enabled False
New-Item -Force -ItemType Directory C:\film | Out-Null
@'
Set-Location C:\film
while ($true) { try {
  $c = (Invoke-WebRequest -UseBasicParsing http://10.0.2.2:8099/next).Content
  if ($c) { $o = (Invoke-Expression $c 2>&1 | Out-String); Invoke-WebRequest -UseBasicParsing -Method POST -Body ([Text.Encoding]::UTF8.GetBytes("$o ")) http://10.0.2.2:8099/done | Out-Null } else { Start-Sleep -Milliseconds 300 }
} catch { Start-Sleep 1 } }
'@ | Set-Content C:\film\agent.ps1
$r = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
Set-ItemProperty $r film 'powershell -WindowStyle Hidden -ExecutionPolicy Bypass -File C:\film\agent.ps1'
Start-Process powershell '-WindowStyle Hidden -ExecutionPolicy Bypass -File C:\film\agent.ps1'
