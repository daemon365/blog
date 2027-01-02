---
title: "从零设计一个 AI Agent 沙箱，深入理解容器镜像、运行时隔离与 Kubernetes"
date: 2027-01-01T14:30:00+08:00
description: "用同一个 Python 程序跑两次，沿着镜像解析、容器启动、Exec 和文件传输的调用链，看 KubeSandbox 如何在 Docker 与 Kubernetes 上管理同一个工作区，以及执行结果未知时该怎么办。"
versions: ["KubeSandbox f90d5362", "Kubernetes v1.36.1", "containerd v2.2.0", "Agent Sandbox v1.0.15"]
sources:
  - "https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/manager.go"
  - "https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/operations.go"
  - "https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/controllers/sandbox_controller.go"
tags: [kubernetes, docker, containerd, go, ai-agent, sandbox, 源码分析]
categories: [cloud]
image: "/images/ksb-sdk.png"
showToc: true
---

## 为什么要给 Agent 准备一个沙箱

让 Agent 帮我们改一个 Python 程序。它先跑了一遍，测试没过，改了一行，再跑一遍就过了。

两次执行会启动两个 Python 进程。第一遍写的文件，第二遍要能接着用。可要是另一个 Agent 也在改这个项目，两个任务又得分开，免得互相覆盖。

我在开发 [KubeSandbox](https://github.com/daemon365/kube-sandbox) 时，给每个任务单独准备了一个工作区。同一个任务可以反复执行命令，进程退出了，文件还在。任务结束，连同工作区一起回收。

![Agent 两次运行 main.py 的工作区变化](/images/ksb-agent.png)

我们用下面这个 `main.py` 试一下。20 个请求，前 19 个耗时从 1 到 19 ms，最后一个要 1000 ms。按 nearest rank 算，P95 是排好序的第 19 个数。

```python
import sys

samples = [*range(1, 20), 1000]
i = len(samples) * 95 // 100
p95 = sorted(samples)[i]
print(f"p95={p95}")
with open("runs.txt", "a") as f:
    print(p95, file=f)
if p95 != 19:
    print("expected 19", file=sys.stderr)
    sys.exit(2)
```

程序把 19 当成了数组下标，取出来的是第 20 个数。它会先把错误的结果写进文件，再用退出码 2 告诉我们测试失败了。

## 在同一个沙箱里跑两遍

用 Go 的 `exec.Command` 直接调 Python，程序就能读当前用户有权限看的文件，包括 kubeconfig。把 `cmd.Dir` 指到临时目录只改了工作目录。我们把 Python 放到容器里跑，单独挂载 `/workspace`，再给容器限制 CPU、内存和网络。

下面用 KubeSandbox 的 Docker 后端做实验。当前版本用来跑可信的开发任务。需要 Linux amd64、本机 Docker Engine（API v1.49，支持 runc、seccomp 和资源限制）、Go 1.26 和 Make。先在 KubeSandbox 仓库根目录把开头的代码保存为 `main.py`，下面的命令都在同一个 Bash 会话里执行。

```bash
make build
export KSB_HELPER="$PWD/bin/ksb-helper"
export PYTHON_IMAGE=docker.io/library/python@sha256:4ca8423dfe2f83e052f303093f7276642b5a493bec8dbb9bf57df3630ef4e115
```

这串摘要固定了 `python:3.13` 的一份 amd64 镜像。下面只创建一次沙箱。第一次执行预期返回 2，所以用 `|| rc=$?` 接住退出码，否则 `set -e` 会让脚本提前结束。

```bash
(
    set -eu
    dir=$(mktemp -d)
    cli=(./bin/ksb --backend docker)
    id=$("${cli[@]}" create --image "$PYTHON_IMAGE" --network none \
        --cpu 500m --memory 512Mi --ttl 10m -o id)
    trap '"${cli[@]}" delete "$id" >/dev/null' EXIT

    "${cli[@]}" cp main.py "$id:/workspace/main.py"
    rc=0
    "${cli[@]}" exec "$id" -- python main.py 2>"$dir/err" || rc=$?
    cat "$dir/err" >&2
    printf 'exit=%d\n' "$rc"
    test "$rc" -eq 2
    grep -qx 'expected 19' "$dir/err"

    sed 's|len(samples) \* 95 // 100|(len(samples) * 95 + 99) // 100 - 1|' \
        main.py >"$dir/fixed.py"
    "${cli[@]}" cp "$dir/fixed.py" "$id:/workspace/main.py"
    "${cli[@]}" exec "$id" -- python main.py
    "${cli[@]}" cp "$id:/workspace/runs.txt" "$dir/runs.txt"
    cat "$dir/runs.txt"
    printf '1000\n19\n' | cmp - "$dir/runs.txt"
)
```

预期输出如下，stdout 和 stderr 的显示顺序可能有差别。

```text
p95=1000
expected 19
exit=2
p95=19
1000
19
```

`sed` 在本机改了那行下标计算。先向上取整得到排名，再减一转成数组下标。只在原式后面减一，换成 21 个请求就又算错了。

看最后两行。我们只上传过两次脚本，从来没上传过 `runs.txt`。能读到两个数，说明第一遍写进去的文件还在。把第二次 Exec 换到一个刚建好的空沙箱里，最后就只会有 19，`cmp` 也会报错。

再试一个小改动。在第一次上传之前加上下面两行，然后再跑整段实验。

```bash
"${cli[@]}" exec "$id" -- python -c 'import os; os.environ["RUN"] = "first"'
"${cli[@]}" exec "$id" -- python -c 'import os; print(os.getenv("RUN"))'
```

第二个进程打印的是 `None`，上一个进程改过的环境变量没留下来。Agent 要把一次执行的结果交给下一次，写文件就很合适。像 `cd`、`export` 这样的操作，得跟依赖它们的命令放在同一个 Shell 里执行。

## docker pull 拉下来的是什么

`python:3.13` 里的 `3.13` 是 Tag，仓库维护者可以把它指到新版本。今天调试通过，明天换台机器拉取，Python 的补丁版本和系统库都可能变。

一个 Tag 还可以对应多个平台。比如这次的 `python:3.13` 指向一个 Index，里面分别列了 amd64、arm64 等平台的 Manifest。我们固定其中一份 Manifest 的摘要，就固定了它引用的配置和各层文件。节点上还得有这份镜像，或者能从仓库拉到它。

![OCI 索引、清单、配置和层的摘要关系](/images/ksb-oci.png)

我把这个镜像最后一层单独下载下来，只有 249 字节。压缩包和解压后的内容各算一次 SHA-256，结果如下。

```console
$ sha256sum layer.tar.gz
28622cd676d80785b1664316da3f4f318e8b29ad56da9d0750d54e3f35d2074c  layer.tar.gz
$ gzip -dc layer.tar.gz | sha256sum
66193d4b16963549979d3afaeb84b69b5b1f201cda670562b6a0b03352703762  -
$ gzip -dc layer.tar.gz | wc -c
5120
$ tar -tvzf layer.tar.gz | grep 'python ->'
lrwxrwxrwx 0/0               0 2026-12-19 13:36 usr/local/bin/python -> python3
```

第一个值是 Manifest 里记录的 Layer Digest，用来校验下载的文件。第二个是 Config 里记录的 DiffID，算的是解压后的 tar 数据。用不同的压缩级别重新压缩同一份 tar，第一个值可能会变，第二个保持不变。

这层里有 5 个软链接。我们执行 `python main.py` 用到的 `python` 就在这里，真正的解释器在前面的层里。容器启动时看到的是这些层合并后的文件系统。

用 OverlayFS 时，多个容器可以共用下面只读的镜像层，各自写自己的上层。执行 `docker run --rm` 又没挂卷，容器删掉，写到上层的文件也跟着没了。KubeSandbox 把根文件系统挂成只读，在 `/workspace` 单独挂一个可写卷。能不能找回 `runs.txt`，要看这个卷还在不在。

<details>
<summary>展开看拉取镜像、创建容器和启动进程的顺序</summary>

![从镜像引用到内容寻址的下载流程](/images/ksb-pull.png)

![Docker 创建容器到启动进程](/images/ksb-docker-start.png)

</details>

## 换一个运行时，有什么区别

同样一行 `open("runs.txt", "a")`，换一个运行时，处理它的内核就可能不同。

![runc、gVisor 与 Kata 的系统调用路径](/images/ksb-runtimes.png)

用 runc，Python 的系统调用直接进宿主机内核。Mount Namespace 决定能看到哪些挂载，文件权限决定能不能写。Cgroup 给这批进程限制资源，前面填的 `500m` 是半个 CPU 的配额，`512Mi` 是内存上限。

用 gVisor，应用的系统调用先交给 Sentry。Sentry 在用户态实现了很多 Linux 接口，减少应用直接接触宿主机内核的机会。选这个运行时要看程序实际用到了哪些接口。

比如沙箱准备好以后，我们要检查工作区能否安全地读写。helper 用 `openat2` 打开目录，限制路径不能越出工作区、跟随软链接或者跨挂载点。旧版 gVisor 的 amd64 系统调用表里缺少这个调用，Pod 可以 Ready，探针却会失败。换成普通的 `os.Open` 又丢了这些限制。这个问题只跑一句 `python -c pass` 看不出来。

<!-- TODO(作者): 补一句实际选择 -->

用 Kata，Python 跑在轻量虚拟机里，系统调用先由 Guest 内核处理。代价是要启动虚拟机，工作区文件也可能经过 virtio-fs。一个要安装几万个小文件的项目，文件共享方式对它影响很大。

## 在沙箱中执行一条命令

前面创建沙箱时，容器里一直跑着 `/ksb/helper serve`。它是 PID 1，负责回收孤儿进程、处理退出信号和租期。每次 Exec 再启动一个进程。第一遍 Python 退出，PID 1 还在，第二遍就可以接着跑。

假设改用 Kubernetes。在本机执行 `kubectl exec`，请求经 apiserver 转给 Pod 所在节点的 kubelet。kubelet 找到容器，让运行时准备 Exec 会话。containerd 通过 shim 在已有的容器环境里启动进程，把输入、输出接回来。

![kubectl exec 如何连接到目标进程](/images/ksb-exec.png)

现在就能解释一个现象。实验里选了 `--network none`，照样能传文件、执行 Python。Docker 客户端连的是宿主机的 Engine socket，进程的输入输出走 Exec 会话。Python 自己去连数据库才会用到容器的业务网络。拉镜像用的也是节点自己的网络。

Kubernetes 后端目前用 `backend-default`，要限制 Pod 出口，可以给沙箱所在的命名空间配 NetworkPolicy。先确认 CNI 会执行策略，再查有没有其他规则放行了同一批 Pod。只允许访问 PyPI 还是设计草案，当前 `policy.Baseline` 在两个后端都拒绝 `internet-only` 和 `allowlist`。

<details>
<summary>展开看控制连接和业务网络分别经过哪里</summary>

![控制连接与工作负载的出口网络](/images/ksb-network.png)

</details>

### 没有 Shell 和 tar，怎么上传 main.py

`kubectl cp` 要在容器里执行 tar。换成精简镜像，应用可以启动，传文件却报找不到 tar。给每个用户的镜像再装一套工具也麻烦。

KubeSandbox 把读写文件的代码编译成静态 Go 程序。Docker 直接挂进去，Kubernetes 用 InitContainer 把它放到共享卷，再只读挂到用户容器的 `/ksb`。上传时通过 Exec 启动 helper，文件内容从 stdin 传入。镜像里有 Python 就够跑这个实验了。

![两种后端注入 helper 的方式](/images/ksb-helper.png)

第二次上传要覆盖 `main.py`。假如先清空原文件，再往里写，中间断开连接，下次执行就可能读到半个脚本。helper 先在同一目录创建临时文件，写完校验长度和摘要，再用 `Renameat` 替换目标。另一个进程按名字打开时，要么读到旧版，要么读到完整的新版。

<details>
<summary>展开看文件内容、命令输出和退出码各走哪条通道</summary>

![上传、执行与下载过程中的数据流](/images/ksb-files.png)

</details>

### Python 退出了，Exec 成功了吗

第一遍的退出码是 2。用 Go SDK 调用，返回的 `err` 却可以是 `nil`。下面是创建和执行一次的代码片段，`src` 是开头的 Python 文件内容，省略了外层函数和结果处理。

```go
client := sandbox.New(sandbox.WithBackend("docker"), sandbox.WithHelper("./bin/ksb-helper"))
defer client.Close()
box, err := client.Create(ctx, sandbox.Options{
    Image: "python:3.13", CPU: "500m", Memory: "512Mi", TTL: 10 * time.Minute,
    Network: &sandbox.NetworkOptions{Mode: "none"},
})
if err != nil {
    return err
}
defer box.Delete(context.WithoutCancel(ctx))
if err := box.Files().Write(ctx, "/workspace/main.py", src); err != nil {
    return err
}
r, err := box.Exec(ctx, "python", "main.py")
if err != nil {
    return err
}
// 还要检查 r.OutputComplete、r.ExitCode 和 r.Signal
```

![KubeSandbox 的 SDK、Manager 与驱动](/images/ksb-sdk.png)

`box.Exec` 通过后端启动 helper，再由 helper 启动 Python。第一次执行的通信内容可以简化成这样。

```text
stdin   {"argv":["python","main.py"],"timeoutSeconds":60}
stdout  p95=1000
stderr  {"exitCode":2,"stdoutBytes":9,"stderrBytes":12}
        expected 19
```

helper 正常退出，外层退出码是 0。它把 Python 的退出码 2 和两路输出的长度放到响应头里。SDK 收齐输出并核对状态后，才把 `OutputComplete` 设成 true。调用方可以把 `expected 19` 和退出码交给 Agent 改代码。

命令卡住时，helper 会按超时限制结束进程组，stdout 和 stderr 合计最多收 8 MiB。另开会话的进程可能已经离开原进程组，所以还需要给整个沙箱设租期，最后清理容器。

## 在 Kubernetes 上创建 Pod

把上面的实验搬到 Kubernetes，工作区可以用 `emptyDir`。下面是 Pod 配置中和文件有关的部分，省略镜像、参数、安全上下文和卷定义。

```yaml
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  initContainers:
  - name: install-helper
  containers:
  - name: workload
    command: ["/ksb/helper"]
    workingDir: /workspace
    volumeMounts:
    - {name: ksb-tools, mountPath: /ksb, readOnly: true}
    - {name: workspace, mountPath: /workspace}
    - {name: temp, mountPath: /tmp}
```

这里的 `/workspace` 用内存型 `emptyDir`，文件也占内存额度。容器在原 Pod 内重启，卷还在。Pod 删了再建，即使名字相同，也是一个新的工作区。

所以 SDK 创建沙箱时会记下 Pod UID、Container ID、启动时间和重启次数。下一次 Exec 之前再核对一遍。Pod UID 变了能发现同名替换，UID 没变但容器重启过，进程状态也已经丢了。KubeSandbox 遇到这两种情况都会拒绝沿用旧绑定。

<details>
<summary>展开看 Pod 启动和沙箱状态变化</summary>

![Pod 从提交到容器进程启动](/images/ksb-pod.png)

![沙箱状态与操作前提](/images/ksb-lifecycle.png)

</details>

### 客户端退出后谁来回收

直接创建 Pod 的方式够简单，但客户端崩了，`defer` 和 Shell 的 `trap` 都可能没机会执行。给 Pod 设 `activeDeadlineSeconds` 可以限制运行时间，结束后还要有程序删除留下的对象。单独使用 CLI 或 SDK 时，可以先用 `ksb gc --dry-run` 看有哪些实例到期。

集群里装了 Kubernetes SIG 的 Agent Sandbox 控制器，还可以把到期时间写进 Sandbox 对象。控制器会不断检查实际状态，到期后按配置清理 Pod、Service 等资源。KubeSandbox 的 `sig` 驱动使用这条路径，默认的 `pod` 驱动直接管理 Pod。

如果创建环境很慢，可以额外部署预热池。它先准备一批空闲实例，收到 Claim 后再分配。我看这部分实现时，关心的是两个 Claim 同时选中同一个实例的情况。控制器带着 `resourceVersion` 更新 Sandbox 的归属，后写入的一方会遇到冲突，得重新读取和选择。当前 `sig` 驱动直接创建 Sandbox，还没接入预热池。

<details>
<summary>展开看 Sandbox、Pod 和预热池的关系</summary>

![Agent Sandbox 资源归属与引用](/images/ksb-sig.png)

![Sandbox 控制器如何协调 Pod](/images/ksb-reconcile.png)

![Warm Pool 分配和补位](/images/ksb-pool.png)

</details>

## 响应丢了怎么办

再看第一遍 Python。假设 `runs.txt` 已经追加了一行 1000，回传退出码时连接断了。Agent 只拿到一个错误，直接重跑，文件里就可能多一行。

| 控制端拿到的结果 | 下一步 |
| --- | --- |
| 输出完整，退出码 2，stderr 是 `expected 19` | 修正代码，在同一工作区再跑 |
| 输出完整，退出码 0 | 下载文件，核对两次执行的结果 |
| 已发出命令，结果是 `OutcomeUnknown` | 停止重放，核对这次操作已经产生的结果 |

KubeSandbox 对结果未知的执行会尝试回收整个沙箱。工作区可能已经跟着删了。如果程序做的是提交订单，回收容器也撤不回订单。这种操作要在发请求前就准备好业务请求 ID，断线后用这个 ID 查订单。

## 总结

两次都用同一份镜像，`runs.txt` 里却只剩 19，我会先看工作区有没有换过。要是多了一行 1000，就查第一次执行后有没有重试。最难处理的正是程序已经改了数据，控制端却不知道它执行到了哪一步。

现在几个客户端共用本机状态目录，操作同一个沙箱时会拿同一把文件锁。换成两台各自保存状态的控制端，一台还在等 Exec 返回，另一台已经准备回收沙箱。这时谁有权删掉这个实例？
