# Turns on automatic sign-in for the golden install's user with a fresh password, puts in the agent under test when
# one was pushed to C:\Windows\Temp\vmpane-agent.new.exe, and restarts Windows (itest scenarios that need a
# signed-in session helper).
$ErrorActionPreference = 'Stop'
$user = Get-LocalUser | Where-Object { $_.Enabled -and $_.Name -notin 'Administrator', 'DefaultAccount', 'Guest', 'WDAGUtilityAccount' } | Select-Object -First 1
$password = 'Vp-' + [guid]::NewGuid().ToString('N')
$user | Set-LocalUser -Password (ConvertTo-SecureString $password -AsPlainText -Force)
$key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Set-ItemProperty $key AutoAdminLogon '1'
Set-ItemProperty $key DefaultUserName $user.Name
Set-ItemProperty $key DefaultPassword $password
$new = 'C:\Windows\Temp\vmpane-agent.new.exe'
if (Test-Path $new) {
    # A running program can be renamed, not overwritten; the service starts the new one after the restart.
    $exe = 'C:\Program Files\VMPane\Agent\vmpane-agent.exe'
    Move-Item $exe 'C:\Windows\Temp\vmpane-agent.old.exe' -Force
    Move-Item $new $exe
}
shutdown.exe /r /t 3
