# fakedrive.sh — detect fake-capacity drives and reclaim the real space

A Bash script for Linux that measures the **real capacity** of a suspicious USB
stick or "portable SSD", then reformats it to its honest size.

Written after dissecting an enclosure sold as a "16 TB M.2 SSD" that turned out
to hold 58 GiB of actual flash.

*Version française : [README.fr.md](README.fr.md)*

---

## The problem

Counterfeit drives ship with a reprogrammed controller that **lies to the
operating system** about its capacity. Windows and Linux both faithfully report
16 TB, file copies return no error, and everything looks fine.

Past the real physical capacity, two behaviours are possible:

- **Wrap-around** — writes fold back to the start of the drive and silently
  overwrite data already stored there.
- **Black hole** — writes are acknowledged and then discarded. Reads return
  nothing but zeros.

Either way, the loss is only discovered when you try to open the files, often
months later.

---

## Requirements

```bash
sudo dnf install f3 bc util-linux e2fsprogs dosfstools    # Fedora / RHEL
sudo apt install f3 bc util-linux e2fsprogs dosfstools    # Debian / Ubuntu
```

`f3` is only needed for the `verify` command.

## Install

```bash
chmod +x fakedrive.sh
sudo install -m 755 fakedrive.sh /usr/local/bin/fakedrive
```

---

## Quick start

```bash
# 1. Find the drive
fakedrive list

# 2. Measure and reformat (confirmation prompt at each destructive step)
sudo fakedrive auto /dev/disk/by-id/usb-SSD_SSD-0:0

# 3. Mount
sudo mkdir -p /mnt/usb
sudo mount /dev/disk/by-id/usb-SSD_SSD-0:0 /mnt/usb

# 4. Validate the whole surface (slow, but this is the definitive proof)
sudo fakedrive verify /mnt/usb
```

---

## Identifying the drive: don't use `/dev/sdX`

This is the classic trap. `/dev/sdb` can become `/dev/sdc` after a simple
unplug/replug, or if another stick is inserted in between. On a destructive
operation, hitting the wrong target means wiping the wrong disk.

The script therefore accepts three forms, and always shows the stable path:

| Form | Example | Stable? |
|---|---|---|
| Direct node | `/dev/sdb` | ✗ changes on replug |
| `by-id` path | `/dev/disk/by-id/usb-SSD_SSD-0:0` | ✓ tied to model/serial |
| Fragment | `SSD_SSD` or part of a serial number | ✓ looked up in `by-id` |

`fakedrive list` prints a "STABLE PATH" column — copy that value. If a fragment
matches more than one disk, the script refuses to continue and lists the
candidates.

---

## Commands

### `list`

Shows every disk with size, model, serial, bus and stable path. Read-only, no
risk.

### `probe <device>` — **destructive**

Measures the real capacity in two phases:

1. **Coarse sweep** — tests 1, 2, 4, 8 … 16384 GiB until the first failure.
2. **Binary search** — narrows the bracket to 256 MiB precision, typically in
   7 iterations.

Each tested position gets a **double check**, and this is the important part:

- write a unique marker at block 0;
- write a second marker at the tested position;
- read back the tested position → catches dead zones;
- **read back block 0 as well** → catches wrap-around.

That second read is essential. On a wrap-around drive, writing at position P
physically overwrites block 0, yet reading P still returns the correct marker.
Testing P alone would therefore give a false "OK". This is exactly the case
`f3probe` handles well and a naive test misses.

The result is cached in `/var/lib/fakedrive/` for the next command.

### `format <device>` — **destructive**

Creates a filesystem capped at the measured size, **minus a 3% margin**.

The filesystem is written **directly to the raw device, with no partition
table**. This isn't a shortcut — it's necessary. A GPT table writes a backup
header at the very end of the disk, i.e. at 15.3 TiB, into the void, and fails
with `Input/output error`. MBR sometimes gets written, but `parted` and `fdisk`
re-read the full geometry and usually refuse the operation.

Options:

```bash
sudo fakedrive format <device> -t ext4 -L MYDRIVE     # default
sudo fakedrive format <device> -t vfat -L MYDRIVE     # readable on Windows
sudo fakedrive format <device> -s 48G                 # skip probing, force a size
```

`exfat` and `ntfs` are not offered: their tools require a partition, which these
devices won't accept.

### `verify <mountpoint>`

Runs `f3write` then `f3read`: fills the whole volume and reads it all back.
This is the only truly definitive proof.

At 12 MB/s over 56 GiB, expect roughly **1 h 20**. Start it overnight.

The report must show **0 bytes lost**. If not, re-run `format` with a smaller
size.

### `auto <device>`

Runs `probe`, then offers to `format`. The shortcut for normal use.

---

## Built-in safeguards

- Hard refusal if the disk carries the root filesystem.
- Warning if the disk is neither removable nor on the USB bus.
- Refusal if you pass a partition (`/dev/sdb1`) instead of the whole disk.
- Automatic unmount before any write.
- Confirmation by typing the word `DESTROY` — not a plain `y/N`.
- Refusal if a search fragment matches several disks.

The `--yes` flag skips confirmation. Keep it for scripts, and only once you're
certain of the target.

---

## Reading the results

**Genuine drive** — the last block responds, no wrap-around:

```
  ok  No fake capacity detected. The drive appears genuine.
    usable: 465.76 GiB
```

**Counterfeit drive:**

```
  RESULT
    announced : 15.26 TiB
    real      : ~57.75 GiB

  xx  COUNTERFEIT DRIVE - overstated by a factor of ~270
```

Anything above a factor of 2 justifies a return to the seller. The `dmesg`
evidence (`Logical block address out of range`) together with the `probe` output
makes a case that's hard to argue with.

---

## Known limitations

- Does not detect **ageing flash**: a genuine drive with degrading cells will
  pass `probe` and fail `verify`. Hence the importance of step three.
- `probe` samples positions, it does not test every block. Only `verify` is
  exhaustive.
- USB-SATA bridges don't always report the "removable" attribute. The script
  warns instead of refusing — verifying the target is on you.
- An already-failing drive may drop off the bus mid-test. If `dmesg` shows
  repeated USB resets, swap the cable or port before drawing conclusions.

---

## Warning

This script **writes to the target device**. Picking the wrong target destroys
data. Always check the model, serial and size shown on the confirmation screen
before typing `DESTROY`.

Provided with no warranty of any kind.
