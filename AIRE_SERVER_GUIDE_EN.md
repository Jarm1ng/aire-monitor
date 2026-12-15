# AIRE Server User Guide

This document summarizes how to connect to the AIRE cluster, how to use Slurm, what the main partitions provide, and what conventions are recommended for day-to-day work. It is intended as a handover guide for future users.

The information below is based on read-only checks made on 2026-05-20. What it says about partition caps, the scheduler configuration, priority and fair share comes from a read-only check on 2026-12-05 (`scontrol`, `sacctmgr`, `sprio`, `sshare`, `sinfo`, `squeue`; no job was submitted), was unchanged when read again on 2026-12-15, and is dated where it appears. Cluster resources, module versions, partition limits, and QOS rules can change, so users should re-check the current state with the read-only commands listed in this guide.

## 1. Overview

AIRE is a Slurm-managed HPC cluster. Long-running training, evaluation, parallel CPU work, GPU jobs, and memory-heavy workloads should not be run directly on login nodes. Production work should be submitted through `sbatch`.

The recommended SSH configuration is in `config/aire_ssh_config.example`. Copy the Host blocks you need into `~/.ssh/config`, and create the control-socket directory first:

```bash
mkdir -m 700 ~/.ssh/ctl
```

The `aire` alias is the direct route and requires the University VPN (Ivanti):

```sshconfig
Host aire
    HostName aire.leeds.ac.uk
    User <your-username>
    NumberOfPasswordPrompts 1
    ControlMaster auto
    ControlPersist 24h
    ControlPath ~/.ssh/ctl/aire-%C
```

When off the VPN, use the `aire-jump` alias instead, which routes through the `rash.leeds.ac.uk` jump host (password + Duo twice: once for rash, once for AIRE). The full set of Host blocks (`aire`, `rash`, `aire-jump`, all using `~/.ssh/ctl/*-%C` control sockets and `NumberOfPasswordPrompts 1`) is in `config/aire_ssh_config.example`.

Confirmed remote information:

```text
Login node: login4.aire.lee.alces.network
User: <your-username>
Default home: /users/<your-username>
User scratch root: usually /mnt/scratch/<username>
```

For the current SSH user `<your-username>`, the scratch root is `/mnt/scratch/<your-username>`. Do not treat any single project path as a server-wide default; each project may live in a different location.

In this document, `<PROJECT_DIR>`, `<JOBID>`, and `<project_name>` are placeholders. Replace them with the actual project path, Slurm job id, or project name.

## 2. Connecting

Log in from a local terminal:

```bash
ssh aire
```

Run a one-off read-only command:

```bash
ssh aire 'hostname; whoami; pwd; date'
```

If the connection fails, first confirm the VPN is connected, then inspect the verbose output:

```bash
ssh -vv aire
```

When off the VPN, use the jump-host route instead:

```bash
ssh rash 'hostname'
ssh aire-jump 'hostname'
```

Here `rash` is the jump host. The SSH configuration uses password or keyboard-interactive authentication, so it may prompt for a Leeds password or multi-factor authentication.

## 3. Login Node Rules

Login nodes are for lightweight work:

- Editing scripts
- Inspecting logs
- Submitting Slurm jobs
- Checking queue status
- Small file operations
- Very short test commands

Do not use login nodes for:

- Training jobs
- Long Python evaluation scripts
- Large data preprocessing
- Multi-process CPU workloads
- GPU workloads
- High-memory workloads

Write compute work as `sbatch` scripts and submit it to Slurm.

## 4. Filesystems and Project Layout

Common paths:

```text
/users/<username>
/mnt/scratch/<username>
```

`/users/<username>` is the home directory. Use it for configuration, small scripts, and small files.

`/mnt/scratch/<username>` is user scratch space. Use it for project code, datasets, intermediate outputs, model outputs, logs, and checkpoints.

Projects can be placed under different scratch paths, for example:

```text
/mnt/scratch/<username>/projects/<project_name>
/mnt/scratch/<username>/<project_name>
/mnt/scratch/<username>/work/<project_name>
```

A useful project structure is:

```text
<PROJECT_DIR>
├── checkpoints
├── configs
├── data
├── jobs
├── logs
├── reports
├── runs
├── src
├── tests
└── tools
```

Recommendations:

- Put large files, datasets, checkpoints, and evaluation outputs on scratch.
- Keep home for small files and configuration.
- Put logs under `logs/` or a project-specific experiment directory.
- Put Slurm scripts under `jobs/` or next to the experiment they run.
- Back up important results to local storage or another durable location.

Check disk usage:

```bash
df -h "$HOME"
df -h /mnt/scratch/"$USER"
du -sh <PROJECT_DIR>
```

## 5. Slurm Command Reference

Confirmed Slurm commands:

```text
sbatch
srun
sinfo
squeue
sacct
```

Common commands:

```bash
# Partition overview
sinfo

# More detailed partition, node, GPU, CPU, and memory view
sinfo -o "%20P %8a %8D %10t %12G %8c %10m %20f"

# Your jobs
squeue -u "$USER"

# Your jobs with time limits and pending/running reasons
squeue -u "$USER" -o "%.18i %.9P %.24j %.2t %.10M %.10l %.6D %R"

# Detailed job information
scontrol show job <JOBID>

# Historical accounting for a job
sacct -j <JOBID> --format=JobID,JobName,Partition,State,Elapsed,Timelimit,AllocCPUS,ReqMem,NNodes,NodeList

# Cancel a job. Use carefully
scancel <JOBID>
```

## 6. Partitions

Partition information observed on 2026-05-20:

| Partition | Purpose | Nodes | CPUs per node | Memory per node | GPU | Max time |
| --- | --- | ---: | ---: | ---: | --- | --- |
| `nodes` | Default CPU partition | 52 | 168 | about 755 GiB | none | 2 days |
| `gpu` | GPU jobs | 28 | 24 | about 251 GiB | 3 L40S per node | 2 days |
| `himem` | High-memory CPU jobs | 2 | 168 | about 2.3 TiB | none | 2 days |
| `teachingnodes` | Teaching workloads | 11 | 168 | about 755 GiB | none | 8 hours |

The default partition is `nodes`. GPU jobs must explicitly request the `gpu` partition and GPU resources.

Observed on 2026-12-05 (unchanged on 2026-12-15): the four partitions have the same names, node counts and maximum times as in the table, and all are `State=UP`. No partition has a usable default time limit (`DefaultTime` shows `00:00:00`), so every job must set `--time`. A job that does not state memory gets 1024 MB per core (`DefMemPerCPU=1024`), and memory is a consumed resource like cores (section 6.5), so state memory too.

### 6.1 CPU Partition: `nodes`

Use for:

- CPU training or evaluation
- Data preprocessing
- Multi-threaded numerical work
- Batch jobs that do not need GPUs

Observed configuration:

```text
PartitionName=nodes
Nodes=node[001-052]
TotalNodes=52
TotalCPUs=8736
MaxTime=2-00:00:00
QoS=nodeslimits
```

Observed QOS limit:

```text
nodeslimits: cpu=1024,mem=4601G
```

Observed on 2026-12-05 (unchanged on 2026-12-15): the limit applies per user and per job (at most 1024 cores and 4601G of memory), with the `DenyOnLimit` flag.

### 6.2 GPU Partition: `gpu`

Use for:

- PyTorch / CUDA training
- GPU inference
- GPU-accelerated evaluation

Observed configuration:

```text
PartitionName=gpu
Nodes=gpu[001-028]
TotalNodes=28
TotalCPUs=672
Total GPUs=84
Per-node GRES=gpu:l40s:3
MaxTime=2-00:00:00
QoS=gpulimits
```

Example single GPU node shape:

```text
NodeName=gpu001
CPUTot=24
RealMemory=256656M
Gres=gpu:l40s:3
```

Observed QOS limit:

```text
gpulimits: cpu=120,gres/gpu=15
```

Rules confirmed and added by the check on 2026-12-05 (unchanged on 2026-12-15):

- **Caps:** `gpulimits` allows at most 15 GPUs and 120 CPU cores per user and per job. It carries the `DenyOnLimit` flag, so by Slurm's rules a single job over the cap is rejected at submission. Each task of a GPU job array counts towards the per-user cap.
- **At least one GPU:** the `MinTRES` of `gpulimits` is `gres/gpu=1`, so a job sent to the `gpu` partition must ask for at least one GPU. Send CPU-only work to `nodes`.
- **Proportional share per GPU:** a node has 24 cores, 256656M (about 251 GiB) of memory and 3 GPUs, so one GPU's share is 8 cores and about 84 GiB. Stay within it: a job that takes more leaves the node's other GPUs unusable (the cores or the memory run out first) and can itself start only where that much is free, while a job that asks for less fits on more nodes. On AIRE fewer cores also means less fair share spent (section 6.5).
- **Node states:** on those two days 2 of the 28 nodes were down (inside long-running maintenance reservations) and 1 was drained, so fewer than 84 GPUs were usable. Check `sinfo` at the time.

Typical single-GPU request:

```bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
#SBATCH --cpus-per-task=4
#SBATCH --mem=80G
```

Example two-GPU single-node request:

```bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:2
#SBATCH --cpus-per-task=8
#SBATCH --mem=160G
```

Do not request more GPU, CPU, or memory than needed. Oversized requests increase queue time and consume quota.

### 6.3 High-Memory Partition: `himem`

Use for:

- Very large matrices
- Large-scale data preprocessing
- Memory-heavy CPU inference or evaluation
- Jobs that do not fit in regular `nodes` memory

Observed configuration:

```text
PartitionName=himem
Nodes=himem[01-02]
TotalNodes=2
TotalCPUs=336
MaxTime=2-00:00:00
```

Example high-memory node shape:

```text
NodeName=himem01
CPUTot=168
RealMemory=2321256M
```

Observed on 2026-12-05 (unchanged on 2026-12-15): the partition QOS is `himemlimits`, which sets no limits.

Example request:

```bash
#SBATCH --partition=himem
#SBATCH --cpus-per-task=32
#SBATCH --mem=500G
```

### 6.4 Teaching Partition: `teachingnodes`

Use for teaching-related workloads. The observed maximum runtime is 8 hours:

```text
PartitionName=teachingnodes
MaxTime=08:00:00
QoS=teaching_qos
```

Observed QOS limit:

```text
teaching_qos:
  MaxWall=08:00:00
  MaxTRESPU=cpu=8
  MaxJobsPU=15
  MaxSubmitPU=30
```

If the work is not teaching-related, this partition is usually not the right choice. Observed on 2026-12-05 (unchanged on 2026-12-15): its nodes are `node[042-052]` and it admits only the `teaching` account (`AllowAccounts=teaching`); the other three partitions refuse that account (`DenyAccounts=teaching`).

### 6.5 Scheduler Configuration and Priority

Observed on 2026-12-05 with `scontrol show config`, `scontrol show partition`, `sacctmgr show qos`, `sprio` and `sshare`; unchanged on 2026-12-15.

| Setting | Value | Meaning |
| --- | --- | --- |
| Slurm version, `ClusterName` | `24.05.3`, `aire.lee.alces.network` | AIRE's own controller; AIRE and Calder are two separate schedulers |
| `SchedulerType` | `sched/backfill` | Backfill scheduling is on |
| `SchedulerParameters` | `bf_interval=60,bf_max_job_test=10000,bf_max_job_start=100,bf_window=2880,bf_continue` | A backfill pass every 60 s, planning 2880 minutes ahead (48 hours, the same as the partitions' maximum time) |
| `SelectTypeParameters` | `CR_CORE_MEMORY` | Cores and memory are both consumed resources; several jobs can share a node |
| `PreemptMode` | `OFF` | No preemption |
| `AccountingStorageEnforce` | `associations,limits,qos` | Association, limit and QOS caps are all enforced |
| `EnforcePartLimits` | `ALL` | Partition limits (such as 48 hours) are checked at submission, and a job over them is rejected |
| `MaxArraySize`, `MaxJobCount` | `10001`, `100000` | The highest array index is 10000; the second is the number of jobs the whole scheduler keeps at once, not a per-user limit |
| `PriorityType` | `priority/multifactor` | Multifactor priority |
| `PriorityWeightAge`, `PriorityWeightFairShare`, `PriorityWeightJobSize`, `PriorityWeightQOS` | `500`, `5000`, `10000`, `10000` | The weights of the age, fair-share, job-size and QOS terms |
| `PriorityWeightPartition`, `PriorityWeightAssoc` | `0` | The partition and association factors carry no weight |
| `PriorityMaxAge` | `28-00:00:00` | The age term reaches its maximum after 28 days |
| `PriorityDecayHalfLife` | `7-00:00:00` | Usage halves every 7 days |
| `PriorityFavorSmall`, `PriorityFlags` | `No`, empty | The job-size term gives more to larger jobs; with no flags set, fair share uses Slurm's default Fair Tree algorithm |
| Common to all partitions | `OverSubscribe=NO`, `PriorityTier=1`, no `TRESBillingWeights` | No partition ranks above another; with no billing weights a job is billed by its CPU cores only (see below) |
| QOS priorities | `normal` 0, `funded_qos` 100 (with `NoDecay`), `teaching_qos` 200 | An ordinary account uses `normal`, so its QOS term gives 0 |

**How priority is computed.**

```text
priority = 500 × age + 5000 × fair share + 10000 × job size + 10000 × QOS
```

Each factor runs from 0 to 1. An ordinary account's QOS is `normal`, so the QOS term gives 0 and three terms remain:

- **Age:** rises from 0 to 1 over 28 days, about 17.9 points a day. A held job, a dependent job and a job with a future begin time do not gain it.
- **Fair share (Fair Tree):** it goes by rank: your rank among all user associations divided by their number (about 1,900 on AIRE on 2026-12-05, so one rank is worth about 2.6 points). Everyone with recent usage ranks below everyone without. Usage halves every 7 days.
- **Job size:** (nodes ÷ total nodes + cores ÷ total cores) ÷ 2. A one-node job gets about 61 to 73 points, and extra cores add fractions of a point.

**What fair share is charged.** Allocated billing × time actually run, not the time limit asked for. AIRE's partitions have no billing weights, so a job is billed by its CPU cores only; GPUs and memory cost nothing. In other words, **on AIRE what a GPU job costs in fair share depends only on how many CPU cores it asks for**: for the same hour, a GPU job with 8 cores costs twice as much as one with 4. A GPU job that asks only for the cores it uses costs less. The CPU partitions bill by cores too, so a large amount of CPU work on AIRE lowers the rank of your own GPU jobs. (Usage recomputed from job records came within 1 % of what `sshare` reports.) AIRE and Calder account usage separately, and Calder bills differently: see section 7.4 of [CALDER_SERVER_GUIDE_EN.md](CALDER_SERVER_GUIDE_EN.md).

**Backfill and time limits.** Backfill reserves whole nodes for every job it plans, so a job further back can start now on a node only if it ends before that node's first reservation begins. A job that asks for the full 48 hours cannot be fitted in that way, and a job whose start lies beyond the 48-hour planning window gets no planned start (`squeue --start` shows N/A). How to choose time limits, queue and look after fair share on that basis is in [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md); sections 18 and 19.1 of this guide give short advice and the commands to check for yourself.

## 7. Environment Modules

AIRE uses environment modules:

```bash
module --version
# Modules Release 5.3.0
```

Inspect modules:

```bash
module avail
module spider pytorch
module list
```

Common modules observed:

```text
cuda/12.4.1
cuda/12.6.2
gcc/13.2.0
gcc/14.2.0
python/3.13.0
miniforge/24.7.1
pytorch/2.5.1
pixi/0.41.4
apptainer/1.3.6
openmpi/5.0.6
```

In job scripts, explicitly clear and load modules:

```bash
module purge
module load pytorch/2.5.1
```

Do not rely on modules loaded in an interactive shell. Each `sbatch` script should define its own runtime environment.

## 8. Basic `sbatch` Structure

A job script usually contains:

1. Shebang
2. `#SBATCH` resource declarations
3. `set -euo pipefail`
4. Change into the project directory
5. Load modules or activate the environment
6. Set environment variables
7. Run the actual command

Generic template:

```bash
#!/bin/bash
#SBATCH --job-name=my_job
#SBATCH --partition=nodes
#SBATCH --time=02:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -euo pipefail

PROJECT=<PROJECT_DIR>
cd "$PROJECT"

module purge
module load pytorch/2.5.1

export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1

python tools/my_script.py
```

Submit:

```bash
sbatch jobs/my_job.sbatch
```

Check:

```bash
squeue -u "$USER"
```

## 9. GPU Job Template

Single-GPU PyTorch template:

```bash
#!/bin/bash
#SBATCH --job-name=gpu_eval
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
#SBATCH --time=10:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=80G
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -euo pipefail

PROJECT=<PROJECT_DIR>
cd "$PROJECT"

module purge
module load pytorch/2.5.1

export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1

python - <<'PY'
import torch
print("cuda_available", torch.cuda.is_available())
if torch.cuda.is_available():
    print("device", torch.cuda.get_device_name(0))
PY

python tools/<your_gpu_script>.py --device cuda
```

At minimum, a GPU job should include resource declarations similar to:

```bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
#SBATCH --time=10:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=80G
module purge
module load pytorch/2.5.1
export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1
```

## 10. CPU Job Template

Template for a regular CPU job:

```bash
#!/bin/bash
#SBATCH --job-name=cpu_job
#SBATCH --partition=nodes
#SBATCH --time=04:00:00
#SBATCH --cpus-per-task=16
#SBATCH --mem=64G
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -euo pipefail

PROJECT=<PROJECT_DIR>
cd "$PROJECT"

module purge
module load pytorch/2.5.1

export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1
export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"

python tools/<your_cpu_script>.py
```

## 11. High-Memory Job Template

Template for jobs that need more memory than a regular CPU node:

```bash
#!/bin/bash
#SBATCH --job-name=himem_job
#SBATCH --partition=himem
#SBATCH --time=08:00:00
#SBATCH --cpus-per-task=32
#SBATCH --mem=500G
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -euo pipefail

PROJECT=<PROJECT_DIR>
cd "$PROJECT"

module purge
module load pytorch/2.5.1

export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1
export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"

python tools/<your_large_memory_script>.py
```

## 12. Interactive Debugging

For short debugging sessions, request interactive resources with `srun`. Do not run real compute work directly on the login node.

CPU interactive shell:

```bash
srun --partition=nodes --time=00:30:00 --cpus-per-task=4 --mem=16G --pty bash
```

GPU interactive shell:

```bash
srun --partition=gpu --gres=gpu:1 --time=00:30:00 --cpus-per-task=4 --mem=32G --pty bash
```

After entering the interactive node:

```bash
module purge
module load pytorch/2.5.1
python -c 'import torch; print(torch.cuda.is_available()); print(torch.cuda.get_device_name(0) if torch.cuda.is_available() else "no cuda")'
```

Exit when done:

```bash
exit
```

## 13. Logs

Recommended log declarations:

```bash
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err
```

Where:

- `%x` is the Slurm job name
- `%j` is the Slurm job id

Inspect logs:

```bash
tail -n 100 logs/my_job_123456.out
tail -f logs/my_job_123456.out
tail -n 100 logs/my_job_123456.err
```

If logs are stored in another experiment directory, search by job id:

```bash
find <PROJECT_DIR> -name "*<JOBID>*.out" -o -name "*<JOBID>*.err"
```

## 14. Checking Existing Jobs

When taking over the account, do not assume there are no active jobs. Check your queue first:

```bash
squeue -u "$USER" -o "%.18i %.9P %.24j %.2t %.10M %.10l %.6D %R"
```

Inspect a specific job:

```bash
scontrol show job <JOBID>
```

Pay attention to:

- `Partition`: which partition the job is using.
- `NodeList` and `BatchHost`: where the job is running.
- `ReqTRES` and `AllocTRES`: requested and allocated CPU, memory, and GPU resources.
- `Command`: submitted sbatch script.
- `WorkDir`: working directory at submission time.
- `StdOut` and `StdErr`: standard output and error log paths.

Do not cancel or modify jobs unless you are explicitly responsible for them.

## 15. Python and Runtime Environments

Observed system Python:

```text
/usr/bin/python
/usr/bin/python3
Python 3.9.18
```

Additional relevant modules:

```text
python/3.13.0
miniforge/24.7.1
pytorch/2.5.1
pixi/0.41.4
```

Recommendations:

- Prefer the module and environment setup already used by the project.
- If the project uses conda, pixi, or venv, activate it explicitly in the `sbatch` script.
- Set `PYTHONPATH` to the project root if local package imports need it.

Common environment variables:

```bash
export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1
export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"
```

## 16. Syncing Files

Local to server:

```bash
rsync -avP ./local_dir/ aire:<PROJECT_DIR>/local_dir/
```

Server to local:

```bash
rsync -avP aire:<PROJECT_DIR>/reports/ ./reports/
```

Single files:

```bash
scp my_script.py aire:<PROJECT_DIR>/tools/
scp aire:<PROJECT_DIR>/logs/job.out ./
```

Recommendations:

- Use `rsync -avP` for large directories because it can resume transfers.
- Avoid syncing `.git/`, cache directories, temporary files, and large checkpoints unless needed.
- Use `--exclude` for irrelevant files.

Example:

```bash
rsync -avP \
  --exclude .git \
  --exclude __pycache__ \
  --exclude "*.pyc" \
  ./ \
  aire:<PROJECT_DIR>/
```

## 17. Recommended Workflow

Typical workflow:

1. Edit code locally or inside the project directory on the server.
2. Prepare an `sbatch` script with explicit partition, time, CPU, memory, GPU, and log paths.
3. Submit from the login node:

   ```bash
   sbatch jobs/my_job.sbatch
   ```

4. Check queue and status:

   ```bash
   squeue -u "$USER"
   scontrol show job <JOBID>
   ```

5. Inspect logs:

   ```bash
   tail -f logs/my_job_<JOBID>.out
   tail -f logs/my_job_<JOBID>.err
   ```

6. Check final accounting:

   ```bash
   sacct -j <JOBID> --format=JobID,JobName,State,ExitCode,Elapsed,MaxRSS,AllocCPUS,ReqMem
   ```

7. Sync important results back to local storage or another backup location.

## 18. Resource Request Guidance

Start small and scale up:

- Smoke test: `time=00:10:00`, small CPU/GPU/memory.
- Regular small job: request what is actually needed, for example `gpu:1`, `cpus=4`, `mem=32G-80G`.
- Large job: estimate from smaller runs before increasing resources.

GPU guidance:

- Start with `--gres=gpu:1`.
- Choose CPUs based on dataloading, preprocessing, and IO needs, often 4 or 8.
- If memory is uncertain, start from similar previous jobs.
- Only request multiple GPUs if the code actually supports multi-GPU execution.
- Keep cores and memory within the share of one GPU (8 cores, about 84 GiB, section 6.2); the cap is 15 GPUs and 120 cores per user and per job.
- On AIRE a GPU job is charged fair share by its CPU cores only, not by GPUs or memory: ask only for the cores it uses, for example 4 rather than 8 (section 6.5).

CPU guidance:

- Set `--cpus-per-task` explicitly.
- For NumPy, OpenMP, or PyTorch CPU workloads, set `OMP_NUM_THREADS`.
- Use `himem` for genuinely memory-heavy jobs instead of over-requesting on `nodes`.

Time guidance:

- The partition max time is not a target.
- Request a realistic runtime to help the scheduler.
- If the job needs more than 2 days, add checkpoint/resume or split it into smaller jobs.
- Every job must set `--time`: no partition has a usable default time limit (observed 2026-12-05).
- Do not ask for the full 48 hours out of habit. Backfill plans 48 hours ahead and reserves whole nodes for every job ahead of yours. A job with a short limit can start early on a node if it ends before that node's first reservation begins; a job that asks for all 48 hours cannot be fitted in that way and can only wait its turn in priority order. A job whose start lies beyond the 48-hour window gets no planned start at all (`squeue --start` shows N/A). Section 6.5 has the basis.
- When you cannot tell how long the work takes, add `--time-min`:

  ```bash
  #SBATCH --time=12:00:00
  #SBATCH --time-min=02:00:00
  ```

  Backfill looks for a gap using the shorter `--time-min` and then extends the limit as far as it can, up to `--time`. The limit granted is fixed when the job starts and a user cannot raise it afterwards, so the program must be able to save its progress at any time.

Pending jobs:

- To see why a job is still waiting, use the three read-only commands of section 19.1: `squeue --start -u $USER`, `sprio -l -u $USER` and `sshare -l -U`.
- To change a pending job, edit it in place with `scontrol update JobId=<JOBID> TimeLimit=<new limit>` (a user may only lower the limit); the age it has built up is kept. Cancelling and resubmitting, holding and releasing, or changing the partition, QOS or account all reset the age.
- The full method for getting GPU jobs to start sooner (time limits in tiers, choosing a cluster, queueing to match the backlog, looking after fair share) is in [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md).

## 19. Troubleshooting

### 19.1 Job Stays Pending

Check the reason:

```bash
squeue -u "$USER" -o "%.18i %.9P %.24j %.2t %.10M %.10l %.6D %R"
scontrol show job <JOBID>
squeue --start -u $USER       # the scheduler's planned start for your pending jobs
sprio -l -u $USER             # what each pending job's priority is made of
sshare -l -U                  # your fair-share factor and decayed usage
```

The last three are read-only too. How to read them (observed 2026-12-05; section 6.5 explains how priority is computed):

- `squeue --start -u $USER`: a job that backfill has already planned shows a start time. It is the plan of the moment and changes as the queue changes. N/A means the start does not fit in the 48-hour planning window, or backfill has not reached the job yet.
- `sprio -l -u $USER`: one line per pending job. The `AGE`, `FAIRSHARE`, `JOBSIZE` and `QOS` columns are the weighted terms that add up to `PRIORITY`; the column where you trail other jobs is the term that decides the order.
- `sshare -l -U`: your own associations only. `RawUsage` is your decayed usage, and `FairShare` is a factor from 0 to 1; the higher it is, the further forward you rank.

Common reasons:

- Too many GPUs requested
- Too much memory requested
- Runtime request is too long: a job that asks for the full 48 hours cannot be fitted in by backfill (section 18)
- QOS or account limits
- Busy partition
- Nodes under maintenance
- Fair share lowered by recent usage, which includes CPU jobs and the unneeded CPU cores of GPU jobs (section 6.5)
- More cores or memory than the share of one GPU, which leaves fewer nodes the job fits on (section 6.2)

When you act on it: to change a pending job (lowering its time limit, say), edit it in place with `scontrol update JobId=<JOBID> TimeLimit=<new limit>`, which keeps its age; cancelling and resubmitting, holding and releasing, or changing the partition, QOS or account all reset the age. Do not ask for the full 48 hours, and use `--time-min` when the length is uncertain (section 18). The full method is in [GPU_QUEUE_GUIDE_EN.md](GPU_QUEUE_GUIDE_EN.md).

### 19.2 Python Cannot Import Local Packages

Set the project root:

```bash
PROJECT=<PROJECT_DIR>
cd "$PROJECT"
export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
```

### 19.3 CUDA Is Not Available

Make sure the job is on the GPU partition and requests a GPU:

```bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
```

Print CUDA status inside the job:

```bash
python - <<'PY'
import torch
print(torch.cuda.is_available())
print(torch.cuda.get_device_name(0) if torch.cuda.is_available() else "no cuda")
PY
```

### 19.4 Job OOMs or Gets Killed

Check accounting and error logs:

```bash
sacct -j <JOBID> --format=JobID,State,ExitCode,Elapsed,MaxRSS,ReqMem,AllocCPUS
tail -n 200 <error-log>
```

Possible fixes:

- Increase `--mem`
- Reduce batch size
- Reduce dataloader workers
- Process data in chunks
- Move to `himem` if the memory need is real

### 19.5 No Logs Are Written

Check:

- Does the `#SBATCH --output` directory exist?
- Does the `#SBATCH --error` directory exist?
- Has the job actually started?
- Did the script fail before writing anything?

Useful header:

```bash
echo "job_id=$SLURM_JOB_ID"
echo "node=$SLURMD_NODENAME"
echo "workdir=$(pwd)"
date
```

## 20. Read-Only Inspection Checklist

Run these commands when taking over or checking the server state:

```bash
hostname -f
whoami
pwd
date

command -v sbatch
command -v srun
command -v sinfo
command -v squeue
command -v sacct

sinfo -o "%20P %8a %8D %10t %12G %8c %10m %20f"
sinfo -s -o "%20P %8a %8l %8D %10t %12G %8c %10m"

scontrol show partition nodes
scontrol show partition gpu
scontrol show partition himem
scontrol show partition teachingnodes

squeue -u "$USER" -o "%.18i %.9P %.24j %.2t %.10M %.10l %.6D %R"

# Queue and priority (added 2026-12-05; section 19.1 says how to read them)
sprio -l -u $USER
sshare -l -U
squeue --start -u $USER
scontrol show config | grep -E "^(Priority|Scheduler)"

module --version
module avail

df -h "$HOME"
df -h /mnt/scratch/"$USER"
```

## 21. Safety Notes

Use extra care with:

- `rm -rf`
- `mv` over existing directories
- `rsync --delete`
- `scancel`
- Editing `.bashrc`
- Modifying shared environments
- Deleting `runs/`, `logs/`, `reports/`, or `checkpoints/`

Recommendations:

- Run `ls` or `find` before deleting.
- For large cleanup, move files to a temporary location first.
- Do not cancel jobs you do not understand.
- Do not overwrite old results unless you know they are disposable.
- Use new job names and new output directories for new experiments.

## 22. Minimal `sbatch` Test

For a quick Slurm sanity check, submit a short CPU job:

```bash
#!/bin/bash
#SBATCH --job-name=hello_slurm
#SBATCH --partition=nodes
#SBATCH --time=00:05:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=1G
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err

set -euo pipefail

echo "job_id=$SLURM_JOB_ID"
echo "node=$SLURMD_NODENAME"
hostname
date
```

Before submitting, ensure the log directory exists:

```bash
mkdir -p <PROJECT_DIR>/logs
sbatch hello_slurm.sbatch
```

## 23. Handover Checklist

When handing this server over to another user, document:

- Account and authentication method
- VPN or campus network requirements
- Whether the SSH alias is configured
- Actual project paths
- Currently active jobs
- Important data locations
- Important checkpoint locations
- Common sbatch script locations
- Python, conda, pixi, venv, or module setup
- Which directories are safe to clean
- Result syncing and backup workflow

## 24. Quick Reference

```bash
# Login
ssh aire

# Enter a project
cd <PROJECT_DIR>

# Partitions
sinfo
sinfo -o "%20P %8a %8D %10t %12G %8c %10m"

# Submit
sbatch jobs/my_job.sbatch

# Your jobs
squeue -u "$USER"

# Job details
scontrol show job <JOBID>

# History
sacct -j <JOBID>

# Modules
module avail
module load pytorch/2.5.1

# Logs
tail -f logs/<job_name>_<job_id>.out

# Cancel, carefully
scancel <JOBID>
```
