//! A small synchronous PulseAudio control client (libpulse's introspection API) for the
//! few questions and changes audio.rs and mic.rs need: which sink is the default, does a
//! source exist, which modules are loaded, load and unload a module. It talks the
//! PulseAudio protocol, so it works the same against PulseAudio and PipeWire's
//! pipewire-pulse. Every call waits at most TIMEOUT for the server.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::time::{Duration, Instant};

const TIMEOUT: Duration = Duration::from_secs(5);
/// PA_CONTEXT_NOAUTOSPAWN: never start a PulseAudio daemon just to ask a question.
const NOAUTOSPAWN: c_int = 1;
const CONTEXT_READY: c_int = 4;
const CONTEXT_FAILED: c_int = 5;
const CONTEXT_TERMINATED: c_int = 6;
const OPERATION_RUNNING: c_int = 0;
/// PA_INVALID_INDEX: what a failed module load reports.
const INVALID_INDEX: u32 = u32::MAX;

#[repr(C)]
struct SampleSpec {
    format: c_int,
    rate: u32,
    channels: u8,
}
#[repr(C)]
struct ServerInfo {
    user_name: *const c_char,
    host_name: *const c_char,
    server_version: *const c_char,
    server_name: *const c_char,
    sample_spec: SampleSpec,
    default_sink_name: *const c_char,
    default_source_name: *const c_char,
    // cookie and channel_map follow; never read.
}
#[repr(C)]
struct ModuleInfo {
    index: u32,
    name: *const c_char,
    argument: *const c_char,
    // n_used, auto_unload and proplist follow; never read.
}

type ServerInfoCb = extern "C" fn(*mut c_void, *const ServerInfo, *mut c_void);
type ListCb<T> = extern "C" fn(*mut c_void, *const T, c_int, *mut c_void);
type IndexCb = extern "C" fn(*mut c_void, u32, *mut c_void);
type SuccessCb = extern "C" fn(*mut c_void, c_int, *mut c_void);

#[link(name = "pulse")]
extern "C" {
    fn pa_mainloop_new() -> *mut c_void;
    fn pa_mainloop_get_api(m: *mut c_void) -> *mut c_void;
    fn pa_mainloop_prepare(m: *mut c_void, timeout: c_int) -> c_int;
    fn pa_mainloop_poll(m: *mut c_void) -> c_int;
    fn pa_mainloop_dispatch(m: *mut c_void) -> c_int;
    fn pa_mainloop_free(m: *mut c_void);
    fn pa_context_new(api: *mut c_void, name: *const c_char) -> *mut c_void;
    fn pa_context_connect(
        c: *mut c_void,
        server: *const c_char,
        flags: c_int,
        spawn: *const c_void,
    ) -> c_int;
    fn pa_context_get_state(c: *mut c_void) -> c_int;
    fn pa_context_disconnect(c: *mut c_void);
    fn pa_context_unref(c: *mut c_void);
    fn pa_context_get_server_info(c: *mut c_void, cb: ServerInfoCb, u: *mut c_void) -> *mut c_void;
    fn pa_context_get_source_info_by_name(
        c: *mut c_void,
        name: *const c_char,
        cb: ListCb<c_void>,
        u: *mut c_void,
    ) -> *mut c_void;
    fn pa_context_get_module_info_list(
        c: *mut c_void,
        cb: ListCb<ModuleInfo>,
        u: *mut c_void,
    ) -> *mut c_void;
    fn pa_context_load_module(
        c: *mut c_void,
        name: *const c_char,
        argument: *const c_char,
        cb: IndexCb,
        u: *mut c_void,
    ) -> *mut c_void;
    fn pa_context_unload_module(
        c: *mut c_void,
        idx: u32,
        cb: SuccessCb,
        u: *mut c_void,
    ) -> *mut c_void;
    fn pa_context_set_default_source(
        c: *mut c_void,
        name: *const c_char,
        cb: SuccessCb,
        u: *mut c_void,
    ) -> *mut c_void;
    fn pa_operation_get_state(o: *mut c_void) -> c_int;
    fn pa_operation_unref(o: *mut c_void);
    fn pa_operation_cancel(o: *mut c_void);
}

fn string(p: *const c_char) -> String {
    if p.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
}

pub struct Server {
    pub default_sink: String,
    pub default_source: String,
}

pub struct Module {
    pub index: u32,
    pub name: String,
    pub argument: String,
}

/// One connection to the sound server.
pub struct Pulse {
    mainloop: *mut c_void,
    context: *mut c_void,
}

impl Pulse {
    pub fn connect() -> Result<Pulse, String> {
        unsafe {
            let mainloop = pa_mainloop_new();
            if mainloop.is_null() {
                return Err("pa_mainloop_new failed".into());
            }
            let context = pa_context_new(pa_mainloop_get_api(mainloop), c"voxl".as_ptr());
            if context.is_null() {
                pa_mainloop_free(mainloop);
                return Err("pa_context_new failed".into());
            }
            // From here on Drop frees both.
            let mut p = Pulse { mainloop, context };
            if pa_context_connect(context, std::ptr::null(), NOAUTOSPAWN, std::ptr::null()) < 0 {
                return Err("cannot connect to the sound server".into());
            }
            let deadline = Instant::now() + TIMEOUT;
            loop {
                match pa_context_get_state(context) {
                    CONTEXT_READY => return Ok(p),
                    CONTEXT_FAILED | CONTEXT_TERMINATED => {
                        return Err("cannot connect to the sound server".into())
                    }
                    _ => {}
                }
                if !p.iterate(deadline) {
                    return Err("timed out connecting to the sound server".into());
                }
            }
        }
    }

    /// Runs the mainloop once, waiting at most until `deadline`. False once it has passed
    /// or the mainloop fails.
    fn iterate(&mut self, deadline: Instant) -> bool {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return false;
        }
        let usec = left.as_micros().min(100_000) as c_int;
        unsafe {
            pa_mainloop_prepare(self.mainloop, usec) >= 0
                && pa_mainloop_poll(self.mainloop) >= 0
                && pa_mainloop_dispatch(self.mainloop) >= 0
        }
    }

    /// Waits for an operation to finish. On a timeout it is cancelled, so its callback
    /// never runs later with a dangling userdata pointer.
    fn wait(&mut self, op: *mut c_void) -> Result<(), String> {
        if op.is_null() {
            return Err("the sound server refused the request".into());
        }
        let deadline = Instant::now() + TIMEOUT;
        let mut ok = true;
        while unsafe { pa_operation_get_state(op) } == OPERATION_RUNNING {
            if !self.iterate(deadline) {
                ok = false;
                unsafe { pa_operation_cancel(op) };
                break;
            }
        }
        unsafe { pa_operation_unref(op) };
        if !ok {
            return Err("timed out waiting for the sound server".into());
        }
        match unsafe { pa_context_get_state(self.context) } {
            CONTEXT_READY => Ok(()),
            _ => Err("lost the connection to the sound server".into()),
        }
    }

    pub fn server(&mut self) -> Result<Server, String> {
        extern "C" fn cb(_: *mut c_void, i: *const ServerInfo, u: *mut c_void) {
            if let Some(i) = unsafe { i.as_ref() } {
                let out = unsafe { &mut *(u as *mut Option<Server>) };
                *out = Some(Server {
                    default_sink: string(i.default_sink_name),
                    default_source: string(i.default_source_name),
                });
            }
        }
        let mut out: Option<Server> = None;
        let op = unsafe {
            pa_context_get_server_info(self.context, cb, &mut out as *mut _ as *mut c_void)
        };
        self.wait(op)?;
        out.ok_or_else(|| "no server info".into())
    }

    pub fn source_exists(&mut self, name: &str) -> Result<bool, String> {
        extern "C" fn cb(_: *mut c_void, i: *const c_void, eol: c_int, u: *mut c_void) {
            if eol == 0 && !i.is_null() {
                unsafe { *(u as *mut bool) = true };
            }
        }
        let name = CString::new(name).map_err(|e| e.to_string())?;
        let mut found = false;
        let op = unsafe {
            pa_context_get_source_info_by_name(
                self.context,
                name.as_ptr(),
                cb,
                &mut found as *mut bool as *mut c_void,
            )
        };
        self.wait(op)?;
        Ok(found)
    }

    pub fn modules(&mut self) -> Result<Vec<Module>, String> {
        extern "C" fn cb(_: *mut c_void, i: *const ModuleInfo, eol: c_int, u: *mut c_void) {
            if eol != 0 {
                return;
            }
            if let Some(i) = unsafe { i.as_ref() } {
                unsafe { &mut *(u as *mut Vec<Module>) }.push(Module {
                    index: i.index,
                    name: string(i.name),
                    argument: string(i.argument),
                });
            }
        }
        let mut out: Vec<Module> = Vec::new();
        let op = unsafe {
            pa_context_get_module_info_list(self.context, cb, &mut out as *mut _ as *mut c_void)
        };
        self.wait(op)?;
        Ok(out)
    }

    /// Loads a module; its index.
    pub fn load_module(&mut self, name: &str, argument: &str) -> Result<u32, String> {
        extern "C" fn cb(_: *mut c_void, idx: u32, u: *mut c_void) {
            unsafe { *(u as *mut u32) = idx };
        }
        let n = CString::new(name).map_err(|e| e.to_string())?;
        let arg = CString::new(argument).map_err(|e| e.to_string())?;
        let mut idx = INVALID_INDEX;
        let op = unsafe {
            pa_context_load_module(
                self.context,
                n.as_ptr(),
                arg.as_ptr(),
                cb,
                &mut idx as *mut u32 as *mut c_void,
            )
        };
        self.wait(op)?;
        if idx == INVALID_INDEX {
            return Err(format!("the sound server could not load {name}"));
        }
        Ok(idx)
    }

    pub fn unload_module(&mut self, index: u32) -> Result<(), String> {
        let mut ok: c_int = 0;
        let op = unsafe {
            pa_context_unload_module(
                self.context,
                index,
                success,
                &mut ok as *mut _ as *mut c_void,
            )
        };
        self.wait(op)?;
        if ok == 0 {
            return Err(format!("the sound server could not unload module {index}"));
        }
        Ok(())
    }

    pub fn set_default_source(&mut self, name: &str) -> Result<(), String> {
        let n = CString::new(name).map_err(|e| e.to_string())?;
        let mut ok: c_int = 0;
        let op = unsafe {
            pa_context_set_default_source(
                self.context,
                n.as_ptr(),
                success,
                &mut ok as *mut _ as *mut c_void,
            )
        };
        self.wait(op)?;
        if ok == 0 {
            return Err(format!(
                "the sound server refused the default source {name}"
            ));
        }
        Ok(())
    }
}

extern "C" fn success(_: *mut c_void, ok: c_int, u: *mut c_void) {
    unsafe { *(u as *mut c_int) = ok };
}

impl Drop for Pulse {
    fn drop(&mut self) {
        unsafe {
            pa_context_disconnect(self.context);
            pa_context_unref(self.context);
            pa_mainloop_free(self.mainloop);
        }
    }
}
