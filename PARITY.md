# Parity 對照表：網頁 v24（規格）vs 原生版

> 基準：網頁原版 `~/workspace/ts-spaces/xing-ren-zhang-ai-wu-jing-gao-yuan-xing/index.html`（v24，`BUILD_INFO` 明示）；
> 原生 `~/workspace/pedestrian-native/`（`Sources/`、`WebUI/bridge.js`，含第 5 輪修復後現況；`REPAIR_LOG.md` 只記到第 4 輪，以程式碼為準）。
> 結論前提：不捨棄原生重移植，以網頁 v24 邏輯為規格逐項對齊。
>
> 判定：**(a)** 已對齊　**(b)** 原生刻意偏離且更安全（寫理由，之後審查不重報）　**(c)** 原生回歸，應照原版語意修（寫原版語意與原生現況差異）　**(d)** N/A 平台專屬。
>
> 讀法：(b) 不是「不同就算安全」——必須是 fail-closed 方向（更早警告、更少假綠、更少假方向、誠實降級）才標 (b)；
> 只是門檻不同、或更嚴但會漏檢/遲到者標 (c)。原版已知缺陷（閃避不檢查車道可見性）標 (b) 且明示不可退回。

## 1. CFG 門檻

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 1 | walkSpeed 預設/範圍 | `CFG.walkSpeed=1.4`，設定 0.6–2.2 | 預設 1.4，`sanitizedSetting 0.6...2.2` | (a) |
| 2 | ttcDanger / ttcCaution | 1.8s / 3.0s（`<` 觸發） | `levelFor` TTC `<1.8` danger、`<3.0` caution | (a) |
| 3 | ttcDangerExit / ttcCautionExit | 2.0 / 3.3：已 danger 時 TTC<2.0 不降、已非 ok 時 TTC<3.3 不降 caution | 無 TTC 退出遲滯，改距離遲滯（danger 出 1.5m、caution 出 2.9m，折減後距離）；TTC 在 1.8–2.0 間可一幀降級 | (c) 原版以 TTC 本身遲滯防邊界閃爍；原生距離遲滯覆蓋不了 TTC 觸發的遠距 danger，須補 TTC exit |
| 4 | bevRange / corridorHalf | 6m / 0.6m | payload `rangeM=6.0`、走廊半寬 0.6 | (a) |
| 5 | corridorExit | 0.75m：進走廊看區間重疊 0.6，出走廊須 latL>0.75 或 latR<−0.75（遲滯） | 無 exit 遲滯，`\|lat\|≤0.6+halfWidth`（含不確定性放大）逐幀重算 | (c) 原版進/出不對稱防走廊邊界閃爍；原生 halfWidth 放大只放寬進入、退出仍逐幀跳，須補 exit 遲滯（可與放大半寬並存） |
| 6 | tiltMin/Max/BestMax | 50–90°，>75° 提示放平，sweetBand 依高度 ±4° | 接受域 50–90°；盲區>1.2m 降級並給反推上限角 | (a) 範圍一致；提示方式不同但語意同（太直要傾斜） |
| 7 | tiltHyst | 2°：已在範圍內時 48–92° 仍可警告 | 48–92 為 `hysteresisHold`：降級暫停、不可 clear/方向 | (b) 幾何射線在接受域外回 nil，原版在 48–50/90–92 仍用外推距離警告；原生寧可暫停明示，不用不可評估的距離給方向 |
| 8 | rollMax / rollResume | >25° 暫停，<20° 才恢復（遲滯） | >25° 暫停，≤25° 立即恢復；roll≤25° 有 3D 射線補償 | (c) 原版 resume 遲滯防 25° 邊界警告開關閃爍；原生無遲滯，邊界抖動可反覆暫停/恢復（含暫停/恢復訊號）。補 rollResume=20 |
| 9 | distMax | 10m（range>14m 亦 far）：far 仍列出、距離顯示「較遠」、不警告 | 候選以 `minVBottom(maxDistanceM:7)` 截斷，7m 外框不進候選 | (c) 原版保留 7–10m 目標建歷史，接近時 TTC/等級有前置量；原生 7m 硬截斷使快速接近目標晚進場、冷啟動更久。至少恢復到 10m 列出（警告門檻不變） |
| 10 | blindWarn / blindBanner | blind>1.4m 降級（不給綠）；blindBanner=2.2 未被引用（死常數） | blind>1.2m（danger 半徑）降級＋擋方向 | (b) 盲區蓋過 danger 半徑時 danger 區整段看不見，1.4m 門檻會在 tilt 約 78–82° 仍給綠；1.2m 是正確的 fail-closed 線 |
| 11 | tooCloseEnter/Exit | vBottom≥0.985 進、<0.96 出（遲滯），tooClose 本身即等級輸入 | clippedBottom=maxY≥0.98；tooClose 另須框夠大（寬/高/面積），或 dist<0.8；無 exit 遲滯 | (c) 原版純框底位置＋遲滯；原生小框貼底只靠 bottomClipped 等級下限（走廊內 danger 已覆蓋），但 tooClose 旗標無遲滯會閃爍，連帶 distText/urgent 抖動。補 enter/exit 遲滯 |
| 12 | staleMaxMs / frozenMs / poseMaxAgeMs | stale 自適應 `clamp(max(1500, detectEma*1.8+600),1500,4500)`；frozen 1000ms；pose>250ms 距離作廢 | 幀齡>0.7s 丟棄、watchdog 1.2s 無 publish 降級；motion 樣本距幀>0.3s 不同步暫停 | (b) 原生以幀 PTS 年齡把關比原版 captureAge 更嚴且不隨推論變慢放寬到 4.5s；慢推論時寧可降級明示，不拿舊畫面給綠 |
| 13 | detectHangMs | 6000ms 推論卡住→隔離 worker、markStale、重載，3 次失敗誠實 model-failed | 偵測推論卡死無自癒（serial inferenceQueue，`inferenceBusy` 永真），watchdog 只降級 notReady | (c) 原版有隔離＋重試＋終局誠實失敗；原生卡死即永久停擺只剩降級文案。須補推論逾時隔離/重啟路徑（或至少終局提示重啟 App） |
| 14 | depthIntervalMs / depthMaxAgeMs / depthFusionAgeMs | 間隔 1400ms（perf 降頻至 4000）；圖齡上限 1800；融合圖齡差 ≤1500 | 768 深度成功後 nominal 約 0.7s 排下一張（約 1.4Hz，thermal 降載＋推論耗時自適應）；新鮮度窗 1.2s，融合/未知掃描同窗 | (b) 原生深度圖齡窗更短，舊圖距離高估剩餘距離的風險更低；空窗期誠實降級而非放寬新鮮度 |
| 15 | scoreEntry / scoreSustain / 夜間車輛 | entry 0.45、sustain 0.30；夜間車輛 entry 0.60、sustain 0.40（`isNight` 依畫面亮度） | sustain 0.30；entry 車輛恆 0.55、bicycle 0.40、其餘 0.45，無夜間分級 | (c) 原版白天車輛 0.45 進場、夜間收緊防地磚誤報；原生白天過嚴（0.55 漏檢遠車）、夜間過鬆（0.55<0.60 誤報）。照原版恢復晝夜分級（bicycle 0.40 可保留為註記偏離，但須有回放證據） |
| 16 | perf 分級 | 5 級 fps 15/12/9/7/5＋depthGap 1400–4000，依推論 EMA 直接跳級、2s 持續、4s 冷卻、恢復需 10s；解析度不降 | fps 上限 12，thermal fair/serious/critical 降 10/6/4；fps<3 降級擋方向 | (b) 原生以 thermalState 降載＋誠實降級，方向一致（降幀率不降解析度）；上限 12<15 是省電取捨，不影響門檻語意 |

## 2. 等級判定

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 17 | 冷啟動（cold）判定 | hits<3 或 hist<4 或跨度<350ms 為 cold：TTC 不顯示精確秒數、距離顯示粗桶（很近/約2–3/約3–5/較遠）；走廊內 dist≤1.2 或 growthTtc<1.8 且 dist≤3.5→danger，dist≤4.5→caution，growth>0.35 且 dist≤6.5→caution，dist≤6.5 且 growing/正前方/非 static→caution；走廊外 danger 壓 caution、caution 且 dist>2.5 非 entering 壓 ok | 無 cold 概念：新 track 2 幀確認後即以 `levelFor`（dist/TTC/closing）判定，距離顯示精確區間；provisional 僅擋車道/近距警告 | (c) 原版冷啟動用面積成長率補 TTC、用粗桶誠實呈現不確定性、caution 覆蓋到 4.5–6.5m；原生新目標在 2.5–4.5m 無實測 closing 時不警告且顯示假精確距離。照原版補 cold 分支 |
| 18 | 靜止（isStatic）判定 | closing<0.2 且 conf≥0.55 為靜止：conf≥0.7 時 TTC=null（不假接近），否則 TTC=dist/(0.7·walk)；等級只看距離（走廊內 ≤1.2 danger、≤2.5 caution、TTC<3 caution） | closing≤0.3 不產 TTC（近似靜止），但無 conf 分級、無 isStatic 旗標傳到聲音層；coasting 時靜止目標仍以步速外推（見 #47） | (c) 原版靜止是「有信心證據的狀態」，影響 TTC 顯示、未知層封頂、聲音只通知一次；原生只有速率門檻，靜止語意在 coasting/聲音層遺失。補 isStatic＋conf |
| 19 | entering（將進走廊） | 走廊外以 latVel 外推 horizon=min(estTtc,2s)，中心或近緣預測跨入 0.6 且 \|latVel\|>0.12→entering；entering 且 dist≤6.5 至少 caution，TTC<3 亦 caution | 無 entering/latVel：走廊外只看當下區間重疊與 levelFor 壓級 | (c) 原版對側向切入者（行人/車）提前 caution；原生要等區間真的重疊才警告，切入型危險系統性遲到。照原版補 lat 歷史＋entering |
| 20 | 確認計時（confirmCandidate） | danger 須持續 250ms 且 ≥2 幀、caution 300ms 且 ≥2 幀才確認（tooClose 走廊內立即）；以 zone（L/C/R）+等級為鍵，ID switch 不重置；清除需 danger 700ms/caution 500ms 無候選；暫停期間計時凍結平移 | 無警告確認計時：publish 當幀即定級（僅新 track 進場 2 幀、未知 2 圖）；danger 消失後 0.9s 維持 danger、2.4s 內 clear 降 degraded | (c) 原版確認/清除/凍結是一套防閃爍狀態機；原生單幀誤報即 danger 聲震、caution 無確認也無清除遲滯（只有 danger 階梯）。照原版補 zone 鍵確認計時（tooClose 立即例外保留） |
| 21 | 警告 dwell/階梯 | 升級立即；降級須 dwell（danger 900ms、caution 700ms）；danger 不直跳 ok，先 caution 持目標 | danger 後 0.9s 維持、之後 clear 先 degraded 至 2.4s；caution 無 dwell | (c) 原版 caution 降級也有 dwell 且 danger→caution 持原目標；原生 caution 可一幀消失、danger 階梯跳 degraded 而非 caution 持目標。與 #20 一併照原版補 |
| 22 | danger 條件（非 cold/靜止） | 走廊內：tooClose、dist≤1.2、TTC<1.8（或 exit 遲滯）；走廊外最高 caution | 走廊內 dist<1.2（折減後）或 TTC<1.8；裁切/貼臉走廊內 danger 下限；走廊外 danger 壓 caution | (a) 主條件一致（折減見 #68、遲滯見 #3） |
| 23 | caution 條件 | 走廊內 dist≤2.5 或 TTC<3.0（或 exit）；走廊外 TTC<1.8→caution、entering 且 TTC<3→caution | dist≤2.5 或 TTC<3.0 或 dist≤4.5 且 closing>0.3；走廊外 caution 且 dist>2 且 TTC≥3 壓 clear | (c) 原版走廊外 caution 由 TTC/entering 決定、不看距離壓掉；原生 dist>2 一刀壓 clear，側邊快速接近（TTC<1.8、dist 3m）被壓掉。照原版改走廊外壓級規則 |
| 24 | 距離未知等級 | dist=null 且非 far 且走廊內→caution；far 不警告 | dist=nil 走廊內 caution、走廊外 clear | (a) |
| 25 | depthConflict 等級 | 幾何/深度衝突取較近，且 ok→caution（不分走廊） | 衝突取較近，但只在走廊內 ok→caution | (c) 原版衝突本身即不確定性證據，走廊外也升 caution；原生走廊外衝突可 clear。照原版去掉走廊條件 |
| 26 | 未知層等級封頂 | danger 僅 dist≤1.2；無條件 caution 僅 dist≤3.0；>3.0 且 cold/靜止時 caution 壓 ok（不假接近）；走廊外永不警告（注入僅走廊） | 未知與已知同一套 levelFor＋折減 0.70/0.82，weak 封頂 caution；掃描含車道範圍，走廊外未知可 caution（sideTarget） | (c) 原版封頂是 v24 明示設計（警告封頂/停下不假接近）：遠柱子不無限 caution、靜止不升級；原生折減使 danger 提前到約 1.7m、遠距未知仍可 caution。照原版恢復 unknownDangerM/unknownCautionM/靜止壓級（weak 封頂可保留） |
| 27 | provisional 警告資格 | 首見 track 不警告，例外 tooClose 走廊內且 score≥0.7 | provisional 走廊內且 tooClose 或 dist≤1.8+walkSpeed 可當警告目標 | (b) 原生近距 provisional 可警告是 fail-closed（快速接近不等確認），且 provisional 同時擋車道/綠燈；比原版更早警告而非更晚 |
| 28 | 目標挑選排序 | obstaclePriority：等級→走廊→tooClose→TTC（null=∞）→距離 | 等級→等效距離（實測 TTC×步速與先驗距離不混比）→距離；只挑走廊內 caution+ | (b) 原生不混比實測/先驗 TTC 是正確修正（原版把先驗 TTC 當實測比會選錯目標）；走廊外另以 sideTarget 呈現不給方向 |
| 29 | 走廊外 caution 呈現 | 走廊外 caution 可成為警告目標（橫幅＋閃避方向，方向檢查對側） | 走廊外 caution 只橫幅提醒＋非方向性聲震，不給閃避方向 | (b) 往旁邊閃可能正撞側邊障礙；不給方向、明示自己看路是更安全的偏離（entering 補回後，切入者進走廊即給方向） |
| 30 | 等級折減（不確定性） | 無折減：等級直接用融合距離；不確定性靠 cold 粗桶/區間顯示/conf 門檻 | 等級距離乘總折減目標（純幾何 0.85、融合未校準 0.78、深度-only 未校準 0.70、已校準 0.88、裁切 0.95） | (b) 未校準距離系統性偏遠時折減使 danger/caution 提前，fail-closed；前提是折減係數經真機回放校準（見執行順序），不可再疊加其他保守量 |

## 3. TTC

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 31 | robustSlope | 3 點中位數濾波→指數加權（τ=700ms）WLS→MAD 離群剔除（>max(0.3,2.5·MAD·1.4826)）重擬合；conf 由跨度/點數/RMS 組成，n<4 或跨度<350ms conf≤0.4；closing clamp [−4,10]、latVel clamp [−3,3] | 兩點斜率：取約 0.45s 前 anchor 與當下平滑距離差分；無濾波、無離群剔除、無 conf | (c) 原版斜率對單幀噪聲/跳變有完整防護且 conf 驅動靜止/地板邏輯；原生兩點差分把平滑後噪聲直接放大成 TTC。照原版移植 robustSlope（含 conf）到 dist/lat 歷史 |
| 32 | closing 地板（低 conf） | conf<0.55 時 denom=max(closing, walkSpeed, 2.2)；conf≥0.55 時 denom=max(closing,0.35) | measured>0.3 才產 TTC，closingRate=max(measured, 0.6·walk)；無 conf 分級 | (c) 原版低信心時用保守地板（不低估接近）、高信心信任實測（停下不假接近）；原生固定 0.6·walk 地板兩頭都不對。隨 #31 conf 一併照原版 |
| 33 | 面積成長 TTC（cold） | growth=dlnA/dt，growthTtc=2/growth，cold 時可觸發 danger/caution | 無 areaGrowth（僅 scaleRate 供 IoU 預測，不進等級） | (c) 見 #17，cold 期間唯一的接近證據被丟棄 |
| 34 | TTC 顯示 | cold/tooClose 不顯示；fmtTtc 上限 6s、向上取整、最小 1s | ttc≤6 才顯示、同格式；但 cold 仍顯示（無 cold） | (c) 格式已對齊，cold 不顯示隨 #17 補 |
| 35 | 先驗 TTC | o.ttc 一律是等級用 TTC（cold/靜止可為 null），排序直接用 | 無實測時 ttc=dist/walk 先驗供排序，ttcIsMeasured 區分，不進等級/不顯示 | (b) 先驗不冒充實測倒數、不進等級，是正確偏離；排序等效距離換算見 #28 |
| 36 | TTC 噪聲地板 | 由 robustSlope conf/RMS 把關，無硬地板 | drop>max(0.12, dist·5%) 且 measured≤walk+2.5 才產 TTC | (b) 物理上限＋位移地板擋單幀假 TTC，方向正確；補 robustSlope 後與 conf 並存，不可互相取代 |
| 37 | latVel | robustSlope 算 lat 斜率，entering 用 | 無 lat 歷史/斜率（smoothedLat 只有 EMA） | (c) 見 #19 |
| 38 | 未知層接近速率 | 逐圖 closingRate（dt 0.5–6s，clamp [−1,2.5]，EMA 0.5）；外推 shrink 只在 rate>0.15 時、封頂 walkSpeed；無 rate 不外推 | 逐圖 rate（clamp [0, walk+1.5]）；無前圖時 rate=0.5·walk 預設外推 | (c) 原版無實測證據不外推（停下不假接近）；原生單圖未知預設半步速外推，靜止站立也會把未知物壓近。改為無 rate 不外推 |
| 39 | coasting TTC | copy.ttc 隨年齡遞減（ttc−age），cold/tooClose 不顯示 | coastTTC=外推距離/coastRate，ttcText 清空，ttcIsMeasured 依有無實測 | (a) 語意一致（靜止外推問題在 #47，不在此列） |

## 4. 追蹤 / coasting

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 40 | 關聯成本 | 類別無關空間關聯：centerNorm（容許 2.6·(1+dt/900)）、IoU、面積比、超類別罰 0.18、距離罰 0.18·\|log ratio\|，cost<1.7 貪婪一對一；未知/已知不互採 | IoU/IoS 運動預測（中心速度＋尺寸變化率），同類門檻 0.25、跨類 0.45 且分數×0.85，貪婪一對一 | (b) 運動預測＋尺寸變化率對快速接近更穩健；跨類強重疊才准是防誤併。未知/已知分離由覆蓋去重處理，語意等價 |
| 41 | 類別投票 | cls/super 票數衰減 0.82/幀＋score 加權，顯示超類別為投票結果，細類只進 debug；類別翻轉不斷軌 | 類別跟隨最新偵測（`track.superClass = cand.det.superClass`），標籤逐幀可翻 | (c) 原版投票防 car↔motorcycle、person↔static 閃爍污染標籤/等級（static 影響 cold caution）；原生逐幀跟隨會閃。照原版補衰減投票 |
| 42 | 框 EMA | 幾何前先框 EMA（IoU>0.3 α=0.45，否則 0.7），框抖不變距離抖 | 無框 EMA，距離/lat/bearing 事後 EMA＋限幅 | (c) 原版在幾何輸入端平滑，lat/latL/latR/bearing 同源一致；原生事後平滑使半寬/走廊用未平滑框、距離用平滑值，兩者不一致。補框 EMA 或證明等價 |
| 43 | 距離平滑 | hist 逆域中位數（近 5 點 1/dist）0.6＋預測 0.4，變化率 clamp max(0.3, 3.2·dt) 對稱；lat 依 scale 同步縮放 | 接近方向不經 EMA、即時採信至 (walk+1.2)·dt+0.03，超出 pendingNear 待下幀確認；遠離 EMA＋緊限幅；lat EMA | (b) 不對稱平滑是 fail-closed（接近不遲到、遠離不一幀解除），pendingNear 擋單幀噪聲棘輪；比原版對稱 clamp 更早 danger |
| 44 | outlier / rebase | \|dist−pred\|>max(0.8, 0.45·pred) 為 outlier，不寫 hist、平滑用預測；連續 4 幀一致（容差 max(0.35,0.18·dist)）才 rebase：hist/latHist 全換新樣本、smoothDist 重置 | 只有 pendingNear（跳近 1 幀確認）；跳遠靠 EMA 慢回；無 outlier 判定、無 rebase、hist 恆寫入平滑值 | (c) 原版 rebase 處理「量測基準真的跳了」（遮擋解除/融合來源切換）且 outlier 不污染斜率；原生跳變進 hist 污染兩點斜率、真跳近要等 pending＋平滑爬。照原版補 outlier＋4 幀 rebase |
| 45 | hist 保留 | hist/latHist 保留 1600ms、最多 24 點；canWrite 需 angleOk、distReason=ok、深度圖齡≤1600、非 tooClose | distHistory 保留 1.0s；寫入不查角度/來源，裁切時改寫末點 | (c) 原版 hist 品質把關（角度不正/深度過期的距離不進斜率）；原生全寫入，傾角邊界的假距離進 TTC。照原版補 canWrite 條件與 1.6s 窗 |
| 46 | track 保留 / prune | hits≥2 保留 2500ms（重現繼承歷史），hits<2 且 firstSeen>600ms 且 seen>300ms 清除；上限 40，淘汰最舊（未確認優先） | track 超過 coast 0.9s 即移除；上限 32，飽和以急迫度淘汰未發出者 | (c) 原版保留 2.5s 使遮擋重現不冷啟動；原生 0.9s 後歷史全失、重現走 cold（且原生無 cold 邏輯）。急迫度淘汰可保留，但保留窗照原版拉長（顯示 coasting 仍短窗） |
| 47 | coasting 外推（靜止不外推） | hits≥2、age≤1100ms、原等級非 ok 或走廊內才 coast；dist 以實測 closingSpeed 外推（靜止≈0 不縮、遠離可放大），ttc 遞減；與 live 障礙去重（lat 差<0.45 且距離比<1.5、IoU>0.25、containment>0.5） | age≤0.9s 全 track coast；coastRate=實測>0.3 用實測、否則一律 walkSpeed 外推；等級只升不降、走廊重算；無 live 去重 | (c) 原版靜止/無實測不假接近；原生無實測（含靜止、新 track）一律步速壓近，站著不動也會 coast 進 danger，且重現時雙報。照原版：外推只用實測速率、補 live 去重、coast 窗 1.1s |
| 48 | 進場確認 | 首見 provisional 不警告（tooClose 高信心例外），次幀起正常；entry/sustain 雙門檻防閃爍建/殺 track | 新 track 須 2 幀 pending 確認（高信心/danger 距離/裁切例外立即），pending 0.6s 過期、同幀不灌水、與已發出框重疊不進 pending | (b) 原生進場確認更嚴且 provisional 仍擋車道/綠燈，防單幀誤報建 track 後 coast 假警告；例外條件保近距不遲到 |
| 49 | 未知/已知交接 | 未知不採已知 track（反之亦然），交接靠注入去重＋coast 抑制 | 未知覆蓋判斷（中心距/距離差/不可明顯更近）逐幀過濾，確認計數照計 | (a) 語意等價：已知標籤優先、未知不重複報 |
| 50 | maxTracks 飽和 | 40 上限，淘汰最舊未確認優先，沉默淘汰 | 32 上限，急迫度淘汰，拒絕新候選時 obstacleSaturated 降級＋擋方向 | (b) 飽和誠實降級而非沉默丟棄，急迫度淘汰保留快速接近者 |

## 5. 走廊 / 閃避

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 51 | 走廊判定 | latL/latR 區間與 [−0.6,0.6] 重疊＋exit 遲滯；無 lat 時 bearing<12° 進、>18° 出 | [lat−halfWidth, lat+halfWidth] 重疊，halfWidth 含截斷/不確定性放大；無 lat 時 \|bearing\|≤15° | (c) 區間重疊已對齊且放大更保守，但 exit/bearing 遲滯缺失見 #5；bearing 單門檻 15° 邊界閃爍。補遲滯 |
| 52 | 閃避基本規則 | lat>0.3 往左、lat<−0.3 往右、中央先查左後查右；對側有近障礙（dist≤target+1.5、tooClose、未知距離）或 lat 未知走廊內者→停下 | 車道區間搜尋：目標區間外 0.25–1.0m 間隙候選中心（≤1.8m），淨空評分，間隙≥0.25m，相關距離 target+3m，位置未知堵全部車道；目標偏側只給反側、中央比評分 | (b) 區間車道檢查比原版中心點側別檢查嚴格（寬車侵入車道擋得住），相關距離更遠、間隙門檻明確 |
| 53 | 車道可見性 | **不檢查**：avoidText 只看其他障礙中心側別，車道在視野外也照導 | 車道須在目標/穿越平面全寬可見（visibleLatRangeM 含 tilt/roll＋餘裕 0.15/0.25m），近身平面驗中心線；不可見→stop | (b) **原版缺陷，不可退回**：直向窄 hfov 下車道常在視野外，導向看不見的區域是假方向。原生 fail-closed 改 stop 是刻意偏離，審查不重報；可用性（stop 頻率）待真機評估，不以放寬可見性解決 |
| 54 | 方向鎖 | 同 zone 1.5s 內方向不變（鎖文字），警告解除清鎖；鎖定期內不重算 | 鎖 1.5s；fresh=stop 立即改 stop＋0.6s 短鎖；換向須 3 幀確認＋鎖到期（urgent 2 幀不等鎖）；fresh 同向且鎖到期才續期；暫停/掉幀鎖保留至到期 | (b) 原版鎖文字會在鎖定側被堵時繼續叫往堵側；原生 stop 立即生效、換向遲滯、續期須 fresh 實算同向，防鎖死與翻向 |
| 55 | directionBlocked | 無此概念：degraded 只擋綠，警告照常給方向 | 幾何/掃描/姿態/FOV/盲區/飽和/雙通道不可用等原因擋方向（stop＋明示），未校準/靜音/單通道只降級不擋 | (b) 方向是行動指令，不可信時給 stop 比給錯方向安全；擋方向原因逐項明示且與 degraded 分離，審查不重報 |
| 56 | FOV 核對 | vfov 設定值直接用（長邊 FOV 60 預設），無硬體核對 | 讀硬體 activeFormat FOV，與設定差>5° 或 unknown→降級＋擋方向，不擅自覆寫校準 | (b) FOV 錯使距離/lat/車道系統性偏；核對＋擋方向是 fail-closed。風險：硬體回報錯誤會恆 stop，待真機確認回報可信度 |
| 57 | 近距離橫向盲區 | blindZone 只算中央欄前向盲區，>1.4m 降級 | danger 距離處可見 lat 範圍逐側帶號檢查（left≤−0.6、right≥0.6），不足降級＋擋方向；BEV 視野外塗暗 | (b) 走廊兩側近處看不見時不給綠/方向，原版中央盲區檢查漏掉 roll/窄 hfov 的側邊盲區 |
| 58 | 寬度截斷 | 無 widthTruncated 概念，latL/latR 以框緣幾何計 | 框貼緣/未知觸掃描邊→halfWidth+0.4、車道餘裕加大、裁切側區間延伸 | (b) 截斷寬度被低估時不貼邊導向，fail-closed |
| 59 | blocksAhead | 無（寬牆靠 unknownMaxWidthCols 拒絕，見 #63） | 前方寬塊 blocksAhead→強制 stop 不給方向 | (b) 牆面填滿前方時閃避無意義，stop＋明示更安全 |
| 60 | dirOf / arrowOf | lat ±0.45 分左/正/右，bearing ±12° 備援 | 同門檻 | (a) |

## 6. 未知層

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 61 | 掃描網格/判定 | 56×72 網格，meas<expectedGround×0.75 且差>0.30m，fwdGround 0.45–12、meas 0.25–7、\|latMeas\|≤0.9、fwdMeas 0.3–5.5；地面自校準 calib（側帶 refs≥25，median clamp 0.7–1.45，EMA 0.35）除回距離/lat | 逐像素 ratio，core<0.75k 且差>0.30、weak<0.85k 且差>0.20（窄高/牆面、3 圖確認、封頂 caution）；k 為地面比值眾數自適應，未校準 core clamp 0.40–0.82、無地面證據 0.50/0.60 | (b) 雙門檻＋地面簽名擋地面紋理、weak 封頂，整體比原版固定 0.75 更能處理未校準尺度；前提是地面比值估計經真機驗證（見執行順序） |
| 62 | 連通區塊門檻 | area≥10 格、hRows≥6、wCols≤36、填充比≥0.25、minAbsLat≤0.6；dist=fwds p20×0.95，lat=median，widthM=max(0.16, 2·bbox.w·tanH·dist) | 像素區塊：近面子集 p10 距離、lat p10–p90 半寬（下限 0.35＋不確定性＋截斷 0.4，封頂 6.0）、碎片合併 | (b) 半寬實測（p10–p90）比原版 bbox 推估更如實，車道/走廊區間不低估 |
| 63 | 寬區塊拒絕 | wCols>36 直接拒（斜坡/牆填滿畫面不報） | 寬塊不拒，分類 blocksAhead 強制 stop；掃描半寬涵蓋車道（laneHalf+0.6） | (b) 原版拒絕寬塊會漏報真牆；原生報出＋stop 是 fail-closed。掃描涵蓋車道使車道柱子擋得住閃避 |
| 64 | 確認 | 2 張不同深度圖確認；1 張例外：dist≤1.8 且 area≥26；候選 miss<2 且已確認者保留；去重（lat<0.3 且比<1.3、IoU>0.2、containment>0.5） | core 2 圖、weak 3 圖；dist≤1.8 單圖非 provisional；單圖一律進快取 provisional 擋車道/綠燈；關聯容許步行位移（距離窗含 walk·dt） | (b) provisional 擋車道防方向先承諾進未知物車道；關聯窗含步行位移修正原版圖間隔下湊不到確認的問題 |
| 65 | 注入上限 | unknownMaxInject=3，近者優先，注入前與已知框去重（IoU>0.25、containment>0.45、中心互含、nearSame） | maxCount=8，截斷標 obstacleSaturated 降級＋擋方向；覆蓋去重見 #49 | (b) 上限放寬到車道範圍但截斷誠實降級，不沉默丟棄 |
| 66 | 圖齡外推 | age clamp 0–3s，shrink=min(rate,walk)·age，rate>0.15 才外推，dist 下限 0.35 | comp=min(rate·age, 0.8, dist·25%)，dist 下限 0.2；rate 預設問題見 #38 | (b) 補償上限（0.8m/25%）防長圖齡無限外推；rate 來源修好後此列成立 |
| 67 | 未知 coasting/消失 | 深度關/降級/過期→purgeUnknownLayer 立即清軌跡與障礙；候選 miss 2 次消失 | 已確認未知新圖掃不到/過期/unevaluable→coast 至擷取後 1.6s 外推沿用，遲滯保留；[] 語意預檢區分「掃了沒看到」vs「不可評估」 | (b) 原版 purge 會一幀消失已確認柱子；原生短窗沿用＋unevaluable 不清軌跡是 fail-closed |
| 68 | 未知等級折減 | 無折減，封頂規則見 #26 | levelFactor 未校準 0.70、已校準 0.82，遲滯帶同已知 | (c) 與 #26 同一回歸：折減＋無封頂使未知 danger/caution 時機偏離 v24 規格。照 #26 修，折減只保留在顯示區間 |
| 69 | 深度圖姿態 | map 保存 capture pose/height/vfov/aspect，掃描與融合用擷取姿態；tilt 差>12° 融合拒絕 | DepthCapturePose（tilt/roll/height/FOV/串流/yaw/bias/FOV 知識/校準）與圖成對保存，median/掃描用擷取姿態；poseMismatch→unevaluable | (a) 語意一致且原生保存更完整 |
| 70 | yaw 旋轉補償 | 無（lat 為擷取座標系原樣用，圖齡短靠新鮮度窗） | 快取/coast lat 以 heading 差旋轉，\|Δ\|>40° 不補償改降級擋方向；yaw 未量測/轉向>35°/s 降級擋方向 | (b) 轉向時舊 lat 原樣用會把柱子報錯側；補償＋不可補償時擋方向是 fail-closed。yaw 符號待真機驗證 |

## 7. 距離融合

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 71 | 幾何距離 | 3D 射線（rotVec 全姿態）框底中心/左右緣，forward 為 dist，latL/latR 區間；pose 過期/地平線以上 dist=null；far 見 #9 | 3D 射線（tilt/roll）框底最近點（17 欄取樣），接觸折減人/車 0.88、靜態 0.92；lat 中心欄 | (b) 最近點＋接觸折減修正框底≠接觸點的系統性報遠，fail-closed |
| 72 | 深度取樣 | bbox 內 5×5 格（x 25–75%、y 30–90%）每格 median，≥5 值取 median，×0.85 imgsz 修正×depthScale，範圍 0.25–15m | bbox x 25–75%、y 40–85% 逐樣本 z→水平換算，p35 偏近端，覆蓋率把關（有效≥8 且≥25%、可評估≥50%） | (b) p35＋覆蓋率把關防稀疏近端噪聲與背景稀釋；z→水平同定義才可與幾何比 |
| 73 | 融合公式 | ratio≤1.45 幾何平均（等權），>1.45 取較近＋conflict；lat 依 fused/geo 縮放；geo 無值時深度補（far 且 dd>10 不補） | 一律偏近 min+差距 15%，相對差>0.4 取較近＋conflict 文案；lat 重算 | (b) 等權平均會稀釋較近值延後 danger（未校準來源尤其）；偏近融合 fail-closed |
| 74 | 圖齡補償（已知障礙） | 無：融合只查圖齡差≤1500ms，深度距離原樣用 | 依 track 運動證據補償：接近中以實測速率（上限 0.8m/25%）、靜止證據不補償、無歷史半額封頂 0.35m/15% | (b) 圖齡期間步行使深度系統性報遠；以運動證據補償且靜止不棘輪，是正確修正 |
| 75 | 框合理性 plausibleBox | w>0.008、h≥0.04、w/h≤1.02；像素比 person 0.12–1.4、vehicle 0.35–5、static 0.15–5；全寬扁框（w>0.82,h<0.2 / w>0.6,h<0.1）拒；物理高 person 0.35–2.6、vehicle 0.5–4.2、static 0.15–3.2（dist 0.8–8） | bw≥0.02、bh≥0.025、bw<0.98、像素比<10（tooClose 豁免）；寬扁（≥4）須深度確認或高信心；無類別像素比、無物理高檢查 | (c) 原版類別形狀＋物理高擋地面紋理/假框；原生只擋極端扁，person 形狀異常、物理高不可能的框可進追蹤造假警告。照原版補 plausibleBox（寬扁深度確認可並存） |
| 76 | 類別白名單 | LABELS 20 類（person/車輛 6/bench/chair/couch/table/plant/hydrant/stop sign/traffic light/dog/cat/suitcase/skateboard/parking meter），其餘 COCO 類丟棄 | 白名單擴充：加 bed/toilet/refrigerator/sports ball/horse/sheep/cow/elephant/bear/zebra/giraffe；移除 stop sign/traffic light（底邊非地面接觸） | (b) 擴充落地家具/動物、移除空中底邊類別，理由成立（框底幾何前提）；stop sign/traffic light 靠深度層補，須在 UI 限制文案明示 |
| 77 | 標籤聚合 | 取 LABELS 內最高信心類別（score<0.30 丟棄），無跨標籤聚合 | 白名單最高信心；近分標籤選過門檻者；非白名單首位時白名單須 ≥0.50 或差≤0.20 或攜帶物＋person≥0.35 才接受 | (b) 防 umbrella 首位吞 person、bicycle/motorcycle 門檻互卡；接受條件有下限把關 |
| 78 | NMS/去重 | 模型端 NMS（worker），主線無類別無關 dedup | 烘入 NMS＋類別無關 dedup（同超類 IoU>0.65、異超類 IoU>0.85 近同框，tooClose/近者優先不被抑制） | (b) 防同物雙框雙 track；異類門檻保護 person 騎 bicycle 不互殺 |
| 79 | distBias | 設定 distBias −30–30%，距離/lat/latL/latR 同乘 (1+bias/100)，改值清 track 歷史 | 無 distBias 設定（以接觸折減/折減係數/校準取代） | (c) 原版提供使用者捲尺微調距離的入口；原生無對應校準入口（markGeometryCalibrated/markDepthScaleCalibrated 無 UI 呼叫），使用者無法修正系統性偏差。補校準流程 UI（見 #95） |
| 80 | 顯示區間 | fmtDistRange：±max(0.3, dist·20%)，夾 0.2–6；cold 粗桶；tooClose「太近（盲區內）」；far「較遠（超過量測範圍）」 | displayRange：已校準 ±max(0.4,25%)、未校準放寬至 46% 誤差上界，端點分桶量化 | (b) 未校準區間誠實放寬，不用窄區間冒充精確；cold 粗桶隨 #17 補 |

## 8. safetyGate / degraded

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 81 | safetyGate 決策順序 | 純函數單一決策：idle/starting→reconnecting→waiting-camera→loading-model→model-failed→model-not-consented/cancelled→waiting-frame→interrupted→orientation→waiting-first→captureAge stale→paused→ready；clearOk=ready 且無 degraded | publish 內程序式把關：generation/幀齡/相機中斷/gyro 新鮮/tiltGate/roll，餘者進 degraded/directionBlocked 清單；notReady/degraded/clear/caution/danger 五級 | (b) 把關項目原生更全（幀齡/generation/FOV/掃描可評估/飽和）；決策分散在 publish 是可維護性問題非安全回歸，但新增把關須進同一清單不可另開路徑 |
| 82 | 未校準永不綠 | 無校準概念：degraded 清單不含校準，裝備齊全即可綠 | 幾何/深度任一未校準恆 degraded、永不 clear（只擋綠不擋警告/方向） | (b) 未捲尺校準的距離不可支撐「前方安全」宣稱；誠實降級，審查不重報。校準流程接通前恆黃是預期狀態，不是 bug |
| 83 | degraded 清單 | 畫質（低光/逆光/模糊/品質差）、盲區>1.4、深度關/未同意/降級/載入中/圖過期未就緒、鏡頭方向未驗證、手動傾角、perf 降速、聲音關/未就緒、靜音中、省電模式 | 畫質（太暗/過曝/局部遮擋/局部過曝）、盲區、深度未載入/未更新/掃描不可評估/關閉、飽和、yaw、姿態變化、FOV、相機未驗證、靜音/聲音/震動不可用、雙通道不可用、fps<3、過熱、未校準、blocksAhead | (b) 清單更全且分 degraded/directionBlocked 兩層；原版「手動傾角/省電」原生無對應模式（見 #93/#94） |
| 84 | clearBlocker（綠橫幅守門） | 有 danger/caution 障礙或確認中候選→「前方有障礙物確認中」；走廊內 dist≤6 障礙→「前方有障礙物」；兩者擋綠 | corridorPresent：任一障礙 dist=null 或 dist≤6（不限走廊）擋綠 | (b) 原生擋綠範圍更寬（側邊近障礙/未知距離也不給綠），fail-closed；確認中語意隨 #20 補 |
| 85 | 畫質閘門 | checkPixels：亮度分布分 lowlight/backlight/blur/quality，進 degraded；黑畫面/凍結另走 interrupted | 抽樣亮度：太暗/過曝/3×3 中央下方局部遮擋/過曝→degraded＋擋方向 | (b) 局部遮擋（手指/口袋邊）原版整體統計漏檢；原生擋方向更嚴。blur/backlight 細分遺失是文案層，非安全回歸 |
| 86 | 凍結/中斷偵測 | frameFrozen/contentFrozen/trackMuted/black、rvfc 證據、recovery 3 幀＋epoch 同步、復原階梯→重連 | CameraSession 中斷/預覽凍結遮罩、generation/launchEpoch 綁定、watchdog 1.2s 降級＋相機/gyro 節流重啟、首幀驗證 | (b) 原生以 PTS/generation 把關舊幀，語意等價且更嚴；復原階梯細節屬平台層（見第 11 節） |
| 87 | 暫停/恢復訊號 | warnTick：paused/notready 一集一次低音雙聲（330→262），恢復上升雙聲（523→784）；靜音時 latch 照記不重發 | 暫停低音雙聲＋長鈍震、恢復須 gateReady 穩定 0.8s 上升雙聲＋短震；逐通道送達 latch、未送達節流重試、通道重開補發、切背景先發訊號 | (b) 逐通道送達確認修正原版靜音 latch 假送達；穩定門檻防邊界轟炸 |
| 88 | 聲音警告節奏 | interval=clamp(220+ttc·260,220,950)ms，caution 下限 1600ms；caution 音訊延遲（ttc<2.2 或 dist≤3 或確認>1800ms 才響）；靜止目標同 zone/等級/距離桶只通知一次；頻率 imminent 1080/danger 920/caution 640，pan 依 bearing | AlertRepeatGate 退避（caution 1.2s 起、danger 0.6s 起，逐次加倍至上限 6/2.4s），升級/換向立即（0.25s 下限）；pan 依閃避方向 ±0.85；caution 單聲 880Hz、danger 雙聲 1320Hz；無 caution 音訊延遲、無靜止只通知一次 | (c) 原版 caution 先視覺後音訊、靜止不重複轟炸，是 v24 防疲勞設計；原生 caution 立即響且退避上限仍重複，靜止柱子前站立會持續響。照原版補 caution 音訊門檻＋靜止通知鍵（退避/升級立即保留） |
| 89 | 震動警告 | Android navigator.vibrate：danger 420ms、caution 2000ms 間隔，方向圖案（左 [90,60,90]、右 [90,60,90,60,90]、中 danger 160/caution 70）；iOS 網頁不支援停用 | CoreHaptics：方向圖案＋強度分級，退避 gate（0.8s 起，上限 caution 4s/danger 2s），升級/換向立即，送達確認 | (b) 原生震動是主要通道且有送達確認；間隔退避防轟炸。靜止只通知一次同 #88 一併補 |
| 90 | 靜音 | 30 秒靜音（只擋聲音，震動照發），degraded 明示，倒數顯示 | 30 秒靜音同語意，degraded 明示，通道重開補發未送達訊號 | (a) |

## 9. 設定

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 91 | 高度/vfov/walkSpeed | height 0.8–1.4（預設 1.10）、vfov 40–85（預設 60，長邊）、walkSpeed 0.6–2.2（預設 1.4）；改 height/vfov 清 track 歷史，walkSpeed 立即重判定 | 同範圍/預設，NaN/inf 回預設、越界夾範圍；改 height/FOV/tiltBias 撤銷幾何校準、設定變更使已發布 clear 失效降級一幀；不清 track 歷史 | (b) 撤銷校準＋失效降級比原版清歷史更誠實；歷史距離以舊幾何算的殘留由平滑/折減吸收，待真機確認 |
| 92 | depthScale | 0.5–2.0 手動填，改值清歷史 | 0.5–2.0，手動改值撤銷深度校準宣稱＋模型版本綁定 | (b) 改值撤銷宣稱防舊校準洗白新倍率 |
| 93 | 手動傾角 fallback | gyro 未授權/無資料→手動滑桿傾角，警告照跑＋degraded「手動傾角」＋notice 明示準確度降低；live gyro 恢復自動退出 | 無手動傾角：gyro 無資料/不同步即暫停警告 | (c) 原版在 gyro 不可用時仍提供降級警告；原生直接停擺。原生 CoreMotion 可用性高於網頁，但授權拒絕/感測異常時無 fallback 是功能回歸。補手動傾角＋degraded 明示（或明示為刻意不做並寫入限制文案） |
| 94 | 省電模式 | powerSaver：fps 上限 7、深度暫停、degraded 明示 | 無省電開關；thermal 降載自動＋degraded 明示 | (b) 以 thermalState 自動降載取代手動省電，語意等價且不靠使用者記得開 |
| 95 | 校準流程 | distBias/depthScale 手動填即生效（無宣稱概念） | 校準宣稱機制完整（捲尺擬合＋holdout、模型版本綁定、持久化）但無 UI 入口呼叫 mark*，恆未校準恆黃 | (c) 機制在、入口缺：使用者永遠無法完成校準離開恆黃，長期會無視黃色。補捲尺校準流程 UI 接通既有宣稱入口 |
| 96 | 設定持久化 | localStorage schema 5，載入夾範圍，consent 版本不符只重置同意欄位 | UserDefaults，載入驗證 NaN/範圍，校準旗標/版本/紀錄成對載入，損壞值不冒充宣稱 | (a) 語意一致，原生驗證更嚴 |
| 97 | 清除設定 | 重置全部（含同意、distBias、depthScale、powerSaver、preview） | clearSettings 重置數值/開關＋明示撤銷校準宣稱 | (a) |
| 98 | 預覽開關 | previewOn 控制預覽小窗 | previewOn 同，設定 sheet 開啟時原生預覽壓掉、凍結遮罩 | (a) |

## 10. UI 狀態

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 99 | 單一警告狀態 | state.warning 單一來源，banner/巨字/BEV/清單/聲音全讀同一份；safetyGate 純函數 | WarningState 單一來源，publish 一處裁決方向/等級，聲音/震動/橫幅共讀；但 bridge.js 二次推導（見 #100）破壞單一來源 | (c) 原生核心已對齊，破口在 bridge 層，隨 #100 修 |
| 100 | bridge 二次推導 | 無 bridge：UI 直接讀 state.warning/gate/obstacles，不重算等級/綠/目標 | bridge.js `displayState` 重算 eff 等級（障礙 max 覆寫）、green 資格（校準/深度再驗）、目標挑選 fallback（warnTargetId 缺失時自選）、BEV 可見多邊形重算、障礙顏色重算 | (c) **應消除**：原生 publish 已是單一真相，JS 重算會與原生分歧（兩套綠資格、兩套目標），且舊殼/缺欄位時 fallback 自選目標冒充原生裁決。改為 payload 帶齊 eff/green/targetId/顏色/可見多邊形，JS 只驗 schema＋stale fail-closed 後照渲染，不推導 |
| 101 | banner | idle/landscape/paused/notready/blocker/degraded（前 3 項＋總數）/green 分支，文案含「無法確認前方是否安全/仍請自己看路」 | bannerText 原生組裝，degraded 全清單進 sub（警告中不截斷），green 文案同 | (a) 語意一致；degraded 顯示項數差異屬文案層 |
| 102 | 巨字卡/最近物 | 警告中顯示警告目標，否則 nearestObstacle（非 provisional，obstaclePriority）；無目標顯示 blocker/沒有（已知）障礙物＋degraded 前 2 項 | warnTarget/nearest 原生挑選，nearest 優先走廊內；無目標文案依深度掃描狀態分「沒有偵測到/沒有已知」 | (a)（bridge fallback 自選目標的問題在 #100） |
| 103 | BEV | range 6m、走廊帶、盲區弧、障礙點（provisional 灰、未知距離/超距標示）、最近物文字 pill、aria-label 摘要 | bridge.js 畫 BEV：range/corridor 讀 payload，視野外塗暗、盲區標示、目標標籤；可見多邊形 JS 重算 | (c) 畫面元素已對齊；可見多邊形應由原生 payload 提供（#100），JS 重算與原生 visibleLatRangeM 分歧時 BEV 宣稱的覆蓋是假的 |
| 104 | 障礙清單 chips | 非 provisional 前 3（obstaclePriority）＋「另有 N 個」，label·方向＋distText，邊框色=等級色 | 前 3＋另有 N，排序 warnTarget 優先後等級/距離，chip 色依 displayState.green | (c) 數量/格式已對齊；排序與顏色應讀原生欄位（#100），不自算 |
| 105 | 傾角面板 | 角度數值/狀態/來源（陀螺儀/手動/凍結/未授權）、sweetBand 提示、盲區文案、tiltOverlay 暫停覆蓋 | tilt/roll/blindZone payload，bridge 渲染角度面板；無手動來源（#93） | (a)（手動來源隨 #93） |
| 106 | pills/notice | 相機/模型/深度 pill 依 gate 新鮮度，notice 彙整離線/手動/靜音/效能/鏡頭方向/深度狀態/畫質/同意/省電/wake lock 失敗 | payload 帶 cameraReady/depthFresh/fps/muted 等，bridge 渲染 pills；degradedReasons 原生清單單一真相 | (a) |
| 107 | live region 播報 | announceWarning：danger/caution 以 trackId＋距離桶去重播報，解除播「前方警告已解除」 | bridge live region 以 eff＋banner 去數字鍵去重，danger/caution 立即播、degraded 防抖 | (b) 去重鍵去數字防每秒洗版，急迫立即播；語意等價 |
| 108 | stale UI | watchdog markStale 清舊框、banner notready，不殘留綠 | bridge payload 年齡>1.5s stale 顯示、原生 watchdog 1.2s 先降級、WebUI 凍結切原生備援 | (b) 雙層 stale 把關＋原生備援，fail-closed |

## 11. 平台專屬 N/A

| # | 項目 | 網頁 v24 | 原生現況 | 判定 |
|---|---|---|---|---|
| 109 | 模型下載同意 | YOLO26n 約 9MB＋depth 約 20MB 下載同意卡，SHA-256 驗證，consent 版本綁定，拒絕無備援模型明示 | 四顆模型隨 App bundle（YOLO26n／YOLO26n-depth／DepthAnythingV2SmallF16／DA3-Small，IPA 約 107MB），CI 逐檔 SHA-256 斷言；模型下載通道契約恰雙模型（YOLO 兩顆）尚未擴充，DA2/DA3 bundled-only；無下載同意流程 | (d) 平台專屬：原生無下載負擔，同意卡不適用；雜湊驗證在 CI 完成 |
| 110 | 相機取得/復原 | getUserMedia 約束階梯、facingMode 驗證、rvfc、track muted/ended、重連階梯 | AVCaptureSession、首幀驗證、硬體 FOV 讀取、中斷通知、節流重啟 | (d) 平台專屬：各自平台的串流健康機制，語意（不拿舊畫面給綠）已在 #86 對齊 |
| 111 | gyro 授權 | DeviceOrientationEvent.requestPermission 手勢內請求、iframe 阻擋判定、拒絕不自動重問 | CoreMotion deviceMotion，系統授權，15Hz 採樣＋幀時刻同步 | (d) 平台專屬（手動 fallback 缺失是 #93，非此列） |
| 112 | 音訊解鎖 | AudioContext 手勢解鎖、靜音開關提醒、duck 無 | AVAudioSession .playback、duck 只在播放期間、音量/session 降級偵測 | (d) 平台專屬 |
| 113 | wake lock | navigator.wakeLock，失敗 notice 明示 | isIdleTimerDisabled，wakeLockHeld 誠實回報 | (d) 平台專屬 |
| 114 | 橫向/方向 | landscape 偵測暫停、streamOrientation/crop 校正寬幅 | 直向鎖定＋roll 閘門，串流尺寸進幾何 | (d) 平台專屬 |
| 115 | 熱更新/PiP | 無 | 熱更新已接通本機未部署（Ed25519 驗簽、A/B 槽，見 README）；PiP 已編入正式 build、運行時開關預設關，窗只有「偵測已暫停」靜態卡片、無相機畫面、偵測切背景照樣暫停，`UIBackgroundModes=[audio, voip]`（voip 只供暫停卡片浮窗存活、非通話不保相機、多工相機明示關閉） | (d) 平台專屬，不進 parity。非通話宣告 voip 上架審核高風險（Guideline 2.5.4），自用側載前提；**目前無 build-flag 切分，產不出無 voip 的上架版（殘留）**，上架前須先做殼切分（移除 voip 並停用浮窗）並同步 CI 契約。開啟 PiP 後 voip 使程序在背景保活，長時間浮窗可能增加耗電/發熱，未真機量測。PiP 浮起/卡片呈現/還原/收起/鎖屏/耗電保活尚未真機驗證（清單見 README） |
| 116 | 背景行為 | visibilitychange 暫停判斷、回前景 grace | 切背景/inactive 先發暫停訊號再停、清追蹤、回前景重新啟動橫幅 | (d) 平台專屬（暫停訊號語意已在 #87 對齊） |

## 深度後端補記（2026-12-21，非 parity 列）

原生現行四顆 bundled 模型、深度後端三選一並存切換（預設
YOLO26n-depth 768 metric；DepthAnythingV2SmallF16 518×392 與
DA3-Small 504×504 為相對 inverse depth、越大越近、非公尺，經
地面幾何錨定才進公尺管線，永遠降級、不可宣稱捲尺校準——與
#82 未校準永不綠同向，審查不重報）。DA3 provenance：官方
`depth-anything/DA3-SMALL` revision
`e08cab65ca0ec38e7826075418411ab90cab4da3`、`model.safetensors`
137248940 bytes、SHA-256
`364492e38a3a06d221ac75da7f6621ada3f2361cd24fde11ba79091e9f40efcf`、
Apache-2.0，`ci/convert_da3.py` 自轉 FP16、輸出 `depth_inv`
[1,504,504] inverse；授權/provenance 見 `THIRD_PARTY_NOTICES.md`
（YOLO AGPL 自用、DA2 來源/授權未查證為殘留）。DA2/DA3
bundled-only 理由：模型下載通道契約恰雙模型尚未擴充，IPA 約
107MB。版號同步：殼 `MARKETING_VERSION 0.1.4`、bundle 標記
`2026.12.21-48`、目前 dist `2026.12.21-48`（minShell 0.1.4，與標記同步相等；model pack minShell 維持 0.1.3）。網頁 v24 無此三後端
切換，屬平台專屬新增，不進上方 116 列判定/統計；相對後端的
未知層/融合語意仍受 #14/#26/#61–#68 約束，真機錨定品質待驗證。

## 統計

- 總列數：116
- (a) 已對齊：18
- (b) 原生刻意偏離且更安全（不重報）：52
- (c) 原生回歸應照原版修：38
- (d) N/A 平台專屬：8

## 執行順序建議

1. **先 CI 編譯**：原生至今未編譯驗證（導航鎖 `@MainActor` 簽名、Swift 型別、模型 I/O）。先讓 CI 綠燈、產出可安裝 IPA，之後所有 (c) 修復才有驗證基礎；編譯錯誤與 parity 修復分開 commit，不混。
2. **修 (c)，依相依順序分批**：
   - 第一批（TTC/等級地基）：robustSlope＋conf（#31/#32/#37）→ cold/靜止/entering（#17/#18/#19/#33）→ 類別投票（#41）→ outlier/rebase＋hist 把關（#44/#45）。這批是原版 gradeObstacle/publishObstacles 的核心語意，補完等級判定才與 v24 同構。
   - 第二批（狀態機）：確認計時＋dwell＋TTC exit＋走廊/roll 遲滯（#20/#21/#3/#5/#8/#51）→ coasting 靜止不外推＋live 去重＋track 保留 2.5s（#47/#46）→ 未知層封頂（#26/#68）＋無 rate 不外推（#38）。
   - 第三批（輸入品質）：plausibleBox（#75）、夜間車輛門檻（#15）、distMax 10m（#9）、tooClose 遲滯（#11）、depthConflict 走廊外（#25）、走廊外壓級（#23）、detectHang 隔離（#13）。
   - 第四批（呈現/通道）：bridge 二次推導消除（#100/#103/#104，payload 補齊 eff/green/target/顏色/可見多邊形）→ caution 音訊門檻＋靜止通知（#88/#89）→ 手動傾角 fallback（#93）→ 校準流程 UI（#95/#79）。
   - 每批修完更新本表判定（(c)→(a) 或註記新 (b) 理由），不另開新表。
3. **真機對照場景**（同場景網頁 v24 與原生並排/先後跑，錄影回放比對警告時機）：
   - 靜止站立面對柱子 2m/3.5m（靜止不假接近、未知封頂、聲音只通知一次）。
   - 步行接近靜止障礙 6m→1m（cold→caution→danger 時機、TTC 顯示、確認計時）。
   - 側向切入行人（entering 提前 caution）。
   - 快速接近車輛/對向行人（growth TTC、coasting 外推、urgent 換向）。
   - 遮擋重現（track 保留繼承歷史 vs 冷啟動）。
   - 閃避車道被柱子堵、車道在視野外（(b) stop 行為確認不退回，量 stop 頻率評估可用性）。
   - 未校準恆黃、FOV 核對、roll/tilt 邊界抖動（遲滯）。
   - 捲尺校準全流程（距離誤差、折減係數 #30、地面比值 #61、yaw 符號 #70、roll 補償符號、硬體 FOV 回報值）。
   - 對照結果回填本表：(b) 偏離若真機證明不可用，改標 (c) 並寫證據，不憑感覺放寬。
