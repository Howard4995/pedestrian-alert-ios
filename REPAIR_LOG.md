# 第1輪修復紀錄（2026-12-20，未推送、未編譯 IPA）

原則：fail-closed、誠實降級、警告邏輯在原生。無法真修者標殘留。

## P0
1. 平滑封頂：接近方向不經 EMA，只以步速+2.5m/s 物理上限限幅；遠離才 EMA。
2. 深度圖齡：已知障礙深度與未知快取皆以步速×圖齡補償接近。
3. Coasting：距離以步速外推、等級重算，不凍結。
4. 未校準：融合改偏近（min+差距15%，不平均稀釋）；等級以不確定性折減距離判定（0.70–0.85）。
5. 閃避車道：外緣須在目標距離可見半寬內，視野外不導；框貼邊半寬加餘裕；未知障礙半寬用區塊 lat p10–p90 實測。
6. 目標略偏（>0.15m）往反側閃；排序實測 TTC 與先驗換算等效距離不混比。
7. Roll ≤25°：Geometry 3D 射線補償（距離/橫向/深度換算/盲區），>25° 仍暫停。符號需真機驗證。
8. 近距離橫向盲區：danger 距離可見半寬 <0.6m 時降級明示；BEV 視野外塗暗既有。
9. 框底≠接觸點：幾何距離保守折減 8–12%；深度取樣 p35 偏近端。
10. 切背景/inactive（鎖屏/來電，偵測中）先發暫停訊號再停，清殘留等級。
11. 暫停訊號只有送達才 latch，未送達重試/恢復補發；警告在場不清恢復 latch。
12. 傾角樣本環以幀接收時刻取樣同步（>0.3s 不同步 fail-closed）；初始 tilt 0+motionReady=false，不假設 90°。
13. 進場時間累積：新 track 須 2 幀確認（高信心/danger 距離/裁切貼臉例外）。
14. 深度尺度與 0.75 門檻：未校準門檻收緊 0.50 + 地面平面簽名拒絕；校準後 0.75。
15. WebUI 凍結：evaluateJavaScript 回呼監看，>2s 未回呼或連續 3 次錯誤走死亡恢復切原生備援。
16. 導航鎖：iOS 18 SDK @MainActor decisionHandler 簽名 + response 鎖 + 只准 html/css/js file URL。需 CI 編譯驗證簽名。
17. 熱更新信任錨：HotUpdater.isEnabled=false + 公鑰 32-byte/HTTPS 防呆；WebUILoader.hotUpdateEnabled=false 雙重關閉，不啟用。

## P1
- 警告遲滯帶（danger 出 1.5m、caution 出 2.9m）；走廊外 caution 非方向性聲震提醒。
- 品質閘門局部遮擋/過曝（3×3 分區中央/下方）。
- 方向鎖急迫度分級（danger 近距離 2 幀換向不等鎖）。
- IoU 運動預測；maxTracks 飽和淘汰最遠未發出 track。
- lat 真 tan + roll 補償，不低估邊緣。
- FOV 讀硬體 activeFormat.videoFieldOfView，設定差 >5° 降級明示（不擅自覆寫使用者校準）。
- 偵測 labels 取白名單最高信心、類別無關 NMS IoU>0.65、白名單死條目移除。
- 相機首幀驗證（2s 無合格幀重啟）、幀格式/尺寸驗證、watchdog 節流重啟相機。
- 聲震 isReady 誠實（engine 實際建立/start 驗證）；duck 只在播放期間，播後釋放 session。
- WebUI 權限列改讀原生 gyro/sound/vibration 真實狀態；步速/深度/側傾/側邊文案修正。
- 感測器 30→15Hz、Published 變化門檻、thermal 降載既有。
- CI 模型逐檔 SHA-256 斷言（ci/verify_models.py + model_hashes.json）、版本一致性斷言。

## 殘留（需真機/校準/CI，不假裝修好）
- 未捲尺校準：幾何/深度恆降級、永不給綠（誠實狀態）；折減係數為保守估計。
- Roll 補償符號、Vision letterbox bbox 映射、深度 z vs 徑向定義、硬體 FOV 實際值：需真機驗證。
- 直向 FOV 窄（hfov≈36°）：閃避車道常在視野外而改為停下，屬 fail-closed 取捨，待真機評估可用性。
- 導航鎖 @MainActor 簽名、整體 Swift 編譯：需 CI/Xcode 驗證（本輪依指示未編譯 IPA、未推送）。
- 暫停訊號在 notReady 且雙通道關閉/靜音期間無幀重試，恢復時補發恢復訊號。

# 第2輪修復A紀錄（2026-12-20，未推送、未編譯）

範圍：只改 Sources/WarningEngine.swift、Sources/Geometry.swift。
對應第1輪審查A P0-1~7、P1-8~19。

## P0
1. 深度圖齡靜止棘輪：已知障礙圖齡補償先封頂（≤0.35m/15%），關聯後依 track 歷史運動證據重算（接近中以實測速率補償上限 0.8m、靜止證據不補償、無歷史半額）；未知障礙以逐圖實測接近速率補償（靜止 rate≈0）＋上限 0.8m/25%。
2. 車道可見半寬含 tilt/roll：Geometry 新增 visibleLatRangeM（由 forward=D 反解左右緣地面 lat，v 出畫面時保守縮放×0.9）；閃避車道逐側檢查、近距離橫向盲區改用此範圍（Python 複算驗證 forward=D）。
3. FOV 不符擋方向：硬體 FOV 與設定差 >5° 時方向一律 stop＋清鎖＋文案明示，不再只降級還給算錯的車道。
4. Coasting 誠實化：已知障礙以 lastClosingRate 外推（無實測才步速）、等級折減/顯示區間沿用 track 原值（不再固定 0.85＋窄區間）、lat 隨距離縮放、TTC 標記依實測與否。
5. 寬扁障礙過濾：像素比門檻 4→10，寬扁框（≥4）改以深度近物證據或高信心把關，長椅/橫停機車/車側面不再一刀切誤殺，地面紋理仍擋。
6. 框底裁切 lat roll：裁切/貼臉 lat 重算補 v/tilt/roll；裁切上限改用框所在欄盲區。
7. 未知覆蓋用 distNow：覆蓋判斷改以圖齡補償後距離＋lat 區間重疊，不再用擷取時距離對當下偵測。

## P1
8. 方向鎖空窗：鎖到期而 fresh 實算同向才續期；暫停/未就緒/掉幀/走廊外只清待確認計數、鎖保留至到期；stop 起 0.6 秒短鎖。
9. urgent 定義：danger 且（dist≤1.8/貼臉/距離未知/實測 TTC≤2 秒）皆急迫（2 幀換向不等鎖），不再只認 dist≤1.2。
10. 進場同幀灌水：pending 同幀第二候選不計數；與已發出框重疊者不進 pending；pending 跨超類別強重疊可延續。
11. 接近噪聲棘輪：接近即時採信上限 (步速+1.2)·dt+0.03，超出存 pendingNear 待下幀仍在該水準確認（Python 模擬：單幀噪聲不入帳、步行接近不落後、快速接近兩幀追上）。
12. 未知遲滯：未知軌跡存上次等級，danger 出 1.5m/caution 出 2.9m 遲滯帶與已知障礙一致。
13. 未知 coasting：已確認未知物新圖掃不到/深度短暫過期時短窗（擷取後 1.6 秒）外推沿用、遲滯保留、去重覆蓋檢查、折減以未校準計。
14. maxTracks 急迫度：飽和淘汰改比急迫度（等級＋走廊＋實測 TTC＋距離），不再只淘汰最遠者；candTrack 索引正確重映射。
15. IoU 尺寸/類別：預測含尺寸變化率、IoS 折減計入（中心接近才算）、跨超類別強重疊/同 fineLabel 可關聯、類別跟隨最新偵測。
16. 折減疊加：等級折減改「總折減目標÷已施加量」（純幾何總 0.85、融合含未校準深度總 0.78、深度-only 未校準總 0.70、含已校準深度總 0.88），不再接觸折減×融合偏近×等級折減三重疊加。
17. 設定 NaN 驗證：四項數值設定 didSet＋init 載入皆驗證（NaN/inf 回預設、越界夾範圍，與 bridge 範圍一致）；GeometryConfig/串流尺寸另有 sanitized 存取，NaN 不進幾何。
18. 幾何小不一致：預設高度統一 1.10；minVBottom/lateral 退回式改真 tan；blindZoneM 可指定欄（中央欄供降級、框欄供裁切上限）、盲區顯示含 roll；maxTiltDeg 不夾 50 假裝可用；displayRange 端點分桶量化＋NaN 防護。
19. watchdog 重試：已 notReady 不再停擺——相機重啟/陀螺儀重啟節流持續重試，模型/震動/聲音載入失敗 10 秒節流重試；同文案不重寫 state 防年齡洗白；暫停訊號未送達重試節流 2 秒。

## 殘留
- 未編譯（依指示）：Swift 型別/簽名需 CI/Xcode 驗證；僅做括號平衡、diff 全覽與 Python 公式/演算法模擬。
- 運動證據門檻（0.3/0.1 m/s）、補償上限、寬扁深度確認、急迫度權重為保守估計，需真機影片回放調參。
- FOV 不符擋方向後，若硬體 FOV 回報本身錯誤，將恆 stop——需真機確認回報值可信度。
- watchdog 模型重載在主執行緒（與 prepare 相同路徑），若載入慢可能短暫卡 UI，待真機觀察。

# 第3輪修復整合紀錄（2026-12-20，未推送、未編譯）

範圍：只改 Sources/WarningEngine.swift、Sources/Geometry.swift（＋本紀錄）。
對應第2輪審查 A+B P0-1~4、P1-1~5 的跨檔整合項。

## P0
1. DepthEstimator 新介面接線：median/unknownObstacles 三個 closure 全改 (u, v) 順序（u 供 roll ray mix、v 供俯角），移除舊 hfovDeg 參數；Geometry 新增 lateralFactor(u:v:tiltDeg:rollDeg:) -> Double?（right/forward，不可評估回 nil，不退回 lateral() 近似）；unknownObstacles 傳 session: frame.generation（中斷/重啟閘門自動重置）與 now: scanNow。
2. 校準旗標＋模型版本持久化：depthScaleCalibrated／depthScaleCalibratedModelVersion／geometryCalibrated 存 UserDefaults，init 載入驗證（旗標真但版本缺失/"none" 視為未校準、未校準不保留舊版本）；排深度改經 applyScaleSetting(scale, calibrated:, calibratedModelVersion:)（不再 depth.scale =）；markDepthScaleCalibrated() 綁目前 modelVersion 宣稱（模型未載入不宣稱）、markGeometryCalibrated()；手動改 depthScale 撤銷深度宣稱＋版本、手動改 phoneHeightM/longEdgeFovDeg 撤銷幾何宣稱（同值重寫不撤銷，bridge 同步不洗校準）；clearSettings 明示全撤銷。幾何快照/processFrame geo 帶 calibrated 旗標。
3. widthTruncated 貫穿：Obstacle 新增 widthTruncated；已知框貼左右緣、未知區塊 unk.widthTruncated 經 unknownTracks/unknownCached/unknownCoast 一路帶到 Obstacle；avoidDirection 對截斷目標有效半寬再 +0.4m、視野餘裕 0.1→0.25m，其他截斷障礙堵車道區間同樣 +0.4m，不貼低估區間邊緣導向。
4. 深度圖擷取姿態保存使用：DepthCapturePose（tilt/roll/高度/FOV/串流尺寸）隨排程保存、與 DepthMap 成對存 DepthMapSnapshot（depthLock）；median 與未知掃描全用擷取姿態幾何換算，不用當下幀 snap.tilt/roll，圖齡期間轉動/改設定不污染舊圖換算。

## P1
1. latch 語意：恢復訊號送達才清 paused latch（舊版先清再發、忽略回傳，未送達遺失永不補發）；未送達保留 latch＋待發時刻、2 秒節流重試，通道開啟/取消靜音後補發；暫停訊號被節流時標記 pausedUndelivered 不遺失；送達後重置對側節流，start/stop 節流歸零。
2. [] 語意：unknownObstacles 回 [] 前預檢新鮮度/結構/擷取姿態可評估比例（21×21 取樣，門檻 0.20；有效姿態複算 0.37–0.92，遠高於內部 1/20 釋放線）/captureT 嚴格遞增；預檢不過不掃、不消耗 unknownScannedCaptureT、不清確認軌跡（已確認者 coasting 沿用），預檢通過後的 [] 才當「掃了沒看到」清軌跡轉 coasting。
3. 中斷清軌跡：相機中斷（onInterruption interrupted=true）經 clearTrackingState 清 tracks/pending/unknownTracks/unknownCached/unknownCoast/深度快照＋退避（排 inferenceQueue 與 processFrame 串行，nextTrackID 不重置）；stop 共用同一清理（重置 id）。中斷前舊場景不沿用 coasting/湊確認/舊深度圖。
4. 自適應門檻 clamp：clamp 本體在 DepthEstimator（未校準 ratioLimit = clamp(0.75×地面比值, 0.50, 0.85)）；本輪接線保證校準宣稱經 applyScaleSetting＋模型版本正確進圖，校準圖走固定 0.75、未校準圖才走自適應 clamp，不再因 depth.scale = 寫入使宣稱永遠進不來。
5. tooClose 寬扁豁免：候選 guard 的 bh≥0.025／bw<0.98／pixelAspect<10 全加 det.tooClose 豁免，貼臉寬扁框（像素比 ≥10）不再在 wideFlat 豁免前被丟棄；tooClose 本身由 Detector「底邊裁切＋寬/高飽和」把關。

## 殘留
- 未編譯（依指示）：Swift 型別/簽名需 CI/Xcode 驗證；僅做括號平衡、diff 全覽、接線 grep 與 Python 可評估比例複算。
- 校準宣稱入口（markDepthScaleCalibrated/markGeometryCalibrated）尚無 UI/捲尺流程呼叫，未校準恆降級、永不給綠為誠實狀態；WebUI 手動填 depthScale 會撤銷宣稱（符合語意），但使用者填完捲尺倍率後無介面可宣稱校準，待校準流程接線。
- median 取樣窗仍用當下偵測 bbox 索引舊深度圖（姿態換算已修正，框位置圖齡位移未補），圖齡 ≤1.2 秒內為既有取捨。
- [] 語意以預檢區分，未改 DepthEstimator 回傳型別；預檢通過但內部仍因其他原因回 [] 時仍當「沒看到」（已確認者轉 coasting 不消失，確認計數重置）。
- 切背景暫停訊號未送達仍無法在背景重試（stop 清 latch），回前景重新啟動以橫幅呈現。

# 第4輪修復A紀錄（2026-12-20，未推送、未編譯）

範圍：只改 Sources/WarningEngine.swift、Sources/Geometry.swift、
Sources/DepthEstimator.swift、Sources/Detector.swift（＋本紀錄）。
註：任務未附第3輪審查A清單、檔案中亦無該清單，本輪以同範圍
自審對應 P0-1~3、P1-1~13 修復；若審查清單另有項目須再對照。
同期間第4輪C 亦在改 WarningEngine，本輪以小步錨點編輯疊加，
未覆寫其逐通道送達邏輯。

## P0
1. 幀時刻基準：processFrame 的 now 改以幀接收 uptime 換算
   epoch，不再用推論開始時刻——深度 captureT 不再晚蓋章冒充
   新圖，圖齡補償/track lastSeen/coasting 年齡以擷取時刻計。
2. Coasting 走廊重算：lat 隨外推距離縮放後 inCorridor 同步
   重算（等級只升不降），由走廊外移入走廊的漏偵測目標可進
   warnTarget，不再被凍結的走廊外旗標壓頂/排除。
3. 可見範圍假可見：visibleLatRangeM 反解 v 出畫面時改以
   畫面上/下緣與 forward=D 平面交線為邊界，無交線回 nil
   （tilt 90°、D=1.2m 地面整段在盲區內不再回 ±0.35m）；
   publish 近距離盲區改逐側帶號檢查（left≤−0.6、right≥0.6），
   roll 使範圍整段偏一側時不再以 min(abs) 誤判通過。
   Python 複算 tilt 50–90×roll 0/±15/±25、D=1.2/3m。

## P1
1. tooClose 豁免補 bw 下限（高飽和貼臉窄物不再被寬下限丟棄）。
2. ready 旗標誠實：loadBundled 失敗保留舊模型時 detectorReady/
   depthReady = 結果 || isReady，不誤報未載入、不每 10 秒重載。
3. 訊號補發即時化：通道開啟/取消靜音/靜音到期當下呼叫
   retryPendingPauseResumeSignals 補發未送達暫停/恢復訊號，
   無新幀時不永遠等不到（與第4輪C 節流重置/逐通道送達疊加）。
4. watchdog：陀螺儀重啟節流與相機分開計時；模型重載改背景
   queue（compileModel 不堵主執行緒）＋進行中旗標防重複派工。
5. fps 以 frameTimes 實際跨度計（啟動首秒不誤觸速度過慢
   降級）；clearTrackingState 清 frameTimes 不跨 session 沿用。
6. 未知掃描預檢加 validRect 像素區非空，DepthEstimator 閘門前
   回的 [] 不再被當「掃了沒看到」清確認軌跡。
7. Detector 跨類別 NMS 排序 tooClose 優先，近重複框不抑制
   貼臉者而失去盲區上限/等級下限。
8. 深度 median 覆蓋率把關：有效樣本須 ≥8 且占可評估窗格
   25%，稀疏近端噪聲不進融合。
9. 未知掃描可評估門檻改 Double 5%，小 valid 區整數截斷
   不再把門檻變 0 而消耗時間戳回假 []。
10. 半寬封頂 2.0→6.0（已知框、未知區塊、碎片合併）：寬車/
    寬牆半寬不低估，走廊/車道區間如實。
11. suspendForInactive：串流已驗證在跑時 inactive 一律暫停
    （含傾角暫停 gateReady=false），授權對話框期間才放行。
12. 深度在途逾時自癒：depthQueue 改 concurrent、在途 >10 秒
    允許新嘗試、序號擋舊嘗試晚完成覆寫；clearTrackingState
    作廢在途嘗試並清 inFlight。
13. expectedGroundZ 加 forward>0 把關，後方交點不再以
    depression>90° 假裝通過俯角檢查。

## 殘留
- 未編譯（依指示）：Swift 型別/簽名需 CI/Xcode 驗證；僅做
  括號平衡（與原檔差值一致）、diff 全覽、錨點斷言編輯與
  Python 幾何複算。
- 第3輪審查A原始清單未隨任務提供，本輪 P0/P1 為同範圍自審
  對應項目；若清單項目不同，須以清單再跑一輪對照修復。
- 偵測推論本身卡死（inferenceBusy 永遠 true）仍無自癒：
  inferenceQueue 為 serial 且 track 狀態依賴串行，不可比照
  深度改 concurrent；watchdog 會降級 notReady 誠實呈現。
- fps 首幀無跨度給 0，首幀 publish 仍帶「辨識速度過慢」
  降級一幀（誠實狀態，第二幀起反映真實間隔）。

# 第5輪修復＋整合＋審查紀錄（2026-12-20，未推送、未編譯 IPA）

- 第5輪 12 代理修復：WarningEngine 車道/未知覆蓋/FOV/深度新鮮度、DepthEstimator 覆蓋閘門/地面簽名/校準綁模型雜湊、Detector 介面驗證/標籤序、CameraSession 世代/PTS 下限/中斷退避、聲震送達誠實、WebBridge 節流/載入世代、WebUI displayState 單一真相、熱更新硬化、CI 模型驗證、Geometry 校準契約、ContentView 背景遮罩。
- 整合 4 代理接線跨檔 API 與快照欄位；編譯 P0（PiP delegate 隔離、UIApplication 非隔離存取、PreviewOverlay Coordinator）已修。
- 第5輪 12 代理審查仍找到多項 P0/P1（車道間隙中心、coasting yaw、校準記錄權威、深度覆蓋完整性、貼臉大框、相機 watchdog、聲震截斷結算、WebUI 假綠條件、CI allowlist/子字串把關、yaw 補償失敗假方向等），列為殘留，未在 5 輪迴圈內續修。
- 重新移植評估：不捨棄原生重寫，採混合 parity 路線（PARITY.md 116 列：已對齊 18、刻意更安全偏離 52、應照網頁原版修 38、平台不適用 8）；先 CI 編譯，再分批修 parity (c) 並真機對照。

# 熱更新接通＋5 代理審查修復（2026-12-20，未部署）

- Ed25519 公鑰寫入殼、seed 在 repo 外 0600（無離線備份）、manifest URL 指向 GitHub raw（repo private 未推送，抓不到誠實退 bundled）、模型熱更新未啟用。
- 5 代理審查後修復：參數/UI 成對版號、rollback 只認 lastKnownGood、discard 版號綁定與分級、試啟動 3 次未確認自動回退、偵測閘門暫存、簽發端三檔齊全/重播下限/seed 防洩/verify-dist、CI dist 根佈局驗簽/seed 形狀掃描/同步常數、託管三選項文件（推薦另開公開 dist repo，待 Howard 拍板）。
- P0 優先修：雙高水位（曾見/曾裝）防重播降級與同版異內容、快照 fsync/隔離/prune 保 LKG、split-brain 成對閘門與啟動閘門。
- 重打包 2026.12.20-2（含新 bridge.js/index.html，參數 {}，minShell 0.1.0）；首包 2026.12.20-1 存檔 repo 外。minimumPackVersion 仍 2026.12.20-1、bundle 標記 2026.12.19-1。

# PiP 開關＋5 代理審查修復（2026-12-20）

- 運行時開關預設關、使用者可開；PiP 窗只有「偵測已暫停」靜態卡片、無相機畫面；偵測切背景暫停、回前景手動恢復；UIBackgroundModes=[audio, voip]（voip 只供浮窗存活，上架審核高風險、自用側載前提、目前產不出無 voip 上架版）。
- 5 代理審查後修復：背景排隊 start 前景把關（P0）、事件 generation、possible 驗證與 silent no-start watchdog、anchor 掛載重驗、disarm 延遲釋放、偵測中開關入口、chip 壓制/VoiceOver、CI 預設關/多工相機/AVKit critical 斷言、耗電揭露。
- 殘留：自動浮起在 .playback session+voip 下未真機驗證、卡片呈現/還原/鎖屏/耗電待真機、restore @Sendable 簽名待首編確認。

# 全域狀態

- 本機未推送、未編譯 IPA、未真機驗證；驗證為靜態檢查、Python 測試、node --check、grep/括號平衡與邏輯自審。
- 下一關：推送後 CI 首編（warning/nearly-matches fatal）、Howard 確認介面後再簽 IPA、捲尺校準、柱子真機走測。

# 15代理P0修復＋640/640定案（2026-12-20）
- 15代理修：未校準擋方向、degraded不發恢復訊號、近距低信心provisional、快速車TTC分級封頂、未知rate/TTC、飽和、方向鎖stop過渡、yaw座標/車道分側、深度分車道覆蓋/落差候選、幾何硬體FOV/roll同點/框底非接地、舊深度姿態閘門/圖齡補償/校準證據綁定、App/WebUI凍結殘留、聲震假送達、熱更新kill-switch/rollback、CI漏判。整合接線完成。
- 尺寸定案偵測640/深度640：偵測模型本機重轉640、hash更新、深度640、排程約1.4Hz、圖齡1.2s；舊校準失效須重做捲尺校準。
- 熱更新重打包2026.12.20-3（WebUI三檔同步、dist同步斷言入CI）。兩檢查員複檢CONDITIONAL（權威I/O待CI）。

# 視訊 PiP 真機正常＋Int.min＋Native＋模型下載進展（2026-12-20，熱更新/模型下載未部署）

- PiP：視訊通話型浮窗（`AVPictureInPictureVideoCallViewController`，相機預覽＋警告橫幅，`voip` 背景模式＋多工相機存取，收起浮窗即暫停偵測）已**取代舊「偵測已暫停」靜態卡片**（上方「PiP 開關」段落的卡片描述為歷史，已不適用）。Howard 安裝 2026-12-20 凌晨那版後真機回報「Pip是正常的」——僅證明該版該裝置基本浮起正常；長時間背景續跑、鎖屏/來電、耗電發熱仍未量測，不擴大宣稱。
- 模型介面驗證 `Int.min` 哨兵：真機模型載入曾被介面驗證誤拒（iOS 呈現 shape `[0,80]`、row range `{0, Int.min}`，macOS CI 未能攔下）。`Detector.swift` 已認 `length<0`（含 `Int.min`）/`Int.max` 為無界上界哨兵、負 `location` 為下界未定哨兵（有限 length 時上界仍以原始 `location+length` 計）；smoke 實際形狀把關（`[N,4]`/`[N,80]`、N≤4096、有限值）不放寬。**待新版 IPA 真機確認模型確實載入**，未確認前不宣稱已修好。
- Native 介面改版：專案根 `DESIGN.md`（stringers.io「Native」風格）＋ `tokens.css`（token 唯一來源，值同步 inline 進 `WebUI/style.css`，因熱更新/CSP 只認三檔）；WebUI 三檔已套用改版中，既有功能須全數保留，尚待檢查迴圈與真機確認。現行 `WebUI/style.css` 已與熱更新 dist `2026.12.20-6` 不同步，部署/發包前須以現行三檔重打包新版並跑 `verify-dist`。
- 模型下載式（已實作、**未部署**）：`Sources/ModelStore.swift` 首次連網下載雙模型至 Application Support（同熱更新格式/同一 Ed25519 公鑰驗簽＋逐檔 SHA-256，恰雙 `.mlpackage` 6 檔），離線用下載版、失敗退上一版/內建備援；`hotupdate/model_pack.py pack/verify` 打包/驗證（扁平 release 資產、基本模型 I/O 檢查）。本輪 `verify` 新增：`--manifest` 與 assets 目錄內 `model-manifest.json` 必須**逐 byte 相同**（含回歸測試：相同外部副本通過、只差換行副本拒絕），`test_model_pack.py` ALL PASS。公開 dist repo/release 尚未建立，部署前下載失敗誠實退內建版。
- 熱更新（已接通、**未部署**）：`hotupdate-dist/` 未推送、託管方案待 Howard 拍板（見 README 架構節）；部署前介面/參數變更仍須重建殼＋重新自簽，不可宣稱已可免重簽更新。
