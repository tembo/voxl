# What the Windows machine has open: Explorer, the game, and Notepad in front.
Add-Type @'
using System; using System.Runtime.InteropServices;
public class P { [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h,int x,int y,int w,int t,bool r); [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); [DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h,int c); [DllImport("user32.dll")] public static extern void keybd_event(byte k,byte s,int f,int e); }
'@
cd C:\film; Get-Process powershell | ? { $_.MainWindowTitle -eq "Windows PowerShell" } | Stop-Process; Stop-Process -Name voxl,crispy-doom,notepad -Force -EA 0
(New-Object -ComObject Shell.Application).Windows() | % { $_.Quit() }
Start-Process C:\film\voxl.exe '--port=6901','--addr=0.0.0.0','--framerate=60','--crf=18','--audio-enabled=false','--enable-basic-auth=false','--files-root=C:\film' -WindowStyle Hidden -RedirectStandardError C:\film\voxl.log
Start-Process explorer "$HOME\Documents"
Set-Content -Encoding ascii C:\film\film.cfg @('crispy_uncapped 0','crispy_fpslimit 60','crispy_vsync 0','crispy_widescreen 0','crispy_hires 0','force_software_renderer 1','aspect_ratio_correct 1')
$g = Start-Process C:\film\doom\doom\crispy-doom.exe '-iwad','freedoom1.wad','-window','-geometry','960x720','-nosound','-extraconfig','C:\film\film.cfg','-playdemo','demo1' -WorkingDirectory C:\film\doom\doom -PassThru
$n = Start-Process C:\Windows\System32\notepad.exe -PassThru; Start-Sleep 3
$e = (New-Object -ComObject Shell.Application).Windows() | Select -First 1
if ($e) { [void][P]::MoveWindow([IntPtr]$e.HWND, 130, 50, 860, 470, $true) }
$g.Refresh(); $n.Refresh(); [void][P]::MoveWindow($g.MainWindowHandle, 860, 372, 800, 631, $true); [void][P]::MoveWindow($n.MainWindowHandle, 90, 430, 760, 300, $true)
[P]::keybd_event(0x12,0,0,0); [void][P]::SetForegroundWindow($n.MainWindowHandle); [P]::keybd_event(0x12,0,2,0); [void][P]::SetCursorPos(1679,1049)
Get-Content C:\film\voxl.log
