//! Sets an output's scale through KDE's output management protocol
//! (kde_output_management_v2, what System Settings and kscreen-doctor use), for the
//! virtual output --enable-resize streams: with the --resize-scale as its scale, apps on
//! it are drawn as big as in the viewer's window, instead of a 1.5x larger desktop drawn
//! at scale 1. The portal has no call for this.
//!
//! KWin lets any unsandboxed client use the protocol without a dialog, applies the change
//! at once and stores it in kwinoutputconfig.json under the output's name. The stream
//! stays in pixels; the output's logical size (and its libei region, which input.rs maps
//! to) becomes pixels / scale.
//!
//! Elsewhere (no kde_output_management_v2, or a KWin from before
//! kde_output_device_registry_v2, Plasma 6.3) `set_scale` returns an error and the scale
//! stays as the compositor chose.
//!
//! The protocol descriptions in protocols/ are plasma-wayland-protocols 1.23's, unmodified
//! (MIT-CMU, protocols/LICENSE). The wayland-protocols-plasma crate (0.3) has older
//! versions of them, without kde_output_device_registry_v2.

use wayland_client::protocol::wl_registry;
use wayland_client::{event_created_child, Connection, Dispatch, Proxy, QueueHandle};

#[allow(
    dead_code,
    non_camel_case_types,
    non_upper_case_globals,
    unused_imports
)]
#[allow(clippy::all)]
mod device {
    use wayland_client;
    use wayland_client::protocol::*;
    pub mod __interfaces {
        use wayland_client::protocol::__interfaces::*;
        wayland_scanner::generate_interfaces!("src/portal/protocols/kde-output-device-v2.xml");
    }
    use self::__interfaces::*;
    wayland_scanner::generate_client_code!("src/portal/protocols/kde-output-device-v2.xml");
}

#[allow(
    dead_code,
    non_camel_case_types,
    non_upper_case_globals,
    unused_imports
)]
#[allow(clippy::all)]
mod management {
    use super::device::*;
    use wayland_client;
    use wayland_client::protocol::*;
    pub mod __interfaces {
        use super::super::device::__interfaces::*;
        use wayland_client::protocol::__interfaces::*;
        wayland_scanner::generate_interfaces!("src/portal/protocols/kde-output-management-v2.xml");
    }
    use self::__interfaces::*;
    wayland_scanner::generate_client_code!("src/portal/protocols/kde-output-management-v2.xml");
}

use device::kde_output_device_mode_v2::{self as mode, KdeOutputDeviceModeV2};
use device::kde_output_device_registry_v2::{self as registry, KdeOutputDeviceRegistryV2};
use device::kde_output_device_v2::{self as dev, KdeOutputDeviceV2};
use management::kde_output_configuration_v2::{self as conf, KdeOutputConfigurationV2};
use management::kde_output_management_v2::{self as mgmt, KdeOutputManagementV2};

/// The registry posts a protocol error to clients binding it below this version.
const REGISTRY_MIN: u32 = 21;
/// The versions protocols/ describes.
const REGISTRY_MAX: u32 = 26;
const MANAGEMENT_MAX: u32 = 22;

struct Output {
    device: KdeOutputDeviceV2,
    name: Option<String>,
    scale: f64,
}

#[derive(Default)]
struct State {
    registry: Option<(u32, u32)>,
    management: Option<(u32, u32)>,
    outputs: Vec<Output>,
    result: Option<Result<(), String>>,
}

impl Dispatch<wl_registry::WlRegistry, ()> for State {
    fn event(
        s: &mut Self,
        _: &wl_registry::WlRegistry,
        e: wl_registry::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let wl_registry::Event::Global {
            name,
            interface,
            version,
        } = e
        {
            match interface.as_str() {
                "kde_output_device_registry_v2" => s.registry = Some((name, version)),
                "kde_output_management_v2" => s.management = Some((name, version)),
                _ => {}
            }
        }
    }
}

impl Dispatch<KdeOutputDeviceRegistryV2, ()> for State {
    fn event(
        s: &mut Self,
        _: &KdeOutputDeviceRegistryV2,
        e: registry::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let registry::Event::Output { output } = e {
            s.outputs.push(Output {
                device: output,
                name: None,
                scale: 1.0,
            });
        }
    }
    event_created_child!(State, KdeOutputDeviceRegistryV2, [
        registry::EVT_OUTPUT_OPCODE => (KdeOutputDeviceV2, ()),
    ]);
}

impl Dispatch<KdeOutputDeviceV2, ()> for State {
    fn event(
        s: &mut Self,
        d: &KdeOutputDeviceV2,
        e: dev::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        let Some(o) = s.outputs.iter_mut().find(|o| o.device.id() == d.id()) else {
            return;
        };
        match e {
            dev::Event::Name { name } => o.name = Some(name),
            dev::Event::Scale { factor } => o.scale = factor,
            _ => {}
        }
    }
    event_created_child!(State, KdeOutputDeviceV2, [
        dev::EVT_MODE_OPCODE => (KdeOutputDeviceModeV2, ()),
    ]);
}

impl Dispatch<KdeOutputDeviceModeV2, ()> for State {
    fn event(
        _: &mut Self,
        _: &KdeOutputDeviceModeV2,
        _: mode::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<KdeOutputManagementV2, ()> for State {
    fn event(
        _: &mut Self,
        _: &KdeOutputManagementV2,
        _: mgmt::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<KdeOutputConfigurationV2, ()> for State {
    fn event(
        s: &mut Self,
        _: &KdeOutputConfigurationV2,
        e: conf::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match e {
            conf::Event::Applied => s.result = Some(Ok(())),
            // failure_reason comes first and says more than failed.
            conf::Event::FailureReason { reason } => s.result = Some(Err(reason)),
            conf::Event::Failed => {
                if s.result.is_none() {
                    s.result = Some(Err("the compositor refused the change".into()));
                }
            }
        }
    }
}

/// Sets output `name`'s scale (a no-op if it has it already).
pub fn set_scale(name: &str, scale: f64) -> Result<(), String> {
    let conn = Connection::connect_to_env().map_err(|e| format!("Wayland: {e}"))?;
    let mut q = conn.new_event_queue::<State>();
    let qh = q.handle();
    let reg = conn.display().get_registry(&qh, ());
    let mut st = State::default();
    let w = |e: wayland_client::DispatchError| format!("Wayland: {e}");
    q.roundtrip(&mut st).map_err(w)?;
    let (Some((rn, rv)), Some((mn, mv))) = (st.registry, st.management) else {
        return Err("the compositor has no KDE output management (kde_output_management_v2 with kde_output_device_registry_v2)".into());
    };
    if rv < REGISTRY_MIN {
        return Err(format!(
            "kde_output_device_registry_v2 version {rv} is too old (needs {REGISTRY_MIN})"
        ));
    }
    let _registry: KdeOutputDeviceRegistryV2 = reg.bind(rn, rv.min(REGISTRY_MAX), &qh, ());
    let manager: KdeOutputManagementV2 = reg.bind(mn, mv.min(MANAGEMENT_MAX), &qh, ());
    // The outputs, then their properties.
    q.roundtrip(&mut st).map_err(w)?;
    q.roundtrip(&mut st).map_err(w)?;
    let Some(o) = st.outputs.iter().find(|o| o.name.as_deref() == Some(name)) else {
        let names: Vec<&str> = st
            .outputs
            .iter()
            .filter_map(|o| o.name.as_deref())
            .collect();
        return Err(format!(
            "no output named {name} (have {})",
            names.join(", ")
        ));
    };
    if (o.scale - scale).abs() < 1e-3 {
        return Ok(());
    }
    let cfg = manager.create_configuration(&qh, ());
    cfg.scale(&o.device, scale);
    cfg.apply();
    for _ in 0..50 {
        q.roundtrip(&mut st).map_err(w)?;
        if let Some(r) = st.result.take() {
            return r;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    Err("the compositor didn't answer".into())
}
