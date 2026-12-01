# 拾音 Shiyin：任務

> 只列還沒完成的任務。做完、照「驗證」實際跑過，就從這裡刪掉，跑了什麼、結果如何寫在 commit 訊息。
> 舊的任務和驗證紀錄都在 git：3.4.0 以前 `git show b621ed6:docs/tasks.md`（requirements、design 裡的舊任務編號都指那一份）；Windows 版的 W0～W9（含 T-W#）`git show 0419550^:docs/tasks.md`；2026-11-29 整理前（等使用者在真的電腦上點、等回報者回覆的那些）`git show ac1c30b:docs/tasks.md`。
>
> - `[ ]` 還沒做；`[~]` 程式完成，剩下的驗證要等使用者
> - 新任務照 SDD：先寫進 `requirements.md`、改 `design.md`，再加到這裡
> - 需求見 `requirements.md`，設計見 `design.md`（以下簡稱 §），Windows 見 `design-windows.md`

## 拾音雲端（R136、R137，design §109、design-windows §11.67）

Mac、Windows 的帳號（拾音雲端／公司的伺服器／只用這台電腦）、方案和用量、額度用完、分享的密碼連結和只能看都做完了，接假的雲端（`scripts/dev/fake-cloud-server.py`）驗過；剩下等伺服器和上線。

- [ ] **CA6 伺服器那邊**（私人伺服器專案的雲端版，另一個 session）：§109.2 的 API（雲端版的 `info.cloud`、`account`、`X-Shiyin-Workspace`、`quota_exceeded` 的欄位；公司版、雲端版的 `linkAccess`、`viewOnly`、密碼連結和 `X-Shiyin-Share-Password` 的百分比編碼）。驗證：Mac DEBUG（`-cloudServerURL`）、Windows 虛擬機（`--set cloudServerURL=`）接真的雲端伺服器走一次引導、舊用戶的彈窗、帳號頁、額度用完、分享、從連結匯入。
- [ ] **雲端上線**（R136.8、R136.9）：Mac `CloudService.released`、Windows `CloudService.Released` 改成 true，`defaultURL`／`DefaultUrl` 換成定下來的網址（伺服器專案 Q8）；官網的隱私段落、使用說明加拾音雲端（website.md 先寫）。驗證：正式版（不帶 DEBUG 參數）的引導有帳號那一步、舊用戶跳一次彈窗；`node site/build.mjs` 建得起來。

## 使用說明、官網

- [ ] **Windows 的官網截圖**：Mac 的已經照 website.md §16.5 重拍；Windows 版用同一份示範會議（`scripts/dev/site-shots/make-demo-*.py`）在虛擬機重拍（150%、`C:\ShiyinDemo`，website.md §16.4），分享預覽圖（`site/og.html`）跟著重產、`?v=` 加一。驗證：`node site/build.mjs` 建得起來、Windows 頁中英日看過。

## 發布後

- [ ] **回覆 GitHub #31**（smilehappy126）：詞彙表的群組（R126）、轉錄時先放有關的詞（R124）都做好了，說是哪一版。
- [~] **GitHub #37 藍牙耳機實測**（§50.6）：麥克風改用 IO proc，這台 Mac 能測的都驗過（換預設輸入、別的 app 開關語音處理、改取樣率、換麥克風）。剩 AirPods 這類藍牙耳機：當麥克風錄音、錄音中切換通話模式、拔掉，要使用者或回報者實測。驗證：錄音中選單列的麥克風指示燈不閃、log 沒有一直出現 `microphone interrupted`、錄音檔的麥克風聲道連續。

## Developer ID 簽章（R140，design §112）

- [ ] **DV0 帳號、憑證、金鑰**（使用者）：帳號啟用後把 Team ID 填進 §112.1、§112.3；Xcode 建「Developer ID Application」憑證；App Store Connect 建 API 金鑰、`notarytool store-credentials shiyin-notary`。放進 GitHub secrets 要使用者同意。驗證：`security find-identity -v -p codesigning` 看得到 Developer ID；`xcrun notarytool history --keychain-profile shiyin-notary` 不報錯。
- [ ] **DV1 過渡版的 app 內更新**（§112.3）：`checkSignature` 也接受 Developer ID 的條件，跟下一次發布一起出。驗證見 §112.3（DEBUG 用 Developer ID 簽的假新版裝得上，ad-hoc 和別的 Team ID 簽的被擋）。
- [ ] **DV2 簽章、公證**（§112.2）：`build-app.sh`、`make-dmg.sh`、`release.yml`、`Resources/Shiyin.entitlements`、`export-signing-cert.sh --devid`、`scripts/ci/` 匯入 Developer ID。驗證：本機 `make-dmg.sh` 的 DMG 照 §112.2 的 `spctl`、`stapler validate` 都過；Hardened Runtime 下 DEBUG `record-sim`、轉錄（Breeze、Qwen3-ASR）、說話者辨識照常；使用者用正式版真的錄一段（麥克風＋電腦聲音）、截一張圖；CI 手動執行一次（不發布）。
- [ ] **DV3 鑰匙圈換 service**（§112.4）：驗證見 §112.4（要使用者在電腦前按一次允許）。
- [ ] **DV4 權限的說明、安裝說明、官網**（§112.5、§112.6）：一次的提示；安裝說明 PDF 重產；website.md 先改再改官網。驗證：`seedfixtures` 的 DEBUG 第一次打開看到提示，按「知道了」後重開不再出現，沒完成引導的不出現；PDF 只剩拖進應用程式；`node site/build.mjs` 建得起。
- [ ] **DV5 發布**：過渡版發布 → usage_daily 大部分人升上去 → Developer ID 版（DV2～DV4）；發布說明寫要重新允許權限、從太舊的版本更新要到官網下載一次。驗證：發布後用瀏覽器下載 DMG，在另一個使用者帳號打開，不被擋。

## 等使用者決定

- [ ] **Windows 的程式碼簽章**（design-windows §14.1）：要不要用自己的名義申請 SignPath Foundation 的免費簽章（申請下來前 SmartScreen 顯示「不明的發行者」）；申請下來後 CI 簽安裝檔，更新加上「新版的簽署者跟目前的相同」（§14.2）。驗證：下載的安裝檔「內容 → 數位簽章」看得到簽章、SmartScreen 顯示發行者；簽署者不同的更新被拒絕。

## 会中提问助手（RF71，design §F46；2026-11-10 用户确认第一版）

- [~] **COACH4 真实会议体验**：第一版已完成，DEBUG／Release 构建、本地化、19 项核心逻辑和 23 项隔离应用集成检查通过；还差真实麦克风及真实整理工具下的字幕延迟、问题相关性、30 秒频率、响应耗时和额度消耗，以及实际录音窗口中的按钮与滚动体验。
- [~] **LIVE1 会中复核显示体验**（R2.6、§F52）：用真实麦克风和已安装的 Qwen 模型检查两个实时引擎的复核替换、跨段短暂重复、长会回滚和实际延迟；不使用真实会议或密钥作为自动测试数据。

## 简体中文（RF70，design §F45、DF151；2026-11-10 使用者新需求）

- [~] **ZH1 真实录音与 Qwen、实时识别**（§F45.3）：Mac 构建、本地化检查、23 项简体回归、隔离应用的合成中文 Breeze 转录、假模型繁体记录转简体、Markdown／Word／PDF 导出已通过；`dump-golden` 成功生成 367 份文件，144 份非中文内容与原标准答案一致（HTML 仅注释变化），旧繁体默认说话者识别保持兼容。还差：
  - 真实麦克风录音的实时暂定／定稿文字；Qwen3-ASR 模型在本机尚未安装，需模型就绪后用中文、粤语录音各跑一次，确认逐字稿和记录为简体。日文真实录音的回归也保留（自动检查已确认日文提示词、模板、导出未改字）
- [ ] **ZH2 Windows 跟上**（RF70.6、§F45.5）：上游 4.8.1 已加入简体界面和只换字的简体输出；本 fork 的大陆用词、简体提示词及默认输出策略仍需同步，重跑 `dump-golden` 更新 `shared/golden/`，`dotnet test` 通过
- [ ] **ZH3 官网**：README 和 DMG 安装说明源文件已转简体；官网的中文文案、示范界面及字体尚未适配。网站同时介绍 Mac、Windows，更新时要明确 Windows 仍待简体适配，旧截图、介绍视频不能当作新版实测
