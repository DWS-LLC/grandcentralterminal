//! QUIC streams handed to Swift as plain fds.
//!
//!   Swift Conn ◄─fd─► socketpair ◄─splice─► QUIC bidi stream ◄─► peer
//!
//! Swift reads and writes a unix socket like any other; EOF either way
//! finishes the other side.

use std::os::fd::{IntoRawFd, RawFd};
use std::os::unix::net::UnixStream as StdUnixStream;

use iroh::endpoint::{RecvStream, SendStream};
use tokio::io::{AsyncRead, AsyncWrite, copy_bidirectional, join};
use tokio::net::UnixStream;

// Our end goes to a splice task; the returned fd is Swift's to own and close.
pub fn hand_off(send: SendStream, recv: RecvStream) -> std::io::Result<RawFd> {
    let (ours, theirs) = socket_pair()?;

    tokio::spawn(splice(ours, send, recv));
    Ok(theirs)
}

// Ours, async, for the runtime; theirs, a raw fd, for Swift.
pub fn socket_pair() -> std::io::Result<(UnixStream, RawFd)> {
    let (ours, theirs) = StdUnixStream::pair()?;
    no_sigpipe(&ours);
    ours.set_nonblocking(true)?;

    Ok((UnixStream::from_std(ours)?, theirs.into_raw_fd()))
}

pub async fn splice<S>(mut local: S, send: SendStream, recv: RecvStream)
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let mut stream = join(recv, send);
    let _ = copy_bidirectional(&mut local, &mut stream).await;
}

// macOS has no MSG_NOSIGNAL: a write to a closed peer would SIGPIPE the app.
#[cfg(target_os = "macos")]
fn no_sigpipe(s: &StdUnixStream) {
    use std::os::fd::AsRawFd;
    let on: libc::c_int = 1;
    unsafe {
        libc::setsockopt(
            s.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            &on as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
}

#[cfg(not(target_os = "macos"))]
fn no_sigpipe(_s: &StdUnixStream) {}
