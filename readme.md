# Used Disk Checks

`disk-checks.sh` tests used SAS disks before you trust them with data. It reads the drive's SMART data, runs its short self-test, writes and verifies the whole disk, runs the long self-test, then compares the SMART data from before and after.

> **Warning:** `single` and `full` permanently erase every disk you list. Only `check` and `test-notify` leave disks untouched. Disk letters such as `sdf` can change after a reboot, so match the serial numbers before you start.

## Common commands

Run these from a root shell. Use `tmux` for anything longer than a `check`, so the test survives a dropped connection.

**Find the right disks**

```bash
lsblk -do NAME,SIZE,MODEL,SERIAL,WWN
```

**Look at a disk's health without erasing it**

```bash
./disk-checks.sh check sdf
```

**Test one disk** (one random write and verify pass; asks you to type `ERASE` first)

```bash
./disk-checks.sh single sdf
```

**Test several disks at once**

```bash
./disk-checks.sh single sdf sdg sdh sdi
```

**Run the most thorough test** (four write and verify passes)

```bash
./disk-checks.sh full sdf
```

**Test disks that still have old partitions or signatures**

```bash
./disk-checks.sh single sdf --force
```

**Run unattended, with an alert after every step**

```bash
./disk-checks.sh single sdf sdg sdh sdi --passive --force --notify-all
```

This erases the disks without asking. Check the disk names carefully.

**Use a name that doesn't change after a reboot**

```bash
./disk-checks.sh check /dev/disk/by-id/wwn-0x5000000000000000
```

**Save results in a new folder dated today**

```bash
NEW=1 ./disk-checks.sh single sdf
```

**Send a test alert**

```bash
./disk-checks.sh test-notify
```

## Setup

The script needs Linux and root. On Debian or Proxmox:

```bash
apt install smartmontools sg3-utils jq e2fsprogs tmux curl
```

### Alerts (optional)

Alerts are sent through [ntfy](https://ntfy.sh). Add your address to `~/.bashrc` for the user that runs the script, normally root, then open a new shell:

```bash
export NTFY_URL="https://ntfy.sh/<your-topic>"
```

- Keep the `export`, or the script won't see the variable.
- Use a root shell, because plain `sudo` normally drops the variable.
- Pick a topic that's hard to guess. Alerts include the hostname and disk serial numbers, and anyone who knows a public topic can read it.

Without `NTFY_URL` the script still runs, but sends no alerts. `--notify-all` and `test-notify` need it.

## Options

| Option | What it does |
|---|---|
| `--notify-all` | Sends an alert after each step, as well as the final result |
| `--passive` | Doesn't ask you to type `ERASE` |
| `--force` | Wipes old partitions and signatures first |

The script refuses to erase a disk that is mounted, used by LVM, RAID or an imported ZFS pool, named in a Proxmox VM or container config, or already being tested. `--force` doesn't override this. If a safety check can't run, the script stops.

## Results

Results are saved in `~/disk-test-results/<date>/`. Later runs are added to the same folder until you use `NEW=1`. Start with `final-comparison` for verdicts, or `combined-results` for everything.

| Verdict | Meaning |
|---|---|
| `PASS` | No problems found |
| `REVIEW` | Nothing failed, but something needs a look, such as existing grown defects or a high temperature |
| `FAIL` | A test failed, was interrupted, or the drive reported errors. The reason is shown next to the verdict |

| Exit code | Meaning |
|---|---|
| 0 | All disks passed |
| 1 | Not started: wrong usage, a missing tool or a failed safety check |
| 2 | At least one disk failed |
| 3 | At least one disk needs review, and none failed |
| 130 | Interrupted |

If you press Ctrl-C, the script stops the write tests, cancels the drives' self-tests and marks unfinished disks as `FAIL`.

## Known limits

- The verdict ignores weak sectors found by the drive's background scans, and rises in link or non-medium errors. Check these in the saved SMART report, even if a disk passes.
- Not all drives report pending defects. These show as `pending=n/a`, which doesn't affect the verdict.
- Temperature is only judged at the end of the run.
- `single` repeats the same 4 MiB block of random data, so it could miss data written to the wrong place.
- There's no warning if a disk is formatted with protection information. Look for `prot_en=1` in the results.
