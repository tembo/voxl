//! The portal backend's microphone input (mic.rs `spawn_desktop`): unless a pipe source
//! already reads --microphone-fifo (a voxl sandbox's), a "Voxl Microphone"
//! module-pipe-source reading a FIFO in $XDG_RUNTIME_DIR, loaded through the PulseAudio
//! protocol (the same on PulseAudio and pipewire-pulse), which creates the FIFO and
//! removes it on unload. It is unloaded when voxl exits (an atexit handler: the
//! SIGINT/SIGTERM/SIGHUP handler exits the process); one left behind by a voxl that was
//! killed is unloaded the next time voxl starts, once its process is gone. voxl tries to
//! keep it from becoming the default input, but a session manager may still pick it.

use super::pulse::Pulse;
use parking_lot::Mutex;
use std::time::Duration;

const NAME: &str = "voxl_mic";
const DESCRIPTION: &str = "Voxl Microphone";
/// Marks voxl's modules in their arguments, with the pid of the voxl that loaded it.
const MARK: &str = "voxl.pid=";

/// The module this voxl loaded, unloaded at exit.
static LOADED: Mutex<Option<u32>> = Mutex::new(None);

extern "C" fn unload_at_exit() {
    // try_lock: never hang exit on a thread that holds it mid-setup.
    let Some(idx) = LOADED.try_lock().and_then(|mut l| l.take()) else {
        return;
    };
    match Pulse::connect().and_then(|mut p| p.unload_module(idx)) {
        Ok(()) => log::info!("microphone: removed the {DESCRIPTION} input"),
        Err(e) => log::warn!("microphone: could not remove the {DESCRIPTION} input: {e}"),
    }
}

/// Whether a module with this argument reads `fifo` (`file=`, quoted or not).
fn reads(argument: &str, fifo: &str) -> bool {
    argument.split_whitespace().any(|a| {
        a.strip_prefix("file=")
            .is_some_and(|f| f.trim_matches(|c| c == '"' || c == '\'') == fifo)
    })
}

/// The voxl process that loaded a module, from its MARK.
fn owner(argument: &str) -> Option<u32> {
    let rest = &argument[argument.find(MARK)? + MARK.len()..];
    let end = rest
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(rest.len());
    rest[..end].parse().ok()
}

/// The FIFO to write to: `fifo` when a pipe source already reads it or when there
/// is no $XDG_RUNTIME_DIR for voxl's own, else the FIFO of the source voxl loads.
/// Asks the sound server again every 5 s while there is none to ask.
pub fn fifo(fifo: String) -> String {
    loop {
        match setup(&fifo) {
            Ok(own) => return own.unwrap_or(fifo),
            Err(e) => {
                log::debug!("microphone: {e}; asking the sound server again shortly");
                std::thread::sleep(Duration::from_secs(5));
            }
        }
    }
}

/// Ok(None): write to `fifo` (something already reads it, or voxl can't add its
/// own). Ok(Some(path)): voxl loaded its own pipe source; write to `path`. Err: no
/// sound server to ask (yet).
fn setup(fifo: &str) -> Result<Option<String>, String> {
    let mut p = Pulse::connect()?;
    let modules = p.modules()?;
    for m in &modules {
        if m.name != "module-pipe-source" {
            continue;
        }
        match owner(&m.argument) {
            Some(pid) if !std::path::Path::new(&format!("/proc/{pid}")).exists() => {
                log::info!("microphone: removing a {DESCRIPTION} input left by voxl {pid}");
                let _ = p.unload_module(m.index);
            }
            None if reads(&m.argument, fifo) => {
                log::info!("microphone: the sound server's pipe source reads {fifo}");
                return Ok(None);
            }
            _ => {}
        }
    }
    let pid = std::process::id();
    // A private directory only: a predictable path in /tmp could be taken first.
    let Some(dir) = std::env::var("XDG_RUNTIME_DIR")
        .ok()
        .filter(|d| !d.is_empty() && std::path::Path::new(d).is_dir())
    else {
        log::warn!("microphone: no $XDG_RUNTIME_DIR, so voxl is not adding its {DESCRIPTION} input; writing to {fifo}");
        return Ok(None);
    };
    let path = format!("{dir}/voxl-mic-{pid}.fifo");
    let name = if p.source_exists(NAME)? {
        format!("{NAME}_{pid}") // another voxl's
    } else {
        NAME.to_string()
    };
    let before = p.server()?.default_source;
    // priority.session: PipeWire's session manager would rank it with the sound
    // cards when choosing a default input; rank it last.
    let args = format!(
        "source_name={name} file={path} format=s16le rate={} channels=1 \
         source_properties='device.description=\"{DESCRIPTION}\" \
         device.icon_name=audio-input-microphone priority.session=1 {MARK}{pid}'",
        crate::mic::RATE
    );
    let idx = p.load_module("module-pipe-source", &args)?;
    *LOADED.lock() = Some(idx);
    static AT_EXIT: std::sync::Once = std::sync::Once::new();
    // atexit only stores the function pointer; unload_at_exit is safe to run at exit.
    AT_EXIT.call_once(|| unsafe {
        libc::atexit(unload_at_exit);
    });
    log::info!("microphone: added the input \"{DESCRIPTION}\" ({name}); pick it in apps to hear the viewer");
    // It must not become the default input; put the old one back if something
    // (a session manager, module-switch-on-connect) switched to it.
    for wait in [200, 800] {
        std::thread::sleep(Duration::from_millis(wait));
        match p.server() {
            Ok(s) if s.default_source == name && !before.is_empty() && before != name => {
                log::info!("microphone: keeping {before} as the default input");
                let _ = p.set_default_source(&before);
            }
            _ => {}
        }
    }
    Ok(Some(path))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_fifo_and_the_owner() {
        let sandbox = "source_name=mic file=/tmp/voxl-mic.fifo format=s16le rate=48000";
        assert!(reads(sandbox, "/tmp/voxl-mic.fifo"));
        assert!(reads("file=\"/tmp/voxl-mic.fifo\"", "/tmp/voxl-mic.fifo"));
        assert!(!reads(sandbox, "/tmp/other.fifo"));
        assert_eq!(owner(sandbox), None);
        let own = "source_name=voxl_mic file=/run/user/1000/voxl-mic-42.fifo source_properties='device.description=\"Voxl Microphone\" voxl.pid=42'";
        assert_eq!(owner(own), Some(42));
    }
}
