# Linux agent

Run Mac Remote under your normal Linux account. The iOS app detects Linux from
the status response and shows the controls the agent supports. Built and tested
on Ubuntu 26.04 ARM64 with Python 3.14. Requires Python 3.11+, python3-dbus,
PipeWire with wpctl, Tailscale, and systemd user services.

| Mode | What the phone controls |
| --- | --- |
| headless | Interactive SSH, system health, processes, file exchange, services, quick actions, power where authorized, audio and MPRIS playback |
| physical | Headless controls until the same user has an active local X11 login on seat0. Live control follows that session and disconnects on seat changes. |
| virtual | Also a private Xvfb desktop with Openbox, tint2 and a terminal |
| x11 | Also the current X11 desktop, using the systemd user session's DISPLAY and XAUTHORITY |

The desktop modes support screenshots, MJPEG live video, touch, trackpad and a
US keyboard. Option maps to Alt and Command to Super. Live audio, clipboard,
Wayland, text consoles, locking, brightness and Mac-specific
features are unavailable. A virtual desktop is separate from the physical
screen. Closing Live Control leaves it running. Restarting the service ends
the virtual desktop and its apps, so save your work first.

## Using the dashboard

Tap the health panel for core count, load, uptime, RAM, disk, network rates and
available Linux temperature, fan and GPU readings. The home panel refreshes
every four seconds. Hold one of the four shortcuts to replace it on this
computer. **All Linux Controls** includes tools that are not pinned. Opening a
management tool requires Face ID or the phone passcode.

- **Terminal** opens an interactive SSH session inside Mac Remote. On a
  key-only computer, tap **Connect with iPhone Key**. On other computers,
  choose **Password** and enter your Linux password or choose **iPhone Key**.
  Tap the server address to edit the username and port when available.
  Quick Actions run up to four predefined read-only checks.
- **Files** creates `~/MacRemote Files` on first use. Browse folders, preview,
  download and upload files up to 8 MiB each. Uploads never overwrite existing
  files. Hidden files, symlinks, hard links and common private key files are
  excluded. Put only files you want to share in this folder.
- **Processes** lists up to 500 processes owned by the agent user. Sort by
  resident memory or CPU, or search by process name or PID. It is read-only.
- **Services** shows the user's systemd services. Start, stop and restart
  require confirmation. By default only `t3code.service` and
  `m4-video-queue.service` are eligible. To replace the defaults, create
  `~/.config/macremote/services.allow` with one exact service name per line.
  An empty file disables changes. Units must be user-owned service files in
  `~/.config/systemd/user` or same-named links into the user's home. The
  agent and essential system services stay protected.
- **Power** checks logind before suspend, restart or shutdown and asks for
  confirmation. Actions needing local authorization are disabled. The
  installer does not change sudo or polkit privileges.

## In-app SSH

The phone connects directly to the paired computer's SSH service over
Tailscale (default port 22). Allow access to that port from the phone on
your tailnet. The Linux agent reads the public host identities from
`/etc/ssh/ssh_host_ed25519_key.pub` and `/etc/ssh/ssh_host_ecdsa_key.pub`.
The phone checks the negotiated host key against these identities before
sending credentials. Missing or mismatched keys block sign-in. Custom SSH
hosts must present one of those identities. The agent does not handle SSH
passwords or terminal keystrokes. Passwords are not saved.

If SSH accepts keys only, run `touch ~/.config/macremote/ssh-key-only` as the
agent user. Reopen Terminal. It uses the agent account and SSH port and hides
the password field. Removing the file restores the sign-in options. This
setting changes the app's login screen only. It leaves sshd policy unchanged.

For first-time key setup, open **Key setup** or select **iPhone Key**. Tap
**Copy Public Key** (or **Create & Copy Public Key**) and add the public line
to the Linux account's `~/.ssh/authorized_keys` through a trusted SSH session.
For OpenSSH, prefix that line with `from="PHONE_TAILSCALE_IPV4",restrict,pty `
using the phone's actual Tailscale IPv4 address. This allows an interactive
shell from that phone and disables forwarding. Update the restriction if
the phone's address changes. The private key stays in this phone's Keychain,
scoped to the username, host and port. Remove that one public line on Linux
to revoke SSH access.

For a development install, a paired Mac can launch a Debug build with
`MACREMOTE_PREPARE_SSH_PROFILE` set to a built-in profile ID and
`MACREMOTE_PREPARE_SSH_USER` set to the Linux username. The optional
`MACREMOTE_PREPARE_SSH_PORT` defaults to 22. Use the `DEVICECTL_CHILD_` prefix
for these variables with `xcrun devicectl device process launch`. After a
successful launch, copy `Library/Caches/ssh-<profile-id>.pub` from the app
data container with CoreDevice. Verify the public key before enrolling it.
The app never edits authorized keys on the server.

The keyboard includes Escape, Control, Tab and arrows. Rotating or hiding
the keyboard resizes the terminal. Leaving the app for the background
disconnects SSH. For jobs you want to resume later, run `tmux new -As work`
in the terminal if tmux is installed.

## Setup

1. Join the computer and iPhone to the same tailnet. Check that
   `tailscale ip -4` on Linux shows a Tailscale address. Find the iPhone's
   Tailscale IPv4 address in the Tailscale app.
2. Copy this directory to Linux. Desktop modes also need python3-pil with
   XCB support and xdotool. Virtual mode needs xvfb, xauth, x11-xserver-utils,
   openbox, tint2 and xterm. From this directory, run
   `./install.sh PHONE_TAILSCALE_IPV4 physical` with your phone's address and
   desired mode. Run as the desktop user. The installer preserves the token.
   For x11, use an X11 session with the display environment already imported
   into the systemd user manager. For a server that must run before login,
   check that the user has lingering enabled.
3. On the Mac, include the Linux SSH alias in the comma-separated
   `REMOTE_SSH_ALIASES` setting in `ios/local.env` and set the corresponding
   name in `REMOTE_DISPLAY_NAMES`. Re-run `ios/configure.sh` and rebuild the
   app as described in the main README. Keep the token and generated config
   private. The widget uses the first computer, so keep a Mac first for the
   Mac-only widget actions.
4. Select the Linux computer. **Control Linux** appears when a supported
   desktop is present. If the computer is offline, check
   `systemctl --user status macremote` and `journalctl --user -u macremote`.
   The service listens only on the computer's Tailscale IPv4 address, accepts
   only the configured phone IP, and requires a bearer token except on /health.
   Do not expose the HTTP service on a LAN or the internet. Desktop access
   gives the phone control of the logged-in user's applications and terminal.

Stop and disable with `systemctl --user disable --now macremote`. The unit is
in `~/.config/systemd/user/macremote.service`, the program in
`~/.local/share/macremote`, and private settings in `~/.config/macremote`.
Removing the token requires rebuilding the phone configuration before reuse.

## Tests

Run from this directory on Linux. Only enable the input test on a disposable
X server. The tests bind loopback and mock volume changes.

```sh
MACREMOTE_TEST_DISPLAY=1 xvfb-run -a -s "-screen 0 1440x900x24 -nolisten tcp -noreset" python3 -B -m unittest -v
```
