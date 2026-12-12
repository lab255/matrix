//! Windows specifics: where state lives and whether it can be trusted, Authenticode
//! (WinVerifyTrust), the MSI's identity, msiexec, OS version.
//!
//! State lives in `<install dir>\state`, where `<install dir>` is the Matrix folder under the real
//! Program Files that holds this executable (`…\Matrix\matrix-updater.exe` or
//! `…\Matrix\run\matrix-updater.exe`). Nothing is ever adopted: a directory is either created new
//! with our DACL or verified (owner SYSTEM/Administrators/TrustedInstaller, no write access for
//! anyone else, no reparse points); otherwise `apply` refuses.

use std::ffi::c_void;
use std::fs::File;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::AsRawHandle;
use std::path::{Component, Path, PathBuf};
use std::ptr::null_mut;

use windows_sys::Win32::Foundation::{
    GetLastError, LocalFree, CERT_E_UNTRUSTEDROOT, ERROR_ALREADY_EXISTS, ERROR_SUCCESS, HANDLE, HLOCAL, HWND,
    INVALID_HANDLE_VALUE,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, ConvertStringSidToSidW,
    GetNamedSecurityInfoW, SDDL_REVISION_1, SE_FILE_OBJECT,
};
use windows_sys::Win32::Security::Cryptography::{CertNameToStrW, CERT_X500_NAME_STR, X509_ASN_ENCODING};
use windows_sys::Win32::Security::WinTrust::{
    WTHelperGetProvCertFromChain, WTHelperGetProvSignerFromChain, WTHelperProvDataFromStateData, WinVerifyTrust,
    WINTRUST_ACTION_GENERIC_VERIFY_V2, WINTRUST_DATA, WINTRUST_FILE_INFO, WTD_CHOICE_FILE, WTD_DISABLE_MD2_MD4,
    WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT, WTD_REVOCATION_CHECK_NONE, WTD_REVOKE_NONE, WTD_REVOKE_WHOLECHAIN,
    WTD_STATEACTION_CLOSE, WTD_STATEACTION_VERIFY, WTD_UICONTEXT_EXECUTE, WTD_UI_NONE,
};
use windows_sys::Win32::Security::{
    EqualSid, GetAce, IsWellKnownSid, WinBuiltinAdministratorsSid, WinCreatorOwnerSid, WinLocalSystemSid, ACL,
    DACL_SECURITY_INFORMATION, OWNER_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES,
};
use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
use windows_sys::Win32::System::SystemInformation::{GetSystemDirectoryW, OSVERSIONINFOW};

use crate::KeyKind;

const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
const TRUSTED_INSTALLER: &str = "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464";
/// The fixed UpgradeCode of the Matrix MSI (release/windows/Matrix.wxs).
pub const UPGRADE_CODE: &str = "{0C193F80-ADFB-4A75-8D1B-FAF46E7C8441}";

/// `state\`: SYSTEM and Administrators full control, Users read; not inherited from above.
const STATE_DIR_SDDL: &str = "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)";
/// `state\download\`: SYSTEM and Administrators only.
const PRIVATE_DIR_SDDL: &str = "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";
/// Files written by the updater.
pub const FILE_SDDL: &str = "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;BU)";

/// Rights that let a principal change a file or directory, or what it contains.
const WRITE_RIGHTS: u32 = 0x0000_0002 // FILE_WRITE_DATA / FILE_ADD_FILE
    | 0x0000_0004 // FILE_APPEND_DATA / FILE_ADD_SUBDIRECTORY
    | 0x0000_0010 // FILE_WRITE_EA
    | 0x0000_0040 // FILE_DELETE_CHILD
    | 0x0000_0100 // FILE_WRITE_ATTRIBUTES
    | 0x0001_0000 // DELETE
    | 0x0004_0000 // WRITE_DAC
    | 0x0008_0000 // WRITE_OWNER
    | 0x0200_0000 // MAXIMUM_ALLOWED
    | 0x1000_0000 // GENERIC_ALL
    | 0x4000_0000; // GENERIC_WRITE

fn wide(s: impl AsRef<std::ffi::OsStr>) -> Vec<u16> {
    s.as_ref().encode_wide().chain(std::iter::once(0)).collect()
}

fn last_error() -> String {
    std::io::Error::last_os_error().to_string()
}

/// A security descriptor made from SDDL (freed with LocalFree).
struct Descriptor(PSECURITY_DESCRIPTOR);

impl Descriptor {
    fn from_sddl(sddl: &str) -> Result<Descriptor, String> {
        let mut sd: PSECURITY_DESCRIPTOR = null_mut();
        let w = wide(sddl);
        let ok = unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(w.as_ptr(), SDDL_REVISION_1, &mut sd, null_mut())
        };
        if ok == 0 {
            return Err(format!("bad security descriptor {sddl}: {}", last_error()));
        }
        Ok(Descriptor(sd))
    }

    fn attributes(&self) -> SECURITY_ATTRIBUTES {
        SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: self.0,
            bInheritHandle: 0,
        }
    }
}

impl Drop for Descriptor {
    fn drop(&mut self) {
        unsafe { LocalFree(self.0 as HLOCAL) };
    }
}

/// A SID allocated by ConvertStringSidToSidW.
struct Sid(PSID);

impl Sid {
    fn parse(s: &str) -> Result<Sid, String> {
        let mut sid: PSID = null_mut();
        let w = wide(s);
        if unsafe { ConvertStringSidToSidW(w.as_ptr(), &mut sid) } == 0 {
            return Err(format!("bad SID {s}: {}", last_error()));
        }
        Ok(Sid(sid))
    }
}

impl Drop for Sid {
    fn drop(&mut self) {
        unsafe { LocalFree(self.0 as HLOCAL) };
    }
}

fn sid_text(sid: PSID) -> String {
    let mut p: *mut u16 = null_mut();
    if unsafe { ConvertSidToStringSidW(sid, &mut p) } == 0 || p.is_null() {
        return "(unknown SID)".into();
    }
    let mut n = 0;
    while unsafe { *p.add(n) } != 0 {
        n += 1;
    }
    let s = String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(p, n) });
    unsafe { LocalFree(p as HLOCAL) };
    s
}

/// SYSTEM, Administrators or TrustedInstaller.
fn is_trusted_principal(sid: PSID) -> bool {
    if sid.is_null() {
        return false;
    }
    if unsafe { IsWellKnownSid(sid, WinLocalSystemSid) != 0 || IsWellKnownSid(sid, WinBuiltinAdministratorsSid) != 0 } {
        return true;
    }
    match Sid::parse(TRUSTED_INSTALLER) {
        Ok(ti) => unsafe { EqualSid(sid, ti.0) != 0 },
        Err(_) => false,
    }
}

/// Owner and DACL of a file or directory (the descriptor is freed on drop).
struct Security {
    sd: PSECURITY_DESCRIPTOR,
    owner: PSID,
    dacl: *mut ACL,
}

impl Drop for Security {
    fn drop(&mut self) {
        unsafe { LocalFree(self.sd as HLOCAL) };
    }
}

fn security(path: &Path) -> Result<Security, String> {
    let w = wide(path);
    let mut s = Security { sd: null_mut(), owner: null_mut(), dacl: null_mut() };
    let rc = unsafe {
        GetNamedSecurityInfoW(
            w.as_ptr(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut s.owner,
            null_mut(),
            &mut s.dacl,
            null_mut(),
            &mut s.sd,
        )
    };
    if rc != ERROR_SUCCESS {
        return Err(format!("cannot read the security of {}: error {rc}", path.display()));
    }
    Ok(s)
}

/// True if `path` is owned by SYSTEM, Administrators or TrustedInstaller.
pub fn trusted_owner(path: &Path) -> Result<bool, String> {
    Ok(is_trusted_principal(security(path)?.owner))
}

/// Refuses unless `path` is owned by a trusted principal and no allow entry of its DACL gives
/// anyone else a right to change it (or, through inheritance, what is created in it).
fn check_secured(path: &Path) -> Result<(), String> {
    let s = security(path)?;
    if !is_trusted_principal(s.owner) {
        return Err(format!(
            "{} is owned by {}, not SYSTEM, Administrators or TrustedInstaller; refusing to use it",
            path.display(),
            sid_text(s.owner)
        ));
    }
    if s.dacl.is_null() {
        return Err(format!("{} has no DACL (everyone may write); refusing to use it", path.display()));
    }
    let count = unsafe { (*s.dacl).AceCount } as u32;
    for i in 0..count {
        let mut ace: *mut c_void = null_mut();
        if unsafe { GetAce(s.dacl, i, &mut ace) } == 0 || ace.is_null() {
            return Err(format!("cannot read the DACL of {}: {}", path.display(), last_error()));
        }
        let header = ace as *const u8;
        let ace_type = unsafe { *header };
        match ace_type {
            // ACCESS_ALLOWED_ACE / ACCESS_ALLOWED_CALLBACK_ACE: header(4) mask(4) sid
            0 | 9 => {
                let mask = unsafe { std::ptr::read_unaligned(header.add(4) as *const u32) };
                let sid = unsafe { header.add(8) } as PSID;
                let creator_owner = unsafe { IsWellKnownSid(sid, WinCreatorOwnerSid) != 0 };
                if mask & WRITE_RIGHTS != 0 && !is_trusted_principal(sid) && !creator_owner {
                    return Err(format!(
                        "{} grants write access to {} (mask 0x{mask:08X}); refusing to use it",
                        path.display(),
                        sid_text(sid)
                    ));
                }
            }
            // Deny entries only take rights away.
            1 | 6 | 10 | 12 => {}
            other => {
                return Err(format!(
                    "{} has an access entry of type {other} the updater does not understand; refusing to use it",
                    path.display()
                ))
            }
        }
    }
    Ok(())
}

fn is_reparse_point(path: &Path) -> Result<bool, String> {
    let m = std::fs::symlink_metadata(path).map_err(|e| format!("cannot inspect {}: {e}", path.display()))?;
    Ok(m.file_type().is_symlink() || m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0)
}

fn program_files() -> Result<PathBuf, String> {
    use windows_sys::Win32::System::Com::CoTaskMemFree;
    use windows_sys::Win32::UI::Shell::{FOLDERID_ProgramFiles, SHGetKnownFolderPath};
    let mut p: *mut u16 = null_mut();
    let hr = unsafe { SHGetKnownFolderPath(&FOLDERID_ProgramFiles, 0, null_mut(), &mut p) };
    if hr != 0 || p.is_null() {
        return Err(format!("cannot find the Program Files directory (0x{:08X})", hr as u32));
    }
    let mut n = 0;
    while unsafe { *p.add(n) } != 0 {
        n += 1;
    }
    let s = String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(p, n) });
    unsafe { CoTaskMemFree(p as *const c_void) };
    Ok(PathBuf::from(s))
}

/// The install directory as the running executable's location says (not yet verified).
fn install_dir_unverified() -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| format!("cannot find my own executable: {e}"))?;
    let dir = exe.parent().ok_or("my executable has no directory")?;
    let is_run = dir.file_name().map(|n| n.to_string_lossy().eq_ignore_ascii_case("run")).unwrap_or(false);
    Ok(if is_run { dir.parent().ok_or("my executable's directory has no parent")?.to_path_buf() } else { dir.to_path_buf() })
}

/// `<install dir>\state`, for reading only (`check`); no verification.
pub fn state_dir_unverified() -> Option<PathBuf> {
    install_dir_unverified().ok().map(|d| d.join("state"))
}

fn lower(p: &Path) -> String {
    p.to_string_lossy().to_lowercase()
}

/// The verified install directory: below the real Program Files, reached without reparse points,
/// owned by a trusted principal, writable by no one else.
fn install_dir() -> Result<PathBuf, String> {
    let pf = program_files()?;
    let dir = install_dir_unverified()?;
    // Component-wise, case-insensitive (as Windows paths are): dir = pf \ rel, rel not empty.
    let comp = |c: Component| c.as_os_str().to_string_lossy().to_lowercase();
    let n = pf.components().count();
    let under = dir.components().count() > n && dir.components().take(n).map(comp).eq(pf.components().map(comp));
    if !under {
        return Err(format!(
            "the updater runs from {}, which is not inside {}; refusing to apply",
            dir.display(),
            pf.display()
        ));
    }
    let rel: PathBuf = dir.components().skip(n).collect();
    if rel.components().any(|c| !matches!(c, Component::Normal(_))) {
        return Err(format!("unexpected path {}; refusing to apply", dir.display()));
    }
    // No reparse point anywhere from Program Files down to the install directory.
    let mut p = pf.clone();
    if is_reparse_point(&p)? {
        return Err(format!("{} is a reparse point; refusing to apply", p.display()));
    }
    for c in rel.components() {
        p.push(c);
        if is_reparse_point(&p)? {
            return Err(format!("{} is a reparse point; refusing to apply", p.display()));
        }
    }
    // And the final path agrees: the directory really is where its name says.
    let real_pf = std::fs::canonicalize(&pf).map_err(|e| format!("cannot resolve {}: {e}", pf.display()))?;
    let real_dir = std::fs::canonicalize(&dir).map_err(|e| format!("cannot resolve {}: {e}", dir.display()))?;
    if lower(&real_dir) != lower(&real_pf.join(&rel)) {
        return Err(format!("{} resolves to {}; refusing to apply", dir.display(), real_dir.display()));
    }
    check_secured(&dir)?;
    Ok(dir)
}

/// Creates `path` new with the DACL of `sddl`, or verifies an existing one. Never changes the
/// owner or the DACL of something that already exists.
fn create_or_verify_dir(path: &Path, sddl: &str) -> Result<(), String> {
    use windows_sys::Win32::Storage::FileSystem::CreateDirectoryW;
    let d = Descriptor::from_sddl(sddl)?;
    let sa = d.attributes();
    let w = wide(path);
    if unsafe { CreateDirectoryW(w.as_ptr(), &sa) } == 0 {
        let err = unsafe { GetLastError() };
        if err != ERROR_ALREADY_EXISTS {
            return Err(format!("cannot create {}: {}", path.display(), std::io::Error::from_raw_os_error(err as i32)));
        }
    }
    if is_reparse_point(path)? || !path.is_dir() {
        return Err(format!("{} is not a plain directory; refusing to use it", path.display()));
    }
    check_secured(path)
}

/// The verified `<install dir>\state` directory (created if missing).
pub fn state_dir() -> Result<PathBuf, String> {
    let dir = install_dir()?.join("state");
    create_or_verify_dir(&dir, STATE_DIR_SDDL)?;
    Ok(dir)
}

/// A fresh, empty `<state>\download` only SYSTEM and Administrators can use.
pub fn fresh_private_dir(path: &Path) -> Result<(), String> {
    if std::fs::symlink_metadata(path).is_ok() {
        if is_reparse_point(path)? {
            std::fs::remove_dir(path).or_else(|_| std::fs::remove_file(path))
        } else {
            std::fs::remove_dir_all(path)
        }
        .map_err(|e| format!("cannot clear {}: {e}", path.display()))?;
    }
    use windows_sys::Win32::Storage::FileSystem::CreateDirectoryW;
    let d = Descriptor::from_sddl(PRIVATE_DIR_SDDL)?;
    let sa = d.attributes();
    let w = wide(path);
    if unsafe { CreateDirectoryW(w.as_ptr(), &sa) } == 0 {
        return Err(format!("cannot create {}: {}", path.display(), last_error()));
    }
    Ok(())
}

/// Opens `path` for reading while denying everyone else write and delete access, so the bytes
/// cannot change (or the file be replaced) for as long as the handle is open.
pub fn open_locked(path: &Path) -> Result<File, String> {
    std::fs::OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ)
        .open(path)
        .map_err(|e| format!("cannot open {} exclusively: {e}", path.display()))
}

/// An exclusive lock file: the second process to ask gets an error until the first exits.
pub fn exclusive_lock(path: &Path) -> Result<File, String> {
    std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .share_mode(0)
        .open(path)
        .map_err(|e| {
            if e.raw_os_error() == Some(32) {
                "another matrix-updater apply is running".to_string()
            } else {
                format!("cannot open {}: {e}", path.display())
            }
        })
}

/// Writes `bytes` to `path` through a new temporary file created with the DACL of `sddl`, then
/// renames it over `path`, so the result always carries our DACL and our ownership.
pub fn write_file_replacing(path: &Path, bytes: &[u8], sddl: &str) -> Result<(), String> {
    use std::io::Write;
    use std::os::windows::io::FromRawHandle;
    use windows_sys::Win32::Foundation::GENERIC_WRITE;
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, MoveFileExW, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };
    let tmp = path.with_extension("tmp");
    let _ = std::fs::remove_file(&tmp);
    let d = Descriptor::from_sddl(sddl)?;
    let sa = d.attributes();
    {
        let w = wide(&tmp);
        let h = unsafe { CreateFileW(w.as_ptr(), GENERIC_WRITE, 0, &sa, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, null_mut()) };
        if h == INVALID_HANDLE_VALUE {
            return Err(format!("cannot create {}: {}", tmp.display(), last_error()));
        }
        // The File owns the handle from here on and closes it.
        let mut f = unsafe { File::from_raw_handle(h as _) };
        f.write_all(bytes).and_then(|_| f.sync_all()).map_err(|e| format!("cannot write {}: {e}", tmp.display()))?;
    }
    let (from, to) = (wide(&tmp), wide(path));
    if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) } == 0 {
        let e = last_error();
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot replace {}: {e}", path.display()));
    }
    Ok(())
}

/// True if `path` exists and is a reparse point (symlink, junction…).
pub fn reparse_point(path: &Path) -> bool {
    is_reparse_point(path).unwrap_or(false)
}

/// `major.minor.build` of the running Windows (RtlGetVersion does not lie about the version).
pub fn os_version() -> Option<String> {
    use windows_sys::Wdk::System::SystemServices::RtlGetVersion;
    let mut info: OSVERSIONINFOW = unsafe { std::mem::zeroed() };
    info.dwOSVersionInfoSize = std::mem::size_of::<OSVERSIONINFOW>() as u32;
    let status = unsafe { RtlGetVersion(&mut info) };
    (status == 0).then(|| format!("{}.{}.{}", info.dwMajorVersion, info.dwMinorVersion, info.dwBuildNumber))
}

/// The outcome of WinVerifyTrust for one file and its leaf signer certificate.
struct Signer {
    /// WinVerifyTrust's result (0 = trusted).
    status: i32,
    /// DER of the signer certificate's subject name.
    subject: Vec<u8>,
    subject_text: String,
    /// SHA-256 of the whole signer certificate.
    thumbprint: Vec<u8>,
}

/// WinVerifyTrust on `path`; with `handle`, the provider reads the file through that handle.
fn authenticode(path: &Path, handle: Option<HANDLE>, check_revocation: bool) -> Result<Signer, String> {
    use sha2::{Digest, Sha256};
    let w = wide(path);
    let mut file = WINTRUST_FILE_INFO {
        cbStruct: std::mem::size_of::<WINTRUST_FILE_INFO>() as u32,
        pcwszFilePath: w.as_ptr(),
        hFile: handle.unwrap_or(null_mut()),
        pgKnownSubject: null_mut(),
    };
    let mut data: WINTRUST_DATA = unsafe { std::mem::zeroed() };
    data.cbStruct = std::mem::size_of::<WINTRUST_DATA>() as u32;
    data.dwUIChoice = WTD_UI_NONE;
    data.dwUnionChoice = WTD_CHOICE_FILE;
    data.Anonymous.pFile = &mut file;
    data.dwStateAction = WTD_STATEACTION_VERIFY;
    data.dwUIContext = WTD_UICONTEXT_EXECUTE;
    if check_revocation {
        data.fdwRevocationChecks = WTD_REVOKE_WHOLECHAIN;
        data.dwProvFlags = WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT | WTD_DISABLE_MD2_MD4;
    } else {
        data.fdwRevocationChecks = WTD_REVOKE_NONE;
        data.dwProvFlags = WTD_REVOCATION_CHECK_NONE | WTD_DISABLE_MD2_MD4;
    }
    let mut action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    let status = unsafe {
        WinVerifyTrust(INVALID_HANDLE_VALUE as HWND, &mut action, &mut data as *mut WINTRUST_DATA as *mut c_void)
    };

    // Read the leaf signer certificate while the state is open.
    let mut result = Err(format!("{} has no Authenticode signer (0x{:08X})", path.display(), status as u32));
    unsafe {
        let prov = WTHelperProvDataFromStateData(data.hWVTStateData);
        if !prov.is_null() {
            let sgnr = WTHelperGetProvSignerFromChain(prov, 0, 0, 0);
            if !sgnr.is_null() {
                let cert = WTHelperGetProvCertFromChain(sgnr, 0);
                if !cert.is_null() && !(*cert).pCert.is_null() {
                    let ctx = &*(*cert).pCert;
                    let der = std::slice::from_raw_parts(ctx.pbCertEncoded, ctx.cbCertEncoded as usize);
                    let info = &*ctx.pCertInfo;
                    let subject = std::slice::from_raw_parts(info.Subject.pbData, info.Subject.cbData as usize).to_vec();
                    let mut buf = [0u16; 1024];
                    let n = CertNameToStrW(X509_ASN_ENCODING, &info.Subject, CERT_X500_NAME_STR, buf.as_mut_ptr(), buf.len() as u32);
                    let subject_text = String::from_utf16_lossy(&buf[..(n as usize).saturating_sub(1)]);
                    result = Ok(Signer { status, subject, subject_text, thumbprint: Sha256::digest(der).to_vec() });
                }
            }
        }
    }
    data.dwStateAction = WTD_STATEACTION_CLOSE;
    unsafe { WinVerifyTrust(INVALID_HANDLE_VALUE as HWND, &mut action, &mut data as *mut WINTRUST_DATA as *mut c_void) };
    result
}

fn describe(status: i32) -> String {
    format!("0x{:08X}", status as u32)
}

/// The downloaded MSI (read through `msi_handle`, which denies writers) must carry a valid
/// Authenticode signature from the same signer as this very `matrix-updater.exe`. Release builds:
/// both chains fully trusted (revocation checked) and the same signer subject. Development builds:
/// a self-signed chain whose root is not trusted is accepted when the signer certificate is the
/// very same one (SHA-256 thumbprint) as the updater's.
pub fn check_same_signer(msi: &Path, msi_handle: &File, kind: KeyKind) -> Result<(), String> {
    let me = std::env::current_exe().map_err(|e| format!("cannot find my own executable: {e}"))?;
    let release = kind == KeyKind::Release;
    let own = authenticode(&me, None, release).map_err(|e| format!("the updater itself is not signed: {e}"))?;
    let new = authenticode(msi, Some(msi_handle.as_raw_handle() as HANDLE), release)?;
    let acceptable = |s: i32| s == 0 || (!release && s == CERT_E_UNTRUSTEDROOT);
    if !acceptable(own.status) {
        return Err(format!("the updater's own signature is not valid ({})", describe(own.status)));
    }
    if !acceptable(new.status) {
        return Err(format!("{} signature is not valid ({})", msi.display(), describe(new.status)));
    }
    if own.status == 0 && new.status == 0 {
        if own.subject != new.subject {
            return Err(format!(
                "{} is signed by {:?}, the updater by {:?}",
                msi.display(),
                new.subject_text,
                own.subject_text
            ));
        }
    } else if own.thumbprint != new.thumbprint {
        return Err(format!(
            "{} is signed by another certificate than the updater (untrusted root, development build)",
            msi.display()
        ));
    }
    Ok(())
}

/// An MSI handle, closed on drop.
struct Msi(u32);

impl Drop for Msi {
    fn drop(&mut self) {
        use windows_sys::Win32::System::ApplicationInstallationAndServicing::MsiCloseHandle;
        if self.0 != 0 {
            unsafe { MsiCloseHandle(self.0) };
        }
    }
}

fn msi_property(db: &Msi, name: &str) -> Result<Option<String>, String> {
    use windows_sys::Win32::System::ApplicationInstallationAndServicing::{
        MsiDatabaseOpenViewW, MsiRecordGetStringW, MsiViewExecute, MsiViewFetch,
    };
    const ERROR_NO_MORE_ITEMS: u32 = 259;
    const ERROR_MORE_DATA: u32 = 234;
    // `name` is one of our constants; no quoting issues.
    let q = wide(format!("SELECT `Value` FROM `Property` WHERE `Property` = '{name}'"));
    let mut view = Msi(0);
    let rc = unsafe { MsiDatabaseOpenViewW(db.0, q.as_ptr(), &mut view.0) };
    if rc != 0 {
        return Err(format!("cannot query the MSI's Property table: error {rc}"));
    }
    let rc = unsafe { MsiViewExecute(view.0, 0) };
    if rc != 0 {
        return Err(format!("cannot query the MSI's Property table: error {rc}"));
    }
    let mut rec = Msi(0);
    match unsafe { MsiViewFetch(view.0, &mut rec.0) } {
        0 => {}
        ERROR_NO_MORE_ITEMS => return Ok(None),
        rc => return Err(format!("cannot read the MSI's {name}: error {rc}")),
    }
    let mut buf = vec![0u16; 256];
    loop {
        let mut len = buf.len() as u32;
        match unsafe { MsiRecordGetStringW(rec.0, 1, buf.as_mut_ptr(), &mut len) } {
            0 => return Ok(Some(String::from_utf16_lossy(&buf[..len as usize]))),
            ERROR_MORE_DATA => buf = vec![0u16; len as usize + 1],
            rc => return Err(format!("cannot read the MSI's {name}: error {rc}")),
        }
    }
}

/// The MSI must be Matrix (fixed UpgradeCode) at exactly the version the decision chose.
pub fn check_msi_identity(msi: &Path, version: &str) -> Result<(), String> {
    use windows_sys::Win32::System::ApplicationInstallationAndServicing::{MsiOpenDatabaseW, MSIDBOPEN_READONLY};
    let w = wide(msi);
    let mut db = Msi(0);
    let rc = unsafe { MsiOpenDatabaseW(w.as_ptr(), MSIDBOPEN_READONLY, &mut db.0) };
    if rc != 0 {
        return Err(format!("{} is not a readable MSI database (error {rc})", msi.display()));
    }
    let upgrade = msi_property(&db, "UpgradeCode")?.unwrap_or_default();
    if !upgrade.trim_matches(|c| c == '{' || c == '}').eq_ignore_ascii_case(UPGRADE_CODE.trim_matches(|c| c == '{' || c == '}')) {
        return Err(format!("{} has UpgradeCode {upgrade:?}, not Matrix's {UPGRADE_CODE}", msi.display()));
    }
    let product_version = msi_property(&db, "ProductVersion")?.unwrap_or_default();
    let name = msi_property(&db, "ProductName")?.unwrap_or_default();
    let same = matches!(
        (matrix_update::Version::parse(&product_version), matrix_update::Version::parse(version)),
        (Ok(a), Ok(b)) if a == b
    );
    if !same {
        return Err(format!(
            "{} is {name:?} version {product_version:?}, but the manifest offers {version}",
            msi.display()
        ));
    }
    Ok(())
}

/// Runs `msiexec /i <file> /qn /norestart` and returns its exit code.
pub fn run_msiexec(msi: &Path) -> Result<i32, String> {
    let mut buf = [0u16; 260];
    let n = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), buf.len() as u32) } as usize;
    if n == 0 || n >= buf.len() {
        return Err(format!("cannot find the system directory: {}", last_error()));
    }
    let msiexec = PathBuf::from(String::from_utf16_lossy(&buf[..n])).join("msiexec.exe");
    let status = std::process::Command::new(&msiexec)
        .arg("/i")
        .arg(msi)
        .args(["/qn", "/norestart"])
        .status()
        .map_err(|e| format!("cannot run {}: {e}", msiexec.display()))?;
    status.code().ok_or_else(|| "msiexec ended without an exit code".to_string())
}
