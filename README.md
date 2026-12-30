# Daemon365 技术博客

[daemon365.dev](https://daemon365.dev/) 记录 Go、云原生和工程实践。开发环境使用 Git、Hugo 0.154.5 Extended 和 Python 3，检查脚本只依赖 Python 标准库。

## 本地预览

首次克隆时只需初始化当前使用的 [Daemon 主题](https://github.com/daemon365/hugo-theme-daemon)。

```sh
git clone https://github.com/daemon365/blog.git
cd blog
git submodule update --init themes/hugo-theme-daemon
hugo server -D
```

打开 <http://localhost:1313/> 预览，`-D` 会包含草稿。以后拉取博客更新后，再运行一次上面的子模块命令，同步到博客指定的主题版本。

## 写文章

在 `content/post/<分类>/` 下新建 Markdown 文件，例如 `content/post/go/scheduler.md`。图片放在 `static/images/`，正文用 `/images/...` 引用，并写明图片表达的内容。

```markdown
---
title: "Go 调度器如何选择下一个 goroutine"
date: 2026-03-01T10:00:00+08:00
description: "从本地队列、全局队列和工作窃取三个角度，梳理 Go 调度器的执行顺序。"
categories: ["go"]
tags: ["go", "gmp"]
series: ["Go 运行时"]
seriesOrder: 1
---

## 调度队列

![Go 调度器的本地队列和全局队列](/images/gmp.png)
```

- 同一系列沿用相同的 `series` 名称，按阅读顺序递增 `seriesOrder`。独立文章可省略这两项。
- `showToc` 默认开启。使用二至四级标题组织目录，短文可设置 `showToc: false`。
- 用 `description` 概括文章要解决的问题。保留原始发布日期 `date`，只有正文有实质更新时才设置 `lastmod`，时间格式与 `date` 相同。

## 检查与发布

在博客根目录运行与 CI 相同的构建和离线检查。

```sh
hugo --minify
cp public/tags/go/index.xml public/tags/golang/index.xml
python3 scripts/check_site.py public
```

复制订阅文件是为了让合并前的 `/tags/golang/index.xml` 地址继续可用。检查覆盖 RSS 和其他 XML、搜索索引、站内链接、锚点及图片路径，外部链接需另行确认。生成的 `public/` 无需提交。

只改文章时，提交文章和图片后推送博客的 `master`。如果同时修改了主题，按以下顺序发布。

1. 在 `themes/hugo-theme-daemon/` 中切换到 `master`，完成主题修改、提交并执行 `git push origin master`。
2. 回到博客根目录，执行 `git add themes/hugo-theme-daemon` 记录新主题版本，连同博客改动一起提交，再执行 `git push origin master`。

博客的拉取请求会运行构建和检查。推送到博客 `master` 后，GitHub Actions 在检查通过后部署到 GitHub Pages。
