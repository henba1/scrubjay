---
description: scrubjay — onboard / re-configure THIS machine (guided wrapper around bin/onboard.sh)
argument-hint: "[optional, e.g. 'switch backend to rsync-wg']"
allowed-tools: Bash(bash:*), Bash(cat:*), Bash(echo:*), Bash(git:*), Read
---
Onboard or re-configure this machine with scrubjay by driving `bin/onboard.sh`.

`bin/onboard.sh` is interactive, and this command context has **no terminal** — so act as its
interactive front-end: gather the needed choices in chat, then run it unattended with those values
as env vars (its `ask`/`confirm` helpers honor a preset env var and fall back to defaults otherwise).

Current machine state:
!`echo "config:"; cat ~/.config/scrubjay/config 2>/dev/null || echo "(none)"; echo "host: $(cat ~/.config/scrubjay/host 2>/dev/null || echo unset)"`

Do this:
1. **Already configured** (config shown above): propose simply re-applying with the existing values
   (a safe conform/repair); only ask about anything the user wants to change ($ARGUMENTS).
2. **Not configured**: ask for host name; relay backend (`rsync-wg` / `local` / `git` / `off`) and its
   settings; whether to enable cross-machine memory; and whether to push to their phone (ntfy) when an
   agent waits and nobody is attached.
   - `rsync-wg` / `git`: receiver user/host/port/rrsync-path.
   - `local`: the archive is a directory **this** box writes into, so this box becomes the store.
     If a writable path already exists (a mounted share, or plain local disk), that's all you need —
     `LOCAL_CHATS=<path>`. Only if nothing is mounted yet, offer to mount a share the user's NAS
     *already serves* (scrubjay does not set up a NAS): ask protocol / server / export / mountpoint
     and preset `SCRUBJAY_NAS_PROTO`, `SCRUBJAY_NAS_SERVER`, `SCRUBJAY_NAS_EXPORT`,
     `SCRUBJAY_NAS_MOUNTPOINT`, `SCRUBJAY_STORAGE_DIR`, plus `SCRUBJAY_ASSUME_YES=1` so
     `bin/sj-mount.sh` installs the mount unattended (sudo; for `cifs` it prints how to place the
     credentials file — that stays the user's to write).
   - phone push: ask only for the ntfy server's URL and preset `SCRUBJAY_NTFY_URL`. Onboard writes a
     random topic and never prints it. The topic is a secret: never ask for it, set it, or read it
     from the config. Tell the user to read it in a terminal of their own
     (`grep SCRUBJAY_NTFY_TOPIC ~/.config/scrubjay/config`) and subscribe in the ntfy app, and relay
     the phone steps onboard prints. Already onboarded and only adding the push? Run
     `bash ~/.claude/hooks/../bin/sj-notify.sh setup <url>` instead of onboard.
     With the push on, also ask for the SSH link a tap opens (`SCRUBJAY_PUSH_SSH_URL`) and for quiet
     hours (`SCRUBJAY_QUIET_HOURS=22:00-07:00`).
   - Claude sessions kept in tmux: ask whether they get Remote Control (`SCRUBJAY_CLAUDE_RC=on|off`).
     Say what it costs: whoever is in their claude.ai account can steer those agents; Trusted Devices
     in claude.ai limits that to enrolled phones and browsers.
3. Confirm the plan, then run it non-interactively, e.g.:
   `SCRUBJAY_HOST=<h> SCRUBJAY_BACKEND=<b> SCRUBJAY_NTFY_URL=<…> RECV_USER=<u> RECV_HOST=<…> RECV_PORT=<…> RECV_PATH=<…> LOCAL_CHATS=<…> bash ~/.claude/hooks/../bin/onboard.sh </dev/null`
4. Report what changed and surface any final **manual** step it prints (the `authorized_keys` lines
   for the receiver). Note it may also commit+push the host entry to `scrubjay-data`.

On a peer-to-peer backend, if there's no receiver yet: scrubjay sets that box up too — say so rather
than treating the NAS as a prerequisite. `bin/onboard-receiver.sh`, run **on the receiver** from a
clone there, provisions the archive root, reports per-role deps, and applies the `authorized_keys`
line via `--authorize <relay|memory|mcp> <client.pub>`. It runs unprivileged and only *prints*
whatever needs root or the router. Both are the user's to run there — never do them from here.

For a brand-new machine that doesn't have scrubjay installed yet, slash commands don't exist there —
run `bin/onboard.sh` directly in a terminal instead.
