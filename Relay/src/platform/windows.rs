//! Windows.
//!
//! Every system call here goes through `windows-sys`. The user is the SID in this process's
//! token: files only this user can read carry a security descriptor that names that SID alone
//! from the moment they exist, and the Rex server is trusted only when its process runs as it.

use super::{Birth, Invocation, Os, Process, SocketCheck};
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Path, PathBuf};
use std::ptr::{null, null_mut};
use std::sync::OnceLock;
use std::time::Duration;
use windows_sys::Win32::Foundation::{
    LocalFree, ERROR_ACCESS_DENIED, ERROR_PIPE_BUSY, ERROR_SUCCESS, GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE, WAIT_TIMEOUT,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, GetSecurityInfo, SetSecurityInfo,
    SDDL_REVISION_1, SE_FILE_OBJECT, SE_KERNEL_OBJECT,
};
use windows_sys::Win32::Security::{
    GetAce, GetAclInformation, GetLengthSid, GetSecurityDescriptorDacl, GetTokenInformation, IsValidSid, TokenUser, ACE_HEADER, ACL,
    ACL_SIZE_INFORMATION, AclSizeInformation, DACL_SECURITY_INFORMATION, INHERIT_ONLY_ACE, OWNER_SECURITY_INFORMATION,
    PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER,
};
use windows_sys::Win32::Storage::FileSystem::{
    CreateDirectoryW, CreateFileW, GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION, CREATE_NEW, FILE_ATTRIBUTE_DIRECTORY,
    FILE_ATTRIBUTE_NORMAL, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_READ_ATTRIBUTES,
    FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_ALWAYS, OPEN_EXISTING, READ_CONTROL, SECURITY_IDENTIFICATION, WRITE_DAC,
};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, OpenProcessToken, QueryFullProcessImageNameW, WaitForSingleObject, PROCESS_QUERY_LIMITED_INFORMATION,
    PROCESS_SYNCHRONIZE,
};

/// The system this program was built for.
pub const OS: Os = Os::Windows;

// MARK: The user

/// How this program names a user: the last part of the SID (its relative id, 1001 for the
/// first local account). It only ever stands for this process's own user; checks that need
/// the whole SID (a file's owner, the Rex server) compare the whole SID, here.
pub type UserId = u32;

/// The `uid` of a process whose user is not this one, or can't be read.
pub const OTHER_USER: UserId = u32::MAX;

/// The SID of this process's user, as the token holds it. None only when the token can't be
/// read, which leaves every check that needs it refusing.
fn own_sid() -> Option<&'static [u8]> {
    static SID: OnceLock<Option<Vec<u8>>> = OnceLock::new();
    // Safe: the pseudo handle of this process needs no closing and is always valid.
    SID.get_or_init(|| token_sid(unsafe { GetCurrentProcess() })).as_deref()
}

/// The user SID of the process behind `process`, which has to allow querying its token.
fn token_sid(process: HANDLE) -> Option<Vec<u8>> {
    let mut token: HANDLE = null_mut();
    // Safe: `token` is ours to write; it is closed by the OwnedHandle below.
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
        return None;
    }
    // Safe: OpenProcessToken gave a handle that nothing else owns.
    let token = unsafe { OwnedHandle::from_raw_handle(token) };
    let mut len = 0u32;
    // Safe: asks for the size only.
    unsafe { GetTokenInformation(token.as_raw_handle(), TokenUser, null_mut(), 0, &mut len) };
    if len == 0 {
        return None;
    }
    // u64s, for the alignment TOKEN_USER needs.
    let mut buf = vec![0u64; (len as usize).div_ceil(8)];
    // Safe: the buffer holds `len` bytes.
    if unsafe { GetTokenInformation(token.as_raw_handle(), TokenUser, buf.as_mut_ptr().cast(), len, &mut len) } == 0 {
        return None;
    }
    // Safe: the call wrote a TOKEN_USER at the start of the buffer, and its SID points into it.
    let sid = unsafe { &*(buf.as_ptr() as *const TOKEN_USER) }.User.Sid;
    sid_bytes(sid)
}

/// The bytes of the SID at `sid`.
fn sid_bytes(sid: PSID) -> Option<Vec<u8>> {
    // Safe: IsValidSid looks at the SID before its length is trusted.
    if sid.is_null() || unsafe { IsValidSid(sid) } == 0 {
        return None;
    }
    // Safe: a valid SID is GetLengthSid bytes long.
    Some(unsafe { std::slice::from_raw_parts(sid as *const u8, GetLengthSid(sid) as usize) }.to_vec())
}

/// A SID in its text form, `S-1-5-21-…`.
fn sid_text(sid: &[u8]) -> Option<String> {
    let mut text: *mut u16 = null_mut();
    // Safe: the SID is valid (it came from sid_bytes); the text is freed below.
    if unsafe { ConvertSidToStringSidW(sid.as_ptr() as PSID, &mut text) } == 0 {
        return None;
    }
    // Safe: the call gave a string ending in NUL.
    let s = unsafe { wide_text(text) };
    // Safe: the string was allocated with LocalAlloc.
    unsafe { LocalFree(text.cast()) };
    s.into_string().ok()
}

/// This user's SID as text: what names Rex's default pipe, `rex-<SID>`.
pub fn user_sid() -> Option<String> {
    sid_text(own_sid()?)
}

/// The user this process runs as.
pub fn user_id() -> UserId {
    own_sid().map_or(OTHER_USER - 1, relative_id)
}

/// The last sub-authority of a SID: its last four bytes.
fn relative_id(sid: &[u8]) -> UserId {
    sid.len().checked_sub(4).and_then(|at| sid[at..].try_into().ok()).map_or(OTHER_USER - 1, u32::from_le_bytes)
}

/// The SIDs that may open a private file besides its user, as root can on a Unix system:
/// the system (`S-1-5-18`) and the administrators (`S-1-5-32-544`). A file in the user's
/// own profile has both by default.
const SYSTEM_SID: [u8; 12] = [1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0];
const ADMINS_SID: [u8; 16] = [1, 2, 0, 0, 0, 0, 0, 5, 32, 0, 0, 0, 0x20, 2, 0, 0];

// MARK: Text

/// `s` as a NUL-terminated UTF-16 string.
fn wide(s: &OsStr) -> Vec<u16> {
    s.encode_wide().chain(Some(0)).collect()
}

/// The NUL-terminated UTF-16 string at `p`.
///
/// Safety: `p` points to such a string.
unsafe fn wide_text(p: *const u16) -> OsString {
    let mut len = 0;
    while *p.add(len) != 0 {
        len += 1;
    }
    OsString::from_wide(std::slice::from_raw_parts(p, len))
}

// MARK: Files only this user can read

/// A security descriptor built from SDDL, freed when dropped.
struct Descriptor(PSECURITY_DESCRIPTOR);

impl Drop for Descriptor {
    fn drop(&mut self) {
        // Safe: the descriptor was allocated with LocalAlloc and nothing else holds it.
        unsafe { LocalFree(self.0) };
    }
}

/// What makes a file or folder this user's alone: this user owns it, and its access list,
/// which takes nothing from the folder it is in, lets this user and no one else in. A
/// folder's entry goes on to what is made in it.
fn private_descriptor(folder: bool) -> std::io::Result<Descriptor> {
    let sid = own_sid().and_then(sid_text).ok_or_else(|| std::io::Error::other("this user's SID can't be read"))?;
    let inherit = if folder { "OICI" } else { "" };
    descriptor(&format!("O:{sid}D:P(A;{inherit};FA;;;{sid})"))
}

/// The security descriptor that `sddl` writes.
fn descriptor(sddl: &str) -> std::io::Result<Descriptor> {
    let sddl = wide(OsStr::new(sddl));
    let mut sd: PSECURITY_DESCRIPTOR = null_mut();
    // Safe: the text ends in NUL and `sd` is ours to write; Descriptor frees it.
    if unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut sd, null_mut()) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(Descriptor(sd))
}

/// Opens `path` for writing with `disposition`; a file it makes is private from the moment it
/// exists.
fn open_with(path: &Path, disposition: u32) -> std::io::Result<File> {
    let sd = private_descriptor(false)?;
    let attributes = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: 0 };
    let name = wide(path.as_os_str());
    // Safe: the name ends in NUL; the attributes and the descriptor outlive the call.
    let handle = unsafe {
        CreateFileW(name.as_ptr(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, &attributes, disposition, FILE_ATTRIBUTE_NORMAL, null_mut())
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(std::io::Error::last_os_error());
    }
    // Safe: CreateFileW gave a handle that nothing else owns.
    Ok(unsafe { File::from_raw_handle(handle) })
}

/// A new file at `path` that only this user can read from the moment it exists, open for
/// writing. It fails when something has that name already: nothing is written over or through.
pub fn create_private(path: &Path) -> std::io::Result<File> {
    open_with(path, CREATE_NEW)
}

/// The file at `path`, open for writing with what it holds left as it is. When it is not
/// there it is made, for this user only.
pub fn open_private(path: &Path) -> std::io::Result<File> {
    open_with(path, OPEN_ALWAYS)
}

/// Writes `path` through a temporary file beside it (`<name>.json.tmp`) that only this user
/// can read from the moment it exists, then renames it into place: a reader sees the old file
/// or the whole new one. `fill` writes what the file holds.
pub fn write_private_with(path: &Path, fill: impl FnOnce(&mut File) -> std::io::Result<()>) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        make_dir(dir)?;
    }
    let tmp = path.with_extension("json.tmp");
    let _ = std::fs::remove_file(&tmp);
    let mut f = create_private(&tmp)?;
    fill(&mut f)?;
    f.sync_all()?;
    drop(f);
    rename(&tmp, path)
}

/// Renames `from` over `to`. A virus scanner or an indexer may hold `to` open for a moment
/// without sharing its deletion, which refuses the rename: it is tried again a few times.
fn rename(from: &Path, to: &Path) -> std::io::Result<()> {
    let mut tries = 0;
    loop {
        match std::fs::rename(from, to) {
            Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied && tries < 10 => {
                tries += 1;
                std::thread::sleep(Duration::from_millis(20));
            }
            done => return done,
        }
    }
}

/// `write_private_with` for bytes the caller already has.
pub fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    write_private_with(path, |f| f.write_all(data))
}

/// Takes the file at `path` away from everyone but this user: this user owns it, and its
/// access list becomes this user's alone and no longer takes anything from its folder. Beacon
/// itself tightens a file as it reads it (`open_secret`).
#[cfg(test)]
pub fn make_private(path: &Path) -> std::io::Result<()> {
    use windows_sys::Win32::Security::Authorization::SetNamedSecurityInfoW;
    use windows_sys::Win32::Security::GetSecurityDescriptorOwner;
    let sd = private_descriptor(false)?;
    let (mut present, mut defaulted, mut dacl, mut owner) = (0, 0, null_mut::<ACL>(), null_mut());
    // Safe: the descriptor is valid; the owner and the list point into it, which lives to the end.
    let read = unsafe { GetSecurityDescriptorDacl(sd.0, &mut present, &mut dacl, &mut defaulted) != 0 && GetSecurityDescriptorOwner(sd.0, &mut owner, &mut defaulted) != 0 };
    if !read || present == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let name = wide(path.as_os_str());
    let what = OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION;
    // Safe: the name ends in NUL; the owner and the list are valid.
    match unsafe { SetNamedSecurityInfoW(name.as_ptr(), SE_FILE_OBJECT, what, owner, null_mut(), dacl, null()) } {
        ERROR_SUCCESS => Ok(()),
        e => Err(std::io::Error::from_raw_os_error(e as i32)),
    }
}

/// Windows runs a file by its name, not by a mode: there is nothing to change.
pub fn make_executable(_path: &Path) -> std::io::Result<()> {
    Ok(())
}

/// How long `move_file` keeps trying a move that another program holds up.
const MOVE_PATIENCE: Duration = Duration::from_secs(5);

/// Gives the file `from` the name `to` on the same volume, in one step, written through to the
/// disk before this returns (`MoveFileExW`, `MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH`).
/// A running program's file may be moved so; a file that is open without delete sharing may
/// not, and neither may `to` be one. Callers make sure `to` is not there. A virus scanner or
/// the search indexer may hold a new file open for a moment: a move refused for sharing is
/// tried again for up to `MOVE_PATIENCE`.
pub fn move_file(from: &Path, to: &Path) -> std::io::Result<()> {
    use windows_sys::Win32::Foundation::{ERROR_LOCK_VIOLATION, ERROR_SHARING_VIOLATION};
    use windows_sys::Win32::Storage::FileSystem::{MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH};
    let (from_w, to_w) = (wide(from.as_os_str()), wide(to.as_os_str()));
    let end = std::time::Instant::now() + MOVE_PATIENCE;
    loop {
        // Safe: both names end in NUL and outlive the call.
        if unsafe { MoveFileExW(from_w.as_ptr(), to_w.as_ptr(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) } != 0 {
            return Ok(());
        }
        let e = std::io::Error::last_os_error();
        let held = [ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION, ERROR_ACCESS_DENIED].map(|c| c as i32).contains(&e.raw_os_error().unwrap_or(0));
        if !held || std::time::Instant::now() >= end || !from.exists() {
            return Err(e);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// Gives the file `from` the name `to` in one step, replacing the file called `to` if there is
/// one, so that `to` names one file or the other at every moment (`MoveFileExW`, replace and
/// write-through). Windows refuses to replace the file of a program that runs
/// (`ERROR_ACCESS_DENIED`): that comes back at once, for the caller to move that file aside
/// first. A move refused for sharing (a virus scanner or the indexer holding either file for
/// a moment) is tried again for up to `MOVE_PATIENCE`.
pub fn replace_file(from: &Path, to: &Path) -> std::io::Result<()> {
    use windows_sys::Win32::Foundation::{ERROR_LOCK_VIOLATION, ERROR_SHARING_VIOLATION};
    use windows_sys::Win32::Storage::FileSystem::{MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH};
    let (from_w, to_w) = (wide(from.as_os_str()), wide(to.as_os_str()));
    let end = std::time::Instant::now() + MOVE_PATIENCE;
    loop {
        // Safe: both names end in NUL and outlive the call.
        if unsafe { MoveFileExW(from_w.as_ptr(), to_w.as_ptr(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) } != 0 {
            return Ok(());
        }
        let e = std::io::Error::last_os_error();
        let held = [ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION].map(|c| c as i32).contains(&e.raw_os_error().unwrap_or(0));
        if !held || std::time::Instant::now() >= end {
            return Err(e);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// A new file for another program's folder, which gives it its rights.
pub fn create_beside(path: &Path) -> std::io::Result<File> {
    std::fs::OpenOptions::new().write(true).create_new(true).open(path)
}

/// Puts the file `from` in the place of `to`, which has to be there, in one step. It keeps who may
/// open `to` (`ReplaceFileW`).
pub fn swap_file(from: &Path, to: &Path) -> std::io::Result<()> {
    use windows_sys::Win32::Storage::FileSystem::ReplaceFileW;
    let (from_w, to_w) = (wide(from.as_os_str()), wide(to.as_os_str()));
    // Safe: both names end in NUL and outlive the call; the other pointers may be null.
    if unsafe { ReplaceFileW(to_w.as_ptr(), from_w.as_ptr(), null_mut(), 0, null_mut(), null_mut()) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// A file's readers come from its folder on Windows: there is nothing to change.
#[cfg(test)]
pub fn make_readable(_file: &File) -> std::io::Result<()> {
    Ok(())
}

/// The log at `path`, open for adding to its end. It is private through its folder, whose
/// access list is this user's alone (`create_state_dir`).
pub fn open_log(path: &Path) -> std::io::Result<File> {
    std::fs::OpenOptions::new().create(true).append(true).open(path)
}

/// A new folder at `path` that only this user can open, and whatever is made in it after.
/// Its parent has to be there.
pub fn create_private_dir(path: &Path) -> std::io::Result<()> {
    let sd = private_descriptor(true)?;
    let attributes = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: 0 };
    let name = wide(path.as_os_str());
    // Safe: the name ends in NUL; the attributes and the descriptor outlive the call.
    if unsafe { CreateDirectoryW(name.as_ptr(), &attributes) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// The folder at `path` for Beacon's state, with the folders above it, this user's alone
/// before anything in it is read. One that is made here is private from the moment it exists
/// (`create_private_dir`), and so is everything made in it after. One that is there already
/// has to be a real folder, not a link or another reparse point, that this user owns, or the
/// administrators (`refusal`); any other is refused and left as it is, as a file of
/// another user's is refused on every system. Its access list then becomes this user's
/// alone and takes nothing from the folder above: what someone else could do in it before
/// ends here. A file already in it keeps any entries of its own, so each file that holds a
/// secret is checked and tightened as it is read (`open_secret`). Everything is checked and
/// changed through one handle to the folder itself, so a link put in its place meanwhile is
/// not followed.
pub fn create_state_dir(path: &Path) -> std::io::Result<()> {
    match open_dir(path) {
        Ok(dir) => protect(dir.as_raw_handle(), true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            match create_private_dir(path) {
                // Made meanwhile by another process: checked as any that was there.
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => protect(open_dir(path)?.as_raw_handle(), true),
                done => done,
            }
        }
        Err(e) => Err(e),
    }
}

/// The folder at `path` for a private file, with the folders above it: one that is made here
/// is this user's alone (`create_private_dir`); one that is there already is left as it is.
/// The state folder itself is checked by `create_state_dir` before anything is read from it.
fn make_dir(path: &Path) -> std::io::Result<()> {
    if path.is_dir() {
        return Ok(());
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    match create_private_dir(path) {
        // Made meanwhile by another process.
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists && path.is_dir() => Ok(()),
        done => done,
    }
}

/// What is at `path` itself, a link not followed, open to read its attributes and security
/// and to change its access list.
fn open_dir(path: &Path) -> std::io::Result<OwnedHandle> {
    let name = wide(path.as_os_str());
    // Safe: the name ends in NUL; no security attributes are passed.
    let handle = unsafe {
        CreateFileW(
            name.as_ptr(),
            READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(std::io::Error::last_os_error());
    }
    // Safe: CreateFileW gave a handle that nothing else owns.
    Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
}

/// Whether the state folder at `path` is as `create_state_dir` leaves it, for `doctor`, which
/// changes nothing: a real folder that this user or the administrators own, which no one but
/// this user, the system and the administrators can open. Ok(false) when it is not there;
/// otherwise the error says what is wrong.
pub fn check_state_dir(path: &Path) -> Result<bool, String> {
    let name = wide(path.as_os_str());
    // Safe: the name ends in NUL; no security attributes are passed.
    let handle = unsafe {
        CreateFileW(
            name.as_ptr(),
            READ_CONTROL | FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        let e = std::io::Error::last_os_error();
        return if e.kind() == std::io::ErrorKind::NotFound { Ok(false) } else { Err(e.to_string()) };
    }
    // Safe: CreateFileW gave a handle that nothing else owns.
    let dir = unsafe { OwnedHandle::from_raw_handle(handle) };
    let me = own_sid().ok_or("this user's SID can't be read")?;
    // Safe: all zeros is a valid value of this plain struct.
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    // Safe: the handle is open and the struct is ours to write.
    if unsafe { GetFileInformationByHandle(dir.as_raw_handle(), &mut info) } == 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    let (mut owner, mut dacl, mut sd): (PSID, *mut ACL, PSECURITY_DESCRIPTOR) = (null_mut(), null_mut(), null_mut());
    // Safe: the handle is open with READ_CONTROL; the descriptor is freed below.
    let read = unsafe { GetSecurityInfo(dir.as_raw_handle(), SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &mut owner, null_mut(), &mut dacl, null_mut(), &mut sd) };
    if read != ERROR_SUCCESS {
        return Err(std::io::Error::from_raw_os_error(read as i32).to_string());
    }
    let sd = Descriptor(sd);
    let why = refusal(info.dwFileAttributes, sid_bytes(owner).as_deref(), me, true);
    let others = dacl.is_null() || !acl_grants_only(dacl, |sid| sid == me || sid == SYSTEM_SID || sid == ADMINS_SID);
    drop(sd);
    match (why, others) {
        (Some(why), _) => Err(why),
        (None, true) => Err("others can open it; Beacon makes it this user's alone when it next starts".into()),
        (None, false) => Ok(true),
    }
}

/// The file at `path`, open for reading, when it is a regular file, not a link or another
/// reparse point, that belongs to this user (or to the administrators, as one does that a
/// program run by an administrator made). It is opened without following a link.
pub fn open_owned(path: &Path) -> Option<File> {
    let file = std::fs::OpenOptions::new().read(true).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(path).ok()?;
    let m = file.metadata().ok().filter(|m| m.is_file())?;
    let (mut owner, mut sd): (PSID, PSECURITY_DESCRIPTOR) = (null_mut(), null_mut());
    // Safe: the handle is open with READ_CONTROL (read access); the owner points into the
    // descriptor, which is freed after it is copied.
    let read = unsafe { GetSecurityInfo(file.as_raw_handle(), SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION, &mut owner, null_mut(), null_mut(), null_mut(), &mut sd) };
    if read != ERROR_SUCCESS {
        return None;
    }
    let sd = Descriptor(sd);
    let owner = sid_bytes(owner);
    drop(sd);
    refusal(m.file_attributes(), owner.as_deref(), own_sid()?, false).is_none().then_some(file)
}

/// Which file is open, whatever its name is now: its volume and its number there.
pub fn file_id(file: &File) -> Option<(u64, u64)> {
    // Safe: all zeros is a valid value of this plain struct.
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    // Safe: the handle is open and the struct is ours to write.
    let read = unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } != 0;
    read.then(|| (info.dwVolumeSerialNumber.into(), (u64::from(info.nFileIndexHigh) << 32) | u64::from(info.nFileIndexLow)))
}

/// The state file at `path` that holds a secret, open for reading, once it is this user's
/// alone. The folder's list (`create_state_dir`) does not reach a file that carries entries
/// of its own, and anyone may open a file by its path when its own list lets them, whatever
/// the folders above it say: so the file is checked and tightened by itself before what it
/// holds is used. It has to be a regular file, not a link or another reparse point, that this
/// user owns, or the administrators (`refusal`); any other is refused and left as it is. Its
/// access list then becomes this user's alone and takes nothing from its folder. It is opened
/// without following a link, and checked and changed through that one handle, so what is read
/// is what was checked. A file that is not there is `NotFound`.
pub fn open_secret(path: &Path) -> std::io::Result<File> {
    let file = std::fs::OpenOptions::new()
        .access_mode(GENERIC_READ | READ_CONTROL | WRITE_DAC)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
        .open(path)?;
    protect(file.as_raw_handle(), false)?;
    Ok(file)
}

/// Checks what `handle` has open, the state folder or a file in it (`refusal`), and gives it
/// an access list that lets this user alone in; a folder's goes on to what is made in it.
/// Anything that can't be read or set refuses.
fn protect(handle: HANDLE, folder: bool) -> std::io::Result<()> {
    let refused = |why: String| std::io::Error::new(std::io::ErrorKind::PermissionDenied, why);
    let me = own_sid().ok_or_else(|| refused("this user's SID can't be read".into()))?;
    // Safe: all zeros is a valid value of this plain struct.
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    // Safe: the handle is open and the struct is ours to write.
    if unsafe { GetFileInformationByHandle(handle, &mut info) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let (mut owner, mut sd): (PSID, PSECURITY_DESCRIPTOR) = (null_mut(), null_mut());
    // Safe: the handle is open with READ_CONTROL; the owner points into the descriptor, which
    // is freed after it is copied.
    let read = unsafe { GetSecurityInfo(handle, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION, &mut owner, null_mut(), null_mut(), null_mut(), &mut sd) };
    if read != ERROR_SUCCESS {
        return Err(std::io::Error::from_raw_os_error(read as i32));
    }
    let sd = Descriptor(sd);
    let owner = sid_bytes(owner);
    drop(sd);
    if let Some(why) = refusal(info.dwFileAttributes, owner.as_deref(), me, folder) {
        return Err(refused(why));
    }
    let private = private_descriptor(folder)?;
    let (mut present, mut defaulted, mut dacl) = (0, 0, null_mut::<ACL>());
    // Safe: the descriptor is valid; the list points into it, which lives to the end.
    if unsafe { GetSecurityDescriptorDacl(private.0, &mut present, &mut dacl, &mut defaulted) } == 0 || present == 0 {
        return Err(std::io::Error::last_os_error());
    }
    // Safe: the handle is open with WRITE_DAC; the list is valid.
    match unsafe { SetSecurityInfo(handle, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, null_mut(), null_mut(), dacl, null()) } {
        ERROR_SUCCESS => Ok(()),
        e => Err(std::io::Error::from_raw_os_error(e as i32)),
    }
}

/// Why the state folder (`folder`), or a file in it, with these attributes and this owner is
/// not used, or None. The owner has to be `me` or the administrators: a folder or file made
/// from an elevated prompt is theirs by Windows's default, and they can already do anything
/// this user can. The system is not taken: nothing this user makes is the system's.
fn refusal(attributes: u32, owner: Option<&[u8]>, me: &[u8], folder: bool) -> Option<String> {
    let what = if folder { "folder" } else { "file" };
    if attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Some(format!("it is a link or another reparse point, not a {what}: not using it"));
    }
    if (attributes & FILE_ATTRIBUTE_DIRECTORY != 0) != folder {
        return Some(format!("it is not a {what}: not using it"));
    }
    match owner {
        None => Some("can't tell who owns it: not using it".into()),
        Some(o) if o == me || o == ADMINS_SID => None,
        Some(o) => Some(format!("it is owned by another user ({}), not by this user: not using it", sid_text(o).unwrap_or_default())),
    }
}

/// The file at `path`, open for reading, when it is a regular file (not a link or another
/// reparse point) that `user` (this user) owns and that no one else can open but the system
/// and the administrators. It comes with what the system says about the open file. It is
/// opened without following a link, so what is checked is what was opened.
pub fn open_owned_private(path: &Path, user: UserId) -> Option<(File, std::fs::Metadata)> {
    if user != user_id() {
        return None;
    }
    let file = std::fs::OpenOptions::new().read(true).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(path).ok()?;
    let m = file.metadata().ok().filter(|m| m.is_file() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0)?;
    private_to_me(file.as_raw_handle()).then_some((file, m))
}

/// True when this user owns the open file and its access list lets no one but this user, the
/// system and the administrators in.
fn private_to_me(handle: HANDLE) -> bool {
    let Some(me) = own_sid() else { return false };
    let (mut owner, mut dacl, mut sd): (PSID, *mut ACL, PSECURITY_DESCRIPTOR) = (null_mut(), null_mut(), null_mut());
    // Safe: the handle is open with READ_CONTROL (read access); the descriptor is freed below.
    let read = unsafe { GetSecurityInfo(handle, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &mut owner, null_mut(), &mut dacl, null_mut(), &mut sd) };
    if read != ERROR_SUCCESS {
        return false;
    }
    let sd = Descriptor(sd);
    let ok = sid_bytes(owner).as_deref() == Some(me) && !dacl.is_null() && acl_grants_only(dacl, |sid| sid == me || sid == SYSTEM_SID || sid == ADMINS_SID);
    drop(sd);
    ok
}

/// True when every entry of `acl` that lets someone in names a SID that `allowed` takes. An
/// entry that only goes on to what is made inside doesn't count; an entry of a kind not
/// looked into (an object or a conditional entry) refuses.
fn acl_grants_only(acl: *mut ACL, allowed: impl Fn(&[u8]) -> bool) -> bool {
    let mut info = ACL_SIZE_INFORMATION { AceCount: 0, AclBytesInUse: 0, AclBytesFree: 0 };
    // Safe: the list is valid and the information is ours to write.
    if unsafe { GetAclInformation(acl, (&mut info as *mut ACL_SIZE_INFORMATION).cast(), size_of::<ACL_SIZE_INFORMATION>() as u32, AclSizeInformation) } == 0 {
        return false;
    }
    (0..info.AceCount).all(|i| {
        let mut ace = null_mut();
        // Safe: `i` is below the count; the entry points into the list.
        if unsafe { GetAce(acl, i, &mut ace) } == 0 {
            return false;
        }
        // Safe: every entry starts with its header.
        let header = unsafe { &*(ace as *const ACE_HEADER) };
        const ALLOWED: u8 = 0; // ACCESS_ALLOWED_ACE_TYPE
        const DENIED: u8 = 1; // ACCESS_DENIED_ACE_TYPE
        match header.AceType {
            _ if u32::from(header.AceFlags) & INHERIT_ONLY_ACE != 0 => true,
            DENIED => true,
            // The header and the access mask, then the SID.
            // Safe: an allowed entry holds a SID after its eight bytes.
            ALLOWED => unsafe { sid_bytes((ace as *mut u8).add(8).cast()) }.is_some_and(|sid| allowed(&sid)),
            _ => false,
        }
    })
}

/// True when `path` is a file that Windows runs as a program: one ending in `.exe` or `.com`.
pub fn is_executable(path: &Path) -> bool {
    let program = path.extension().is_some_and(|e| e.eq_ignore_ascii_case("exe") || e.eq_ignore_ascii_case("com"));
    program && std::fs::metadata(path).is_ok_and(|m| m.is_file())
}

/// What tells one version of a file from the next: the file's index on its volume (the
/// inode), its size and its modification time. A write that goes through a rename changes the
/// index alone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FileStamp(u64, u64, std::time::SystemTime);

/// The stamp of the file at `path` as it is now. None when it can't be looked at.
pub fn file_stamp(path: &Path) -> Option<FileStamp> {
    let file = std::fs::OpenOptions::new().access_mode(FILE_READ_ATTRIBUTES).share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE).open(path).ok()?;
    // Safe: all zeros is a valid value of this plain struct.
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    // Safe: the handle is open and the struct is ours to write.
    if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
        return None;
    }
    let m = file.metadata().ok()?;
    Some(FileStamp((u64::from(info.nFileIndexHigh) << 32) | u64::from(info.nFileIndexLow), m.len(), m.modified().ok()?))
}

/// Rex on Windows listens on a named pipe, never on a Unix socket: whatever is at `path` is
/// not one of its sockets.
pub fn check_socket(path: &Path, _user: UserId) -> SocketCheck {
    match std::fs::symlink_metadata(path) {
        Err(_) => SocketCheck::Missing,
        Ok(_) => SocketCheck::NotSocket,
    }
}

// MARK: Folders

/// The folder where this user's programs keep their data on this computer
/// (`%LOCALAPPDATA%`, `C:\Users\<name>\AppData\Local`): the system's answer, else the
/// variable, else the usual place in the profile.
pub fn local_app_data() -> PathBuf {
    use windows_sys::Win32::System::Com::CoTaskMemFree;
    use windows_sys::Win32::UI::Shell::{SHGetKnownFolderPath, FOLDERID_LocalAppData, KF_FLAG_DEFAULT};
    let mut path: *mut u16 = null_mut();
    // Safe: `path` is ours to write; it is freed below whatever the call returned.
    let found = unsafe { SHGetKnownFolderPath(&FOLDERID_LocalAppData, KF_FLAG_DEFAULT as u32, null_mut(), &mut path) };
    let known = (found >= 0 && !path.is_null()).then(|| {
        // Safe: on success the path is a string ending in NUL.
        PathBuf::from(unsafe { wide_text(path) })
    });
    // Safe: CoTaskMemFree takes null as well.
    unsafe { CoTaskMemFree(path.cast()) };
    known
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("LOCALAPPDATA").map(PathBuf::from).filter(|p| p.is_absolute()))
        .unwrap_or_else(|| crate::config::home().join(r"AppData\Local"))
}

/// The folders system tools are looked for in: the system's own (`C:\Windows\System32`).
pub fn tool_dirs() -> Vec<PathBuf> {
    let root = std::env::var_os("SystemRoot").map(PathBuf::from).filter(|p| p.is_absolute()).unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
    vec![root.join("System32")]
}

// MARK: Processes

/// True while a process with the id `pid` exists. One of another user's, which this user
/// may not look into, exists as well.
pub fn process_alive(pid: u64) -> bool {
    let Ok(pid) = u32::try_from(pid) else { return false };
    if pid == 0 {
        return false;
    }
    // Safe: a plain call; the handle is closed by the OwnedHandle below.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SYNCHRONIZE, 0, pid) };
    if handle.is_null() {
        return std::io::Error::last_os_error().raw_os_error() == Some(ERROR_ACCESS_DENIED as i32);
    }
    // Safe: OpenProcess gave a handle that nothing else owns.
    let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
    // Safe: the handle is open with SYNCHRONIZE. A process that ended is signalled.
    unsafe { WaitForSingleObject(handle.as_raw_handle(), 0) == WAIT_TIMEOUT }
}

/// Every process now: its id, the id of the one that started it and its program's name.
fn snapshot() -> Vec<(u32, u32, String)> {
    // Safe: a plain call; the handle is closed by the OwnedHandle below.
    let snap = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
    if snap == INVALID_HANDLE_VALUE {
        return vec![];
    }
    // Safe: the snapshot handle is ours alone.
    let snap = unsafe { OwnedHandle::from_raw_handle(snap) };
    // Safe: all zeros is a valid value of this plain struct; its size is set before use.
    let mut entry: PROCESSENTRY32W = unsafe { std::mem::zeroed() };
    entry.dwSize = size_of::<PROCESSENTRY32W>() as u32;
    let mut all = vec![];
    // Safe: the entry is ours to write and says its size.
    let mut more = unsafe { Process32FirstW(snap.as_raw_handle(), &mut entry) } != 0;
    while more {
        let name = &entry.szExeFile[..entry.szExeFile.iter().position(|c| *c == 0).unwrap_or(entry.szExeFile.len())];
        all.push((entry.th32ProcessID, entry.th32ParentProcessID, String::from_utf16_lossy(name)));
        // Safe: as above.
        more = unsafe { Process32NextW(snap.as_raw_handle(), &mut entry) } != 0;
    }
    all
}

/// The program behind a process id, the user it runs as and the process that started it.
/// None when there is no such process. Windows has no process groups or terminal sessions of
/// the Unix kind: `pgid` and `sid` are 0 and `tty_pgid` None. The path is empty when the
/// process can't be looked into.
pub fn process(pid: u32) -> Option<Process> {
    let (_, ppid, name) = snapshot().into_iter().find(|(id, _, _)| *id == pid)?;
    let (mut path, mut uid) = (String::new(), OTHER_USER);
    // Safe: a plain call; the handle is closed by the OwnedHandle below.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if !handle.is_null() {
        // Safe: OpenProcess gave a handle that nothing else owns.
        let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
        if token_sid(handle.as_raw_handle()).is_some_and(|sid| Some(sid.as_slice()) == own_sid()) {
            uid = user_id();
        }
        let mut buf = vec![0u16; 32 * 1024];
        let mut len = buf.len() as u32;
        // Safe: the buffer holds `len` characters.
        if unsafe { QueryFullProcessImageNameW(handle.as_raw_handle(), 0, buf.as_mut_ptr(), &mut len) } != 0 {
            path = String::from_utf16_lossy(&buf[..len as usize]);
        }
    }
    Some(Process { path, name, uid, ppid, pgid: 0, sid: 0, tty_pgid: None })
}

pub fn birth(pid: u32) -> Option<Birth> {
    // Safe: a plain call; the handle is closed by the OwnedHandle.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if handle.is_null() {
        return None;
    }
    // Safe: OpenProcess gave a handle that nothing else owns.
    let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
    // In units of 100 ns since 1601, by a clock that goes on each 1/64 s.
    creation_time(handle.as_raw_handle()).map(|ticks| Birth { mark: ticks.to_string(), by: ticks as f64 / 1e7 - 11_644_473_600.0 + 1.0 / 64.0 })
}

/// Seconds on a clock that nobody sets and that goes on while the computer sleeps, from the
/// start of the system. Every process reads the same one.
pub fn since_boot() -> f64 {
    // Safe: it takes nothing and can't fail.
    unsafe { windows_sys::Win32::System::SystemInformation::GetTickCount64() as f64 / 1e3 }
}

/// Windows has no process groups of the Unix kind: there is no group to list.
pub fn group_pids(_pgid: u32) -> Option<Vec<u32>> {
    None
}

/// How a process was started. Not read on Windows yet: None.
pub fn invocation(_pid: u32) -> Option<Invocation> {
    None
}

// MARK: Connections

/// A connection to a server on this computer: Rex's named pipe.
pub type LocalStream = tokio::net::windows::named_pipe::NamedPipeClient;

/// Rex on Windows listens on a named pipe, never on a Unix socket.
pub async fn connect_local(path: &Path) -> std::io::Result<LocalStream> {
    Err(std::io::Error::new(std::io::ErrorKind::Unsupported, format!("{}: Rex on Windows listens on a named pipe, not a socket", path.display())))
}

/// How long a busy pipe is waited for, in all: the waits double from 50 ms.
const PIPE_BUSY_WAIT: Duration = Duration::from_millis(1600);

/// Connects to the local Rex server's pipe `\\.\pipe\<name>`, and makes sure the server is
/// this user's.
///
/// The pipe is opened for overlapped I/O (Rex drops a client whose pending read blocks its
/// write), at the identification level only, so the server can see who connected and can't
/// act as this user. A pipe whose every instance is in use is tried again a few times. Then
/// two things have to name this user's SID (`pipe_refusal`): the pipe's owner, which only
/// this user (or a process with the right to restore files) can give a pipe, and the user
/// of the process that made it, whatever its session: Rex started by hand or at login runs
/// in the user's session, Rex as the per-user service `RexServer-<SID>` in session 0, both
/// as this SID and on a pipe Rex gives that owner. The process alone is not enough: a pipe
/// whose maker has exited lives on in another process that holds it, and its id can be
/// given to a process of this user's. Anything else, or anything that can't be read, the
/// pipe is closed and the connection refused: a pipe that another user made first could
/// take what Beacon says to Rex.
pub async fn connect_pipe(name: &str) -> std::io::Result<LocalStream> {
    use tokio::net::windows::named_pipe::ClientOptions;
    let path = format!(r"\\.\pipe\{name}");
    let mut wait = Duration::from_millis(50);
    let client = loop {
        match ClientOptions::new().security_qos_flags(SECURITY_IDENTIFICATION).open(&path) {
            Ok(client) => break client,
            Err(e) if e.raw_os_error() == Some(ERROR_PIPE_BUSY as i32) && wait <= PIPE_BUSY_WAIT => {}
            Err(e) => return Err(e),
        }
        tokio::time::sleep(wait).await;
        wait *= 2;
    };
    let pipe = client.as_raw_handle();
    match pipe_refusal(&path, pipe_owner(pipe), pipe_server_sid(pipe), own_sid()) {
        None => Ok(client),
        Some(why) => Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, why)),
    }
}

/// Whether the program at the other end runs as this user: `connect_pipe` made sure.
pub fn is_own(_stream: &LocalStream) -> bool {
    true
}

/// Where this user's own programs reach the running Beacon: a named pipe that only this user may
/// open, named after the state folder.
pub struct Door {
    name: String,
    /// The instance the next program connects to: there is always one.
    next: Visitor,
}

/// What a program that came through the door is spoken to on.
pub type Visitor = tokio::net::windows::named_pipe::NamedPipeServer;

impl Door {
    pub fn open(state_dir: &Path) -> std::io::Result<Door> {
        let name = door_name(state_dir);
        Ok(Door { next: door_instance(&name, true)?, name })
    }

    /// The next program that comes, with its process id as the system gives it.
    pub async fn next(&mut self) -> std::io::Result<(Visitor, u32)> {
        use windows_sys::Win32::System::Pipes::GetNamedPipeClientProcessId;
        loop {
            self.next.connect().await?;
            let came = std::mem::replace(&mut self.next, door_instance(&self.name, false)?);
            let mut pid = 0u32;
            // Safe: the pipe handle is open and `pid` is ours to write.
            if unsafe { GetNamedPipeClientProcessId(came.as_raw_handle(), &mut pid) } != 0 {
                return Ok((came, pid));
            }
        }
    }
}

/// The door for the callers of the root program, which Windows doesn't have.
pub fn root_door(_state_dir: &Path) -> Option<std::io::Result<Door>> {
    None
}

fn door_name(state_dir: &Path) -> String {
    let folder = state_dir.canonicalize().unwrap_or_else(|_| state_dir.to_path_buf());
    format!("rex-duo-helper-agents-{}", &crate::util::sha256_hex(folder.to_string_lossy().to_lowercase().as_bytes())[..32])
}

/// `first`: no other program may have made a pipe of that name.
fn door_instance(name: &str, first: bool) -> std::io::Result<Visitor> {
    let sd = private_descriptor(false)?;
    let mut attributes = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: 0 };
    let mut options = tokio::net::windows::named_pipe::ServerOptions::new();
    options.first_pipe_instance(first).reject_remote_clients(true);
    // Safe: the attributes and the descriptor outlive the call.
    unsafe { options.create_with_security_attributes_raw(format!(r"\\.\pipe\{name}"), (&mut attributes as *mut SECURITY_ATTRIBUTES).cast()) }
}

/// Comes to the door of the Beacon with that state folder.
pub async fn knock(state_dir: &Path) -> std::io::Result<LocalStream> {
    connect_pipe(&door_name(state_dir)).await
}

/// The process that started this one, with when it did, while it runs. Windows goes on naming it once
/// it ended, and may give its id to another.
pub fn parent() -> Option<(u32, String)> {
    static STARTED_BY: OnceLock<Option<u32>> = OnceLock::new();
    let pid = (*STARTED_BY.get_or_init(|| snapshot().into_iter().find(|(id, _, _)| *id == std::process::id()).map(|(_, by, _)| by)))?;
    birth(pid).filter(|_| process_alive(pid.into())).map(|b| (pid, b.mark))
}

/// Why the pipe at `path` is not this user's Rex, from its owner and the process that made
/// it and its user; None when both are `me`. Anything not read refuses.
fn pipe_refusal(path: &str, owner: Option<Vec<u8>>, server: Option<(u32, Vec<u8>)>, me: Option<&[u8]>) -> Option<String> {
    let Some(me) = me else { return Some(format!("this user's SID can't be read, so {path} can't be checked: not connecting")) };
    let name = |sid: &[u8]| sid_text(sid).unwrap_or_default();
    match (owner, server) {
        (None, _) => Some(format!("can't tell who owns {path}: not connecting")),
        (Some(owner), _) if owner != me => Some(format!("{path} is owned by another user ({}), not by this user: not connecting", name(&owner))),
        (_, None) => Some(format!("can't tell whose process serves {path}: not connecting")),
        (_, Some((pid, sid))) if sid != me => {
            Some(format!("{path} is served by process {pid} of another user ({}), not by this user's Rex: not connecting", name(&sid)))
        }
        _ => None,
    }
}

/// The owner of the open pipe, or of another kernel object (the stop event), as its security
/// descriptor names it. None when it can't be read.
fn pipe_owner(pipe: HANDLE) -> Option<Vec<u8>> {
    let (mut owner, mut sd): (PSID, PSECURITY_DESCRIPTOR) = (null_mut(), null_mut());
    // Safe: the pipe is open for reading, which carries READ_CONTROL; the owner points into the
    // descriptor, which is freed after it is copied.
    let read = unsafe { GetSecurityInfo(pipe, SE_KERNEL_OBJECT, OWNER_SECURITY_INFORMATION, &mut owner, null_mut(), null_mut(), null_mut(), &mut sd) };
    if read != ERROR_SUCCESS {
        return None;
    }
    let sd = Descriptor(sd);
    let owner = sid_bytes(owner);
    drop(sd);
    owner
}

/// The process that made the pipe and the SID it runs as. None when it can't be read.
fn pipe_server_sid(pipe: HANDLE) -> Option<(u32, Vec<u8>)> {
    use windows_sys::Win32::System::Pipes::GetNamedPipeServerProcessId;
    let mut pid = 0u32;
    // Safe: the pipe handle is open and `pid` is ours to write.
    if unsafe { GetNamedPipeServerProcessId(pipe, &mut pid) } == 0 {
        return None;
    }
    // Safe: a plain call; the handle is closed by the OwnedHandle below.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if handle.is_null() {
        return None;
    }
    // Safe: OpenProcess gave a handle that nothing else owns.
    let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
    Some((pid, token_sid(handle.as_raw_handle())?))
}

/// A listener on `addr`, for a port share (share.rs). The address is taken only when nothing
/// else has it. The system probes a connection that has gone quiet (keepalive), so one whose
/// other end vanished ends by itself.
pub async fn bind_tcp(addr: std::net::SocketAddr) -> std::io::Result<tokio::net::TcpListener> {
    let socket = if addr.is_ipv4() { tokio::net::TcpSocket::new_v4()? } else { tokio::net::TcpSocket::new_v6()? };
    socket.set_keepalive(true)?;
    socket.bind(addr)?;
    socket.listen(128)
}

/// Whether a share may listen on the dev server's own port number: not on Windows, where a
/// server that later asks for the number on every address would be refused.
pub const SAME_PORT: bool = false;

/// Whether this system has the port share. Not on Windows yet: a program that listens there
/// makes the firewall ask the user, which the share's design has still to settle.
pub const SHARES: bool = false;

/// How a quiet connection of a share is probed: after `KEEPALIVE_IDLE` seconds without a
/// byte, every `KEEPALIVE_EVERY` seconds, and it ends after `KEEPALIVE_TRIES` probes without
/// an answer.
pub const KEEPALIVE_IDLE: u32 = 60;
pub const KEEPALIVE_EVERY: u32 = 10;
pub const KEEPALIVE_TRIES: u32 = 3;

/// Turns the probing above on for one connection (`TCP_KEEPIDLE` and the others: Windows 10
/// 1709 and later).
pub fn keep_alive(stream: &tokio::net::TcpStream) -> std::io::Result<()> {
    use std::os::windows::io::AsRawSocket;
    use windows_sys::Win32::Networking::WinSock::setsockopt;
    const SOL_SOCKET: i32 = 0xffff;
    const SO_KEEPALIVE: i32 = 8;
    const IPPROTO_TCP: i32 = 6;
    const TCP_KEEPIDLE: i32 = 3;
    const TCP_KEEPCNT: i32 = 16;
    const TCP_KEEPINTVL: i32 = 17;
    for (level, name, value) in [(SOL_SOCKET, SO_KEEPALIVE, 1), (IPPROTO_TCP, TCP_KEEPIDLE, KEEPALIVE_IDLE), (IPPROTO_TCP, TCP_KEEPINTVL, KEEPALIVE_EVERY), (IPPROTO_TCP, TCP_KEEPCNT, KEEPALIVE_TRIES)] {
        let value = value as i32;
        // Safe: the socket is the open stream's, and the value is an int of the length given.
        if unsafe { setsockopt(stream.as_raw_socket() as usize, level, name, (&value as *const i32).cast(), 4) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Windows has no per-process limit of open files to raise.
pub fn raise_fd_limit() -> Option<u64> {
    None
}

// MARK: The internet

/// The proxy of this user's internet settings (Settings, Network & internet, Proxy). A script
/// that picks one (PAC) is not looked at.
pub fn system_proxy() -> Option<super::SystemProxy> {
    const KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Internet Settings";
    let enabled = user_number(KEY, "ProxyEnable") == Some(1);
    let text = |name| user_value(KEY, name).unwrap_or_default();
    super::internet_settings(enabled, &text("ProxyServer"), &text("ProxyOverride"))
}

/// The certificate authorities this user trusts, in DER: the user's own, the computer's and
/// the ones a policy set, which Windows shows as one store. Left out are the ones that ran out,
/// that are not for servers, or that are also among the certificates Windows distrusts.
pub fn certificate_authorities() -> Vec<rustls::pki_types::CertificateDer<'static>> {
    let refused = certificates("Disallowed", false);
    let mut found = certificates("ROOT", true);
    found.retain(|c| !refused.contains(c));
    found.into_iter().map(Into::into).collect()
}

/// The certificates of this user's system store `name`, in DER. `usable`: only the ones that
/// are valid now and may vouch for a TLS server.
fn certificates(name: &str, usable: bool) -> Vec<Vec<u8>> {
    use windows_sys::Win32::Security::Cryptography::{
        CertCloseStore, CertEnumCertificatesInStore, CertOpenStore, CertVerifyTimeValidity, CERT_CONTEXT, CERT_STORE_OPEN_EXISTING_FLAG,
        CERT_STORE_PROV_SYSTEM_W, CERT_STORE_READONLY_FLAG, CERT_SYSTEM_STORE_CURRENT_USER,
    };
    let name = wide(OsStr::new(name));
    let flags = CERT_SYSTEM_STORE_CURRENT_USER | CERT_STORE_READONLY_FLAG | CERT_STORE_OPEN_EXISTING_FLAG;
    // Safe: the name ends in NUL; the store is closed below.
    let store = unsafe { CertOpenStore(CERT_STORE_PROV_SYSTEM_W, 0, 0, flags, name.as_ptr().cast()) };
    if store.is_null() {
        return vec![];
    }
    let mut found = vec![];
    let mut at: *const CERT_CONTEXT = null();
    loop {
        // Safe: the store is open; the call frees the certificate it is given and hands out the
        // next one, or null after the last.
        at = unsafe { CertEnumCertificatesInStore(store, at) };
        if at.is_null() {
            break;
        }
        // Safe: a certificate's context holds until the next call, and its bytes with it.
        let (cert, valid) = unsafe { (&*at, CertVerifyTimeValidity(null(), (*at).pCertInfo) == 0) };
        if !cert.pbCertEncoded.is_null() && (!usable || valid && vouches_for_servers(at)) {
            // Safe: as above; the size is the context's own.
            found.push(unsafe { std::slice::from_raw_parts(cert.pbCertEncoded, cert.cbCertEncoded as usize) }.to_vec());
        }
    }
    // Safe: no certificate of the store is held any more.
    unsafe { CertCloseStore(store, 0) };
    found
}

/// True when the certificate, and what this computer decided about it, allow TLS servers.
fn vouches_for_servers(cert: *const windows_sys::Win32::Security::Cryptography::CERT_CONTEXT) -> bool {
    use windows_sys::Win32::Foundation::{GetLastError, CRYPT_E_NOT_FOUND};
    use windows_sys::Win32::Security::Cryptography::{CertGetEnhancedKeyUsage, CTL_USAGE};
    let mut bytes = 0u32;
    // Safe: asks for the size only.
    if unsafe { CertGetEnhancedKeyUsage(cert, 0, null_mut(), &mut bytes) } == 0 {
        return false;
    }
    // u64s, for the alignment CTL_USAGE needs, and never less than one of it.
    let mut buf = vec![0u64; (bytes as usize).max(std::mem::size_of::<CTL_USAGE>()).div_ceil(8)];
    let usage: *mut CTL_USAGE = buf.as_mut_ptr().cast();
    // Safe: the buffer holds `bytes` bytes.
    if unsafe { CertGetEnhancedKeyUsage(cert, 0, usage, &mut bytes) } == 0 {
        return false;
    }
    // Safe: the call says this way whether an empty list means every use or none.
    let every = unsafe { GetLastError() } == CRYPT_E_NOT_FOUND as u32;
    // Safe: the call wrote a CTL_USAGE at the start of the buffer.
    let usage = unsafe { &*usage };
    if usage.cUsageIdentifier == 0 {
        return every;
    }
    (0..usage.cUsageIdentifier as usize).any(|i| {
        // Safe: the list has that many entries, each a string ending in NUL inside the buffer.
        unsafe { std::ffi::CStr::from_ptr((*usage.rgpszUsageIdentifier.add(i)).cast()) }.to_bytes() == b"1.3.6.1.5.5.7.3.1"
    })
}

// MARK: Tailscale and listening ports

/// Where the Tailscale client's command line is: where its installer puts it.
pub const TAILSCALE: [&str; 1] = [r"C:\Program Files\Tailscale\tailscale.exe"];

/// Where git is (changes.rs): nowhere yet. The tests that prove a repository can't make git
/// run a program have not passed on Windows, so a phone is told there are no changes to read.
pub const GIT: [&str; 0] = [];

/// The real file of the program at `path`, when only an administrator could have put it there
/// or can replace it: a file Windows runs, under the system's program folders or its own
/// folder, which only administrators can write to as Windows sets them up. None for anything
/// else. What is returned has no link left in it and is the path to run.
pub fn own_program(path: &Path, _user: UserId) -> Option<PathBuf> {
    if !path.is_absolute() || !is_executable(path) {
        return None;
    }
    let real = strip_verbatim(std::fs::canonicalize(path).ok()?);
    let roots = ["ProgramFiles", "ProgramW6432", "SystemRoot"].into_iter().filter_map(std::env::var_os).map(PathBuf::from).filter(|p| p.is_absolute());
    let under = roots.filter_map(|r| std::fs::canonicalize(r).ok().map(strip_verbatim)).any(|root| real.starts_with(root));
    under.then_some(real)
}

/// A canonical path without the `\\?\` that `canonicalize` puts before it, when it is a plain
/// drive path that needs none.
pub fn strip_verbatim(path: PathBuf) -> PathBuf {
    match path.to_str().and_then(|s| s.strip_prefix(r"\\?\")) {
        Some(rest) if rest.as_bytes().get(1) == Some(&b':') && !rest.starts_with(r"UNC\") => PathBuf::from(rest),
        _ => path,
    }
}

/// The system tool that names the process listening on a TCP port, and its arguments:
/// `netstat`, which lists every listening socket with its process.
pub fn listener_query(_port: u16) -> (&'static str, Vec<String>) {
    ("netstat.exe", vec!["-a".into(), "-n".into(), "-o".into()])
}

/// The first process listening on `port` in what `listener_query`'s tool printed.
pub fn listener_pid(output: &str, port: u16) -> Option<u32> {
    super::netstat::pid(output, port)
}

/// Every listening socket on `port` in what `listener_query`'s tool printed that a
/// connection to the loopback reaches: its process, and whether it is an IPv6 socket.
pub fn listener_sockets(output: &str, port: u16) -> Vec<(u32, bool)> {
    super::netstat::sockets(output, port)
}

// MARK: Stopping

/// What asks this program to stop: Ctrl-C and Ctrl-Break in its console, the console closing,
/// the system shutting down, and the stop event that `uninstall` and `install` set
/// (`ask_to_stop`). The background run has no console, so the event is what reaches it; a
/// thread waits on it, which costs nothing until it is set.
pub struct StopSignal {
    console: Option<ConsoleStop>,
    asked: Option<std::sync::Arc<tokio::sync::Notify>>,
}

struct ConsoleStop {
    c: tokio::signal::windows::CtrlC,
    brk: tokio::signal::windows::CtrlBreak,
    close: tokio::signal::windows::CtrlClose,
    shutdown: tokio::signal::windows::CtrlShutdown,
}

/// Starts listening for them. From then on they no longer end the program by themselves.
/// Needs the runtime. Either kind alone will do; neither is an error.
pub fn stop_signal() -> std::io::Result<StopSignal> {
    use tokio::signal::windows::{ctrl_break, ctrl_c, ctrl_close, ctrl_shutdown};
    let console = (|| Ok::<_, std::io::Error>(ConsoleStop { c: ctrl_c()?, brk: ctrl_break()?, close: ctrl_close()?, shutdown: ctrl_shutdown()? }))().ok();
    let asked = listen_for_stop();
    if console.is_none() && asked.is_none() {
        return Err(std::io::Error::other("neither the console's signals nor the stop event can be listened for"));
    }
    Ok(StopSignal { console, asked })
}

impl StopSignal {
    /// Returns when any of them came.
    pub async fn wait(&mut self) {
        let StopSignal { console, asked } = self;
        let console = async {
            match console {
                Some(s) => tokio::select! {
                    _ = s.c.recv() => {}
                    _ = s.brk.recv() => {}
                    _ = s.close.recv() => {}
                    _ = s.shutdown.recv() => {}
                },
                None => std::future::pending().await,
            }
        };
        let asked = async {
            match asked {
                Some(notify) => notify.notified().await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            _ = console => {}
            _ = asked => {}
        }
    }
}

/// The name of this user's stop event, `Local\<app>Beacon-<SID>-stop`: in the namespace of
/// this logon session, so only a process of that session can open it. It is a name installed
/// computers have: it stays as it is.
fn stop_event_name() -> Option<Vec<u16>> {
    Some(wide(OsStr::new(&format!(concat!("Local\\", crate::app_name!(), "Beacon-{}-stop"), user_sid()?))))
}

/// Makes the stop event, which only this user may open, and a thread that waits on it and
/// wakes `StopSignal` when it is set. An event of that name that is there already is used
/// only when this user owns it. None when there is no event to wait on.
fn listen_for_stop() -> Option<std::sync::Arc<tokio::sync::Notify>> {
    use windows_sys::Win32::Foundation::{GetLastError, SetLastError, ERROR_ALREADY_EXISTS, WAIT_OBJECT_0};
    use windows_sys::Win32::System::Threading::{CreateEventW, INFINITE};
    let name = stop_event_name()?;
    let sid = user_sid()?;
    let sd = descriptor(&format!("O:{sid}D:P(A;;GA;;;{sid})")).ok()?;
    let attributes = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: 0 };
    // Safe: the name ends in NUL; the attributes and the descriptor outlive the call. The
    // event resets itself once a wait has seen it.
    let (event, existed) = unsafe {
        SetLastError(0);
        let event = CreateEventW(&attributes, 0, 0, name.as_ptr());
        (event, GetLastError() == ERROR_ALREADY_EXISTS)
    };
    if event.is_null() {
        return None;
    }
    // Safe: CreateEventW gave a handle that nothing else owns.
    let event = unsafe { OwnedHandle::from_raw_handle(event) };
    if existed && pipe_owner(event.as_raw_handle()).as_deref() != own_sid() {
        return None;
    }
    let notify = std::sync::Arc::new(tokio::sync::Notify::new());
    let wake = notify.clone();
    let waiter = move || {
        // Safe: the handle is open with SYNCHRONIZE and lives as long as this thread.
        if unsafe { WaitForSingleObject(event.as_raw_handle(), INFINITE) } == WAIT_OBJECT_0 {
            wake.notify_one();
        }
    };
    std::thread::Builder::new().name("stop-event".into()).stack_size(64 * 1024).spawn(waiter).ok()?;
    Some(notify)
}

/// Sets this user's stop event, which asks the Beacon of this logon session that waits on it
/// to stop. False when there is no such event: no Beacon of this session waits.
pub fn ask_to_stop() -> bool {
    use windows_sys::Win32::System::Threading::{OpenEventW, SetEvent, EVENT_MODIFY_STATE};
    let Some(name) = stop_event_name() else { return false };
    // Safe: the name ends in NUL.
    let event = unsafe { OpenEventW(EVENT_MODIFY_STATE, 0, name.as_ptr()) };
    if event.is_null() {
        return false;
    }
    // Safe: OpenEventW gave a handle that nothing else owns; it is open to set the event.
    let event = unsafe { OwnedHandle::from_raw_handle(event) };
    unsafe { SetEvent(event.as_raw_handle()) != 0 }
}

/// A process of this user's whose program is one of the names it was looked for by, held
/// open from the moment it was checked: Windows gives no other process its id while this
/// handle is open, so waiting for it and ending it act on the process that was checked, even
/// once it has ended. The handle may wait for it and query it; a second one, when Windows
/// allows it, may end it.
pub struct Held {
    pid: u32,
    handle: OwnedHandle,
    /// Open with PROCESS_TERMINATE. None when this process may not end it: one that runs as
    /// administrator, from a terminal that does not.
    end: Option<OwnedHandle>,
}

impl Held {
    pub fn pid(&self) -> u32 {
        self.pid
    }

    /// Opens the process `pid` and checks, through that one handle, that it runs as this user,
    /// runs still, and that its program's file is called one of `names`. None for any other.
    /// It is held whether or not this process may end it.
    pub fn open(pid: u32, names: &[&str]) -> Option<Held> {
        Held::open_named(pid, &|f| names.iter().any(|n| f.eq_ignore_ascii_case(n)))
    }

    /// `open`, for a program whose file's name `named` accepts.
    fn open_named(pid: u32, named: &dyn Fn(&str) -> bool) -> Option<Held> {
        use windows_sys::Win32::System::Threading::PROCESS_TERMINATE;
        // Safe: a plain call; the handle is closed by the OwnedHandle below.
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SYNCHRONIZE, 0, pid) };
        if handle.is_null() {
            return None;
        }
        // Safe: OpenProcess gave a handle that nothing else owns.
        let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
        let raw = handle.as_raw_handle();
        let mine = own_sid().is_some_and(|me| token_sid(raw).as_deref() == Some(me));
        let named = image_path(raw).as_deref().and_then(|p| p.file_name()).and_then(OsStr::to_str).is_some_and(named);
        // Safe: the handle is open with SYNCHRONIZE. A process that ended is signalled.
        let running = unsafe { WaitForSingleObject(raw, 0) } == WAIT_TIMEOUT;
        if !(mine && named && running) {
            return None;
        }
        // The id still names the process that was checked: the handle above keeps it from
        // being given to another.
        // Safe: a plain call; the handle is closed by the OwnedHandle below.
        let end = unsafe { OpenProcess(PROCESS_TERMINATE, 0, pid) };
        // Safe: OpenProcess gave a handle that nothing else owns.
        let end = (!end.is_null()).then(|| unsafe { OwnedHandle::from_raw_handle(end) });
        Some(Held { pid, handle, end })
    }

    /// Opens the process `pid` when it runs as this user, runs still, and was created at
    /// `created` (`creation_time`), whatever its program's file is called now: an update
    /// renames the program of the Beacon it replaces while that runs. The time tells it from
    /// another process that was given the same id since. None for any other.
    pub fn open_created(pid: u32, created: u64) -> Option<Held> {
        use windows_sys::Win32::System::Threading::PROCESS_TERMINATE;
        // Safe: a plain call; the handle is closed by the OwnedHandle below.
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SYNCHRONIZE, 0, pid) };
        if handle.is_null() {
            return None;
        }
        // Safe: OpenProcess gave a handle that nothing else owns.
        let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
        let raw = handle.as_raw_handle();
        let mine = own_sid().is_some_and(|me| token_sid(raw).as_deref() == Some(me));
        // Safe: the handle is open with SYNCHRONIZE. A process that ended is signalled.
        let running = unsafe { WaitForSingleObject(raw, 0) } == WAIT_TIMEOUT;
        if !(mine && running && creation_time(raw) == Some(created)) {
            return None;
        }
        // Safe: a plain call; the handle is closed by the OwnedHandle below.
        let end = unsafe { OpenProcess(PROCESS_TERMINATE, 0, pid) };
        // Safe: OpenProcess gave a handle that nothing else owns.
        let end = (!end.is_null()).then(|| unsafe { OwnedHandle::from_raw_handle(end) });
        Some(Held { pid, handle, end })
    }

    /// True once the process has ended, waiting up to `limit` for it.
    pub fn ended_within(&self, limit: Duration) -> bool {
        let wait = limit.as_millis().min(u128::from(u32::MAX - 1)) as u32;
        // Safe: the handle is open with SYNCHRONIZE.
        unsafe { WaitForSingleObject(self.handle.as_raw_handle(), wait) != WAIT_TIMEOUT }
    }

    /// When the process was created (`creation_time`), asked through the handle that was
    /// checked.
    pub fn created(&self) -> Option<u64> {
        creation_time(self.handle.as_raw_handle())
    }

    /// Ends the process at once. False when it can't be: this process may not end it.
    pub fn terminate(&self) -> bool {
        use windows_sys::Win32::System::Threading::TerminateProcess;
        let Some(end) = &self.end else { return false };
        // Safe: the handle is open with PROCESS_TERMINATE and names the process that was checked.
        unsafe { TerminateProcess(end.as_raw_handle(), 1) != 0 }
    }
}

/// When the process behind `process` (a handle open with PROCESS_QUERY_LIMITED_INFORMATION)
/// was created, as Windows keeps it: 100-nanosecond ticks since 1601 (a FILETIME). Two
/// processes that had the same id one after the other were created at different times.
fn creation_time(process: HANDLE) -> Option<u64> {
    use windows_sys::Win32::Foundation::FILETIME;
    use windows_sys::Win32::System::Threading::GetProcessTimes;
    let mut times = [FILETIME { dwLowDateTime: 0, dwHighDateTime: 0 }; 4];
    let [created, exited, kernel, user] = &mut times;
    // Safe: each pointer is to a FILETIME of ours.
    if unsafe { GetProcessTimes(process, created, exited, kernel, user) } == 0 {
        return None;
    }
    Some((u64::from(times[0].dwHighDateTime) << 32) | u64::from(times[0].dwLowDateTime)).filter(|t| *t != 0)
}

/// When this process was created, for status.json: `stop` checks it against the process the
/// file's id names (`logon::wrote_status`).
pub fn own_creation_time() -> Option<u64> {
    // Safe: the pseudo handle of this process needs no closing and is always valid.
    creation_time(unsafe { GetCurrentProcess() })
}

/// The full path of the program behind a process handle open with
/// PROCESS_QUERY_LIMITED_INFORMATION.
fn image_path(process: HANDLE) -> Option<PathBuf> {
    let mut buf = vec![0u16; 32 * 1024];
    let mut len = buf.len() as u32;
    // Safe: the buffer holds `len` characters.
    if unsafe { QueryFullProcessImageNameW(process, 0, buf.as_mut_ptr(), &mut len) } == 0 {
        return None;
    }
    Some(PathBuf::from(OsString::from_wide(&buf[..len as usize])))
}

/// This user's processes whose program is called `name`, each held from the moment it was
/// checked. Not this process.
#[cfg(test)]
pub fn hold_processes(name: &str) -> Vec<Held> {
    hold_matching(&|program| program.eq_ignore_ascii_case(name))
}

/// This user's processes whose program's file has a name `named` accepts
/// (`logon::runner_file`), each held from the moment it was checked. Not this process.
/// Windows names a process after its file as the file is called now: one whose file was
/// moved since it started goes by the new name.
pub fn hold_matching(named: &dyn Fn(&str) -> bool) -> Vec<Held> {
    let me = std::process::id();
    snapshot().into_iter().filter(|(pid, _, program)| *pid != me && named(program)).filter_map(|(pid, _, _)| Held::open_named(pid, named)).collect()
}

/// Waits up to `limit`, in all, for the processes `held` to end. Gives back the ones still
/// running, still held.
pub fn wait_for_exit(held: Vec<Held>, limit: Duration) -> Vec<Held> {
    let end = std::time::Instant::now() + limit;
    held.into_iter().filter(|h| !h.ended_within(end.saturating_duration_since(std::time::Instant::now()))).collect()
}

/// The creation flag that gives a console program that this one starts no window of its own
/// (`CREATE_NO_WINDOW`): the background run has no console, and a child that made one would
/// flash it on the screen.
pub const NO_WINDOW: u32 = 0x0800_0000;

/// Where `start_detached` started a program.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Detached {
    /// Out of this process's job, or there was none.
    Apart,
    /// By WMI (`Win32_Process.Create`), out of every job of this process's: the job refused
    /// to let a child break away.
    ThroughWmi,
    /// In this process's job, which refused both: whatever ends the job (a terminal that
    /// closes) ends the program too.
    InThisJob,
}

/// Starts `program` with `args` in its own folder, apart from this process: in a process
/// group of its own, with no console, and out of this process's job (Rex runs a pane's
/// programs in one, which ends them with the pane). Nothing waits for it.
///
/// Rex's job lets a child break away. A job that does not is left through WMI, which starts
/// the program from its own service, as this user, in this logon session, in no job of this
/// process's. Only when that fails too does the program start in the job: the answer says so.
///
/// It gets none of this process's handles. Windows passes every handle a parent may pass on
/// to the child, and the standard handles this process was given usually may be: one that is
/// a pipe whose end a script waits for (PowerShell reading `install`'s output) would stay open
/// for as long as the background run runs. So this process's own standard handles stop being
/// passed on first; it ends soon after.
pub fn start_detached<S: AsRef<OsStr>>(program: &Path, args: &[S]) -> std::io::Result<Detached> {
    start_program(program, args, true)
}

/// `start_detached`, but never in this process's job: when neither way out of the job works,
/// the program is not started and the error says so. For a program that must outlive this
/// one (an update's finisher, which stops this process).
pub fn start_apart<S: AsRef<OsStr>>(program: &Path, args: &[S]) -> std::io::Result<Detached> {
    start_program(program, args, false)
}

fn start_program<S: AsRef<OsStr>>(program: &Path, args: &[S], in_job: bool) -> std::io::Result<Detached> {
    use std::os::windows::process::CommandExt;
    use windows_sys::Win32::Foundation::{SetHandleInformation, HANDLE_FLAG_INHERIT};
    use windows_sys::Win32::System::Console::{GetStdHandle, STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE};
    if !program.is_absolute() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "not a full path"));
    }
    for which in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
        // Safe: plain calls on this process's own standard handles, which stay open.
        unsafe {
            let handle = GetStdHandle(which);
            if !handle.is_null() && handle != INVALID_HANDLE_VALUE {
                SetHandleInformation(handle, HANDLE_FLAG_INHERIT, 0);
            }
        }
    }
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    const CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;
    let start = |flags: u32| {
        // The flags below take the place of the ones `command` sets.
        let mut command = crate::tools::command(program).ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "not a full path"))?;
        if let Some(folder) = program.parent() {
            command.current_dir(folder);
        }
        let null = std::process::Stdio::null;
        command.args(args).stdin(null()).stdout(null()).stderr(null()).creation_flags(flags).spawn()
    };
    let flags = DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP;
    match start(flags | CREATE_BREAKAWAY_FROM_JOB) {
        Ok(_) => Ok(Detached::Apart),
        Err(e) if e.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32) => match start_through_wmi(program, args) {
            Ok(()) => Ok(Detached::ThroughWmi),
            Err(_) if in_job => start(flags).map(|_| Detached::InThisJob),
            Err(wmi) => Err(std::io::Error::other(format!("this process's job lets no child leave it, and WMI did not start it ({wmi})"))),
        },
        Err(e) => Err(e),
    }
}

/// How long WMI has to start a program before it is given up on.
const WMI_WAIT: Duration = Duration::from_secs(30);

/// The command line Windows parses back into `program` and `args`: the program in quotes,
/// then the arguments, each a word with no space, quote or control character. None for any
/// other, which this does not quote.
fn plain_command_line<S: AsRef<OsStr>>(program: &Path, args: &[S]) -> Option<String> {
    let program = program.to_str().filter(|t| !t.is_empty() && !t.chars().any(|c| c.is_control() || c == '"'))?;
    let word = |a: &S| a.as_ref().to_str().filter(|t| !t.is_empty() && !t.chars().any(|c| c.is_control() || c.is_whitespace() || c == '"')).map(str::to_owned);
    let args = args.iter().map(word).collect::<Option<Vec<_>>>()?;
    Some(std::iter::once(format!("\"{program}\"")).chain(args).collect::<Vec<_>>().join(" "))
}

/// Starts `program` with `args` in its own folder through WMI's `Win32_Process.Create`, which
/// any user may call on this computer: the process is WMI's child, in none of this process's
/// jobs, and runs as this user in this logon session. Windows PowerShell makes the call; the
/// command line and the folder reach it in its environment, so nothing in them is quoted for it.
fn start_through_wmi<S: AsRef<OsStr>>(program: &Path, args: &[S]) -> std::io::Result<()> {
    const SCRIPT: &str = "$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'; \
        $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create \
        -Arguments @{ CommandLine = $env:PTERON_START_LINE; CurrentDirectory = $env:PTERON_START_FOLDER }; \
        exit [int]$r.ReturnValue";
    let line = plain_command_line(program, args).ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "a command line WMI can't be given as it is"))?;
    let folder = program.parent().ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "no folder"))?;
    let powershell = tool_dirs()[0].join(r"WindowsPowerShell\v1.0\powershell.exe");
    let mut command = crate::tools::command(&powershell).ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "Windows PowerShell is missing"))?;
    let null = std::process::Stdio::null;
    let mut child = command
        .args(["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", SCRIPT])
        .env("PTERON_START_LINE", &line)
        .env("PTERON_START_FOLDER", folder)
        .stdin(null())
        .stdout(null())
        .stderr(null())
        .spawn()?;
    let end = std::time::Instant::now() + WMI_WAIT;
    loop {
        if let Some(status) = child.try_wait()? {
            return if status.success() { Ok(()) } else { Err(std::io::Error::other(format!("WMI did not start it ({status})"))) };
        }
        if std::time::Instant::now() >= end {
            let _ = child.kill();
            let _ = child.wait();
            return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "WMI did not answer"));
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

// MARK: Task Scheduler

/// Task Scheduler's own answers, through its COM interfaces, where `schtasks` says only that
/// it failed, in the user's language: whether a task is there, and removing one, which tells
/// a task that is not there from one that could not be removed.
mod tasks {
    use std::ffi::c_void;
    use std::ptr::{null, null_mut};
    use windows_sys::core::{BSTR, GUID, HRESULT};
    use windows_sys::Win32::Foundation::{SysAllocString, SysFreeString, ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND, RPC_E_CHANGED_MODE};
    use windows_sys::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};

    /// `TaskScheduler` and `ITaskService`, from taskschd.h.
    const CLSID_TASK_SCHEDULER: GUID = GUID::from_u128(0x0f87369f_a4e5_4cfc_bd3e_73e6154572dd);
    const IID_ITASK_SERVICE: GUID = GUID::from_u128(0x2faba4c7_4da9_4013_9697_20cc3fd40f85);
    /// Places in the interfaces' tables of methods (taskschd.h), after IUnknown's three and
    /// IDispatch's four.
    const RELEASE: usize = 2;
    const SERVICE_GET_FOLDER: usize = 7;
    const SERVICE_CONNECT: usize = 10;
    const FOLDER_GET_TASK: usize = 13;
    const FOLDER_DELETE_TASK: usize = 15;

    /// An empty VARIANT, as `ITaskService::Connect` takes four of them by value: its type
    /// (VT_EMPTY, 0), three reserved words and the value's room, 24 bytes on a 64-bit system.
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Empty {
        vt: u16,
        reserved: [u16; 3],
        value: [usize; 2],
    }
    const _: () = assert!(size_of::<Empty>() == 8 + 2 * size_of::<usize>());
    const EMPTY: Empty = Empty { vt: 0, reserved: [0; 3], value: [0; 2] };

    /// HRESULT_FROM_WIN32's facility: the low word is a Win32 error.
    fn error(hr: HRESULT) -> std::io::Error {
        if (hr as u32) & 0xffff_0000 == 0x8007_0000 {
            std::io::Error::from_raw_os_error((hr as u32 & 0xffff) as i32)
        } else {
            std::io::Error::other(format!("Task Scheduler answered 0x{:08X}", hr as u32))
        }
    }

    /// Not there: the task, or a folder on its way.
    fn not_found(hr: HRESULT) -> bool {
        (hr as u32) & 0xffff_0000 == 0x8007_0000 && matches!(hr as u32 & 0xffff, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND)
    }

    /// COM on this thread, from `CoInitializeEx` to `CoUninitialize`. A thread that has COM
    /// already, of the other kind, keeps it and is not uninitialized.
    struct Apartment(bool);

    impl Apartment {
        fn enter() -> std::io::Result<Apartment> {
            // Safe: a plain call; the matching CoUninitialize is in Drop.
            match unsafe { CoInitializeEx(null(), COINIT_MULTITHREADED as u32) } {
                hr if hr >= 0 => Ok(Apartment(true)),
                RPC_E_CHANGED_MODE => Ok(Apartment(false)),
                hr => Err(error(hr)),
            }
        }
    }

    impl Drop for Apartment {
        fn drop(&mut self) {
            if self.0 {
                // Safe: this thread's CoInitializeEx succeeded.
                unsafe { CoUninitialize() };
            }
        }
    }

    /// An interface pointer this program holds a reference to, released when dropped.
    struct Object(*mut c_void);

    impl Object {
        /// The method at `index` of the interface's table, as the function type `F`.
        ///
        /// Safety: `F` must be that method's signature.
        unsafe fn method<F: Copy>(&self, index: usize) -> F {
            // Safe: a live interface pointer points at its table of methods.
            unsafe {
                let table = *(self.0 as *const *const usize);
                std::mem::transmute_copy(&*table.add(index))
            }
        }
    }

    impl Drop for Object {
        fn drop(&mut self) {
            // Safe: IUnknown::Release, third in every interface's table.
            unsafe { self.method::<unsafe extern "system" fn(*mut c_void) -> u32>(RELEASE)(self.0) };
        }
    }

    /// A BSTR this program allocated, freed when dropped.
    struct Text(BSTR);

    impl Text {
        fn new(s: &str) -> std::io::Result<Text> {
            let wide: Vec<u16> = s.encode_utf16().chain(Some(0)).collect();
            // Safe: the string ends in NUL.
            let b = unsafe { SysAllocString(wide.as_ptr()) };
            if b.is_null() { Err(std::io::ErrorKind::OutOfMemory.into()) } else { Ok(Text(b)) }
        }
    }

    impl Drop for Text {
        fn drop(&mut self) {
            // Safe: SysAllocString gave it.
            unsafe { SysFreeString(self.0) };
        }
    }

    /// Task Scheduler's root folder, connected as this user. The fields drop in order: the
    /// folder, the service, then COM.
    struct Root {
        folder: Object,
        _service: Object,
        _apartment: Apartment,
    }

    type GetFn = unsafe extern "system" fn(*mut c_void, BSTR, *mut *mut c_void) -> HRESULT;

    impl Root {
        fn open() -> std::io::Result<Root> {
            let apartment = Apartment::enter()?;
            let mut raw = null_mut();
            // Safe: the GUIDs are Task Scheduler's; `raw` is ours to write.
            let hr = unsafe { CoCreateInstance(&CLSID_TASK_SCHEDULER, null_mut(), CLSCTX_INPROC_SERVER, &IID_ITASK_SERVICE, &mut raw) };
            if hr < 0 {
                return Err(error(hr));
            }
            let service = Object(raw);
            // Safe: ITaskService::Connect, with empty VARIANTs: this computer, this user.
            let hr = unsafe { service.method::<unsafe extern "system" fn(*mut c_void, Empty, Empty, Empty, Empty) -> HRESULT>(SERVICE_CONNECT)(service.0, EMPTY, EMPTY, EMPTY, EMPTY) };
            if hr < 0 {
                return Err(error(hr));
            }
            let root = Text::new("\\")?;
            let mut raw = null_mut();
            // Safe: ITaskService::GetFolder; `raw` is ours to write.
            let hr = unsafe { service.method::<GetFn>(SERVICE_GET_FOLDER)(service.0, root.0, &mut raw) };
            if hr < 0 {
                return Err(error(hr));
            }
            Ok(Root { folder: Object(raw), _service: service, _apartment: apartment })
        }
    }

    /// Whether the task `name` is in the root folder. An error when Task Scheduler can't be
    /// asked, or won't say.
    pub fn exists(name: &str) -> std::io::Result<bool> {
        let root = Root::open()?;
        let name = Text::new(name)?;
        let mut raw = null_mut();
        // Safe: ITaskFolder::GetTask; `raw` is ours to write.
        let hr = unsafe { root.folder.method::<GetFn>(FOLDER_GET_TASK)(root.folder.0, name.0, &mut raw) };
        match hr {
            hr if hr >= 0 => {
                drop(Object(raw));
                Ok(true)
            }
            hr if not_found(hr) => Ok(false),
            hr => Err(error(hr)),
        }
    }

    /// Removes the task `name` from the root folder. False when there was none; an error when
    /// it is there and could not be removed, or Task Scheduler can't be asked.
    pub fn delete(name: &str) -> std::io::Result<bool> {
        let root = Root::open()?;
        let name = Text::new(name)?;
        // Safe: ITaskFolder::DeleteTask; its flags must be 0.
        let hr = unsafe { root.folder.method::<unsafe extern "system" fn(*mut c_void, BSTR, i32) -> HRESULT>(FOLDER_DELETE_TASK)(root.folder.0, name.0, 0) };
        match hr {
            hr if hr >= 0 => Ok(true),
            hr if not_found(hr) => Ok(false),
            hr => Err(error(hr)),
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn task_scheduler_says_not_found_apart_from_failed() {
            assert!(not_found(0x8007_0002_u32 as i32) && not_found(0x8007_0003_u32 as i32));
            assert!(!not_found(0x8007_0005_u32 as i32) && !not_found(0x8004_1318_u32 as i32) && !not_found(0));
            assert_eq!(error(0x8007_0005_u32 as i32).raw_os_error(), Some(5));
            assert!(error(0x8004_1318_u32 as i32).to_string().contains("0x80041318"));
        }
    }
}

/// Whether this user's task `name` is in Task Scheduler's root folder.
pub fn task_exists(name: &str) -> std::io::Result<bool> {
    tasks::exists(name)
}

/// Removes the task `name` from Task Scheduler's root folder. False when there was none.
pub fn delete_task(name: &str) -> std::io::Result<bool> {
    tasks::delete(name)
}

// MARK: The registry

/// The text value `name` under `HKEY_CURRENT_USER\<key>`. None when it is not there.
pub fn user_value(key: &str, name: &str) -> Option<String> {
    use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_SZ};
    let (key, name) = (wide(OsStr::new(key)), wide(OsStr::new(name)));
    let mut bytes = 0u32;
    // Safe: the names end in NUL; this asks for the size only.
    if unsafe { RegGetValueW(HKEY_CURRENT_USER, key.as_ptr(), name.as_ptr(), RRF_RT_REG_SZ, null_mut(), null_mut(), &mut bytes) } != ERROR_SUCCESS {
        return None;
    }
    let mut buf = vec![0u16; (bytes as usize).div_ceil(2) + 1];
    let mut bytes = (buf.len() * 2) as u32;
    // Safe: the buffer holds `bytes` bytes.
    if unsafe { RegGetValueW(HKEY_CURRENT_USER, key.as_ptr(), name.as_ptr(), RRF_RT_REG_SZ, null_mut(), buf.as_mut_ptr().cast(), &mut bytes) } != ERROR_SUCCESS {
        return None;
    }
    let text = &buf[..(bytes as usize / 2).min(buf.len())];
    Some(String::from_utf16_lossy(&text[..text.iter().position(|c| *c == 0).unwrap_or(text.len())]))
}

/// The number `name` under `HKEY_CURRENT_USER\<key>`. None when it is not there.
fn user_number(key: &str, name: &str) -> Option<u32> {
    use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD};
    let (key, name) = (wide(OsStr::new(key)), wide(OsStr::new(name)));
    let (mut value, mut bytes) = (0u32, 4u32);
    // Safe: the names end in NUL, and the value has room for the four bytes of a DWORD.
    let got = unsafe { RegGetValueW(HKEY_CURRENT_USER, key.as_ptr(), name.as_ptr(), RRF_RT_REG_DWORD, null_mut(), (&mut value as *mut u32).cast(), &mut bytes) };
    (got == ERROR_SUCCESS).then_some(value)
}

/// Sets the text value `name` under `HKEY_CURRENT_USER\<key>` to `text`, making the key when
/// it is not there.
pub fn set_user_value(key: &str, name: &str, text: &str) -> std::io::Result<()> {
    use windows_sys::Win32::System::Registry::{RegCloseKey, RegCreateKeyExW, RegSetValueExW, HKEY, HKEY_CURRENT_USER, KEY_SET_VALUE, REG_OPTION_NON_VOLATILE, REG_SZ};
    let (key, name, text) = (wide(OsStr::new(key)), wide(OsStr::new(name)), wide(OsStr::new(text)));
    let mut opened: HKEY = null_mut();
    // Safe: the name ends in NUL; `opened` is ours to write and is closed below.
    let made = unsafe { RegCreateKeyExW(HKEY_CURRENT_USER, key.as_ptr(), 0, null(), REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, null(), &mut opened, null_mut()) };
    if made != ERROR_SUCCESS {
        return Err(std::io::Error::from_raw_os_error(made as i32));
    }
    // Safe: the key is open to set values; the text with its NUL is `len * 2` bytes.
    let set = unsafe { RegSetValueExW(opened, name.as_ptr(), 0, REG_SZ, text.as_ptr().cast(), (text.len() * 2) as u32) };
    // Safe: the key was opened above.
    unsafe { RegCloseKey(opened) };
    match set {
        ERROR_SUCCESS => Ok(()),
        e => Err(std::io::Error::from_raw_os_error(e as i32)),
    }
}

/// Removes the value `name` under `HKEY_CURRENT_USER\<key>`. True when there was one.
pub fn delete_user_value(key: &str, name: &str) -> std::io::Result<bool> {
    use windows_sys::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND};
    use windows_sys::Win32::System::Registry::{RegDeleteKeyValueW, HKEY_CURRENT_USER};
    let (key, name) = (wide(OsStr::new(key)), wide(OsStr::new(name)));
    // Safe: the names end in NUL.
    match unsafe { RegDeleteKeyValueW(HKEY_CURRENT_USER, key.as_ptr(), name.as_ptr()) } {
        ERROR_SUCCESS => Ok(true),
        ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND => Ok(false),
        e => Err(std::io::Error::from_raw_os_error(e as i32)),
    }
}

// MARK: The console

/// The console's input handle and the mode it had, while `read_console_hidden` has changed
/// it, for the handler that puts it back when the program is ended from the keyboard.
static CONSOLE_MODE: std::sync::Mutex<Option<(usize, u32)>> = std::sync::Mutex::new(None);

/// Puts the console's mode back as Ctrl-Break or the console's closing ends the program, then
/// lets the program end as it would have.
unsafe extern "system" fn put_mode_back(_event: u32) -> windows_sys::core::BOOL {
    use windows_sys::Win32::System::Console::SetConsoleMode;
    if let Ok(Some((handle, mode))) = CONSOLE_MODE.try_lock().map(|saved| *saved) {
        // Safe: the handle stays open while it is saved here.
        unsafe { SetConsoleMode(handle as HANDLE, mode) };
    }
    0
}

/// Puts the console's mode back and stops listening, however reading ends.
struct ModeBack(HANDLE, u32);

impl Drop for ModeBack {
    fn drop(&mut self) {
        use windows_sys::Win32::System::Console::{SetConsoleCtrlHandler, SetConsoleMode};
        // Safe: the handle is the console's input, still open; the handler was added before.
        unsafe {
            SetConsoleMode(self.0, self.1);
            SetConsoleCtrlHandler(Some(put_mode_back), 0);
        }
        *CONSOLE_MODE.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

/// Reads keys from this process's console, the console itself even when the input is
/// redirected, with nothing shown: the console's echo, its line editing and its handling of
/// Ctrl-C are off while it reads, so each key comes as it is typed, Ctrl-C as a character.
/// Keys typed before the echo went off are thrown away, so only what is typed after `ready`
/// counts. `ready` is written to the console itself, even when the output is redirected, once
/// the echo is off and those keys are gone: an OSC 7501 record that tells the phone app it may
/// type now. `each` gets every character and says when what it read is complete. The
/// console's mode is put back however this ends, Ctrl-Break and the console's closing included.
pub fn read_console_hidden<R>(ready: &str, mut each: impl FnMut(char) -> Option<R>) -> std::io::Result<R> {
    use windows_sys::Win32::System::Console::{
        FlushConsoleInputBuffer, GetConsoleMode, ReadConsoleW, SetConsoleCtrlHandler, SetConsoleMode, ENABLE_ECHO_INPUT, ENABLE_LINE_INPUT,
        ENABLE_PROCESSED_INPUT,
    };
    let name = wide(OsStr::new("CONIN$"));
    // Safe: the name ends in NUL; no security attributes are passed.
    let input = unsafe { CreateFileW(name.as_ptr(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null(), OPEN_EXISTING, 0, null_mut()) };
    if input == INVALID_HANDLE_VALUE {
        return Err(std::io::Error::last_os_error());
    }
    // Safe: CreateFileW gave a handle that nothing else owns.
    let input = unsafe { OwnedHandle::from_raw_handle(input) };
    let handle = input.as_raw_handle();
    let mut mode = 0;
    // Safe: the handle is the console's input; `mode` is ours to write.
    if unsafe { GetConsoleMode(handle, &mut mode) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    *CONSOLE_MODE.lock().unwrap_or_else(|e| e.into_inner()) = Some((handle as usize, mode));
    // Safe: a handler of the right kind; it is removed by ModeBack.
    unsafe { SetConsoleCtrlHandler(Some(put_mode_back), 1) };
    let _back = ModeBack(handle, mode);
    // Safe: the handle is the console's input.
    if unsafe { SetConsoleMode(handle, mode & !(ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT)) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    // Safe: the handle is the console's input.
    if unsafe { FlushConsoleInputBuffer(handle) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    write_console(ready)?;
    let mut buf = [0u16; 64];
    loop {
        let mut read = 0u32;
        // Safe: the buffer holds `buf.len()` characters; `read` is ours to write.
        if unsafe { ReadConsoleW(handle, buf.as_mut_ptr().cast(), buf.len() as u32, &mut read, null()) } == 0 {
            return Err(std::io::Error::last_os_error());
        }
        if read == 0 {
            return Err(std::io::ErrorKind::UnexpectedEof.into());
        }
        for key in char::decode_utf16(buf[..read as usize].iter().copied()) {
            if let Some(done) = each(key.unwrap_or(char::REPLACEMENT_CHARACTER)) {
                return Ok(done);
            }
        }
    }
}

/// Writes text to this process's console itself (`CONOUT$`), even when its output is
/// redirected, as UTF-16, whole.
fn write_console(text: &str) -> std::io::Result<()> {
    use windows_sys::Win32::System::Console::WriteConsoleW;
    let name = wide(OsStr::new("CONOUT$"));
    // Safe: the name ends in NUL; no security attributes are passed.
    let output = unsafe { CreateFileW(name.as_ptr(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null(), OPEN_EXISTING, 0, null_mut()) };
    if output == INVALID_HANDLE_VALUE {
        return Err(std::io::Error::last_os_error());
    }
    // Safe: CreateFileW gave a handle that nothing else owns.
    let output = unsafe { OwnedHandle::from_raw_handle(output) };
    let text: Vec<u16> = text.encode_utf16().collect();
    let mut done = 0;
    while done < text.len() {
        let mut wrote = 0u32;
        let left = &text[done..];
        // Safe: the slice holds `left.len()` characters; `wrote` is ours to write.
        if unsafe { WriteConsoleW(output.as_raw_handle(), left.as_ptr().cast(), left.len() as u32, &mut wrote, null()) } == 0 {
            return Err(std::io::Error::last_os_error());
        }
        if wrote == 0 {
            return Err(std::io::ErrorKind::WriteZero.into());
        }
        done += wrote as usize;
    }
    Ok(())
}

// MARK: Sleep and load

/// What the computer runs on. Windows counts a UPS it knows of as a battery.
pub fn supply() -> crate::idle::Supply {
    use crate::idle::Supply;
    use windows_sys::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};
    let mut s = SYSTEM_POWER_STATUS::default();
    // Safe: the struct is ours to write.
    if unsafe { GetSystemPowerStatus(&mut s) } == 0 {
        return Supply::Unknown;
    }
    supply_of(s.ACLineStatus, s.BatteryFlag)
}

fn supply_of(line: u8, battery: u8) -> crate::idle::Supply {
    use crate::idle::Supply;
    const NO_BATTERY: u8 = 128;
    const UNKNOWN: u8 = 255;
    match (line, battery) {
        (1, _) => Supply::Mains,
        (0, _) => Supply::Battery,
        (_, flag) if flag != UNKNOWN && flag & NO_BATTERY != 0 => Supply::Mains,
        _ => Supply::Unknown,
    }
}

/// A power request. Windows ends it with this process or with its handle.
struct Request(OwnedHandle);

impl Request {
    fn new() -> Option<Request> {
        use windows_sys::Win32::System::Power::{PowerCreateRequest, PowerRequestSystemRequired, PowerSetRequest};
        use windows_sys::Win32::System::SystemServices::POWER_REQUEST_CONTEXT_VERSION;
        use windows_sys::Win32::System::Threading::{POWER_REQUEST_CONTEXT_SIMPLE_STRING, REASON_CONTEXT, REASON_CONTEXT_0};
        let mut why = wide(OsStr::new(concat!(crate::beacon_name!(), ": an agent is working")));
        let context = REASON_CONTEXT {
            Version: POWER_REQUEST_CONTEXT_VERSION,
            Flags: POWER_REQUEST_CONTEXT_SIMPLE_STRING,
            Reason: REASON_CONTEXT_0 { SimpleReasonString: why.as_mut_ptr() },
        };
        // Safe: the context and its text, which ends in NUL, live through the call.
        let handle = unsafe { PowerCreateRequest(&context) };
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return None;
        }
        // Safe: PowerCreateRequest gave a handle that nothing else owns.
        let request = Request(unsafe { OwnedHandle::from_raw_handle(handle) });
        // Safe: the handle is an open power request.
        (unsafe { PowerSetRequest(request.0.as_raw_handle(), PowerRequestSystemRequired) } != 0).then_some(request)
    }
}

impl Drop for Request {
    fn drop(&mut self) {
        use windows_sys::Win32::System::Power::{PowerClearRequest, PowerRequestSystemRequired};
        // Safe: the handle is an open power request; closing it comes right after.
        unsafe { PowerClearRequest(self.0.as_raw_handle(), PowerRequestSystemRequired) };
    }
}

/// The request, on a thread that ends it after `awake::LEASE`, which Windows can't: a Beacon that
/// hangs keeps no computer awake.
struct Lease {
    request: std::sync::Arc<std::sync::Mutex<Option<Request>>>,
    /// Closed when this goes: the thread ends.
    _alive: std::sync::mpsc::Sender<()>,
}

impl crate::idle::Held for Lease {
    fn holds(&mut self) -> bool {
        self.request.lock().is_ok_and(|r| r.is_some())
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        if let Ok(mut request) = self.request.lock() {
            request.take();
        }
    }
}

pub fn can_hold_awake() -> bool {
    true
}

pub fn hold_awake() -> Option<Box<dyn crate::idle::Held>> {
    hold_for(crate::awake::LEASE).map(|lease| Box::new(lease) as Box<dyn crate::idle::Held>)
}

fn hold_for(time: Duration) -> Option<Lease> {
    let request = std::sync::Arc::new(std::sync::Mutex::new(Some(Request::new()?)));
    let (alive, gone) = std::sync::mpsc::channel::<()>();
    let theirs = request.clone();
    let watch = move || {
        let _ = gone.recv_timeout(time);
        if let Ok(mut request) = theirs.lock() {
            request.take();
        }
    };
    std::thread::Builder::new().name("awake".into()).stack_size(64 * 1024).spawn(watch).ok()?;
    Some(Lease { request, _alive: alive })
}

/// The processors' time since the start and the memory in use. Short of memory: more than nine
/// tenths are used.
pub fn load() -> crate::load::Sample {
    use windows_sys::Win32::Foundation::FILETIME;
    use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    use windows_sys::Win32::System::Threading::GetSystemTimes;
    let (mut idle, mut kernel, mut user) = (FILETIME::default(), FILETIME::default(), FILETIME::default());
    let mut memory = MEMORYSTATUSEX { dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32, ..Default::default() };
    // Safe: the structs are ours to write, and the last one says how long it is.
    let (times, status) = unsafe { (GetSystemTimes(&mut idle, &mut kernel, &mut user), GlobalMemoryStatusEx(&mut memory)) };
    let n = |t: FILETIME| u64::from(t.dwHighDateTime) << 32 | u64::from(t.dwLowDateTime);
    // The kernel's time has the idle time in it.
    let all = n(kernel).saturating_add(n(user));
    crate::load::Sample {
        cpu: (times != 0).then(|| crate::load::Cpu::Times { busy: all.saturating_sub(n(idle)), all }),
        memory_short: (status != 0).then_some(memory.dwMemoryLoad > 90),
    }
}

// MARK: The system's name

/// The build number and the release name (`26100`, `24H2`) Windows keeps in its registry.
pub fn version() -> (Option<String>, Option<String>) {
    (registry_text("CurrentBuildNumber"), registry_text("DisplayVersion"))
}

/// A text value of `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion`.
fn registry_text(value: &str) -> Option<String> {
    use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ};
    let key = wide(OsStr::new(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion"));
    let value = wide(OsStr::new(value));
    let mut buf = [0u16; 128];
    let mut bytes = (buf.len() * 2) as u32;
    // Safe: the names end in NUL; the buffer holds `bytes` bytes.
    let read = unsafe { RegGetValueW(HKEY_LOCAL_MACHINE, key.as_ptr(), value.as_ptr(), RRF_RT_REG_SZ, null_mut(), buf.as_mut_ptr().cast(), &mut bytes) };
    if read != ERROR_SUCCESS {
        return None;
    }
    let text = &buf[..(bytes as usize / 2)];
    Some(String::from_utf16_lossy(&text[..text.iter().position(|c| *c == 0).unwrap_or(text.len())]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pc_without_a_battery_runs_on_mains_and_one_in_doubt_does_not() {
        use crate::idle::Supply::{Battery, Mains, Unknown};
        // The line (0 off, 1 on, 255 unknown) and the battery's flags (128 none, 255 unknown).
        for (line, battery, supply) in [(1, 8, Mains), (1, 128, Mains), (0, 1, Battery), (0, 128, Battery), (255, 128, Mains), (255, 255, Unknown), (255, 1, Unknown)] {
            assert_eq!(supply_of(line, battery), supply, "{line} {battery}");
        }
    }

    #[test]
    fn a_hold_ends_after_its_time_and_when_it_is_let_go() {
        use crate::idle::Held;
        let mut held = hold_for(Duration::from_secs(60)).unwrap();
        assert!(held.holds());
        let request = held.request.clone();
        drop(held);
        assert!(request.lock().unwrap().is_none(), "at once");
        let mut short = hold_for(Duration::from_millis(50)).unwrap();
        for _ in 0..200 {
            if !short.holds() {
                return;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        panic!("it outlived its time");
    }

    fn temp(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("platform-{tag}-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn this_user_has_a_sid_and_an_id() {
        let sid = user_sid().expect("the token's user");
        assert!(sid.starts_with("S-1-5-"), "{sid}");
        assert_eq!(user_id(), sid.rsplit('-').next().unwrap().parse::<u32>().unwrap());
        assert_ne!(user_id(), OTHER_USER);
    }

    #[test]
    fn a_private_file_is_this_users_alone_and_is_checked_as_such() {
        let dir = temp("private");
        let file = dir.join("secret.json");
        write_private(&file, b"{}").unwrap();
        assert_eq!(std::fs::read(&file).unwrap(), b"{}");
        let (_, m) = open_owned_private(&file, user_id()).expect("a private file of this user's");
        assert_eq!(m.len(), 2);
        // Written again, through the rename.
        let before = file_stamp(&file).unwrap();
        write_private(&file, b"{\"a\":1}").unwrap();
        assert_ne!(file_stamp(&file).unwrap(), before);
        // Not twice under one name.
        assert!(create_private(&file).is_err());
        // Another user's id is never this one's.
        assert!(open_owned_private(&file, OTHER_USER).is_none());
        // A file written as any other, made private afterwards.
        let plain = dir.join("plain.json");
        std::fs::write(&plain, b"x").unwrap();
        make_private(&plain).unwrap();
        assert!(open_owned_private(&plain, user_id()).is_some());
        assert!(open_owned_private(&dir, user_id()).is_none(), "a folder is no file");
        assert!(open_owned_private(&dir.join("missing"), user_id()).is_none());
        // The state folder: made private with what is above it, and left as it is when there.
        let state = dir.join("a").join("state");
        create_state_dir(&state).unwrap();
        create_state_dir(&state).unwrap();
        std::fs::write(state.join("plain"), b"z").unwrap();
        make_private(&state.join("plain")).unwrap();
        assert!(open_owned_private(&state.join("plain"), user_id()).is_some());
        // A private folder, and a file made in it.
        let inner = dir.join("inner");
        create_private_dir(&inner).unwrap();
        assert!(create_private_dir(&inner).is_err());
        std::io::Write::write_all(&mut create_private(&inner.join("f")).unwrap(), b"y").unwrap();
        assert!(open_owned_private(&inner.join("f"), user_id()).is_some());
        // open_private keeps what is there.
        drop(open_private(&inner.join("f")).unwrap());
        assert_eq!(std::fs::read(inner.join("f")).unwrap(), b"y");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_file_everyone_may_read_is_not_private() {
        let dir = temp("public");
        let file = dir.join("open.json");
        std::fs::write(&file, b"{}").unwrap();
        let everyone = crate::tools::command(tool_dirs()[0].join("icacls.exe")).unwrap().arg(&file).args(["/grant", "*S-1-1-0:R"]).output().unwrap();
        assert!(everyone.status.success(), "{everyone:?}");
        assert!(open_owned_private(&file, user_id()).is_none());
        make_private(&file).unwrap();
        assert!(open_owned_private(&file, user_id()).is_some());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn this_process_and_its_child_are_seen() {
        let me = process(std::process::id()).expect("this process");
        assert_eq!(me.uid, user_id());
        assert!(me.name.to_ascii_lowercase().ends_with(".exe") && me.path.to_ascii_lowercase().ends_with(&me.name.to_ascii_lowercase()), "{me:?}");
        assert_eq!((me.pgid, me.sid, me.tty_pgid), (0, 0, None));
        let mut child = crate::tools::command(tool_dirs()[0].join("PING.EXE")).unwrap().args(["-n", "30", "127.0.0.1"]).stdout(std::process::Stdio::null()).spawn().unwrap();
        let p = process(child.id()).expect("the child");
        assert!(process_alive(u64::from(child.id())));
        child.kill().unwrap();
        child.wait().unwrap();
        assert_eq!((p.name.to_ascii_lowercase().as_str(), p.ppid, p.uid), ("ping.exe", std::process::id(), user_id()));
        assert!(!process_alive(u64::from(child.id())) || process(child.id()).is_some_and(|q| q.name != p.name));
        assert!(!process_alive(0) && !process_alive(u64::MAX));
        // The system's own process is not this user's.
        assert!(process(4).is_none_or(|s| s.uid == OTHER_USER));
    }

    #[test]
    fn the_local_folder_and_the_tools_are_where_windows_keeps_them() {
        let local = local_app_data();
        assert!(local.is_absolute() && local.is_dir(), "{local:?}");
        assert!(tool_dirs()[0].join("netstat.exe").is_file());
        assert!(crate::tools::program(Path::new("netstat.exe")).is_some());
        let (build, _) = version();
        assert!(build.is_some_and(|b| b.parse::<u32>().is_ok()));
    }

    #[test]
    fn a_program_in_the_systems_folders_is_trusted_and_one_elsewhere_is_not() {
        let cmd = tool_dirs()[0].join("cmd.exe");
        let trusted = own_program(&cmd, user_id()).expect("the system's own cmd.exe");
        assert_eq!(trusted.as_os_str().to_ascii_lowercase(), cmd.as_os_str().to_ascii_lowercase());
        let dir = temp("program");
        let mine = dir.join("tool.exe");
        std::fs::copy(&cmd, &mine).unwrap();
        assert_eq!(own_program(&mine, user_id()), None);
        assert_eq!(own_program(Path::new("cmd.exe"), user_id()), None);
        std::fs::remove_dir_all(dir).unwrap();
        assert_eq!(strip_verbatim(PathBuf::from(r"\\?\C:\Windows")), PathBuf::from(r"C:\Windows"));
        assert_eq!(strip_verbatim(PathBuf::from(r"\\?\UNC\server\share")), PathBuf::from(r"\\?\UNC\server\share"));
    }

    #[test]
    fn a_pipe_nobody_serves_is_not_connected_to() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let e = rt.block_on(connect_pipe(&format!("zz-beacon-none-{}", std::process::id()))).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::NotFound, "{e}");
    }

    #[test]
    fn a_value_under_the_users_key_is_written_read_and_removed() {
        use windows_sys::Win32::System::Registry::{RegDeleteKeyW, HKEY_CURRENT_USER};
        let key = format!(r"Software\zz-beacon-test-{}", std::process::id());
        let text = r#""C:\Users\Zoë A\AppData\Local\zz beacon\rex-duo-helperw.exe" run --log-file --dry-run"#;
        assert_eq!(user_value(&key, "zz value"), None);
        assert!(!delete_user_value(&key, "zz value").unwrap());
        set_user_value(&key, "zz value", text).unwrap();
        assert_eq!(user_value(&key, "zz value").as_deref(), Some(text));
        set_user_value(&key, "zz value", "x").unwrap();
        assert_eq!(user_value(&key, "zz value").as_deref(), Some("x"));
        assert!(delete_user_value(&key, "zz value").unwrap());
        assert_eq!(user_value(&key, "zz value"), None);
        // Safe: the name ends in NUL; the key is this test's own, and empty.
        assert_eq!(unsafe { RegDeleteKeyW(HKEY_CURRENT_USER, wide(OsStr::new(&key)).as_ptr()) }, ERROR_SUCCESS);
    }

    /// The stop event: `ask_to_stop` reaches a `StopSignal` of this session, once, and finds
    /// no event when none is listened for. Run it while no Beacon of this user runs in this
    /// logon session: it would stop that one too.
    #[test]
    fn the_stop_event_ends_the_wait_once() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let mut stop = stop_signal().unwrap();
            assert!(stop.asked.is_some());
            assert!(ask_to_stop());
            tokio::time::timeout(Duration::from_secs(5), stop.wait()).await.expect("the event ends the wait");
            // Seen once: the event set itself back.
            assert!(tokio::time::timeout(Duration::from_millis(300), stop.wait()).await.is_err());
        });
    }

    #[test]
    fn a_process_is_held_from_its_check_to_its_end() {
        let ping = tool_dirs()[0].join("PING.EXE");
        let mut child = crate::tools::command(&ping).unwrap().args(["-n", "30", "127.0.0.1"]).stdout(std::process::Stdio::null()).spawn().unwrap();
        let held = hold_processes("PING.EXE");
        assert!(held.iter().any(|h| h.pid() == child.id()));
        assert!(Held::open(child.id(), &["zz-nothing.exe"]).is_none(), "the program's name is checked through the handle");
        assert!(Held::open(std::process::id(), &["PING.EXE"]).is_none());
        let held: Vec<Held> = held.into_iter().filter(|h| h.pid() == child.id()).collect();
        let began = std::time::Instant::now();
        let held = wait_for_exit(held, Duration::from_millis(200));
        assert_eq!(held.len(), 1);
        assert!(began.elapsed() >= Duration::from_millis(150));
        assert!(held[0].terminate());
        child.wait().unwrap();
        // Its creation time, through the handle, is its own: later than this process's,
        // which reads the same through a handle as by itself.
        let created = held[0].created().unwrap();
        assert!(created > own_creation_time().unwrap());
        let me = std::env::current_exe().unwrap();
        let me = Held::open(std::process::id(), &[me.file_name().unwrap().to_str().unwrap()]).unwrap();
        assert_eq!(me.created(), own_creation_time());
        // Ended, and still held: its id is not given to another process meanwhile, and the
        // handle that was checked says it ended.
        assert!(Held::open(child.id(), &["PING.EXE"]).is_none());
        assert_eq!(held[0].created(), Some(created), "an ended process keeps its creation time");
        assert!(wait_for_exit(held, Duration::from_secs(5)).is_empty());
    }

    #[test]
    fn a_program_started_apart_runs_on_its_own() {
        let dir = temp("detached");
        let ping = dir.join("zz ping.exe");
        std::fs::copy(tool_dirs()[0].join("PING.EXE"), &ping).unwrap();
        // Apart where the job allows a breakaway (a Rex tab); through WMI where it doesn't (CI's
        // runner): both leave a program that runs on its own.
        let how = start_detached(&ping, &["-n", "30", "127.0.0.1"]).unwrap();
        assert!(matches!(how, Detached::Apart | Detached::ThroughWmi), "{how:?}");
        let started = hold_processes("zz ping.exe");
        assert_eq!(started.len(), 1);
        assert!(started[0].terminate());
        assert!(wait_for_exit(started, Duration::from_secs(5)).is_empty());
        assert!(start_detached::<&str>(Path::new("ping.exe"), &[]).is_err(), "a bare name is no program to start");
        // Through WMI, as when the job refuses a breakaway.
        start_through_wmi(&ping, &["-n", "30", "127.0.0.1"]).unwrap();
        let end = std::time::Instant::now() + Duration::from_secs(10);
        let started = loop {
            let found = hold_processes("zz ping.exe");
            if !found.is_empty() || std::time::Instant::now() > end {
                break found;
            }
            std::thread::sleep(Duration::from_millis(100));
        };
        assert_eq!(started.len(), 1);
        assert!(started[0].terminate());
        assert!(wait_for_exit(started, Duration::from_secs(5)).is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_command_line_for_wmi_is_plain_or_none() {
        let p = Path::new(r"C:\Users\Zoë A\zz beacon\rex-duo-helperw.exe");
        assert_eq!(plain_command_line(p, &["run", "--log-file", "--session", "session:01a2"]).unwrap(), r#""C:\Users\Zoë A\zz beacon\rex-duo-helperw.exe" run --log-file --session session:01a2"#);
        assert_eq!(plain_command_line(p, &["a b"]), None);
        assert_eq!(plain_command_line(p, &["a\"b"]), None);
        assert_eq!(plain_command_line(p, &[""]), None);
        assert_eq!(plain_command_line::<&str>(Path::new("C:\\a\"b.exe"), &[]), None);
    }

    /// Makes, finds and removes a task of this test's own in the root folder. Task Scheduler
    /// tells a task that is not there from one that is.
    #[test]
    fn a_task_is_found_and_removed() {
        let name = format!("zz-beacon-test-{}", std::process::id());
        assert!(!task_exists(&name).unwrap());
        assert!(!delete_task(&name).unwrap());
        let made = crate::tools::command("schtasks.exe")
            .unwrap()
            .args(["/create", "/tn", &name, "/tr", "cmd.exe /c exit", "/sc", "once", "/st", "23:59", "/f"])
            .output()
            .unwrap();
        assert!(made.status.success(), "{made:?}");
        assert!(task_exists(&name).unwrap());
        assert!(delete_task(&name).unwrap());
        assert!(!task_exists(&name).unwrap());
        assert!(!delete_task(&name).unwrap());
    }

    #[test]
    fn doctor_reads_the_state_folder_without_changing_it() {
        let dir = temp("check");
        let state = dir.join("state");
        assert_eq!(check_state_dir(&state), Ok(false));
        create_state_dir(&state).unwrap();
        assert_eq!(check_state_dir(&state), Ok(true));
        let everyone = icacls(&state, &["/grant", "*S-1-1-0:R"]);
        assert!(everyone.status.success(), "{everyone:?}");
        assert!(check_state_dir(&state).unwrap_err().contains("others can open it"));
        // Read, not changed: the entry is still there until Beacon next starts.
        assert!(check_state_dir(&state).is_err());
        create_state_dir(&state).unwrap();
        assert_eq!(check_state_dir(&state), Ok(true));
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A pipe `\\.\pipe\<name>` served by this process, with the security descriptor `sddl`.
    fn pipe_with(name: &str, sddl: &str) -> std::io::Result<tokio::net::windows::named_pipe::NamedPipeServer> {
        let text = wide(OsStr::new(sddl));
        let mut sd: PSECURITY_DESCRIPTOR = null_mut();
        // Safe: the text ends in NUL and `sd` is ours to write; Descriptor frees it.
        if unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(text.as_ptr(), SDDL_REVISION_1, &mut sd, null_mut()) } == 0 {
            return Err(std::io::Error::last_os_error());
        }
        let sd = Descriptor(sd);
        let mut attributes = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: 0 };
        // Safe: the attributes and the descriptor outlive the call.
        unsafe {
            tokio::net::windows::named_pipe::ServerOptions::new()
                .first_pipe_instance(true)
                .create_with_security_attributes_raw(format!(r"\\.\pipe\{name}"), (&mut attributes as *mut SECURITY_ATTRIBUTES).cast())
        }
    }

    #[test]
    fn a_pipe_this_user_serves_is_connected_to() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let name = format!("zz-beacon-test-{}", std::process::id());
            // As Rex makes its pipe: this user owns it and is the only one let in.
            let me = user_sid().unwrap();
            let server = pipe_with(&name, &format!("O:{me}D:P(A;;FA;;;{me})")).unwrap();
            let accept = tokio::spawn(async move { server.connect().await.map(|()| server) });
            let client = connect_pipe(&name).await.expect("this user's own pipe");
            drop(client);
            accept.await.unwrap().unwrap();
        });
    }

    #[test]
    fn a_pipe_is_refused_unless_its_owner_and_its_maker_are_this_user() {
        let me = own_sid().unwrap().to_vec();
        let path = r"\\.\pipe\x";
        let refusal = |owner: Option<&[u8]>, server: Option<(u32, &[u8])>, me: Option<&[u8]>| {
            pipe_refusal(path, owner.map(<[u8]>::to_vec), server.map(|(pid, sid)| (pid, sid.to_vec())), me)
        };
        assert_eq!(refusal(Some(&me), Some((7, &me)), Some(&me)), None);
        // A pipe someone else owns, whatever process is behind it now: the maker's id may
        // have been given to a process of this user's.
        assert!(refusal(Some(&ADMINS_SID), Some((7, &me)), Some(&me)).unwrap().contains("owned by another user (S-1-5-32-544)"));
        assert!(refusal(Some(&SYSTEM_SID), Some((7, &me)), Some(&me)).unwrap().contains("owned by another user (S-1-5-18)"));
        // This user's pipe, served by another user's process.
        assert!(refusal(Some(&me), Some((7, &SYSTEM_SID)), Some(&me)).unwrap().contains("process 7 of another user (S-1-5-18)"));
        // Anything that can't be read.
        assert!(refusal(None, Some((7, &me)), Some(&me)).unwrap().contains("can't tell who owns"));
        assert!(refusal(Some(&me), None, Some(&me)).unwrap().contains("can't tell whose process"));
        assert!(refusal(Some(&me), Some((7, &me)), None).is_some());
    }

    #[test]
    fn a_pipe_another_owner_has_is_not_connected_to() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let name = format!("zz-beacon-owner-{}", std::process::id());
            // Served by this very process, but owned by the administrators, which only an
            // elevated process may give its pipe.
            let me = user_sid().unwrap();
            let Ok(server) = pipe_with(&name, &format!("O:BAD:P(A;;FA;;;{me})")) else {
                eprintln!("not elevated: a pipe owned by the administrators can't be made here; only the rules are checked");
                return;
            };
            let accept = tokio::spawn(async move { server.connect().await });
            let e = connect_pipe(&name).await.unwrap_err();
            assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
            assert!(e.to_string().contains("owned by another user (S-1-5-32-544)"), "{e}");
            accept.abort();
        });
    }

    /// True when the folder or file at `path` lets this user alone in and takes nothing from the
    /// folder above.
    fn private_alone(path: &Path) -> bool {
        use windows_sys::Win32::Security::{GetSecurityDescriptorControl, SE_DACL_PROTECTED};
        let me = own_sid().unwrap();
        let Ok(dir) = open_dir(path) else { return false };
        let (mut dacl, mut sd) = (null_mut::<ACL>(), null_mut());
        // Safe: the handle is open with READ_CONTROL; the descriptor is freed below.
        if unsafe { GetSecurityInfo(dir.as_raw_handle(), SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, null_mut(), null_mut(), &mut dacl, null_mut(), &mut sd) } != ERROR_SUCCESS {
            return false;
        }
        let sd = Descriptor(sd);
        let (mut control, mut revision) = (0u16, 0u32);
        // Safe: the descriptor is valid and the two are ours to write.
        let protected = unsafe { GetSecurityDescriptorControl(sd.0, &mut control, &mut revision) } != 0 && control & SE_DACL_PROTECTED != 0;
        protected && !dacl.is_null() && acl_grants_only(dacl, |sid| sid == me)
    }

    fn icacls(path: &Path, args: &[&str]) -> std::process::Output {
        crate::tools::command(tool_dirs()[0].join("icacls.exe")).unwrap().arg(path).args(args).output().unwrap()
    }

    #[test]
    fn a_state_folder_that_is_there_already_is_made_this_users_alone() {
        let dir = temp("state-open");
        let state = dir.join("state");
        std::fs::create_dir(&state).unwrap();
        let everyone = icacls(&state, &["/grant", "*S-1-1-0:(OI)(CI)F"]);
        assert!(everyone.status.success(), "{everyone:?}");
        assert!(!private_alone(&state));
        create_state_dir(&state).unwrap();
        assert!(private_alone(&state));
        create_state_dir(&state).unwrap();
        assert!(private_alone(&state));
        // A file made in it afterwards takes on its list.
        let file = state.join("config.json");
        std::fs::write(&file, b"{}").unwrap();
        let listed = String::from_utf8_lossy(&icacls(&file, &[]).stdout).to_string();
        assert!(!listed.contains("Everyone") && !listed.contains("S-1-1-0"), "{listed}");
        // A folder made here is private from the start.
        let made = dir.join("a").join("made");
        create_state_dir(&made).unwrap();
        assert!(private_alone(&made));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_state_folder_that_is_a_link_is_refused() {
        let dir = temp("state-link");
        let target = dir.join("target");
        std::fs::create_dir(&target).unwrap();
        let link = dir.join("link");
        let made = crate::tools::command(tool_dirs()[0].join("cmd.exe")).unwrap().args(["/c", "mklink", "/J"]).arg(&link).arg(&target).output().unwrap();
        assert!(made.status.success(), "{made:?}");
        let e = create_state_dir(&link).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
        assert!(e.to_string().contains("reparse point"), "{e}");
        // Neither the link nor what it points to was changed.
        assert!(!private_alone(&target));
        std::fs::remove_dir(&link).unwrap();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_state_folder_someone_else_owns_is_refused_and_left_as_it_is() {
        let me = own_sid().unwrap();
        const DIR: u32 = FILE_ATTRIBUTE_DIRECTORY;
        assert_eq!(refusal(DIR, Some(me), me, true), None);
        // What Windows gives a folder made from an elevated prompt.
        assert_eq!(refusal(DIR, Some(&ADMINS_SID), me, true), None);
        assert!(refusal(DIR, Some(&SYSTEM_SID), me, true).unwrap().contains("owned by another user (S-1-5-18)"));
        assert!(refusal(DIR, None, me, true).is_some());
        assert!(refusal(DIR | FILE_ATTRIBUTE_REPARSE_POINT, Some(me), me, true).is_some());
        assert!(refusal(FILE_ATTRIBUTE_NORMAL, Some(me), me, true).is_some());
        // A real folder of the system's: giving it away takes an elevated process.
        let dir = temp("state-other");
        let state = dir.join("state");
        std::fs::create_dir(&state).unwrap();
        assert!(icacls(&state, &["/grant", "*S-1-1-0:(OI)(CI)F"]).status.success());
        if icacls(&state, &["/setowner", "*S-1-5-18"]).status.success() {
            let e = create_state_dir(&state).unwrap_err();
            assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
            assert!(e.to_string().contains("owned by another user (S-1-5-18)"), "{e}");
            let listed = String::from_utf8_lossy(&icacls(&state, &[]).stdout).to_string();
            assert!(listed.contains("Everyone") || listed.contains("S-1-1-0"), "left as it was: {listed}");
        } else {
            eprintln!("not elevated: a folder can't be given to the system here; only the rules are checked");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn the_folder_leaves_a_files_own_entries_and_reading_the_file_ends_them() {
        let dir = temp("secret-open");
        let state = dir.join("state");
        std::fs::create_dir(&state).unwrap();
        let file = state.join("devices.json");
        let phone = r#"[{"device_id":"a1b2c3d4","push_secret":"s","owner":"o"}]"#;
        std::fs::write(&file, phone).unwrap();
        // Entries of the file's own, as a copy from elsewhere or an earlier tool may leave.
        for who in ["*S-1-1-0:R", "*S-1-5-32-545:R"] {
            let granted = icacls(&file, &["/grant", who]);
            assert!(granted.status.success(), "{granted:?}");
        }
        let listed = || String::from_utf8_lossy(&icacls(&file, &[]).stdout).to_string();
        // The folder's own list does not reach them.
        create_state_dir(&state).unwrap();
        assert!(private_alone(&state));
        assert!(listed().contains("Everyone") || listed().contains("S-1-1-0"), "{}", listed());
        assert!(!private_alone(&file));
        // Loading the phones does, before the secrets are used, and keeps what the file holds.
        let store = crate::devices::DeviceStore::open_dry_run(file.clone());
        assert!(private_alone(&file), "{}", listed());
        assert!(!listed().contains("Everyone") && !listed().contains("S-1-1-0") && !listed().contains(r"BUILTIN\Users") && !listed().contains("S-1-5-32-545"), "{}", listed());
        assert_eq!(std::fs::read_to_string(&file).unwrap(), phone);
        drop(store);
        // A file read again is left private.
        assert_eq!(crate::platform::read_secret(&file).unwrap(), phone.as_bytes());
        assert!(private_alone(&file));
        // Not there.
        assert_eq!(open_secret(&state.join("missing")).unwrap_err().kind(), std::io::ErrorKind::NotFound);
        // A folder is no file.
        let e = open_secret(&state).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_secret_file_that_is_a_reparse_point_is_refused_and_left_as_it_is() {
        let dir = temp("secret-link");
        let target = dir.join("target");
        std::fs::create_dir(&target).unwrap();
        let real = dir.join("real.json");
        std::fs::write(&real, b"{}").unwrap();
        assert!(icacls(&real, &["/grant", "*S-1-1-0:R"]).status.success());
        let mklink = |args: &[&str], link: &Path, to: &Path| {
            crate::tools::command(tool_dirs()[0].join("cmd.exe")).unwrap().args(["/c", "mklink"]).args(args).arg(link).arg(to).output().unwrap()
        };
        // A junction needs no privilege.
        let junction = dir.join("identity.key");
        let made = mklink(&["/J"], &junction, &target);
        assert!(made.status.success(), "{made:?}");
        let e = open_secret(&junction).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
        assert!(e.to_string().contains("reparse point"), "{e}");
        assert!(!private_alone(&target));
        let key = crate::identity::HelperKey::load_or_create(&junction).err().expect("refused");
        assert!(key.contains("reparse point"), "{key}");
        std::fs::remove_dir(&junction).unwrap();
        // A file link takes Developer Mode or an elevated process.
        let link = dir.join("devices.json");
        if mklink(&[], &link, &real).status.success() {
            let e = open_secret(&link).unwrap_err();
            assert!(e.to_string().contains("reparse point"), "{e}");
            let listed = String::from_utf8_lossy(&icacls(&real, &[]).stdout).to_string();
            assert!(listed.contains("Everyone") || listed.contains("S-1-1-0"), "what it points to was left as it was: {listed}");
            std::fs::remove_file(&link).unwrap();
        } else {
            eprintln!("no symbolic links here: only the junction is checked");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_secret_file_someone_else_owns_is_refused() {
        let me = own_sid().unwrap();
        const FILE: u32 = FILE_ATTRIBUTE_NORMAL;
        assert_eq!(refusal(FILE, Some(me), me, false), None);
        assert_eq!(refusal(FILE, Some(&ADMINS_SID), me, false), None);
        assert!(refusal(FILE, Some(&SYSTEM_SID), me, false).unwrap().contains("owned by another user (S-1-5-18)"));
        assert!(refusal(FILE, None, me, false).is_some());
        assert!(refusal(FILE | FILE_ATTRIBUTE_REPARSE_POINT, Some(me), me, false).unwrap().contains("reparse point, not a file"));
        assert!(refusal(FILE_ATTRIBUTE_DIRECTORY, Some(me), me, false).unwrap().contains("not a file"));
        // A real file of the system's: giving it away takes an elevated process.
        let dir = temp("secret-other");
        let file = dir.join("devices.json");
        std::fs::write(&file, b"[]").unwrap();
        assert!(icacls(&file, &["/grant", "*S-1-1-0:R"]).status.success());
        if icacls(&file, &["/setowner", "*S-1-5-18"]).status.success() {
            let e = open_secret(&file).unwrap_err();
            assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
            assert!(e.to_string().contains("owned by another user (S-1-5-18)"), "{e}");
            let listed = String::from_utf8_lossy(&icacls(&file, &[]).stdout).to_string();
            assert!(listed.contains("Everyone") || listed.contains("S-1-1-0"), "left as it was: {listed}");
        } else {
            eprintln!("not elevated: a file can't be given to the system here; only the rules are checked");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
}
