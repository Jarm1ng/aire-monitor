<p align="center">
  <img src="assets/LeedsHPCMark.png" alt="Leeds HPC Monitor" width="110">
</p>

<h1 align="center">Leeds HPC Monitor</h1>

<p align="center">
  A native macOS dashboard for the University of Leeds <b>AIRE</b> and <b>Calder</b> Slurm clusters.<br>
  Jobs, GPUs, nodes, storage, a terminal and a file manager, for both clusters at once.<br>
  It can also tell you whether your job is actually using the GPUs it asked for.
</p>

<p align="center">
  <a href="https://github.com/Jarm1ng/aire-monitor/actions/workflows/tests.yml"><img src="https://github.com/Jarm1ng/aire-monitor/actions/workflows/tests.yml/badge.svg" alt="Tests"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/overview-light.png">
    <img src="docs/images/overview-dark.png" alt="The Overview: what needs attention, your jobs from both clusters, and one block per cluster with its jobs, idle GPUs, CPU cores and fullest space">
  </picture>
</p>

Sign in once with your university account, approving Duo on your phone. The app then keeps a live, read-only view of your work on every Leeds cluster:
- which jobs are running or queued, and what they really use on their nodes;
- where free GPUs are right now;
- how full your home, scratch and flash spaces are;
- how all of that changed over time.

It refreshes every 10 seconds over persistent SSH sessions. Terminal, `scp`, `rsync` and your Claude Code sessions (Anthropic's AI coding agent) can share those same sessions, so a password and a Duo push are needed once, not for every connection.

> An independent open-source tool, not an official University of Leeds product. The logo is project branding and does not reproduce the University crest. Screenshots show demo data.

## Highlights

- **Both clusters side by side.** AIRE (L40S GPUs) and Calder (H200 GPUs, plus a few L40 nodes) each have their own session, refresh loop, cache and terminals. Combined views label every number by cluster and never add different GPU models together.
- **Is my job using its GPUs?** Once a minute, each running job is sampled on its compute nodes: GPU utilisation and memory per GPU, CPUs busy against CPUs allocated, and memory against the limit. You get a verdict such as *"2 of 4 GPUs idle"* and a two-hour trend.
- **One sign-in for everything.** Your own `ssh aire` and `ssh calder` aliases (and `ssh rash` on the rash route) ride the app's sessions, and `hpc-session` gives scripts and Claude sessions access that never prompts.
- **Made for a laptop.** Each session shows how long it has been up, and **Renew all** restarts every clock before a long night of jobs. A session that drops on sleep or a network change is noticed at once and can sign in again with one Duo approval: at the Mac, or also while you are away if you allow it, never during your quiet hours.
- **More than a dashboard.** Up to six terminals per cluster, a file manager with a restorable Trash, a live `tail -F` of any job's output, and a confirmed **Cancel job**.
- **Always in view.** The menu bar shows how many of your jobs are running (or the idle GPUs), flags only what needs you, and opens a native menu with every cluster's jobs, GPUs and session age. A desktop widget, and alerts when a job starts or ends or a GPU frees up, cover the rest.
- **Read-only by default.** Background monitoring never submits or cancels jobs or touches your data on the clusters. Your password lives only in your Keychain and never reaches a file, a log or a command line.

## A tour

### Jobs, and what they really use

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/jobs-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/jobs-light.png">
  <img src="docs/images/jobs-dark.png" alt="Calder's Jobs page: the summary line, the queue's history, and every job with its walltime and what it uses">
</picture>

With sampling on, the Jobs list shows each running job's last GPU, CPU and memory figures. Click a job for the inspector: its **Usage** section gives a verdict, one row per GPU (utilisation, memory, power, temperature) and a chart of the last two hours.

<p align="center"><img width="412" src="docs/images/job-usage-dark.png" alt="The job inspector's Usage section: a verdict, a trend chart and one row per GPU"></p>

How it is measured: Slurm's own accounting leaves GPU utilisation empty on both clusters, so the figures come from the compute node itself.
- Once a minute, while a job of yours runs, the login node opens an SSH connection to that job's node. The cluster allows this only on nodes running one of your jobs.
- On the node it reads `nvidia-smi` and the job's cgroup counters.
- No job step (`srun`) is started and nothing is written on the node. The cluster places that SSH session inside your job, so the probe (one `nvidia-smi` query and a one-second pause, tens of MB) runs within your allocation for about a second.

Sampling is on by default. The **Sample usage** switch in the inspector's Usage section (also in Settings > General) turns it off for both clusters and clears the figures and trend collected so far.

Every job also has a live `tail -F` of its output, a shortcut to its working directory in **Files**, and **Cancel job**, which always asks first.

### Capacity

<img src="docs/images/capacity-dark.png" alt="Calder's Capacity: what can start now on each partition, the GPU pools with their idle history, and every node on a map">

**Capacity** says what can start now on each partition (its state, walltime limit, idle GPUs per model and idle cores, and whether it is Slurm's default, flagged when it cannot start jobs), shows the GPU pools with their recent idle history, every node on a map (or as a list) with the ones running your jobs ringed, and the nodes that accept no work with Slurm's reason. Click a node for its GPUs, CPUs, memory and your jobs there. Down, drained and unresponsive nodes are counted apart, never as idle.

<img src="docs/images/storage-dark.png" alt="AIRE's Storage: home and scratch against their quotas, with their usage over the last hour">

The charts sit beside what they describe, on a 1, 6 or 24-hour window: the queue on Jobs, idle GPUs and unavailable GPU nodes on Capacity, each space's usage on Storage. The app keeps the last hour at the 10-second cadence and one point a minute before that, back 24 hours: about 1,740 points per cluster.

Also per cluster: **Storage** (home, scratch and flash against your quotas, file counts included), **Files** (preview, upload, download, rename, folder sizes, and delete to a Trash you can restore from) and **Terminal**.

### Sessions that keep up with a laptop

<img align="right" width="380" src="docs/images/sessions-dark.png" alt="The session bar: the account and route, how long rash, AIRE and Calder have been up, and what automatic sign-in will do">

The **session bar** at the bottom of the sidebar shows your account and route, how long each SSH session (rash, AIRE, Calder) has been up, and what automatic sign-in will do next. Past 11 hours the time turns orange: sessions have tended to end about 12 hours after the VPN session began. The switches below are in **Settings > Sessions** (⌘,).

- **Renew All Sessions…** (in the session bar's **⋯** menu) signs every session in again from scratch, so its clock starts over, for example before leaving jobs running overnight. It asks first: one Duo push per session, sent one at a time. Each old session closes before its new sign-in, taking with it the terminals and file transfers here and any `ssh` command a Terminal or Claude session runs over it. A cluster whose push you miss or decline stays signed out. Renewing does not restart the VPN: on the VPN, reconnect it first, or switch to the rash route.
- **Share with Terminal and Claude sessions** (on by default) links the live sessions into `~/.ssh`: `~/.ssh/ctl/<name>.sock` for each, plus a link at the `ControlPath` of each matching alias. Your existing aliases then work without a password or a Duo push: `ssh aire`, `scp`, `rsync`, and SSH from a Claude session. Because they share the app's session, `ssh -O exit aire` closes it too.
- **Sessions outlive the app.** Quitting, updating or even force-quitting Leeds HPC Monitor leaves its SSH sessions running, so Terminal and Claude sessions riding them keep working, and the next launch picks them up without a Duo push. This holds for sessions signed in with this version or later, because the sign-in helpers run under launchd, outside the app. The exception is a checkout kept in Documents, Desktop, Downloads or iCloud Drive: there the helpers must run inside the app, so a force quit still ends its sessions, and so does a normal quit or update when macOS does not let the app run in the background.
- **Sign in again after a drop** (on by default). Closing the lid or switching networks can end a session. The app notices at once and tells you how long the session lasted. With your password saved in Keychain, it then signs in again by itself, and you approve the Duo push on your phone. On its own it does this only while you are at the Mac, at most three times per drop. After a Duo push was declined or missed, or a sign-in cancelled (yours included), it waits until you sign in yourself, in either mode and across restarts. It never replaces or closes a session unless it can prove that session has ended: one that still answers, or one it cannot check (a problem in your `~/.ssh/config`, say), is left alone and looked at again every 30 seconds, without reading your password. Without a saved password, a dropped session waits for **Connect**. **New in this release:** until now this switch, although on by default, never actually signed anything in (a bug made the app forget every drop at once). Now it does, so after a drop at the Mac a Duo push can arrive without your clicking Connect. Untick it to keep signing in yourself.
- **Also while I'm away** (off by default) signs in again while nobody is at the Mac, so Terminal and Claude sessions riding the shared sessions keep working; approve the push on your phone. Never during **quiet hours** (00:00 to 08:00 unless you change them; they may cross midnight, and a drop then waits until they end), and none starts in the 10 minutes before them. One person answers every push, so pushes are rationed across clusters: a declined push stops it until you sign in yourself; an unanswered one (or one approved after which the sign-in still failed) delays the next push by the **retry wait** (15 minutes unless you pick 5, 10, 30 or 60 in Settings > Sessions), a second by three times that, and a third stops it. Coming back to the Mac during such a wait (keyboard or mouse after at least 5 minutes without) tries at once instead, while you are still there. Attempts that cannot even reach Duo (no network yet, the VPN down) retry for up to a day without using any of that up. While it is on, sharing stays on, and a cluster you left signed in that has no session when the app starts counts as a drop. The direct route cannot sign in again once the VPN has expired; the rash route can. See [SECURITY.md](SECURITY.md) before turning it on.
- **Armed or not.** Signing in while away needs the saved password to be readable with nobody there to answer a Keychain prompt. The app checks that silently (it never shows the prompt to do so). If it cannot read it, for example after the app was rebuilt, the session bar, Settings > Sessions, the menu bar and one notification say "not ready: allow Keychain access once": click **Allow now** and choose **Always Allow**. When automatic sign-in is paused (a declined or missed push), the session bar, the notification and the menu bar offer **Sign In Now**: every dropped cluster, signed in with the saved password, one Duo push each.

<br clear="right">

### Menu bar and desktop widget

<img align="right" width="340" src="docs/images/menubar-dark.png" alt="The menu bar menu: what needs attention, then per cluster how long its session has been up, job counts, running jobs, GPU pools and storage warnings">

The menu bar item is one small rack icon with "7 running" beside it; while nothing runs, it is just the icon. It dims while nothing is live, and shows a small "!" only when something needs you:
- a session dropped;
- a sign-in failed;
- Slurm is not answering.

**Show in Menu Bar** switches the title to idle GPUs per cluster (`A 4 · C 16+`), or to the icon alone.

Click it for a native menu. It starts with what needs attention, the overview's lines, each going to the same fix. Then per cluster:
- how long the session has been up;
- the job counts, with every job in a submenu;
- the running jobs in My jobs' order (the one that ends soonest first) with their walltime, orange from 90 %, and ⚠︎ on ones whose GPUs sit idle;
- GPU pools, and storage only when it is filling up.

Every job opens its details, and the arrow keys and typing work as in any menu. **Renew All Sessions…** asks first, as in the session bar, and **Settings…** (⌘,) is at the foot. A cluster that is not live shows its state and the one action that helps, such as **Connect**.

The **desktop widget** is a compact always-on-desktop panel with one block per cluster, as the overview draws it: its state, your jobs, idle GPUs per model and the fullest space. It follows the app while the app runs, paused clusters included. While the app is closed it refreshes on its own over each cluster's still-open session (it never signs in), except clusters you paused or turned off.

**Notifications** alert you when a job starts or ends, when a session drops and, optionally, when a cluster's free GPUs go from zero to at least one.

<br clear="right">

<details>
<summary><b>Everything in each view</b></summary>

| View | What it shows |
|---|---|
| **Overview** | What needs attention first, one row each with the button that fixes it: storage over quota or 90 % full, held jobs or jobs that can never start, a GPU model with no usable node, a cluster that is not refreshing. Then your jobs from every cluster in one list, running jobs that end soonest first. Then one block per cluster: its state, your jobs, idle GPUs per model, idle CPU cores, unavailable nodes and the fullest storage space, each opening its page |
| **Toolbar and tabs** | The cluster's name and its login node; idle GPUs per model (`6 of 84 L40S idle`), each chip opening its pool; the status (`Live · 12 s`), whose popover holds the session, the last refresh and Pause, Reconnect…, Disconnect…, Turn Off; **Refresh**; **Go to…** (⌘K) for any job, node, partition, storage space or page; the inspector. View > Customize Toolbar… arranges it. One row of tabs under it, with counts on them (jobs, unavailable nodes on Capacity, storage at 75 % or more, open terminals) and the page's own buttons at its end |
| **Banner** | One line under the tabs when a cluster is not updating, worded by what fixes it: a setup problem on this Mac, Slurm trouble over a live session, or no connection, with the one action that helps. **Details** says what it means and shows the raw output and how many refreshes in a row failed |
| **Jobs** | A summary line, the queue's recent history (running and queued) and one sortable, filterable list of your jobs (running, then pending, then those that ended in the last 24 h and how); the inspector shows a job's details, how Slurm schedules it (priority and what it is made of, QOS, account, dependency, reservation, a maintenance window it cannot finish before) and its usage, a live `tail -F`, the working directory, and a confirmed **Cancel job** |
| **Session bar** | At the bottom of the sidebar: the account, each session's age, what happened when a session dropped, automatic sign-in, **Connect**; its menu has **Renew All Sessions…**. Sharing and automatic sign-in are set in Settings > Sessions |
| **Capacity** | The cluster's CPUs, memory and GPUs allocated and the power it draws; current and coming reservations and maintenance windows; what each partition can start now (state, walltime limit and default, idle GPUs per model, idle cores, usable nodes; Slurm's default partition flagged when none of its nodes accepts work), the GPU pools with their idle history, every node on a map or in a list (yours ringed; click one for its hardware, uptime and who drained it), and the unavailable nodes with their reasons |
| **Storage** | Home, scratch and flash against your quota, with their history as share used or space free, file-count limits, the filesystem's own fullness, and the grace left once over a soft quota |
| **Files** | Remote file browser: back and forward, places (home and the cluster's spaces), a breadcrumb or a typed path (⌘L), a sortable list with Finder's keys; preview, upload, download, rename, folder size, delete to a restorable Trash |
| **Terminal** | Up to six shells per cluster on its login node, as slim tabs, with a **Commands** menu (`squeue --me`, `sinfo`, quota, GPU nodes, `htop`). Terminal and Files work as soon as the session is up, before the first snapshot |
| **Menu bar** | "7 running" (or idle GPUs, or the icon alone), a "!" only when something needs you, and a native menu with every cluster's jobs, GPUs and warnings |
| **Desktop widget** | One block per cluster (state, your jobs, idle GPUs per model, the fullest space); follows the app, and while the app is closed refreshes on its own over a still-open session |
| **Notifications** | Job started or ended, a session dropped, and (optional) a GPU freed up |

GPUs whose allocation a snapshot does not report are shown as unknown (`?`), never counted as idle or in use, so a pool is never called full on a guess. Slurm job IDs repeat across clusters, so combined views keep every job tagged with its cluster; `/users` is one home quota reported by both, so it is shown once and never added up.

</details>

## Supported clusters

| | AIRE | Calder |
|---|---|---|
| Login host | `aire.leeds.ac.uk` | `calder.leeds.ac.uk` |
| GPUs | NVIDIA L40S | NVIDIA H200 (plus a few AIRE-generation L40) |
| Partitions | `nodes` (default), `gpu`, `himem`, `teachingnodes` | `calder-cpu-turin` (default), `calder-gpu-hopper`, plus the AIRE-generation `aire-gpu-lovelace` and `aire-cpu-genoa`, both fully drained (read on 5 December 2026). Always pass `--partition`: the names and the default have changed twice. For some days from 11 November 2026 they were `cpu_turin`, `gpu_hopper`, `gpu_lovelace` and `cpu_genoa`, with the drained `cpu_genoa` as Slurm's default |
| Home | `/users/<username>` (shared by both clusters) | same |
| Scratch / flash | `/mnt/scratch/<username>`, Lustre user quota | `/scratch-calder/users/<username>`, `/flash-calder/users/<username>`, Lustre project quotas |

Partitions the app has no hint for are still classified from Slurm's own data: one with GPU gres gets the GPU role, any other the CPU role. So when a scheduler renames its partitions, as Calder's did twice, nothing disappears, and the terminal's **GPU nodes** command follows the cluster's current partition list. A few things wait for an app update: the one-line descriptions, the display order, and the high-memory or teaching role (until then such a partition shows as plain CPU). That is the case for Calder today: the app's hints carry the names of 11 November 2026, so its current partitions are shown by this rule. The [Calder guide](CALDER_SERVER_GUIDE_EN.md) ([中文](CALDER_SERVER_GUIDE.md)) has the details. Either cluster can be switched off under **Advanced**. To add a cluster:
- add its identity (name, monogram, colour) to `ClusterIdentity.known` in [`Catalog.swift`](Sources/HPCCore/Catalog.swift);
- add one profile (hosts, storage paths, partition roles) to [`ClusterProfile.swift`](Sources/AIREMonitorApp/ClusterProfile.swift) and append it to `ClusterCatalog.all`;
- add it to `KNOWN_CLUSTER_NAMES` and `KNOWN_CLUSTER_HOSTNAMES` in [`scripts/hpc_snapshot.py`](scripts/hpc_snapshot.py) and regenerate the fixtures with `python3 scripts/tests/test_snapshot.py --write-fixture` ([details](MACOS_APP.md#cluster-profiles-and-the-catalog)).

## Quick start

**Requirements:**
- macOS 14 or newer;
- the Xcode Command Line Tools (Swift 6);
- network access to the login hosts: on the University VPN or campus network, or through the `rash.leeds.ac.uk` jump host.

```bash
git clone https://github.com/Jarm1ng/aire-monitor.git
cd aire-monitor
./scripts/install_app.sh            # builds, installs "Leeds HPC Monitor" in /Applications, opens it
./scripts/run_desktop_widget.sh     # optional: the desktop widget (or Open Desktop Widget in the app)
```

The first build takes a few minutes. From then on, open **Leeds HPC Monitor** like any other app, from Launchpad, Spotlight or the Dock.
- **Keep the checkout.** The installed app runs its helpers and keeps its data in the checkout, so leave the checkout where it is.
- **Updating.** After a `git pull`, run `./scripts/install_app.sh` again. It replaces the app only when something changed. A running copy is asked to quit the normal way, so its quit prompt still protects running terminals and transfers.
- **Going back to an older build** works, with two things to know. An older build drops the settings it does not know (**Also while I'm away**, quiet hours, the retry wait) the next time it saves its settings, so after coming back, check them in Settings > Sessions (or with `scripts/hpc-session auto-connect`). And clusters you left signed in before going back count as no drop when you return: the app sees that another build ran here meanwhile, so it signs nothing in by itself because of them.
- **Install location.** Without write access to `/Applications` it installs into `~/Applications`. `HPC_INSTALL_DIR` picks another folder, and `--uninstall` removes the app.
- **Old Dock or login-item entries.** One pinned before installing still starts the old `.runtime/AIREMonitorApp.app`; replace it with the installed app.
- **Keychain prompt after rebuilds.** Each new build has to be allowed once to read the saved password: click **Allow now** (session bar or Settings > Sessions) and choose **Always Allow**. A self-signed code-signing certificate named `Leeds HPC Monitor Local` gives the app a stable designated requirement and a named Authority, but does not avoid this: without an Apple Team ID, Keychain ties access to each build ([details](MACOS_APP.md#build-and-run)).
- **For development**, `./scripts/run_macos_app.sh` builds and opens the app straight from `.runtime/` or, once installed, updates the installed copy and opens that, rebuilding only what changed.

Then click **Connect** in the session bar, at the bottom of the sidebar. The first time, the sign-in sheet opens:

1. Pick the route: **Direct (VPN)** on the VPN or campus network, **Via rash jump host** otherwise.
2. Enter your university username and password. With **Remember in Keychain** on (the default), the password is saved once a server has accepted it, never by a sign-in that only reused an open session.
3. Click **Connect** and approve the Duo pushes on your phone, one at a time. **Cancel** in the session bar stops them.

From then on Connect signs in with the saved password at once. The sheet comes back only when there is no saved password, or a cluster rejected it (it then says so); **Sign In with Another Account or Password…** in the session bar's **⋯** menu opens it at any time. The account, route, Duo option and saved password are also in **Settings > Account**.

## Signing in

| Route | Use it when | Duo approvals |
|---|---|---|
| **Direct (VPN)** | On the University VPN or campus network | One per cluster |
| **Via rash jump host** | Off-VPN | One for rash, then one per cluster. The rash session is shared and reused while it is healthy |

- **One account everywhere.** The same username and password work on rash, AIRE and Calder, and are stored as one macOS Keychain item.
- **Connect reuses, Reconnect… replaces.** Connect only signs in clusters that are not live. It reuses an SSH session that is still open, so there is no Duo push and terminals keep running. **Reconnect…** (in a cluster's status popover in the toolbar, its sidebar row's context menu and the session bar's menu) and **Renew All Sessions…** always ask first, then replace sessions with fresh sign-ins: one Duo push per session. The old session closes first, taking its open terminals with it, and a missed or declined push leaves that cluster signed out.
- **Switching route asks first.** Each route has its own SSH sessions, so switching closes the current ones. The app asks before that would end a live session, a running terminal or a file transfer.
- **Sessions survive restarts.** Quitting or relaunching the app does not sign you out. The app leaves a session open until 24 hours pass with nothing using it (refreshes, terminals and transfers all count). Sleep, a network change, an outage of about five minutes or the VPN ending can end it sooner (see [Sessions](#sessions-that-keep-up-with-a-laptop)). **Disconnect** closes it at once, asking first if terminals or file transfers would stop.
- **Wrong password, no retries.** A rejected or expired password cancels the queued sign-ins rather than repeating it, so the account is not pushed towards a lockout. A rejected saved password is never sent again.
- **Duo declined or timed out** is reported as exactly that: your password was accepted, and the saved password is kept. Connect again and approve the new push.
- **"Not allowed at this time" on Calder** means a busy login node refused the connection, not that the password was wrong. Wait a minute and connect again.

## Using the sessions from Terminal and Claude

While the app is signed in, your own `~/.ssh/config` aliases for AIRE and Calder (and rash, on the rash route) ride its sessions. `ssh aire`, `scp`, `rsync` and `ssh` from a Claude session need no password and no Duo. Any alias whose host and user match, and that has a `ControlPath`, works. An alias that your own live `ssh` session already holds is left alone, and is linked once that session ends.

For scripts and Claude sessions, `scripts/hpc-session` never prompts. With `--wait S` it waits up to S seconds for a down session to come back before it starts the command (the default, 0, gives up at once):

```bash
scripts/hpc-session status
```

```bash
scripts/hpc-session run calder --wait 1800 -- 'squeue --me'
```

It exits 75 when a session is down, or drops while the command runs (its output may then be incomplete); sign in again from the app and run it again. It uses the links the app keeps while **Share with Terminal and Claude sessions** is on, so with that off every session reads as down. From another directory, such as a Claude session in another project, call it by its full path in this checkout. `scripts/hpc-session help` lists every command (`status`, `check`, `wait`, `run`, `shell`, `reconnect`, `auto-connect`). `status` also shows what automatic sign-in will do next for each cluster, in the session bar's words. For a dropped cluster it suggests `hpc-session reconnect` only when the app would take the request; otherwise it says what only you can do (allow Keychain access, or sign in at the Mac).

`scripts/hpc-session reconnect [aire|calder] [--wait[=S]] [--now-in-quiet-hours]` asks the running app to sign a dropped session in again with its saved password. **It sends a Duo push to your phone.** It only signs in again what dropped, as it was: never a cluster you signed out, paused or switched off, or whose account, host or route you changed since. Run it, or let a Claude session run it, only when you ask for it and will approve the push, never automatically because an `ssh` failed. It works like pressing Connect: also during a retry wait, and while automatic sign-in is paused because pushes went unanswered. In quiet hours, and the 10 minutes before them, it is refused (you may be asleep), and the refusal says when they end. `--now-in-quiet-hours` lets it through: pass it only when you yourself have just asked for this sign-in, never from a script or an agent's own retry. It never overrides a "no": after a declined push, a cancelled sign-in or an unreadable record of earlier pushes it is refused until you sign in at the Mac. For several clusters it stops at the first sign-in that may have pushed without ending in a session. The command itself never sees your password, starts no `ssh` and touches no session. The app refuses it while another sign-in runs, more than once every 2 minutes, when it cannot read the saved password without a prompt or cannot save its record of pushes, and after one of its pushes went unanswered while automatic sign-in was paused (or the app quit during it), until you sign in yourself. Without `--wait`, exit 0 means the app took the request (a sign-in, and a Duo push, is on its way) or the session is already up; it does not mean the session is up yet. With `--wait` (default 600 s), 0 means every cluster asked for is up, and the command stops as soon as a sign-in ends without a session (a declined push, a rejected password, a timeout). It exits 75 when it was not done: refused (all or part of it), the app not running or not answering, a sign-in that ended without a session, or `--wait` giving up.

`scripts/hpc-session auto-connect` shows the automatic sign-in settings and whether it is armed. `auto-connect on|off`, `away on|off`, `quiet HH:MM HH:MM`, `quiet off` and `retry MINUTES` change them (a change that allows more pushes prints one "Now allowed: …" line saying what): the running app applies and saves them at once, and while it is not running they are written to `.runtime/preferences.json` for its next launch. Away mode always brings sharing with it. If the app runs but does not answer (an older build, or busy), nothing is changed: quit it, or use its Settings > Sessions.

No aliases yet? Copy the `Host` blocks you need from [`config/aire_ssh_config.example`](config/aire_ssh_config.example) into `~/.ssh/config` and fill in your username. Each has a `ControlPath`, so it rides the app's session while the app is signed in, and signs in on its own (password and Duo) when it is not.

## How it works

```mermaid
flowchart LR
    subgraph mac["Your Mac"]
        ui["Dashboard · menu bar · widget"]
        a["AIRE session"]
        c["Calder session"]
        t["ssh aire · hpc-session · Claude"]
        ui --- a
        ui --- c
        t -. "shared" .- a
        t -. "shared" .- c
    end
    a -- "SSH ControlMaster" --> aire["aire.leeds.ac.uk"]
    c -- "SSH ControlMaster" --> calder["calder.leeds.ac.uk"]
    a -. "off-VPN" .-> rash["rash.leeds.ac.uk"]
    c -. "off-VPN" .-> rash
    rash -. "jump" .-> aire
    rash -. "jump" .-> calder
    aire -. "your job's node" .-> gpu["nvidia-smi · cgroup"]
    calder -. "your job's node" .-> gpu
```

- **Signing in** starts one OpenSSH ControlMaster per cluster, answering the password and Duo once, or reuses one that is still open. Refreshes, terminals, file transfers and shared `ssh` commands all ride on that authenticated connection.
- **Every refresh** runs [`scripts/hpc_snapshot.py`](scripts/hpc_snapshot.py). It collects jobs, partitions, nodes and quotas in one read-only SSH round trip (rarely two) and returns JSON. Nothing is installed on the clusters.
- **Quotas** are the slowest part, so they are re-read only every 5 minutes, on a manual Refresh, and while the Storage tab is open.
- **Job usage** is sampled once a minute while you have a running job (see [the Jobs tour](#jobs-and-what-they-really-use)).
- **Local cache.** Snapshots, history and preferences are cached under `.runtime/`, so the last data stays on screen while offline.

## Privacy and safety

- **Background monitoring is read-only.** It never submits or cancels jobs or touches your data. With **Sample** on (the default) it also reaches the compute nodes of your running jobs once a minute, and a first visit to a node may add that node's host key to your cluster-side `~/.ssh/known_hosts`. Only the Terminal, the file manager and the confirmed **Cancel job** can change anything, and only when you act.
- **Your password stays out of files, logs and command lines.** It lives only in your Keychain. During sign-in it reaches the helper scripts on stdin. From there a cluster's ssh gets it through a private one-shot pipe, and on the rash route the expect helper types it at rash's ssh prompt. Every process the app starts gets an environment with any password variables removed.
- **Sharing never takes over a live session** that is not the app's, and removes the links it made once their sessions have ended (a drop does not remove them while its session still answers). `hpc-session` cannot prompt or dial a host on its own.
- **Local data stays local.** Snapshots and logs live in `.runtime/` (ignored by git) and SSH sockets in `~/.ssh/ctl/` (plus, while sharing is on, links at your aliases' `ControlPath`), outside the checkout.

Details: [SECURITY.md](SECURITY.md).

## Development

| Path | Contents |
|---|---|
| `Sources/AIREMonitorApp/` | The app. `ClusterProfile` defines the clusters, `ClusterSession` runs one cluster's lifecycle, and `AppModel` handles sign-in, sharing and coordination. `MonitorService` handles SSH and the collector. Then the views |
| `Sources/HPCCore/` | Shared by the app and the widget: snapshot schema, Slurm state and GPU rules, job usage, cluster identities |
| `Sources/AIREDesktopWidget/` | The standalone desktop widget |
| `scripts/` | The collector, the SSH login helpers (`hpc_*`), `hpc-session`, build, install and render scripts |
| `Tests/`, `scripts/tests/` | Swift unit and layout tests with collector fixtures; the collector's Python tests and the mock-ssh login harness |

```bash
scripts/test_all.sh                          # every suite plus a widget build, with a PASS/FAIL summary
Tests/AIREMonitorAppTests/run_tests.sh       # Swift unit and layout tests (swift-testing)
python3 scripts/tests/test_snapshot.py       # collector tests against local stubs
python3 scripts/tests/test_login_flow.py     # login scripts against a fake ssh
scripts/render_previews.sh                   # offscreen PNGs of every screen, into .runtime/previews
scripts/render_readme_images.sh              # the screenshots above, from demo data, into docs/images
```

None of the tests use the network, your Keychain or `~/.ssh`. On a Mac with only the Command Line Tools, plain `swift test` cannot find swift-testing, and since the macOS 27.2 tools (Swift 6.4) it also fails on SwiftTerm's Metal shader, so use the wrapper script. It adds the swift-testing paths and picks SwiftPM's native build system. When the SDK's SwiftUI needs a macro plugin the Command Line Tools lack, it also builds against an older bundled SDK (26.5), as the build scripts do. [CI](.github/workflows/tests.yml) runs `scripts/test_all.sh` on every pull request and every push to `main`. Architecture, the login protocol and the runtime layout are in [MACOS_APP.md](MACOS_APP.md).

## Upgrading from AIRE Monitor

The app was renamed but keeps its internal identifiers (bundle ID `local.aire.monitor`, Keychain service, `.aire-trash`), so your notification permission, saved password and window position carry over. On first launch it:
- moves the old AIRE cache into `.runtime/clusters/aire/`;
- migrates your connection settings;
- keeps using any AIRE session that is still running, and ends the old release's keepalive so that session can now close when idle.

## Documentation

- [App internals](MACOS_APP.md) · [Security](SECURITY.md) · [Snapshot collector](MONITORING_PROTOTYPE.md) · [Login-script tests](scripts/tests/README.md)
- Cluster guides: **AIRE** ([English](AIRE_SERVER_GUIDE_EN.md), [中文](AIRE_SERVER_GUIDE.md)) · **Calder** ([English](CALDER_SERVER_GUIDE_EN.md), [中文](CALDER_SERVER_GUIDE.md))
- Getting GPU jobs to start sooner: how priority, fair share and backfill work on both clusters, and what to do about them ([English](GPU_QUEUE_GUIDE_EN.md), [中文](GPU_QUEUE_GUIDE.md))

## License

MIT — see [LICENSE](LICENSE).
