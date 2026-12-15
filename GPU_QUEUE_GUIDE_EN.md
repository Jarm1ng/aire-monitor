# Getting GPU jobs to start sooner (AIRE and Calder)

How an ordinary user, with no administrator rights, can spend less time in the GPU queue. 中文版：[GPU_QUEUE_GUIDE.md](GPU_QUEUE_GUIDE.md).

It rests on two things: the scheduler configuration read from both clusters' login nodes on 2026-12-05 with read-only commands (no job was submitted; unchanged when checked again on 2026-12-15), and the Slurm documentation. Cluster settings change, so check them with the commands in section 6 before relying on a number. For each cluster's details see [AIRE_SERVER_GUIDE_EN.md](AIRE_SERVER_GUIDE_EN.md) and [CALDER_SERVER_GUIDE_EN.md](CALDER_SERVER_GUIDE_EN.md).

## 1. In short

A GPU job that waits a long time is often not waiting because the cluster is full. Three things cause most of the wait, and all three are yours to change:

1. **The time limit is too long.** A job that asks for 48 hours cannot be fitted into a gap by the scheduler; it can only wait its turn in priority order.
2. **Other work spent the fair share.** CPU jobs and unneeded CPU cores draw on the same fair share that ranks your GPU jobs.
3. **The way of queueing wastes waiting time.** Cancelling and resubmitting, or holding and releasing, resets the age a job has built up; a placeholder job that starts and finds nothing to do has queued for nothing.

## 2. The ideas

### 2.1 Two mechanisms decide when a job starts

- **Priority order.** When resources free up, they go to the highest-priority job that fits.
- **Backfill.** The scheduler plans the pending jobs in priority order and reserves **whole nodes** for each job ahead, even one that needs a single GPU. A job further back can start now on a node only if it ends before that node's first reservation begins.

So a job with a short limit has two ways to start; a job with a long limit has one.

### 2.2 For an ordinary user only two terms of the priority matter

Both clusters use the same formula:

```
priority = 500 × age + 5000 × fair share + 10000 × job size + 10000 × QOS
```

| Term | How it is worked out | What it means for a one-node GPU job |
| --- | --- | --- |
| Age | Reaches its maximum after 28 days: about 17.9 points a day | Dependable, but a held job, a dependent job or one with a future begin time does not gain it |
| Fair share | By rank: your rank among all users divided by their number; everyone with usage ranks below everyone without; usage halves every 7 days | One rank is worth about 2.6 points (AIRE) or 3.5 points (Calder) |
| Job size | More nodes and cores give more | A one-node job gets a few dozen points; extra cores add fractions of a point, so it is not worth chasing |
| QOS | The default `normal` QOS gives 0 | Nothing you can raise |

Active users sit close together, so **a few dozen points decide who goes first**. One day of waiting equals five to seven fair-share ranks.

### 2.3 A job whose limit equals the backfill window cannot be fitted in

The scheduler plans 48 hours ahead, and the partitions' longest limit is also 48 hours. A job that asks for all 48 can start early only on a node with no reservation anywhere in that window, which hardly ever happens; a job whose start falls beyond the window gets no planned start at all (`squeue --start` shows N/A). The shorter the limit, the more gaps a job can use. Near a maintenance window, only jobs that can finish before it begins are started.

### 2.4 Fair share is charged for billing × time actually run

It is the time run that counts, not the limit asked for. The two clusters keep separate accounts and bill differently:

| Cluster | How its GPU partition bills | What follows |
| --- | --- | --- |
| AIRE | By CPU cores only; GPUs and memory are not billed | A GPU job that asks for 8 cores costs twice the fair share of one that asks for 4 |
| Calder | 16 per GPU; cores and memory are not billed | One H200-hour costs as much as 16 core-hours on the CPU partition |

CPU partitions bill by cores. So a large amount of CPU work on a cluster directly lowers the rank of your GPU jobs on that cluster.

## 3. The two clusters' rules (measured 2026-12-05)

| | AIRE (`gpu`) | Calder (`calder-gpu-hopper`) |
| --- | --- | --- |
| GPUs | 28 nodes × 3 L40S | 7 nodes × 8 H200 |
| Share per GPU | 8 cores, about 84 GiB | 16 cores, about 179 GiB |
| Longest limit | 2 days | 2 days, at most 2 nodes per job |
| Per-user cap | 15 GPUs, 120 cores | 16 GPUs, 256 cores |
| Backfill | A pass every 60 s, planning 48 hours ahead | The same |
| Preemption | None | None in practice |

When nodes are down or reserved, fewer GPUs than the total are open to ordinary users.

## 4. The method

### 4.1 Shape: make the job easy to place

**Choose the time limit in tiers by what the work needs, never the full 48 hours.**

| What the work needs | Suggested request |
| --- | --- |
| A few hours | `--time=04:00:00` |
| A batch of tasks of mixed length | `--time=12:00:00 --time-min=02:00:00` |
| Some ten to twenty hours | `--time=24:00:00 --time-min=04:00:00` |
| Training longer than 24 hours | Checkpoint, and run it as segments of 12 to 24 hours |

What `--time-min` does: the scheduler looks for a gap using the shorter limit and, once it finds one, extends the limit as far as it can without touching other jobs' reservations, up to `--time`. The limit granted is fixed when the job starts and cannot be raised afterwards. So the program must be able to save its progress at the end of any segment, or look at the time left before it takes on another task:

```bash
squeue -h -j "$SLURM_JOB_ID" -o %L
```

**Stay within the per-GPU share of cores and memory.** A job that takes more leaves the node's other GPUs unusable and can itself start only where that much is free; a job that takes less fits on more nodes. On AIRE fewer cores also means less fair share spent.

### 4.2 Place: go where the job starts first

Estimate the wait on each cluster from read-only queries alone:

```
work ahead of me = Σ over pending jobs that have a higher priority and can be scheduled now (GPUs × time limit)
expected wait    ≈ work ahead of me ÷ GPUs open to ordinary users × a correction factor
```

Jobs usually end early, so 0.5 is a cautious correction factor. It is a rough figure: a newcomer with a full fair share goes straight to the front.

Not predicting at all is simpler. The Home directory is shared between the two clusters, so keep the task queue there and let jobs on both clusters take tasks from the same queue: whichever cluster gets a GPU first does the work. No task is computed twice and nothing on the other cluster has to be cancelled.

### 4.3 Pace: queue as many jobs as the backlog needs

With placeholder jobs that take tasks from a queue, keep their number in step with the work:

```
every few minutes:
  backlog = tasks in the queue that nobody has taken
  target  = min( ceil(backlog ÷ tasks one job is expected to finish), per-user cap − jobs running )
  fewer pending jobs than the target: submit more (limits in tiers, as in 4.1)
  more pending jobs than the target, and the backlog is 0: withdraw the surplus, newest first
```

Three rules go with it:

- **Change a pending job in place with `scontrol update JobId=<JOBID> TimeLimit=…`.** Its age is kept. A user may lower a limit, not raise it.
- **Do not cancel and resubmit, hold and release, or change the partition, QOS or account.** Each of these resets the age.
- **A job with nothing to do exits at once.** Holding an idle GPU spends fair share and breaks the clusters' usage rules.

In a job array only the first 20 tasks get a future reservation, and every task has the same limit; submit separate jobs to mix limits.

### 4.4 Look after the fair share

- Put CPU-heavy work on the cluster where you do not need GPUs at the time, or first check that those jobs really use the cores they ask for.
- On AIRE, give a GPU job only the cores it uses.
- Fair share comes back by decay alone: usage halves every 7 days, and administrators do not adjust it because jobs are waiting.

## 5. What not to do

- Hold a GPU idle, or run a fake load on it.
- Ask for extra nodes or cores for the job-size term: it adds little, costs fair share and leaves other GPUs idle.
- Submit the same task to both clusters and let both copies run.
- Use the GPUs on the login nodes to get round the queue.
- Count on `--nice` or `scontrol top`: the first can only lower your own priority, the second is not open to ordinary users.
- Compare job shapes with `sbatch --test-only`: on these two clusters it returns the same estimate whatever the time limit.

## 6. Commands to check for yourself (all read-only)

```bash
sprio -l -u $USER                 # what each of my pending jobs' priority is made of
sshare -l -U                      # my fair-share factor and decayed usage
squeue --start -u $USER           # the scheduler's planned start for my jobs; N/A means outside the planning window
squeue -p <partition> -t PD --sort=-p -o "%.10i %.8Q %.12l %.6D %b %r"   # the queue in priority order
scontrol show config | grep -E "^(Priority|Scheduler)"                    # priority weights and backfill parameters
scontrol show partition <partition>   # limits, defaults, billing weights
sacctmgr show qos format=name,priority,maxtrespu,maxtres,mintres,flags    # per-user caps
sacct -u $USER -S now-7days -X -o JobID,Partition,Timelimit,Elapsed,State # limit asked for against time run
```

In Leeds HPC Monitor the same information is here:

- A pending job's inspector shows the parts of its priority and one sentence about them, under "Scheduling".
- The toolbar's status popover shows the fair-share factor.
- The Capacity page lists maintenance and reservation windows under its title and marks reserved nodes on the node map.
- "Finished · last 24 h" at the foot of the Jobs page lets you compare each job's limit with the time it ran.

## 7. References

- Slurm: [multifactor priority](https://slurm.schedmd.com/priority_multifactor.html), [scheduling configuration and backfill](https://slurm.schedmd.com/sched_config.html), [Fair Tree](https://slurm.schedmd.com/fair_tree.html), [sbatch](https://slurm.schedmd.com/sbatch.html), [reservations](https://slurm.schedmd.com/reservations.html), [job arrays](https://slurm.schedmd.com/job_array.html)
- Leeds: [Calder jobs and limits](https://arcdocs.leeds.ac.uk/calder/usage/jobs.html), [Calder job priority](https://arcdocs.leeds.ac.uk/calder/usage/job_priority.html)
- Research on predicting queue waits: [Brown et al., ARCHER2 and Cirrus](https://arxiv.org/abs/2204.13543), which also finds that Slurm's own start estimates are mostly too late
