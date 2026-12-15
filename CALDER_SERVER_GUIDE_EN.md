# Calder Server User Guide

This document summarizes what the Calder cluster is, how it differs from AIRE, how to connect, where to keep data, how to use Slurm on its partitions, and how to move existing AIRE work across. It is the Calder companion to `AIRE_SERVER_GUIDE_EN.md` and is intended as a handover guide for future users.

Calder opened to researchers on Monday 2026-10-12. Everything marked as observed below comes from read-only checks made from a login node on that day (Europe/London), unless it is dated 2026-11-11 or 2026-12-05. The 2026-11-11 observations come from the same kind of checks (scheduler configuration, partitions, QoS limits, the module list and the login message), made after Calder's partitions were renamed that day. The 2026-12-05 observations come from a third read-only check (`scontrol`, `sacctmgr`, `sprio`, `sshare`, `sinfo`, `squeue`); every configuration value from it was read again on 2026-12-15 and had not changed. No compute nodes were requested and no jobs were submitted. The official documentation links were checked on 2026-10-12; the jobs, node types, FAQ, welcome and logging-on pages were re-read on 2026-11-11 and had not caught up with the rename. Between 2026-11-11 and 2026-12-05 the cluster changed again: the partition names are the `calder-*`/`aire-*` ones again and the default partition is `calder-cpu-turin` again (section 7); priority now uses fair share, age, job size and QoS; the QoS caps are enforced and are now 16 GPUs and 256 cores per user; memory is a consumed resource; and backfill parameters are set (sections 7.1, 7.3 and 7.4). Service configuration, software, limits and documentation were still being updated at launch and have changed twice since, so re-check the current state with the read-only commands in this guide before relying on any number.

In this document, `<username>`, `<PROJECT_DIR>`, `<JOBID>`, `<project-id>` and `<project_name>` are placeholders. Replace them with your university username, the actual project path, a Slurm job id, your directory's Lustre project id, or a project name.

## 1. Overview

Calder is a new shared Slurm-managed HPC cluster at the University of Leeds. It runs alongside AIRE rather than replacing it: it has its own login nodes, its own Slurm controller (observed Slurm 24.11.5; AIRE runs 24.05.3), its own scratch and flash filesystems, and its own software tree. Jobs submitted on AIRE do not appear in Calder's `squeue`, and vice versa. Only the university account and the home directory are shared with AIRE. Observed on 2026-11-11 and again on 2026-12-05, Calder's controller reports the cluster name `aire` and also lists nine drained AIRE-generation nodes; it is still a separate scheduler from AIRE's, with its own fair-share accounting (section 7.3).

According to the launch announcement, Calder was procured through an academically led process won by MTI, uses Dell hardware, and is supported by Cambridge Research Computing. Questions and problems still go to Leeds Research Computing, not to the vendors.

As on AIRE, login nodes are for preparation only. Training, evaluation, parallel CPU work and GPU jobs must be submitted through Slurm, normally with `sbatch`. A submitted batch job keeps running after you disconnect.

When to choose which cluster:

- Calder suits workloads that need large GPU memory (141 GB per H200), many GPUs per node, or multi-node CPU simulation over InfiniBand.
- AIRE may remain the better fit for serial or lightly threaded work (Calder's standard CPU partition, `calder-cpu-turin`, allocates at least 8 cores), for jobs that need a dedicated high-memory node (Calder has none), and for projects with a mature, working AIRE environment.
- Decide with a representative job: compare correctness, runtime and resource use, not headline specifications.

Official sources: [launch announcement](https://arc.leeds.ac.uk/knowledge-centre/calder-opens-to-researchers-at-the-university-of-leeds/), [documentation home](https://arcdocs.leeds.ac.uk/calder/welcome.html), [system overview](https://arcdocs.leeds.ac.uk/calder/system/start.html), [architecture](https://arcdocs.leeds.ac.uk/calder/system/hpc_architecture.html).

## 2. Hardware Compared with AIRE

Published specifications (official GB/TB units; Linux and Slurm on the cluster report binary units, so do not compare prefixes alone):

| Item | AIRE | Calder |
| --- | --- | --- |
| Total CPU-node cores | 9,072 | 12,288 (96 standard nodes, official) |
| Standard CPU nodes | 52 × 168 cores | 96 × 128 cores official; Slurm lists 95 in `calder-cpu-turin` (observed 2026-11-11 and 2026-12-05) |
| Standard node CPUs | 2 × AMD EPYC 9634 | 2 × AMD EPYC 9555 (Turin) |
| Standard node memory | 768 GB | 768 GB |
| Dedicated high-memory nodes | 2, about 2.3 TB each | none |
| GPU nodes | 28 × 3 GPUs | 7 × 8 GPUs official; Slurm listed 6 on 2026-11-11 and lists 7 in `calder-gpu-hopper` on 2026-12-05, one of them drained and one held by a reservation |
| GPUs | 84 × NVIDIA L40S | 56 × NVIDIA H200 NVL official; 48 in Slurm on 2026-11-11; 56 on 2026-12-05, of which 40 were open to ordinary users that day |
| Memory per GPU | 48 GB GDDR6 | 141 GB HBM3e (4.8 TB/s per the FAQ) |
| GPU node CPUs | EPYC 9254, 24 cores | 2 × EPYC 9555, 128 cores |
| GPU node memory | 256 GB | 1.5 TB |
| GPU node local disk | 2 × 480 GB M.2 | 6.4 TB E3.S Gen5 SED |
| Interconnect | Omni-Path | NDR InfiniBand, 400 Gb/s |
| GPU links within a node | PCIe | NVLink 4-way bridges |
| Lustre scratch (nominal) | 3.7 PB | about 6.3 PB |
| Lustre NVMe flash (nominal) | 139 TB | about 246 TB |

Notes:

- The CPU totals exclude CPUs in GPU nodes.
- An H200 has about 2.94 times the memory of an L40S. That is not a speed ratio: real speed depends on the model, precision, kernels, data loading, storage and communication.
- 141 GB is per-GPU memory; 1.5 TB is the GPU node's system memory. GPU memory across cards is not one pool that any program can use.
- "NVLink 4-way bridges" does not mean all eight GPUs in a node are fully interconnected. Multi-GPU topology and performance were not measured.
- The published counts describe the machine; Slurm does not always list the same number (on 2026-12-05 the GPU node count matched again and the CPU partition was still one node short), and a listed node may be drained or reserved (section 7). Calder's scheduler also lists eight AIRE-generation Genoa CPU nodes (`aire-cpu-genoa`) and one AIRE-generation node with three L40 GPUs (`aire-gpu-lovelace`), all drained on 2026-11-11 (when the partitions were called `cpu_genoa` and `gpu_lovelace`), on 2026-12-05 and on 2026-12-15. They are not part of Calder's published hardware and are not counted in this table.

Sources: [node types](https://arcdocs.leeds.ac.uk/calder/system/node_types.html), [comparison FAQ](https://arcdocs.leeds.ac.uk/calder/getting_started/faq.html).

## 3. Accounts

- An existing AIRE HPC account already covers Calder; there is no separate Calder account to request. The username, password and Duo setup are the same as on AIRE.
- Your home directory is the same on both clusters (see section 6). Scratch data is not shared or migrated automatically.
- Academic staff, postdocs and postgraduate researchers can request an account; undergraduate and taught-masters students need supervisor support. Use the [HPC account form](https://it.leeds.ac.uk/it?id=sc_cat_item&sys_id=4c002dd70f235f00a82247ece1050ebc).
- Accounts are personal and tied to your university identity. Never share an account or password.
- Access for external collaborators and after leaving the university was not documented at launch; ask Research Computing.

Sources: [requesting an account](https://arcdocs.leeds.ac.uk/calder/getting_started/request_account.html), [FAQ](https://arcdocs.leeds.ac.uk/calder/getting_started/faq.html).

## 4. Connecting

### 4.1 Hosts and Routes

```text
Login host:   calder.leeds.ac.uk   (DNS round-robin over several login nodes)
Login nodes:  calder-login-*
Jump host:    rash.leeds.ac.uk     (the same SSH gateway used for AIRE)
Account:      your university username and password, plus Duo MFA
```

**Login-node maintenance.** Login nodes are rebooted for announced maintenance, and every session on the node ends when it starts. Anything long-lived there goes with it, such as a tmux session or an SSH ControlMaster (section 4.2; Leeds HPC Monitor keeps one too, section 18). The notice is in the login message, so read it when you log in. `calder.leeds.ac.uk` can land on any login node, and `hostname` shows which one you reached. An example, now past: the notice seen on 2026-11-11 said calder-login-1 and calder-login-2 would be rebooted on Tuesday 17 November 2026 in a 15:00–17:00 window (it said BST, although UK clocks are on GMT in November) and asked users to move to calder-login-3 or calder-login-4.

There are two routes:

- **Direct:** connect straight to `calder.leeds.ac.uk`. One Duo approval.
- **Via rash:** tunnel through `rash.leeds.ac.uk`. A fresh connection needs two Duo approvals, one for rash and one for Calder; an already-open rash session reduces this.

Which route applies depends on your network, and the official pages disagree:

- The IT article [How to Connect to HPC](https://it.leeds.ac.uk/it?id=kb_article_view&sysparm_article=KB0019686) (university login required) says to connect directly from the wired campus network, and to use rash, with the VPN switched off, from off campus and from eduroam.
- The public [Logging on](https://arcdocs.leeds.ac.uk/calder/getting_started/logging_on.html) page says off-campus users can use either the VPN or the SSH gateway, and counts eduroam and the St James's NHS network as off campus.
- Observed on 2026-10-12: a direct login from a Mac connected to the University VPN succeeded. That shows the route worked from that machine on that day, not that every VPN setup will work.

Prefer the current IT article. If a different route already works for you, keep it.

Authentication is password plus keyboard-interactive (Duo). The official documentation states that user SSH public keys are not supported on Calder, so do not set up `authorized_keys`-based login.

### 4.2 SSH Configuration

`config/aire_ssh_config.example` contains Host blocks for both clusters (`aire`, `aire-jump`, `calder`, `calder-jump`) and for the `rash` jump host. Copy the ones you need into `~/.ssh/config`, and never commit a copy that contains your real username. Create the control-socket directory first if it does not exist:

```bash
mkdir -m 700 ~/.ssh/ctl
```

Direct route (wired campus network, or a VPN route that works for you):

```sshconfig
Host calder
    HostName calder.leeds.ac.uk
    User <username>
    PubkeyAuthentication no
    PreferredAuthentications password,keyboard-interactive
    KbdInteractiveAuthentication yes
    PasswordAuthentication yes
    NumberOfPasswordPrompts 1
    ControlMaster auto
    ControlPersist 24h
    ControlPath ~/.ssh/ctl/calder-%C
    ServerAliveInterval 30
    ServerAliveCountMax 10
    ConnectTimeout 20
```

The jump route (off campus, eduroam) needs a `Host rash` block. Reuse the one from the AIRE setup if you already have it; otherwise add:

```sshconfig
Host rash
    HostName rash.leeds.ac.uk
    User <username>
    PubkeyAuthentication no
    PreferredAuthentications password,keyboard-interactive
    KbdInteractiveAuthentication yes
    PasswordAuthentication yes
    NumberOfPasswordPrompts 1
    ControlMaster auto
    ControlPersist 24h
    ControlPath ~/.ssh/ctl/rash-%C
    ServerAliveInterval 30
    ServerAliveCountMax 10
    ConnectTimeout 20
```

```sshconfig
Host calder-jump
    HostName calder.leeds.ac.uk
    User <username>
    ProxyJump rash
    PubkeyAuthentication no
    PreferredAuthentications password,keyboard-interactive
    KbdInteractiveAuthentication yes
    PasswordAuthentication yes
    NumberOfPasswordPrompts 1
    ControlMaster auto
    ControlPersist 24h
    ControlPath ~/.ssh/ctl/calder-jump-%C
    ServerAliveInterval 30
    ServerAliveCountMax 10
    ConnectTimeout 20
```

Notes:

- Always use the name `calder.leeds.ac.uk`; do not pin a login-node IP address in your configuration.
- `NumberOfPasswordPrompts 1` is deliberate: a mistyped password fails at once instead of being resent, which could otherwise push the account towards a lockout.
- `ControlMaster auto` with `ControlPersist 24h` lets later `ssh`, `scp` and `rsync` commands reuse an authenticated connection without another Duo approval.
- `ProxyJump rash` makes the jump leg use the `Host rash` block (including `NumberOfPasswordPrompts 1` and its control socket), so an open rash connection is reused. If `aire-jump` also uses `ProxyJump rash`, both clusters share one rash login. The example file writes `ProxyJump %r@rash.leeds.ac.uk` instead: that also works, but the name `rash.leeds.ac.uk` does not match `Host rash`, so those settings do not apply and each new master opens its own rash hop.
- The distinct `ControlPath` prefixes plus `%C` (a hash of local host, remote host, port and user) keep the `calder`, `calder-jump`, `rash`, `aire` and `aire-jump` sockets separate.
- OpenSSH uses the first value it finds for most options, so specific `Host` blocks must come before any `Host *` block that would otherwise override them. Check with `ssh -G calder` and `ssh -G calder-jump`.

### 4.3 First Login

```bash
ssh calder
ssh calder 'hostname; whoami; pwd; date'
```

Off campus, test the jump host first, then Calder through it:

```bash
ssh rash 'hostname'
ssh calder-jump 'hostname'
```

Approve the Duo prompt on your phone. On the first connection SSH asks you to confirm Calder's host key. This repository does not ship fingerprints (a recorded value can go stale when servers are replaced): verify the key against an official University of Leeds source, or with a first connection made from a trusted network. Calder is a different host from AIRE, so it gets its own `known_hosts` entry; there is no reason to remove AIRE's entries. Show the fingerprint you have recorded with:

```bash
ssh-keygen -l -F calder.leeds.ac.uk
```

If SSH later reports a mismatch or `REMOTE HOST IDENTIFICATION HAS CHANGED`, check the university's announcements or ask Research Computing before accepting it. Never disable host-key checking or wipe `known_hosts` to get past the warning; once a change is confirmed, remove only that host's entry (`ssh-keygen -R calder.leeds.ac.uk`).

Confirm you reached Calder:

```bash
hostname     # expect calder-login-*
id -un       # expect <username>
pwd          # expect /users/<username>
```

A TCP connection or an SSH banner is not a successful login; only a shell prompt on `calder-login-*` is.

Once a ControlMaster connection is open, further `ssh`, `scp` and `rsync` commands to the same alias reuse it without another Duo prompt. Commands run with `-o BatchMode=yes` cannot answer password or Duo prompts, so a `Permission denied` from them only means no reusable session exists, not that the password is wrong.

### 4.4 "Not allowed at this time" and Connections Closed Before Authentication

Observed on 2026-10-12: `calder.leeds.ac.uk` resolved to four IPv4 login addresses. One of them first closed the connection before authentication, later printed `Not allowed at this time`, and recovered later the same day; another address accepted the login normally. Recent OpenSSH servers (9.8 and later) send `Not allowed at this time` when they drop a new connection under their connection limits (`MaxStartups`, per-source penalties).

Messages such as these mean the server refused the connection before checking your password:

```text
Not allowed at this time
kex_exchange_identification: Connection closed by remote host
kex_exchange_identification: read: Connection reset by peer
Connection closed by <address> port 22
```

They do not mean the password is wrong, and on their own they do not prove that Calder is closed. What to do:

1. Wait a minute and connect again. Avoid tight retry loops, because the server's rate limiting can keep refusing a source that keeps reconnecting.
2. If it persists, run one bounded verbose attempt and note which stage fails (DNS, TCP, banner, authentication or shell):

   ```bash
   ssh -v -o ConnectTimeout=8 -o ConnectionAttempts=1 calder
   ```

3. To tell whether one particular login node is the problem, list the addresses DNS currently returns (`getent ahostsv4 calder.leeds.ac.uk` on Linux, `dscacheutil -q host -a name calder.leeds.ac.uk` on macOS) and try one of them while still verifying Calder's host key:

   ```bash
   ssh -o HostName=<login-node-ip> \
       -o HostKeyAlias=calder.leeds.ac.uk \
       -o StrictHostKeyChecking=yes \
       -o ConnectTimeout=8 -o ConnectionAttempts=1 \
       calder
   ```

   This stops if the key does not match, or if you have never accepted Calder's key under its name. Use it for diagnosis only; keep the hostname in your configuration.

4. If the problem continues, report the time, route, network and raw error to Research Computing (see section 17).

## 5. Login Node Rules

Login nodes are for lightweight work:

- Editing scripts
- Inspecting logs
- Submitting Slurm jobs
- Checking queue status
- Small file operations and transfers
- Very short test commands

Do not use login nodes for:

- Training jobs
- Long Python evaluation scripts
- Large data preprocessing
- Multi-process CPU workloads
- GPU workloads
- Large parallel builds (cap compile parallelism, for example with `MAX_JOBS`, when building extensions)

Administrators may kill processes that disrupt the system or other users, and serious misuse can lead to suspended access. Login nodes are also rebooted for announced maintenance, which ends anything still running on them, including tmux sessions (section 4.1 has an example from November 2026). Keep sustained work in Slurm jobs.

Observed login node on 2026-10-12 (a shared machine, not resources allocated to you):

```text
OS:       Rocky Linux 9.8 (Blue Onyx), x86_64
CPU:      2 × AMD EPYC 9335 (32 cores each, 64 cores visible)
Memory:   about 754 GiB visible
Shell:    /bin/bash (Bash 5.1.8)
Python:   /usr/bin/python3, Python 3.9.25
```

## 6. Filesystems, Quotas and Data Lifecycle

### 6.1 Paths

Observed on 2026-10-12 for a regular account:

```text
/users/<username>                   Home, the SAME directory as on AIRE
/scratch-calder/users/<username>    Lustre scratch
/flash-calder/users/<username>      Lustre NVMe flash (personal directory)
```

Note the `users/` level. Some official pages show `/scratch-calder/<username>` or still show AIRE paths; check what actually exists for you:

```bash
ls -ld "$HOME" /scratch-calder/users/"$USER" /flash-calder/users/"$USER"
```

`$SCRATCH` was unset on the login nodes, including after loading `calder/cpu` or `calder/hopper`; on 2026-11-11 `$SCRATCH` and `$FLASH` were still unset there. The official [storage options](https://arcdocs.leeds.ac.uk/calder/usage/file_management/storage_options.html) page says `$SCRATCH` and `$TMP_SHARED` are set inside jobs. Do not build paths from `$SCRATCH` on a login node; write the real path.

Because Home is shared, anything you change there (dotfiles, conda environments, caches, permissions) affects AIRE and Calder at the same time.

A useful project structure, as on AIRE:

```text
/scratch-calder/users/<username>/<project_name>     # = <PROJECT_DIR>
├── configs
├── data
├── jobs
├── logs
├── checkpoints
├── runs
├── src
└── tools
```

### 6.2 What Each Area Is For

| Area | Use for | Backup and cleanup |
| --- | --- | --- |
| Home (`/users/<username>`) | Scripts, configuration, environment files, conda environments, small files | Backed up per the official docs (frequency and retention not documented at launch) |
| Scratch (`/scratch-calder/users/<username>`) | Active datasets, training outputs, checkpoints, analysis results | Not backed up; not wiped at job end, but subject to quota and cleanup policy |
| Job shared flash (`$TMP_SHARED`) | I/O-heavy temporary data shared by a job's nodes | Cleared at the end of the job (per docs) |
| Node-local temporary space | Single-node temporary data and caches | Not shared between nodes; cleared at the end of the job (per docs) |
| Personal flash (`/flash-calder/users/<username>`) | Fast working data | Exists and is writable; retention policy not confirmed — do not treat it as an archive |

The job-temporary lifecycle above is documented behaviour that had not been verified in a Calder job at launch. Print the variables inside a job before relying on them, and never invent a path if one is undefined. Save checkpoints as the job runs; a single copy step at the end of a job may never run if the job times out or crashes. Archive final results to appropriate research storage. Sources: [storage overview](https://arcdocs.leeds.ac.uk/calder/system/storage_filesystem.html), [jobs](https://arcdocs.leeds.ac.uk/calder/usage/jobs.html).

### 6.3 Quotas

Home is one NFS export with a 65 GiB quota, shared with AIRE (the same quota appears from both clusters):

```bash
quota -s
```

Calder scratch and flash use Lustre **project** quotas keyed by the project id attached to your directory, not per-user quotas. Look up the id first, then query it:

```bash
lfs project -d /scratch-calder/users/"$USER"        # first column is <project-id>
lfs quota -h -p <project-id> /scratch-calder
lfs project -d /flash-calder/users/"$USER"
lfs quota -h -p <project-id> /flash-calder
```

One line that does both lookups:

```bash
lfs quota -h -p "$(lfs project -d /scratch-calder/users/$USER | awk '{print $1}')" /scratch-calder
```

Notes:

- `lfs quota -u "$USER" /scratch-calder` can show zero limits on Calder; that does not mean there is no limit. The project quota is what applies. (AIRE's `/mnt/scratch` uses per-user quotas, so the AIRE command does not carry over.)
- The project id comes from your directory's own metadata. It is not the Slurm account name (`default`) and it differs between users, so never copy someone else's.
- Space and inodes (number of files and directories) are separate limits. Datasets of many small images, and conda environments, can exhaust inodes long before space.
- Official default per project: 1 TB on scratch and on flash, and 1.5 million inodes. Observed on 2026-10-12 for one account: a 1T soft / 1.1T hard space limit and a 1,000,000 inode hard limit on each. Plan against your own `lfs quota` output.
- Free space on the whole filesystem is not your remaining quota.
- Quota increases are temporary (up to six months, renewable). Explain the research purpose, filesystem, size and file count needed, end date, and archive/cleanup plan. Move or delete data above the default before the increase expires; do not count on a grace period. See the [quota policy](https://arcdocs.leeds.ac.uk/calder/usage/file_management/filesystem_quotas.html).

Check usage of a project directory:

```bash
du -sh <PROJECT_DIR>
find <PROJECT_DIR> | wc -l      # rough inode count
```

### 6.4 Sharing Data

Share through the appropriate group or ACLs (`ls -l`, `getfacl`), never with `chmod -R 777`. Group membership is managed by administrators. Remember that permission changes in Home apply on both clusters. See [data sharing](https://arcdocs.leeds.ac.uk/calder/usage/file_management/data_sharing.html).

## 7. Slurm Partitions

> **Warning (observed 2026-12-05, unchanged on 2026-12-15):** the default partition is `calder-cpu-turin` again. The trap of 2026-11-11, when the default was `cpu_genoa` with all eight nodes drained and a job without `--partition` waited indefinitely, no longer applies. Still name the partition in every script: the default has changed twice, and a job without `--partition` only reaches the default CPU partition, so a GPU job must name the GPU partition. Use `--partition=calder-cpu-turin` for CPU jobs and `--partition=calder-gpu-hopper` for H200 GPU jobs. Scripts written for the 2026-11-11 names (`cpu_turin`, `gpu_hopper`) now fail with an "invalid partition" error and must go back to the current names.

Partition information observed on 2026-12-05 (unchanged on 2026-12-15):

| Partition | Purpose | Nodes | CPUs per node | Memory per node | GPU | Max time |
| --- | --- | ---: | ---: | ---: | --- | --- |
| `calder-cpu-turin` | Standard CPU partition; the **default** | 95 | 128 | 733895M (about 717 GiB) | none | 2 days |
| `calder-gpu-hopper` | H200 GPU jobs, at most 2 nodes per job | 7 | 128 | 1469330M (about 1.4 TiB) | 8 H200 per node, 56 in all | 2 days |
| `aire-cpu-genoa` | AIRE-generation Genoa CPU nodes; all drained | 8 | 168 | 734374M (about 717 GiB) | none | 2 days |
| `aire-gpu-lovelace` | AIRE-generation L40 node; drained | 1 | 24 | 244016M (about 238 GiB) | 3 L40 | 2 days |

All four partitions have `MaxTime=2-00:00:00` (48 hours); work that needs longer must checkpoint and resume, or be split into smaller jobs. GPU jobs must name `calder-gpu-hopper` and request GPUs explicitly with `--gres=gpu:nvidia_h200:N` (unchanged by the renames; the L40 node takes `gpu:nvidia_l40:N`). `aire-cpu-genoa` (`node[056-063]`) and `aire-gpu-lovelace` (`gpu028`) hold AIRE-generation nodes that appear on Calder's scheduler. Every node in them was drained on 2026-11-11, 2026-12-05 and 2026-12-15, and one Genoa node is inside a maintenance reservation; while that lasts, jobs sent there do not start.

Node lists observed on 2026-12-05 (the same on 2026-12-15), compared with the published hardware (section 2):

- `calder-cpu-turin`: `calder-cpu[001-090,092-096]`, 95 nodes. 96 are published; `calder-cpu091` is still not listed. Node states move quickly: on 2026-12-15 about a third of these nodes were drained or draining, so check `sinfo` at the time.
- `calder-gpu-hopper`: `calder-h200-[01-07]`, 7 nodes, each with `Gres=gpu:nvidia_h200:8`, so 56 H200s in Slurm, as published. (On 2026-11-11 only `calder-h200-[01-03,05-07]` were listed: 6 nodes and 48 H200s, without `calder-h200-04`.) `calder-h200-04` was drained on both days, and one whole node is held by a reservation for particular users until 2026-12-31. A node inside such a reservation is closed to everyone else, so 5 nodes and 40 H200s were open to ordinary users on those days.

Node counts are configured totals, including nodes that are drained, reserved or busy. Memory figures are Slurm's registered values, not measured physical memory; on 2026-11-11 they were lower than on 2026-10-12, so size whole-node `--mem` requests from the current `sinfo` output, not from older notes.

Calder's partitions have been renamed twice. On 2026-11-11, between 12:30 and 15:45 UTC, the original names gave way to shorter ones. The original names were back by 2026-11-19 at the latest (job records carry the `calder-*` names from that date), and they are the names observed on 2026-12-05 and 2026-12-15. A script that uses a name the scheduler does not have fails with an "invalid partition" error; today that means scripts written for the 2026-11-11 names. The GPU examples on the official jobs page use `calder-gpu-hopper`, which is correct again. List the current names with `sinfo -s` (the default is marked `*`) and update the scripts:

| Current name (the original one: until 2026-11-11, and again since) | Name from 2026-11-11, gone by 2026-11-19 at the latest |
| --- | --- |
| `calder-cpu-turin` (the default) | `cpu_turin` |
| `calder-gpu-hopper` | `gpu_hopper` |
| `aire-cpu-genoa` | `cpu_genoa` (the default while those names lasted) |
| `aire-gpu-lovelace` | `gpu_lovelace` |

The AIRE partition names (`nodes`, `gpu`, `himem`, `teachingnodes`) do not exist on Calder.

### 7.1 Resource Rules

From the official [jobs page](https://arcdocs.leeds.ac.uk/calder/usage/jobs.html) (re-read 2026-11-11) and the partition and QoS settings observed on 2026-12-05 and unchanged on 2026-12-15 (section 7.3); none of it has been verified with test jobs:

- The standard CPU partition (`calder-cpu-turin`) allocates a minimum of 8 cores per job, even for a serial program.
- GPU limits: the `gpulimits` QoS on `calder-gpu-hopper` allows at most 16 GPUs and 256 CPU cores per user and per job, and the partition has `MaxNodes=2`. That matches the jobs page, which says at most 16 GPUs per job and per user at any one time, across at most 2 nodes. With `AccountingStorageEnforce=associations,qos` the QoS limits are now enforced. (On 2026-11-11 the QoS said 15 GPUs and 120 cores, the setting was `none` and the partition had no node limit.) The 256 cores count GPU-partition jobs only; `calder-cpu-turin` has its own partition QoS, `nodeslimits`, with at most 1024 cores and 5700G of memory per user and per job. Each task of a GPU job array counts towards the limit. `gpulimits` has no `DenyOnLimit` flag, so by Slurm's rules a job over the limit is not necessarily rejected at submission: it may be accepted and then stay pending.
- Defaults: a `calder-gpu-hopper` job that does not specify CPUs gets 16 cores per GPU (`DefCpuPerGPU=16`); one that does not specify memory gets 11479 MB per core (`DefMemPerCPU=11479`), so the 16 default cores bring about 179 GiB of system memory. (On 2026-11-11 the memory default was per GPU: `DefMemPerGPU=193333`, about 189 GiB.) 8 GPUs × 16 cores = 128 cores, exactly one node's cores and within the 256-core limit, and the default memory for 128 cores fits the 1469330M the node registers. What this guide said before, that 8 GPUs at the defaults exceed 120 cores and that a full node needs its own memory line, no longer applies.
- Memory is a consumed resource, so always state it: with `SelectTypeParameters=CR_CORE_MEMORY` (`CR_CORE` on 2026-11-11) the memory a job asks for is taken from the node like its cores and cannot be given to another job. Put `--mem`, `--mem-per-cpu` or `--mem-per-gpu` in every job, sized to what the job needs.
- Proportional share per GPU: a `calder-gpu-hopper` node has 128 cores, about 1,435 GiB of memory and 8 GPUs, so one GPU's share is 16 cores and about 179 GiB. Stay within it: a job that takes more leaves the node's other GPUs unusable (the cores or the memory run out first) and can itself start only where that much is free, while a job that asks for less fits on more nodes.
- The `gpulimits` QoS also requires at least one GPU per job, so do not send CPU-only work to `calder-gpu-hopper`.
- Always set `--time` explicitly: the jobs page says users must, and no partition sets a default (`DefaultTime=NONE` on 2026-11-11 and 2026-12-05). 48 hours is the maximum, but do not ask for all of it out of habit; section 7.4 says why.

### 7.2 Key Options

| Option | Meaning |
| --- | --- |
| `--partition=calder-cpu-turin` | Standard CPU partition (the default again, observed 2026-12-05; still always name it) |
| `--partition=calder-gpu-hopper` | H200 GPU partition |
| `--gres=gpu:nvidia_h200:N` | N H200s **per node**, not per job |
| `--nodes` | Number of nodes |
| `--ntasks` / `--ntasks-per-node` | Number of processes (MPI ranks) |
| `--cpus-per-task` | CPUs per process, for threads and data loaders |
| `--cpus-per-gpu` | CPUs per allocated GPU, replacing the partition default of 16; do not combine with `--cpus-per-task` |
| `--mem` | System memory per node (not GPU memory) |
| `--mem-per-cpu` | System memory per CPU; do not combine with `--mem` |
| `--mem-per-gpu` | System memory per allocated GPU; do not combine with `--mem` or `--mem-per-cpu` |
| `--time` | Wall-clock limit, at most `2-00:00:00` |
| `--output` / `--error` | Log paths; `%x` is the job name, `%j` the job id |
| `--array=1-100%10` | 100 array tasks, at most 10 running at once |

`#SBATCH` lines are read by Slurm, not by the shell: variables such as `$SCRATCH` or `$HOME` are not expanded there. Use absolute paths or Slurm patterns such as `%j`.

Requesting more CPUs or GPUs does not make a program parallel. OpenMP needs threads configured, MPI needs a proper launcher, and multi-GPU training needs the project's own distributed setup. Most MPI programs start with `srun`, but some application pages specify `mpirun`; follow the application's own documentation. See the [scheduler](https://arcdocs.leeds.ac.uk/calder/system/job_scheduler.html) page.

### 7.3 Scheduler Configuration (Observed)

Observed on 2026-12-05 with `scontrol show config` (unchanged on 2026-12-15); a note in brackets gives the 2026-11-11 value where it has changed since:

```text
ClusterName=aire           (still Calder's own controller; see below)
SLURM_VERSION=24.11.5
SchedulerType=sched/backfill
SchedulerParameters=bf_interval=60,bf_max_job_test=10000,bf_max_job_start=100,bf_window=2880,bf_continue
                           (was (null); a backfill pass every 60 s, planning 2880 min = 48 h ahead)
PriorityType=priority/multifactor
PriorityWeightAge=500      (was 0)
PriorityWeightFairShare=5000   (was 0)
PriorityWeightJobSize=10000    (was 0)
PriorityWeightQOS=10000    (was 0)
PriorityWeightPartition=0  (was 1000, the only weight then)
PriorityWeightAssoc=0
PriorityDecayHalfLife=7-00:00:00
PriorityMaxAge=28-00:00:00 (was 7-00:00:00)
PriorityFavorSmall=No      (not recorded on 2026-11-11)
PriorityFlags=             (empty, so fair share uses Fair Tree; not recorded on 2026-11-11)
SelectTypeParameters=CR_CORE_MEMORY   (was CR_CORE: memory is now consumed too)
AccountingStorageEnforce=associations,qos   (was none: the QoS caps are enforced now)
EnforcePartLimits=ANY
PreemptType=preempt/partition_prio    (cluster-wide value not recorded on 2026-11-11)
PreemptMode=GANG,SUSPEND   (nothing is preempted in practice; see below)
MaxArraySize=10001         (highest array index is 10000)
MaxJobCount=100000

Observed on 2026-11-11 and not re-read since:
SlurmctldHost[0]=infra1
ProctrackType=proctrack/cgroup
TaskPlugin=task/cgroup,task/affinity
PrologFlags=Alloc,Contain,X11
JobSubmitPlugins=lua       (may enforce extra rules; not inspected)
AccountingStorageTRES=...  (includes gres/gpu, gres/gpumem, gres/gpuutil)
```

On 2026-11-11 the scheduler and priority settings were still the same as on 2026-10-12. The priority weights, `PriorityMaxAge`, `SchedulerParameters`, `SelectTypeParameters` and `AccountingStorageEnforce` have all changed since. Job records suggest the priority switch came around 2026-11-24 or 25: jobs before that carry a flat priority of 1000. `PreemptType=preempt/partition_prio` with `PreemptMode=GANG,SUSPEND` would let a partition of a higher tier suspend jobs, but every partition has `PriorityTier=1` and `OverSubscribe=NO`, so nothing is preempted or time-sliced in practice.

Partition settings observed on 2026-12-05 with `scontrol show partition` (unchanged on 2026-12-15). Every partition has `MaxTime=2-00:00:00`, `DefaultTime=NONE`, `PriorityTier=1`, `OverSubscribe=NO`, `State=UP` and `DenyAccounts=teaching`. Beyond that:

- `calder-cpu-turin`: `Default=YES`, `QoS=nodeslimits`, `DefMemPerCPU=5700` (MB).
- `calder-gpu-hopper`: `QoS=gpulimits`, `MaxNodes=2`, `DefCpuPerGPU=16` and `DefMemPerCPU=11479` (MB; so 16 cores and about 179 GiB per GPU), `TRESBillingWeights=CPU=0.0,Mem=0.0,GRES/gpu=16.0`.
- `aire-gpu-lovelace`: `QoS=gpulimits`, `JobDefaults=DefCpuPerGPU=8,DefMemPerGPU=85619` (about 84 GiB per GPU).
- `aire-cpu-genoa`: `QoS=nodeslimits`, `DefMemPerCPU=4300` (MB).

What differed on 2026-11-11: the partitions were called `cpu_turin`, `gpu_hopper`, `gpu_lovelace` and `cpu_genoa`, and `cpu_genoa` had `Default=YES` (the partition itself was `UP`, so a job without `--partition` was accepted there and then could not start on its drained nodes). `cpu_turin` had no partition QoS (`QoS=N/A`), `AllowAccounts=ALL` and `JobDefaults=(null)`. `gpu_hopper` had `JobDefaults=DefCpuPerGPU=16,DefMemPerGPU=193333` (about 189 GiB per GPU). All four had `MaxNodes=UNLIMITED` and `PreemptMode=GANG,SUSPEND`. On 2026-11-11 every partition was built from a node set (`NodeSets=nodegroup_*`), with the node features `nodegroup_cpu_turin`, `nodegroup_gpu_hopper`, `nodegroup_cpu_genoa` and `nodegroup_gpu_lovelace`; this was not re-checked on 2026-12-05.

QoS limits observed on 2026-12-05 with `sacctmgr show qos` (unchanged on 2026-12-15):

- `gpulimits` (the partition QoS of `calder-gpu-hopper` and `aire-gpu-lovelace`): `MaxTRESPerUser` and `MaxTRES` (per job) both `cpu=256,gres/gpu=16`; `MinTRES` `gres/gpu=1`; no `DenyOnLimit` flag. On 2026-11-11 the limits were `cpu=120,gres/gpu=15`.
- `nodeslimits` (`calder-cpu-turin` and `aire-cpu-genoa`): `MaxTRESPerUser` and `MaxTRES` both `cpu=1024,mem=5700G`, with `DenyOnLimit`. On 2026-11-11 it was `cpu=1024,mem=4601G`.
- Every QoS on Calder has priority 0 (`normal`, `gpulimits`, `nodeslimits`, `himemlimits`, `teaching_qos`, `funded_qos`).
- `teaching_qos`: `cpu=8` per user and per job, `MaxWall` 08:00:00, `MaxJobsPerUser` 15, `MaxSubmitPerUser` 30 (observed 2026-11-11; the same on 2026-12-15).
- `normal`, `himemlimits`, `funded_qos`: no limits set (observed 2026-11-11; the same on 2026-12-15).

With `AccountingStorageEnforce=associations,qos`, Slurm now enforces these QoS limits on Calder (on 2026-11-11 the setting was `none` and enforcement was unclear; AIRE's controller has `associations,limits,qos`). A QoS without limits does not mean nothing limits your jobs: partition settings and the submit plugin still apply.

The official [job priority](https://arcdocs.leeds.ac.uk/calder/usage/job_priority.html) page describes fair-share scheduling. The observed fair-share weight was zero on 2026-10-12 and 2026-11-11 and is 5000 on 2026-12-05, so the configuration now agrees with the page (section 7.4). Treat the documentation as the intended policy and the configuration as a snapshot; neither is a guarantee of current behaviour, and `sprio` and `sshare` show the state of the moment.

Observed on 2026-11-11, Calder's controller reports `ClusterName=aire` (controller `infra1`), and `sacctmgr show assoc` lists cluster `aire`, account `default` and QoS `normal`; the association query already showed `aire` on 2026-10-12, and the cluster name was still `aire` on 2026-12-05. AIRE's own controller still reports `ClusterName=aire.lee.alces.network` (controller `infra01`, Slurm 24.05.3). They remain two separate schedulers: each needs its own SSH session, `sinfo` on one does not show the other, and each accounts fair-share usage on its own. The name and the AIRE-generation nodes in `aire-cpu-genoa` and `aire-gpu-lovelace` fit the announced "Aire 2.0" upgrade, but nothing official says so; treat that as an observation, not a fact. None of this means you are logged in to AIRE: `hostname` (`calder-login-*`) and the partition names confirm where you are.

### 7.4 How Priority Is Computed and What Fair Share Is Charged

Observed on 2026-12-05 (unchanged on 2026-12-15) with `scontrol show config`, `sprio` and `sshare`. AIRE has the same weights and method, but the two clusters account usage separately.

```text
priority = 500 × age + 5000 × fair share + 10000 × job size + 10000 × QoS
```

Each factor runs from 0 to 1. Every QoS on Calder has priority 0, so the QoS term gives 0 and three terms remain:

- **Age:** rises from 0 to 1 over 28 days, about 17.9 points a day. A held job, a dependent job and a job with a future begin time do not gain it.
- **Fair share (Fair Tree):** it goes by rank: your rank among all user associations divided by their number (about 1,400 on Calder on 2026-12-05, so one rank is worth about 3.5 points). Everyone with recent usage ranks below everyone without. Usage halves every 7 days.
- **Job size:** (nodes ÷ total nodes + cores ÷ total cores) ÷ 2. A one-node job gets about 43 to 67 points, and extra cores add fractions of a point.

Fair share is charged for allocated billing × time actually run, not for the time limit asked for. `calder-gpu-hopper` charges 16 per GPU and nothing for cores or memory (`TRESBillingWeights=CPU=0.0,Mem=0.0,GRES/gpu=16.0`); the other partitions charge by cores. So one H200-hour costs as much fair share as 16 core-hours on `calder-cpu-turin`, and a large amount of CPU work on Calder lowers the rank of your own GPU jobs there. (Usage recomputed from job records came within 6 % of what `sshare` reports.)

Backfill reserves whole nodes for every job it plans, so a job further back can start now on a node only if it ends before that node's first reservation begins. A job that asks for the full 48 hours cannot be fitted in that way, and a job whose start lies beyond the 48-hour planning window gets no planned start (`squeue --start` shows N/A). How to choose a time limit from this, use `--time-min`, and change a pending job without losing its age is in [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md).

One thing that does not add up, seen on 2026-12-05 and 2026-12-15: `sprio -w` on the login node prints only a partition weight of 1000, while `scontrol show config` and the per-job `sprio` output show the age, fair-share and job-size factors. Trust `scontrol show config` and the per-job output.

Read-only commands to check all this yourself:

```bash
scontrol show config | grep -E "^(Priority|Scheduler)"    # priority weights and backfill parameters
scontrol show partition calder-gpu-hopper                 # limits, defaults, billing weights
sacctmgr show qos format=name,priority,maxtrespu,maxtres,mintres,flags    # each QoS's priority and caps
sprio -l -u $USER                                         # what each of your pending jobs' priority is made of
sshare -l -U                                              # your fair-share factor and decayed usage
```

## 8. Environment Modules and Python

Calder uses Lmod with a hierarchical module tree, unlike AIRE's flat Environment Modules setup. Observed on 2026-10-12:

```text
Module system:       Lmod 8.7.64
Module root:         /uol/apps/calder/modules
Top-level modules:   calder/cpu, calder/hopper
Miniforge:           miniforge3/26.1.1-3 (under both calder/cpu and calder/hopper)
                     conda 26.1.1, mamba 2.5.0, bundled Python 3.13.12
CUDA:                cuda/13.3.0 (under calder/hopper); cuDNN and NCCL also listed
Containers:          /usr/bin/apptainer, Apptainer 1.5.3 (no module needed)
PyTorch:             no module named pytorch; install it in a conda environment
System Python:       /usr/bin/python3, Python 3.9.25
```

Load a software layer first (`calder/cpu` for CPU work, `calder/hopper` for the GPU partition); Calder's compilers, MPI libraries and applications become visible only after that. Before a layer is loaded, `module avail` lists only the two layers themselves and the OpenHPC base modules (EasyBuild, `gnu12`, hwloc, libfabric, papi, pmix, prun, ucx; observed 2026-11-11). `module avail` shows only what is loadable now; `module spider <name>` searches the whole tree and shows the load order:

```bash
module load calder/hopper
module avail
module spider miniforge3
module spider cuda
```

Loading `calder/hopper` does not give you a GPU; only a job on `calder-gpu-hopper` does.

In non-interactive SSH sessions, `module` may be undefined (`module: command not found`). That does not mean Lmod is missing; initialise it for that shell only:

```bash
source /etc/profile.d/lmod.sh
export MODULEPATH=/uol/apps/calder/modules
```

Python and conda recommendations:

- Use Miniforge rather than Anaconda (university policy). Keep conda environments in Home and research data in scratch. See [environment management](https://arcdocs.leeds.ac.uk/calder/usage/environment_management.html) and [Miniforge](https://arcdocs.leeds.ac.uk/calder/software/tools/miniforge.html).
- Create separate Calder environments instead of upgrading environments that AIRE jobs use: Home is shared, so changes reach both clusters. Compiled packages may also differ between the clusters.
- After loading Miniforge, `python` can still point at the system Python until you activate an environment. Check with `command -v python`.
- Do not run `conda init` or load fixed modules from `.bashrc` / `.bash_profile`; set up the environment inside each job script. See the [shell configuration FAQ](https://arcdocs.leeds.ac.uk/calder/getting_started/faq.html#shell-configuration).
- Record dependencies in an `environment.yaml`; `conda env export` captures an exact run record, `--from-history` only the explicit requests (without pip packages).

Example environment file (a base only; add your project's dependencies):

```yaml
name: calder-project
channels:
  - conda-forge
dependencies:
  - python=3.12
  - pip
  - numpy
```

```bash
module load calder/cpu
module load miniforge3/26.1.1-3
conda env create -f environment.yaml
```

CUDA and containers:

- A precompiled framework wheel, the CUDA toolkit used to build custom extensions, and the host NVIDIA driver are separate layers. The existence of the `cuda/13.3.0` module does not mean a project must load it, nor that PyTorch is installed.
- Test `torch.cuda.is_available()` only inside a GPU job; a login node cannot validate an H200 setup.
- Apptainer still needs a Slurm allocation; it does not bypass the queue, quotas or the host driver. Use `--nv` for GPU containers and keep Slurm's GPU visibility. MPI containers must match the host MPI/PMIx and network stack. See [Apptainer on Calder](https://arcdocs.leeds.ac.uk/calder/software/tools/apptainer.html).
- Software that many users need can be requested through the [software request form](https://it.leeds.ac.uk/it?id=sc_cat_item&sys_id=48d5a6d70f275f00a82247ece1050ea0) ([details](https://arcdocs.leeds.ac.uk/calder/getting_started/request_software.html)).

## 9. Job Templates

None of these templates had been run on Calder at the time of writing. Adjust resources to the job; they are starting points, not tuned values. Create the log directory before submitting (`mkdir -p <PROJECT_DIR>/logs`), and replace `<calder-env>` with your environment name.

**Reminder:** keep the `--partition` line in every script. The default is `calder-cpu-turin` again (observed 2026-12-05), but it has changed before: for some days from 2026-11-11 it was the drained `cpu_genoa`, where a job without `--partition` waited (section 7). A GPU job reaches the GPU partition only by naming it. Use `calder-cpu-turin` for CPU jobs and `calder-gpu-hopper` for GPU jobs.

The scripts use `set -eo pipefail` without `-u` because the Lmod and conda activation scripts have not been verified to be safe under `set -u` on Calder.

### 9.1 CPU Job

```bash
#!/bin/bash
#SBATCH --job-name=cpu_job
#SBATCH --partition=calder-cpu-turin
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --time=04:00:00
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -eo pipefail

PROJECT=<PROJECT_DIR>
cd "$PROJECT"

# A non-interactive shell may lack the module function (section 8).
if ! command -v module >/dev/null 2>&1; then
    source /etc/profile.d/lmod.sh
    export MODULEPATH=/uol/apps/calder/modules
fi
module purge
module load calder/cpu
module load miniforge3/26.1.1-3
eval "$(conda shell.bash hook)"
conda activate <calder-env>

export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1
export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"

python tools/<your_cpu_script>.py
```

8 CPUs is the partition minimum, so a smaller request does not save anything. State memory too: without it the job gets 5700 MB per core (`DefMemPerCPU=5700`, observed 2026-12-05).

### 9.2 Single-GPU Job

```bash
#!/bin/bash
#SBATCH --job-name=gpu_job
#SBATCH --partition=calder-gpu-hopper
#SBATCH --gres=gpu:nvidia_h200:1
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=16
#SBATCH --mem=128G
#SBATCH --time=04:00:00
##SBATCH --time-min=02:00:00
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -eo pipefail

PROJECT=<PROJECT_DIR>
cd "$PROJECT"

# A non-interactive shell may lack the module function (section 8).
if ! command -v module >/dev/null 2>&1; then
    source /etc/profile.d/lmod.sh
    export MODULEPATH=/uol/apps/calder/modules
fi
module purge
module load calder/hopper
module load miniforge3/26.1.1-3
eval "$(conda shell.bash hook)"
conda activate <calder-env>

export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1

echo "job_id=$SLURM_JOB_ID node=$SLURMD_NODENAME"
nvidia-smi
python - <<'PY'
import torch
print("torch", torch.__version__, "cuda", torch.version.cuda)
print("cuda_available", torch.cuda.is_available())
if torch.cuda.is_available():
    print("device", torch.cuda.get_device_name(0))
PY

python tools/<your_gpu_script>.py --device cuda
```

The 16 cores and 128G in the template are within one GPU's share (16 cores, about 179 GiB), and 4 hours is far below the 48-hour maximum (section 7.1). `##SBATCH --time-min=02:00:00` is an optional line, commented out: with one `#` removed, backfill looks for a gap using that shorter limit and then extends the limit as far as it can, up to `--time`. The limit granted is fixed when the job starts and cannot be raised afterwards, so the program must be able to save its progress at any time (see [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md)).

### 9.3 Multi-GPU and Multi-Node Resource Lines

The GPU count in `--gres` is per node. `calder-gpu-hopper` allows at most 2 nodes per job, and 16 GPUs and 256 CPU cores per user and per job (section 7.1). For example, 14 GPUs across two nodes with 8 cores per GPU (112 cores in total):

```bash
#SBATCH --partition=calder-gpu-hopper
#SBATCH --nodes=2
#SBATCH --gres=gpu:nvidia_h200:7
#SBATCH --cpus-per-gpu=8
#SBATCH --mem=560G
#SBATCH --time=04:00:00
```

Not `gpu:nvidia_h200:14`: that asks for 14 per node, and a node has 8. Two full nodes (8 per node, 16 GPUs) are within the `gpulimits` caps now, but they use up the whole per-user allowance of 16 GPUs, so your other GPU jobs wait until that one ends. At the default of 16 cores per GPU, 14 GPUs take 224 cores, which is within the 256-core limit; `--cpus-per-gpu=8` is no longer there to stay under a limit, but because a job that asks for less than its share fits on more nodes (section 7.1). State memory: `--mem` is per node, so 560G here is 80G per GPU, within the share of about 179 GiB per GPU. `--cpus-per-gpu` cannot be combined with `--cpus-per-task`; if you request CPUs by process count instead, keep the two nodes within 256 cores in total. These lines only reserve resources: the project still has to define processes, CPU memory, the distributed launcher, rendezvous address and port, and the NCCL or MPI environment.

An MPI job across two CPU nodes, one rank per core:

```bash
#SBATCH --partition=calder-cpu-turin
#SBATCH --nodes=2
#SBATCH --ntasks-per-node=128
#SBATCH --cpus-per-task=1
#SBATCH --mem-per-cpu=5G
#SBATCH --time=04:00:00
```

`--mem-per-cpu=5G` comes to 640G per node, within the roughly 717 GiB a node registers; without a memory line the job gets 5700 MB per core (`DefMemPerCPU=5700`, observed 2026-12-05), 729600M for 128 cores, which also fits. 256 MPI ranks are not the same as one process with 256 threads. Load an MPI module compatible with the application (find it with `module spider`). Codes built for AIRE's Omni-Path stack must be rebuilt or checked for InfiniBand.

### 9.4 Array Jobs and Dependencies

```bash
#SBATCH --array=1-100%10

INPUT=$(sed -n "${SLURM_ARRAY_TASK_ID}p" inputs.txt)
```

`%10` only limits how many tasks run at once; it does not make them start sooner. Each task of a GPU array counts towards your GPU and core limits (16 GPUs and 256 cores, section 7.1): with one GPU and 16 cores per task, at most 16 tasks run at once (`%16`). In an array only 20 tasks get a future backfill reservation, and all tasks share one time limit (see [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md)). The highest array index is 10000 (`MaxArraySize=10001`, observed 2026-11-11 and 2026-12-05).

Run a step only after another succeeds:

```bash
first=$(sbatch --parsable jobs/prepare.sbatch)
sbatch --dependency=afterok:"$first" jobs/train.sbatch
```

`afterany` runs after the first job ends for any reason, including failure and timeout.

### 9.5 Interactive Sessions

Interactive sessions use scheduler resources like any job; keep them short and `exit` when done. Name the partition for `srun` too: without it the session goes to the default partition (`calder-cpu-turin`, observed 2026-12-05; for some days from 2026-11-11 it was the drained `cpu_genoa`, where it would wait), and a GPU session must name the GPU partition (section 7).

```bash
srun --partition=calder-cpu-turin --cpus-per-task=8 --mem=16G --time=00:30:00 --pty bash
srun --partition=calder-gpu-hopper --gres=gpu:nvidia_h200:1 --cpus-per-task=16 --mem=64G --time=00:15:00 --pty bash
```

The university advises against using interactive allocations as long-running Jupyter, Spyder or RStudio workstations. For occasional remote GUI programs the IT article gives X11 forwarding (`ssh -X calder` or `ssh -X calder-jump`, with a local X server).

### 9.6 Minimal Test Job

```bash
#!/bin/bash
#SBATCH --job-name=hello_calder
#SBATCH --partition=calder-cpu-turin
#SBATCH --cpus-per-task=8
#SBATCH --mem=1G
#SBATCH --time=00:05:00
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -eo pipefail

echo "job_id=$SLURM_JOB_ID"
echo "node=$SLURMD_NODENAME"
echo "SCRATCH=${SCRATCH:-unset} TMP_SHARED=${TMP_SHARED:-unset} TMPDIR=${TMPDIR:-unset}"
hostname
date
```

```bash
mkdir -p <PROJECT_DIR>/logs
sbatch hello_calder.sbatch
```

This also shows which temporary-storage variables a Calder job actually receives.

## 10. Monitoring Jobs and the Cluster

These commands only query the scheduler. Avoid running them in tight loops.

```bash
# Partitions, limits, node states and GPUs (a * after a partition name marks the default)
sinfo -s
sinfo -o "%20P %8a %12l %6D %10t %24G %6c %10m"
scontrol show partition calder-cpu-turin
scontrol show partition calder-gpu-hopper
sinfo -N -p calder-gpu-hopper

# Your jobs (widen %P so partition names are not cut off)
squeue --me
squeue --me -o "%.18i %.18P %.24j %.2t %.10M %.10l %.6D %R"

# One job
squeue --job=<JOBID> --start
scontrol show job <JOBID>
sacct -j <JOBID> --format=JobID,JobName,Partition,State,ExitCode,Elapsed,AllocCPUS,ReqMem,MaxRSS,NodeList

# Why a job is waiting: planned start, priority and fair share
squeue --start -u $USER
sprio -l -u $USER
sshare -l -U

# Cancel, carefully
scancel <JOBID>
```

Reading the output:

- Job states: `PD` pending, `R` running, `CG` completing; in `sacct`, `COMPLETED`, `FAILED`, `TIMEOUT`, `OUT_OF_MEMORY`, `CANCELLED`. Once a job leaves `squeue`, use `sacct`.
- `squeue --start -u $USER`: a job that backfill has already planned shows a start time. It is the plan of the moment and changes as the queue changes. N/A means the start does not fit in the 48-hour planning window, or backfill has not reached the job yet.
- `sprio -l -u $USER`: one line per pending job. The `AGE`, `FAIRSHARE`, `JOBSIZE` and `QOS` columns are the weighted terms that add up to `PRIORITY`; the column where you trail other jobs is the term that decides the order (section 7.4).
- `sshare -l -U`: your own associations only. `RawUsage` is your decayed usage, and `FairShare` is a factor from 0 to 1; the higher it is, the further forward you rank. It is not a fixed balance of GPU hours to spend.
- These three commands are read-only. The method for getting GPU jobs to start sooner is in [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md).
- Node states: `MIXED` means part of the node is allocated; `PLANNED` means backfill has reserved it for a higher-priority job, and a `-` after a state in `sinfo` (as in `mix-`) means the same for a node that still has jobs running; `RESERVED` means an idle node is inside a reservation and open only to the users the reservation names (on 2026-12-05 and 2026-12-15 one whole H200 node was held that way, section 7); `DRAIN` means it accepts no new work. An `IDLE` node does not guarantee your request starts immediately, and total GPUs minus allocated GPUs is not the number you can get right now.
- A `*` after a partition name (`calder-cpu-turin*` on 2026-12-05, `cpu_genoa*` on 2026-11-11) marks the default partition. After a node state it means something else: `drain*` is a drained node that is also not responding, and a `$` (as in `drain$`) marks a node in a maintenance reservation.

When taking over an account, check for existing jobs first and do not cancel or modify jobs you are not responsible for. Closing your terminal does not cancel a batch job.

## 11. Syncing Files

Transfer data through the login nodes before a job starts and fetch results after it ends; do not download external data from inside a running compute job. The SSH aliases work for `scp`, `sftp` and `rsync`, reusing an open ControlMaster connection. See [data transfer](https://arcdocs.leeds.ac.uk/calder/usage/file_management/data_transfer.html).

Preview first, then copy:

```bash
rsync -avhP --dry-run ./dataset/ calder:/scratch-calder/users/<username>/<project_name>/dataset/
rsync -avhP ./dataset/ calder:/scratch-calder/users/<username>/<project_name>/dataset/
```

Results back to the local machine:

```bash
rsync -avhP calder:<PROJECT_DIR>/results/ ./results/
```

Use `calder-jump` instead of `calder` when going through rash. A trailing `/` on the source copies the directory's contents. Do not add `--delete` unless you mean to delete extra files at the destination.

Recommendations:

- Pack many small files into archives where practical to save transfer time and inodes; count both the archive and the unpacked copy towards peak usage.
- Files under `/users/<username>` need no transfer between the clusters: Home is the same directory on both.
- AIRE scratch is not Calder scratch. Whether AIRE's `/mnt/scratch` is visible from Calder, and whether direct cluster-to-cluster copies work, was not checked; verify with `ls -ld /mnt/scratch/"$USER"` on a Calder login node before planning a move, otherwise copy through a machine that can reach both.
- Globus: the central HPC Globus service was described as still in development at launch, with Globus Personal as the interim option.

## 12. Migrating from AIRE to Calder

Keep existing AIRE work running and move one representative job first rather than everything at once. See the [migration FAQ](https://arcdocs.leeds.ac.uk/calder/getting_started/faq.html).

| Item | What to check |
| --- | --- |
| Login | Same university account; new host `calder.leeds.ac.uk`; new SSH aliases |
| Home | Shared; do not overwrite environments or dotfiles that AIRE jobs rely on |
| Scratch | New location `/scratch-calder/users/<username>`; data is not copied for you |
| Quotas | Lustre project quotas (`lfs project -d` + `lfs quota -p`) instead of AIRE's per-user scratch quota |
| Partitions | `nodes` → `calder-cpu-turin`; `gpu` → `calder-gpu-hopper` (for some days from 2026-11-11 they were called `cpu_turin` and `gpu_hopper`); no `himem` or `teachingnodes`. A job without `--partition` goes to `nodes` on AIRE and to `calder-cpu-turin` on Calder (observed 2026-12-05), but Calder's default has changed before (on 2026-11-11 it was the drained `cpu_genoa`), so every script needs a `--partition` line |
| GPU requests | `--gres=gpu:1` on L40S → `--gres=gpu:nvidia_h200:N` (per node) |
| Resource defaults and limits | Minimum 8 cores on CPU; 16 cores per GPU by default, and 11479 MB per core when memory is not stated (about 179 GiB for the 16 default cores); at most 16 GPUs and 256 cores per user and per job, and 2 nodes per job, enforced and matching the jobs page (observed 2026-12-05; 15 GPUs and 120 cores on 2026-11-11, which are AIRE's `gpulimits` values). Stay within 16 cores and about 179 GiB per GPU, and always state memory (section 7.1) |
| Priority and fair share | The same weights on both clusters, with usage accounted separately. AIRE charges fair share by CPU cores and nothing for GPUs; `calder-gpu-hopper` charges 16 per GPU and nothing for cores or memory (section 7.4; method in [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md)) |
| Modules | Flat AIRE modules → Lmod hierarchy (`calder/cpu` or `calder/hopper` first); old `module load` lines will not work as-is |
| Python / PyTorch | No `pytorch` module; use a Miniforge environment |
| MPI and network | Omni-Path → InfiniBand; rebuild or re-check MPI codes |
| Compiled extensions | Check Python, compiler, CUDA and GPU architecture; do not just copy caches or `site-packages` |
| Paths in scripts | Replace `/mnt/scratch/...` paths and any `#SBATCH` lines that relied on variables |
| Results | Compare outputs, runtime and peak memory with the same inputs, precision, batch size and versions |

Suggested validation order: import the environment, read a small slice of data, run a small computation, save and restore a checkpoint, then run the full job. Floating-point results on different GPUs need not match bit for bit; judge them against the project's numerical tolerances. A change in batch size or precision also changes runtime, so do not attribute differences to the GPU alone.

AIRE itself is being upgraded ("Aire 2.0"). The official pages expect its scratch and flash paths to move to `/scratch-aire` and `/flash-aire`, with modules and documentation migrating gradually; do not assume those paths exist until they are announced. The cluster name `aire` and the AIRE-generation nodes seen on Calder's scheduler on 2026-11-11 and 2026-12-05 (section 7.3) fit this move, but nothing official says so. See [software](https://arcdocs.leeds.ac.uk/calder/software/start.html) and [storage options](https://arcdocs.leeds.ac.uk/calder/usage/file_management/storage_options.html).

When handing a Calder setup over to someone else, also document the project paths, active jobs, environment names, important data and checkpoint locations, which directories are safe to clean, and how results are backed up.

## 13. Troubleshooting

| Symptom | Check first |
| --- | --- |
| SSH times out | Network, DNS, VPN versus rash route; do not edit a working AIRE configuration |
| `Not allowed at this time`, or reset/closed before authentication | Server-side refusal, not a wrong password; wait, retry once, see section 4.4 |
| Host key changed warning | Verify with an official source; never disable checking or wipe `known_hosts` |
| `Permission denied` | BatchMode without a live session? Password/keyboard-interactive offered? Correct username? |
| `module: command not found` | Non-interactive shell; `source /etc/profile.d/lmod.sh` |
| Module not found | `MODULEPATH`, `calder/cpu` versus `calder/hopper` layer, `module spider` load order |
| Wrong Python or conda | `command -v python`; environment activated in the job? |
| GPU not visible | Running inside a `calder-gpu-hopper` job with `--gres=gpu:nvidia_h200:N`? Framework built for CUDA? |
| `$SCRATCH` empty or old path missing | Login shell versus job environment; use the real path with `users/` |
| Quota or "no space" errors | Project space **and** inodes (`lfs quota -h -p`), not only `df` |
| "Invalid partition" error on submission | A name from the days after 2026-11-11 (`cpu_turin`, `gpu_hopper`) still in the script; the names are `calder-cpu-turin` and `calder-gpu-hopper` again (section 7); check `sinfo -s` |
| Job rejected, or accepted and never started | Current partition names (`sinfo -s`) and `gpu:nvidia_h200:N` gres (not AIRE's); at least 8 CPUs; at most 16 GPUs, 256 cores and 2 nodes for a GPU job (section 7.1; a job over the QoS caps may stay pending instead of being rejected); memory stated, and no more than the node registers; `--time` within 48 hours |
| Job pending, partition `aire-cpu-genoa` or `aire-gpu-lovelace` in `squeue --me` | Every node of those two partitions is drained (observed 2026-12-05), so the job cannot start: `scancel` it and resubmit with `--partition=calder-cpu-turin` or `--partition=calder-gpu-hopper`. In the days after 2026-11-11 a job without `--partition` got stuck this way in the default of the time, `cpu_genoa` |
| Job pending for long, with none of the above | Read the reason column of `squeue --me`, then three read-only commands: `squeue --start -u $USER` (the planned start; N/A means it does not fit in the 48-hour planning window), `sprio -l -u $USER` (what the priority is made of) and `sshare -l -U` (your fair-share factor and usage). A 48-hour time limit, more cores or memory than the per-GPU share, and fair share spent on CPU jobs all make a GPU job harder to start (section 7.4). Change a pending job in place with `scontrol update` rather than cancelling and resubmitting it. Method: [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md) |
| Job timed out or OOM | `sacct` state and `MaxRSS`; system memory and GPU memory are different limits |
| MPI slots or cross-node errors | Task counts, MPI module, the application's documented launcher |
| Slow data loading | Data location, small-file count, CPU workers, GPU utilization |

## 14. Official Documentation versus Observed State

As of 2026-10-12; rows dated 2026-11-11 were re-checked that day, after the partition rename, and rows dated 2026-12-05 come from that day's check (unchanged on 2026-12-15). The official pages were last re-read on 2026-11-11; none of them carries a "last updated" date or a changelog, so for partition names the live scheduler (`sinfo -s`, `scontrol show partition`) is the source of truth. Partition names, GPU limits, the GPU node count and fair share differed from the official pages on 2026-11-11 and match them again on 2026-12-05, and the default-partition trap is gone; the CPU node count, the GPU node names and others still differ.

| Item | Official docs / older examples | Observed on Calder |
| --- | --- | --- |
| Partition names | Jobs page: `calder-gpu-hopper` in its GPU examples; the CPU partition is only "Calder's standard compute partition", and the CPU examples omit `--partition` | 2026-11-11: `cpu_turin`, `gpu_hopper`, `cpu_genoa`, `gpu_lovelace`, and the names in the official examples were rejected. 2026-12-05: `calder-cpu-turin`, `calder-gpu-hopper`, `aire-cpu-genoa`, `aire-gpu-lovelace` again, so the official examples' name is right again |
| Default partition | Not named | 2026-11-11: `cpu_genoa`, all 8 nodes drained, so CPU examples without `--partition` waited there. 2026-12-05: `calder-cpu-turin`, which is where a CPU example without `--partition` now goes |
| Standard CPU nodes | 96 (node types page, FAQ) | 95 listed in `calder-cpu-turin`; `calder-cpu091` is not (2026-11-11 and 2026-12-05) |
| GPU nodes and GPUs | 7 nodes, 56 H200 (node types page) | 2026-11-11: 6 nodes, 48 H200; `calder-h200-04` was not listed. 2026-12-05: 7 nodes, 56 H200, matching; but `calder-h200-04` is drained and another node is held by a reservation, so 40 H200 were open to ordinary users |
| GPU node names | Jobs page: `calder-gpu-h200-001`, … | `calder-h200-[01-03,05-07]` (2026-11-11); `calder-h200-[01-07]` (2026-12-05) |
| GPU limits | 16 GPUs per job and per user, on at most 2 nodes | 2026-11-11: `gpulimits` QoS 15 GPUs and 120 CPU cores per user and per job; enforcement unclear with `AccountingStorageEnforce=none`. 2026-12-05: 16 GPUs and 256 cores, `MaxNodes=2` on `calder-gpu-hopper`, `AccountingStorageEnforce=associations,qos`, matching |
| Quota unit | FAQ: quotas per Slurm project, details still being finalised (2026-11-11) | Lustre project quota keyed by the project id on your own directory; the Slurm account is `default` |
| Scratch user path | `/scratch-calder/<username>`; some pages still show AIRE paths | `/scratch-calder/users/<username>` |
| Inode limit | Default 1.5 million per project | 1,000,000 hard limit on a checked account |
| `$SCRATCH` | Set inside jobs | Unset on login nodes, even after loading `calder/cpu` or `calder/hopper` (still unset on 2026-11-11); not yet checked inside a job |
| Fair share | Priority page describes fair share | `PriorityWeightFairShare=0` (2026-10-12 and 2026-11-11); `5000` on 2026-12-05, so fair share now counts (section 7.4), matching |
| Off-campus route | Public page: VPN or gateway; IT article: rash with VPN off | Direct login over the University VPN worked from one Mac |
| Miniforge | Miniforge page loads it from `calder/cpu` | Loadable from both `calder/cpu` and `calder/hopper` |
| Job temporary flash | Storage page lists Calder variables; Jobs page example still says AIRE, details pending | Not verified in a Calder job |
| Flash capacity | About 246 TB | Mounted filesystem about 182.84 TB (decimal) |
| Scratch capacity | About 6.3 PB | Mounted filesystem about 6.09 PB (decimal) |

When the two disagree, use what you can verify for your own account, keep the command output, and ask Research Computing about policies and anomalies. If a submission fails with an "invalid partition" error, check the current names with `sinfo -s` before changing the script.

## 15. Not Yet Confirmed

At launch, these were not documented or not tested; items dated 2026-11-11 or 2026-12-05 were still open on that day:

- H200 driver version, actual GPU topology, and 8-GPU or multi-node communication performance.
- How the per-GPU defaults and the `gpulimits` QoS limits (16 GPUs and 256 cores per user) behave for real jobs: the configuration enforces them now (`AccountingStorageEnforce=associations,qos`), but no job was submitted to confirm it; and the full set of enforced job limits (2026-12-05).
- Why `calder-cpu091` is not listed and why `calder-h200-04` is drained, and whether and when the nodes of `aire-cpu-genoa` and `aire-gpu-lovelace` come back (2026-12-05).
- Why `sprio -w` prints only a partition weight while `scontrol show config` shows the other weights (2026-12-05).
- What the cluster name `aire` and the AIRE-generation nodes on Calder's controller mean, and whether they are part of "Aire 2.0" (2026-11-11, still open on 2026-12-05).
- Actual behaviour of `$TMP_SHARED`, node-local temporary space and their cleanup in Calder jobs.
- Retention policy for personal flash directories; Home backup frequency and restore process.
- The reason for the gap between nominal and mounted flash capacity.
- Compute budgets or charging, reservations, buying dedicated nodes, SLAs, external collaborator access, and account/data retention after leaving.

## 16. Rules, Sensitive Data and Acknowledgement

- Sustained compute must go through Slurm; use login nodes only for preparation and light checks.
- Personal and sensitive data must not be stored or processed on the HPC systems. Properly de-identified data that cannot identify individuals is usually acceptable; for real clinical data, check the university's data classification and your research approvals, because removing names alone may not be enough. Ask Research Computing when unsure. The rules page was still being updated at launch: [rules and regulations](https://arcdocs.leeds.ac.uk/calder/getting_started/rules_regulations.html).
- Take extra care with `rm -rf`, `rsync --delete`, `scancel` and edits to shared dotfiles: Home is shared with AIRE.

When publications, posters or talks use the university's HPC, the suggested acknowledgement is:

> This work was undertaken on the HPC systems at the University of Leeds, UK.

## 17. Support and Training

- Open a trackable ticket with the [Research IT query form](https://bit.ly/arc-help), use the [Research IT service portal](https://leeds.service-now.com/it?id=sc_cat_item&sys_id=7587b2530f675f00a82247ece1050eda), or email [RCTeam@leeds.ac.uk](mailto:RCTeam@leeds.ac.uk).
- The RIE team runs the infrastructure, platform, storage and network; the research software engineers (RSE) help with code, profiling, refactoring, parallelisation and workflows. The documentation also links a Calder community space. See [support](https://arcdocs.leeds.ac.uk/calder/support/start.html).
- For connection problems, report the time and time zone, the alias and route, the network you were on, the raw error and the stage that failed. For job problems, add the job id, the submission script, stdout/stderr and `sacct` output. Remove passwords, codes, tokens and unrelated personal content first.
- Introductory courses: HPC0 (Linux), HPC1 (HPC), HPC2 (software). Dates are on [ARC courses](https://arc.leeds.ac.uk/courses/); see also [training](https://arcdocs.leeds.ac.uk/calder/support/training_courses.html).

## 18. Monitoring Calder with This App

The macOS app in this repository, Leeds HPC Monitor (formerly AIRE Monitor), watches AIRE and Calder at the same time. Build and launch it with `./scripts/run_macos_app.sh`; see `MACOS_APP.md` for details. What matters for Calder:

- **Enabling:** both clusters are on by default. Settings > General has an on/off switch for each cluster, and Settings > Account, under **Advanced**, its host field (default `calder.leeds.ac.uk`; a blank field falls back to it). A cluster that is switched off never refreshes and is skipped by **Connect**.
- **Sign-in:** one university username, one password (optionally saved as a single Keychain item used for every cluster) and one route for all clusters, chosen in the sign-in sheet or Settings > Account as **Direct (VPN)** or **Via rash jump host**. **Connect** in the session bar signs in to one cluster at a time so Duo pushes arrive one by one. On the rash route the rash session is shared by both clusters and reused while it is healthy, so expect one push for rash and then one per cluster; on the direct route, one per cluster. If one cluster rejects the password, the remaining queued sign-ins are cancelled instead of retrying the same password.
- **Independent sessions:** each cluster has its own SSH ControlMaster, refresh loop (every 10 seconds, backing off up to 60 seconds while refreshes fail), snapshot cache, history, job notifications, GPU-free alert, terminals and file browser. A Calder connection refused before authentication (including `Not allowed at this time`) is reported as "closed the connection before authentication", a server-side refusal rather than a wrong password, and does not tear down a healthy rash session, so the AIRE connection stays up.
- **Host keys:** the app's sign-in uses `StrictHostKeyChecking=accept-new`: it records Calder's key on the first connection and refuses to connect if the key later changes. To check the fingerprint before that first connection, log in once with `ssh calder` in a terminal (section 4.3).
- **Your own ssh aliases:** the app builds its own ssh options and keeps its own control sockets in `~/.ssh/ctl/`. Its built-in terminal reuses the app's authenticated Calder session without another Duo prompt. With **Share with Terminal and Claude sessions** on (the default), the app also links its live session to `~/.ssh/ctl/calder.sock` and to the `ControlPath` (the `%C` sockets of section 4.2) of each alias that matches it: same host, port 22 and username. A live session of your own at that path is left alone. A terminal `ssh calder`, `scp` or `rsync` then rides the app's session without a password or Duo push. Because it is the same session, `ssh -O exit calder` closes the app's session too. With sharing off, a terminal `ssh calder` needs its own login.
- **Partitions and GPUs:** the app's built-in partition descriptions know both sets of names: today's `calder-gpu-hopper` "H200 GPU partition", `calder-cpu-turin` "standard CPU partition", and `aire-gpu-lovelace` and `aire-cpu-genoa` described as AIRE-generation nodes on the Calder scheduler, and the names of 2026-11-11 (`gpu_hopper`, `cpu_turin`, `gpu_lovelace`, `cpu_genoa`). So the cards kept their descriptions and their order through both renames. A partition known under neither name is classified from the data (GPU gres makes a GPU partition, otherwise CPU), so another rename would not hide nodes either. The GPU pools go by model: H200 (`calder-gpu-hopper`) and L40 (`aire-gpu-lovelace`). Time limits come from `sinfo`.
- **Default partition:** the collector records which partition is Slurm's default (the `*` in `sinfo`), and the Partitions tab marks it "Default". When the default partition has no usable nodes, as with Calder's `cpu_genoa` on 2026-11-11, the mark turns into a warning that jobs submitted without `--partition` wait there.
- **Storage:** Home, Scratch (`/scratch-calder/users/<username>`, falling back to `/scratch-calder/<username>`) and Flash (`/flash-calder/users/<username>`, falling back to `/flash-calder/<username>`; omitted if neither exists). Scratch and Flash figures come from the directory's Lustre project quota (`lfs project -d`, then `lfs quota -p`) and are labelled "Lustre project quota" with the project id; a directory without a project id falls back to the per-user Lustre quota. Home is marked as shared by all clusters, and the menu bar lists it once rather than once per cluster.
- **Terminal quick commands** for Calder: `squeue --me`, `sinfo`, a quota command (`quota -s` plus the scratch and flash project quotas, as in section 6.3), "GPU nodes" (now `sinfo -N -p calder-gpu-hopper`), and `htop` (falling back to `top`). The "GPU nodes" command follows the partition list of the latest snapshot: the app's built-in GPU partition is `calder-gpu-hopper`, also known by its name of 2026-11-11, `gpu_hopper`, and the command uses whichever of the two the snapshot lists. When it lists neither, the command uses the snapshot's GPU partition with the most GPUs. So when a cluster renames its GPU partition the command follows, instead of failing with an "invalid partition" error.
- **Overview, menu bar and desktop widget** show both clusters side by side, each tagged with its badge. Numbers are never added across clusters (an L40S and an H200 are different pools, and job ids are only unique within one cluster). The widget follows each cluster's `.runtime/clusters/<id>/latest_snapshot.json`; only when that file is missing or stale (the app is not refreshing that cluster) does it collect for that cluster itself, using the password-free argument list the app saved in `.runtime/clusters/<id>/collector.json`.
- **Files:** each cluster has its own file browser, with shortcuts to that cluster's resolved storage directories. The remote trash folder keeps the name `.aire-trash` for continuity; because Home is shared, the trash in your home directory is the same folder whether you browse from AIRE or Calder.

The snapshot collector (`scripts/hpc_snapshot.py`) only runs read-only commands and never writes remote files. Cancelling a job, or changing files in the file browser, happens only when you choose to do it.

## 19. Quick Reference

```bash
# Login
ssh calder              # direct
ssh calder-jump         # via rash

# Where am I
hostname; id -un; pwd

# Project
cd /scratch-calder/users/"$USER"/<project_name>

# Partitions and GPUs (the default is marked *)
sinfo -s
sinfo -o "%20P %8a %12l %6D %10t %24G %6c %10m"
sinfo -N -p calder-gpu-hopper

# Submit and watch
sbatch jobs/my_job.sbatch
squeue --me
scontrol show job <JOBID>
sacct -j <JOBID>

# Why is it waiting (read-only): planned start, priority terms, fair share
squeue --start -u $USER
sprio -l -u $USER
sshare -l -U

# Quotas
quota -s
lfs quota -h -p "$(lfs project -d /scratch-calder/users/$USER | awk '{print $1}')" /scratch-calder
lfs quota -h -p "$(lfs project -d /flash-calder/users/$USER | awk '{print $1}')" /flash-calder

# Modules
module load calder/hopper          # or calder/cpu
module load miniforge3/26.1.1-3
module spider <name>

# CPU request line (always name the partition, even though it is the default again)
#SBATCH --partition=calder-cpu-turin

# GPU request lines
#SBATCH --partition=calder-gpu-hopper
#SBATCH --gres=gpu:nvidia_h200:1

# Logs
tail -f <PROJECT_DIR>/logs/<job_name>_<JOBID>.out

# Cancel, carefully
scancel <JOBID>
```
