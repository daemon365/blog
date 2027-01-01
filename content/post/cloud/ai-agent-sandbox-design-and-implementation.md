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

假设我们写了一个统计接口耗时的程序，一共 20 个请求，前 19 个请求的耗时分别是 1 到 19 ms，最后一个请求耗时 1000 ms。按 nearest rank 的算法，P95 应该是第 19 个数，程序算出来却是 1000。

现在把下面的 `main.py` 交给一个 Coding Agent，让它帮我们改一下。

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

程序把排好序的最后一个数取出来了。数组下标从 0 开始，非空数组里的第 `ceil(n × 95 / 100)` 个数，对应的下标是 `(n * 95 + 99) // 100 - 1`。直接在原来的下标上减一也能过这个用例，换成 21 个请求就又错了。

平时让 Agent 改代码，我们一般会让它先跑一遍，把问题复现出来，改完再跑测试。碰到有第三方依赖的项目，可能还得安装依赖、编译、启动服务。模型返回的是函数调用，执行这些操作的还是我们自己的程序。

在 Go 里直接调 `exec.Command("python", "main.py")`，Python 就跑在宿主机上。即使改了 `cmd.Dir`，它照样能读当前用户有权限访问的 kubeconfig，也能连内网的数据库。测试如果一直跑不完，我们还得限制它占用的内存，清理它启动的子进程。

最简单的办法是每次都 `docker run --rm`。我在上面的 Python 代码里特意往 `runs.txt` 追加了一行。没挂卷的话，第一遍写的文件跟着容器一起删了，第二遍又从空文件开始写，等容器退出，连这份文件也拿不到了。挂一个宿主机目录可以保留文件，目录的权限、并发修改和清理又得在宿主机上处理。

这两个 Python 进程只要能读写同一个目录就行了。我们可以在任务开始时创建一个沙箱，每次执行命令都在里面起一个新进程。另一个任务即使用同一个镜像，也单独给它一份工作区。

![Agent 两次运行 main.py 的工作区变化](/images/ksb-agent.png)

我在开发 [KubeSandbox](https://github.com/daemon365/kube-sandbox) 时，把创建环境、执行命令、读写文件这几件事放进了 Go SDK。下面这段代码里，`src` 就是前面的源文件，外层函数返回 `error`。先省略处理输出和清理失败的代码。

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

第一遍 Python 的退出码是 2，`err` 可以是 `nil`。反过来，Python 已经往文件里追加了 1000，传回结果时连接断了，`err` 就不为空了。调用方如果一看到错误就重试，文件里可能多出一行。

沙箱可以用容器或者虚拟机来做，还要限制任务能执行的操作、访问的资源和环境保留的时间。当前 KubeSandbox 是给可信任务用的开发版，只支持 Linux amd64 工作负载。默认网络可能连到内网。

SDK 用的依赖以 [KubeSandbox f90d5362 的 go.mod](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/go.mod) 为准，主要看 distribution/reference v0.6.0、go-containerregistry v0.22.1 和 client-go v0.36.1。服务端选用 Kubernetes v1.36.1、Moby v28.5.2 和 containerd v2.2.0。

## 从 python:3.13 开始

### 冒号前面的一定是镜像名吗

传给 `client.Create` 的 `Options.Image` 是 `python:3.13`。如果按 `:` 分割，正好能拿到镜像名和 Tag。换成 `registry.example.com:5000/team/app:v1`，就分成了三段，后面再带上 `@sha256:...`，摘要里也有冒号。

`registry.example.com:5000` 是 Registry 的地址，服务可以监听非默认端口。`team/app` 是 Repository 的路径，通常把 `team` 叫做 Namespace，可以有多级，跟 Kubernetes 的 Namespace 没有关系。`v1` 是这个仓库下的 Tag。`@` 后面是 Digest，由算法名和编码后的摘要组成。

用 [distribution/reference](https://github.com/distribution/reference/blob/ff14fafe2236e51c2894ac07d4bdfc778e96d682/normalize.go) 里的 `ParseDockerRef` 解析一下。表里的 `D` 代指完整的 64 位十六进制 SHA-256 值。

| 输入 | 返回值的字符串形式 |
| --- | --- |
| `python:3.13` | `docker.io/library/python:3.13` |
| `nginx` | `docker.io/library/nginx:latest` |
| `ghcr.io/example/app:v1` | `ghcr.io/example/app:v1` |
| `registry.example.com:5000/team/app:v1` | `registry.example.com:5000/team/app:v1` |
| `repository@sha256:D` | `docker.io/library/repository@sha256:D` |
| `python:3.13@sha256:D` | `docker.io/library/python@sha256:D` |

### Parse、ParseNormalizedNamed 和 ParseDockerRef

以 `nginx` 为例，分别看一下这三个函数的返回值。单独写 Go 程序解析带 SHA-256 的引用时，记得引入 `_ "crypto/sha256"` 注册算法。

[reference.go](https://github.com/distribution/reference/blob/ff14fafe2236e51c2894ac07d4bdfc778e96d682/reference.go#L186-L232) 中的 `Parse` 调用 `ReferenceRegexp.FindStringSubmatch`。这个正则是在 [regexp.go](https://github.com/distribution/reference/blob/ff14fafe2236e51c2894ac07d4bdfc778e96d682/regexp.go#L120-L136) 里拼出来的。

```go
// 摘自 var 块，省略其余定义
remoteName = pathComponent + anyTimes(`/`+pathComponent)
namePat    = optional(domainAndPort+`/`) + remoteName
referencePat = anchored(capture(namePat), optional(`:`, capture(tag)), optional(`@`, capture(digestPat)))
```

从头到尾匹配，三个捕获组分别取名字、Tag、Digest。端口是 `domainAndPort` 的一部分，Tag 的正则是 `[\w][\w.-]{0,127}`，仓库路径里的字母则要求小写。匹配到 Digest 后还要调用 `go-digest` 的 `digest.Parse` 检查算法、编码及长度。

`Parse("nginx")` 到这里得到的名字仍然是 `nginx`。返回类型 [Reference](https://github.com/distribution/reference/blob/ff14fafe2236e51c2894ac07d4bdfc778e96d682/reference.go#L71-L145) 只有 `String()` 方法。能取名字的实现 `Named`，有标签的实现 `Tagged`，有摘要的实现 `Digested`，`Canonical` 要求有名字和摘要。`getBestReferenceType` 根据匹配结果选具体类型。一个值可以同时实现几个接口，调用方做类型断言即可。

`ParseNormalizedNamed` 在 `Parse` 前面多了一步 `splitDockerDomain`。没有斜杠，直接补 `docker.io/library/`。有斜杠就看第一段，`localhost`、含点或冒号、含大写字母的第一段会按域名处理，老的 `index.docker.io` 会转换成 `docker.io`。所以 `team/app` 会补成 `docker.io/team/app`，而 `team:5000/app` 会把 `team:5000` 当作 Registry。此时 `nginx` 已经变成了 `docker.io/library/nginx`，还没有 `latest`。

最后看 [ParseDockerRef](https://github.com/distribution/reference/blob/ff14fafe2236e51c2894ac07d4bdfc778e96d682/normalize.go#L107-L121)，下面省略了错误处理。

```go
named, err := ParseNormalizedNamed(ref)
if canonical, ok := named.(namedTaggedDigested); ok {
    newNamed, err := WithName(canonical.Name())
    return WithDigest(newNamed, canonical.Digest())
}
return TagNameOnly(named), nil
```

如果传进来的名字已经带了 Tag，[WithDigest](https://github.com/distribution/reference/blob/ff14fafe2236e51c2894ac07d4bdfc778e96d682/reference.go#L292-L315) 会把它一起保留。所以同时有 Tag 和 Digest 时，代码先用 `WithName` 重新构造一个只带名字的引用，再调用 `WithDigest`。其他情况交给 `TagNameOnly`，只有名字、既没有 Tag 也没有 Digest 才补 `latest`。整个过程都在本地完成，`3.13` 指向的内容是否跟传入的摘要一致，还得去仓库查。

[KubeSandbox 的 Normalize](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/image/resolve.go#L24-L40) 调用的就是 `ParseDockerRef`。它还把输入长度限制在 512 字节，拒绝裸 `sha256:...` 和非 SHA-256 摘要。把 `python` 拼成 `pythno`，这一步照样能通过。

Tag 可以更新，今天拉的 `3.13` 和明天拉的 `3.13` 可能是两个镜像。要让两次运行用上同一份镜像，得先拿到它的摘要。

## docker pull 拉下来的是什么

### 先跟一下请求

执行 `docker pull python:3.13` 时，[Docker CLI 的 runPull](https://github.com/docker/cli/blob/a7dcaa6fdb6ed04aacbfdc76357fdae01605609e/cli/command/image/pull.go#L69-L115) 也会调用 `ParseNormalizedNamed` 和 `TagNameOnly`。CLI 准备好仓库认证信息后，调用 Engine 的 `ImagePull`，由 daemon 跟 Registry 通信。

[Moby 的镜像路由](https://github.com/moby/moby/blob/89c5e8fd66634b6128fc4c0e6f1236e2540e46e0/api/server/router/image/image_routes.go) 收到 `POST /images/create` 后调用 `PullImage`。启用 containerd 镜像存储时，`pullTag` 给 containerd client 加上 `WithPullUnpack` 等选项再调用 `Pull`。经典镜像存储走 [distribution.Pull](https://github.com/moby/moby/blob/89c5e8fd66634b6128fc4c0e6f1236e2540e46e0/daemon/images/image_pull.go)。同一条 `docker pull` 命令，本机有没有 `overlay2` 目录还要看 daemon 用的是哪套存储。

[OCI Image Specification](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/manifest.md) 规定镜像里有哪些对象，[OCI Distribution Specification](https://github.com/opencontainers/distribution-spec/blob/v1.1.1/spec.md) 规定怎么通过网络分发这些对象。平时使用的 Docker Registry HTTP API V2 里，最常用的就是 `manifests` 和 `blobs` 这两组接口。

下图以 Docker Hub 为例，省略了 HEAD、重定向、缓存命中和并发下载。

![从镜像引用到内容寻址的下载流程](/images/ksb-pull.png)

第一次返回 401 是 [Registry 认证流程](https://docs.docker.com/reference/api/registry/auth/) 的一部分。客户端根据挑战里的 `realm`、`service` 以及要访问的资源向认证服务申请 token，这里的 scope 是 `repository:library/python:pull`。后续请求带上 `Authorization: Bearer ...`。公开仓库允许匿名申请拉取权限，一样可能有这次交互。

请求 `manifests/3.13` 时，客户端用 `Accept` 声明支持的媒体类型。仓库可能直接返回单平台 Manifest，也可能返回 OCI Image Index 或 Docker Manifest List。

### 一个只有 249 字节的镜像层

这次取到的 [python:3.13 索引](https://github.com/docker-library/repo-info/blob/98746d2c4f6d07bfbb087427283843f7ce3ddf47/repos/python/remote/3.13.md#L1-L30) 摘要是 `sha256:c755b9da2bbf247d2ee0b9ea65436657f28b6e16fe086a8f5a3db99eea1d46de`。repo-info 用来核对当时的 Tag 和摘要，媒体类型以 Registry 返回的 JSON 为准。下面三段 JSON 摘自响应体，省略了无关字段和数组项，重新排了版。

先看 Index。

```json
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.index.v1+json",
  "manifests": [
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "sha256:4ca8423dfe2f83e052f303093f7276642b5a493bec8dbb9bf57df3630ef4e115",
      "size": 2319,
      "platform": {"architecture": "amd64", "os": "linux"}
    },
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "sha256:ff193a07a7f08027463353cfe9a00e8decf42ce0cac54bc4b6f51d51f70c5a1f",
      "size": 2321,
      "platform": {"architecture": "arm64", "os": "linux", "variant": "v8"}
    }
  ]
}
```

[image-spec 的 Index](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/specs-go/v1/index.go) 里有一个 `[]Descriptor`，每个 [Descriptor](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/specs-go/v1/descriptor.go) 记录引用对象的类型、摘要和字节数。这里的 2319 就是 amd64 Manifest 这份 JSON 的大小。

客户端根据目标平台选子项。比如在 arm64 机器上显式加 `--platform linux/amd64`，选中的仍然是第一项，能否运行还要看环境有没有相应的模拟能力。这份 Index 实际有 16 项，其中 8 项标的是 `unknown/unknown`，从注解可以看到它们是 attestation manifest，统计架构时得把这些项去掉。

拿第一项的 Digest 再去请求一次 `manifests/sha256:4ca842...`，得到 [Manifest](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/specs-go/v1/manifest.go)。这里有 7 层，只保留最后一层。

```json
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.manifest.v1+json",
  "config": {
    "mediaType": "application/vnd.oci.image.config.v1+json",
    "digest": "sha256:59d1aed86d64af0d71f7ded36b90b6875188eaabde563f959c3e37c772eb1acf",
    "size": 6539
  },
  "layers": [
    {
      "mediaType": "application/vnd.oci.image.layer.v1.tar+gzip",
      "digest": "sha256:28622cd676d80785b1664316da3f4f318e8b29ad56da9d0750d54e3f35d2074c",
      "size": 249
    }
  ]
}
```

`config` 和 `layers` 的每一项也是 Descriptor。通过 `blobs/sha256:59d1ae...` 取出 [Image Config](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/config.md)，同样只保留最后一个 DiffID。

```json
{
  "architecture": "amd64",
  "os": "linux",
  "config": {"Cmd": ["python3"]},
  "rootfs": {
    "type": "layers",
    "diff_ids": [
      "sha256:66193d4b16963549979d3afaeb84b69b5b1f201cda670562b6a0b03352703762"
    ]
  }
}
```

`docker run python:3.13` 默认执行的 `python3` 就来自这里的 Cmd。Config 里还可以有 `Env`、`Entrypoint`、`WorkingDir` 等字段。再看最后一层，Manifest 里的 Digest 和 Config 里的 DiffID 是两个不同的值。

我把这个 249 字节的 blob 单独下载下来，分别算了下压缩前后的 SHA-256。下面的 `layer.tar.gz` 就是请求 `blobs/sha256:28622c...` 得到的原始文件。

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

第一次算出来的值和 Manifest 里的 Layer Digest 一致，第二次算出来的正好是 DiffID。仓库里保存的是压缩后的 blob，DiffID 用的是解压后的 tar 字节流。换个压缩级别重新压缩同一份 tar，Layer Digest 可能变，DiffID 保持不变。如果先把文件解出来再打包，文件顺序、时间戳的变化也会影响 DiffID。

对照 [Python 官方镜像的 Dockerfile](https://github.com/docker-library/python/blob/152874b138f0b1c4699fbdcb52b174608cfbfff5/3.13/trixie/Dockerfile#L117-L126)，这一层除了目录就只有 5 个软链接。执行 `python main.py` 用到的 `python` 在这一层，软链接指向的解释器在前面的层里。

![OCI 索引、清单、配置和层的摘要关系](/images/ksb-oci.png)

Index Digest 对应整组子项，Manifest Digest 对应某个平台的配置和各层。OCI 里的 Image ID 取 Config JSON 的 SHA-256，这个例子里是 `59d1ae...`。按摘要请求这个平台的 Manifest，`@` 后面填它完整的 Manifest Digest。

Registry 可以把 Tag 看作一条可更新的引用，把 Manifest 和 blob 按内容寻址存放。两个镜像引用同一个 blob，客户端命中内容存储就不用再拉一次。至于把这一层应用到文件系统后的结果，还取决于它下面有哪些层。比如单拎出上面的软链接层，`python3` 就找不到了。[ChainID](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/config.md#layer-chainid) 把父层的 ChainID 和当前 DiffID 组合起来，描述的是依次应用这些变更后的整条链。

### 容器的根文件系统

看一下 containerd 的 overlayfs snapshotter。下载的内容按 Digest 索引，放在 content store 里。走[串行 unpack 路径](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/core/unpack/unpacker.go)时，从基础层开始，依次基于父快照准备新快照、应用 tar 里的变更、校验 DiffID、提交快照。上层删除下层文件时，OCI 用 [whiteout](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/layer.md#whiteouts) 记录这次删除，直接把几个 tar 包解到同一目录会丢掉这个语义。支持并行解包时可以并行处理层数据，提交快照仍要保持父子关系。

容器启动时，已经解开的快照目录可以作为 [OverlayFS](https://docs.kernel.org/filesystems/overlayfs.html) 的 lowerdir，每个容器有自己的 upperdir 和 workdir，挂载后看到的是合并视图。打开 `python3` 时内核直接访问这些目录里的文件，解压 gzip 的工作在 unpack 时已经完成。普通可写容器修改下层文件时可能触发 copy-up。

KubeSandbox 把根文件系统挂成只读，再给 `/workspace` 单独挂一个可写卷。`runs.txt` 就写在这个卷里，下载时也从这里读。

### 只想拿到摘要，用得着 docker pull 吗

这个镜像的 amd64 Manifest 只有 2319 字节。Agent 跑在笔记本上，容器最后调度到集群节点，笔记本上只需要查摘要，几百 MB 的镜像层可以留给节点去拉。

看 [go-containerregistry 的 remote.Get](https://github.com/google/go-containerregistry/blob/8a72a424fdecb4caa14f2d525e5d2503331442b5/pkg/v1/remote/descriptor.go#L72-L130)。它经过 `get → Puller.get → fetcher.get → fetchManifest`，在 [fetcher.go](https://github.com/google/go-containerregistry/blob/8a72a424fdecb4caa14f2d525e5d2503331442b5/pkg/v1/remote/fetcher.go#L134-L211) 中读取响应体、计算摘要，按 Digest 请求时还会跟请求值比较。返回的 `remote.Descriptor` 里直接带有 `Manifest []byte`。只发 HEAD 可以取响应头，但拿不到 Index 里的平台列表。

下面是一个独立的查询例子。`name`、`v1`、`remote` 分别来自 `github.com/google/go-containerregistry/pkg/` 下的 `name`、`v1`、`v1/remote`。这里让库帮我们选平台，函数返回平台 Manifest 的摘要和 Config。

```go
func inspect(ctx context.Context, ref string) (v1.Hash, *v1.ConfigFile, error) {
    r, err := name.ParseReference(ref)
    if err != nil {
        return v1.Hash{}, nil, err
    }
    d, err := remote.Get(r, remote.WithContext(ctx),
        remote.WithPlatform(v1.Platform{OS: "linux", Architecture: "amd64"}))
    if err != nil {
        return v1.Hash{}, nil, err
    }
    img, err := d.Image()
    if err != nil {
        return v1.Hash{}, nil, err
    }
    h, err := img.Digest()
    if err != nil {
        return v1.Hash{}, nil, err
    }
    cfg, err := img.ConfigFile()
    return h, cfg, err
}
```

如果 `d` 是 Index，`d.Digest` 是 Index 的摘要，`h` 是平台 Manifest 的摘要。`d.Image()` 调 [imageByPlatform](https://github.com/google/go-containerregistry/blob/8a72a424fdecb4caa14f2d525e5d2503331442b5/pkg/v1/remote/index.go#L154-L222) 取子清单。`RawConfigFile` 优先用内嵌数据，否则按 Config Descriptor 调 `fetchBlob`，整个过程都用不到文件系统层。`WithPlatform` 在 Index 中选平台，仓库直接返回单平台 Manifest 时还要自己检查 `cfg.OS` 和 `cfg.Architecture`。

OCI 的 Go 实现使用 [go-digest](https://github.com/opencontainers/go-digest/blob/v1.0.0/digest.go) 的 `digest.Digest`，可以用 `digest.FromBytes(raw)` 计算摘要。go-containerregistry 的 `v1.Hash` 把算法和十六进制值分开保存。

[KubeSandbox 的 resolve](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/image/resolve.go#L46-L120) 在 Index 分支连子清单也省得取了。下面截取遍历 Descriptor 的部分，省略前面的 `v1.ParseIndexManifest` 和版本检查。

```go
for _, child := range index.Manifests {
    p := child.Platform
    if child.MediaType.IsImage() && p != nil && supported(p.OS, p.Architecture, p.Variant) {
        digest = child.Digest
        break
    }
}
```

KubeSandbox 只接受 `linux/amd64`，variant 为空或 `v1`。循环里有个 `p != nil` 的判断。库里的 `childByPlatform` 会把缺少平台的条目按默认的 linux/amd64 处理，KubeSandbox 直接跳过。找到匹配的 Descriptor 就取它的 Digest，没找到也不再查一次 Tag。

单平台 Manifest 自身没有平台字段，要先检查 Config 类型和大小（大于 0 且不超过 2 MiB），再取 Config 判断平台。用户直接传 `@sha256:...` 时，代码做完规范化就返回，跳过联网和平台检查。传进来的是 Index Digest，交给后端的也还是 Index Digest。

以这次解析为例，交给两个后端的镜像都可以写成下面这样。

```text
docker.io/library/python@sha256:4ca8423dfe2f83e052f303093f7276642b5a493bec8dbb9bf57df3630ef4e115
```

控制端访问 Docker Hub 时，请求发到 `registry-1.docker.io`，交给后端的名字仍用 `docker.io`。请求使用匿名认证，超时 20 秒，[自定义 Transport](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/image/resolve.go#L126-L192) 限制使用 HTTPS 并检查直连目标 IP。配置了受信任的 HTTPS 代理时，代理侧也要做出口控制。

私有仓库的 Digest 可以在有权限的构建环节拿到，拉取凭据另配在节点上。当前 Pod 构造器没有供用户传 `imagePullSecrets` 的选项，Docker 适配器也没走 Docker CLI 的登录流程。离线时要把能按该引用命中的镜像提前放到目标引擎或候选节点上，Kubernetes 还要准备安装工具用的 BusyBox 和运行时需要的沙箱镜像。

## 怎么把镜像跑起来

### docker create 的时候执行了 runc create 吗

之前在 [容器启动流程](/post/cloud/container_startup_process_containerd_and_runc/) 中介绍过 containerd 和 runc 的关系。我们把创建和启动拆开，先执行 `docker create`，等一会儿再执行 `docker start`，看看容器的 PID 1 是在哪一步启动的。

在这两条命令中间可以 inspect 容器，检查挂载和权限。这时已经有了容器 ID，容器里的 PID 1 还没跑起来。看 Moby 的 [daemon/create.go](https://github.com/moby/moby/blob/89c5e8fd66634b6128fc4c0e6f1236e2540e46e0/daemon/create.go#L168-L273)，dockerd 在创建时读取本地镜像信息，合并镜像配置与用户配置，准备可写层，登记容器后就返回了 ID。

再看 [daemon/start.go](https://github.com/moby/moby/blob/89c5e8fd66634b6128fc4c0e6f1236e2540e46e0/daemon/start.go#L130-L251) 里的 `containerStart`。初始化网络、准备挂载后，`createSpec` 生成 OCI 运行时配置，`libcontainerd.ReplaceContainer` 准备 containerd 侧的容器对象，后面才有 `ctr.NewTask` 和 `tsk.Start`。containerd 的 Container 用来描述容器，Task 对应正在创建或运行的进程。

![Docker 创建容器到启动进程](/images/ksb-docker-start.png)

图里用的是 Linux 上的 `io.containerd.runc.v2`。containerd 准备 OCI bundle，由 [TaskManager](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/core/runtime/v2/task_manager.go#L153-L218) 启动或连接 shim。打开[shim 的 init.go](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/cmd/containerd-shim-runc-v2/process/init.go)，可以看到 `runtime.Create` 和 `runtime.Start`。两个 runc 命令执行完都可以退出，shim 继续处理进程退出通知和 I/O。

前面镜像的 Config 里配了默认命令 `python3`。这次运行分多少 CPU、挂哪个目录，要看 bundle 里的 `config.json`。在 [OCI Runtime Spec v1.2.1](https://github.com/opencontainers/runtime-spec/blob/524fc0e1b8ab0180e2fc9abd31837a0f4ed1fd6b/runtime.md#L53-L78) 里可以找到 `process.args`、`process.user`、`root.path`、`mounts`、`linux.namespaces`、`linux.resources` 等字段。

runc 在 create 阶段准备 Namespace、Cgroup、rootfs 和 init 进程。init 进程会在 [linuxStandardInit.Init](https://github.com/opencontainers/runc/blob/d842d7719497cc3b774fd71620278ac9e17710e0/libcontainer/standard_init_linux.go#L50-L297) 里等 FIFO 同步。[runc start](https://github.com/opencontainers/runc/blob/d842d7719497cc3b774fd71620278ac9e17710e0/start.go#L34-L40) 调用 `container.Exec()` 完成同步，init 才通过 `system.Exec` 替换成配置的程序。对照 Moby 的调用顺序，runc 的 create 和 start 都是在 Docker 的 Start 阶段执行的。

[KubeSandbox 的 Docker 后端](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/docker/backend.go#L15-L102) 通过本机 Unix socket 请求 Engine API v1.49。先按摘要 inspect 镜像，找不到才拉。拉取到一半出错，错误信息可能写在后续的进度消息里，所以 [image](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/docker/engine.go#L170-L211) 收到 HTTP 200 以后还要一直解码 JSON 到 EOF。最后检查镜像平台、ID，拒绝声明了 `VOLUME` 的镜像，避免 Engine 额外创建未约定的卷。

[config](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/docker/container.go#L95-L131) 把入口替换成 `/ksb/helper serve <过期时间戳>`，禁用镜像自带的健康检查。`500m` 转成 `NanoCPUs=500000000`，`512Mi` 转成 `Memory=536870912`。`/workspace` 是私有 tmpfs。这样第一条 Python 命令退出，容器仍然活着。

### 在 Kubernetes 上创建 Pod

Kubernetes 后端把上面的配置写进 [Pod](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/pod.go#L37-L122)。下面摘出几个跟运行有关的字段，省略镜像、卷定义、安全上下文等，不能直接 apply。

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

`workload` 的 `args` 同样是 `serve` 和过期时间。CPU、内存的 requests 和 limits 设成相同值。工作区用 `emptyDir.medium: Memory`，容器重启时文件还在，换了 Pod 就没了。内存型卷里的文件也占内存额度，给 Python 用的内存得从 512 MiB 里扣掉这部分。

![Pod 从提交到容器进程启动](/images/ksb-pod.png)

调度器在 [ScheduleOne](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/scheduler/schedule_one.go#L67) 里选好节点，通过 DefaultBinder.Bind 提交绑定。kubelet 按 spec.nodeName 监听分给自己的 Pod，在 [Kubelet.SyncPod](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/kubelet/kubelet.go#L2196-L2231) 里等卷准备好，再调用 `kubeGenericRuntimeManager.SyncPod`。

在 [computePodActions](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/kubelet/kuberuntime/kuberuntime_manager.go#L1179-L1267) 里，kubelet 对比期望状态和实际状态，决定是否需要创建 PodSandbox、需要启动哪些容器。[createPodSandbox](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/kubelet/kuberuntime/kuberuntime_sandbox.go#L38-L67) 把 `runtimeClassName` 对应的 handler 交给 CRI 的 `RunPodSandbox`。

之前的 [Kubernetes CNI 插件调用流程](/post/cloud/cni-call/) 和 [从源码看 Calico 如何为 Pod 配网](/post/cloud/calico-bin/) 讲过 Network Namespace 和 CNI 这部分。

以 containerd v2.2.0 的内置 podsandbox 为例。普通 Linux Pod 没用 hostNetwork，[RunPodSandbox](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/sandbox_run.go#L190-L280) 先建 Network Namespace，由 `setupPodNetwork` 调 CNI 配网，然后才创建和启动 Sandbox。[Controller.Start](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/podsandbox/sandbox_run.go#L62-L286) 准备 pause 镜像、容器和 Task。pause 进程一直持有这个网络命名空间，后面的容器都加入进来。

[Kubernetes v1.23 的 dockershim](https://github.com/kubernetes/kubernetes/blob/v1.23.17/pkg/kubelet/dockershim/docker_sandbox.go#L142-L186) 的顺序刚好反过来，先启动容器再 `SetUpPod`。另外在 [containerd v1.7](https://github.com/containerd/containerd/blob/v1.7.27/pkg/cri/server/sandbox_run.go) 里，很多工作还在 CRI server 这一层完成。

kubelet 通过 [startContainer](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/kubelet/kuberuntime/kuberuntime_container.go#L199-L291) 依次调用 `EnsureImageExists`、`CreateContainer` 和 `StartContainer`。这个 Pod 有一个普通 InitContainer，第一轮只启动它，等它成功退出，后面一轮同步才启动 workload。

containerd 的 CreateContainer 负责准备快照等资源，[StartContainer](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/container_start.go#L217-L258) 才调用 `NewTask`、注册 `Wait`、调用 `Start`。即使要求只读 rootfs，为了创建挂载点，运行时也可能先准备可写快照，最后给进程挂成只读。

普通 nginx Pod 也有 CRI 的 PodSandbox，用来给 Pod 里的容器准备共享的运行环境。Agent Sandbox 还要记录任务用哪份代码、执行几次、什么时候到期。我们可以把它的生命周期跟 PodSandbox 关联起来，接口上还得单独处理这些操作。

### Backend 和 Runtime 怎么分

Docker 和 Kubernetes 的创建过程差别很大，调用方拿到实例以后，都是在这个实例里继续起进程。[internal/backend/backend.go](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/backend.go) 把这部分操作拆成了两个接口，下面只省略了注释。

```go
type Lifecycle interface {
    Create(context.Context, core.Sandbox) (core.Sandbox, error)
    Get(context.Context, string) (core.Sandbox, error)
    List(context.Context) ([]core.Sandbox, error)
    Delete(context.Context, core.Sandbox) error
}

type Executor interface {
    RawExec(ctx context.Context, box core.Sandbox, argv []string, stdin []byte) (stdout, stderr []byte, exitCode int, err error)
}

type Backend interface {
    Lifecycle
    Executor
}
```

`Get` 只传 ID，查到的是当前同名的对象。如果 Pod 刚被删掉又建了一个，`Delete` 和 `RawExec` 就得核对容器身份，所以这两个方法传的是整个 `core.Sandbox`。

Backend 负责创建和管理资源。同一个 Kubernetes 集群里也可以装多种运行时，[policy.Runtime](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/policy/policy.go) 里的 `CheckRuntime` 和 `Runtimes` 用来检查后端支持哪些运行时。创建时 Docker 填 `HostConfig.Runtime`，Kubernetes 填 `runtimeClassName`。SDK 的调用方用不到 `*v1.Pod`，换运行时也能沿用原来的文件接口。

## 换一个运行时，有什么区别

Python 调用 `open("runs.txt", "a")` 追加写文件。用 runc、gVisor 和 Kata 跑这段代码，从容器里看写法都一样，系统调用走的路径差别很大。

![runc、gVisor 与 Kata 的系统调用路径](/images/ksb-runtimes.png)

### runc

runc 退出以后，Python 发起的系统调用直接进入宿主机内核。runc v1.3.3 在启动进程时设置的隔离条件，可以对照 [nsexec.c](https://github.com/opencontainers/runc/blob/d842d7719497cc3b774fd71620278ac9e17710e0/libcontainer/nsenter/nsexec.c#L1031-L1083)、process_linux.go 和 [init_linux.go](https://github.com/opencontainers/runc/blob/d842d7719497cc3b774fd71620278ac9e17710e0/libcontainer/init_linux.go#L296-L362) 来看。

PID、Mount、Network 等 Namespace 改变进程看到的进程号、挂载点和网络设备。Cgroups 负责计量和限制资源，CPU 超过配额时会被限流，内存紧张时可能触发回收甚至 OOM。哪些文件可以打开、网络上哪些地址可以访问，还要看文件权限和网络配置。

KubeSandbox 在[Pod 的 restricted 函数](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/pod.go#L26-L37)里把 UID、GID 都设为 10001，去掉全部 Capabilities，禁止提权，根文件系统只读，seccomp 使用 `RuntimeDefault`。进程以非 root 身份运行，Capabilities 把原来集中在 root 身上的特权拆开，`no_new_privs` 限制通过 exec 获取新权限。前面单独挂出来的工作区仍然可写。

[Seccomp、AppArmor 和 SELinux](https://kubernetes.io/docs/concepts/security/linux-kernel-security-constraints/) 作用的位置也不一样。seccomp 可以按系统调用号和参数值过滤，不能靠它直接匹配用户空间指针指向的路径字符串。AppArmor 可以按路径等规则限制访问，SELinux 根据安全上下文和策略做强制访问控制。User Namespace 还能将容器内 UID 映射到宿主机的另一段 UID。这里没有显式申请独立的 User Namespace，也没有随项目下发自定义 AppArmor 或 SELinux 策略。

这些限制最终都由宿主机内核执行。gVisor 则在应用和宿主机内核之间加了一层。

### gVisor

gVisor 提供了兼容 OCI 的 `runsc`。以 release-20261231.0 为例，默认 [systrap 平台](https://gvisor.dev/docs/architecture_guide/platforms/) 通过 seccomp trap 等机制接管应用的系统调用，另外还有 KVM、ptrace 等平台。平台解决怎么截获和切换执行上下文的问题，Linux 系统调用的语义由用户态内核 Sentry 实现。即使用 KVM 平台，这里运行的依然是 Sentry。

写工作区文件时，helper 用到了 `openat2`。Sentry 在 task_syscall.go 的 `executeSyscall` 里按系统调用号查表。amd64 的 [linux64.go](https://github.com/google/gvisor/blob/5b39b1a8d9b259c3bae389fa3b323c35260460a4/pkg/sentry/syscalls/linux/linux64.go#L390) 里，437 对应 [Openat2](https://github.com/google/gvisor/blob/5b39b1a8d9b259c3bae389fa3b323c35260460a4/pkg/sentry/syscalls/linux/sys_file.go#L102-L159)。这个函数把应用传进来的 `open_how` 拷出来，检查 flags、mode、resolve，再通过 `openat` 进入 Sentry 的 VFS。

Gofer 在沙箱外协助访问宿主机文件系统。这一版 [Directfs 默认开启](https://github.com/google/gvisor/blob/5b39b1a8d9b259c3bae389fa3b323c35260460a4/runsc/config/flags.go)，Gofer 可以把挂载点的文件描述符交给 Sentry，后者在允许的范围内相对这个目录描述符操作文件，省掉每次读写的 Gofer RPC。关闭 Directfs 时可以走 [LISAFS](https://gvisor.dev/docs/user_guide/filesystem/)。网络默认使用用户态协议栈 netstack。

对比 [release-20250625.0 的 amd64 系统调用表](https://github.com/google/gvisor/blob/ca812bcd892b7e8f205151bf41500f4735d0b400/pkg/sentry/syscalls/linux/linux64.go#L405-L419)，旧版还没有 437 这一项。这会影响沙箱的创建。KubeSandbox 返回实例前先执行 [probe](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/probe.go#L13-L36)，走到 `writable → parent → openUnder` 就要调 `openat2`。按这条调用路径，缺少这个系统调用时，Pod 即使 Ready 了，工作区探针也会失败，Manager 会尝试回收实例。具体部署要按所用的 gVisor 版本验证。

### Kata Containers

[Kata Containers 3.20.0](https://github.com/kata-containers/kata-containers/blob/c980b6e191e174053681fb30817736e040554c10/docs/design/architecture/README.md#L304-L342) 的 Go shim v2 实现里，containerd 对接的是 `containerd-shim-kata-v2`。安装包里的 `kata-runtime` 还可以用来检查环境，创建容器时也不需要像调用 runc 那样每次执行它。

[create.go](https://github.com/kata-containers/kata-containers/blob/c980b6e191e174053681fb30817736e040554c10/src/runtime/pkg/containerd-shim-v2/create.go#L111-L226) 根据容器类型分别走 `katautils.CreateSandbox` 和 `CreateContainer`。常见的 Kubernetes 配置下，一个 Pod 对应一台轻量虚拟机，QEMU 或 Cloud Hypervisor 等 VMM 借助 KVM 运行 Guest Kernel。同一个 Pod 的容器可以共享这个 Guest Kernel。

宿主侧的 [kata_agent.go](https://github.com/kata-containers/kata-containers/blob/c980b6e191e174053681fb30817736e040554c10/src/runtime/virtcontainers/kata_agent.go#L1465-L1474) 组装 `CreateContainerRequest`，典型部署通过 vsock 上的 ttrpc 请求虚拟机里的 [Kata Agent](https://github.com/kata-containers/kata-containers/blob/c980b6e191e174053681fb30817736e040554c10/src/agent/src/rpc.rs#L744-L765) 创建和启动容器。这个 Agent 处理容器管理请求。Python 的系统调用直接进入 Guest Kernel，无需逐个通过 RPC 转发给它。

以共享目录为例，Guest 可以通过 [virtio-fs](https://github.com/kata-containers/kata-containers/blob/c980b6e191e174053681fb30817736e040554c10/docs/design/architecture/storage.md#L21-L43) 访问宿主侧 virtiofsd 提供的文件，块设备方案又有不同的路径。网络也可以把宿主机上的 veth 和虚拟机的 TAP 设备连接起来。这时做文件、网络性能分析，还要把虚拟设备和宿主侧后端考虑进去。

### 选哪一个

冷启动这行只列了启动时要做的工作，实际耗时还跟节点配置、缓存和负载有关。比如节点上没有镜像，可能大半时间都花在拉镜像上。GPU 一行是运行时接入设备的方式，当前 SDK 没有申请 GPU 的接口。

| 关注点 | runc | gVisor | Kata |
| --- | --- | --- | --- |
| 隔离和系统调用 | 共享宿主内核，直接系统调用 | Sentry 实现 Linux 接口，受限访问宿主 | 每个 VM 有 Guest Kernel，依赖虚拟化边界 |
| 冷启动 | 准备容器进程 | 还要初始化 Sentry 等进程 | 还要启动 VM、Guest 和 Agent |
| 内存 | 应用和内核相关开销 | 增加用户态内核等开销 | 还需为 Guest 内核、VM 和设备留内存 |
| CPU | 直接执行和内核切换 | 纯计算与高频系统调用的影响不同 | 计算可硬件虚拟化，另有 VM exit 和设备处理 |
| 文件系统 | 宿主 VFS、挂载和快照驱动 | Sentry VFS、Directfs 或 Gofer | virtio-fs 或虚拟块设备 |
| 网络 | 常见为内核协议栈和 veth | 默认 netstack | Guest 协议栈和虚拟网卡 |
| GPU | 设备插件、CDI 等注入 | [nvproxy](https://gvisor.dev/docs/user_guide/gpu/) 受驱动和接口兼容性限制 | [GPU 直通](https://github.com/kata-containers/kata-containers/blob/c980b6e191e174053681fb30817736e040554c10/docs/use-cases/NVIDIA-GPU-passthrough-and-Kata.md) 需考虑 IOMMU、VFIO 和 Guest 驱动 |
| Kubernetes 和运维 | 常用默认 handler，维护宿主策略 | 部署 runsc，核对系统调用兼容性 | 部署 shim、VMM、Guest 镜像并检查虚拟化能力 |
| 适用场景 | 可信构建、开发调试 | 兼容 Sentry、需限制宿主调用的任务 | 任务间独立 Guest 内核 |

拿这个沙箱来说，跑 `python -c pass` 之前，工作区探针就要用到 `openat2`，选 runsc 得先确认部署的版本支持这个系统调用。

<!-- TODO(作者): 补一句实际选择 -->

在 Kubernetes 中通过 [RuntimeClass](https://kubernetes.io/docs/concepts/containers/runtime-class/) 把类名映射到 CRI handler。比如管理员已经在对应节点配置了 `runsc`，可以有下面这个类。

```yaml
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: gvisor
handler: runsc
```

Pod 里填 `spec.runtimeClassName: gvisor`。节点上的 runsc 需要提前装好，混合集群还得配调度约束和必要的 overhead。

KubeSandbox 的 [DiscoverRuntimes](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/runtime.go) 按候选名称读取 RuntimeClass，检查 handler 和 UID。显式请求 `gvisor` 或 `kata`，没有匹配项就返回错误，创建和后续检查也会核对类身份。选 `runc` 时，Kubernetes 留空类名，由管理员确认默认 handler，Docker 后端则显式指定 runc。

现在容器里一直跑着 helper，执行 Python 时只要再起一个进程就行了。

## 在沙箱中执行一条命令

### 从 kubectl exec 开始

```bash
kubectl exec -it nginx -- /bin/sh
```

这里假设 Pod 名叫 nginx，本机连着一个终端。`-i` 打开 stdin，`-t` 请求分配终端。`--` 用于分隔 kubectl 的参数和容器内要执行的命令。去掉 `-it`，换成 `python main.py`，大部分调用流程是一样的。

先看 kubectl 的 [ExecOptions.Run](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/staging/src/k8s.io/kubectl/pkg/cmd/exec/exec.go#L314-L407)。找到 Pod 和目标容器后，`SetupTTY` 判断能否使用真实终端。如果进入 raw 模式，通过 `MonitorSize` 监听本地窗口大小，同时将 `p.ErrOut` 置空。接下来构造 `pods/exec` 子资源的 URL，参数来自 `PodExecOptions`。换到一个带 Python 的示例 Pod，非交互执行的请求可以简化成下面这样，省略认证头和部分参数。

```http
GET /api/v1/namespaces/default/pods/demo/exec?container=workload&command=python&command=main.py&stdout=true&stderr=true HTTP/1.1
Connection: Upgrade
Upgrade: websocket
Sec-WebSocket-Protocol: v5.channel.k8s.io
```

`command` 出现了两次，对应 `[]string{"python", "main.py"}`。如果传 `[]string{"python main.py"}`，运行时会去找一个名字里包含空格的可执行文件。需要管道或重定向就得显式调用 `sh -c`，这时镜像里得有 sh。

源码里构造请求用的是 `restClient.Post()`，这一步只取了 `req.URL()`。建立连接用 GET 还是 POST，取决于 [DefaultRemoteExecutor 和 createExecutor](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/staging/src/k8s.io/kubectl/pkg/cmd/exec/exec.go#L125-L166) 里选中的执行器。

```go
// 默认开启 WebSocket 的分支，省略错误处理
spdy, err := remotecommand.NewSPDYExecutor(config, "POST", url)
ws, err := remotecommand.NewWebSocketExecutor(config, "GET", url.String())
exec, err := remotecommand.NewFallbackExecutor(ws, spdy, func(err error) bool {
    return httpstream.IsUpgradeFailure(err) || httpstream.IsHTTPSProxyError(err)
})
```

从 [Kubernetes 1.31](https://kubernetes.io/blog/2024/08/20/websockets-transition/) 开始，kubectl 默认优先使用 WebSocket。这里虽然先构造了 SPDY executor，传给 `NewFallbackExecutor` 的第一个参数却是 WebSocket executor。调用 `StreamWithContext` 时先试 WebSocket，只有特定的升级失败或 HTTPS 代理错误才尝试 SPDY。命令执行后返回非零退出码不会触发回退。

### apiserver 把连接转发到哪里

[kube-apiserver 的 ExecREST.Connect](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/registry/core/pod/rest/subresources.go#L190-L230) 调用 pod.ExecLocation，根据 Pod 所在的 Node 找到 kubelet，拼出 `/exec/{namespace}/{pod}/{container}`。v1.36.1 默认开启 `AuthorizePodWebsocketUpgradeCreatePermission`，WebSocket GET 也要检查 `pods/exec` 的 create 权限。项目里的 [RBAC](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/deploy/rbac.yaml) 同时给了 get 和 create。

[v1.36 的 ExtendWebSocketsToKubelet](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/features/kube_features.go#L1464-L1466) 默认开启。节点声明支持时，apiserver 可以透传 WebSocket，由 [kubelet 的 getExec](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/kubelet/server/server.go#L1016-L1050) 把 WebSocket v5 转成 SPDY。否则按默认配置，转换在 apiserver 的 StreamTranslatorHandler 里完成。图里画的是由 kubelet 转换的过程。

![kubectl exec 如何连接到目标进程](/images/ksb-exec.png)

kubelet 先在 [Kubelet.GetExec](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/kubelet/kubelet_pods.go#L2798-L2807) 里查到容器 ID，接着由 runtime manager 的 GetExec 调 CRI。对照 [CRI 的 api.proto](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/staging/src/k8s.io/cri-api/pkg/apis/runtime/v1/api.proto)，`ExecSync` 请求可以带超时，响应里有 stdout、stderr、exit_code，适合一次拿完结果。`Exec` 的响应里只有一个 URL。

containerd v2.2.0 在 [container_exec.go](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/container_exec.go) 里先检查容器是否 Running。Streaming Server 把请求放进[缓存](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/streamingserver/request_cache.go)，返回 `/exec/{token}` 对应的地址。缓存有效期为一分钟，取用一次就删除，这一分钟限制的是建立会话的时间。

按图里的顺序，客户端收到 101 时，kubelet 到 Streaming Server 的 SPDY 连接可能还没建好。

等 kubelet 连过来，沿着 `serveExec → remotecommand.ServeExec → criAdapter.ExecInContainer → streamRuntime.Exec` 进入 [execInContainer](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/streaming.go#L43-L62)。流式和同步执行共用的 [execInternal](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/container_execsync.go#L112-L256) 都在 `container_execsync.go` 里。

```go
// 按 execInternal 的顺序简写，省略 I/O 初始化和错误处理
pspec.Args = opts.cmd
process, err := task.Exec(ctx, execID, pspec, newIO)
exitCh, err := process.Wait(ctx)
err = process.Start(ctx)
// 建立 I/O 转发，处理窗口调整、超时等
exitRes := <-exitCh
```

`newIO` 代指源码中的匿名函数。[process.Wait](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/client/process.go#L168-L194) 先返回接收退出结果的 channel，Wait RPC 在另一个 goroutine 里发出，实际到达时间可能晚于 Start。shim 会保存退出状态并关闭 `waitBlock`，即使子进程只执行一个 `true` 就退出，后到的等待者也能拿到结果。

追加进程的代码在[shim 的 exec.go](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/cmd/containerd-shim-runc-v2/process/exec.go#L181-L235)，走 runc 时最终调用 `runtime.Exec`。新进程加入已有的容器环境，原来的 PID 1 继续运行。

### stdout、stderr 和退出码怎么放到一条连接里

SPDY 在连接上创建多条流。client-go v0.36.1 的 [WebSocket 实现](https://github.com/kubernetes/client-go/blob/55ef15a9fb552182b78f7b1d0d09d618632dfe7f/tools/remotecommand/websocket.go) 使用 `v5.channel.k8s.io`，普通数据消息的第一个字节标明通道。0 是 stdin，1 是 stdout，2 是 stderr，3 用来传状态，4 用来调整终端尺寸。v5 还可以单独关闭一条流，比如发送 `[255, 0]` 表示 stdin 已经结束，仍然可以继续读输出。

交互式 Shell 需要 PTY（伪终端）。程序连接到从端，运行时持有主端，终端驱动处理回显、行规程等。调整本地窗口时，`TerminalSizeQueue` 提供新的宽高，containerd 的 `handleResizing` 调用 `process.Resize`。这时 stdout 和 stderr 接到了同一个终端，客户端已经拆不开了，所以前面才把 `p.ErrOut` 置空。给 Agent 返回结构化结果、传二进制文件时都不要开 TTY。

非 TTY 情况下要同时读 stdout 和 stderr。假设先读 stdout，子进程却先把 stderr 的管道写满了，没人读，它就阻塞在 write 上，stdout 也一直等不到 EOF。[client-go 的 v4.go](https://github.com/kubernetes/client-go/blob/55ef15a9fb552182b78f7b1d0d09d618632dfe7f/tools/remotecommand/v4.go#L60-L123) 并发拷贝两路输出，等它们结束再取状态流的结果。v5 复用了这部分逻辑。每一路内部的顺序会保留，两路之间的精确先后关系在客户端已经丢了。

程序往 stderr 打了日志，仍然可以正常退出。真正非零退出时，[ServeExec](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/streamingserver/remotecommand/exec.go#L61-L96) 会把退出码写入 `metav1.Status`。`errorDecoderV4.decode` 看到 `NonZeroExitCode`，从 `Details.Causes` 里取出类型为 `ExitCode` 的值，返回 `exec.CodeExitError`。这跟握手失败、链路中断是几类完全不同的结果。

### Docker Exec 有什么不一样

[Docker 后端的 RawExec](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/docker/exec.go) 先 `POST /containers/{id}/exec` 得到 Exec ID，再 `POST /exec/{id}/start`，通过 `Upgrade: tcp` 接管 Unix socket 上的连接。看一下 [Moby 的处理逻辑](https://github.com/moby/moby/blob/89c5e8fd66634b6128fc4c0e6f1236e2540e46e0/api/server/router/container/exec.go#L104-L146)，返回 101 的时候连接刚升级，后面才调用 `ContainerExecStart`。

不带 TTY 时，Docker 每帧前面有 8 字节。第一个字节 1 或 2 区分 stdout 和 stderr，中间 3 字节为 0，最后 4 字节是大端序的负载长度。`startExec` 启一个 goroutine 写 stdin，写完 `CloseWrite`，另一边同时 `readFrames`。如果直接 `Close`，结果还没读完连接就没了。

读到 EOF，daemon 可能还没更新退出状态。`execExit` 最多用 2 秒轮询 `GET /exec/{id}/json`，核对 Exec ID、Container ID、Running 和 ExitCode。这里重复的是查询状态的 GET 请求，Start 只发一次。

### 为什么还要在容器里包一层 helper

单看退出码 137，程序自己调 `exit(137)` 和被 `SIGKILL` 杀掉很难区分。我们还想给单次 `python main.py` 限制执行时间和总输出，这些都放在 helper 里处理。

[Manager.Exec](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/operations.go#L78-L138) 传给 `RawExec` 的参数固定为 `["/ksb/helper", "run"]`，Python 的 argv 通过 stdin 传给 helper。假设剩余租期足够，第一遍执行时请求和响应大致如下。

```text
stdin   {"argv":["python","main.py"],"timeoutSeconds":60}
stdout  p95=1000
stderr  {"exitCode":2,"stdoutBytes":9,"stderrBytes":12}
        expected 19
```

[helper.run](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/run.go#L49-L157) 在 `/workspace` 调 `exec.CommandContext`。stdout 直接转发，程序的 stderr 先缓存。等程序退出，helper 先把一行 JSON 写到自己的 stderr，再把程序的 stderr 写出去。这样即便 Python 的第一行错误日志恰好也是一段 JSON，也不会被当成控制信息。示例中的 `p95=1000\n` 是 9 字节，`expected 19\n` 是 12 字节。

这次 helper 正常返回，外层退出码是 0。Python 发现数据不对，内层退出码是 2。Manager 核对外层退出结果、头部、两路字节数以及退出码和信号的互斥关系，才设置 `OutputComplete=true`。找不到程序对应 `CommandNotFound`，没收到可信的状态则可能是 `OutcomeUnknown`。`Result.ExitCode` 用 `*int`，这样可以把缺少退出码和正常退出区分开。

`execute` 给 stdout 和 stderr 各配一个 `boundedStream`，两路共用加锁的 8 MiB 预算，超限就取消执行。子进程通过 `Setpgid` 建立进程组，取消时用负 PID 向整个组发 SIGKILL。主进程退出后也会尝试清理这个组，`WaitDelay` 设为 250 ms，避免子孙进程一直持有管道。另起会话的进程可能已经离开原进程组，收不到这个信号。长期运行的 HTTP 服务可以用项目里的受管进程接口。

命令默认超时 60 秒。如果剩余租期的整秒数更小，就用剩余的时间。控制端额外留 5 秒收结果，仍然受调用方 context 和总租期限制。

containerd [v1.7 的流式调用](https://github.com/containerd/containerd/blob/v1.7.28/pkg/cri/server/streaming.go) 和 v2.2.0 传递 context 的方式有变化，后者有取消后清理进程的路径。本地 `StreamWithContext` 返回时，拷贝协程可能还在跑，取消信号也可能还没到远端。即使随后杀掉了 Python，之前追加到文件里的那一行 1000 也还在。

[Kubernetes 后端](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/exec.go) 只用 WebSocket GET，不做协议回退。派发前和拿到退出状态后各调一次 `checkBinding`，核对原生对象 UID、Pod UID、Container ID、启动时间和重启次数等。事前发现不符就拒绝派发，事后发现变化就把结果按未知处理。`pods/exec` 按名称寻址，从检查到执行仍有个时间窗口，这几步没法合成原子操作。Docker 也要查完整 ID 和 StartedAt，容器名可以复用。

## 没有 Shell 和 tar，怎么上传 main.py

### kubectl cp 是怎么实现的

[kubectl 的 cp.go](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/staging/src/k8s.io/kubectl/pkg/cmd/cp/cp.go#L302-L401) 在上传和下载时都复用了 Exec，在容器里执行 tar。

上传时 `copyToPod` 在本机用 Go 的 `archive/tar` 打包，把 tar 流写进 Exec 的 stdin，远端执行类似 `tar -xmf -` 的命令。下载时 `copyFromPod` 反过来，远端执行 `tar cf - ...`，本机解包。普通路径直接传 argv 就行，启用下载重试的路径还会用到 `sh -c` 和 `tail`。

Alpine 里通常有 BusyBox 提供的 sh 和 tar。Distroless 的普通版本往往缺少这两个工具，`FROM scratch` 里只有构建时放进去的文件。静态 Go 程序可以正常启动，`kubectl cp` 却会因为找不到 tar 而失败。带 Python 的镜像也可能没有 shell。

镜像由我们统一构建时，预装一个 Agent 最简单。KubeSandbox 用的是用户指定的镜像，重新构建就得额外维护镜像的分发、权限和版本。用 Sidecar 读写共享卷又要常驻一个容器，处理两个容器的文件权限和通信。在 Sidecar 里执行 `python`，默认看到的也是 Sidecar 自己的 rootfs。

共享 Volume 可以放文件，从开发机上传文件还得有个进程接收。KubeSandbox 把读写文件的代码编译成独立的静态 Go 程序，用 InitContainer 放到共享卷里，上传时通过 Exec 在用户容器里运行它。Docker 没有 InitContainer，直接把同一份二进制挂进去。

### helper 怎么放进容器

[Makefile](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/Makefile#L15-L20) 中的构建命令展开后相当于下面这样，在仓库根目录执行，假设 `bin` 目录已存在。

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -mod=readonly -buildvcs=false \
  -trimpath -ldflags="-s -w" -o bin/ksb-helper ./cmd/helper
```

这样编译出来的 helper 用不到用户镜像里的动态链接器和 libc。[loadHelper](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/config/helper.go#L25-L52) 会检查普通文件、执行权限、大小、ELF 架构和 `PT_INTERP` 段。二进制可能比单个 ConfigMap 能容纳的数据还大，Kubernetes 后端会把它切成多片。

![两种后端注入 helper 的方式](/images/ksb-helper.png)

看 [helperAsset.bootstrap](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/config/helper.go#L83-L110)。先对原始 ELF 算 SHA-256，再 gzip 压缩，按 `720 << 10` 个字节切片。每片用自身摘要的前缀命名，放在不可变 ConfigMap 的 `binaryData.data` 中。`Install` 遇到同名对象还会读回来比较分片内容和 immutable 标记。安装者需要写 ConfigMap，平时创建沙箱的身份不需要这项权限。

Pod 创建时，`install-helper` 容器按编号拼接分片，`gzip -dc` 输出到 `/tools/helper`，用 `sha256sum -c` 校验完整文件，再 `chmod 0555`。用到的这些命令都来自初始化用的 BusyBox。`/tools` 对应的 `ksb-tools` 卷在 workload 中只读挂载为 `/ksb`。它跟存代码的内存型 `emptyDir` 是两个卷。换了 helper 二进制后，要给目标命名空间安装对应的新分片。

Docker 用的是宿主机路径，daemon 和客户端要能看到同一个文件。把本机 socket 转发到远端时，daemon 只会到远端机器上找这个路径。

[helper 的 dispatch](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/helper.go) 里，`serve` 作为 PID 1 处理 SIGCHLD、回收孤儿进程，收到 SIGTERM、SIGINT 或者租期结束就退出。它还通过容器内的 [Unix socket](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/process_socket.go) 管理项目的后台服务。每次上传文件或执行命令时，Exec 都会用同一个二进制启动新进程，PID 1 不用监听 TCP 端口。

### 文件协议

前面执行命令的时候，stdin 只有一行 JSON。上传文件时把 JSON 当成头部，换行后面直接接文件内容，二进制文件不用做 Base64 编码。下载则把同样的结构放在 stdout。

![上传、执行与下载过程中的数据流](/images/ksb-files.png)

以 [Manager.Write 和 Read](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/operations.go#L144-L227) 为例，单文件最大 16 MiB。`fileRequest` 去掉 `/workspace/` 前缀，校验相对路径。容器里 [header](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/helper.go) 从同一个 `bufio.Reader` 读第一行，后续还得用这个 reader 读原文。要是读完头部改从 `os.Stdin` 读，已经被缓冲进来的前几个字节就丢了。

假设工作区里有个叫 `output` 的软链接，`output/runs.txt` 经过 `filepath.Clean` 再检查字符串前缀，路径看起来完全合法。即使先检查了一次软链接，等我们按路径重新打开时，其他进程也有机会把文件换掉。

helper 在 [files.go 的 openUnder](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/files.go#L43-L75) 里把路径解析的限制一并传给内核。

```go
func openUnder(fd int, name string, flags uint64) (int, error) {
    return unix.Openat2(fd, name, &unix.OpenHow{
        Flags:   flags | unix.O_CLOEXEC,
        Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_XDEV,
    })
}
```

`parent` 先打开工作区目录，再相对它获得父目录的文件描述符。`BENEATH` 限制向目录之外解析，`NO_SYMLINKS` 禁止沿途跟随软链接，`NO_XDEV` 禁止跨挂载点。后续创建临时文件和重命名都以这个父目录 fd 为基准。对已存在的目标还要求普通文件且硬链接数为 1。这里没有在不支持 `openat2` 时回退到普通 `os.Open`。

[upload](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/files.go#L116-L149) 用 `O_CREAT|O_EXCL` 在同目录创建随机临时文件，边写边计算摘要。最多读声明长度加一字节，多一字节就报错。关闭文件、检查长度和摘要都成功后，才调用 `Renameat` 把临时文件改名为 `main.py`。上传过程中，写了一半的脚本只在临时文件里。其他进程按原文件名打开，读到的要么是旧版，要么是完整的新版。掉电后能否保留数据还要看持久化处理。

下载时重新打开文件，比较设备号和 inode，先读一遍算摘要，再 Seek 回去发内容。控制端校验完才交给调用者。这样能发现很多传输中断和并发修改。校验期间目录里的其他文件仍然可以变化，摘要也只用来校验传输，文件来源是否可信要单独判断。

如果上传的回执丢了，文件可能已经被替换。纯读操作则不同，[readError](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/operations.go) 会把不确定的读失败转成 `IOError`，不给调用方半份数据，也不会仅因一次下载中断就销毁工作区。

执行 `python main.py` 要用镜像里的 Python，上传下载只用 helper。打开 [WebShell](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/terminal.go#L22-L64) 时执行的是 `/bin/sh -i` 或 `/bin/bash -i`，镜像里得有相应的 Shell，还要分配 PTY。

## 禁止业务网络以后还能不能执行命令

前面的 Python 只用到了标准库，可以关掉业务网络。换成需要从 PyPI 安装依赖的项目，就得考虑沙箱能访问哪些地址。

[Docker bridge](https://docs.docker.com/engine/network/drivers/bridge/) 通常通过宿主机转发和地址伪装访问外部网络。Kubernetes 里的 Pod 由 CNI 配好网卡和路由。Namespace 划分的是 API 资源的作用域，跨 Namespace 的流量默认也可能通。`automountServiceAccountToken: false` 可以减少凭据暴露，至于沙箱能否连到 apiserver、内网数据库或云主机的元数据服务，要看路由和网络策略。

[policy.Baseline](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/policy/policy.go#L21-L41) 目前支持的组合如下。

| 模式 | Docker 后端 | Kubernetes 后端 |
| --- | --- | --- |
| `backend-default` | Engine 的 default 网络 | 使用集群已有网络和策略 |
| `none` | 支持，使用 [none 驱动](https://docs.docker.com/engine/network/drivers/none/) | 不支持 |
| `internet-only` | 不支持 | 不支持 |
| `allowlist` | 不支持 | 不支持 |

Docker 选 `none` 时，创建过程中还会执行 `/ksb/helper probe none`。[onlyLoopback](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/helper/probe.go#L60-L116) 通过 netlink 读取网卡和路由表，要求只有一块已启用的回环设备，路由也只能指向允许的本地地址。dump 不完整，探针就报错。这个检查用不到镜像里的 `ip` 命令。

下面虚线是按需放开的业务出口，实线是已经在使用的控制通道。

![控制连接与工作负载的出口网络](/images/ksb-network.png)

Docker Exec 通过宿主机 socket 访问 Engine，Kubernetes Exec 走 apiserver、kubelet 和 CRI Streaming。上传文件和执行命令都走这条控制通道，客户端不用连 Pod IP 上的业务端口，沙箱里也不用开 SSH。节点拉取镜像用的是节点自己的网络。

### 给 Pod 加一条网络策略

下面这条策略由集群管理员单独部署。假设沙箱都建在 `kube-sandbox` 命名空间里，按项目的管理标签选中 Pod，默认拒绝它们的入站和出站流量。

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: isolate-ksb
  namespace: kube-sandbox
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/managed-by: ksb
  policyTypes: [Ingress, Egress]
  ingress: []
  egress: []
```

网络插件要支持 [NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/)。Ingress 管入站，Egress 管出站。同一方向上，所有选中这个 Pod 的标准策略取允许规则的并集。如果还有一条范围很大的 allow，出口就可能是通的。跟 Docker 的 `none` 相比，Pod 的网卡和路由还在，排查时要考虑所在节点流量的例外、Service DNAT 与策略的先后顺序，以及策略生效的时间。

Calico 还支持 [projectcalico.org/v3 的 NetworkPolicy](https://docs.tigera.io/calico/latest/reference/resources/networkpolicy)，可以按顺序匹配规则并显式 Deny。查业务 Pod 的出口范围，要把选中端点的策略和集群已有的全局策略一起看。

### 只允许访问 PyPI 怎么做

只允许访问 PyPI 还是设计草案，当前代码未实现。`policy.Baseline` 在两个后端都拒绝 `internet-only` 和 `allowlist`。上面的策略连 DNS 都拦了，放开 DNS 和 TCP 443 又会放行其他站点。标准 NetworkPolicy 没有域名字段，把解析结果填进 `ipBlock` 也会碰到 CDN 换地址、多个站点共用 IP 的问题。

图里的虚线是给 pip 预留的走法。沙箱只连出口代理，代理负责解析和放行查索引用的 `pypi.org`、下载 wheel 用的 `files.pythonhosted.org`。如果由沙箱解析，还要放行到指定 DNS 的 UDP/TCP 53。单给进程传 `HTTP_PROXY`、`HTTPS_PROXY`，它仍然可以绕过代理直连。

## Kubernetes 已经有 Pod 了，为什么还要 Agent Sandbox

裸 Pod 已经可以反复 Exec。客户端如果在创建成功以后就退出了，到期删除还得有其他进程来做。要提前准备一批 Python 环境，还得记下每个 Pod 已经分给了谁，避免两个请求拿到同一个工作区。

[Kubernetes SIG Apps 下的 Agent Sandbox](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/docs/scope-and-layering.md) 用 Kubernetes Controller 管理单个沙箱的期望状态和生命周期。下面用 KubeSandbox 部署文档指定的 v1.0.15，Claim 的引用关系以这个版本的 CRD 为准。

| 资源 | 控制器主要关心什么 | 用来做交互式沙箱时要注意什么 |
| --- | --- | --- |
| 裸 Pod | 指定节点上这组容器的运行状态 | 最直接，Pod 被删除后没有上层控制器补建 |
| Job | 是否达到成功完成的次数 | 适合一次跑完，失败重试可能重复产生副作用 |
| Deployment | 副本数和滚动升级 | 副本可替换，下一次 Exec 未必落在原工作区 |
| StatefulSet | 稳定的序号、网络标识和存储 | 可以复用 PVC，同名 Pod 被重建后进程依然会变 |
| SIG Sandbox | 一个环境的运行意图、就绪、暂停和到期行为 | 可配合扩展按需分配，仍要区分 Sandbox 和具体 Pod 实例 |

### 资源之间的关系

[agents.x-k8s.io/v1beta1 的 Sandbox](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/api/v1beta1/sandbox_types.go#L342-L515) 是核心资源，另外三个扩展资源属于 `extensions.agents.x-k8s.io/v1beta1`。图中虚线表示引用，实线表示创建或者控制关系。

![Agent Sandbox 资源归属与引用](/images/ksb-sig.png)

自己创建 Sandbox 时直接填 `spec.podTemplate`。用预热池时，管理员先定义 SandboxTemplate，交给 [SandboxWarmPool](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/api/v1beta1/sandboxwarmpool_types.go) 引用，使用者再创建 [SandboxClaim](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/k8s/crds/extensions.agents.x-k8s.io_sandboxclaims.yaml#L211-L220) 申请实例。这个版本的 Claim 必须指定 `spec.warmPoolRef.name`。图里指向同一个 Sandbox 的两条实线分别对应分配前和分配后，每个阶段都只有一个 controller owner。

KubeSandbox 直接创建 Sandbox。下面是 [KubeSandbox 的 sandboxObject](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/sig.go#L18-L55) 转换出来的结构，省略 metadata 和前面介绍过的 Pod 配置，时间只作示例。

```yaml
apiVersion: agents.x-k8s.io/v1beta1
kind: Sandbox
spec:
  operatingMode: Running
  service: false
  failedPodPolicy: Retain
  shutdownPolicy: Delete
  shutdownTime: "2027-01-01T08:15:00Z"
  podTemplate:
    spec:
      restartPolicy: Never
      # 省略 initContainers、containers、volumes 等
```

`shutdownTime` 是一个绝对时间，和 `shutdownPolicy` 一起直接放在 Sandbox 的 spec 下。RuntimeClass 要填在 `spec.podTemplate.spec.runtimeClassName`。我们用 Exec 访问工作区，不需要为了执行命令再建一个 Service。

### SandboxReconciler.Reconcile

[controllers/sandbox_controller.go](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/controllers/sandbox_controller.go#L392-L615) 里的 Reconcile 会执行多次。下图把几次调谐放在一起，省略删除中的对象、冲突重试和事件记录等分支。

![Sandbox 控制器如何协调 Pod](/images/ksb-reconcile.png)

正常情况下，`reconcileChildResources` 依次处理 PVC、Pod 和需要的 Service。[reconcilePod](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/controllers/sandbox_controller.go#L1799-L2199) 查找 Pod 时先用标签缩小范围，再核对 ownerReference，这样就能排除恰好带了相同标签的其他 Pod。找到多个受管 Pod 时也要处理这个异常，不能取第一个就返回 Ready。

[computeReadyCondition](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/controllers/sandbox_controller.go#L751-L866) 要求 Pod 没有在删除中，`phase: Running`、PodReady 为 True，`status.podIPs` 有值。如果要求 Service，还要等它存在。Controller 把观察结果写回 Sandbox status。至于 `/workspace` 能否写入、HTTP 服务有没有监听 8080，得在容器里另做检查。

Pod 进入 Failed 后，API 对象还在。默认的 `failedPodPolicy: Retain` 会保留这个 Pod，可以看到 Finished 条件。设成 `Recreate` 才会删除失败的 Pod，退避一段时间再重建。

如果直接把 Pod 删掉，控制器查到的就是另一个情况。只要 Sandbox 的期望仍是 Running，下次调谐就可能再创建一个 Pod，UID 也就变了。

`operatingMode: Suspended` 会释放 Pod，后面恢复 Running 可以重新创建。就算 PVC 还在，原来进程的内存和 `emptyDir` 里的 `runs.txt` 也不会因此恢复。

到期时，`checkSandboxExpiry` 先把 Ready、PodScheduled 置为 False，原因写成 `SandboxExpired`，更新状态后重新入队。后续 [handleSandboxExpiry](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/controllers/sandbox_controller.go#L2456-L2582) 才删除受管的 Pod、Service，按策略处理 PVC，再决定是否删除 Sandbox。到期策略默认的 `Retain` 会留下 Sandbox 对象，前面 `failedPodPolicy` 里的 `Retain`保留的是失败的 Pod。KubeSandbox 显式把到期策略设为 `Delete`。

### 预热池到底预热了什么

比如我们想一直有两个空闲的 Python 环境，设置 WarmPool 的 `spec.replicas: 2`。[reconcilePool](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/controllers/sandboxwarmpool_controller.go#L502-L769) 会结合现有实例以及已经提交、缓存里还没观察到的增删操作计算缺口。[buildSandboxCR](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/controllers/sandboxwarmpool_controller.go#L1317-L1389) 从模板构造完整的 Sandbox，Pod 还是上面的核心控制器去创建。这里连容器都可以提前启动。`status.readyReplicas` 则单独表示已就绪的数量。

![Warm Pool 分配和补位](/images/ksb-pool.png)

[Claim 控制器的 getOrCreateSandbox](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/controllers/sandboxclaim_controller.go#L2342-L2563) 先核对 status 和已记录的分配信息。首次申请如果带了非空的 `env` 或 `volumeClaimTemplates`，需要模板允许相应配置，并绕过预热队列走冷启动。已启动的进程没法靠修改 Pod 模板补上新的环境变量。

[getCandidate](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/controllers/sandboxclaim_controller.go#L1212-L1527) 优先找 Ready 的实例，有 Pod IP 但还未 Ready 的也可能被接管。如果只有还没拿到 IP 的候选，会给它们一段等待时间。最终没有可用实例才按模板创建。拿到 `status.sandbox.name` 后依然要关注就绪条件。

我看 [completeAdoption](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/controllers/sandboxclaim_controller.go#L1556-L1663) 时，关注的是两个 Claim 同时从缓存里选中同一个 Sandbox 的情况。控制器先在各自 Claim 的 `agents.x-k8s.io/sandbox-name` 注解里记下名字，再带着 `resourceVersion` 修改 Sandbox，把控制者从 WarmPool 改为 Claim，移除池标签。两个请求拿的是同一个对象版本，后提交的修改就会冲突。遇到冲突或者对象找不到，还得重新读取，确认上一次有没有接管成功。

先记下名字还有个用处。假如 owner 已经改了，Claim status 还没更新，控制器就重启了，下一轮可以按注解里的名字把实例查回来。池子少了一个空闲实例，会补建一个新的，下一次分配拿到的是新工作区。

### KubeSandbox 为什么保留两个驱动

[workloadDriver](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/driver.go) 默认用 `pod` 驱动，配好命名空间、权限和 helper 就可以直接创建 Pod。`sig` 驱动通过 dynamic client 创建 Sandbox，需要管理员预装核心 CRD 和控制器。集群缺少这个 API 时直接报错，不再尝试用 Pod 权限创建。

`sigDriver.observe` 首先校验父对象的策略。[sandboxState](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/sig.go#L70-L144) 检查相关 condition 的 `observedGeneration`，要求 Ready、PodScheduled 为 True，Suspended 为 False，Finished 不存在或为 False。然后按 `agents.x-k8s.io/sandbox-uid` 找 Pod，核对唯一的 controller 引用和实际 Pod 配置。到这里，两种驱动才汇合到同一套容器身份和 helper 检查。

现在 `sig` 只创建核心 Sandbox。Claim、预热池和[模板控制器管理的网络策略](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/controllers/sandboxtemplate_controller.go#L192-L257)都要另外接入。

## 把这些操作放进一个 Go SDK

### 整体结构

在本机用 Go SDK 调 Docker，直接看 [sdk/go/client.go](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/sdk/go/client.go) 里的 `New` 和 `connect`。`New` 只保存配置，第一次调用时才通过 [config.Open](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/config/config.go#L100-L149) 连接后端、发现能力、打开本地状态目录，组装 `app.Manager`。普通 CLI 和本机服务也用了这套逻辑。

![KubeSandbox 的 SDK、Manager 与驱动](/images/ksb-sdk.png)

一个进程里可以有多个 Manager，每个实例绑定一个目标。只用 Go SDK 时用不到 Kratos 和数据库。控制台和 `ksb project` 要共享项目版本和运行记录，才需要启动本机服务。[server/app.go](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/server/app.go) 将 HTTP server 和定时清理任务注册到 Kratos，[httpapi](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/httpapi/handler.go) 注册 SandboxService、WorkspaceService 等路由。项目有 Protobuf 定义，服务只监听 HTTP，没有另起 gRPC 端口。

控制台默认只监听本机回环地址，检查 Host、浏览器来源和 `X-KSB-Client: web` 等请求头，但没做用户身份认证，有集群权限的单用户控制台别直接代理到公网。

### 为什么 Get 能成功，Exec 却返回 Conflict

下面列出 [Client](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/sdk/go/client.go) 和 [Sandbox](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/sdk/go/sandbox.go) 的几个常用方法，省略 receiver 和参数名。

| 调用 | 返回值 | 作用 |
| --- | --- | --- |
| `Client.Create(ctx, Options)` | `(*Sandbox, error)` | 校验能力、固定镜像、创建并等待探针成功 |
| `Client.Get(ctx, id)` | `(*Sandbox, error)` | 查询目标，返回句柄，`Inspect(ctx)` 可刷新 Metadata |
| `Client.List(ctx)` | `([]Metadata, error)` | 获取当前后端的实例信息 |
| `Sandbox.Exec(ctx, argv...)` | `(Result, error)` | 执行一条前台命令，指定超时用 `Run(ctx, Command)` |
| `Files().Write(ctx, path, data)` | `error` | 上传，`WriteFrom` 接受 `io.Reader` |
| `Files().Read(ctx, path)` | `([]byte, error)` | 下载，`ReadTo` 校验后写入 `io.Writer` 并返回字节数和错误 |
| `Sandbox.Delete(ctx)` | `error` | 删除原来绑定的对象，释放临时工作区 |

`Client.Get` 按名字查当前实例。执行命令或者删除时，还要对照创建时保存的那份记录。[core.Sandbox](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/core/types.go) 除了 `ID`，还有一个 `Binding`，普通 JSON 请求里不带这个字段。

```go
// 摘自 internal/core/types.go，省略 JSON 标签
type Binding struct {
    UID         string
    PodUID      string
    ContainerID string
    StartedAt   string
    Restarts    int32
}
```

裸 Pod 对应的 UID 和 PodUID 是同一个值，SIG 驱动的 UID 则是父对象的 UID。Pod UID 能发现同名替换，Container ID、启动时间和重启次数还能发现 Pod 没变、里面的容器换了。Docker 重启同一个容器时 ID 可以不变，启动时间仍然有用。

这份数据还得跟后端一起保存。两个 kubeconfig 里的 `default` 可能是不同的集群，删掉重建的同名 Namespace 也有新的 UID。Kubernetes 端将 API 地址、Namespace UID、上下文等纳入目标范围，Docker 端使用 socket 路径和 Engine ID。再结合后端、驱动和命名空间计算本地存储路径。默认状态目录是 `~/.local/state/kube-sandbox`。

后端显示 Ready，本机却找不到对应的原始绑定，[Manager.annotate](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/manager.go) 就把观察结果标成 `Unbound`，只允许查看。可信客户端用绑定文件核对操作对象，集群权限仍由 RBAC 控制。

### 创建、使用和回收

顺着 `Manager.Create → Plan → create` 走一遍。先检查运行时和网络组合，校验 CPU、内存和 TTL，解析镜像并生成随机 ID。普通 Create 在 Plan 前就记下了开始时间。默认租期 15 分钟，允许 30 秒到 24 小时。创建阶段的 deadline 取租期截止时间和开始后 150 秒中较早的一个，还受上层 context 限制。花在解析和拉取镜像上的时间会占用这次租期。

后端返回 Ready 以后，Manager 先把绑定以 Pending 保存，再执行 `/ksb/helper probe`，检查 UID、GID 和工作区的实际读写条件。只有退出码为 0、stdout 恰好是 `ok\n`、stderr 为空，才保存 Ready 并返回句柄。应用启动后的端口检查还得单独做。

图中的 `Busy` 是持久化到本地的标记，`Unbound` 是查询时补充的状态。删除画的是一次清理流程，后端可能只观察到最后的结果。

![沙箱状态与操作前提](/images/ksb-lifecycle.png)

两次 Exec 都会调用 [perform](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/operations.go#L23-L60)。先通过 [flock](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/state/store.go#L241-L279) 取这个 ID 的非阻塞排他锁，加载绑定，检查 Ready 和租期。锁被占用时，另一个前台操作会直接失败。发请求前先把 Busy 写到磁盘，第一遍拿到退出码 2，这一次操作就结束了，状态恢复为 Ready，可以接着改代码。

如果只用内存里的 mutex，客户端崩溃后就丢了这次操作的状态。进程退出时文件锁也会释放，但磁盘上的 Busy 还在。下次查询能拿到锁，重新读取却仍然是 Busy，说明上一次操作没收尾。这时会显示 Failed，阻止继续派发。这个判断依赖几个进程使用同一个可信的本地状态目录。

`Client.Close` 只关闭客户端，释放整个环境要调 `Delete`。项目服务可以单独停止，普通沙箱目前没有 Stop、Resume 接口。控制端退出以后，PID 1 的到期计时器仍然有效，Pod 也设置了 `activeDeadlineSeconds`。比如 Docker 容器到期退出后，执行 `docker ps -a` 仍然可能看到 Exited 的容器。

运行 `ksb-server` 时，[collector](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/server/collector.go) 按配置定期调用 GC，默认间隔 30 秒。单独使用 CLI 或 SDK 需要安排 `ksb gc` 或 `client.GC(ctx)`。可以先用 `ksb gc --dry-run` 查看。`Manager.collect` 同时检查后端和原绑定的到期时间以及 UID。丢失绑定时宁可留下对象供管理员核查，也不按标签批量删除。

### 响应丢了怎么办

第一遍能收到 stderr 里的 `expected 19` 和退出码 2，就可以改完再跑。连接中途断了，先看断在哪一步。

| 中断位置 | 能够确认的事实 | 当前实现的处理 |
| --- | --- | --- |
| Kubernetes 创建请求发出，响应丢失 | 已知计划 ID，未必有 UID | 用脱离原取消信号的 3 秒 context 按原名查回，验证请求注解、命名空间 UID 和管理标签。无法确认就报 `OutcomeUnknown` |
| Docker Create 没拿到完整 ID | 容器可能已创建 | 不按名字猜测归属，保留 ID 线索供核查 |
| Docker 已拿到 ID，Start 失败或无响应 | 已知原容器，启动结果可能未知 | 不重发 Start，使用独立的 8 秒清理窗口按完整 ID 尝试删除 |
| Python 已追加一行，但结果没收全 | 无法确认副作用和完整输出 | 不重放，超时、取消、结果未知或输出超限会触发整箱回收尝试 |
| Pod 被替换或容器重启 | 新实例可能也叫原来的名字 | 拒绝沿用旧绑定。删除 Kubernetes 对象时还要带原 UID 前置条件 |

[Kubernetes 查回创建结果](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/kubernetes/backend.go#L150-L207)或[Docker 清理容器](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/backend/docker/backend.go#L33-L91)失败时，错误里会带上未确认的信息。SDK 调用方用 `errors.As` 从 `*sandbox.CreateError` 取回已知的 ID，或检查 `*sandbox.Error` 的 Code。

CLI 另有一份 [操作记录](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/cmd/ksb/journal.go#L204-L247)。比如针对某一次执行指定 `--key p95-run-1`，它会在调用 Manager 前独占创建 Pending 记录，保存目标、操作类型和请求指纹等。同一个 key 换参数或者换目标会冲突，同一请求再来则读取原记录。`ksb operation get --key p95-run-1` 和 `ksb operation list --pending` 可以离线检查。

[重读一条已完成的 Exec 记录](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/cmd/ksb/cli.go#L69-L101)可以查到退出码，记录里没有原命令、stdout 和 stderr。SDK 的 `Result.OperationID` 只标识这次调用。比如提交订单后断了连接，删掉沙箱也撤不回订单，得拿业务系统的请求 ID 去查结果。

### 从一份代码创建两个沙箱

临时工作区用完就删了。要把改好的 `main.py` 放到 Docker 和 Kubernetes 上各跑一遍，或者明天换台机器接着改，得先把文件保存下来。

对这个程序，保存代码、输入文件、镜像摘要和运行参数就够了。KubeSandbox 在 [internal/dev](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/dev/projects.go) 里把项目和运行实例分开。导入目录、ZIP 或指定 Git 版本后，项目库保存源码 ZIP、SHA-256 和配置。默认放在内存里，配了 PostgreSQL 可以跨服务重启保留。

如果把整个工作区保存下来，`runs.txt` 也可能一起带过去。想从空结果开始跑，先清掉旧输出，或者只导入源文件。

[Snapshot](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/dev/run.go#L141-L162) 把镜像改成当前实例实际使用的 `ResolvedImage`，导出工作区保存为新版本。原版本不被覆盖。归档逐文件读取，写入还在继续时不保证得到同一时刻的视图。内置过滤会跳过 `.git`、`.env*` 等常见目录和文件，写在源码里的密钥还得自己检查。ZIP 上限 16 MiB，解压后最多 64 MiB、5000 项。

容器的 snapshotter 保存的是根文件系统变更链，单独挂载的工作区可能不在里面。进程内存快照还要考虑地址空间、寄存器、文件描述符和外部连接。KubeSandbox 的项目快照只恢复文件和配置，依赖要重新安装，进程也要重新启动。

[Service.Launch](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/dev/run.go#L14-L107) 先调用 `s.images.Resolve(ctx, p.Image)`，再按 target 启 goroutine。两个后端拿到的是同一份归档和同一个摘要，避开了两次查询 Tag 时镜像发生变化的问题。之后各自执行 `Plan → CreatePlanned → ImportArchive`，单独写运行记录。一端失败时，另一端可能已经跑起来了。

启动本机服务后，可以按 [项目 CLI 的用法](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/docs/project-cli.md) 操作。下面假设 `./src` 只放准备导入的代码，`plan.json` 是已审核的项目运行配置，服务也已经配置两个后端。

```bash
./bin/ksb project import ./src --dry-run
rev=$(./bin/ksb project import ./src --config ./plan.json)
./bin/ksb project run "$rev" --target docker --target kubernetes
./bin/ksb project runs "$rev"
```

默认只恢复文件，带 `--start` 才按配置安装和启动。控制台还可以列目录、编辑文件和保存新版本。

如果启动的是 Web 服务，[preview](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/preview/manager.go) 在本机 `127.0.0.1` 上监听临时端口，通过 Exec 启动 helper relay，连接沙箱内部的 `127.0.0.1:端口`，转发 HTTP 或 WebSocket。前后两个 `127.0.0.1` 在不同的网络命名空间里。这条路径用不到 Ingress、NodePort 或 Docker 发布的业务端口。当前 [OpenPort](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/dev/ports.go) 只允许 `backend-default`。Docker 选 `none` 时可以 Exec 和传文件，端口预览会被拒绝。

### 完整跑两遍 Python 程序

SDK 和 CLI 都用开头的 `main.py`，各自创建一个新沙箱。为了方便验证，两次执行之间直接替换出错的那行代码，接入 Agent 时这一步交给模型。

在 KubeSandbox 仓库根目录用 Go 1.26 构建。在同一个 Bash 会话准备一个临时目录，把文章开头的程序保存为 `$demo/main.py`。下面固定刚才查到的 amd64 Manifest，想走一遍远程解析也可以把环境变量改为 `python:3.13`。

```bash
make build
demo=$(mktemp -d)
export KSB_HELPER="$PWD/bin/ksb-helper"
export PYTHON_IMAGE=docker.io/library/python@sha256:4ca8423dfe2f83e052f303093f7276642b5a493bec8dbb9bf57df3630ef4e115
```

Docker 需要本机 Linux amd64 Engine，支持 API v1.49、runc、内置 seccomp 和 CPU、内存限制，默认连接 `/var/run/docker.sock`。

使用 Kubernetes 则要先按 [部署说明](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/deploy/README.md) 准备好权限、支持 WebSocket Exec 和 Strict 补充组策略的集群以及 Linux amd64 节点。下面假定配置的上下文名为 `k3s-local`，有权限的安装者先执行一次，已经有专用命名空间时跳过第一条。只跑 Docker 可以跳过这两条命令。

```bash
kubectl --context k3s-local create -f deploy/namespace.yaml
make install-helper CONTEXT=k3s-local
```

#### 用 Go SDK

保存为 `$demo/demo.go`。这里让删除使用单独的超时，避免主请求取消以后，清理请求还没发出去就被取消。先返回 `run` 再决定是否 `log.Fatal`，否则 `os.Exit` 会跳过 defer。

```go
package main

import (
    "bytes"
    "context"
    "errors"
    "fmt"
    "log"
    "os"
    "time"

    sandbox "github.com/daemon365/kube-sandbox/sdk/go"
)

func main() {
    if len(os.Args) != 3 {
        log.Fatal("usage: demo docker|kubernetes main.py")
    }
    if err := run(os.Args[1], os.Args[2]); err != nil {
        log.Fatal(err)
    }
}

func run(backend, path string) (err error) {
    src, err := os.ReadFile(path)
    if err != nil {
        return err
    }
    old := []byte("len(samples) * 95 // 100")
    fixed := bytes.Replace(src, old, []byte("(len(samples) * 95 + 99) // 100 - 1"), 1)
    if bytes.Equal(src, fixed) {
        return errors.New("main.py does not contain the original expression")
    }

    ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
    defer cancel()
    opts := sandbox.Options{
        Image: os.Getenv("PYTHON_IMAGE"), CPU: "500m", Memory: "512Mi",
        TTL: 10 * time.Minute,
    }
    config := []sandbox.Option{sandbox.WithBackend(backend)}
    switch backend {
    case "docker":
        opts.Network = &sandbox.NetworkOptions{Mode: "none"}
    case "kubernetes":
        config = append(config, sandbox.WithKubeContext("k3s-local"), sandbox.WithDriver("pod"))
    default:
        return fmt.Errorf("unknown backend %q", backend)
    }
    client := sandbox.New(config...)
    defer client.Close()
    box, err := client.Create(ctx, opts)
    if err != nil {
        return err
    }
    defer func() {
        cleanup, stop := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
        defer stop()
        if e := box.Delete(cleanup); e != nil {
            err = errors.Join(err, fmt.Errorf("delete %s: %w", box.ID(), e))
        }
    }()

    for i, code := range [][]byte{src, fixed} {
        if err := box.Files().Write(ctx, "/workspace/main.py", code); err != nil {
            return err
        }
        r, err := box.Exec(ctx, "python", "main.py")
        if err != nil {
            return fmt.Errorf("exec %s: %w", r.OperationID, err)
        }
        if !r.OutputComplete || r.ExitCode == nil {
            return fmt.Errorf("incomplete result or signal %q", r.Signal)
        }
        fmt.Printf("stdout=%q stderr=%q exit=%d\n", r.Stdout, r.Stderr, *r.ExitCode)
        if *r.ExitCode != []int{2, 0}[i] {
            return fmt.Errorf("unexpected exit on run %d", i+1)
        }
    }
    data, err := box.Files().Read(ctx, "/workspace/runs.txt")
    if err != nil {
        return err
    }
    if string(data) != "1000\n19\n" {
        return fmt.Errorf("unexpected history %q", data)
    }
    return os.WriteFile(path+"."+backend+".txt", data, 0600)
}
```

选择对应的后端执行。两个都准备好了也可以直接比较结果。

```bash
go run "$demo/demo.go" docker "$demo/main.py"
go run "$demo/demo.go" kubernetes "$demo/main.py"
cmp "$demo/main.py.docker.txt" "$demo/main.py.kubernetes.txt"
```

每个后端预期打印两行。第二次只上传了改好的程序，下载的 `runs.txt` 里还留着第一次写进去的数，说明两次命令用的是同一份工作区。

```text
stdout="p95=1000\n" stderr="expected 19\n" exit=2
stdout="p95=19\n" stderr="" exit=0
```

#### 用 CLI

也可以直接用 `ksb`。下面的 Bash 函数在子 Shell 里运行，每次调用都创建新实例。第一遍预期返回 2，要单独处理，直接开 `set -e` 跑到底会在修复前就触发清理。

```bash
run_p95_sandbox() (
    set -eu
    target=$1
    case "$target" in
        docker)
            cli=(./bin/ksb --backend docker)
            net=none ;;
        kubernetes)
            cli=(./bin/ksb --backend kubernetes --context k3s-local --driver pod)
            net=backend-default ;;
        *) exit 1 ;;
    esac

    dir=$(mktemp -d "$demo/cli.XXXXXX")
    id=$("${cli[@]}" create --image "$PYTHON_IMAGE" --network "$net" \
        --cpu 500m --memory 512Mi --ttl 10m -o id)
    trap '"${cli[@]}" delete "$id"' EXIT

    "${cli[@]}" cp "$demo/main.py" "$id:/workspace/main.py"
    rc=0
    "${cli[@]}" exec "$id" -- python main.py >"$dir/out" 2>"$dir/err" || rc=$?
    printf 'stdout=%s stderr=%s exit=%s\n' "$(cat "$dir/out")" "$(cat "$dir/err")" "$rc"
    test "$rc" -eq 2
    grep -qx 'expected 19' "$dir/err"

    sed 's|len(samples) \* 95 // 100|(len(samples) * 95 + 99) // 100 - 1|' \
        "$demo/main.py" >"$dir/fixed.py"
    "${cli[@]}" cp "$dir/fixed.py" "$id:/workspace/main.py"
    "${cli[@]}" exec "$id" -- python main.py
    "${cli[@]}" cp "$id:/workspace/runs.txt" "$dir/runs.txt"
    printf '1000\n19\n' | cmp - "$dir/runs.txt"
    cat "$dir/runs.txt"
)

# 选择已准备好的后端
run_p95_sandbox docker
run_p95_sandbox kubernetes
```

`sed`、`grep` 和 `cmp` 都运行在本机。需要机器可读的结果可以在 `exec` 子命令加 `-o json`，[CLI](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/cmd/ksb/io.go#L28-L91) 会将原始字节编码到 `stdoutBase64`、`stderrBase64`，并返回 `exitCode`、`signal`、`outputComplete` 和 `error`。只看 Shell 的 `$?`，参数错误和 Python 自己返回 2 就分不开了。

切换后端，变化的只有连接方式和允许的网络配置。Kubernetes 例子沿用集群默认网络，需要隔离时提前部署并验证相应策略。已安装 SIG 控制器并配好权限的集群，还可以把 `WithDriver("pod")` 或 `--driver pod` 换成 `sig`。上传、执行、下载的代码都不用动。

## 总结

两次跑的都是 `python:3.13`。如果 `runs.txt` 里只有一行 19，我会先核对两次 Exec 的 Pod UID 和容器实例，再看 `/workspace` 挂的是不是同一个卷。要是多了一行 1000，就去查第一次执行时连接有没有断过，调用方有没有重发请求。

Python 返回非零退出码，Agent 还能照着错误信息改代码。最难处理的是文件已经写了，控制端却没收到执行结果。这时要是把 `OutcomeUnknown` 当成执行失败，原命令再跑一遍，文件里就可能多一行。

几个客户端共用本机状态目录时，操作同一个沙箱就要拿同一把文件锁。假如换成两台控制端，各自用自己的状态目录，一台还在等 Exec 返回，另一台已经准备回收沙箱。单机文件锁管不到另一台机器，这时候谁能续用这个实例，谁又能删掉它？

## 参考资料和源码

| 内容 | 本文使用的版本和入口 |
| --- | --- |
| 镜像引用和查询 | [distribution/reference v0.6.0](https://github.com/distribution/reference/blob/ff14fafe2236e51c2894ac07d4bdfc778e96d682/normalize.go)、[go-containerregistry v0.22.1](https://github.com/google/go-containerregistry/blob/8a72a424fdecb4caa14f2d525e5d2503331442b5/pkg/v1/remote/descriptor.go)、[go-digest v1.0.0](https://github.com/opencontainers/go-digest/blob/v1.0.0/digest.go) |
| 镜像格式和分发 | [OCI Image Spec v1.1.1](https://github.com/opencontainers/image-spec/blob/147f9c13cedb47a0c4d9a11a222961073d585877/manifest.md)、[Distribution Spec v1.1.1](https://github.com/opencontainers/distribution-spec/blob/v1.1.1/spec.md)、[Python 镜像记录](https://github.com/docker-library/repo-info/blob/98746d2c4f6d07bfbb087427283843f7ce3ddf47/repos/python/remote/3.13.md) |
| 容器创建 | [Docker CLI v29.7.2](https://github.com/docker/cli/blob/a7dcaa6fdb6ed04aacbfdc76357fdae01605609e/cli/command/image/pull.go)、[Moby v28.5.2](https://github.com/moby/moby/blob/89c5e8fd66634b6128fc4c0e6f1236e2540e46e0/daemon/start.go)、[containerd v2.2.0](https://github.com/containerd/containerd/blob/1c4457e00facac03ce1d75f7b6777a7a851e5c41/internal/cri/server/sandbox_run.go)、[OCI Runtime Spec v1.2.1](https://github.com/opencontainers/runtime-spec/blob/524fc0e1b8ab0180e2fc9abd31837a0f4ed1fd6b/config-linux.md) |
| 运行时隔离 | [runc v1.3.3](https://github.com/opencontainers/runc/blob/d842d7719497cc3b774fd71620278ac9e17710e0/libcontainer/standard_init_linux.go)、[gVisor release-20261231.0](https://github.com/google/gvisor/blob/5b39b1a8d9b259c3bae389fa3b323c35260460a4/pkg/sentry/kernel/task_syscall.go)、[Kata Containers 3.20.0](https://github.com/kata-containers/kata-containers/blob/c980b6e191e174053681fb30817736e040554c10/docs/design/architecture/README.md) |
| 命令执行和网络 | [Kubernetes v1.36.1](https://github.com/kubernetes/kubernetes/blob/756939600b9a7180fc2df6550a4585b638875e67/pkg/kubelet/server/server.go)、[client-go v0.36.1](https://github.com/kubernetes/client-go/blob/55ef15a9fb552182b78f7b1d0d09d618632dfe7f/tools/remotecommand/websocket.go)、[NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/)、[Calico 策略](https://docs.tigera.io/calico/latest/reference/resources/networkpolicy) |
| 沙箱控制器 | [Agent Sandbox v1.0.15 设计](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/docs/scope-and-layering.md)、[Sandbox CRD](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/k8s/crds/agents.x-k8s.io_sandboxes.yaml)、[WarmPool 控制器](https://github.com/kubernetes-sigs/agent-sandbox/blob/ad761ce1c5272ec8c3f5074fce2d3374b9ef6dc3/extensions/controllers/sandboxwarmpool_controller.go) |
| SDK 与工程实现 | [KubeSandbox f90d5362](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/README.md)、[Go SDK 示例](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/sdk/go/example_test.go)、[Manager](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/internal/app/manager.go)、[部署和权限](https://github.com/daemon365/kube-sandbox/blob/f90d5362ed0c7dae859bca6a2eda7f6b19a3c4c9dec15d6e192821f37afb9025/deploy/README.md) |

文中用到的 SDK、CLI、helper 和控制台都在 [github.com/daemon365/kube-sandbox](https://github.com/daemon365/kube-sandbox)。

