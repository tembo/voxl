#!/usr/bin/env bash
# boot.sh [install]: the Windows machine. Screen over VNC :9, monitor on ./mon
cd /tmp/tabs/win
args=(-enable-kvm -machine q35 -cpu host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time -smp 8 -m 6G -rtc base=localtime
 -drive file=c.qcow2,if=none,id=c,cache=unsafe,discard=unmap -device ahci,id=a1 -device ide-hd,drive=c,bus=a1.0,bootindex=1
 -device VGA,vgamem_mb=64,edid=on,xres=1680,yres=1050 -usb -device usb-tablet -netdev user,id=n,hostfwd=tcp:127.0.0.1:6963-:6901 -device e1000e,netdev=n
 -vnc 127.0.0.1:9 -monitor unix:mon,server,nowait)
[ "$1" = install ] && args+=(-drive file.driver=https,file.readahead=4194304,file.url=https://software-static.download.prss.microsoft.com/dbazure/888969d5-f34g-4e03-ac9d-1f9786c66749/26100.1742.240906-0331.ge_release_svc_refresh_CLIENT_LTSC_EVAL_x64FRE_en-us.iso,format=raw,if=none,id=cd,media=cdrom,readonly=on -device ide-cd,drive=cd,bus=a1.1,bootindex=2 -drive file=answers.iso,if=none,id=an,media=cdrom,readonly=on -device ide-cd,drive=an,bus=a1.2)
exec env/bin/qemu-system-x86_64 "${args[@]}"
