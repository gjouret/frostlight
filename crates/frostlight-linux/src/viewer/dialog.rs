// SPDX-License-Identifier: MPL-2.0
use super::{Options, display, overlay::BlockedKind, stream::Sender};
use crate::{connection::client, protocol::Command};
use anyhow::{Result, ensure};
use std::{
    io::Write,
    os::unix::net::UnixStream,
    sync::mpsc::{self, Receiver},
    time::{Duration, Instant},
};

pub type Message = [i32; 5];

struct Pending {
    id: i32,
    started: Instant,
    phase: i32,
    point: (i32, i32),
}

impl Pending {
    fn accepts(&self, [op, _, id, x, y]: Message) -> bool {
        self.id == id
            && self.started.elapsed() < Duration::from_secs(5)
            && match op {
                0 | 3 | 4 => matches!(self.phase, 2..=4),
                5 => self.phase == 4 && self.point == (x, y),
                _ => false,
            }
    }
}

pub struct Dialog {
    machine: Option<(String, String)>,
    generation: i32,
    next: i32,
    socket: Option<UnixStream>,
    opening: Option<Receiver<Result<UnixStream>>>,
    pending: Option<Pending>,
    pub banner: Option<BlockedKind>,
}

impl Dialog {
    pub fn new(o: &Options, allowed: bool) -> Self {
        let enabled = allowed
            && o.target.window().is_some()
            && !o.machine.id.is_empty()
            && std::env::var("FROSTLIGHT_UNLOCK_INPUT").as_deref() != Ok("0");
        Self {
            machine: enabled.then(|| (o.machine.id.clone(), o.machine.selector())),
            generation: 0,
            next: 0,
            socket: None,
            opening: None,
            pending: None,
            banner: None,
        }
    }

    pub fn cancel(&mut self) {
        self.pending = None;
    }

    pub fn dismiss(&mut self, tx: &Sender) -> Result<()> {
        self.cancel();
        tx.send(Command::Dialog(1, self.generation, 0, 0, 0))
    }

    pub fn active(&self) -> bool {
        self.banner.is_some()
    }

    pub fn open(&mut self, explicit: bool) {
        let Some((id, selector)) = self.machine.clone() else {
            return;
        };
        if self.opening.is_some() {
            return;
        }
        self.cancel();
        self.socket = None;
        let (send, recv) = mpsc::channel();
        self.opening = Some(recv);
        if explicit {
            self.banner = Some(BlockedKind::Connecting);
        }
        std::thread::spawn(move || {
            let result = (|| -> Result<UnixStream> {
                if explicit {
                    let exe = std::env::var_os("FROSTLIGHT_CONTROL_COMMAND")
                        .map(std::path::PathBuf::from)
                        .unwrap_or(std::env::current_exe()?.with_file_name("frostlight-unlock"));
                    ensure!(
                        exe.is_absolute(),
                        "Expected an absolute control executable path"
                    );
                    let status = std::process::Command::new(exe)
                        .args(["--machine", &selector, "control"])
                        .stdin(std::process::Stdio::null())
                        .stdout(std::process::Stdio::null())
                        .status()?;
                    ensure!(status.success(), "Control command failed ({status})");
                }
                let path = client::directory()?.join(format!("unlock-{id}.sock"));
                client::socket_file(&path)?;
                let socket = UnixStream::connect(path)?;
                client::check_peer(&socket)?;
                socket.set_nonblocking(true)?;
                Ok(socket)
            })();
            if explicit && let Err(e) = &result {
                eprintln!("Trusted input: {e:#}");
            }
            if send.send(result).is_ok() {
                display::wake();
            }
        });
    }

    pub fn click(&mut self, tx: &Sender, x: i32, y: i32) -> Result<()> {
        if self.socket.is_none() || self.banner == Some(BlockedKind::Unavailable) {
            return Ok(());
        }
        self.next = self.next.checked_add(1).unwrap_or(1);
        self.pending = Some(Pending {
            id: self.next,
            started: Instant::now(),
            phase: 2,
            point: (0, 0),
        });
        tx.send(Command::Dialog(2, self.generation, self.next, x, y))
    }

    pub fn update(
        &mut self,
        tx: &Sender,
        state: Option<Message>,
        reply: Option<Message>,
    ) -> Result<()> {
        use BlockedKind::*;
        if let Some([mode, g, ..]) = state {
            self.cancel();
            self.generation = g;
            self.socket = None;
            self.opening = None;
            self.banner = match mode {
                0 => None,
                1 if self.machine.is_some() => Some(Enable),
                _ => Some(Unavailable),
            };
            if self.banner == Some(Enable) {
                self.open(false);
            }
        }
        if let Some(rx) = &self.opening
            && let Ok(result) = rx.try_recv()
        {
            self.opening = None;
            self.socket = result.ok();
            self.banner = Some(if self.socket.is_some() {
                Trusted
            } else {
                Enable
            });
        }
        let Some(msg @ [op, g, id, x, y]) = reply else {
            return Ok(());
        };
        if g != self.generation || !self.pending.as_ref().is_some_and(|p| p.accepts(msg)) {
            return Ok(());
        }
        let mut p = self.pending.take().unwrap();
        if op == 0 {
            self.banner = Some(Missed);
            return Ok(());
        }
        let Some(socket) = &mut self.socket else {
            return Ok(());
        };
        // A single nonblocking write on the same connection. Never reconnect
        // or retry a partial write. Drop the socket after a click to discard
        // the service's acknowledgement.
        let line = if op == 5 {
            format!("C 1 {x} {y}\n")
        } else {
            format!("P 0 {x} {y}\n")
        };
        if socket.write(line.as_bytes()).ok() != Some(line.len()) {
            self.socket = None;
            self.banner = Some(Enable);
        } else if op == 5 {
            self.open(false);
        } else {
            p.phase = op;
            p.point = (x, y);
            self.pending = Some(p);
            tx.send(Command::Dialog(op, g, id, 0, 0))?;
        }
        Ok(())
    }
}

#[test]
fn confirmation_requires_matching_move() {
    let mut p = Pending {
        id: 42,
        started: Instant::now(),
        phase: 2,
        point: (10, 20),
    };
    assert!(!p.accepts([5, 1, 42, 10, 20]));
    assert!(p.accepts([3, 1, 42, 5, 5]));
    p.phase = 4;
    assert!(!p.accepts([5, 1, 41, 10, 20]));
    assert!(!p.accepts([5, 1, 42, 11, 20]));
    assert!(p.accepts([5, 1, 42, 10, 20]));
}
