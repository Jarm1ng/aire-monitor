# AIRE 服务器使用说明

本文档记录 AIRE 服务器的连接方式、Slurm 作业系统、分区资源、常用命令和推荐使用流程，方便后续使用者接手。

信息基于 2026-05-20 的只读检查结果整理；分区上限、调度配置、优先级和公平份额（fair share）的内容来自 2026-12-05 的只读检查（`scontrol`、`sacctmgr`、`sprio`、`sshare`、`sinfo`、`squeue`，没有提交作业），2026-12-15 复查时没有变化，文中都注明了日期。服务器资源状态、模块版本、分区限制和 QOS 策略可能会随管理员调整而变化，使用前建议用本文中的只读命令再确认一次。

## 1. 基本概况

AIRE 是通过 Slurm 调度系统使用的集群服务器。不要直接在登录节点长时间跑训练、评估、并行计算或大内存任务；正式计算应通过 `sbatch` 提交到计算节点。

推荐的 SSH 配置见 `config/aire_ssh_config.example`。把需要的 Host 块复制到 `~/.ssh/config`，并先创建控制套接字目录：

```bash
mkdir -m 700 ~/.ssh/ctl
```

其中 `aire` 别名是直连路线，需要连着大学 VPN（Ivanti）使用：

```sshconfig
Host aire
    HostName aire.leeds.ac.uk
    User <your-username>
    NumberOfPasswordPrompts 1
    ControlMaster auto
    ControlPersist 24h
    ControlPath ~/.ssh/ctl/aire-%C
```

不在 VPN 上时，改用经过跳板机 `rash.leeds.ac.uk` 的 `aire-jump` 别名（密码 + Duo 各验证两次：一次 rash，一次 AIRE）。完整的三个 Host 块（`aire`、`rash`、`aire-jump`，均使用 `~/.ssh/ctl/*-%C` 控制套接字和 `NumberOfPasswordPrompts 1`）见 `config/aire_ssh_config.example`。

已确认的远端信息：

```text
登录节点: login4.aire.lee.alces.network
用户: <your-username>
默认目录: /users/<your-username>
用户 scratch 根目录: 通常为 /mnt/scratch/<username>
```

对当前 SSH 配置里的 `<your-username>` 用户，scratch 根目录是 `/mnt/scratch/<your-username>`。不同用户或不同项目不应复用某个固定项目路径，应先确认自己的目录规划。

本文档中的 `<PROJECT_DIR>`、`<JOBID>`、`<project_name>` 是占位符，使用时需要替换成实际路径、作业号或项目名。

## 2. 登录服务器

从本地终端登录：

```bash
ssh aire
```

执行一次性只读命令：

```bash
ssh aire 'hostname; whoami; pwd; date'
```

如果连接失败，优先确认 VPN 是否在线，再查看详细输出：

```bash
ssh -vv aire
```

不在 VPN 上时，改用跳板机路线检查：

```bash
ssh rash 'hostname'
ssh aire-jump 'hostname'
```

这里 `rash` 是跳板机。因为当前 SSH 配置使用密码或 keyboard-interactive 认证，可能会提示输入 Leeds 账号密码或多因素认证。

## 3. 登录节点使用原则

登录节点适合做轻量操作：

- 编辑脚本
- 查看日志
- 提交 Slurm 作业
- 查看队列状态
- 少量文件管理
- 很短的小命令测试

不要在登录节点做这些事：

- 直接运行训练任务
- 长时间运行 Python 评估脚本
- 大规模数据预处理
- 多进程 CPU 任务
- GPU 任务
- 大内存任务

正式计算统一写成 `sbatch` 脚本提交。

## 4. 文件系统和目录建议

常见路径：

```text
/users/<username>
/mnt/scratch/<username>
```

`/users/<username>` 是 home 目录，适合放配置、轻量脚本、小文件。
`/mnt/scratch/<username>` 是用户 scratch 空间，适合放项目代码、数据、中间结果、模型输出、日志和检查点。

不同项目可以放在 scratch 下不同路径，例如：

```text
/mnt/scratch/<username>/projects/<project_name>
/mnt/scratch/<username>/<project_name>
/mnt/scratch/<username>/work/<project_name>
```

推荐每个项目内部保持类似结构：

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

建议：

- 大文件、训练数据、checkpoint、评估结果放 scratch。
- home 目录只放小文件和配置。
- 输出日志建议统一放到项目内 `logs/` 或 `reports/.../`。
- 作业脚本建议放 `jobs/` 或对应实验目录。
- 重要结果需要定期备份到本地或更稳定的存储。

查看磁盘空间：

```bash
df -h "$HOME"
df -h /mnt/scratch/"$USER"
du -sh <PROJECT_DIR>
```

## 5. Slurm 命令概览

已确认可用的 Slurm 命令：

```text
sbatch
srun
sinfo
squeue
sacct
```

常用命令：

```bash
# 查看分区概况
sinfo

# 用更清晰的格式查看分区、节点、GPU、CPU、内存
sinfo -o "%20P %8a %8D %10t %12G %8c %10m %20f"

# 查看自己的队列
squeue -u "$USER"

# 查看自己的队列，带时间限制和节点原因
squeue -u "$USER" -o "%.18i %.9P %.24j %.2t %.10M %.10l %.6D %R"

# 查看某个作业详细信息
scontrol show job <JOBID>

# 查看历史作业记录
sacct -j <JOBID> --format=JobID,JobName,Partition,State,Elapsed,Timelimit,AllocCPUS,ReqMem,NNodes,NodeList

# 取消作业。谨慎使用
scancel <JOBID>
```

## 6. 分区资源

2026-05-20 只读检查时看到的分区如下。

| 分区 | 用途 | 节点数量 | 单节点 CPU | 单节点内存 | GPU | 最长时间 |
| --- | --- | ---: | ---: | ---: | --- | --- |
| `nodes` | 默认 CPU 分区 | 52 | 168 | 约 755 GiB | 无 | 2 天 |
| `gpu` | GPU 作业 | 28 | 24 | 约 251 GiB | 每节点 3 张 L40S | 2 天 |
| `himem` | 高内存 CPU 作业 | 2 | 168 | 约 2.3 TiB | 无 | 2 天 |
| `teachingnodes` | 教学分区 | 11 | 168 | 约 755 GiB | 无 | 8 小时 |

默认分区是 `nodes`。GPU 作业必须显式指定 `--partition=gpu` 和 GPU 资源。

2026-12-05 只读检查（2026-12-15 复查未变）：四个分区的名字、节点数和最长时间与上表相同，都是 `State=UP`。各分区没有可用的默认时限（`DefaultTime` 显示为 `00:00:00`），每个作业都要写 `--time`。不写内存时按每核 1024 MB 给（`DefMemPerCPU=1024`），内存和 CPU 核一样是消耗性资源（第 6.5 节），所以内存也要写明。

### 6.1 CPU 分区 `nodes`

适合：

- CPU 训练或评估
- 数据预处理
- 多线程数值计算
- 不需要 GPU 的批处理任务

已看到配置：

```text
PartitionName=nodes
Nodes=node[001-052]
TotalNodes=52
TotalCPUs=8736
MaxTime=2-00:00:00
QoS=nodeslimits
```

QOS 限制检查结果：

```text
nodeslimits: cpu=1024,mem=4601G
```

2026-12-05 只读检查（2026-12-15 复查未变）：这个上限对每个用户、每个作业都生效（最多 1024 核、4601G 内存），带 `DenyOnLimit` 标志。

### 6.2 GPU 分区 `gpu`

适合：

- PyTorch / CUDA 训练
- GPU 推理
- GPU 加速评估

已看到配置：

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

单个 GPU 节点示例：

```text
NodeName=gpu001
CPUTot=24
RealMemory=256656M
Gres=gpu:l40s:3
```

QOS 限制检查结果：

```text
gpulimits: cpu=120,gres/gpu=15
```

2026-12-05 只读检查（2026-12-15 复查未变）确认和补充的规则：

- **上限**：`gpulimits` 对每个用户、每个作业都是最多 15 张 GPU、120 个 CPU 核，带 `DenyOnLimit` 标志，按 Slurm 的规则，单个作业超出上限时在提交时就被拒绝。GPU job array 的每个子任务都计入每用户的上限。
- **至少 1 张 GPU**：`gpulimits` 的 `MinTRES` 是 `gres/gpu=1`，提交到 `gpu` 分区的作业必须申请至少 1 张 GPU；纯 CPU 作业用 `nodes`。
- **每张 GPU 的份额**：一台节点有 24 核、256656M（约 251 GiB）内存和 3 张卡，摊到每张 GPU 是 8 核、约 84 GiB。CPU 和内存不要超过这个份额：超过份额的作业会让同一节点上其余的 GPU 没法用（核或内存先被占完），自己也只能等有那么多空闲核和内存的节点；低于份额的作业能放进更多节点。在 AIRE 上少申请 CPU 核还少扣公平份额（第 6.5 节）。
- **节点状态**：这两天 28 台节点里有 2 台 down（在长期的维护预约内）、1 台 drain，能用的 GPU 少于 84 张，以当时的 `sinfo` 为准。

提交 GPU 作业时常见资源写法：

```bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
#SBATCH --cpus-per-task=4
#SBATCH --mem=80G
```

如果需要多 GPU，例如单节点 2 张卡：

```bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:2
#SBATCH --cpus-per-task=8
#SBATCH --mem=160G
```

不要申请远超实际需要的 GPU、CPU 或内存，否则会增加排队时间，也会占用团队配额。

### 6.3 高内存分区 `himem`

适合：

- 超大矩阵
- 大规模数据预处理
- 大内存 CPU 推理或评估
- 普通 `nodes` 分区内存不够的任务

已看到配置：

```text
PartitionName=himem
Nodes=himem[01-02]
TotalNodes=2
TotalCPUs=336
MaxTime=2-00:00:00
```

单个 himem 节点示例：

```text
NodeName=himem01
CPUTot=168
RealMemory=2321256M
```

2026-12-05 只读检查（2026-12-15 复查未变）：分区 QOS 是 `himemlimits`，没有设置上限。

使用时显式指定：

```bash
#SBATCH --partition=himem
#SBATCH --cpus-per-task=32
#SBATCH --mem=500G
```

### 6.4 教学分区 `teachingnodes`

适合课程或教学账号相关任务。已看到最长运行时间为 8 小时：

```text
PartitionName=teachingnodes
MaxTime=08:00:00
QoS=teaching_qos
```

QOS 限制检查结果：

```text
teaching_qos:
  MaxWall=08:00:00
  MaxTRESPU=cpu=8
  MaxJobsPU=15
  MaxSubmitPU=30
```

如果不是教学任务，通常不使用这个分区。2026-12-05 只读检查（2026-12-15 复查未变）：这个分区的节点是 `node[042-052]`，只允许 `teaching` 账号（`AllowAccounts=teaching`）；其他三个分区则拒绝 `teaching` 账号（`DenyAccounts=teaching`）。

### 6.5 调度配置和优先级

2026-12-05 只读检查（`scontrol show config`、`scontrol show partition`、`sacctmgr show qos`、`sprio`、`sshare`），2026-12-15 复查未变。

| 配置项 | 值 | 含义 |
| --- | --- | --- |
| Slurm 版本、`ClusterName` | `24.05.3`、`aire.lee.alces.network` | AIRE 自己的控制器，和 Calder 是两套独立的调度器 |
| `SchedulerType` | `sched/backfill` | 启用 backfill（回填）调度 |
| `SchedulerParameters` | `bf_interval=60,bf_max_job_test=10000,bf_max_job_start=100,bf_window=2880,bf_continue` | backfill 每 60 秒一轮，向前规划 2880 分钟（48 小时，等于分区的最长时限） |
| `SelectTypeParameters` | `CR_CORE_MEMORY` | CPU 核和内存都是消耗性资源，同一节点可以同时运行多个作业 |
| `PreemptMode` | `OFF` | 没有抢占 |
| `AccountingStorageEnforce` | `associations,limits,qos` | 关联、限额和 QOS 上限都强制执行 |
| `EnforcePartLimits` | `ALL` | 提交时检查分区限制（如 48 小时），超出的作业被拒绝 |
| `MaxArraySize`、`MaxJobCount` | `10001`、`100000` | job array 最大编号为 10000；整个调度器同时保存的作业总数上限，不是每用户的限额 |
| `PriorityType` | `priority/multifactor` | 多因素优先级 |
| `PriorityWeightAge`、`PriorityWeightFairShare`、`PriorityWeightJobSize`、`PriorityWeightQOS` | `500`、`5000`、`10000`、`10000` | 等待时间、公平份额、作业规模和 QOS 四项的权重 |
| `PriorityWeightPartition`、`PriorityWeightAssoc` | `0` | 分区和关联因素没有权重 |
| `PriorityMaxAge` | `28-00:00:00` | 等待时间一项 28 天涨满 |
| `PriorityDecayHalfLife` | `7-00:00:00` | 用量每 7 天衰减一半 |
| `PriorityFavorSmall`、`PriorityFlags` | `No`、空 | 作业规模一项是作业越大分越高；没有设置标志，公平份额用 Slurm 默认的 Fair Tree 算法 |
| 分区的共同设置 | `OverSubscribe=NO`、`PriorityTier=1`，没有 `TRESBillingWeights` | 分区之间没有高低之分；没有计费权重，所以作业只按 CPU 核数计费（见下文） |
| QOS 的优先级 | `normal` 为 0、`funded_qos` 为 100（带 `NoDecay`）、`teaching_qos` 为 200 | 普通账号用的是 `normal`，QOS 一项得 0 分 |

**优先级怎么算。**

```text
优先级 = 500 × 等待时间 + 5000 × 公平份额 + 10000 × 作业规模 + 10000 × QOS
```

每一项的系数在 0 到 1 之间。普通账号的 QOS 是 `normal`，QOS 一项得 0 分，起作用的是前三项：

- **等待时间（age）**：28 天从 0 涨到 1，每天约 17.9 分。被挂起（hold）的、有依赖的、设了未来开始时间的作业不涨。
- **公平份额（fair share，Fair Tree 算法）**：按名次算，是你在所有用户关联中的名次除以关联总数（2026-12-05 AIRE 约 1,900 个，一个名次约值 2.6 分）。近期有用量的人全部排在没有用量的人之后；用量每 7 天衰减一半。
- **作业规模**：（节点数 ÷ 总节点数 + 核数 ÷ 总核数）÷ 2。单节点作业约 61 到 73 分，多申请几个核只多零点几分。

**公平份额扣什么。** 扣的是“分配到的计费量 × 实际运行时间”，按实际跑了多久算，不是按申请的时限。AIRE 的分区都没有计费权重，作业只按 CPU 核数计费，GPU 和内存不计。也就是说，**在 AIRE 上一个 GPU 作业花多少公平份额，只看它申请了多少个 CPU 核**：同样跑一小时，申请 8 核的 GPU 作业花的是申请 4 核的两倍。GPU 作业只申请用得上的核，花的公平份额就少。CPU 分区同样按核数计，所以在 AIRE 上跑大量 CPU 作业，会拉低自己 GPU 作业的排名。（用作业记录重算出的用量与 `sshare` 的数字相差在 1% 以内。）AIRE 和 Calder 的用量分开记账；Calder 的计费规则不同，见 [CALDER_SERVER_GUIDE.md](CALDER_SERVER_GUIDE.md) 第 7.4 节。

**backfill 和时限。** backfill 为计划内的每个作业预留整台节点，排在后面的作业只有能在某台节点最早一笔预留开始之前结束，才能现在就在那台节点上开始。时限写满 48 小时的作业没法这样插空；开始时间排不进 48 小时规划窗口的作业没有计划开始时间（`squeue --start` 显示 N/A）。怎样据此选时限、排队和管好公平份额，见 [GPU_QUEUE_GUIDE.md](GPU_QUEUE_GUIDE.md)；本文第 18 节和第 19.1 节有简要的建议和自查命令。

## 7. 模块环境

服务器使用 environment modules。已确认：

```bash
module --version
# Modules Release 5.3.0
```

查看模块：

```bash
module avail
module spider pytorch
module list
```

常见模块包括：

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

推荐在作业脚本中明确清空并加载模块：

```bash
module purge
module load pytorch/2.5.1
```

不要依赖交互 shell 里偶然加载过的模块。每个 `sbatch` 脚本都应该自包含地声明运行环境。

## 8. sbatch 脚本基本结构

一个作业脚本通常包含：

1. shebang
2. `#SBATCH` 资源声明
3. `set -euo pipefail`
4. 进入项目目录
5. 加载模块或激活环境
6. 设置环境变量
7. 执行实际命令

通用模板：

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

提交：

```bash
sbatch jobs/my_job.sbatch
```

查看：

```bash
squeue -u "$USER"
```

## 9. GPU 作业模板

适用于单卡 PyTorch 任务：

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

GPU 脚本中至少应包含类似资源声明：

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

## 10. CPU 作业模板

适用于普通 CPU 任务：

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

## 11. 高内存作业模板

适用于普通节点内存不够的任务：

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

## 12. 交互式调试

短时间调试可以用 `srun` 申请交互资源。不要在登录节点直接跑实际计算。

CPU 交互 shell：

```bash
srun --partition=nodes --time=00:30:00 --cpus-per-task=4 --mem=16G --pty bash
```

GPU 交互 shell：

```bash
srun --partition=gpu --gres=gpu:1 --time=00:30:00 --cpus-per-task=4 --mem=32G --pty bash
```

进入交互节点后再加载模块：

```bash
module purge
module load pytorch/2.5.1
python -c 'import torch; print(torch.cuda.is_available()); print(torch.cuda.get_device_name(0) if torch.cuda.is_available() else "no cuda")'
```

交互调试完成后退出 shell：

```bash
exit
```

## 13. 日志管理

推荐所有作业设置：

```bash
#SBATCH --output=<PROJECT_DIR>/logs/%x_%j.out
#SBATCH --error=<PROJECT_DIR>/logs/%x_%j.err
```

其中：

- `%x` 是 job name
- `%j` 是 job id

查看日志：

```bash
tail -n 100 logs/my_job_123456.out
tail -f logs/my_job_123456.out
tail -n 100 logs/my_job_123456.err
```

如果日志写在其他实验目录，也可以按 job id 查找：

```bash
find <PROJECT_DIR> -name "*<JOBID>*.out" -o -name "*<JOBID>*.err"
```

## 14. 检查现有作业

接手服务器时，不要假设当前没有任务在跑。先查看自己的作业：

```bash
squeue -u "$USER" -o "%.18i %.9P %.24j %.2t %.10M %.10l %.6D %R"
```

对某个作业查看详细信息：

```bash
scontrol show job <JOBID>
```

重点关注：

- `Partition`：作业跑在哪个分区。
- `NodeList` 和 `BatchHost`：实际运行节点。
- `ReqTRES` 和 `AllocTRES`：请求和分配的 CPU、内存、GPU。
- `Command`：提交的 sbatch 脚本。
- `WorkDir`：提交时的工作目录。
- `StdOut` 和 `StdErr`：标准输出和错误日志路径。

如果不是自己明确要管理的作业，不要取消或改动。

## 15. Python 和环境

系统默认 Python 检查结果：

```text
/usr/bin/python
/usr/bin/python3
Python 3.9.18
```

模块中还有：

```text
python/3.13.0
miniforge/24.7.1
pytorch/2.5.1
pixi/0.41.4
```

推荐方式：

- 优先沿用项目已有作业脚本中的模块和环境配置。
- 如果项目有自己的 conda、pixi 或 venv 环境，写在 `sbatch` 脚本中显式激活。
- 始终设置 `PYTHONPATH` 指向项目根目录，避免 import 找不到本地包。

常见环境变量：

```bash
export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
export PYTHONNOUSERSITE=1
export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"
```

## 16. 从本地同步文件

从本地传到服务器：

```bash
rsync -avP ./local_dir/ aire:<PROJECT_DIR>/local_dir/
```

从服务器拉回本地：

```bash
rsync -avP aire:<PROJECT_DIR>/reports/ ./reports/
```

同步单个文件：

```bash
scp my_script.py aire:<PROJECT_DIR>/tools/
scp aire:<PROJECT_DIR>/logs/job.out ./
```

建议：

- 大目录优先用 `rsync -avP`，可以断点续传。
- 不要频繁同步 `.git/`、缓存、临时文件、巨大 checkpoint。
- 可以使用 `--exclude` 排除无关文件。

示例：

```bash
rsync -avP \
  --exclude .git \
  --exclude __pycache__ \
  --exclude "*.pyc" \
  ./ \
  aire:<PROJECT_DIR>/
```

## 17. 推荐工作流

典型开发和运行流程：

1. 在本地或服务器项目目录中修改代码。
2. 准备 `sbatch` 脚本，明确分区、时间、CPU、内存、GPU 和日志路径。
3. 在登录节点提交：

   ```bash
   sbatch jobs/my_job.sbatch
   ```

4. 查看排队和运行状态：

   ```bash
   squeue -u "$USER"
   scontrol show job <JOBID>
   ```

5. 查看日志：

   ```bash
   tail -f logs/my_job_<JOBID>.out
   tail -f logs/my_job_<JOBID>.err
   ```

6. 任务结束后检查状态：

   ```bash
   sacct -j <JOBID> --format=JobID,JobName,State,ExitCode,Elapsed,MaxRSS,AllocCPUS,ReqMem
   ```

7. 把重要结果同步回本地或备份位置。

## 18. 资源申请建议

资源申请要从小到大逐步试：

- 快速 smoke test：`time=00:10:00`，小 CPU/GPU/内存。
- 正式小任务：按实际需要申请，例如 `gpu:1`, `cpus=4`, `mem=32G-80G`。
- 大任务：先根据小任务日志估算资源，再扩大。

GPU 作业建议：

- 单卡任务先申请 `--gres=gpu:1`。
- CPU 数量通常按 dataloader、预处理和 IO 需求设定，例如 4 或 8。
- 内存不确定时先看历史脚本。当前示例单卡任务申请了 80G。
- 多卡任务要确认代码真的支持多 GPU，否则申请多卡只会浪费资源。
- CPU 和内存不要超过每张 GPU 的份额（8 核、约 84 GiB，第 6.2 节）；每用户、每作业最多 15 张 GPU、120 核。
- AIRE 上 GPU 作业的公平份额只按 CPU 核数扣，GPU 和内存不计：只申请用得上的核，例如用 4 核就不要写 8 核（第 6.5 节）。

CPU 作业建议：

- 明确设置 `--cpus-per-task`。
- 对 NumPy、OpenMP、PyTorch CPU 任务设置 `OMP_NUM_THREADS`。
- 大内存任务不要盲目在 `nodes` 分区跑，必要时使用 `himem`。

时间建议：

- 分区最长时间不代表每个任务都应该申请最长时间。
- 时间申请越合理，越利于调度器安排。
- 如果任务会超过 2 天，需要改造为 checkpoint/resume 或拆分任务。
- 每个作业都要写 `--time`：各分区没有可用的默认时限（2026-12-05 只读检查）。
- 不要习惯性写满 48 小时。backfill 向前规划 48 小时，并为排在前面的每个作业预留整台节点；时限短的作业只要能在某台节点最早一笔预留开始之前结束，就可以提前在那里开始，写满 48 小时的作业没法这样插空，只能按优先级排到自己。开始时间排不进 48 小时窗口的作业连计划开始时间都没有（`squeue --start` 显示 N/A）。依据见第 6.5 节。
- 任务长短说不准时加上 `--time-min`：

  ```bash
  #SBATCH --time=12:00:00
  #SBATCH --time-min=02:00:00
  ```

  backfill 按较短的 `--time-min` 找空位，找到后把时限尽量放宽、最多到 `--time`。拿到的时限在作业开始时就定了，之后用户不能加长，所以程序要能随时保存进度。

排队中的作业：

- 想知道作业为什么还在排队，用第 19.1 节的三条只读命令：`squeue --start -u $USER`、`sprio -l -u $USER`、`sshare -l -U`。
- 要改排队中的作业，用 `scontrol update JobId=<JOBID> TimeLimit=<新时限>` 就地改（用户只能把时限改短），攒下的等待分保留。取消后重新提交、hold 再 release、改分区/QOS/账号都会把等待分清零。
- 让 GPU 作业少排队的完整方法（时限分档、选集群、按积压任务数排队、管好公平份额）见 [GPU_QUEUE_GUIDE.md](GPU_QUEUE_GUIDE.md)。

## 19. 常见问题排查

### 19.1 作业一直排队

查看原因：

```bash
squeue -u "$USER" -o "%.18i %.9P %.24j %.2t %.10M %.10l %.6D %R"
scontrol show job <JOBID>
squeue --start -u $USER       # 调度器给排队作业排的计划开始时间
sprio -l -u $USER             # 每个排队作业的优先级由哪几项组成
sshare -l -U                  # 自己的公平份额系数和衰减后的用量
```

后三条也是只读命令，读法（2026-12-05 只读检查，优先级的算法见第 6.5 节）：

- `squeue --start -u $USER`：backfill 已经排过的作业会显示计划开始时间，这只是当时的计划，会随队列变化；显示 N/A 表示开始时间排不进 48 小时的规划窗口，或者 backfill 还没有排到这个作业。
- `sprio -l -u $USER`：每个排队作业一行，`AGE`、`FAIRSHARE`、`JOBSIZE`、`QOS` 几列是各项加权后的分数，合起来就是 `PRIORITY`；和别人差在哪一列，就是哪一项在决定先后。
- `sshare -l -U`：只列自己的关联，`RawUsage` 是衰减后的用量，`FairShare` 是 0 到 1 的系数，越高排得越靠前。

常见原因：

- 请求 GPU 太多
- 请求内存太大
- 请求时间太长：写满 48 小时的作业没法被 backfill 插空（第 18 节）
- QOS 或账号配额限制
- 分区资源繁忙
- 节点维护
- 公平份额被近期的用量拉低：CPU 作业和 GPU 作业多申请的 CPU 核都算在内（第 6.5 节）
- CPU 或内存超过每张 GPU 的份额，放得下作业的节点变少（第 6.2 节）

处理时注意：要改排队中的作业（例如把时限改短），用 `scontrol update JobId=<JOBID> TimeLimit=<新时限>` 就地改，等待分保留；取消后重新提交、hold 再 release、改分区/QOS/账号都会把等待分清零。时限不要写满 48 小时，长短说不准时用 `--time-min`（第 18 节）。完整的方法见 [GPU_QUEUE_GUIDE.md](GPU_QUEUE_GUIDE.md)。

### 19.2 Python 找不到本地包

在脚本里设置：

```bash
PROJECT=<PROJECT_DIR>
cd "$PROJECT"
export PYTHONPATH="$PROJECT:${PYTHONPATH:-}"
```

### 19.3 CUDA 不可用

确认作业提交到了 GPU 分区并申请了 GPU：

```bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
```

在作业脚本中打印：

```bash
python - <<'PY'
import torch
print(torch.cuda.is_available())
print(torch.cuda.get_device_name(0) if torch.cuda.is_available() else "no cuda")
PY
```

### 19.4 作业 OOM 或被杀

检查：

```bash
sacct -j <JOBID> --format=JobID,State,ExitCode,Elapsed,MaxRSS,ReqMem,AllocCPUS
tail -n 200 <error-log>
```

处理：

- 增加 `--mem`
- 减小 batch size
- 减少 dataloader workers
- 分块处理数据
- 如果确实需要大内存，改用 `himem`

### 19.5 日志没有输出

检查：

- `#SBATCH --output` 路径是否存在
- `#SBATCH --error` 路径是否存在
- 作业是否还没开始运行
- 脚本是否在很早阶段失败

建议在脚本开头加：

```bash
echo "job_id=$SLURM_JOB_ID"
echo "node=$SLURMD_NODENAME"
echo "workdir=$(pwd)"
date
```

## 20. 只读检查命令清单

接手服务器时，可以先运行这些只读命令了解状态：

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

# 排队和优先级（2026-12-05 增补，读法见第 19.1 节）
sprio -l -u $USER
sshare -l -U
squeue --start -u $USER
scontrol show config | grep -E "^(Priority|Scheduler)"

module --version
module avail

df -h "$HOME"
df -h /mnt/scratch/"$USER"
```

## 21. 操作安全注意事项

谨慎操作：

- `rm -rf`
- `mv` 覆盖目录
- `rsync --delete`
- `scancel`
- 修改 `.bashrc`
- 修改共享环境
- 删除 `runs/`、`logs/`、`reports/`、`checkpoints/`

建议：

- 删除前先 `ls` 或 `find` 确认范围。
- 大规模删除前先移动到临时目录观察。
- 不确定的作业不要取消。
- 不确定的旧结果不要覆盖。
- 运行新实验时用新的 job name 和输出目录。

## 22. 最小可用 sbatch 示例

如果只是验证 Slurm 能否工作，可以提交一个很短的 CPU 作业：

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

提交前确保日志目录存在：

```bash
mkdir -p <PROJECT_DIR>/logs
sbatch hello_slurm.sbatch
```

## 23. 交接时应说明的信息

交接给新使用者时，建议同时说明：

- 账号和认证方式
- 是否有 VPN 或校园网络要求
- SSH 别名是否已经配置
- 项目实际路径
- 当前活跃作业
- 重要数据位置
- 重要 checkpoint 位置
- 常用 sbatch 脚本位置
- 使用的 Python/conda/pixi/module 环境
- 哪些目录可以清理，哪些不能动
- 结果同步和备份方式

## 24. 快速参考

```bash
# 登录
ssh aire

# 进入某个项目
cd <PROJECT_DIR>

# 分区
sinfo
sinfo -o "%20P %8a %8D %10t %12G %8c %10m"

# 提交
sbatch jobs/my_job.sbatch

# 查看自己的作业
squeue -u "$USER"

# 查看作业详情
scontrol show job <JOBID>

# 查看历史
sacct -j <JOBID>

# 查看模块
module avail
module load pytorch/2.5.1

# 查看日志
tail -f logs/<job_name>_<job_id>.out

# 取消作业，谨慎
scancel <JOBID>
```
