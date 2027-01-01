import AppKit
import CoreMedia
// keys <seconds until the film starts>: presses the keys of plan.json
let codes:[Int:CGKeyCode]=[1:18,2:19,3:20,4:21,5:23,6:22]
let t0=Date().timeIntervalSince1970+Double(CommandLine.arguments[1])!
try! String(t0).write(toFile:"start",atomically:true,encoding:.utf8)
func host()->Double{CMClockGetTime(CMClockGetHostTimeClock()).seconds}
func press(_ k:CGKeyCode,_ f:CGEventFlags){ for d in [true,false]{ let e=CGEvent(keyboardEventSource:nil,virtualKey:k,keyDown:d)!; e.flags=f; e.post(tap:.cghidEventTap) } }
let plan:[(Double,Int)]=[(-3.5,2),(-3.3,3),(-3.1,4),(-2.9,5),(-2.7,6),(-2.5,1),(2,2),(3,3),(4,4),(5,5),(6,6),(7,1),(7.25,2),(7.5,3),(7.75,4),(8,5),(8.25,6),(9,0)]
print("zero",host()+t0-Date().timeIntervalSince1970)
for (a,m) in plan { while Date().timeIntervalSince1970 < t0+a { usleep(300) }; print(a,m,host()); m==0 ? press(42,[.maskCommand,.maskShift]) : press(codes[m]!,.maskCommand) }
