$ProgressPreference='SilentlyContinue'; cd C:\film
foreach ($f in 'voxl.exe','doom.zip') { Invoke-WebRequest -UseBasicParsing "http://10.0.2.2:8099/$f" -OutFile $f }
Expand-Archive -Force doom.zip C:\film\doom
Add-Type @'
using System; using System.Runtime.InteropServices;
public class W {
 [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)] public struct DM { [MarshalAs(UnmanagedType.ByValTStr,SizeConst=32)] public string a; public short v,dv,sz,ex; public int f; public int px,py,po,pf; public short c,du,y,t,co; [MarshalAs(UnmanagedType.ByValTStr,SizeConst=32)] public string fn; public short lp; public int bpp,w,h,df,hz; public int i1,i2,i3,i4,i5,i6,i7,i8; }
 [DllImport("user32.dll",CharSet=CharSet.Ansi)] public static extern int EnumDisplaySettingsA(string n,int i,ref DM d);
 [DllImport("user32.dll",CharSet=CharSet.Ansi)] public static extern int ChangeDisplaySettingsA(ref DM d,int f);
}
'@
$d = New-Object W+DM; $d.sz = [Runtime.InteropServices.Marshal]::SizeOf($d); $i=0; $m=@(); while ([W]::EnumDisplaySettingsA($null,$i++,[ref]$d)) { $m += "$($d.w)x$($d.h)" }; ($m | Select -Unique) -join ' '
[void][W]::EnumDisplaySettingsA($null,-1,[ref]$d); "now $($d.w)x$($d.h)"; $d.w=1680; $d.h=1050; $d.f=0x180000; "set " + [W]::ChangeDisplaySettingsA([ref]$d,1)
$a='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; Set-ItemProperty $a TaskbarDa 0 -EA 0; Set-ItemProperty $a ShowTaskViewButton 0; Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' SearchboxTaskbarMode 1 -EA 0
$n='HKCU:\Software\Microsoft\Notepad'; New-Item -Force $n | Out-Null; Set-ItemProperty $n lfFaceName 'Consolas'; Set-ItemProperty $n iPointSize 660 -Type DWord; Set-ItemProperty $n lfWeight 700 -Type DWord; Set-ItemProperty $n StatusBar 0 -Type DWord
New-Item -Force -ItemType Directory "$HOME\Documents\Budget","$HOME\Documents\Photos","$HOME\Documents\Work" | Out-Null
(Get-CimInstance Win32_OperatingSystem).Caption; Get-Process notepad -EA 0
