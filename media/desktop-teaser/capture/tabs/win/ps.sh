#!/usr/bin/env bash
# ps.sh: runs the PowerShell on its input in the Windows machine, and prints what it says
cd /tmp/tabs/win; rm -f out.txt; cat > cmd.tmp; mv cmd.tmp cmd.ps1
for i in $(seq 1 ${T:-60}); do [ -f out.txt ] && { cat out.txt; exit; }; sleep 0.5; done; echo "no answer"; rm -f cmd.ps1
