# manga-sanitize never ran, and would have overwritten Kavita backups

**Date:** 2026-12-13
**Status:** fixed and verified in production (`6c0bb8f`).
**Impact:** no downloaded archive was scanned or sanitized for ~29 hours. The
security control that makes it safe for suwayomi to pull from hostile scanlation
sites was silently absent the entire time.

Two independent bugs. The second was invisible until the first was fixed.

## Bug 1: unschedulable job

`manga-data` is Longhorn `accessMode=rwo, migratable=false`, attached to one node.
Nothing constrained where the CronJob ran, so the scheduler placed it on `elcunhp1`
while the volume sat on `elcungem`. An RWO volume cannot attach across nodes, so
kubelet waited forever for a detach that could never happen:

```
Scheduled           -> elcunhp1
FailedAttachVolume  -> Waiting for detach for volume "pvc-3b82d6b6..."
                       Volume is already used by pod(s) suwayomi-..., kavita-...
```

The message is misleading. It named `kavita-54975dcbd5-rv69z`, whose ReplicaSet is
scaled to 0/0 - stale Longhorn attachment state, not a live holder. The real reason
was simply cross-node placement.

Every hourly run since the CronJob was committed (`cd31da6`, Dec 12 10:32, with no
`suspend` field) failed identically. Nothing ever appeared as obviously broken: the
CronJob has no `lastSuccessfulTime`, but there is also no alerting on that.

Fix: pin kavita, suwayomi and the job to `elcungem` with
`requiredDuringSchedulingIgnoredDuringExecution` on `kubernetes.io/hostname`,
matching the existing pattern in `apps/garage/base/deployment.yaml`. All three mount
the same claim, so co-scheduling is a hard requirement that was previously true only
by luck - a reschedule of either app would have broken downloads the same way.

## Bug 2: repack destroys imageless archives

Once scheduling worked, the script failed immediately:

```
/usr/local/bin/sanitize: cd: line 75: can't cd to /tmp/tmp.hIELck: No such file or directory
```

`repack` filters an unpacked archive down to reader content, then prunes empty
directories:

```sh
find "$tmp" -depth -type d -empty -delete
(cd "$tmp" && zip -q -r out.zip .)     # $tmp may no longer exist
```

When an archive contains **no images**, that prune removes everything including
`$tmp` itself, and the next line fails.

**Why this was dangerous rather than merely broken.** Kavita writes database backups
into its config dir, which lives inside the shared PVC and therefore inside the scan
tree:

```
/data/kavita-config/backups/kavita_backup_v0.9.1.4_*.zip
  kavita.db  appsettings.json  progress_export.csv  logs/  favicons/  templates/
```

These are zips with zero images. The filter deletes them all, then `mv "$tmp/out.zip"
"$src"` would replace the backup with an empty archive. Only `set -e` aborting at the
`cd` prevented data loss - luck, not design. Any archive that happened to contain one
image alongside junk would have been rewritten rather than skipped.

Fix, both parts needed:

- `skip_path()` excludes `*/kavita-config/*` and `*/backups/*` from sanitization
- if nothing survives filtering, leave the original untouched instead of rewriting it

## Verification

Against the **published** image, not just locally:

| case | result |
|---|---|
| Kavita-style backup (db + json, no images) | unchanged |
| plain imageless zip | unchanged, not emptied |
| real CBZ | kept both `.jpg`, stripped `meta.xml` |
| malicious archive | `payload.sh`, `shell.php` stripped; `page.jpg` kept |

Against live data on the real PVC: planted an archive containing `page.jpg` +
`payload.sh` + `shell.php` in `/data/downloads`, ran the sanitizer, confirmed only
`page.jpg` remained and both Kavita backups were still byte-identical at 51449 bytes.

Unattended scheduled run at 16:15 UTC: `Complete 1/1`, `node=elcungem`, exit 0.

## Notes for whoever debugs this next

- `imagePullPolicy: Always` is set, so `:latest` picks up rebuilds without editing the
  manifest. Rebuild happens automatically on push to main when `apps/manga/base/sanitize/**`
  changes (`.github/workflows/manga-sanitize.yaml`).
- Suwayomi's image has no `zip`; use the sanitizer image to create test fixtures on the
  PVC.
- A CronJob with `concurrencyPolicy: Forbid` and `activeDeadlineSeconds` will look
  healthy while failing every run. Check `status.lastSuccessfulTime`, not just that the
  CronJob exists.
- Longhorn RWO permits multiple pods on the attaching node - verified by mounting the
  same claim from a third pod successfully. Only cross-node is blocked.
