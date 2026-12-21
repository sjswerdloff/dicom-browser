//! macOS: files opened from Finder (double-click, "Open With", a drop on the
//! Dock icon) reach the app as an open-documents Apple Event, not as argv.
//!
//! LaunchServices sends that event to the copy that is already running instead
//! of starting a second one, so macOS needs no single-instance guard of ours:
//! only this handler. It feeds the same channel the Windows hand-off uses
//! (`TaskResult::ExternalOpenPaths`).
//!
//! winit never registers an application delegate, so we install our own
//! (see winit's `platform::macos` docs). It must be installed after the event
//! loop exists, which is why `install` is called from the app creator.

use std::path::PathBuf;
use std::sync::mpsc::Sender;

use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send};
use objc2_app_kit::{NSApplication, NSApplicationDelegate};
use objc2_foundation::{NSArray, NSObject, NSObjectProtocol, NSURL};

struct Ivars {
    tx: Sender<Vec<PathBuf>>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements; the class adds no
    // Drop-sensitive state beyond its ivars.
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "DicomBrowserAppDelegate"]
    #[ivars = Ivars]
    struct AppDelegate;

    unsafe impl NSObjectProtocol for AppDelegate {}

    unsafe impl NSApplicationDelegate for AppDelegate {
        #[unsafe(method(application:openURLs:))]
        fn application_open_urls(&self, _app: &NSApplication, urls: &NSArray<NSURL>) {
            let paths: Vec<PathBuf> = urls.iter().filter_map(|u| u.to_file_path()).collect();
            log::info!("[APP] macOS open-documents event: {} file(s)", paths.len());
            if !paths.is_empty() {
                let _ = self.ivars().tx.send(paths);
            }
        }
    }
);

impl AppDelegate {
    fn new(mtm: MainThreadMarker, tx: Sender<Vec<PathBuf>>) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(Ivars { tx });
        // SAFETY: NSObject's designated initialiser.
        unsafe { msg_send![super(this), init] }
    }
}

/// Install the delegate that forwards opened files to `tx`. Call on the main
/// thread, after the event loop is created. Returns false (and does nothing)
/// off the main thread.
pub fn install(tx: Sender<Vec<PathBuf>>) -> bool {
    let Some(mtm) = MainThreadMarker::new() else {
        log::warn!("[APP] macOS open-documents handler not installed: not on the main thread");
        return false;
    };
    let delegate = AppDelegate::new(mtm, tx);
    let app = NSApplication::sharedApplication(mtm);
    app.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
    // NSApplication holds its delegate weakly; this one lives for the process.
    std::mem::forget(delegate);
    true
}
