# Bench checks before merging `fix/slot-switch-after-failed-boots`

What a real machine must prove before this branch merges and before it reaches
any fleet node. Run on a reinstallable bench exit (alpine-anywhere A/B, Warren
image). Unit specs and the QEMU VM test cannot reach a real loader under a real
race; this list can.

Notation: `node$` is a root shell on the bench exit, `ctl$` is the bench control
host. A **persist** is the command Warren's tooling runs:

    ctl$ sh infra/aadeploy/deploy-exit.sh upgrade --allow-grub --node <env> --bin <bin> --manifest <m> --yes

run from a warren-core clone whose `.alpine-anywhere-version` names this
branch's tip and whose `--aa` (or `../alpine-anywhere`) is a checkout of it
(`aa-pin-check.sh` refuses anything else). Note the start and end time (UTC) of
each persist. "Write phase" means the persist log shows `Writing image to slot`.

## 0. Before anything: the original cause, on the evidence already there

On `bench-iroh-ex1` (if it was not reinstalled since 2026-12-02):

    node$ m=$(mktemp -d); mount -o ro /dev/sda1 "$m"; grep -E 'verify-deadline|switch:' "$m/aa.log" | tail -40; umount "$m"; rmdir "$m"

Expected: a `verify-deadline: slot ... nothing to do` line near 08:57:4x,
10:17:5x, 10:49:5x and 11:09:4x UTC, and no `switch:` line for those four
persists. That confirms the deadline unmounted the persists' boot partition.

## 1. The image carries what the branch needs

    node$ command -v flock; flock 2>&1 | head -1
    # /usr/bin/flock, then "BusyBox v1.37.0 ... multi-call binary."

Persist once with the branch, reboot onto the new slot, persist again, reboot:
both slots now carry the new `aa`.

    node$ grep -c acquire_boot_lock /usr/local/lib/aa/upgrade.sh    # >= 1
    node$ aa status                                                # both slots Verified: true

## 2. A persist overlapping `aa status`

Start a persist; during its write phase:

    node$ time aa status

Expected: `[INFO] Waiting for another aa command to release the boot partition
(/run/aa/boot.lock, up to 1800 s)...`, then the status once the persist ends.
The persist ends `Boot slot switched to <X>`; `aa status` afterwards shows
`Boot slot: <X>`.

## 3. A persist overlapping the 600 s verify deadline

Reboot the node; start a persist so that boot + 600 s falls in its write phase
(start it about 520 s after boot; `cat /proc/uptime` gives the age).

- New `aa` on the running slot (after step 1): the persist succeeds. In `aa.log`
  the `verify-deadline` line comes after the persist's `switch:` line, or the
  deadline printed the wait message.
- Old `aa` on the running slot (a node not yet through step 1): the persist
  fails cleanly with `The boot partition is not mounted on /mnt/aa-boot any
  more`, or the bare `No known bootloader config` if the unmount came between
  the checks. Then:

      node$ aa status    # target slot "(empty)"; Boot slot = running slot

  and no `SLOT_<target>_VERSION=` line in `slots.meta`.

## 4. Ctrl-C on a waiting `aa status` leaves the persist's mount in place

During a persist's write phase, in an interactive ssh session:

    node$ aa status        # it prints the wait message; press Ctrl-C
    node$ grep ' /mnt/aa-boot ' /proc/mounts

Expected: `aa status` exits (status 130) at once; the mount line is still there;
the persist ends `Boot slot switched to <X>`.

## 5. A second persist without a reboot, killed during the write, then a power cycle

Persist once (loader now on the other slot, node not rebooted). Start a second
persist; in its write phase:

    node$ pkill -9 -f 'alpine-anywhere.*upgrade'; pkill -9 -x dd
    node$ aa status

Expected: `Boot slot` = the running slot, the target slot `(empty)`. Then
power-cycle the node from the provider (hard reset, not `reboot`). Expected: it
comes back on the slot it was running, `aa status` unchanged.

## 6. A non-root process cannot hold the lock

    node$ aa status >/dev/null; ls -ld /run/aa; ls -l /run/aa/boot.lock
    # drwx------ root ... /run/aa ; -rw------- root ... boot.lock
    node$ su -s /bin/sh warren -c 'exec 3</run/aa/boot.lock && flock -n 3 && echo HELD'
    # Permission denied, never HELD

## 7. The boot-time verify waits behind a holder and still verifies

    node$ flock /run/aa/boot.lock sleep 30 & sleep 1; time aa verify

Expected: the wait message, about 29 s, then `Slot <X> marked verified`. With
no lock possible (`AA_FLOCK=/nonexistent aa verify`) it warns `not serialised`
and still verifies; `AA_FLOCK=/nonexistent aa switch A` refuses.

## 8. `aa switch` after a boot-guard rollback gives one retry

Persist a slot made unverifiable (bench `unverif-slot.sh`), reboot, let the boot
guard roll it back (it is left with `Boot count: 2`, `Verified: false`). Then:

    node$ aa switch <slot>; aa status    # that slot: Boot count: 0, Verified: false
    node$ reboot

Expected: the slot boots (`init-aa.log`: `count=1 verified=false`, no rollback).
At its next boot (or at its 600 s deadline) it rolls back: `count=2`, `ROLLBACK`.

## 9. A persist killed during the write leaves no bootable record

Start a persist from a node that has rebooted since its last persist; in its
write phase kill it as in step 5.

    node$ aa status          # target slot "(empty)"
    node$ aa switch <target> # Refusing to switch to slot <target>: no image installed

The next persist rewrites the slot.

## 10. A persist from an unverified running slot is refused

On a node whose running slot shows `Verified: false` (step 8 before its
rollback, for instance), a persist ends
`Refusing to upgrade: the running slot <X> is not verified`, and the other slot
is unchanged; the same with `deploy-exit.sh -f`, whose `-f` reaches `aa` as `-f`
and only skips prompts.

## 11. A persist through the node agent's own command

Every step above persists through deploy-exit, which runs the freshly deployed
alpine-anywhere. `warren-node-agent` runs the node's baked `aa` instead:
`/usr/local/bin/aa upgrade` (`warren-node-agent/src/apply.rs`, `from_env`),
with no stdin. Once both slots carry the new build (step 1):

    node$ /usr/local/bin/aa upgrade </dev/null; echo "rc=$?"

Expected with the agent's default command as it stands: it stops at the
confirmation prompt (`Aborted by user`, rc 1), since it passes neither `--yes`
nor `-f`; record that, it is warren-core's to fix. Then with the flag the agent
would need:

    node$ /usr/local/bin/aa upgrade --yes </dev/null; echo "rc=$?"

Expected: the same outcome as a deploy-exit persist (`Boot slot switched to
<X>`, rc 0), the lock taken (step 2's `aa status` waits behind it).

## 12. A persist started right after a reboot, before `aa verify` has run

A slot keeps `Verified: true` across reboots once verified, so this only bites
a freshly persisted slot's first boot. Persist, reboot onto the new slot, and
start the next persist before `aa status` shows it `Verified: true` (to widen
the window, stop the exit right after boot: `s6-svc -d /run/service/warren-exit`;
aa-verify waits for it).

Expected: `Refusing to upgrade: the running slot <X> is not verified, and slot
<Y> is its only fallback`, nothing written, the loader unchanged. Through the
rollout tool: `PERSIST FAILED` naming that line. Record what the caller then
does (it must wait for `Verified: true` and persist again, never pass
`--replace-verified-fallback`). Start the exit again afterwards.

## 13. The bounded wait, with a holder that outlasts it

    node$ flock /run/aa/boot.lock sleep 150 &
    node$ AA_BOOT_LOCK_WAIT=60 aa status; echo "rc=$?"
    node$ AA_BOOT_LOCK_WAIT=60 aa switch <the running slot>; echo "rc=$?"

Expected: both print the wait message `(..., up to 60 s)`, then
`Gave up after 60 s waiting for /run/aa/boot.lock`, rc 1, and `aa status` once
the holder ends shows nothing changed. With a new holder:

    node$ flock /run/aa/boot.lock sleep 150 &
    node$ AA_BOOT_LOCK_WAIT=60 aa verify-deadline; echo "rc=$?"

Expected: it waits past 60 s, until the holder ends, then logs its
`verify-deadline:` line in `aa.log` (on a verified slot, `nothing to do`): the
deadline never gives up on the lock. `aa verify` behaves the same.

## 14. A truncated slot, booted once

Settles what the Alpine init does with a root that will not mount
(`docs/BOOT.md`). Use a slot that is **not verified** (a freshly persisted one,
not yet booted): a verified slot is never rolled back and would reboot for
ever. Have the provider's console open (serial or VNC).

    node$ aa status        # slot <X>: the boot slot, Verified: false
    node$ dd if=/dev/zero of=<slot X partition> bs=1M seek=8 conv=fsync
    node$ reboot

Expected on the console: the kernel panics (`Attempted to kill init`) within
seconds of `Mounting root`, reboots after 10 s, and the next boot comes back on
the previous slot. `init-aa.log` on the boot partition: `count=1` then
`count=2 ... ROLLBACK <X> -> <other>`. If instead the console sits at a shell
or a hang, record it: the doc's reading is then wrong. Persist again to rebuild
slot <X>.

## 15. The build's processes do not hold the lock

During a persist's build phase (`Installing packages`, `Creating squashfs`):

    node$ for p in /proc/[0-9]*; do ls -l "$p/fd" 2>/dev/null | grep -q /run/aa/boot.lock && echo "$(cat "$p/comm") ${p#/proc/}"; done

Expected: one line, the persist's own shell (`sh` or `alpine-anywhere`), no
`apk`, `chroot` or `mksquashfs`. During `Writing image to slot` a `dd` line is
expected as well: the slot write keeps the lock on purpose.

## Clean-up

Each step leaves the node on a slot it booted. Reinstall the bench exit if any
step ends otherwise, and record which step and its output.

## Order per node

1. The first persist onto this build goes through deploy-exit or the rollout
   tool, never the node agent, and starts more than 600 s after the node's
   last boot (past its verify deadline), with no other `aa` command running.
2. Reboot onto the new slot; wait for `aa status` to show it `Verified: true`.
3. A second persist rebuilds the other slot, so both slots carry the new `aa`.
4. No node-agent release is staged on that node before step 3 is done.
5. Bench nodes first; then one fleet node that can be reinstalled; then the
   rest of the fleet.
