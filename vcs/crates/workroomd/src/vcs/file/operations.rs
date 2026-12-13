//! The Files tree's file operations (#902), version 5 of `Service::File`: `create_file`,
//! `create_directory`, `rename`, `duplicate` and `delete`. Each takes `root` and `path` (and
//! `rename` its `to`) and answers `{"path": …}`, the repository-relative path of what it made,
//! moved or deleted, as the request wrote it.
//!
//! **Where.** `path` and `to` are judged as written first, by `operation_path`: absolute or
//! through `..` is `Refused("outside the repository root")`, through `.git` in any case
//! `Refused("inside .git")`. Then only the PARENT folder is resolved, through any link on the way,
//! never the leaf: the item a request acts on is the name itself, so a link is renamed, copied or
//! deleted as a link. The real parent joined to the leaf must lie under the root's real path (by
//! component), must not be the root itself, and must run through no `.git`. The parent is opened
//! and its DESCRIPTOR checked again (`check_opened_folder`), and every later step names its item
//! relative to that descriptor, so a link swapped in after the check can't redirect it.
//!
//! **Deadlines.** The lookups and opens, which a link onto a hung mount blocks, run under
//! `FILESYSTEM_TIMEOUT` and count towards the cap on workers left behind, as a save's do. What
//! changes the disk runs on the request thread after the checks, never in a worker that could be
//! left behind to finish after the app was told it timed out. So the recursive work of a
//! `duplicate` or `delete` is not bounded: a huge folder can outlast the app's 45s request
//! timeout, and then still finishes, as the app's next listing shows.
//!
//! **Name clashes** answer `Exists` with the taken path. A name is always claimed atomically
//! (`O_EXCL`, `mkdirat`, `symlinkat`, an exclusive rename), never checked and then made.
//!
//! **What a delete or a failed duplicate removes.** A delete removes exactly the item named, and a
//! folder's contents by walking it through descriptors, never following a link and never opening
//! anything but a folder (with `O_NOFOLLOW`), so a FIFO is judged by `fstatat` alone. A duplicate
//! that fails part way removes its own copy and nothing else: it made that copy's top-level entry
//! with `O_EXCL`, `mkdirat` or `symlinkat` in this call, which is the proof it is ours.

use super::*;
use std::ffi::{CStr, CString, OsString};
use std::fs::File;

/// An operation whose folders cannot be looked up and opened before the deadline returns this.
const OPERATION_OPEN_TIMED_OUT: &str = "opening a folder timed out";

/// The highest `copy N` a duplicate tries before giving up.
const MAX_COPY_NUMBER: u32 = 10_000;

/// Flags for opening a folder to work in, without following a link at the leaf.
const FOLDER_NOFOLLOW: libc::c_int =
    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC;

fn needs_version_five(request: &Request, method: &str) -> Result<(), FileError> {
    if request.version < 5 {
        return Err(unsupported(&format!(
            "{method} needs file service version 5"
        )));
    }
    Ok(())
}

/// A path as an operation takes it, judged as written: `write_path`'s rule, except that a path
/// naming the root itself (`""`, `.`) is refused as that, and a trailing `/` is dropped.
fn operation_path(relative: &str) -> Result<&str, FileError> {
    if relative.starts_with('/') || relative.split('/').any(|part| part == "..") {
        return Err(FileError::Refused("outside the repository root".into()));
    }
    let relative = relative.trim_end_matches('/');
    if relative
        .split('/')
        .all(|part| part.is_empty() || part == ".")
    {
        return Err(FileError::Refused("the repository root itself".into()));
    }
    write_path(relative)
}

/// The request's root and its judged `path`.
fn root_and_path(request: &Request) -> Result<(PathBuf, &str), FileError> {
    let root = root_of(request)?;
    let relative = request
        .path
        .as_deref()
        .ok_or_else(|| unsupported("missing path"))?;
    Ok((root, operation_path(relative)?))
}

/// What an entry is, not following a link.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    File,
    Folder,
    Link,
    /// A FIFO, a socket or a device.
    Other,
}

/// An entry as `fstatat(AT_SYMLINK_NOFOLLOW)` found it.
#[derive(Clone, Copy, Debug)]
struct Entry {
    kind: Kind,
    /// `st_mode & 0o7777`.
    mode: u32,
    device: u64,
    inode: u64,
    links: u64,
}

/// What `name` in `folder` is, without following a link; `None` when there is nothing.
// The `stat` fields are narrower than `u64` on macOS and not on Linux.
#[allow(clippy::unnecessary_cast)]
fn entry_at(folder: &File, name: &CStr) -> std::io::Result<Option<Entry>> {
    // SAFETY: `folder` is open, `name` NUL-terminated, and `stat` is written before it is read.
    let stat = unsafe {
        let mut stat: libc::stat = std::mem::zeroed();
        if libc::fstatat(
            folder.as_raw_fd(),
            name.as_ptr(),
            &mut stat,
            libc::AT_SYMLINK_NOFOLLOW,
        ) != 0
        {
            let error = std::io::Error::last_os_error();
            return match error.raw_os_error() {
                Some(libc::ENOENT) => Ok(None),
                _ => Err(error),
            };
        }
        stat
    };
    let kind = match (stat.st_mode as u32) & (libc::S_IFMT as u32) {
        mode if mode == libc::S_IFREG as u32 => Kind::File,
        mode if mode == libc::S_IFDIR as u32 => Kind::Folder,
        mode if mode == libc::S_IFLNK as u32 => Kind::Link,
        _ => Kind::Other,
    };
    Ok(Some(Entry {
        kind,
        mode: (stat.st_mode as u32) & 0o7777,
        device: stat.st_dev as u64,
        inode: stat.st_ino as u64,
        links: stat.st_nlink as u64,
    }))
}

/// The folder a path is in, open and checked, and what an operation needs of its leaf.
struct Target {
    real_root: PathBuf,
    /// The real parent folder, or, when `missing` isn't empty, its deepest folder that exists.
    folder: File,
    /// Folders `create_file` and `create_directory` make between `folder` and `leaf`.
    missing: Vec<CString>,
    leaf: CString,
    /// The leaf, when `missing` is empty and there is something by that name.
    entry: Option<Entry>,
}

/// Resolve `relative`'s parent under `root`, never its leaf, check where it is, and open it. With
/// `make_folders`, a parent that doesn't exist yet is found as its deepest existing folder and the
/// names below it. Run under the deadline.
fn open_target(root: &Path, relative: &str, make_folders: bool) -> Result<Target, FileError> {
    let real_root = std::fs::canonicalize(root)?;
    let joined = root.join(relative);
    let (Some(parent), Some(leaf)) = (joined.parent(), joined.file_name()) else {
        return Err(FileError::Refused("the repository root itself".into()));
    };
    let mut parent = parent.to_path_buf();
    let mut missing: Vec<OsString> = Vec::new();
    let real_parent = loop {
        match std::fs::canonicalize(&parent) {
            Ok(real) => break real,
            Err(error) if error.raw_os_error() == Some(libc::ENOTDIR) => {
                return Err(FileError::Refused("not a folder".into()));
            }
            Err(error) if make_folders && error.kind() == std::io::ErrorKind::NotFound => {
                let (Some(up), Some(name)) = (parent.parent(), parent.file_name()) else {
                    return Err(error.into());
                };
                missing.push(name.to_owned());
                parent = up.to_path_buf();
            }
            Err(error) => return Err(error.into()),
        }
    };
    missing.reverse();
    let mut real_path = real_parent.clone();
    real_path.extend(&missing);
    real_path.push(leaf);
    let inside = real_path
        .strip_prefix(&real_root)
        .map_err(|_| FileError::Refused("outside the repository root".into()))?;
    if inside.as_os_str().is_empty() {
        return Err(FileError::Refused("the repository root itself".into()));
    }
    if has_git_component(inside) {
        return Err(FileError::Refused("inside .git".into()));
    }
    // The parent resolved to a file: `file.txt/new` names nothing that can be made.
    if !std::fs::metadata(&real_parent)?.is_dir() {
        return Err(FileError::Refused("not a folder".into()));
    }
    let folder = open_checked_folder(&real_root, &real_parent)?;
    let leaf = c_name(leaf)?;
    let entry = if missing.is_empty() {
        entry_at(&folder, &leaf)?
    } else {
        None
    };
    Ok(Target {
        real_root,
        folder,
        missing: missing
            .iter()
            .map(|name| c_name(name))
            .collect::<Result<_, _>>()?,
        leaf,
        entry,
    })
}

/// `work` under `FILESYSTEM_TIMEOUT`, refused at the cap on workers left behind.
fn bounded_lookup<T: Send + 'static>(
    abandoned: &'static AtomicUsize,
    work: impl FnOnce() -> Result<T, FileError> + Send + 'static,
) -> Result<T, FileError> {
    if let Some(error) = filesystem_capacity_error(abandoned, FILESYSTEM_OPERATIONS_BUSY) {
        return Err(error);
    }
    with_deadline(
        FILESYSTEM_TIMEOUT,
        OPERATION_OPEN_TIMED_OUT,
        abandoned,
        work,
    )
}

/// `open_target` under the deadline.
fn target(
    root: &Path,
    relative: &str,
    make_folders: bool,
    abandoned: &'static AtomicUsize,
) -> Result<Target, FileError> {
    let root = root.to_path_buf();
    let relative = relative.to_owned();
    bounded_lookup(abandoned, move || {
        open_target(&root, &relative, make_folders)
    })
}

fn not_found(relative: &str) -> FileError {
    FileError::NotFound(format!("{relative}: no such file or folder"))
}

/// `mkdirat(2)`.
fn make_folder_at(folder: &File, name: &CStr, mode: libc::mode_t) -> std::io::Result<()> {
    // SAFETY: `folder` is open and `name` NUL-terminated, both outliving the call.
    if unsafe { libc::mkdirat(folder.as_raw_fd(), name.as_ptr(), mode) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// `unlinkat(2)`.
fn unlink_at(folder: &File, name: &CStr, flags: libc::c_int) -> std::io::Result<()> {
    // SAFETY: `folder` is open and `name` NUL-terminated, both outliving the call.
    if unsafe { libc::unlinkat(folder.as_raw_fd(), name.as_ptr(), flags) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Make each of `target.missing` in turn below `target.folder`, 0o755 whatever the umask, and
/// answer the last: the folder the leaf goes in. Each is opened and checked, as the first was, so
/// one swapped for a link out of the root is refused. A folder someone else made meanwhile is used
/// and left as it is.
fn make_missing_folders(target: Target) -> Result<(File, CString), FileError> {
    let Target {
        real_root,
        mut folder,
        missing,
        leaf,
        ..
    } = target;
    for name in &missing {
        let made = match make_folder_at(&folder, name, 0o755) {
            Ok(()) => true,
            Err(error) if error.raw_os_error() == Some(libc::EEXIST) => false,
            Err(error) => return Err(write_error(error)),
        };
        let next = open_at(
            &folder,
            name,
            libc::O_RDONLY
                | libc::O_DIRECTORY
                | libc::O_NONBLOCK
                | libc::O_NOCTTY
                | libc::O_CLOEXEC,
            0,
        )
        .map_err(|error| match error.raw_os_error() {
            Some(libc::ENOTDIR) => FileError::Refused("not a folder".into()),
            _ => write_error(error),
        })?;
        check_opened_folder(&real_root, &next)?;
        if made {
            next.set_permissions(std::fs::Permissions::from_mode(0o755))
                .map_err(write_error)?;
        }
        folder = next;
    }
    Ok((folder, leaf))
}

/// The reply every operation makes.
fn answer(relative: &str) -> Result<Value, FileError> {
    Ok(json!({ "path": relative }))
}

// MARK: Creating

/// An empty regular file at `path`, 0o644 whatever the umask, made with `O_EXCL` and any folders
/// missing on the way made first. Anything already by that name, a dangling link too, is
/// `Exists(path)`; unlike a save's `expect_absent`, an identical file there is not a success.
pub(super) fn create_file(
    request: &Request,
    abandoned: &'static AtomicUsize,
) -> Result<Value, FileError> {
    needs_version_five(request, "create_file")?;
    let (root, relative) = root_and_path(request)?;
    let (folder, leaf) = make_missing_folders(target(&root, relative, true, abandoned)?)?;
    let file = open_at(
        &folder,
        &leaf,
        libc::O_CREAT
            | libc::O_EXCL
            | libc::O_WRONLY
            | libc::O_NOFOLLOW
            | libc::O_NONBLOCK
            | libc::O_NOCTTY
            | libc::O_CLOEXEC,
        0o644,
    )
    .map_err(|error| match error.raw_os_error() {
        Some(libc::EEXIST) => FileError::Exists(relative.into()),
        _ => write_error(error),
    })?;
    // `fchmod`, which the umask doesn't touch.
    file.set_permissions(std::fs::Permissions::from_mode(0o644))
        .map_err(write_error)?;
    answer(relative)
}

/// A folder at `path`, 0o755 whatever the umask, with any folders missing on the way. Anything
/// already by that name is `Exists(path)`.
pub(super) fn create_directory(
    request: &Request,
    abandoned: &'static AtomicUsize,
) -> Result<Value, FileError> {
    needs_version_five(request, "create_directory")?;
    let (root, relative) = root_and_path(request)?;
    let (folder, leaf) = make_missing_folders(target(&root, relative, true, abandoned)?)?;
    make_folder_at(&folder, &leaf, 0o755).map_err(|error| match error.raw_os_error() {
        Some(libc::EEXIST) => FileError::Exists(relative.into()),
        _ => write_error(error),
    })?;
    let made = open_at(&folder, &leaf, FOLDER_NOFOLLOW, 0).map_err(write_error)?;
    made.set_permissions(std::fs::Permissions::from_mode(0o755))
        .map_err(write_error)?;
    answer(relative)
}

// MARK: Renaming

/// Rename `from` in `from_folder` to `to` in `to_folder` only if nothing has that name:
/// `renameatx_np(RENAME_EXCL)` on macOS, `renameat2(RENAME_NOREPLACE)` on Linux, the raw system
/// call there so that it doesn't depend on the C library having a wrapper (musl's is recent).
fn rename_exclusive(
    from_folder: &File,
    from: &CStr,
    to_folder: &File,
    to: &CStr,
) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    // SAFETY: both folders are open and both names NUL-terminated, all outliving the call.
    let renamed = unsafe {
        libc::renameatx_np(
            from_folder.as_raw_fd(),
            from.as_ptr(),
            to_folder.as_raw_fd(),
            to.as_ptr(),
            libc::RENAME_EXCL,
        )
    };
    #[cfg(target_os = "linux")]
    // SAFETY: as above; `renameat2` takes exactly these five arguments.
    let renamed = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            from_folder.as_raw_fd(),
            from.as_ptr(),
            to_folder.as_raw_fd(),
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if renamed != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// `renameat(2)`, which replaces: only for a case-only rename (see `rename`).
fn rename_replacing(
    from_folder: &File,
    from: &CStr,
    to_folder: &File,
    to: &CStr,
) -> std::io::Result<()> {
    // SAFETY: both folders are open and both names NUL-terminated, all outliving the call.
    let renamed = unsafe {
        libc::renameat(
            from_folder.as_raw_fd(),
            from.as_ptr(),
            to_folder.as_raw_fd(),
            to.as_ptr(),
        )
    };
    if renamed != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Whether two open folders are the same folder.
#[allow(clippy::unnecessary_cast)]
fn same_folder(a: &File, b: &File) -> std::io::Result<bool> {
    use std::os::unix::fs::MetadataExt;
    let (a, b) = (a.metadata()?, b.metadata()?);
    Ok(a.dev() == b.dev() && a.ino() == b.ino())
}

/// Whether two names differ at most by case.
fn equal_ignoring_case(a: &CStr, b: &CStr) -> bool {
    match (a.to_str(), b.to_str()) {
        (Ok(a), Ok(b)) => a.to_lowercase() == b.to_lowercase(),
        _ => a.to_bytes().eq_ignore_ascii_case(b.to_bytes()),
    }
}

/// Rename `path` to `to`, never replacing anything: a name already taken is `Exists(to)`. `to`'s
/// folder must exist; a rename makes no folders. The app renames within one folder; any
/// destination inside the root is taken.
///
/// **A case-only rename** (`readme.md` to `README.md`) on a case-insensitive filesystem finds its
/// destination taken, by the source itself. That one is done with a plain `renameat`, which there
/// changes the name's case: when the destination is the same inode as the source, in the same
/// folder, under a name equal but for case, and the source is a folder or has one link. The last
/// keeps out two hard links of one file, which a plain rename between would leave as they are
/// while answering success.
pub(super) fn rename(
    request: &Request,
    abandoned: &'static AtomicUsize,
) -> Result<Value, FileError> {
    needs_version_five(request, "rename")?;
    let (root, from) = root_and_path(request)?;
    let to = request
        .to
        .as_deref()
        .ok_or_else(|| unsupported("missing to"))?;
    let to = operation_path(to)?;
    let (source, destination) = {
        let (root, from, to) = (root.clone(), from.to_owned(), to.to_owned());
        bounded_lookup(abandoned, move || {
            Ok((
                open_target(&root, &from, false)?,
                open_target(&root, &to, false)?,
            ))
        })?
    };
    let Some(entry) = source.entry else {
        return Err(not_found(from));
    };
    match rename_exclusive(
        &source.folder,
        &source.leaf,
        &destination.folder,
        &destination.leaf,
    ) {
        Ok(()) => answer(to),
        Err(error) if error.raw_os_error() == Some(libc::EEXIST) => {
            let found = entry_at(&destination.folder, &destination.leaf).map_err(write_error)?;
            let case_only = found.is_some_and(|found| {
                found.device == entry.device
                    && found.inode == entry.inode
                    && (entry.kind == Kind::Folder || entry.links == 1)
            }) && equal_ignoring_case(&source.leaf, &destination.leaf)
                && same_folder(&source.folder, &destination.folder).map_err(write_error)?;
            if !case_only {
                return Err(FileError::Exists(to.into()));
            }
            rename_replacing(
                &source.folder,
                &source.leaf,
                &destination.folder,
                &destination.leaf,
            )
            .map_err(write_error)?;
            answer(to)
        }
        Err(error) => Err(rename_error(error)),
    }
}

/// A failed exclusive rename. A volume that can't rename without replacing (NFS or 9p on Linux,
/// which answer `EINVAL` to the flag; SMB, NFS or exFAT on macOS, `ENOTSUP`) says so, rather than
/// with the system's bare error: Workroom never falls back to a rename that could replace.
fn rename_error(error: std::io::Error) -> FileError {
    match error.raw_os_error() {
        Some(libc::EINVAL | libc::ENOTSUP | libc::ENOSYS) => {
            FileError::Refused("this volume can't rename without risking replacing a file".into())
        }
        _ => write_error(error),
    }
}

/// A failed read of what is being copied: a source the daemon may not read says that, not that
/// the copy's folder isn't writable.
fn read_error(shown: &str) -> impl Fn(std::io::Error) -> FileError + '_ {
    move |error| match error.raw_os_error() {
        Some(libc::EACCES | libc::EPERM) => FileError::Refused(format!("{shown} is not readable")),
        _ => write_error(error),
    }
}

// MARK: Duplicating

/// The name of copy `number` of `name`, as Finder names it: `name copy.ext`, then
/// `name copy 2.ext` and on. The extension is what follows the last dot, unless that dot leads the
/// name (`.env` has none); a folder's name never has one.
fn copy_name(name: &[u8], folder: bool, number: u32) -> Vec<u8> {
    let suffix = if number == 1 {
        " copy".to_owned()
    } else {
        format!(" copy {number}")
    };
    let dot = (!folder)
        .then(|| name.iter().rposition(|&byte| byte == b'.'))
        .flatten()
        .filter(|&dot| dot > 0);
    match dot {
        Some(dot) => [&name[..dot], suffix.as_bytes(), &name[dot..]].concat(),
        None => [name, suffix.as_bytes()].concat(),
    }
}

/// The copy a duplicate has made, removed when dropped unless kept. Made only once the copy's
/// top-level entry was created by this call (`O_EXCL`, `mkdirat` or `symlinkat`), and holding the
/// device and inode it was given then. A copy is visible at its name while it is made, so the
/// user may move it aside and put something else there: what the name holds at cleanup is
/// removed only while it is still that same entry, which is the proof that it is this call's own.
/// What is inside it goes with it: a copy being made is the copy's, and something the user adds
/// inside it before it fails goes too.
struct Copy<'a> {
    folder: &'a File,
    name: &'a CStr,
    identity: (u64, u64),
    kept: bool,
}

impl Drop for Copy<'_> {
    fn drop(&mut self) {
        if self.kept {
            return;
        }
        let ours = matches!(
            entry_at(self.folder, self.name),
            Ok(Some(found)) if (found.device, found.inode) == self.identity
        );
        if ours {
            let _ = remove_at(self.folder, self.name, true);
        }
    }
}

/// The device and inode of `name` in `folder`, not following a link.
fn identity_at(folder: &File, name: &CStr) -> std::io::Result<(u64, u64)> {
    match entry_at(folder, name)? {
        Some(entry) => Ok((entry.device, entry.inode)),
        None => Err(std::io::Error::from_raw_os_error(libc::ENOENT)),
    }
}

/// The device and inode of an open file or folder.
fn identity_of(file: &File) -> std::io::Result<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    let metadata = file.metadata()?;
    Ok((metadata.dev(), metadata.ino()))
}

/// `"<shown> is not a regular file, folder or link"`.
fn not_copyable(shown: &str) -> FileError {
    FileError::Refused(format!("{shown} is not a regular file, folder or link"))
}

/// Copy the item at `path` beside itself, under the first free name of `copy_name`'s sequence,
/// claimed atomically: a name taken (`EEXIST`) moves on to the next number. A file's bytes and
/// permission bits are copied (never set-user-ID or set-group-ID); a folder is copied whole, its
/// folders, files and links, a link as a link with the same target text, never followed; a link
/// is copied as a link. A FIFO, socket or device anywhere in it is refused, naming its
/// repository-relative path, and the partial copy removed. See the module doc for why that
/// removal is safe, and why the copy isn't bounded by the deadline.
pub(super) fn duplicate(
    request: &Request,
    abandoned: &'static AtomicUsize,
) -> Result<Value, FileError> {
    needs_version_five(request, "duplicate")?;
    let (root, relative) = root_and_path(request)?;
    let target = target(&root, relative, false, abandoned)?;
    let Some(entry) = target.entry else {
        return Err(not_found(relative));
    };
    let folder = &target.folder;
    let leaf = &target.leaf;
    // What is copied, opened or read before any name is claimed.
    enum Source {
        File(File),
        Folder(File),
        Link(CString),
    }
    let source = match entry.kind {
        Kind::File => Source::File(open_regular_at(folder, leaf).map_err(read_error(relative))?),
        Kind::Folder => {
            Source::Folder(open_at(folder, leaf, FOLDER_NOFOLLOW, 0).map_err(read_error(relative))?)
        }
        Kind::Link => Source::Link(read_link_at(folder, leaf).map_err(read_error(relative))?),
        Kind::Other => return Err(not_copyable(relative)),
    };
    for number in 1..=MAX_COPY_NUMBER {
        let name = CString::new(copy_name(
            leaf.to_bytes(),
            entry.kind == Kind::Folder,
            number,
        ))
        .expect("a copy's name holds no NUL byte");
        let claimed = match &source {
            Source::File(_) => open_at(
                folder,
                &name,
                libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o600,
            )
            .map(Some),
            Source::Folder(_) => make_folder_at(folder, &name, 0o700).map(|()| None),
            Source::Link(target) => link_at(target, folder, &name).map(|()| None),
        };
        let made = match claimed {
            Ok(made) => made,
            Err(error) if error.raw_os_error() == Some(libc::EEXIST) => continue,
            Err(error) => return Err(write_error(error)),
        };
        // What was just made, by the descriptor it was made with where there is one. Should even
        // that fail, the entry is left as it is: nothing proves it is still this call's.
        let identity = match &made {
            Some(file) => identity_of(file),
            None => identity_at(folder, &name),
        }
        .map_err(write_error)?;
        let mut copy = Copy {
            folder,
            name: &name,
            identity,
            kept: false,
        };
        match (&source, made) {
            (Source::File(from), Some(to)) => copy_file(from, &to, entry.mode)?,
            (Source::Folder(from), _) => {
                let to = open_at(folder, &name, FOLDER_NOFOLLOW, 0).map_err(write_error)?;
                // The folder opened is the one made, not one moved in under its name since.
                if identity_of(&to).map_err(write_error)? != identity {
                    return Err(FileError::Io(format!(
                        "{relative}'s copy was moved while it was being made"
                    )));
                }
                copy_tree(from, &to, relative)?;
                to.set_permissions(std::fs::Permissions::from_mode(entry.mode & !SET_ID_BITS))
                    .map_err(write_error)?;
            }
            _ => {}
        }
        copy.kept = true;
        let name =
            String::from_utf8(name.to_bytes().to_vec()).expect("a copy of a UTF-8 name is UTF-8");
        return answer(&match relative.rsplit_once('/') {
            Some((parent, _)) => format!("{parent}/{name}"),
            None => name,
        });
    }
    Err(FileError::Io(format!(
        "{relative} has {MAX_COPY_NUMBER} copies already"
    )))
}

/// Open the regular file `name` in `folder` for reading, never following a link, and check that a
/// regular file is what was opened.
fn open_regular_at(folder: &File, name: &CStr) -> std::io::Result<File> {
    let file = open_at(
        folder,
        name,
        libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY | libc::O_CLOEXEC,
        0,
    )?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::from_raw_os_error(libc::EINVAL));
    }
    Ok(file)
}

/// `readlinkat(2)`: a link's target text.
fn read_link_at(folder: &File, name: &CStr) -> std::io::Result<CString> {
    let mut buffer = vec![0u8; libc::PATH_MAX as usize + 1];
    // SAFETY: `folder` is open, `name` NUL-terminated, and `buffer` holds `buffer.len()` bytes.
    let length = unsafe {
        libc::readlinkat(
            folder.as_raw_fd(),
            name.as_ptr(),
            buffer.as_mut_ptr().cast(),
            buffer.len(),
        )
    };
    if length < 0 {
        return Err(std::io::Error::last_os_error());
    }
    buffer.truncate(length as usize);
    CString::new(buffer).map_err(|_| std::io::Error::from_raw_os_error(libc::EINVAL))
}

/// `symlinkat(2)`: a link named `name` in `folder` whose target text is `target`.
fn link_at(target: &CStr, folder: &File, name: &CStr) -> std::io::Result<()> {
    // SAFETY: `folder` is open and both strings NUL-terminated, all outliving the call.
    if unsafe { libc::symlinkat(target.as_ptr(), folder.as_raw_fd(), name.as_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Copy `from`'s bytes into `to`, then give `to` the permission bits `mode`, less set-user-ID and
/// set-group-ID.
fn copy_file(from: &File, to: &File, mode: u32) -> Result<(), FileError> {
    std::io::copy(&mut &*from, &mut &*to).map_err(write_error)?;
    to.set_permissions(std::fs::Permissions::from_mode(mode & !SET_ID_BITS))
        .map_err(write_error)?;
    Ok(())
}

/// Copy everything in the folder `from` into the empty folder `to`. `shown` is `from`'s
/// repository-relative path, for a refusal to name what it refused.
fn copy_tree(from: &File, to: &File, shown: &str) -> Result<(), FileError> {
    for name in entry_names(from).map_err(read_error(shown))? {
        let shown = format!("{shown}/{}", name.to_string_lossy());
        let Some(entry) = entry_at(from, &name).map_err(read_error(&shown))? else {
            // Gone since the folder was read.
            continue;
        };
        match entry.kind {
            Kind::File => {
                let source = open_regular_at(from, &name).map_err(read_error(&shown))?;
                let copy = open_at(
                    to,
                    &name,
                    libc::O_CREAT
                        | libc::O_EXCL
                        | libc::O_WRONLY
                        | libc::O_NOFOLLOW
                        | libc::O_CLOEXEC,
                    0o600,
                )
                .map_err(write_error)?;
                copy_file(&source, &copy, entry.mode)?;
            }
            Kind::Folder => {
                make_folder_at(to, &name, 0o700).map_err(write_error)?;
                let source =
                    open_at(from, &name, FOLDER_NOFOLLOW, 0).map_err(read_error(&shown))?;
                let copy = open_at(to, &name, FOLDER_NOFOLLOW, 0).map_err(write_error)?;
                copy_tree(&source, &copy, &shown)?;
                copy.set_permissions(std::fs::Permissions::from_mode(entry.mode & !SET_ID_BITS))
                    .map_err(write_error)?;
            }
            Kind::Link => {
                let target = read_link_at(from, &name).map_err(read_error(&shown))?;
                link_at(&target, to, &name).map_err(write_error)?;
            }
            Kind::Other => return Err(not_copyable(&shown)),
        }
    }
    Ok(())
}

/// The names in the open folder `folder`, without `.` and `..`, as raw bytes: a name that isn't
/// UTF-8 is still a name to copy or remove.
fn entry_names(folder: &File) -> std::io::Result<Vec<CString>> {
    use std::os::fd::IntoRawFd;
    let fd = folder.try_clone()?.into_raw_fd();
    // SAFETY: `fd` is an open folder descriptor this function owns; `fdopendir` takes it over and
    // `closedir` below closes it. On failure it is still ours to close.
    let stream = unsafe { libc::fdopendir(fd) };
    if stream.is_null() {
        let error = std::io::Error::last_os_error();
        // SAFETY: `fdopendir` failed, so `fd` was not taken over.
        unsafe { libc::close(fd) };
        return Err(error);
    }
    struct Stream(*mut libc::DIR);
    impl Drop for Stream {
        fn drop(&mut self) {
            // SAFETY: the stream came from a successful `fdopendir` and is closed once.
            unsafe { libc::closedir(self.0) };
        }
    }
    let stream = Stream(stream);
    // SAFETY: `rewinddir` on a live stream: the descriptor's offset is shared with `folder`'s.
    unsafe { libc::rewinddir(stream.0) };
    let mut names = Vec::new();
    loop {
        // `readdir` answers null both at the end and on an error, which only errno tells apart:
        // a listing cut short by a failing volume must fail, not pass as the whole folder.
        set_errno(0);
        // SAFETY: `readdir` on a live stream; the entry it returns is read before the next call.
        let entry = unsafe { libc::readdir(stream.0) };
        if entry.is_null() {
            let error = std::io::Error::last_os_error();
            if error.raw_os_error().is_some_and(|code| code != 0) {
                return Err(error);
            }
            break;
        }
        // SAFETY: `d_name` is a NUL-terminated name inside the entry `readdir` just returned.
        let name = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) };
        if name.to_bytes() != b"." && name.to_bytes() != b".." {
            names.push(name.to_owned());
        }
    }
    Ok(names)
}

/// Set this thread's errno, which the libc crate locates differently per platform.
fn set_errno(value: i32) {
    // SAFETY: `__error` returns this thread's errno location, always valid to write.
    #[cfg(target_vendor = "apple")]
    unsafe {
        *libc::__error() = value;
    }
    // SAFETY: `__errno_location` returns this thread's errno location, always valid to write.
    #[cfg(not(target_vendor = "apple"))]
    unsafe {
        *libc::__errno_location() = value;
    }
}

// MARK: Deleting

/// Remove `name` from `folder`, permanently: a file, link or anything else is unlinked (a link
/// never followed), and a folder emptied first, through descriptors opened with `O_NOFOLLOW`, then
/// removed. Something already gone is not an error.
///
/// With `own`, the tree is a duplicate's own copy (see `Copy`), whose folders it may already have
/// given a read-only source's bits: each folder is made writable (0o700) before it is emptied. A
/// delete never passes it: a read-only folder of the user's stops it, as it stops `rm -rf`.
fn remove_at(folder: &File, name: &CStr, own: bool) -> std::io::Result<()> {
    let Some(entry) = entry_at(folder, name)? else {
        return Ok(());
    };
    if entry.kind != Kind::Folder {
        return unlink_at(folder, name, 0);
    }
    let inner = open_at(folder, name, FOLDER_NOFOLLOW, 0)?;
    if own {
        inner.set_permissions(std::fs::Permissions::from_mode(0o700))?;
    }
    for child in entry_names(&inner)? {
        remove_at(&inner, &child, own)?;
    }
    drop(inner);
    unlink_at(folder, name, libc::AT_REMOVEDIR)
}

/// Delete the item at `path` permanently. A file or link is unlinked, a link never followed, so
/// its target stays; a folder is deleted with everything in it, never following a link inside it
/// (see `remove_at`, and the module doc for why it isn't bounded by the deadline). A missing item
/// is `NotFound`.
pub(super) fn delete(
    request: &Request,
    abandoned: &'static AtomicUsize,
) -> Result<Value, FileError> {
    needs_version_five(request, "delete")?;
    let (root, relative) = root_and_path(request)?;
    let target = target(&root, relative, false, abandoned)?;
    if target.entry.is_none() {
        return Err(not_found(relative));
    }
    remove_at(&target.folder, &target.leaf, false).map_err(write_error)?;
    answer(relative)
}

#[cfg(test)]
mod tests;
