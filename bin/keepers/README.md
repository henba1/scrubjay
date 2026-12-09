# Keepers — where a kept agent lives

A keeper keeps agents running past the terminal that started them, and lets sj find, attach to, read
and close them. It is the third seam beside the harness adapters (`bin/adapters/`) and the relay
transports (`hooks/transports/`): what is kept, and what the record is, stays sj's and the
harness's; *where it runs* is the keeper's.

`SCRUBJAY_KEEPER` picks one (default `tmux`). `sj_load_keeper` (`bin/lib.sh`) sources
`bin/keepers/<name>.sh`, which defines functions only. An unknown name is reported and replaced by
`none`, so a typo costs attaching and reaping, not pushes, the duplicate guard or `sj ls`.

Attaching on another host is that host's own `sj attach <group>` over `ssh -t`, so each host uses its own
keeper.

| Keeper | A place is | A group is | Started by |
|---|---|---|---|
| `tmux` | a pane (`%id`) | the tmux session `sj-<harness>-<folder>[-N]` | `bin/sj-keep.sh` |
| `hc` | a herdr-core terminal (`t7`) | its name, `sj-<harness>-<folder>[-N]` | `bin/sj-keep.sh` |
| `none` | – | – | nothing: agents run where they were started |

## Contract

Every keeper defines:

| Function | Does |
|---|---|
| `sjk_available` | 0 when the keeper can be used here |
| `sjk_places` | TSV `<root pid> <place> <group> <attached clients>`, every place an agent could run in |
| `sjk_has <group>` | 0 when the group exists here |
| `sjk_attached <place>` | how many clients look at it; `0` when it is gone |
| `sjk_viewer <place>` | the pid of a process on this host that shows it, when the agent's own ancestors do not lead there (hc: `sj attach`); else nothing, 1 |
| `sjk_attach <group>` | put this terminal on it; never returns |
| `sjk_attach_hint <group>` | the command a person types to get there (pushes, warnings) |
| `sjk_capture <place> [all]` | its screen; with `all`, the scrollback too |
| `sjk_close <place>` | close it, whatever still runs there |
| `sjk_strays <now>` | TSV `<place> <group> <idle seconds> <exit line>`: detached places whose agent has exited, oldest first |
| `sjk_inside` | 0 when this terminal already is one of the keeper's places |
| `sjk_groups` | TSV `<created epoch> <group> <attached 0|1> <cwd>`, the live `sj-*` groups |
| `sjk_group_name <name>` | the name made acceptable to the keeper |
| `sjk_start <group> <attach 0|1> <harness> -- <argv…>` | run argv in a new group in this folder; with `1`, on this terminal until the person detaches. `SJK_PARENT` (a shell variable `sj-keep.sh --parent` sets): a place to start it under, outliving it, where the keeper has such a thing (hc) |
| `sjk_detach_keys` | how a person detaches, in words |
| `sjk_send <place> <text> [wait-s]` | type a prompt and Enter, only into an idle agent; with a wait, until the turn it started ends. 0 sent, 9 refused, 3 not with this keeper |
| `sjk_wait <place> <seconds>` | until it stops working (JSON state on stdout); 3 not with this keeper |
| `sjk_interrupt <place>` | press its stop key; 3 not with this keeper |

Built on them in `bin/lib.sh`: `sj_keeper_place_of <pid> [places]`, the place line of a process or of
its nearest ancestor that is a place's root.

`sjk_send`, `sjk_wait` and `sjk_interrupt` are for `sj ctl` (agents steering agents) and exist only
where the keeper can guard them: hc refuses to type into a terminal that is not idle, tmux cannot
tell an idle prompt from a permission dialog, so it refuses to send at all.

Users: `bin/sj-keep.sh` (starting, the "attach instead?" offer, `ls`), `bin/sj.sh` (attach, resume, the login offer), `bin/sj-reap.sh` (rows, reaping, strays),
`bin/sj-notify.sh` (push only when nobody is attached). The tmux status bar (`bin/sj-status.sh`) and
the popup picker (`bin/sj-pick.py`) are tmux's own interface, not a keeper's: they stay tmux whatever
keeps the agents. Under hc, tmux only views: the bar finds the pane that runs `sj attach` for a
terminal through `sjk_viewer`, and the picker opens a terminal in a tmux window of its name.
