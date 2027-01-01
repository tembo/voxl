"""Sees and drives a session: GNOME's through Mutter's D-Bus interfaces, the others' through X.
On its own it takes one picture:  screen.py <name>"""
import os, subprocess, sys, time
W, H = 2560, 1600

class Gnome:
    def __init__(self):
        import dbus, dbus.mainloop.glib, gi
        gi.require_version('Gst', '1.0')
        from gi.repository import GLib, Gst
        dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
        bus, remote, cast = dbus.SessionBus(), 'org.gnome.Mutter.RemoteDesktop', 'org.gnome.Mutter.ScreenCast'
        face = lambda name, path, interface: dbus.Interface(bus.get_object(name, path), interface)
        session = face(remote, '/org/gnome/Mutter/RemoteDesktop', remote).CreateSession()
        self.dbus, self.input = dbus, face(remote, session, remote + '.Session')
        number = face(remote, session, 'org.freedesktop.DBus.Properties').Get(remote + '.Session', 'SessionId')
        casting = face(cast, '/org/gnome/Mutter/ScreenCast', cast).CreateSession({'remote-desktop-session-id': number})
        self.stream = face(cast, casting, cast + '.Session').RecordMonitor('', {'cursor-mode': dbus.UInt32(0)})
        loop, node = GLib.MainLoop(), []
        bus.get_object(cast, self.stream).connect_to_signal('PipeWireStreamAdded', lambda n: (node.append(int(n)), loop.quit()), cast + '.Stream')
        self.input.Start()
        GLib.timeout_add(5000, loop.quit)
        loop.run()
        # The shell shows an icon while it's being recorded, which isn't part of the desktop.
        subprocess.run(['gdbus', 'call', '--session', '--dest', 'org.gnome.Shell', '--object-path', '/org/gnome/Shell',
                        '--method', 'org.gnome.Shell.Eval', open('/rec/quiet.js').read()], stdout=subprocess.DEVNULL)
        Gst.init(None)
        self.last = None
        self.pipe = Gst.parse_launch(f'pipewiresrc path={node[0]} always-copy=true keepalive-time=100 ! videoconvert n-threads=6 ! '
                                     f'video/x-raw,format=BGRx,width={W},height={H} ! appsink name=a sync=false max-buffers=2 drop=true emit-signals=true')
        def sample(sink):
            buffer = sink.emit('pull-sample').get_buffer()
            _, view = buffer.map(Gst.MapFlags.READ)
            self.last = bytes(view.data)
            buffer.unmap(view)
            return Gst.FlowReturn.OK
        self.pipe.get_by_name('a').connect('new-sample', sample)
        self.pipe.set_state(Gst.State.PLAYING)
        self.pause = 0.07
        time.sleep(1)
    def move(self, x, y): self.input.NotifyPointerMotionAbsolute(self.stream, float(x), float(y))
    def button(self, down): self.input.NotifyPointerButton(self.dbus.Int32(272), down)
    def key(self, symbol):
        for down in (True, False): self.input.NotifyKeyboardKeysym(self.dbus.UInt32(symbol), down)
    def see(self):
        """Lets what was just done reach the screen, and returns the picture."""
        time.sleep(self.pause)
        return self.last

class Xorg:
    def __init__(self):
        from Xlib import X, display
        from Xlib.ext import xtest
        self.X, self.send, self.display, self.pause = X, xtest.fake_input, display.Display(), 0.13
    def move(self, x, y):
        self.send(self.display, self.X.MotionNotify, x=round(x), y=round(y))
        self.display.sync()
    def button(self, down, which=2):
        self.send(self.display, self.X.ButtonPress if down else self.X.ButtonRelease, which)
        self.display.sync()
    def see(self):
        time.sleep(self.pause)
        return self.display.screen().root.get_image(0, 0, W, H, self.X.ZPixmap, 0xffffffff).data

if __name__ == '__main__':
    from PIL import Image
    screen = Gnome() if os.environ['XDG_CURRENT_DESKTOP'] == 'GNOME' else Xorg()
    screen.move(W - 20, H // 2)
    time.sleep(1)
    Image.frombuffer('RGB', (W, H), screen.see(), 'raw', 'BGRX', 0, 1).save(f'/rec/out/{sys.argv[1]}.png')
