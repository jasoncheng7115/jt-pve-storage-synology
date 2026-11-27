# Testing and verification

This page has two jobs: to say **what has actually been verified and what has
not**, and to give the test plan that moves things from the second list to the
first.

It is kept honest deliberately. A storage plugin that quietly guesses is worse
than one that refuses, so every storage-server-facing fact carries where it came from,
and anything that could not be established says so.

---

## Source tiers

| Tier | Source | What it proves |
|---|---|---|
| 1 | **Real hardware** | Behaviour. The only tier that answers "did that really delete?" |
| 2 | **Synology's own CSI driver** (`SynologyOpenSource/synology-csi`) | That an API exists and roughly how it is called |
| 2 | **OpenStack Cinder's Synology driver** | The same, independently — and it knows things the CSI driver does not |
| 3 | **Synology Knowledge Center / SAN Manager specifications** | Product limits |
| 4 | **DSM Login Web API Guide** | Login and API discovery only. It documents no SAN API at all |
| — | Guessing | Not a tier. Not allowed in the code |

The two tier-2 sources **disagree with each other**, and where they do, the
disagreement is the interesting part. Session handling is the clearest case:
see "How a session is carried" below.

---

## Test hardware

| | |
|---|---|
| Models | **DS918+** and **DS925+** |
| DSM versions | **7.1.1**, **7.3.2** and **7.4.1** — the DS918+ was carried across a 7.1 → 7.4 upgrade with every LUN uuid intact |
| Volume | `/volume1`, **Btrfs** |
| Reported ceilings | Read from each NAS, never hardcoded. Both models report `max_iscsiluns` **256** and `max_iscsitrgs` **128** — the model's own numbers, not the 512/256 on the product-line specification sheet |
| Target implementation | `iscsi_target_type` = `lio4x` |
| Cluster | five Proxmox VE nodes, in production, also running other vendors' storage plugins |
| Note | The primary NAS is a **production** machine. Every write test ran under a dedicated name prefix with the owner's agreement, and every object created was deleted and the NAS confirmed back to its original contents |

**What has been run:** the whole plugin, not only the module layer. Every storage
operation has been driven end to end against this hardware from **both**
interfaces — the web interface and the command line — including backup and
restore, live migration, a node crash with HA takeover, a path failure under load,
and a whole-NAS outage. What each row of that covers is the operational checklist
below.

---

## Verified on hardware

Everything down to the `dev_attribs` table was read-only. The sections marked
as write tests below were run on a dedicated `pvetest-` name prefix, with the
owner's agreement, and every object created was deleted afterwards and the
storage server confirmed back to its original contents.

### LXC containers, the whole set of operations

Containers do not take the same path as virtual machines: PVE makes an ext4
filesystem on the block device this storage hands it and then mounts it, so
`path()`, `activate_volume`, `volume_size_info` and resize are all used directly by
the container tooling. The whole set was driven against a DS925+ (DSM 7.3.2-86009
Update 4) on a three-node cluster, with an Ubuntu 22.04 container:

| Operation | Result |
|---|---|
| `pct create` with the rootfs on this storage | pass. PVE makes ext4 on the LUN; `/` inside the container is `/dev/mapper/<map>` |
| Start, and enter the container | pass |
| Snapshot while running (`volume_snapshot_needs_fsfreeze` is true) | pass, with freeze and thaw both in the task log |
| Rollback | pass. 32 MiB of random data written inside and its sha256 recorded, overwritten with zeros, rolled back, sha256 identical |
| Delete a snapshot | pass |
| `pct resize rootfs +2G` | pass, ext4 grown online, new size visible inside |
| A second mount point (`-mp0 <storage>:2,mp=/data`) | pass: another LUN, another ext4, writable |
| Snapshot and rollback with two disks | pass, rootfs and mount point returned together |
| `vzdump --mode stop` | pass |
| `vzdump --mode suspend` | pass |
| `pct restore` into a new container | pass, marker sha256 identical |
| `pct template` | pass, `base-<id>-disk-0` |
| Linked clone | pass, `base-<id>-disk-0/vm-<id>-disk-0`, marker identical after boot |
| Full clone of a stopped container | pass |
| Offline migration to another node | pass, 3 seconds, recognised as shared storage |
| `--restart` migration of a running container | pass, 26 seconds |
| Destroying every container, including the template and its linked clone | pass, no disks left on the storage |
| Node state after removing the storage | the node the operations ran on was clean. **The other node kept its session**, which is PVE's shape rather than a defect; the per-node cleanup commands in the documentation clear it, measured |
| Storage-server side | 0 LUNs, 0 targets, 0 initiators |

Two limits, both measured:

1. **A container backup in `vzdump --mode snapshot` does not work.** It takes a
   storage snapshot and then mounts it to read the files out, and a Synology LUN
   snapshot has no device to mount. The plugin refuses in as many words:
   `a Synology LUN cannot be addressed at a snapshot: roll back to it, or clone it
   into a new disk`. Virtual machines are unaffected — QEMU reads the live disk.
2. **The refused attempt leaves PVE's own `vzdump` snapshot behind.** Its cleanup
   stops on the failed `umount -l -d /mnt/vzsnap0/`, so the snapshot it created is
   never deleted. `pct delsnapshot <ctid> vzdump` clears it, measured.

Two things in `PVE/VZDump/LXC.pm` settle this, and both were read rather than
inferred:

- Line 264 is `PVE::Storage::activate_volumes($storage_cfg, $volids, 'vzdump')`,
  and line 267 mounts each disk at that same snapname. So snapshot mode does not
  merely take a snapshot, it **activates and mounts the volume at the snapshot**.
  No CLI option changes that path: the mode is gated on
  `has_feature('snapshot', ...)`, which is legitimately true here, and there is no
  separate "mountable snapshot" feature to answer no to. Declaring `snapshot`
  false would only trade this error for `mode failure - some volumes do not
  support snapshots`, and would take real container snapshots away with it.
- **`deactivate_volumes` does not appear in the file at all** — zero occurrences.
  So the temporary-clone workaround that was considered for `copy => { snap => 1 }`
  fails here for the same reason: there is nowhere to give the clone back, and a
  leaked reflink grows as the source diverges.

And the leftover snapshot is explained by the order in `cleanup`: the `umount -l -d`
loop runs before the `remove_snapshot` block, `run_command` dies when unmounting
something that was never mounted, and the snapshot deletion below it never runs.

Two of PVE's own rules were confirmed in passing: a running container cannot be
full-cloned at all (PVE says "only possible from a snapshot"), and a full clone
from a snapshot is refused by this storage — **and the refusal left nothing behind
at the destination**, because PVE's error handler frees the disk it had created.

### How a session is carried — the two reference clients disagree, and one is wrong here

| Carrier | Result on DSM 7.1.1 |
|---|---|
| `_sid` form parameter (what Cinder sends) | **119, SID not found — every call fails** |
| `Cookie: id=<sid>` header (what the CSI driver sends) | works |

And the cookie is **not** set by the server: the login answers with the sid in
the body and no `Set-Cookie` at all, so the client has to construct the cookie
itself. A cookie jar stays empty and everything then fails with 119, which
looks like a broken login and is not one.

This plugin sends both carriers.

### Security settings that change the design

| Setting | Value | Consequence |
|---|---|---|
| `enable_csrf_protection` | **true** | Every request must echo the login's `SynoToken`, or the NAS answers **105 (insufficient permission)** — which reads exactly like a privilege problem. **Neither reference client sends it**, so neither works on a NAS configured this way |
| Auto Block | **on: 3 attempts / 5 min → 1 day** | A wrong password would lock a node out of the NAS for a day in about thirty seconds of normal polling. See `DSM-ACCOUNT.md` |
| `timeout` | **15 minutes** | Session expiry is a normal event, not an error. Re-login on 105/106/119 is the ordinary path |
| `skip_ip_checking` | false | A session is bound to its client IP; nodes necessarily have their own |

### LUN fields, as the NAS actually reports them

```
allocated_size  block_size  create_from  description  dev_attribs
dev_attribs_bitmap  dev_config  dev_qos  direct_io_pattern
flashcache_id  flashcache_status  is_action_locked  location
lun_id  name  restored_time  size  status  type  type_str  uuid
vpd_unit_sn
```

Three of these matter more than the rest, and **no public client reads any of
them**:

- **`vpd_unit_sn` is the LUN's uuid, character for character.** That is the
  SCSI VPD unit serial number, which is what a Linux WWID is built from. It
  means a LUN can be matched to a device by the kernel's own identification of
  it, instead of only by the path it was discovered on. Both reference clients
  use `/dev/disk/by-path` and nothing else.
- **`restored_time` exists**, which is evidence that restoring a LUN from a
  snapshot is a real, recorded operation — see the register's R-1.
- `lun_id` and a target's `mapping_index` are **different numbers**.
  `mapping_index` starts at **1**, not 0.

### How a LUN's uuid becomes a Linux WWID

Read from a host that had a LUN attached:

```
scsi-36001405a1b2c3d4d5e6fd4a7bd8c9dd0 -> sdg
VENDOR=SYNOLOGY  MODEL=Storage
SERIAL=a1b2c3d4-5e6f-4a7b-8c9d-0e1f2a3b4c5d     <- the LUN's uuid, unchanged
```

The relation is deterministic:

```
WWID = "3" + "6001405" + (the uuid with "-" replaced by "d", first 25 characters)
```

`6001405` is Linux-IO's IEEE company identifier, so Synology's target is
LIO-based — **but this is not stock LIO behaviour.** Upstream's
`spc_gen_naa_6h_vendor_specific()` converts the serial with `hex_to_bin()` and
**skips** any character that is not hex, which would give
`36001405a1b2c3d45e6f4a7b8c9d0e1f2` — and that is not what the NAS produces.
Synology maps the hyphen to `d` rather than dropping it. Reading the upstream
source would have given a confidently wrong answer here; only hardware gave the
right one.

Three consequences:

1. The WWID can be computed **before the device appears**, so a multipath map
   can be pinned deterministically and a node can tell whether the device it
   found is the LUN it asked for — instead of trusting the path it was
   discovered on.
2. **The last 11 characters of the uuid are discarded.** The WWID is therefore
   not a lossless function of the uuid, it cannot be inverted, and two uuids
   differing only in their tail would collide. With random uuids that is
   negligible, but the rule stands: the computed value is a **cross-check**,
   and the kernel's own identification is what decides.
3. The two strings a multipath `conf.d` drop-in needs are
   `vendor "SYNOLOGY"` and `product "Storage"`. **Neither is available from the
   NAS API** — they are SCSI INQUIRY responses. Guessing them wrong makes the
   drop-in silently ineffective, and an ineffective `no_path_retry` means
   queueing forever when every path is gone.

**One sample does not prove a rule.** The rule above reproduces one observed
WWID exactly, which is enough to act on as a cross-check and not enough to rely
on. The predicted WWIDs of two further LUNs are recorded privately, to be
checked the first time a test LUN is attached — and if the rule turns out to be
wrong, this section changes and the plugin keeps reading the WWID from the
kernel, which it does regardless.

If you attach a Synology LUN on any DSM version, this is a five-second
contribution:

```bash
# uuid from SAN Manager or the probe; WWID from the host that has it attached
ls -l /dev/disk/by-id/ | grep -i 6001405
```

### A filter that is not merely unverified, but verified to be incomplete

Synology's CSI driver lists LUNs with an explicit twelve-type filter
(`BLOCK`, `FILE`, `THIN`, `ADV`, `SINK`, `CINDER`, …, `BLUN`, `BLUN_THICK`, …).
On the test NAS, that filter returned **3 LUNs where the unfiltered listing
returned 4**. The hidden one:

```
type 295, VDISK_BLUN, 120 GiB — a Virtual Machine Manager virtual disk
```

Its 120 GiB comes out of the same volume as everything else, so a client
trusting that filter under-counts provisioned space by that much and cannot see
the object at all.

**So this project never sends the types filter.** It lists unfiltered and
matches locally on the name, which is the only ownership test it trusts anyway.
The probe now runs both listings and reports what the filter would have hidden,
because the next DSM may hide a different type.

This is the general rule made concrete: a listing this plugin asked to filter
must be checked to have filtered, and "nothing there" and "filtered out" are
indistinguishable in the answer.

### A create that reports failure can create the LUN anyway

Reproduced deterministically. A LUN name of exactly **255 characters** is
refused with error **18990068** — and the LUN is created regardless: full name,
correct size, `status: normal`, entirely usable. At 256 characters the refusal
is clean (**18990503**, an illegal name) and nothing is made.

```
create, 255-char name  ->  REFUSED 18990068
                       ->  ... and 1 new LUN is on the storage server
create, 256-char name  ->  REFUSED 18990503, nothing created
```

**So a failed create must never be believed on its own.** After any create
failure the plugin looks the name up, and either adopts what it finds or
deletes it. Without that, every such failure leaks a LUN that Proxmox VE has no
record of: the space is gone, nothing points at it, and the next attempt makes
another one.

This is why the name limit is also enforced **before** the request is sent
rather than left to the NAS to reject.

### Rollback is safe here, and that was not a given

`restore_snapshot` takes **`src_lun_uuid` and `snapshot_uuid`**. Sending the
snapshot alone is refused with **18990508**, so the LUN must be named too.

Three things were measured, and all three had to come out this way for a
rollback to be shippable at all:

| Question | Answer |
|---|---|
| Does the LUN's uuid change? | **No.** So the SCSI serial and the WWID are unchanged, and a node does not suddenly see a different disk |
| Do snapshots newer than the one restored survive? | **Yes.** Restoring to the oldest of three left all three in place |
| Is it recorded? | `restored_time` goes from 0 to the epoch second of the restore |

The second answer is worth dwelling on, because the related projects had to
**refuse** a rollback past newer snapshots — on those arrays the newer ones are
destroyed, and a plugin that let PVE do it silently would delete snapshots the
user could still see. Here nothing is destroyed, so
`volume_rollback_is_possible` does not need that restriction and a storage can
be rolled back repeatedly.

### Snapshots and clones have no dependency chain

Every other array in this family refuses to delete an object something else
depends on, and both of those refusals have been the source of real defects.
Synology refuses neither:

| Attempted | Result |
|---|---|
| Delete a LUN that has snapshots | **Allowed.** The snapshots go with it — `list_snapshot` on the deleted uuid answers 18990531, so nothing is orphaned |
| Delete the snapshot a clone was made from | **Allowed**, and the clone stays `normal` and usable |
| Delete a LUN that is **mapped to a target** | **Allowed** |

So the dependency-purging the related projects need is unnecessary — but the
third row moves work onto the plugin instead: **nothing stops a mapped LUN being
deleted**, so unmapping before deleting is entirely this plugin's
responsibility. A LUN deleted while still mapped leaves every node that had it
with a device that answers nothing.

### A clone from a snapshot is thin

`clone_snapshot` produces a `BLUN` with `allocated_size: 0` — space-efficient,
so linked clones and templates are genuinely cheap rather than full copies.

### `mapping_index` is reused, so a device path is not an identity

```
map three LUNs to one target      -> indexes 1, 2, 3
unmap the middle one              -> indexes 1, 3
map a fourth LUN                  -> indexes 1, 2, 3   <- the new LUN took index 2
```

**The freed index is handed to the next LUN.** A node holding a stale device for
`...-iscsi-<iqn>-lun-2` would find that path now resolves to a completely
different LUN. This is the "wrote to the wrong disk" class of fault, and it is
reachable by ordinary use: detach a disk, attach another.

Both public reference clients identify devices by `/dev/disk/by-path` and
nothing else. **On this storage server that is not safe.** It is why the WWID derivation
above is load-bearing rather than a convenience: a device is accepted only once
the kernel's own identification of it matches the LUN that was asked for.

### Mapping adds, and unmapping is surgical

| Call | Behaviour |
|---|---|
| `map_target` with one target, on a LUN already mapped elsewhere | **Adds.** The existing mapping survives |
| `unmap_target` with one target | Removes **only** that one |

This is the opposite of Unity's `hostAccess`, where the list is replaced and
sending one host unmaps every other node in the cluster. Here per-node mapping
is safe as written. The plugin still reads the current list and sends the union,
because a behaviour that has been measured once on one firmware is not a promise.

### Concurrency and sessions

- **Sixteen simultaneous creates all succeeded**, in 15 s, and the storage server's
  contents matched what the API reported — no lost or duplicated LUN. The ~1 s
  per create suggests DSM serialises internally, which would explain why
  Cinder's driver wraps every request in a process-wide lock, but nothing here
  required that lock for correctness.
- **A second login on the same account does not evict the first.** Both sids
  work simultaneously, so a cluster of nodes sharing one account will not knock
  each other out — which error 107, "session interrupted by a duplicate login",
  had made a real worry.

### The kernel side, confirmed on a second sample

A 2 GiB thin LUN was mapped to a purpose-made target and attached to a Proxmox
VE node. The WWID rule derived from the first sample predicted the answer
exactly:

```
LUN uuid            13a3cd1e-f296-4d4b-b712-a85c139f9dac
predicted WWID      3600140513a3cd1edf296d4d4bdb712da
scsi_id -g -u       3600140513a3cd1edf296d4d4bdb712da     <- identical
/sys/.../device/wwid  naa.600140513a3cd1edf296d4d4bdb712da
```

Two independent samples with unrelated uuids now agree, so the derivation is
usable as a cross-check. The kernel's answer is still what decides.

What the device reports of itself:

| | |
|---|---|
| Vendor | `SYNOLOGY` (8 bytes) |
| Product | `Storage` (16 bytes, space-padded — `Storage         `) |
| Revision | `4.0` |
| `TPGS` | **1** — the device advertises implicit ALUA |

### The multipath findings, which change how a device is addressed

**There is no built-in multipath configuration for Synology.** `multipathd show
config` contains no `SYNOLOGY` entry at all, so the `conf.d` drop-in this plugin
ships is not a tuning nicety — without it the device falls back to the generic
defaults, and on the test node those include `no_path_retry "queue"`, which is
precisely the setting that turns the loss of every path into an unkillable hang.

**`/dev/mapper/<wwid>` cannot be assumed to exist.** The test node has
`user_friendly_names yes`, so multipath named the map `mpathc`. The related
projects return `/dev/mapper/<wwid>` from `path()`, and here that path would
simply not be there. What *is* always there is the dm-uuid link:

```
/dev/disk/by-id/dm-uuid-mpath-3600140513a3cd1edf296d4d4bdb712da -> ../../dm-9
```

So a device is addressed by that, or by resolving the map name from the WWID —
never by assuming a naming policy the node's administrator chose. Setting
`user_friendly_names no` globally would rename **other vendors'** maps on the
same node, which this project does not do.

Also worth knowing: **`/dev/disk/by-id/scsi-*` did not appear at all** for the
attached device on this node, though it did on another host with the same LUN
type. It is not a reliable handle either.

And when tearing a map down, `multipath -f` may answer **"device not found"**
because `fail_if_no_path` has already caused multipathd to remove it. That is
success, not an error.

### Clone timings, and why `allocated_size` must not be used for capacity

A clone of a LUN holding 512 MiB of real data:

| | |
|---|---|
| `is_action_locked` cleared after | **3.5 s** (0.0 s for an empty LUN) |
| The clone's reported `allocated_size` | **512 MiB** |
| Space actually consumed on `/volume1` | **0 bytes** |

So the clone is a **reflink**: the blocks are shared, and `allocated_size`
counts them for both LUNs. **Summing `allocated_size` over-reports usage, and by
an unbounded amount** — a template with twenty linked clones would appear to
consume twenty times what it does. Capacity therefore comes from the volume's
own `size_free_byte`, never from adding up LUNs, which is what `status()` does.

A snapshot of the same LUN completed in **0.20 s** regardless of its contents.

**Space is reclaimed lazily.** After deleting a LUN that had 512 MiB written to
it, the volume's free space had not moved several minutes later. Nothing is
lost — Btrfs returns it in its own time — but a plugin that expected free space
to rise immediately after a delete would draw the wrong conclusion, and a
`syno-min-free` guard must not be surprised by it.

### R-14: a non-administrator could not even log in

A freshly created non-administrator account was refused at the login itself with
**402**, before any SAN API could be tried — so this run could not distinguish
"cannot reach the SAN APIs" from "cannot log in to DSM at all". Narrowing it
further needs the DSM application privilege granted by hand in the interface,
and that is one login attempt per try against an **Auto Block policy of three
failures in five minutes for a one-day block**, so it was left alone
deliberately. The practical guidance in `DSM-ACCOUNT.md` is unchanged: the
account has to be an administrator, and everything else should be taken away
from it.

Two incidental findings from that attempt, both worth keeping:

- Passing `expired=now` to `SYNO.Core.User` `create` produces an account that
  exists and cannot log in. The symptom is a 402 that reads like a permission
  problem — a parameter whose meaning was guessed, quietly creating a broken
  account.
- `SYNO.Core.User` `set` with `expired=never` **reported success and changed
  nothing.** Another API answer that cannot be taken at face value.

### Two nodes, and one limitation that is PVE's shape rather than a bug

Verified on a two-node cluster (node A on kernel 7.0.2, node B on 7.0.14,
so not a clone of each other):

| | |
|---|---|
| Both nodes report the storage `active` with identical capacity | yes |
| `shared` is forced to 1 without appearing in `storage.cfg` | yes |
| **Two DSM sessions on one account, from two IPs, at once** | yes — R-13 answered in a real cluster: they coexist, nothing is evicted |
| Two iSCSI sessions on one target with `max_sessions = 0` | yes, both listed by the NAS |
| Both nodes read the same bytes from the same LUN | yes |
| Offline migration | 2 s, no disk copy |
| **Live migration** | **3 ms downtime**, and the source node released the device as the destination took it |
| Data intact after two migrations | yes, same sha256 |
| Snapshot taken while the VM was live, then rolled back | yes, data correct |

#### `find_multipaths` is a per-node policy, and it decides whether a map exists

This is the finding that only a second node could produce. node A had
`find_multipaths no`, so multipath built a map for every device and everything
worked. node B had `find_multipaths yes`, which builds a map **only** for a
device with two or more paths, or one whose WWID is already in
`/etc/multipath/wwids`. With a single portal there was therefore **no map at
all** — session up, by-path device present, and the path this plugin hands out
pointing at nothing.

So the plugin no longer hopes for a map. It runs `multipath -a <wwid>`, which
appends exactly one WWID to that file, then asks for the map by WWID, and
**fails the activation** if it still does not appear rather than starting a VM
against a path that is not there. Never `multipath -A`, and never `-w`/`-W`,
which rewrite the file and would drop other vendors' entries.

#### Removing a shared storage leaves the other nodes' sessions behind

`on_delete_hook` runs on **one** node — the one where `pvesm remove` was typed.
It removes the target and releases that node's session. The other nodes are never
told.

**And `deactivate_storage` will not save you, because nothing calls it.** Verified
across the whole `/usr/share/perl5/PVE` tree on Proxmox VE 9: only the dispatcher
in `Storage.pm` and the per-plugin implementations exist, and neither `pvestatd`
nor the API ever invokes it. This project's own earlier text claimed that disabling
a storage made "each node deactivate on its next poll" — that was wrong, and the
sibling NetApp plugin had already found and corrected the identical claim.

So the leftover — a dead session and a failed map pointing at a target that no
longer exists — is **operator territory**, and the procedure below is the real one
rather than a formality:

```bash
# 1. On EVERY node, while the storage still exists in the configuration:
pve-syno-reap --storage <storage>            # dry run, shows what is left
pve-syno-reap --storage <storage> --remove   # then act

# 2. Only then, on one node:
pvesm remove <storage>
```

`pve-syno-reap` exists for the node that is never told anything: **a hard-reset
node does not run `deactivate_volume` at all**, so its tracking file keeps an
entry for a LUN it is no longer attached to. The tool defaults to a dry run,
never touches a device that is in use, and skips — rather than assumes —
anything whose state it cannot establish.

It was originally written for a second case as well, and **that case has been
re-measured and no longer occurs** — see *Migration no longer leaves a map
behind* below.

If a session is still left on a node after the storage is gone from the
configuration, the tool can no longer find it, and it is manual:

```bash
multipathd disablequeueing map <map>
dmsetup message <map> 0 fail_if_no_path
multipath -f /dev/mapper/<map>
iscsiadm -m node -T <iqn> -p <portal> --logout
iscsiadm -m node -T <iqn> -p <portal> -o delete
```

### Real multipath, at last — and Auto Block, which I triggered

Everything before this was single-path. With both of the NAS's addresses as data
portals:

```
mpathl (36001405...) dm-9 SYNOLOGY,Storage
size=1.0G features='1 queue_if_no_path' hwhandler='1 alua' wp=rw
`-+- policy='service-time 0' prio=50 status=active
  |- 6:0:0:1 sdc 8:32 active ready running     <- via 192.0.2.10
  `- 7:0:0:1 sdd 8:48 active ready running     <- via 192.0.2.11
```

**Failover, with continuous reads running throughout.** One portal was blocked at
the node with `nft`:

| | |
|---|---|
| The blocked path | `failed faulty offline` within ~15 s |
| The surviving path | stayed `active ready running` |
| **Reads that failed** | **0 of 60** |
| Recovery after unblocking | reinstated automatically in ~10 s |

`path_checker tur`, `failback immediate` and `polling_interval 5` — the drop-in
doing exactly what it is for.

**A management outage does not take the data with it.** Blocking only DSM's port
5001 and leaving 3260 alone: the storage reported `inactive`, the other storages
on the node were unaffected, `pvesm status` grew by about one
`syno-status-timeout` and no more, the warning appeared **once** rather than on
every poll, the disk stayed readable, and it recovered by itself when unblocked.

#### The credential latch did not work, and finding out cost a real block

A rejected credential must be tried **once**. The latch was an instance field —
and the plugin builds a new API object for every call, so it died with the
object. Three polls would have been three failed logins.

It is now a file under `/run`, and verified: across five polls, exactly one
attempt reached the NAS and the other four refused locally.

**But the test itself tripped Auto Block**, and that is worth recording as
plainly as possible:

```
from the tested node:  login -> 407   (IP blocked)
from another node:      login -> OK   (the block is per source address)
the iSCSI data path:    unaffected — existing sessions and I/O continued
```

Three failed logins in five minutes blocks that address for **a day**. The
protection now works; the demonstration of why it is needed was not a
simulation. If it happens: **Control Panel → Security → Account → Auto Block →
Allow/Block List**, and remove the address. The data path keeps working
throughout, which is exactly what makes it easy to miss.

**Removing the entry restores access immediately** — confirmed by a single login
from the blocked node afterwards, which succeeded. There is no need to wait out
`expire_day`, and no restart of anything on the NAS or the node is involved.

### Name rules

| | |
|---|---|
| Length | 200 characters accepted exactly. 255 refused-but-created, 256+ cleanly refused. The exact ceiling between 200 and 255 was not pinned because nothing here needs a name that long |
| Legal | `-` hyphen, `.` dot, `:` colon, upper case, digits |
| **Refused** (18990503) | **`_` underscore**, space, `+`, `@` |

**The underscore matters.** A Proxmox VE storage id may contain one, and the
related projects fold a storage id into the array object's name — so the folding
here cannot use `_`, and a storage id containing one has to be sanitised to
something legal. That reintroduces the collision the related projects hit, where
two different storage ids fold to the same prefix and each can then see and
delete the other's disks, so the check that refuses the second such storage is
not optional on this storage server.

### Size granularity: there is none, and the documented minimum is not enforced

Every size asked for was created **exactly**, with no rounding at any boundary:

```
1 GiB + 1 byte, 1 GiB - 1 byte, 1 GiB + 512, 3 GiB + 12345   all exact
100 MiB   exact          1 byte   exact
```

That is simpler than every other array in this family — no alignment arithmetic
is needed. But note the second half: the knowledge centre documents a **1 GB
minimum LUN size** and **the API does not enforce it**. A one-byte LUN was
created without complaint. So the minimum is the plugin's to enforce, and a
storage that accepted a tiny disk would be relying on undocumented behaviour.

### `is_action_locked` after a create

Cleared after **1.2 s** for a 1 GiB thin LUN, and a delete issued immediately
after the create — with no wait at all — succeeded. So the lock is not a
blanket gate on the next operation; it has to be polled where it matters
(cloning) rather than assumed everywhere.

### `dev_attribs` — the real key names

Read from an existing LUN:

| Key | Value on a thick LUN | Meaning |
|---|---|---|
| `emulate_3pc` | 1 | XCOPY / third-party copy |
| `emulate_tpws` | 1 | WRITE SAME |
| `emulate_caw` | 1 | ATS / Compare and Write |
| **`emulate_tpu`** | **0** | **UNMAP / discard — space reclamation** |
| `emulate_fua_write` | 0 | |
| `emulate_sync_cache` | 0 | |
| **`can_snapshot`** | **0** | whether snapshots are possible at all |

This changes how a LUN must be created: `can_snapshot=1` and `emulate_tpu=1`
have to be sent explicitly, or you get a LUN that cannot be snapshotted and
never returns freed space. **The CSI driver takes `dev_attribs` entirely from
its caller and defaults nothing; Cinder sends none at all.** Neither could
have told us this — the hardware did.

### Targets

`max_sessions` **defaults to 1**, and a target left at 1 admits exactly one
node. Any target a PVE cluster shares must be set to 0.

A target's IQN embeds the NAS hostname **as it was when the target was
created** — the test NAS has targets carrying two different hostnames because
it was renamed. So an IQN must never be derived from the current hostname and
then compared against existing targets.

### API surface

1184 APIs advertised. All SAN APIs are on `entry.cgi`, all `requestFormat=JSON`
(**every parameter must be JSON-encoded**), all v1 only:
`SYNO.Core.ISCSI.{LUN,Target,Node,Host,FCTarget,Lunbkp,Replication,VMware}`,
`SYNO.Core.Storage.{Volume,Pool,iSCSILUN}`. `SYNO.API.Auth` is v1-7.

`SYNO.Core.ISCSI.Host` — the IQN access-control object — **exists and answers**
(`{"hosts":[]}`). Neither reference client knows it is there.

There is no `SYNO.San.Nvme.*` on this model, so it has no NVMe-of support.

---

### Snapshot names: the NAS refuses nothing, and PVE is the stricter of the two

Asserted for a long time as "snapshot names are free". Measured , and it
is true to a degree that makes validation unnecessary:

| Tried | Result |
|---|---|
| 40 characters (PVE's own maximum) | accepted |
| 64, 128, **256** characters | accepted |
| `_` `+` `@` `/` `%` `:` and a **space** | all accepted |
| a **leading hyphen** | accepted |
| Chinese characters | accepted |

That is a different rule from LUN names, which refuse `_`, space, `+` and `@` with
18990503. Nothing here needs sanitising — and more usefully, **PVE is the stricter
end**: `pve-snapshot-name` is `pve-configid` capped at 40 characters, and
`CONFIGID_RE` is `[a-z][a-z0-9_-]+/i`. So a snapshot name reaching this plugin can
only ever be a letter followed by letters, digits, underscores and hyphens, up to
40 — a strict subset of what the NAS takes. There is no combination PVE can produce
that the NAS will refuse.

### The snapshot name is invisible in SAN Manager, so it goes in the description

SAN Manager's snapshot list shows **time, consistency state, description, status and
lock — and no name column at all**. The `name` field exists in the API, and the
plugin matches on it, but an operator looking at DSM cannot see it.

The description used to be `Proxmox VE <storage>`, so every snapshot of every disk
on a storage looked identical in the interface, and the one question an operator
actually has — *which PVE snapshot is this row?* — had no answer without going back
to PVE and comparing timestamps.

Found the way these things are found: the author took a snapshot called `install1`,
opened the snapshot list, and could not find that name anywhere. It was there. DSM
just does not display it. The description is now `install1 (Proxmox VE <storeid>)`,
verified reading back from the NAS for four different name shapes.

### R-25 answered, by a snapshot on someone else's cluster

`create_time` is **epoch seconds**. Measured on a snapshot Jason took
through the Proxmox VE interface:

| | |
|---|---|
| `create_time` | `1786070747` |
| as epoch seconds | `02:45:47 UTC` |
| what PVE displayed | `10:45:46` local, UTC+8 = `02:45:46 UTC` |

Within one second. This could not be settled read-only because **a LUN carries no
`create_time` field at all** — only a snapshot does, and the test NAS had none.
It took a snapshot existing on hardware, which is exactly the kind of thing the
register is for.

The same read settled the field names, which had been asserted from the reference
clients rather than observed. `list_snapshot` returns **`name`** and **`uuid`** —
not `snapshot_name` and `snapshot_uuid`, which is what a first probe assumed and
got `None` for. The plugin already matched on `name` and `uuid`, so it was right;
the probe was wrong. Full set:

```
create_time  snapshot_time  name   uuid   parent_uuid  parent_lun_id
snapshot_id  taken_by       type   status  total_size  mapped_size
root_path    description    version  is_app_consistent  is_user_locked
```

`taken_by` came back as `jt-pve-storage-synology` verbatim, on a cluster this
project has never touched — which is the ownership gate working where it matters,
rather than in a test.

### R-14, probed on hardware: a plain account cannot even authenticate

A temporary account was created on the NAS with the owner's permission, probed, and
deleted. Both groups were byte-for-byte identical before and after.

| Step | Result |
|---|---|
| Groups that exist on DSM 7.1.1 | exactly three: `administrators`, `http`, `users`. **There is no iSCSI or SAN-specific group** |
| New account, no groups at all | **login refused, error 402** |
| Added to `users` (membership confirmed from the group side) | **login still refused, 402** |
| `SYNO.Core.Group.Member add group="administrators"` | **reported `success: true` and did nothing** |
| `SYNO.Core.User get` on the account | returns `name` and `uid` only — no privilege fields at all |
| The account this plugin uses (`dev`) | is in `administrators` |

So the API cannot be used to isolate a minimum privilege set, and the probing stopped
there rather than guessing at an undocumented model on a production NAS.

**What this changes in the documentation:** the honest statement is not "an
administrator is required" — that was never demonstrated either — but that **a plain
DSM user cannot authenticate at all**, and the gate is something DSM exposes only
through its own interface. R-14 stays open, with the remaining step written down as
something to check in the UI rather than through the API.

#### A third DSM API that reports success without acting

`SYNO.Core.Group.Member/add` answered `success: true` for `administrators` and the
membership list — read back from the group's own side — did not change. The same call
for `users` DID take effect, so it is not that the method is broken; it silently
declines the privileged case.

That is now three:

| Call | Reports | Does |
|---|---|---|
| `SYNO.Core.ISCSI.LUN create` with a 255-char name | failure (18990068) | **creates the LUN** |
| `multipath -w <wwid>` (with multipathd running) | `wwid ... removed` | nothing |
| `SYNO.Core.Group.Member add` to `administrators` | `success: true` | nothing |

**Verify the effect, not the answer.** Rule 35 says `success` is the only success;
these say that even `success` is not enough when the effect can be read back
independently. And the user-side `additional=["groups"]` returns an empty list for an
account that IS in a group, so the side you ask matters too.

### Node failure, fencing and takeover — the tests that needed a node to lose

Run on node B, with the owner's permission to disrupt it. The cluster kept quorum
throughout (2 of 3), and his own HA resource on pve3 was untouched.

| Test | Result |
|---|---|
| **Clean reboot** with a VM running and the LUN attached | PVE stopped the VM on shutdown, the plugin untracked; node came back with **no stale map, no stale session, empty tracking**. VM restarted, data intact |
| **Hard reset** (`sysrq-trigger b`), no cleanup at all | node came back with no stale map or session — the reboot clears kernel state — but a **tracking entry that nothing would ever remove** |
| **HA fencing**, VM under `ha-manager` | pve2 rebooted and rejoined inside the fence window, so HA restarted the service there rather than relocating. Storage re-attached with no help; data intact after a crash-boot with fsck |
| **Takeover while the crashed node was still down** | pve1 started the VM in **3.6 s**, with pve2 dead and **its session still registered on the NAS**. Guest booted, old data intact, new data written |
| pve2's return after the takeover | storage `active`, no map, no session, and it did **not** contest the disk |

The takeover is the one that mattered. A shared target with `max_sessions=0` was
carrying **two connected sessions** at the moment of the crash, and the surviving
node attached the LUN without waiting for anything to time out. That is the
property a production cluster depends on, and it had never been demonstrated.

#### A crash leaves a tracking entry, and it is not an orphan

The hard reset exposed a gap. `WwidState` keeps what this node has attached;
`deactivate_volume` removes the entry. A node that is hard-reset never runs it, so
the entry survives — while the LUN still exists on the NAS, so `orphans` correctly
does **not** report it. Nothing would ever have cleaned it up.

It is not dangerous: every consumer re-checks for a device before acting. But it is
a record asserting this node holds something it does not, and `deactivate_storage`
reads a non-empty tracking file as "still in use".

`reap_orphans` now handles it as a distinct case, and the check is
`map_is_gone` — **not** `device_path_for_wwid`, which collapses "no device" and
"the stat never came back" into undef by design. Untracking on that would be
exactly the bug fixed one release earlier. Only a confirmed *gone* untracks
anything.

It is left to the operator rather than done on the `activate_storage` path, because
that path may not mutate anything — so after a node crash, `pve-syno-reap` is worth
running. It is reported in the dry run, so nobody has to guess.

### The production-readiness battery, and the cost of holding a cluster-wide lock

`cluster_lock_storage` serialises every allocation on a storage **across the whole
cluster**. So the time one allocation takes is the time every other node waits, and
under fifteen concurrent allocations from three nodes one of them failed on the
lock wait.

Measured, then fixed:

| Per allocation | Before | After |
|---|---|---|
| Wall clock | 3.6 s | **2.16 s** |
| DSM sessions opened | 2 | **1** |
| HTTP requests | 17 | **12** |
| Full `LUN list` calls | **3** | **1** |

Three listings for one allocation, at ~0.6 s each on a NAS holding **seven** LUNs —
and that listing grows with every LUN on the NAS, not just this storage's, because
the types filter is never sent. Where they came from:

- `find_free_diskname` → `list_images`, which **opens its own DSM session**: a
  second login, a second API discovery and a second logout, all inside the lock
- `assert_room_for_lun` → another listing, for a count
- `warn_if_near_lun_limit` → another listing, for a warning

`alloc_image` now fetches it once and passes it to all three. `find_free_diskname`
takes an optional listing; every other caller behaves exactly as the base class
does. And `wait_unlocked` polled with `sleep 1` while the register records the lock
clearing in **0.20 s** — so a fifth of a second cost a whole one, on every create
and every snapshot, inside the lock. It polls at 0.2 s now.

Fifteen concurrent allocations from three nodes then completed in 37 s with no
failures and no duplicate names.

#### A three-valued answer negated, in a fix for a different bug

`_detach_local`'s new residual-path removal was written
`if (!map_is_gone($wwid))`. `map_is_gone` returns **1 / 0 / undef**, where undef is
"the stat never came back" — so a bare negation reads "could not tell" as "still
there" and **deletes the sd devices on a state nothing had established.**

Not theoretical. `qm stop` followed by `qm rollback` failed with:

```
storage 'pvesyno': no device for 'pve-pvesyno-vm-9990-disk-0' appeared on this
node after logging in to iqn.2000-01.com.synology:pve-pvesyno-tgt
```

The devices had been removed on an undef and the rescan did not recover them in
time. Rule 12 broken inside a fix written the same hour, and only running it showed
it. The branch now requires `defined $gone && !$gone`.

#### The rest of the battery

| Test | Result |
|---|---|
| 15 concurrent allocations, three nodes | 37 s, 15/15, no duplicates |
| `qm move_disk` to `local-lvm` and back | both directions, guest booted from the moved-back disk |
| Snapshot of a **running** guest, then rollback | guest boots and sees the pre-snapshot content |
| DSM management port blocked, guest doing I/O | `inactive` in 6.3 s, warned **once**, **0 I/O errors in the guest**, recovered on the first poll after unblocking |
| `syno-min-free` above the NAS's free space | allocation refused, with the figures |
| 1 MiB requested | 1 GiB created — the documented minimum the API does not enforce |

### Backup, a real guest, and three nodes — the run that closed the last gaps

Everything before this was `pvesm` and `dd`. This was a cirros guest booting from a
Synology LUN, backed up three ways, restored, migrated across three nodes and
rebooted. No KVM on any node, so all of it under TCG emulation.

| | |
|---|---|
| Import (`qm importdisk`, 112 MiB) | 8 s |
| Guest boot from the LUN | mounted `sda1`, **resized the filesystem to fill the LUN**, reached a login prompt |
| `vzdump --mode snapshot` (live) | 13 s, 36 MB archive, `resuming VM again` after the QMP backup started |
| `vzdump --mode stop` | 19 s, VM stopped and restarted correctly |
| `vzdump --mode suspend` | 15 s, resumed after 1 s |
| `qmrestore` to a new VMID on the same storage | 1 GiB read, 94.7 % sparse |
| Restored guest booted, payload `md5` | **identical to the original** |
| Live migration pve1 → pve2 | downtime **5 ms** |
| Live migration pve2 → pve3 | downtime **87 ms**, `/proc/uptime` 405 s — continuous through both |
| Guest reboot | payload intact |
| Three nodes, one shared storage | all three `active`, all three authenticated from the replicated credential |

`/etc/pve/priv/storage/` replicates: a file written on pve1 appeared on pve2 and
pve3 within seconds at mode `0600`. That was the load-bearing assumption of the
credential change and it had not been checked until now.

#### Two defects, and the second was the same work written twice

**`WwidState::orphans` had no caller.** It was written for the case below,
documented at length, and invoked from nowhere — dead code standing in for a fix.

The case: a VM live-migrated pve1 → pve2 → pve3 and destroyed on pve3 left
**pve1 and pve2 each holding a multipath map and a tracking entry for a LUN that no
longer existed.** PVE's only `deactivate_volumes` call during migration is inside
`sync_offline_local_volumes`, so — the reasoning went — for a shared storage the
source node is never told.

### Migration no longer leaves a map behind

**Measured: and it did not reproduce.** A VM was migrated
node A → node B and back, offline and online, in both directions. The node
the VM left was checked directly and held **0 multipath maps, 0 by-path devices
and an empty tracking file** — cleaner than the original measurement predicted.
`vm_stop_cleanup` calls `deactivate_volumes` when the VM stops on the source
after the switch, so the source node *is* told.

The original measurement predates the `_detach_local` fix described below: the
version that stopped at the first flush left a map that a correct detach does
not.

**What has not been re-measured** is the exact original scenario — a VM migrated
away and then destroyed on a *later* node. Since migrating away now leaves
nothing behind, there should be no map left to go stale, but that is an inference
and is recorded as one rather than as a result.

**And `_detach_local` could not clean it up.** When the LUN is deleted from another
node, this node's iSCSI session is still up, so each `sd` node survives as a dead
device and multipathd rebuilds a map over it — `failed faulty running`, one path,
pointing at nothing. `free_image` captured the slaves, flushed, removed the
residual paths and flushed again. `_detach_local` stopped at the first flush. The
same procedure written twice, and only one copy correct; the reaper's first real
run reported **`flush incomplete`** and the map stayed. It now removes residual
paths when — and only when — a flush has failed, so an ordinary VM stop is
unchanged.

With both fixed, `pve-syno-reap --remove` cleared the dead map on pve1 and pve2
and left the live LUN, the running VM and the node's NetApp maps untouched.

#### Nothing in Proxmox VE calls `deactivate_storage`

Verified across the whole `/usr/share/perl5/PVE` tree: only the dispatcher in
`Storage.pm` and the per-plugin implementations exist. Neither `pvestatd` nor the
API invokes it.

So this project's own instruction that `pvesm set --disable 1` makes "each node
deactivate on its next poll" was **false**, and a code comment written the same
afternoon claiming PVE calls it "when it is finished with the storage on this node"
was false too. The sibling NetApp plugin had already found and corrected the
identical claim — a family lesson this project failed to import rather than a new
discovery. Per-node cleanup is operator territory, and `pve-syno-reap` is the path.

### The hardware run of this session's own changes, which found four more

The credential move, the session release, the shrink refusal and the feature
correction had all been unit-tested and none had been driven against the NAS. The
first minute of doing so found a release-blocker.

**`pvesm add` could not work at all in 0.5.3~beta1 or 0.5.4~beta1.**

```
# pvesm add synologysan pvesyno --syno-password '...' ...
missing value for required option 'syno-password'
```

`extract_sensitive_params` removes every sensitive property from the parameters
**before** `check_config` validates them — PVE does them in that order. So by the
time the required-option check ran, the password it was looking for had already
been taken out. A sensitive property must be declared `optional => 1`, and the
plugin enforces its presence itself; PVE's own CIFS plugin does exactly this. No
unit test could have caught it, because the fault is in the interaction between
two PVE stages.

**CHAP was applied only when the target was created.** Measured: `pvesm set
--syno-chap-username` succeeded, the next activation refused nothing, and the
target still reported `auth_type=0` on the NAS. An operator adding CHAP to an
existing storage got no error and no access control — worse than the empty-secret
fault it was found next to, because there is nothing at all to notice. `ensure`
now reconciles CHAP against what the storage server reports, and the update hook pushes the
secret to **every** target the storage owns, because in `per-volume` mode there is
one per disk.

**A CHAP username with no secret was accepted and merely warned about.** Refusal
must precede the state change, so it is refused now — and `pvesm set` leaves the
configuration untouched.

**Validating against `$scfg` in the update hook is wrong.** PVE applies `$delete`
*after* the hook returns, so `$scfg` still holds a property the operator is
removing while the credential store has already honoured the deletion.
`pvesm set --delete syno-chap-username,syno-chap-password` refused itself. The
hook now computes the effective configuration — current, minus deletions, plus new
values — which is what PVE will write.

Then everything else was re-verified end to end: allocate, activate, a
block-level rollback (`sha256` before = after, with an 8 MiB random pattern zeroed
in between), a clone from the snapshot, twelve consecutive failed operations to
exercise the `DESTROY` logout with no session exhaustion, free, disable, remove.
**The NAS ended with its original four LUNs and three targets and no `pve-`
anything**, and the node with no map, no session, no node record and no drop-in.

#### `multipath -w` reports success and does nothing

Found while checking the one leftover: `/etc/multipath/wwids` keeps a line per LUN
ever attached, and nothing removes it.

| | Documented | Measured |
|---|---|---|
| `multipath -w <wwid>` | "Remove the WWID for the specified device from the WWIDs file" | prints `wwid '<...>' removed` and **changes nothing** with multipathd running. The file's mtime moved and its content did not |
| `multipathd del wwid <wwid>` | — | `fail` |
| `multipath -W` | "Reset the WWIDs file to only include the current multipath devices" | **not run and never will be.** The test node's file holds 334 entries, **319 of them NetApp's** |

So the plugin does not remove them, deliberately, and does not claim to. That is
the third external tool in this project to report success for work it did not do,
after DSM's refused-but-created create and the plugin's own silent shrink.

The residue is harmless for a checkable reason rather than by hope: a WWID is
derived from the LUN's uuid, so a stale entry can only ever match the LUN it came
from, which is deleted. It is not a route to the wrong disk.

### The audit's third pass: a fix that broke CHAP, and a claim nobody had measured

Two of the three findings here are about the *previous* pass. That is the point of
running the audit again after changing things.

**Moving the credentials broke CHAP, silently and in the worst direction.** Making
`syno-chap-password` a sensitive property means PVE strips it from the config — so
`$scfg->{'syno-chap-password'}` became undef. Both CHAP call sites were still
reading it from there, and both consumers ended in `$opt{chap_password} // ''`. So
the result was not a failure: it was an **empty CHAP secret**, written to the
target on the NAS and into the node's iSCSI record. Access control that reports
itself as configured and admits anyone. There is one accessor now, and neither
consumer accepts a missing secret — there is no safe default for a shared secret,
so both refuse.

**`copy => { snap => 1 }` was a promise the plugin could not keep.** `qm clone
--full --snapshot <name>` asks PVE for the `copy` feature with a snapshot name;
a yes sends it to `qemu-img convert` on `path($scfg, $volname, $storeid,
$snapname)`, which dies — a Synology LUN has no device at a snapshot until it is
cloned or rolled back. RBD can say yes because it addresses `pool/image@snap`
directly. So PVE began an operation and failed partway, reporting a problem with
addressing rather than with what was asked. Saying no makes it refuse up front
with something actionable, and the action — a linked clone from the snapshot — is
supported.

`t/11-features.t` now parses the feature table and asserts that only `clone` and
`snapshot` are claimed for a snapshot, so adding a `snap` key forces someone back
to the two refusals that make the claim safe.

**R-25 was recorded as measured and never was.** The comment on the snapshot
timestamp said `create_time` had been "confirmed against the NAS's own clock". No
such measurement exists in this register. It cannot be settled read-only either:
**a LUN carries no `create_time` field at all**, so it needs a snapshot taken and
read back.

Nothing in Proxmox VE 9 reads the value — `Replication` and `QemuServer` use the
snapshot *names* and a `parent` field — so a wrong unit would break nothing today.
It is guarded regardless: a value outside 2001–2065 yields no timestamp rather
than one dated 1970, and a millisecond value is converted. Reporting a wrong
timestamp is worse than reporting none, because it looks like an answer.

### The audit's second pass: four more, and where the credentials were

The first pass looked at bounds and guards. The second followed the data, and the
worst finding was not in the plugin's logic at all.

| Found | Consequence |
|---|---|
| **`syno-password` was written into `/etc/pve/storage.cfg`** | that file is `root:www-data 0640`, and a property PVE does not know is a secret is returned by `GET /storage/<id>` to any user with `Datastore.Audit`. A read-only auditor could read a DSM credential with SAN Manager rights. `syno-device-id` — a standing 2FA bypass — was stored the same way |
| **Nine methods leaked a DSM session on their error paths** | twenty build an API object, nine have a `die` before the `logout`. R-13 established a second login does not evict the first, so they accumulated: one per failed attempt |
| **A shrink was silently declined, not refused** | PVE writes the *requested* size into the VM configuration whatever the plugin returns, so the configuration would claim a size the NAS does not have |
| **The delete-on-refusal cleanup proved nothing** | it deleted what a lookup found, and the only thing separating that from a pre-existing LUN was the error code not being 18990538 |

The credential one is the instructive one, because of **why** it was silent.
`PVE::Storage::Plugin::sensitive_properties` falls back to a hardcoded list when a
plugin declares nothing — `encryption-key keyring master-pubkey password` — and
`syno-password` is not in it. A prefixed property name defeats the default, in the
least safe direction, with no warning at any layer. Verified directly against
PVE's own machinery rather than by reading:

```
PVE reports sensitive for synologysan: syno-chap-password syno-device-id
                                       syno-otp syno-password
handed to the hook in %sensitive:      syno-device-id, syno-password
written into storage.cfg:              syno-location, syno-portal, syno-username
```

They now live in `/etc/pve/priv/storage/<storage>.syno`, 0600. **Anyone upgrading
must treat the old value as disclosed** — moving a secret that `www-data` could
read is not the same as protecting it.

### The third module of this shape, and the prediction that came true

`CLAUDE.md` had said: if a third module of functions-not-methods appears, give it
the same guard. `Command` was that module and the guard was missing. It surfaced
the moment its first test was written, because `$C->is_block_device($path)` is
the natural thing to write:

```
Odd number of elements in hash assignment at Command.pm line 50.
```

Perl bound the class name to `$path` and the remaining argument to `%opts`. The
function then answered **"not a block device"** for a device that exists — and
the audit line "`-b` on a `/dev` path goes through `is_block_device`" would still
have read as satisfied.

This is the worst form of the bug in this family so far. `Naming`'s shifted call
refused something it should have allowed; `Multipath`'s ignored a setting this
one **answers a safety question wrongly, quietly, in the direction of acting.**

### R-10 narrows: the only schedules on this NAS cannot reach a LUN's snapshot list

Read-only, from the node DSM was not blocking. The question was whether a user's
**scheduled** snapshots appear in `list_snapshot` and could therefore be deleted
or rolled back to by a VM operation.

| What was asked | Answer |
|---|---|
| `SYNO.Core.ISCSI.LUN.Snapshot.Schedule` | **error 102 — no such API.** LUN snapshot scheduling is not a separate endpoint on DSM 7.1.1 |
| `SYNO.Core.TaskScheduler list` | 4 tasks, 2 of them snapshot-related and enabled — both **share** snapshots (`Share [photo] Snapshot`, `Share [homes] Snapshot`) |
| `list_snapshot` on each of the four LUNs already on the NAS | **0 snapshots on all four**, so no foreign `taken_by` sample was available |

A shared-folder snapshot is a different object from a LUN snapshot and cannot
appear in a LUN's snapshot list, so on this NAS the hazard is not reachable at
all. What remains unmeasured is a LUN snapshot schedule created through Snapshot
Replication, which needs that package configured against a LUN this plugin owns.

**It does not gate anything, because the filter is a whitelist.**
`snapshot_list` keeps only snapshots whose `taken_by` equals this plugin's own
marker — so an unknown origin is excluded by default rather than needing to be
recognised. A blacklist would have had to be told about every kind of snapshot
DSM can produce; this one does not.

### The audit run that found two things

Run mechanically over the whole tree rather than by reading. Most of the
checklist was already clean — `decoded_content` is always `charset => 'none'`,
no decision is made on message text, no `-b` on a `/dev` path bypasses the
bounded helper, no password reaches a URL, `LC_ALL=C` is pinned in the one place
commands are run. Two were not:

- **An unbounded `waitpid` on a success path.** `sysfs_read_with_timeout` cleared
  its alarm and then reaped with `waitpid($pid, 0)`. Reaching it requires EOF,
  which means the child had already flushed and was on its way to `_exit` — so it
  is safe by argument. But "the child must have exited by now" is the reasoning
  behind every other hang this module exists to prevent, and a child merely
  stopped rather than dead would block it forever. It is a bounded reap now, with
  no signal: the child did its job.
- **The ownership gate was in `free_image` only.** `volume_snapshot_rollback`
  **overwrites a disk** and was relying on the `taken_by` whitelist — sound, since
  a snapshot this plugin took implies a LUN it owns, but that is inference where
  the rule asks for a check. Both snapshot paths now call
  `is_pve_managed_volume($name, $storeid)` directly.

## Not verified

Nothing in this list is acted on by code. Where a plugin decision depends on
one, the plugin refuses rather than assumes.

### Needs a write on hardware

| # | Question | Why it matters |
|---|---|---|
| R-1 | ~~The method name, its parameters, and whether a rollback is safe~~ **FULLY ANSWERED: `restore_snapshot(src_lun_uuid, snapshot_uuid)`.** The LUN uuid is unchanged, snapshots newer than the restored one survive, and `restored_time` records it | Rollback is therefore shippable, and `volume_rollback_is_possible` does **not** need the refusal the related projects require. Sending the snapshot alone is refused with 18990508 |
| R-2 | ~~Does `unmap_target` replace a LUN's target list or add to it~~ **ANSWERED: `map_target` ADDS, `unmap_target` removes only what is named.** The union is still sent, because one measurement on one firmware is not a promise | If it replaced, unmapping one node could unmap all of them — which is what Unity does |
| R-3 | ~~LUN name length limit and legal characters~~ **ANSWERED.** 200 accepted; `_`, space, `+`, `@` refused; a 255-char name is **refused-but-created** | See the write-test sections above. The underscore refusal changes how a storage id is folded into a name |
| R-4 | ~~Size granularity~~ **ANSWERED: exact at every size, no rounding.** But the documented 1 GB minimum is **not enforced by the API**, so the plugin enforces it | Getting less than was asked for means a filesystem that fills and then fails. Here the risk inverts: nothing stops a nonsensically small LUN |
| R-5 | ~~The Linux WWID a LUN's `vpd_unit_sn` becomes~~ **ANSWERED and confirmed on two independent samples.** `WWID = "3" + "6001405" + uuid(- becomes d), first 25 chars`, verified against `scsi_id` on an attached LUN | Decides how a node identifies its device. Still a cross-check only: the kernel's own answer is what the plugin acts on |
| R-6 | ~~Whether a LUN with snapshots refuses deletion, and a snapshot with a clone~~ **ANSWERED: neither refuses, and nor does a MAPPED LUN.** Snapshots go with their LUN and are not orphaned | No dependency purging is needed — but unmap-before-delete becomes entirely the plugin's responsibility |
| R-7 | ~~Whether a clone is thin or a full copy~~ **ANSWERED: thin.** `clone_snapshot` gives a `BLUN` with `allocated_size: 0` | Linked clones and templates are genuinely cheap |
| R-8 | ~~How long `is_action_locked` stays set~~ **ANSWERED:** 1.2 s after a 1 GiB create, 0.0 s cloning an empty LUN, **3.5 s cloning a LUN holding 512 MiB**, and 0.20 s for a snapshot of any size. An immediate delete after a create succeeds anyway | A large clone can outlast a naive wait — the CSI driver's own bound is 20 s, which a clone of a few hundred GiB could exceed |
| R-9 | ~~Whether the listings have a server-side cap~~ **ANSWERED PER LISTING, re-measured read-only on DSM 7.4.1 ().** `LUN list` and `Target list` **ignore `offset`/`limit` entirely** — the same full list comes back for `limit=1` as for no parameters — and neither reports a total. `LUN list_snapshot` is the exception: it **does** report a `count` beside the array, and that count agreed with the row count on all nine LUNs, including one holding a snapshot. Measured at 9 LUNs, 4 targets, 1 snapshot; a threshold above those counts cannot be ruled out from this | **A silently truncated listing reads as "this is everything"**, and the code that reads it decides what may be deleted. Parameters being ignored is the strong evidence: a paged API honours `limit`. And where a total *is* reported it is now checked — `assert_room_for_snapshot` refuses when `count` disagrees with the rows, because it counted the array, and under-counting there fails in the direction of taking the snapshot |
| R-10 | ~~Whether DSM's own scheduled snapshots appear in `list_snapshot`~~ **FULLY ANSWERED, and the filter holds.** A daily LUN snapshot schedule was enabled in SAN Manager on `pve-<storeid>-vm-146-disk-0` (DS918+, DSM 7.4.1-90080) and the 18:00 run was measured read-only. The scheduled snapshot **does** appear in the LUN's `list_snapshot` — so the worry was real — and it is **distinguishable**: `taken_by` is **`scheduler`** where this plugin's is `jt-pve-storage-synology`, with `name` `SnapShot-1` and `description` `Scheduled snapshot taken by [nas2]`. Verified end to end through the plugin itself: the NAS held **two** snapshots on that LUN and `volume_snapshot_info` reported **one** to Proxmox VE — only its own. `count` also agreed with the row count on the mixed set, which is a second data point for the check added in 0.6.22 | This was the entry that could have let PVE show a user's scheduled snapshot as its own and then delete it. It cannot: the `taken_by` filter is measured, not assumed. The other half also holds — `assert_room_for_snapshot` uses `all => 1` and therefore counted **two**, which is what the shared 256-per-LUN ceiling requires. One consequence worth knowing: DSM names its scheduled snapshots `SnapShot-N`, and this plugin sends the PVE snapshot name to the NAS verbatim, so a PVE snapshot deliberately named `SnapShot-1` would be refused as a duplicate (18990513) rather than silently merged |
| R-11 | ~~`mapping_index` ceiling per target, and whether it is reused~~ **ANSWERED: it IS reused.** A freed index goes to the next LUN mapped | This is the "wrote to the wrong disk" fault, reachable by detaching one disk and attaching another. It is why device identity comes from the kernel's WWID and never from a path. **The ceiling is now measured too: 200 LUNs were mapped to one target with no refusal and `mapping_index` ran 1 to 200 unbroken.** 201 to 245 is untested and cannot be reached cheaply — that model holds 256 LUNs and the array used for it already had 11, so filling the rest would leave a production NAS at its ceiling for the duration |
| R-12 | ~~Whether DSM tolerates concurrent requests~~ **ANSWERED: sixteen simultaneous creates all succeeded** and the storage server matched what the API reported. ~1 s each suggests internal serialisation | Cinder wraps every request in a process-wide lock; nothing here needed it for correctness |
| R-13 | ~~Whether a second login on one account evicts the first~~ **ANSWERED: it does not.** Both sessions work simultaneously | Error 107 had made this a real worry for a cluster sharing one account |

### Needs a non-administrator account

| # | Question |
|---|---|
| R-25 | ~~The unit of a snapshot's `create_time`~~ **ANSWERED: epoch seconds**, measured against PVE's own displayed time on a real snapshot — see above. Originally: Believed to be epoch seconds; asserted in a code comment as "confirmed against the NAS's own clock" until , when the audit found no measurement behind it. **It cannot be settled read-only: a LUN carries no `create_time` field at all**, so it needs a snapshot taken and read back against the NAS's clock. Nothing in Proxmox VE 9 reads the value, and the plugin now yields no timestamp rather than an implausible one |
| R-14 | ~~The minimum DSM privileges~~ **ANSWERED: there is no finer-grained privilege to grant, so the account must be an administrator.** Two halves. Through the API, on DSM 7.1.1: only three groups exist and none is iSCSI-specific; an account with no groups is refused at login with **402**, and so is one in `users`; `SYNO.Core.User get` exposes no privilege fields; and `Group.Member add` to `administrators` reports success without acting. Then in the DSM interface, on **7.4.1-90080 (DS918+)**, the account's **Applications** tab was read directly: it lists twenty applications — AFP, Active Backup for Business (three entries), Audio Station, Central Management System, Cloud Sync, DSM, Download Station, FTP, File Station, Notification Center, Note Station, SFTP, SMB, Synology Photos, Surveillance Station, Synology Drive, Universal Search, rsync and the text editor — and **not one of them is SAN Manager, Storage Manager or iSCSI.** So the access this plugin needs cannot be granted or denied as an application at all; it comes with `administrators` | The question was never whether an administrator works, it was whether anything smaller does. It does not, and now that is a reading of DSM's own interface rather than an inference from the API's silence. What the finding *does* enable is worth acting on: those twenty applications **can** each be denied to the account, so a dedicated administrator with every other application denied, 2FA, and an IP restriction is the smallest configuration that exists. `DSM-ACCOUNT.md` says so |
| R-26 | **New, and open.** `SYNO.Core.System info type=define` reports **two** snapshot ceilings, not one: `max_snapshot_per_lun` **256** and `max_snapshot_per_lun_v2` **128**. The share pair is the same shape — `max_snapshots_per_share` 1024 against `_v2` 512. The plugin reads the first. Confirmed on a second machine: **DS925+ on DSM 7.3.2 reports the identical pair** — 256 against 128, and 1024 against 512 for shares — so it is systematic rather than a quirk of one model or one firmware. Which one DSM actually **enforces** is unknown, and it cannot be settled read-only: it needs a 129th snapshot on one LUN | If `_v2` is the enforced value, `assert_room_for_snapshot` guards at twice the real limit and the NAS refuses first — a guard whose whole purpose is to refuse **before** the storage server does. A `_v2` suffix on a Synology key usually marks a newer generation, and this plugin requires **Btrfs** LUNs, so `_v2` being *our* number is the case to worry about. Neither direction risks data: guarding too high means the NAS returns an error, guarding too low means the plugin does. The conservative fix is to take the lower of the two and name both numbers in the refusal; it is **not applied yet**, because it changes behaviour on every storage and the project owner has not ruled on it |
| R-27 | ~~`qm move_disk` back onto this storage and `qmrestore` fail after a LUN has been deleted~~ **FIXED in 0.6.25, found by re-running the release checklist against a release that had already shipped.** After a LUN is deleted the NAS reuses its mapping index, and the node reuses the sd node with it: the kernel re-reads the VPD on rescan and updates `/sys/block/<sd>/device/wwid` to the **new** LUN, while **multipathd never re-reads the path** and goes on holding a map for the LUN that is gone. Measured side by side — kernel `naa.60014052e46494ed5667d4a29dbe0dd9`, multipathd `36001405bbc484c9dc23cd4accd8f7fd1`, the same `sde`. `ensure_map` then waited for a map that could never be built. `activate_volume` now detects it and asks the **kernel** to rediscover the device — remove the sd node, rescan the session, re-confirm the WWID, ask for the map again — which is the only remedy that was measured to work | It failed **four times in a row**, each with a fresh WWID, on two release-checklist rows (B3, E4). **Never a data risk**: the plugin refused rather than using the device, which is rule 48 doing its job. Three other fixes were tried and reverted rather than shipped — clearing the sd node on a WWID mismatch (the kernel never reports one here), asking multipathd for its view (the command runner correctly refused the argument `'%d %w'` because the untaint allowlist has no space, and the `eval` swallowed the die so the branch silently never ran), and drop-path/flush-corpse/re-add-path (the corpse survives). Verified on node A, PVE 9.2.5, `find_multipaths no`, DS918+/DSM 7.4.1: the recovery fires and the activation succeeds, and it does **not** fire on a clean node, where B3 and E4 pass unchanged |
| R-28 | ~~Which characters DSM accepts in a LUN name~~ **ANSWERED by asking DSM: 33 characters, one create each, verified by a lookup and deleted afterwards.** Accepted: letters, digits, `-`, `.`, `:` — and `\`, which this plugin refuses anyway. Everything else is refused with **18990503**: `_` `~` `!` `#` `$` `%` `^` `&` `*` `(` `)` `+` `=` `@` `,` `;` `?` `/` `\|` `[` `]` `{` `}` `<` `>` `` ` `` `'` `"` and space | The register previously named four of them, which was a sample rather than the set. It matters because **Proxmox VE puts a snapshot name inside a volume name** when a snapshot includes RAM, and a `pve-configid` is `[a-z][a-z0-9_-]+` — so both `_` and `-` are ordinary there. The plugin now whitelists `[A-Za-z0-9.:-]` and maps `_` to `.` reversibly |
| R-29 | **New, and open. Proxmox VE 9.3 adds a SAN view that offers to wipe a LUN, and nothing in it can recognise a `synologysan` LUN as in use.** Read from the shipped `libpve-storage-perl` 9.1.26 rather than run: `SAN::assert_lun_unreferenced` recognises a storage's own LUN through `$scfg->{target}`, and this plugin declares no `target` property at all, so that branch can never fire for this type. What is left in `wipe_lun` is node-local state: LVM on the LUN, a mounted filesystem, a device-mapper holder, and `Diskmanage::device_opener`, which is what a running guest trips. **Read on a 9.3 node rather than out of an unpacked package; nothing destructive was run, and no storage of this type exists on that cluster to run it against** | The target is `shared`, so every logged-in node lists every LUN of the storage. On the node running the guest, the open device refuses the wipe; on any other node none of those guards necessarily holds, so a disk in use elsewhere in the cluster can be offered for wiping on the node an operator happens to be looking at. The check reads a property, so what is missing is a declaration rather than a mechanism; one of the two target modes puts a separate target on every disk, and no single value describes it. The remedy is an operator one and both READMEs carry it. The one thing 9.3 did force into the code is separate and already done: `import_raw_stream` counts the bytes of a `raw+size` stream and dies if they disagree with its header, so `volume_export` now takes its header from the node's own map instead of from the NAS |

### Supported by design, unverified — needs hardware this project does not have

Both of Synology's high-availability arrangements are implemented. **A manual
switchover on an SHA pair has now been reported from hardware.** An auto-failover
has not, and no dual-controller chassis has been near this. The plugin **warns**
on a shape it cannot verify rather than refusing it, and will not claim otherwise
until someone reports a run.

| # | Question |
|---|---|
| R-15 | ~~**Synology HA (SHA)**: does the cluster IP behave as a single management address across a switchover, and does `SYNO.Core.ISCSI.Node`'s uuid — which this plugin uses as the storage's identity — survive one?~~ **ANSWERED for a manual switchover, from an operator's report on an RS2423RP+ SHA pair (DSM 7.4.1) rather than from a measurement here.** With a guest running: the uuid is unchanged, so the storage keeps its identity; `multipath -ll` is identical before and after, meaning the WWID, the map and the paths all survive; the target IQN and portal are unchanged; and the iSCSI sessions came back on their own in **23 seconds** after 8 retries, with the guest unaffected. Those 23 seconds never reached multipath: a Proxmox VE node ships `node.session.timeo.replacement_timeout` at 120, so the session was still in recovery, no path was ever failed and `no_path_retry` did not come into it. **Still open: the ungraceful half.** A manual switchover waits for writes to finish; an auto-failover on power loss does not, and Synology's own white paper says data still in the failed server's cache may never be re-sent. Worth knowing for capacity planning: Synology's published switchover times are 30 to 64 seconds by model and rise with the number of LUNs, of which this plugin makes one per VM disk |
| R-16 | **UC / SA dual-controller models** (`firmware_ver` containing `DSM UC`): both controllers have their own management address and there is no floating one. `SYNO.Core.Network.Interface` accepts `relay_node=node0`/`node1` to enumerate the peer — on the single-controller test NAS both answer with the same interfaces, so the mechanism is harmless where it is not needed. **Implemented from Synology's own CSI logic; unverified.** The open questions are the ones a chassis answers: whether a LUN is owned by one controller, and whether a target's portals differ per controller — which together decide whether a node reaches its disk after a failover |

---

## Before every release — the operational checklist

**Drive it from the web interface.** That is not a preference: `pvedaemon`,
`pveproxy`, `vzdump` and `pct` run as `#!/usr/bin/perl -T` **with no `PATH` at
all**, while `qm`, `pvesm`, `pvesh` and `qmrestore` do not. Five defects have
lived in code that worked perfectly from `qm` and failed from the interface an
operator actually uses, and two rounds of hardware verification passed while the
web interface went on failing. **A run from a shell is a regression check, not a
verification.**

| | Operation | What it exercises |
|---|---|---|
| **A1–A4** | Add · edit · set CHAP · remove a storage | `on_add_hook`, `on_update_hook_full`, `on_delete_hook`, the credential store in `/etc/pve/priv`. **Not reachable from the GUI** — PVE hardcodes its storage-type list, so this stage is `pvesm` plus a `perl -T` run on the node |
| **B1** | Add a disk | `alloc_image`, and the first one creates the target |
| **B2** | Resize | `LUN::resize`, then `grow_map` — the map must reach the new size, not just the NAS |
| **B3** | Move to another storage and back | `volume_export` / `volume_import` |
| **B4** | Detach and remove | `free_image`: unmap, delete the LUN, flush the map, untrack |
| **C1 · C2** | Snapshot, running and stopped | `volume_snapshot`, the host cache flush, the DSM description |
| **C3** | **Roll back** | `restore_snapshot`, the cache flush *and* invalidation, and the session rescan — DSM asks the initiator to log out while it restores |
| **C4** | Delete a snapshot | the ownership gate |
| **C5** | Read the name in SAN Manager | that the PVE snapshot name reached the description |
| **D1** | Stop and start | `activate_volume`: iSCSI login, session rescan, WWID confirmation, map creation, tracking |
| **D2** | Migrate away and back, offline and online | that the source node is left clean |
| **D3 · D4** | Full clone · clone from a snapshot | `clone_image`; D4 needs `--full 0` and the command line |
| **D5** | Template, then linked and full clone from it | `create_base` and both clone paths |
| **E1 · E2 · E3** | Backup in all three `vzdump` modes | the read path under `-T` |
| **E4 · E5** | Restore to a new VM ID · overwrite the original | `alloc_image` and `free_image` back to back |

**Then audit both sides.** This is the part that catches what an operation
reported as successful:

```bash
# On the node — every map and every tracking entry must match a live volume
multipath -ll | grep -cE '^[0-9a-f]{20,}'
grep -v '^#' /var/lib/jt-pve-storage-synology/*.wwids
pve-syno-reap --all                 # dry run; must report nothing left behind

# On the NAS — every LUN and every target mapping must match a VM configuration
bin/pve-syno-api-probe --host <nas> --user <account>
```

A LUN on the NAS that no configuration references, or a target mapping pointing
at a uuid that no longer exists, is a leak that succeeded silently. That check is
how `flush_map` was found to have never removed a map.

### F — cleanup, which must never take a disk away from a running guest

CLI only: none of this is reachable from the web interface. What the web interface
verifies is the consequence — after any of it, a guest on that storage still starts.

| | Operation | Expected |
|---|---|---|
| **F1** | With a guest **running** on the storage, `pve-syno-reap --all --remove` | The guest keeps running, its map survives, and the tool reports nothing left behind. A device in use is refused, and so is one whose state cannot be established |
| **F2** | Stop that guest | Its multipath map and its tracking entry both disappear |
| **F3** | A map for a LUN that still exists but is unused on this node — the case an older version could leave behind | `dmsetup info -o open` is **0** and `lsof` shows no holder, the named `multipath -f <wwid>` removes it, and the guest still starts afterwards with the map rebuilt |
| **F5** | A tracking entry naming **another vendor's** WWID — the worst case, since the reaper only reads its own tracking file and one could only get there by a hand edit or a future bug | Refused, and **nothing is run at all**: measured against a live NETAPP map, which afterwards still had two paths active and `queue_if_no_path` still set. The vendor comes from `/sys/block/<sd>/device/vendor`, the kernel's own record, and an unreadable one is refused too |
| **F4** | `make check-multipath-flush` | `multipath -F` is never generated anywhere in the tree. The capital letter flushes every unused map on the node, other vendors' included |

F1 is the one that matters: it is the operation that could break a running guest,
so it is run **against a running guest on purpose**.


### G — containers, which do not take the virtual-machine path

PVE makes an ext4 filesystem on the device this storage hands it and mounts it, so a
container drives `path()`, `activate_volume`, `volume_size_info` and resize directly.
`pct` is one of the four commands that run under `perl -T`.

| | Operation | Expected |
|---|---|---|
| **G1** | `pct create` with the rootfs on this storage, then start it | ext4 is made on the LUN and `/` inside the container is the multipath device |
| **G2** | Snapshot while running, change a file, roll back | freeze and thaw appear in the task log, and the file's checksum returns |
| **G3** | `pct resize rootfs +2G` | the map grows, ext4 grows online, and the new size is visible inside |
| **G4** | Add a second mount point on this storage, then snapshot and roll back | both volumes go back together |
| **G5** | `vzdump --mode stop` and `--mode suspend`, then `pct restore` | both modes back up, and the restored container's checksum matches |
| **G6** | `vzdump --mode snapshot` | **Refused**, and the message says why. Then `pct delsnapshot <ctid> vzdump` — PVE's cleanup stops on the failed `umount`, so its own snapshot is left behind |
| **G7** | `pct template`, then a linked clone; and a full clone of a stopped container | both paths work; a running container cannot be full-cloned at all, which is PVE's rule |
| **G8** | Offline migration, and `--restart` migration of a running container | the source node is left clean |
| **G9** | Destroy every container, including the template and its linked clone | no disks left on the storage, and the audit above is clean on every node |

### DESTROY really does run inside a worker, measured rather than reasoned

The related dellemc project found that `PVE::RESTEnvironment::fork_worker` ends a worker
with `POSIX::_exit`, which skips END blocks, global destruction and even the flushing of
buffered output — so anything a plugin does "at exit" does not happen in the process that
runs `qm create`, `qm destroy` or any other task touching a volume. This plugin releases
its DSM session in `DESTROY`, so whether that is reached in a worker decides whether the
session is released at all.

Reading the code says it is: `_api` returns a new object per call and nothing keeps it,
so the client is freed when the plugin method returns. Reading is not measuring, so it
was measured. `DESTROY` was temporarily given a line naming its pid, whether
`PVE::RESTEnvironment->is_worker` is true, and `${^GLOBAL_PHASE}`; a resize was then
driven through the **HTTPS API** with an API token, which is a pvedaemon worker under
`perl -T` and is neither `qm` nor `pvesh`. The worker's own task log:

```
SYNO-DESTROY pid=3563453 worker=1 phase=RUN
SYNO-DESTROY pid=3563453 worker=1 phase=RUN
SYNO-DESTROY pid=3563453 worker=1 phase=RUN
TASK OK
```

Three API objects over the operation, each destroyed at **`phase=RUN`** — ordinary scope
exit, not global destruction — inside the worker, before it exited, and the disk really
did grow from 2G to 3G. So the session goes back while the process can still speak to the
NAS, and the `${^GLOBAL_PHASE} eq 'DESTRUCT'` guard in `DESTROY` never fires on this path:
it is belt and braces here, not the thing that saves it.

The file was restored from a copy afterwards and verified against the package with
`dpkg -V`.

### H — an operation killed part-way through

Asked for on the Proxmox VE forum: what happens when a snapshot, clone, resize or
migration is interrupted half-way. Driven against a DS925+ on the pc-pve cluster, with
each kill verified against the target process's own `ps` line before the signal was
sent.

| | Killed at | Result |
|---|---|---|
| **H1** | a snapshot, at 0.3 s, 0.8 s and 1.3 s | Either nothing on either side, or the snapshot present on **both** — in the configuration and on the storage server with its `taken_by`. Never one without the other. Re-using the name afterwards is refused as a duplicate, which is correct |
| **H2** | a resize, at 0.3 s, 0.8 s, 1.3 s and 2.0 s | Either nothing, or both sides at the new size. Never out of step. `qm rescan --vmid` is the reconciliation if it ever were |
| **H3** | a full clone, at 3 s | Leaves `<newid>.conf` carrying `lock: clone` and **no volume on the storage server**. `qm destroy` refuses with *VM is locked (clone)*; `qm unlock <newid>` then `qm destroy <newid>` clears it, verified step by step with nothing left on either side |
| **H4** | an offline migration, at 1.0 s | The configuration stays on the source node, the guest starts and runs there, and the target node has nothing |

Afterwards, on all three nodes: the only multipath map and tracking entry belonged to
the guest that was still running, and `pve-syno-reap --all` reported nothing left
behind on each. The storage server was back to 0 LUNs and 0 snapshots.

**The method was wrong twice before it was right, and that is the part worth keeping.**
`cmd & p=$!` inside a redirection gives the pid of the subshell bash forks, not of the
command it then exec's — so the first two passes killed a wrapper and the operation ran
to completion as an orphan. Worse, sampling the two sides two seconds after that fake
kill caught the operation still finishing, which produced a clean, repeatable, entirely
false result: ten runs "showing" that an interrupted resize leaves the storage server
one step larger than the VM configuration. It does not. The fix is `( exec cmd ) &`, and
then to confirm with `ps -o args= -p $!` that the pid really is the command before
signalling it.

---

## Reporting

If you run any of this on your own NAS, the results are worth more than
anything on this page — particularly a model or DSM version that is not the one
above, and particularly R-1. Model, DSM version, volume filesystem, and what
the NAS answered.

---

## Notes for the curious

None of this is needed to install or run the plugin. It is here because each item
cost something to establish, and a reader who hits one of them should be able to
find out why rather than guess.

### Why every node, and why a mixed-version cluster is confusing

A storage operation runs on the node that **owns the guest**, using *that node's*
copy of the plugin — not the one on the node serving the web interface. So a
cluster with mixed versions behaves differently depending on where a VM happens
to be, and the symptom is baffling: a fix you installed is simply absent for some
guests.

Seen for real: a snapshot taken on a node still running an older build carried the
old DSM description, while the node the browser was connected to had been
upgraded. The two `apt` runs were even distinguishable by their
*Reading database … N files* counts.

A node **without** the plugin is worse than a node with an old one, because it
fails silently: `pvesm add` writes to the cluster configuration, so one node is
enough to create the storage — but `pveproxy` loads its plugin list at startup,
and a node that does not know the `synologysan` type **omits the storage from the
list** rather than reporting an error. The storage exists and works on the nodes
that do have it. That reads exactly like `pvesm add` having failed, and it did not.

### Why no service restart is needed

The package installs into `/usr/share/perl5/PVE`, which `pve-manager` watches with
an `interest-noawait` trigger — the *Processing triggers for pve-manager* line in
the output. Its postinst runs `reload-or-try-restart` on `pvedaemon`, `pvestatd`,
`pveproxy`, `spiceproxy` and `pvescheduler`.

A reload is enough because `pvedaemon`'s `ExecReload` is `pvedaemon restart`, which
`exec(2)`s the daemon — replacing the running program while keeping the PID:

```
pvedaemon[1333139]: received signal HUP
pvedaemon[1333139]: server shutdown (restart)
systemd[1]: Reloaded pvedaemon.service - PVE API Daemon.
pvedaemon[1333139]: restarting server
pvedaemon[1333139]: starting 3 worker(s)
```

Same PID throughout, so this holds for an **upgrade** as much as a first install:
the master re-execs and forks fresh workers that read the new modules from disk.
Workers already serving a request finish on the old code — about five seconds in
the run above — so an operation started during the upgrade may complete on the
version you just replaced. If something in your environment blocks
`deb-systemd-invoke`, `systemctl restart pvedaemon pveproxy pvestatd` is the
fallback.

### If a `dpkg -i` already failed here

`open-iscsi` and `multipath-tools` are the two packages a Proxmox VE node can
genuinely be missing — nothing in PVE pulls them in, and installing
`multipath-tools` is the step the maintenance window is really about. The four
Perl modules the package also needs are dependencies of 86 to 151 PVE packages
each, so they are already there.

That is also why the install line is `apt install ./…` and not `dpkg -i`: `dpkg`
does not resolve dependencies, so on a node without `multipath-tools` it unpacks
the package and then fails with *dependency problems — leaving unconfigured*. The
leading `./` is required, or apt reads the argument as a package name.

An earlier version of the documentation said `dpkg -i`. That leaves the package
unpacked but *unconfigured*, and apt then refuses to solve anything else — you get
`Unmet dependencies` naming `kpartx` and `sg3-utils-udev` as "not going to be
installed", which looks like a repository problem and is not. Clear it first:

```bash
dpkg --remove jt-pve-storage-synology
```

then run the install block. If the prerequisites still will not resolve after
that, it really is the repositories — check `apt policy kpartx sg3-utils-udev`:
`kpartx` comes from Debian `trixie/main` and `sg3-utils-udev` from the Proxmox VE
repository.

`cd /tmp` is not cosmetic either: apt's `_apt` user cannot read `/root`, so a
download there makes apt fall back to running unsandboxed as root and print
*Download is performed unsandboxed as root*. Harmless, but noise on a document
meant to be copied verbatim.

### How the rollback method was found

Neither reference implementation has a snapshot rollback: Kubernetes and Cinder
both restore by cloning a snapshot into a **new** volume, so neither needed one,
and Synology documents none of it. The method was found by asking a DSM about
**nine candidate names**, one of which answered — `restore_snapshot`, taking
`src_lun_uuid` and `snapshot_uuid`.

Finding the name was not enough to enable it, because three things had to be true
and none was knowable in advance:

| | |
|---|---|
| The LUN's uuid must not change | **It does not.** So the SCSI serial and the WWID survive |
| Snapshots newer than the restored one must survive | **They do.** Restoring to the oldest of three left all three in place |
| It must be observable afterwards | `restored_time` records the epoch second of the restore |

The second is the reason the related projects **refuse** a rollback past newer
snapshots: on those arrays the newer ones are destroyed. Here nothing is
destroyed, so that restriction is not needed and a disk can be rolled back
repeatedly.

`--probe-methods` in the discovery tool exists to make this kind of question
answerable without guessing. It names a LUN and snapshot uuid the NAS has never
issued, so a method that exists can only refuse — and the refusal code proves it
is there. DSM answers **103** for a method it does not have.

### Why cloning from a snapshot needs the command line

The web interface will not let you, and the error is
`Full clone feature is not supported for a snapshot of ...`.

The GUI hardcodes **full clone** for anything that is not a template —
`isTemplate ? 'clone' : 'copy'` in `pvemanagerlib.js` — and a *full* clone means
Proxmox VE reads the source itself with `qemu-img convert`, addressing the disk
**at the snapshot**. A Synology LUN has no device at a snapshot, so the plugin
declares that unsupported and PVE refuses before it starts. Declaring it supported
is worse: PVE begins the operation and fails partway, with a message about a path
rather than about what was asked.

The **linked** clone does work from a snapshot, and `--full 0` is required —
omitting `--full` is not the same thing, because PVE defaults it to *true* for
anything that is not a template:

```bash
qm clone 146 149 --name from-snapshot --snapname mysnapshot --full 0
```

On this storage server "linked" understates it: DSM's `clone_from_snapshot` makes a
**reflink**, so the new LUN is independent — deleting the source snapshot
afterwards does not affect it — while costing no space when it is made. Measured:
a template's LUN was deleted while a linked clone of it was **running**, and the
clone kept running.

---

## What the protocol turned out to be

Synology publishes no specification for the SAN Manager Web API, so every line
below is something this project had to establish and then keep. They are here
rather than on the documentation site because none of them is needed to install
or run the plugin — but each one changed a design decision, and a reader who
wonders *why* the code does something odd should be able to find the answer.

### Findings that changed the design

| Finding | Consequence |
|---|---|
| A session must be carried as a Cookie: id=<sid> header, and DSM never sets that cookie itself | The client must construct it from the login's answer. A form parameter alone fails with 119 |
| Anti-CSRF protection makes a missing token answer 105, insufficient permission | A code that reads exactly like a privilege problem and is not one |
| Auto Block: 3 attempts in 5 minutes blocks that IP for a day | A wrong password would lock a node out for 24 hours in about 30 seconds of normal polling. So a rejected credential stops on the first failure |
| can_snapshot and emulate_tpu are both 0 by default | A LUN created without asking for them cannot be snapshotted and never gives freed space back |
| vpd_unit_sn is the LUN's uuid, and the WWID derives from it deterministically | A node can identify its device by the kernel's own view instead of the path it was found on. Both reference clients use only by-path |
| A create that reports failure can create the LUN anyway (a 255-character name, error 18990068) | So a failed create is never believed: the name is looked up afterwards and what is found is adopted or deleted. Otherwise every such failure leaks a LUN PVE has no record of |
| mapping_index is reused —a freed index goes to the next LUN mapped | A stale device path would resolve to a different disk. Both public clients identify devices by path alone; on this storage server that is not safe, which is what makes the WWID derivation load-bearing |
| The CSI driver's twelve-type LUN filter hid a LUN —a Virtual Machine Manager virtual disk | Its capacity still comes out of the same volume. So this project lists unfiltered and matches locally: a filter verified to be incomplete is worse than no filter |
| max_sessions defaults to 1 | A target left at the default admits exactly one node, so no cluster can share it and no map can be multipathed |

### A rule the kernel source would get wrong

A Synology LUN's WWID is built from its uuid:

```
WWID = "3" + "6001405" + (uuid with "-" replaced by "d", first 25 characters)
```

`6001405` is Linux-IO's IEEE company identifier, so the target is LIO-based —
**which is exactly the trap.** Upstream LIO converts the serial with
`hex_to_bin()`, which *skips* every non-hexadecimal character; a reader following
the kernel source would therefore expect the hyphens to be dropped. On DSM they
are **replaced with `d`**, not dropped, and that was established by comparing two
LUNs against the kernel's own `scsi_id` output rather than by reading the source.

The last 11 characters of the uuid are discarded, so the WWID cannot be inverted
back to a uuid. The computed value is for cross-checking; the final decision
always rests on what the kernel itself reports for the device.
