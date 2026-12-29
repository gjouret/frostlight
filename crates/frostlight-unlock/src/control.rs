// SPDX-License-Identifier: MPL-2.0
//! Pointer-only control of the current console. Never run the unlock input probe.
use super::*;
use std::sync::mpsc;

fn enabled() -> Result<()> {
    ensure!(
        env::var("FROSTLIGHT_UNLOCK_INPUT").as_deref() != Ok("0"),
        "Trusted input disabled"
    );
    Ok(())
}

/// Secure Input in a password prompt leaves the lock state indeterminate.
/// Accept that only for a foreground console without any lock flag.
fn check(st: &probe::ConsoleStatus, expected: Option<(u64, &str)>) -> Result<()> {
    ensure!(
        st.console && st.session_id > 0,
        "Mac user does not own the active console"
    );
    auth::validate_user(&st.user)?;
    if let Some((sid, user)) = expected {
        ensure!(
            st.session_id == sid && st.user == user,
            "Mac console session changed"
        );
    }
    ensure!(
        st.locked != Some(true) && !st.lock_confirmed,
        "Mac is locked"
    );
    ensure!(
        st.locked == Some(false) || (st.foreground && !st.lock_flag_present && !st.secure_login),
        "Mac lock state is indeterminate"
    );
    Ok(())
}

fn observe(machine: &Machine, expected: Option<(u64, &str)>) -> Result<probe::ConsoleStatus> {
    let st = probe::query_console(machine)?;
    check(&st, expected)?;
    Ok(st)
}

pub fn start(machine: &Machine) -> Result<()> {
    enabled()?;
    let _lock = acquire_lock(machine)?;
    let unit = unit_name(machine);
    observe(machine, None)?;
    if unit_active(&unit) {
        let path = input_socket_path(machine)?;
        client::socket_file(&path)?;
        client::check_peer(&UnixStream::connect(path)?)?;
        return Ok(());
    }
    launch(machine, &unit, "serve-control")
}

pub fn serve(machine: &Machine) -> Result<()> {
    enabled()?;
    let initial = observe(machine, None)?;
    let user = &initial.user;
    let sid = initial.session_id;
    let check = || observe(machine, Some((sid, user)));
    let secret = password::prompt(user, &machine.host)?;
    check()?;
    let tunnel = Tunnel::open(&machine.host)?;
    let (_guard, mut reader, mut writer) = tunnel.split();
    auth::hello(&mut reader, &mut writer)?;
    let key = auth::login(&mut reader, &mut writer, user, &secret)?;
    drop(secret);
    let (tx, mut rx, frame) = channel::negotiate(&mut reader, &mut writer, key, None)?;
    let alive = Arc::new(AtomicBool::new(true));
    let flag = alive.clone();
    let (ready, wait) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let first = rx.receive(&mut reader).map(|_| ());
        let ok = first.is_ok();
        if ready.send(first).is_ok() && ok {
            while rx.receive(&mut reader).is_ok() {}
        }
        flag.store(false, Ordering::SeqCst);
    });
    wait.recv_timeout(STARTUP_TIMEOUT)
        .context("waiting for Screen Sharing readiness")??;
    let status = check()?;
    let main = status
        .displays
        .iter()
        .find(|d| d.main && d.active && !d.asleep)
        .context("No active main display")?;
    let pixels = (main.pixels_w, main.pixels_h);
    let size = if frame.0 == 0 || frame.1 == 0 {
        pixels
    } else {
        frame
    };
    ensure!(
        size.0 > 1 && size.1 > 1 && alive.load(Ordering::SeqCst),
        "No usable Screen Sharing channel"
    );
    let (path, listener) = bind_pointer_listener(input_socket_path(machine)?)?;
    let _server = PointerServer::spawn(
        path,
        listener,
        tx,
        writer,
        pointer_size(size),
        alive.clone(),
    );
    notify_ready()?;
    monitor(machine, sid, user, main.id, pixels, &alive)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_requires_the_same_unlocked_console() {
        let mut st = probe::ConsoleStatus {
            console: true,
            user: "alice".into(),
            session_id: 7,
            foreground: true,
            locked: Some(false),
            lock_confirmed: false,
            lock_flag_present: false,
            secure_login: false,
            displays: vec![],
        };
        assert!(check(&st, Some((7, "alice"))).is_ok());
        assert!(check(&st, Some((8, "alice"))).is_err());
        assert!(check(&st, Some((7, "bob"))).is_err());
        st.locked = None;
        assert!(check(&st, None).is_ok());
        st.lock_flag_present = true;
        assert!(check(&st, None).is_err());
        st.locked = Some(true);
        assert!(check(&st, None).is_err());
    }
}
