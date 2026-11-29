---
name: douyin-fetcher
description: >-
  Use this skill when the user or a downstream workflow (such as Content Alchemist)
  needs to download one or more watermark-free Douyin (.mp4) videos from Douyin share
  links (v.douyin.com, douyin.com, iesdouyin.com, or full share text) and obtain
  structured raw video metadata (title, author, description, duration, local file path).
  This skill is strictly an upstream raw-asset fetcher and does not summarize or rewrite
  video content.
---

# Douyin Fetcher（抖音无水印视频与元信息获取）

独立、轻量的本地抖音视频素材抓取工具。采用零依赖三级本地解析引擎（无需 Docker、无需 Python/Node、无需付费 API）：优先快速移动端解析，自动回退至本机 Edge/Chrome 无头浏览器 CDP 捕获官方 `aweme/detail` 接口下载无水印高清 `.mp4`，并支持 `yt-dlp` + 浏览器 Cookie 兜底。

## 职责边界（必须严格遵守）

1. **只获取并返回原始素材**：本 Skill 作为上游数据工具（例如服务于下游创作 Skill `Content Alchemist`），唯一职责是下载无水印 `.mp4` 文件并返回结构化视频元信息（标题、作者、简介、时长、本地路径等）。
2. **禁止自动总结视频内容**：完成下载后，**不要**自动总结视频内容、提炼观点、分析脚本、转写文案或生成二创内容——除非用户在本次对话中明确提出额外要求，或已将输出移交下游 Skill 处理。
3. **禁止编造结果**：任何链接解析或下载失败时，必须如实返回脚本输出的原始 `error` 信息，绝不臆测或伪造标题、简介、时长或文件路径。

---

## 执行步骤

### 1. 调用抓取脚本

核心脚本位置：[fetch_douyin.ps1](./scripts/fetch_douyin.ps1)

脚本支持直接传入完整抖音分享文案（含中文前后缀）、`v.douyin.com` 短链或完整链接，支持一次传入多个链接。

#### 单条或多条链接下载

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\skills\douyin-fetcher\scripts\fetch_douyin.ps1" `
  -Urls "https://v.douyin.com/xxxxxx/" `
  -OutputDir "<目标输出目录>" `
  -ResultJsonPath "<结果JSON保存路径>"
```

多条链接可用逗号分隔数组传入 `-Urls "链接1","链接2"`，或直接将整段包含多条链接的文本写入文件后通过 `-InputFile` 传入：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\skills\douyin-fetcher\scripts\fetch_douyin.ps1" `
  -InputFile "<含链接的文本文件路径>" `
  -OutputDir "<目标输出目录>" `
  -ResultJsonPath "<结果JSON保存路径>"
```

> **网络说明**：脚本需要访问 `v.douyin.com`、`www.iesdouyin.com` 与抖音视频 CDN。如果在无外网权限的沙箱中执行报错（如 curl exit 6/7/28），请在具备网络权限的环境下重新执行该单条脚本命令。

#### 常用可选参数

| 参数 | 说明 |
| :--- | :--- |
| `-Urls <string[]>` | 一个或多个抖音链接/分享文案 |
| `-InputFile <path>` | 从 UTF-8 文本文件批量提取抖音链接 |
| `-OutputDir <path>` | `.mp4` 与 `.meta.json` 保存目录（默认 `.\downloads`） |
| `-ResultJsonPath <path>` | 将汇总 JSON 额外保存为 UTF-8 文件（推荐，避免终端编码干扰） |
| `-MetadataOnly` | 仅提取结构化元信息，不下载 `.mp4` 文件 |
| `-NoSidecar` | 不在视频同目录生成 `.meta.json` 伴随文件 |
| `-ForceBrowser` | 跳过移动端 SSR 探测，直接使用本机 Edge/Chrome CDP 引擎 |
| `-SkipBrowserFallback` | 禁用本机浏览器 CDP 引擎 |
| `-CookieFile <path>` | 兜底使用 `yt-dlp` 时传入 Netscape 格式 `cookies.txt` |
| `-CookiesFromBrowser <name>` | 兜底使用 `yt-dlp` 时直接读取浏览器 Cookie（如 `edge` / `chrome` / `firefox`） |
| `-ForceYtDlp` | 跳过前两级引擎，直接使用 `yt-dlp` |
| `-SkipYtDlpFallback` | 禁用 `yt-dlp` 自动兜底 |

---

### 2. 验证执行结果

检查脚本输出的 JSON（或 `-ResultJsonPath` 指向的 UTF-8 JSON 文件）：

- 当 `items[i].status == "ok"` 时，确认 `file_path` 存在且 `file_size_bytes > 0`（脚本已内置 HTTP 状态、Content-Type 与 MP4 `ftyp` 文件头校验）。
- 当 `items[i].status == "error"` 时，直接向用户或下游 Skill 如实回报 `error` 字段内容。

#### 返回 JSON 结构（Output Contract）

```json
{
  "total": 1,
  "succeeded": 1,
  "failed": 0,
  "output_dir": "C:\\path\\to\\downloads",
  "items": [
    {
      "status": "ok",
      "source_url": "https://v.douyin.com/xxxxxx/",
      "resolved_url": "https://www.douyin.com/video/7345678901234567890",
      "aweme_id": "7345678901234567890",
      "media_type": "video",
      "title": "视频标题",
      "author": "作者昵称",
      "author_id": "作者抖音号",
      "author_signature": "作者简介",
      "description": "完整视频文案与话题标签",
      "duration_ms": 42500,
      "duration_sec": 42.5,
      "duration_formatted": "00:42",
      "create_time": "2026-10-01T12:00:00+08:00",
      "file_path": "C:\\path\\to\\downloads\\7345678901234567890_视频标题.mp4",
      "file_size_bytes": 5242880,
      "metadata_path": "C:\\path\\to\\downloads\\7345678901234567890_视频标题.meta.json",
      "engine": "mobile_web",
      "error": null
    }
  ]
}
```

### 3. 向用户或下游汇报

直接以简洁的结构化形式返回结果（视频标题、作者、简介、时长、本地 `.mp4` 路径、文件大小；若失败则列出失败原因），**不要附加内容总结或解读**。

---

## 故障排查与 `yt-dlp` 兜底说明

- **纯图文作品**：若链接指向抖音图文（无视频流），脚本会如实报错提示为图文作品，不会生成损坏的 `.mp4`。
- **风控 / 登录可见 / 页面结构变更**：
  1. 若本机已安装 `yt-dlp`，脚本会自动尝试兜底；若需登录态，可追加 `-CookiesFromBrowser edge`（或 `chrome`）或 `-CookieFile <cookies.txt>`。
  2. 若本机尚未安装 `yt-dlp`，可通过以下命令轻量安装单文件工具（无需 Docker）：
     ```powershell
     winget install yt-dlp.yt-dlp
     ```
     或将 `yt-dlp.exe` 放至 `$env:USERPROFILE\.gemini\config\skills\douyin-fetcher\scripts\bin\yt-dlp.exe`。
