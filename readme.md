# Used Disk Checks

`disk-checks.sh` tests used SAS disks before you trust them with data. It reads the drive's SMART data, runs its short self-test, writes and verifies the whole disk, runs the long self-test, then compares the SMART data from before and after.

> 🚨 **This script can permanently erase disks.** `single` and `full` overwrite every disk you list, and the data can't be recovered. Read [Before you erase anything](#%EF%B8%8F-before-you-erase-anything) first.

| Command | Effect on your data |
|---|---|
| `check`, `test-notify` | ✅ Nothing is erased |
| `single`, `full` | 🚨 Everything on the listed disks is erased |

## ⚠️ Before you erase anything

1. **Back up anything you need**, and check that the backup opens.
2. **Match the serial numbers** to the labels on the drives. Letters such as `sdf` can change after a reboot or when a disk is added.
3. **Use `/dev/disk/by-id/` names** where you can, because they always point to the same drive.
4. **Run `check` first**, and confirm it reports the disks you expect.

The script refuses disks that it can see are in use, but don't rely on that alone. It can miss:

- exported ZFS pools
- extra disks in a multi-disk Btrfs filesystem
- disks that another server is using through shared storage
- unmounted disks that still hold data, if you use `--force`

## Common commands

Run these from a root shell. The examples use `sdf` to `sdi`, so **replace these with your own disks**.

### ✅ Safe: nothing is erased

**Find the right disks**

```bash
lsblk -do NAME,SIZE,MODEL,SERIAL,WWN
```

**Find a disk's permanent name**

```bash
ls -l /dev/disk/by-id/
```

**Look at a disk's health**

```bash
./disk-checks.sh check sdf
```

**Send a test alert**

```bash
./disk-checks.sh test-notify
```

### 🚨 Destructive: erases every listed disk

These can take a day or more on large disks. Start `tmux` first, so a dropped connection doesn't stop the test:

```bash
tmux new -s disk-checks
```

Before it starts, the script lists the disks and their serial numbers. **Check them before you type `ERASE`.** It's your last chance to stop without losing data.

**Test one disk** (one random write and verify pass)

```bash
./disk-checks.sh single sdf
```

**Test one disk by its permanent name** (recommended)

```bash
./disk-checks.sh single /dev/disk/by-id/wwn-0x5000000000000000
```

**Test several disks at once**

```bash
./disk-checks.sh single sdf sdg sdh sdi
```

> 🌡️ Testing several disks together creates more heat. Make sure they have good airflow, because the script only judges temperature at the end.

**Run the most thorough test** (four write and verify passes)

```bash
./disk-checks.sh full sdf
```

> ⏳ This writes the whole disk four times, so it takes much longer than `single` and adds wear.

**Save results in a new folder dated today**

```bash
NEW=1 ./disk-checks.sh single sdf
```

### ☠️ Extra caution: fewer safeguards

**Test disks that still have old partitions or signatures**

```bash
./disk-checks.sh single sdf --force
```

> ⚠️ Without `--force`, the script stops when it finds old partitions or signatures. That may be your only sign that you picked the wrong disk. Find out what's on it before you add `--force`:
>
> ```bash
> lsblk -f /dev/sdf
> ```

**Run unattended, with an alert after every step**

```bash
./disk-checks.sh single sdf sdg sdh sdi --passive --force --notify-all
```

> 🚨 **This starts erasing straight away.** `--passive` skips the `ERASE` prompt and `--force` accepts disks with existing data, so one wrong letter can destroy the wrong disk. Run `check` on the same disks first, and use permanent names.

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
- 🔒 Pick a topic that's hard to guess, and don't commit it to a repository. Alerts include the hostname and disk serial numbers, and anyone who knows a public topic can read it.

Without `NTFY_URL` the script still runs, but sends no alerts. `--notify-all` and `test-notify` need it.

## Options

| Option | What it does |
|---|---|
| `--notify-all` | Sends an alert after each step, as well as the final result |
| `--passive` | 🚨 Starts erasing without asking you to type `ERASE` |
| `--force` | ⚠️ Accepts disks with old partitions or signatures, and wipes them from every listed disk before testing starts |

The script refuses to erase a disk that is mounted, used by LVM, RAID or an imported ZFS pool, named in a Proxmox VM or container config, or already being tested. `--force` doesn't override this. If a safety check can't run, the script stops. See [what it can miss](#%EF%B8%8F-before-you-erase-anything).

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

> ⚠️ Stopping early doesn't bring anything back. Treat the data on every listed disk as lost once a `single` or `full` run has started.

## Known limits

> ⚠️ A `PASS` doesn't guarantee that a used disk will last. Keep backups of anything you store on it.

- The verdict ignores weak sectors found by the drive's background scans, and rises in link or non-medium errors. Check these in the saved SMART report, even if a disk passes.
- Not all drives report pending defects. These show as `pending=n/a`, which doesn't affect the verdict.
- Temperature is only judged at the end of the run.
- `single` repeats the same 4 MiB block of random data, so it could miss data written to the wrong place.
- There's no warning if a disk is formatted with protection information. Look for `prot_en=1` in the results.
