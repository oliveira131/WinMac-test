//! Skip playback of the supported build's opening movie.

use std::ffi::c_void;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};

use winmac_loader::{LoadedImage, detour};

use crate::code_sites::{Site, compare_mapped, on_if_asked};

// The loading renderer's mode and its read of that mode. The game switches
// to mode 2 to play the opening movie.
const LOADING_MODE: u32 = 0x745_3ED0;
const OPENING_MODE: u8 = 2;
const READ_MODE: Site = Site {
    rva: 0x4FD_1B2E,
    bytes: &[0x8B, 0x2D, 0x9C, 0x23, 0x48, 0x02],
};

// BinkRegisterFrameBuffers at the end of playback setup. Seeking needs
// these buffers. The title decides when playback has finished.
const REGISTER: u32 = 0x442_F9B8;
const REGISTER_CALL: [u8; 6] = [0xFF, 0x15, 0x62, 0x48, 0x36, 0x02];
const REGISTER_SLOT: u32 = 0x679_4220;
const BINK: &str = "bink2scarlett.dll";

type RegisterBuffers = unsafe extern "system" fn(*mut u32, *mut c_void);
type SeekFrame = unsafe extern "system" fn(*mut u32, u32, u32);
static IMPORTS: OnceLock<(RegisterBuffers, SeekFrame)> = OnceLock::new();
static SOUGHT: AtomicBool = AtomicBool::new(false);

unsafe extern "system" fn register_and_seek(movie: *mut u32, buffers: *mut c_void) {
    let &(register, seek) = IMPORTS.get().expect("Bink imports set before patching");
    // SAFETY: these are the arguments at the original call to register.
    unsafe { register(movie, buffers) };
    if movie.is_null() || SOUGHT.swap(true, Ordering::Relaxed) {
        return;
    }

    // SAFETY: the live Bink handle starts with width, height, total frames,
    // and current frame. The title has supplied its playback buffers.
    let last = unsafe { movie.add(2).read() };
    if last > 1 {
        // SAFETY: the live movie and the destination frame within it.
        unsafe { seek(movie, last, 0) };
        let frame = unsafe { movie.add(3).read() };
        tracing::info!(frame, last, "skip intro: sought to the last frame");
    }
}

fn skip_during_boot(mode: usize, slot: usize) -> Vec<u8> {
    let mut code = vec![0x48, 0xB8]; // mov rax, mode
    code.extend_from_slice(&(mode as u64).to_le_bytes());
    code.extend_from_slice(&[
        0x83, 0x38, OPENING_MODE, // cmp dword ptr [rax], opening mode
        0x75, 0x0C,              // jne register
        0x48, 0xB8,              // mov rax, register_and_seek
    ]);
    code.extend_from_slice(&(register_and_seek as *const () as u64).to_le_bytes());
    code.extend_from_slice(&[0xFF, 0xE0, 0x48, 0xB8]); // jmp rax; register: mov rax, slot
    code.extend_from_slice(&(slot as u64).to_le_bytes());
    code.extend_from_slice(&[0xFF, 0x20]); // jmp qword ptr [rax]
    code
}

/// Installs the playback check before the title starts.
///
/// # Safety
/// The imports of `image` are bound and no title thread runs yet.
pub(super) unsafe fn install(image: &LoadedImage) {
    if !on_if_asked(std::env::var("WINMAC_SKIP_INTRO").ok().as_deref()) {
        return;
    }

    let result = (|| -> Result<(), String> {
        let base = image.base();
        let size = image.info().size_of_image as usize;
        image.code_address(READ_MODE.rva as u32).map_err(|e| e.to_string())?;
        let call = image.code_address(REGISTER).map_err(|e| e.to_string())?;
        if LOADING_MODE as usize + size_of::<u32>() > size {
            return Err("the loading mode is outside the title image".into());
        }
        // SAFETY: inside the title's code section, before title threads start.
        unsafe { compare_mapped(base, size, &[READ_MODE]) }?;
        let Some((REGISTER_SLOT, register)) = image.bound_import(BINK, "BinkRegisterFrameBuffers")
            .filter(|&(_, address)| address != 0) else {
            return Err("Bink frame buffer registration is not where expected".into());
        };
        let Some((_, seek)) = image.bound_import(BINK, "BinkGoto")
            .filter(|&(_, address)| address != 0) else {
            return Err("Bink seek is unavailable".into());
        };
        // SAFETY: these exact imports are bound to the Bink routines above.
        let imports = unsafe {
            (std::mem::transmute::<usize, RegisterBuffers>(register),
             std::mem::transmute::<usize, SeekFrame>(seek))
        };
        IMPORTS.set(imports).map_err(|_| "intro skipping is already installed")?;
        let code = skip_during_boot(base + LOADING_MODE as usize, base + REGISTER_SLOT as usize);
        // SAFETY: call_stub compares the original indirect call before replacing it.
        unsafe { detour::call_stub(call, &REGISTER_CALL, &code) }.map_err(|e| e.to_string())
    })();

    match result {
        Ok(()) => println!("skip intro     on (WINMAC_SKIP_INTRO=1)"),
        Err(why) => tracing::warn!(%why, "skip intro unavailable for this title"),
    }
}
