//! Same-user macOS bridge. No HTTP route, browser credential or NAS access
//! from the stdio process. Each socket lives for exactly one MCP session.
use std::fs::{self, DirBuilder, Permissions};
use std::io::{BufRead, BufReader, ErrorKind, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use lumina_core::LuminaLibrary;
use serde_json::Value;
use sha2::{Digest, Sha256};
use tokio::net::UnixListener;

use super::{ProposalStore, dispatch_tool, public_error};

const REQUEST_LIMIT: u64 = 16 * 1024 * 1024;
const RESPONSE_LIMIT: u64 = 1024 * 1024;

fn endpoint(root: &Path, nas: bool) -> Result<(PathBuf, String)> {
    // Normalize without stat/canonicalize: stdio may lack Network Volumes access.
    let path: PathBuf = root.components().collect();
    let mut hash = Sha256::new();
    hash.update([nas as u8]);
    hash.update(path.as_os_str().as_encoded_bytes());
    let key = format!("{:x}", hash.finalize());
    let dir = PathBuf::from(std::env::var_os("HOME").context("missing HOME")?)
        .join("Library/Caches/Lumina/mcp-ipc");
    DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
    let info = dir.symlink_metadata()?;
    ensure!(
        info.is_dir() && info.uid() == unsafe { libc::geteuid() } && info.mode() & 0o077 == 0,
        "MCP 本机通信目录权限异常"
    );
    Ok((
        dir.join(format!("{}.sock", &key[..24])),
        format!("lumina-mcp/1/{key}\n"),
    ))
}

fn trusted_peer(stream: &UnixStream) -> bool {
    let (mut uid, mut gid) = (0, 0);
    let fd = stream.as_raw_fd();
    let mut pid: libc::pid_t = 0;
    let mut len = std::mem::size_of_val(&pid) as libc::socklen_t;
    let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // The App and stdio share one executable. Require that exact path on
    // both ends in addition to the private directory and same-user check.
    // All OS output buffers below are sized to match the supplied lengths.
    let valid = unsafe {
        libc::getpeereid(fd, &mut uid, &mut gid) == 0
            && uid == libc::geteuid()
            && libc::getsockopt(
                fd,
                libc::SOL_LOCAL,
                libc::LOCAL_PEERPID,
                std::ptr::addr_of_mut!(pid).cast(),
                &mut len,
            ) == 0
            && pid > 0
            && libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) > 0
    };
    if !valid {
        return false;
    }
    let Some(end) = path.iter().position(|b| *b == 0) else {
        return false;
    };
    std::env::current_exe().is_ok_and(|exe| exe.as_os_str().as_encoded_bytes() == &path[..end])
}

pub fn listen(lib: Arc<Mutex<LuminaLibrary>>, root: &Path, nas: bool) -> Result<()> {
    let (path, hello) = endpoint(root, nas)?;
    if let Ok(info) = path.symlink_metadata() {
        ensure!(
            info.file_type().is_socket() && info.uid() == unsafe { libc::geteuid() },
            "MCP socket already occupied"
        );
        match UnixStream::connect(&path) {
            Ok(_) => return Ok(()),
            Err(e) if e.kind() == ErrorKind::ConnectionRefused => fs::remove_file(&path)?,
            Err(e) => return Err(e.into()),
        }
    }
    let listener = UnixListener::bind(&path)?;
    fs::set_permissions(&path, Permissions::from_mode(0o600))?;
    tokio::spawn(async move {
        let slots = Arc::new(tokio::sync::Semaphore::new(32));
        while let Ok((client, _)) = listener.accept().await {
            let Ok(client) = client.into_std() else {
                continue;
            };
            if !trusted_peer(&client) || client.set_nonblocking(false).is_err() {
                continue;
            }
            let Ok(slot) = slots.clone().try_acquire_owned() else {
                continue;
            };
            let lib = lib.clone();
            let hello = hello.clone();
            // Idle clients must never delay shutdown of the App's async runtime.
            let _ = std::thread::Builder::new()
                .name("lumina-mcp".into())
                .spawn(move || {
                    let _slot = slot;
                    let _ = serve(client, hello, lib);
                });
        }
    });
    Ok(())
}

fn serve(mut stream: UnixStream, hello: String, lib: Arc<Mutex<LuminaLibrary>>) -> Result<()> {
    stream.write_all(hello.as_bytes())?;
    let mut reader = BufReader::new(stream);
    let mut session = ProposalStore::default();
    loop {
        let mut line = Vec::new();
        if reader
            .by_ref()
            .take(REQUEST_LIMIT + 1)
            .read_until(b'\n', &mut line)?
            == 0
        {
            return Ok(());
        }
        ensure!(
            line.len() as u64 <= REQUEST_LIMIT && line.ends_with(b"\n"),
            "invalid MCP request"
        );
        let (name, args): (String, Value) = serde_json::from_slice(&line)?;
        let result =
            dispatch_tool(&name, &args, &lib, &mut session).map_err(|err| public_error(&err));
        let mut reply = serde_json::to_vec(&result)?;
        reply.push(b'\n');
        reader.get_mut().write_all(&reply)?;
    }
}

pub struct Client(BufReader<UnixStream>);

impl Client {
    pub fn connect(root: &Path, nas: bool) -> Result<Option<Self>> {
        let (path, hello) = endpoint(root, nas)?;
        let mut stream = match UnixStream::connect(path) {
            Ok(stream) => stream,
            Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused) => {
                return Ok(None);
            }
            Err(e) => return Err(e.into()),
        };
        ensure!(trusted_peer(&stream), "MCP 服务用户或可执行文件不匹配");
        stream.set_read_timeout(Some(Duration::from_secs(3)))?;
        let mut welcome = vec![0; hello.len()];
        stream.read_exact(&mut welcome)?;
        ensure!(welcome == hello.as_bytes(), "MCP 素材库不匹配");
        stream.set_read_timeout(None)?;
        Ok(Some(Self(BufReader::new(stream))))
    }

    pub fn call(&mut self, name: &str, args: &Value) -> Result<Result<Value, String>> {
        let mut request = serde_json::to_vec(&(name, args))?;
        request.push(b'\n');
        if request.len() as u64 > REQUEST_LIMIT {
            return Ok(Err("请求超过 16 MiB，请分批提交".into()));
        }
        self.0.get_mut().write_all(&request)?;
        let mut reply = Vec::new();
        self.0
            .by_ref()
            .take(RESPONSE_LIMIT)
            .read_until(b'\n', &mut reply)?;
        ensure!(reply.ends_with(b"\n"), "MCP connection closed");
        Ok(serde_json::from_slice(&reply)?)
    }
}
