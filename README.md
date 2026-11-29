# douyin-fetcher

独立、轻量的本地抖音无水印视频与元信息获取 Skill（适用于 Antigravity / 通用命令行，可作为下游创作工具如 Content Alchemist 的上游数据抓取模块）。

## 核心特性

- **零外部运行时依赖**：纯 Windows PowerShell + 系统内置 `curl.exe` / 本地 Edge 或 Chrome，无需 Python、Node.js、Docker 或付费第三方 API。
- **三级本地解析引擎**：
  1. `mobile_web`：模拟移动端轻量探测 `iesdouyin.com` 分享页；
  2. `browser_cdp`：自动调用本机 Edge/Chrome 无头模式 + `.NET ClientWebSocket`（CDP）捕获官方 `/aweme/v1/web/aweme/detail` 响应，获取高清无水印 H.264 `.mp4` 与完整元信息；
  3. `yt-dlp`：如本机已安装 `yt-dlp`，自动兜底并支持浏览器 Cookie / `cookies.txt`。
- **完整输入兼容**：支持一条或多条抖音分享整段文案、`v.douyin.com` 短链或完整链接，支持 `-InputFile` 批量文件。
- **严格校验与如实报错**：下载后自动校验 HTTP 状态、MIME 与 MP4 `ftyp` 文件头；失败时如实返回错误原因，不编造元信息或路径。
- **严格职责边界**：仅负责获取并返回原始素材（`.mp4` + 结构化 JSON 元信息），不内置自动总结或改写行为。

## 部署到 Antigravity 全局技能目录

将本仓库克隆至 `~/.gemini/config/skills/douyin-fetcher`（Windows 为 `C:\Users\<你的用户名>\.gemini\config\skills\douyin-fetcher`）：

```powershell
git clone https://github.com/heimian-byte/douyin-fetcher.git "$env:USERPROFILE\.gemini\config\skills\douyin-fetcher"
```

## 命令行快速使用

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ".\scripts\fetch_douyin.ps1" `
  -Urls "https://v.douyin.com/xxxxxx/" `
  -OutputDir ".\downloads" `
  -ResultJsonPath ".\downloads\result.json"
```

详细参数、输出 JSON 契约（Output Contract）与兜底说明请参阅 [SKILL.md](./SKILL.md)。
