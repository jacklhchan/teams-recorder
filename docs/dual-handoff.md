# Astra 會後定稿雙送

## 點樣啟用

1. 開啟 Recorder → Settings → Recording → Teams。確認已開啟會後轉錄及 GPT-6.3 Astra High。
2. 保持現有 Your dot 設定。開啟「同時交畀 DSH」只會授權之後開始嘅 Teams 自動錄音同 Webinar。兩個開關獨立。
3. Astra 儲存定稿後，按會後提示嘅「交收…」，或者返到上述設定按「交收紀錄同項目…」。揀一場或勾選同一系列嘅多場會議，逐項核對客戶、項目全名同 ID，再按「確認並交畀 DSH」。未勾選嘅場次唔會自動加入系列。清單空白時按「重新核對」。
4. DSH 會顯示待送、已收妥、最後收妥時間或錯誤。失聯後會分別等 5、30、120、300、600 秒再試，之後可手動重試。新開嘅 App 會接續原本嘅工作。改項目前先按「撤權」，收到確認先揀另一個。離線時 DSH 仍可能讀到舊稿，直到 Mac mini 收到撤權為止。
5. Privacy Mode 會暫停連線、正文讀取及重試。關閉 DSH 會取消待送工作。已確認收妥嘅稿可逐場撤權。關閉自動 Dot 會停止新版本自動分享及撤回由 418 管理嘅自動授權，手動同舊版分享保留。

## 驗收含義

- 兩邊使用同一個已儲存嘅原版 Astra 會後稿。即時字幕、音訊、編輯器草稿、一般轉錄供應商、會議紀錄都唔會進入自動雙送。重新跑 Astra 有新定稿時，同一場嘅授權會沿用。檔案變更令驗證失敗時會暫停傳送。
- Your dot 嘅事件只有 metadata。客戶端要逐頁讀取至 next_offset 為 null，按完整 UTF-8 內容計算 SHA-256，再以 request_id、transcript_sha256 呼叫 recorder_ack_shared_transcript。只讀未確認會顯示「已提供全文，等候收妥確認」。舊客戶端可以繼續讀稿。回條唔代表完成整理。
- DSH 透過私人 SSH alias hermes-mini 嘅固定命令接收。正文只經 stdin 傳送。上限為每稿 4 MiB，超過上限唔會截短。DSH 由登記名單核實登入、項目、版本同全文雜湊，完成持久寫入先發回條。更換項目、刪除或重建項目目錄可能需要重新登記。
- Presales Project Chat 可請佢用 recorder_meetings 列出本項目已授權嘅 Astra 稿。私人 Main 可跨已授權項目查詢。讀全文時每頁最多 3,500 字元，需要一次批准，內容可能保留喺對話及交畀所選模型。撤權會阻止之後再讀，已分享至對話嘅文字唔會自動刪除。收妥後唔會自動呼叫模型或摘要。

## 管理

本機私人資料夾位於 ~/Library/Application Support/Local Meeting Recorder/，DSH/delivery.json 只保存收件項目、版本、授權同傳送狀態。Dot 繼續用 Your dot/，新增 automatic-requests/、automatic.json 同 readback/。Mac mini 私人儲存位置為 ~/Library/Application Support/DeepSeek-Harness/RecorderBridge/。請參閱 [接收端](../scripts/dsh_receiver/README.md) 同 [聊天工具及還原程序](../scripts/dsh_chat/README.md)。

還原前先關閉 DSH 及處理待撤權嘅工作，等 Recorder 同兩個 DSH 服務全部閒置。正常退出 Recorder，驗證並解壓 417 ZIP，替換原來嘅 Staging App，再重新載入現有 Dot Tunnel。保留本機佇列同私人儲存。417 讀唔到 418 新增嘅自動佇列及回條。Mac mini 可獨立回復兩個 overlay，保留已儲存嘅稿。若其他 session 已更新 overlay，請只移除 Recorder 新增嘅註冊項。
