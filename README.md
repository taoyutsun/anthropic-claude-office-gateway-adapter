# anthropic-claude-office-gateway-adapter

這是一個非官方的本機 Gateway Adapter，用來讓 Claude for Office 的 Gateway 模式串接第三方 LLM provider。

本專案會在你的 Windows 電腦上啟動一個 Anthropic-compatible `/v1/messages` gateway，將 Claude for Excel、PowerPoint、Word 的請求轉接到 Ollama、OpenAI-compatible provider，或實驗性的 Codex app-server bridge，並透過 localhost.run 產生可供 Office 外掛連線的 HTTPS Gateway URL。

English version: [README.en.md](README.en.md)

## 這個專案解決什麼問題

Claude for Office 的 Gateway 模式需要一個 Anthropic-compatible HTTPS gateway。但很多可用的模型服務其實是 Ollama API、OpenAI-compatible API，或本機 Codex runtime 介面。

這個 adapter 負責補上中間缺口：

- 對 Claude for Office 提供 Anthropic Messages API 外觀。
- 對上游支援 Ollama local/cloud model。
- 對上游支援 Google、NVIDIA 等 OpenAI-compatible API。
- 可選擇使用 Codex app-server bridge，以獨立 Codex OAuth 狀態測試 GPT-5.5。
- 使用 localhost.run 將本機 HTTP gateway 暴露成 HTTPS URL。
- Windows 啟動器會自動啟動 proxy、tunnel，並列印 Office 要貼上的 Gateway URL 與 Token。

本專案不是 Anthropic、Microsoft、OpenAI、Ollama、Google、NVIDIA 或 localhost.run 的官方專案。

## 適用環境

目前主要針對：

- Windows 11。
- Claude for Office add-ins 的 Gateway 模式。
- Python 3.10 或更新版本。
- Windows OpenSSH Client。
- 建議使用已註冊 localhost.run 帳號與 SSH key。

這是一套 Windows-first 的 PowerShell 啟動器。WSL 不是必要條件；舊版程式中仍保留少數 WSL fallback hook，但公開版部署不需要依賴 OpenClaw 或 WSL。

## 專案結構

```text
.
├─ README.md
├─ README.en.md
├─ LICENSE
├─ NOTICE
├─ CITATION.cff
├─ SECURITY.md
├─ docs/
├─ examples/
│  └─ ClaudeOfficeProviders.env.example
└─ windows/
   ├─ Start-Claude-Office-CodexBridge.bat
   ├─ Start-Claude-Office-CodexBridge.ps1
   ├─ Start-Claude-Office-CodexBridge-Login.bat
   ├─ Start-Claude-Office-CodexBridge-Login.ps1
   ├─ ClaudeOfficeLauncherProfiles.CodexBridge.json
   ├─ ClaudeOfficeProxy.py
   ├─ ClaudeOfficeOpenAIAdapter.py
   ├─ ClaudeOfficeCodexRuntimeGateway.py
   ├─ ClaudeOfficeProviders.env.example
   ├─ ClaudeOfficeCodexBridgeWatchdog.ps1
   ├─ ClaudeOfficeWatchdog.ps1
   └─ requirements.txt
```

## 快速開始

### 1. 安裝必要工具

請先安裝：

- Python 3.10 或更新版本，並確認 `python` 可在 PowerShell 中執行。
- Windows OpenSSH Client，並確認 `ssh` 可在 PowerShell 中執行。
- 至少一種上游模型來源。以下是我目前實測過的範例，不代表只能使用這些 provider：
  - Ollama local / Ollama Cloud。
  - Google Gemini API key。
  - NVIDIA API key。
  - Codex CLI login，用於實驗性的 E1 CodexBridge GPT-5.5 profile。Codex CLI 不是本 repo 內建，需要另外安裝與登入。
  - 其他 OpenAI-compatible provider，可透過新增或複製 `openai-chat-compat` profile 串接。

安裝 Python 套件：

```powershell
cd .\windows
python -m pip install -r requirements.txt
```

### 2. 建議設定 localhost.run SSH key

Office add-in 通常需要 HTTPS URL。這個專案使用 localhost.run 把本機 gateway 暴露成 HTTPS。

建議註冊 localhost.run 帳號並加入 SSH key，這通常比匿名 `nokey@localhost.run` 穩定，也較有機會在重新連線時保留類似的 hostname。

建立 SSH key：

```powershell
ssh-keygen -t rsa -b 4096 -f "$env:USERPROFILE\.ssh\localhost_run" -C "localhost.run"
```

顯示 public key，並把它加入 localhost.run 帳號：

```powershell
Get-Content "$env:USERPROFILE\.ssh\localhost_run.pub"
```

啟動器會自動尋找：

```text
%USERPROFILE%\.ssh\localhost_run
```

如果你的 key 放在其他位置，可以設定：

```powershell
$env:CLAUDE_OFFICE_LOCALHOSTRUN_SSH_KEY = "C:\path\to\your\private_key"
```

如果沒有設定 SSH key，啟動器會 fallback 到 `nokey@localhost.run`，但穩定性較差，hostname 也更容易改變。

### 3. 設定 provider API key

如果要使用 Google 或 NVIDIA profile：

```powershell
cd .\windows
Copy-Item .\ClaudeOfficeProviders.env.example .\ClaudeOfficeProviders.env
notepad .\ClaudeOfficeProviders.env
```

只填你會用到的 key。

如果使用 Ollama profile，請確認 Ollama 已安裝，且選到的模型可用。啟動器會檢查 `http://127.0.0.1:11434`，必要時會嘗試啟動 Ollama。

如果使用 E1 CodexBridge GPT-5.5，需要先有可執行的 Codex CLI 環境。Codex CLI 是 OpenAI 官方工具，不會隨本 repo 一起安裝。

依照 [OpenAI Codex CLI 文件](https://developers.openai.com/codex/cli)，目前可用 npm 安裝：

```powershell
npm i -g @openai/codex
codex --version
```

第一次使用前，需要完成 Codex 登入。你可以先直接執行 `codex` 依提示登入，或使用本專案提供的 login helper；Codex 認證行為可參考 [OpenAI Codex authentication docs](https://developers.openai.com/codex/auth)：

```powershell
.\Start-Claude-Office-CodexBridge-Login.bat
```

這個 helper 會使用獨立的 Codex home，不會直接讀寫你主要的 `%USERPROFILE%\.codex`：

```text
%USERPROFILE%\.codex-lab
```

請不要提交或分享 `%USERPROFILE%\.codex-lab\auth.json`。

### 4. 啟動 adapter

```powershell
.\Start-Claude-Office-CodexBridge.bat
```

選擇模型 profile 後，啟動器會啟動本機 proxy、HTTPS tunnel，並印出：

```text
Gateway URL : https://....lhr.life
Token       : <每次啟動自動產生的 token>
```

Gateway URL 會自動複製到剪貼簿。Token 請直接使用啟動器畫面中印出的值。

### 5. 在 Claude for Office 中登入 Gateway

在 Claude for Excel、PowerPoint 或 Word：

1. 開啟 Claude add-in。
2. 選擇 Gateway / Bedrock / Vertex 之類的替代登入方式。
3. 選擇 Gateway。
4. 貼上啟動器印出的 `Gateway URL`。
5. Token 欄位貼上啟動器印出的 `Token`。
6. Continue。

登入後，建議先問一個簡單問題，確認對話正常，再測試小範圍 Office 操作，例如讀取或寫入選取的儲存格。

## 模型 Profile

模型選單設定在：

```text
windows\ClaudeOfficeLauncherProfiles.CodexBridge.json
```

目前內建 profile 是已測試過的範例，不是 provider 限制清單：

- Ollama local/cloud models。
- Google OpenAI-compatible API profiles。
- NVIDIA OpenAI-compatible API profiles。
- 實驗性的 CodexBridge GPT-5.5 profile。

若要新增 OpenAI-compatible provider，可以複製既有 `openai-chat-compat` profile，並修改：

- `displayName`
- `upstreamModel`
- `upstreamBaseUrl`
- `upstreamTokenEnv`
- `envFile`

## localhost.run 注意事項

這個 adapter 需要 public HTTPS URL，因為 Office add-in 通常無法穩定連到任意本機 HTTP service。localhost.run 可以快速建立到本機 proxy 的 HTTPS tunnel。

建議使用註冊帳號與 SSH key。匿名 `nokey@localhost.run` 可用於快速測試，但不建議長時間使用。

如果你需要固定正式網域，建議使用可提供 static domain 的 tunnel 服務，或把 gateway 部署到自己控制的 server。

## 限制

- 這是本機 adapter，不是 production hosted gateway。
- 免費 tunnel 可能會中斷或更換 hostname。
- Provider rate limit 仍然會生效。
- Office tool calling 的成功率取決於模型是否能穩定遵守結構化工具指令。
- CodexBridge 仍屬 experimental，依賴本機 Codex CLI app-server 行為。
- 範例模型清單僅供參考，provider 的模型名稱與可用性可能變動。

## 疑難排解

請參考：

- [Architecture](docs/architecture.md)
- [localhost.run setup](docs/localhost-run.md)
- [Troubleshooting](docs/troubleshooting.md)
- [Release checklist](docs/release-checklist.md)

## 授權

本專案採用 [Apache License 2.0](LICENSE)。

若你重新散布或修改本專案，請依 Apache-2.0 條款保留 `LICENSE` 與 `NOTICE`。如果你在文章、教學或研究中引用本專案，可參考 [CITATION.cff](CITATION.cff)。

