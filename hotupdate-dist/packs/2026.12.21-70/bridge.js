"use strict";
/* 顯示層 bridge（原生核心 + 網頁介面層）
   原生 Swift 負責：相機 / CoreML 雙模型 / 陀螺儀 / 警告決策 / 聲音 / 震動。
   本檔只負責：把原生推送的 WarningState 畫出來（狀態帶 / BEV / 巨字 /
   預覽小窗 / 設定），並把按鈕與設定事件回傳原生。
   本檔不含任何警告邏輯、不載模型、不連網路；熱更新只能換顯示層檔案，
   碰不到 safetyGate（見 HotUpdate.swift 邊界）。
   協定：
     JS -> 原生：window.webkit.messageHandlers.native.postMessage({type, ...})
       type: ready {gen} | ack {seq, gen, render, geo?} | start | stop | toggleMute |
             settingsOpen | settingsClose | settings {values:{...}} |
             clearSettings | openNativeControl（單一定版，無別名；
             openNativeControl 只開原生控制 sheet，JS 不持有開關真相）
     原生 -> JS：window.PedestrianUI.render(payload)   // 10Hz 快照，見 WebBridge.swift
       render 經 latest-only coalescing 只畫最新 pending；處理完
       經雙 requestAnimationFrame 回 ack{seq,gen,render,geo} 並推進
       （geo=版面幾何 innerH/wrap/bev/actions rect，只在原生注入
       __pedestrianAckGeo 旗標的新殼送出——舊殼 gate 只收 4 欄，
       多帶一欄會把 ack 整筆丟棄；新殼以 geo 判定版面塌陷，
       退化走 loadFailed、不 confirmHealthy）
       lastSeq（綁快照世代）。render 為該包實際結果：
       ok（renderBody 完整成功）| stale（已過期，畫 stale 畫面）|
       invalid（驗證失敗）| exception（renderBody throw）|
       hidden（hidden 時收到、未畫）。只有 ok 是 paint 健康證明；
       非 ok ack 只證明 JS/雙 rAF 存活，原生不據此 paint-confirm、
       續綠窗、認指紋或確認健康（雙 rAF 本身亦不證明已上屏，
       原生以擷取錨點 deadline 封頂 ok ack 效力）。
     預覽小窗為原生 PreviewOverlay 疊層，網頁 #viewport 保持隱藏。 */
(function () {
  var $ = function (id) { return document.getElementById(id); };
  /* send 回傳是否真的交給原生 handler：失敗（handler 不存在/
     postMessage throw）不可標記已送——ack 不推進 lastAckSentSeq
     靠 heartbeat 補排、設定不丟棄靠 flushSettings 還原重送，
     其餘意圖（start/stop/靜音/sheet/清除/ready）本就有未確認
     重送/逾時揭露。注意回傳 true 只證明交給 WebKit，不證明
     原生 gate 接受（節流/世代把關在原生端）。 */
  function send(msg) {
    try {
      var handler = window.webkit && window.webkit.messageHandlers &&
        window.webkit.messageHandlers.native;
      if (!handler || typeof handler.postMessage !== "function")
        return false;
      handler.postMessage(msg);
      return true;
    } catch (e) { return false; }
  }
  function clamp(v, lo, hi) { return Math.min(hi, Math.max(lo, v)); }
  /* Dynamic Type 倍率:原生 WebBridge 依系統字級注入 --dt-scale
     (style.css 膠囊字級同乘此值);canvas 膠囊/pill 讀同一變數,
     不另造第二份倍率。舊殼未注入/讀不到時退回 1,不假縮放。 */
  /* dtScale 快取：getComputedStyle 每幀多次呼叫會逼
     layout；500ms TTL 內回快取，值變化時清 measure/DOM
     rect 快取（字級變了舊寬度/膠囊位置全失效）。resize
     另強制失效（見 resize handler）。 */
  var dtScaleCache = null, dtScaleCacheAt = -1e9;
  var textMeasureCache = Object.create(null);
  var textMeasureCacheSize = 0;
  var domRectCache = Object.create(null);
  function clearMeasureCaches() {
    textMeasureCache = Object.create(null);
    textMeasureCacheSize = 0;
    domRectCache = Object.create(null);
  }
  function dtScale() {
    var nowMs = monoNow();
    if (dtScaleCache != null && nowMs - dtScaleCacheAt < 500)
      return dtScaleCache;
    var v = 1;
    try {
      var raw = parseFloat(getComputedStyle(document.documentElement)
        .getPropertyValue("--dt-scale"));
      v = isFinite(raw) && raw > 0 ? clamp(raw, 0.5, 2) : 1;
    } catch (e) { v = 1; }
    if (dtScaleCache != null && v !== dtScaleCache) {
      clearMeasureCaches();
      /* dt 變化改變巨字可用級距：rAF 重算 fit
         （scheduleFitNearest 定義在後，函式宣告
         hoisting；首次載入 dtScaleCache 為 null
         不觸發）。 */
      if (typeof scheduleFitNearest === "function")
        scheduleFitNearest();
    }
    dtScaleCache = v; dtScaleCacheAt = nowMs;
    return v;
  }
  /* measureText 有界快取（font+text 為鍵）：標籤/膠囊
     每幀重測同文案是純浪費；上限 256 條，滿了整表
     清掉重建（有界，不無限長）。DT 變化經 dtScale
     清表、resize/DPR 變化另清（fitCanvas/resize）。 */
  function measureTextWidth(ctx, text) {
    var key = ctx.font + "\n" + text;
    var hit = textMeasureCache[key];
    if (hit != null) return hit;
    var width = ctx.measureText(text).width;
    if (textMeasureCacheSize >= 256) clearMeasureCaches();
    textMeasureCache[key] = width;
    textMeasureCacheSize++;
    return width;
  }
  /* 隱私/清除文案單一常數（第21-32項）：index.html
     初始、idle、running（只加前綴）逐字一致，bridge
     覆寫點一律用常數，不再各寫一份漂移。 */
  var IMAGE_PRIVACY_TEXT = "影像不上傳；若前方車路開啟，" +
    "偵測中查詢座標會送至 Overpass（見設定說明）";
  /* 與 index.html #clearSettingsHint canonical 字串逐字
     同步（Q1 定版：實際重置值逐項列明，預覽小窗是開、
     PiP 浮窗是關，兩者不可混寫）；改一邊必須改另一邊，
     privacy copy 契約測試把關。 */
  var CLEAR_SETTINGS_HINT =
    "清除後實際重置值：預覽小窗開、警告聲音開、震動開、" +
    "深度輔助開、深度模型 YOLO26n-depth；PiP 浮窗關、" +
    "AR 牆面關、自動步速關、前方車路關；手持高度 1.10 " +
    "公尺、長邊視野角 60°、步速 1.4 公尺/秒、深度尺度 " +
    "1.00 倍、傾角偏差 0，並撤銷幾何與深度校準。清除" +
    "設定不會清除診斷 log，診斷 log 請於原生控制面板以" +
    "「清除 log」清除。偵測中不可清除；展開本區後再點" +
    "下方按鈕才會送出清除。";
  var CLEAR_SETTINGS_RUNNING_HINT =
    "偵測中不可清除設定，請先停止偵測。" + CLEAR_SETTINGS_HINT;
  /* VoiceOver hint(aria-describedby 目標)依狀態改寫:同文案不重寫,
     10Hz 快照不 churn DOM/輔助科技。 */
  function setHint(id, text) {
    var el = $(id);
    if (el && el.textContent !== text) el.textContent = text;
  }
  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  var bev = $("bev"), bctx = bev.getContext("2d");
  var last = null;          // 最新「成功 render」的原生快照
  var lastSeq = 0;          // 最新已處理 seq（成功/驗證失敗/例外/過期皆推進；原生單調遞增，頁面重載歸零）
  var lastRenderAt = 0;     // 最新成功 render 的收到時刻（單調 performance.now）
  var lastAgeAtReceiptMs = 0;  // 該快照收到當下的有效年齡（含傳輸）
  /* P0 深度圖齡錨點：depthAgeMs 是組包當下圖齡，顯示期間會繼續
     老化。收到時以 depthAgeMs + 傳輸時間錨定，之後以單調時鐘
     推算即時圖齡；depthAgeMs=1200 的快照不可再顯示 1.2 秒
     （實際圖齡 2.4 秒）仍宣稱新鮮/給綠。 */
  var depthAnchorSeq = 0, depthAgeAtReceiptMs = null,
      depthReceivedMono = 0, depthExpiryTimer = null;
  /* 單調時鐘：收到後經過時間一律 performance.now，牆鐘跳變
     （NTP/手動改時間）不延長也不縮短綠窗。 */
  function monoNow() { return performance.now(); }
  /* P0 #7：stale 以「狀態年齡」判，不以收到時刻判。原生心跳會
     重送同一份舊 clear（seq/tsMs 都是新的），只看收到時刻會被心跳
     餵飽、綠色無限殘留。有效年齡 = payload.stateAgeMs（錨定幀
     擷取時刻，組包時算）+ 傳輸/佇列時間（收到牆鐘 - tsMs，
     同機牆鐘；tsMs 明顯在未來 = 牆鐘倒跳，整包當 stale）+
     收到後單調經過時間。>1.2 秒即 stale，與原生 watchdog
     （擷取後 1.2 秒降級）同一綠窗，不再多給 0.3 秒。 */
  var STALE_STATE_MS = 1200;
  var staleShown = false;
  /* stale 畫面是否真的畫完（DOM / BEV 分開記）：staleShown 只代表
     語意上已進入 stale，不代表重畫成功。舊寫法先 latch staleShown
     再畫，DOM 或 drawBev 任一 throw 後，後續 showStale 全被
     early-return 擋掉，舊雷達/綠色殘留到下一幀成功 render 為止
     （快照持續中斷時即永久殘留）。改為未畫完不 latch：下一次
     showStale（100ms 輪詢/到期計時/resize/回前景）或 500ms
     重試計時器只補畫失敗的那一半，直到畫完或新快照恢復。 */
  var staleDomPainted = false, staleBevPainted = false;
  var staleRetryTimer = null;
  var sheetOpen = false;
  var sheetLocalChangeAt = 0;  // 本地開關 sheet 時刻（原生回送同步防打架）
  var bootAt = monoNow();
  var lastNearestHtml = "", lastListKey = "", lastBannerKey = "";
  var lastSpeedChipHtml = "";
  var lastModelFpsHtml = "";

  /* ---------- BEV 鳥瞰圖（移植網頁版 drawBev，資料來自原生） ---------- */
  var BEV_RANGE = 6;
  /* 視覺偵測封頂（P0 假覆蓋）：bev.rangeM 可為 10 只供前方
     車路淡化顯示與比例尺；可見地面、藍色走廊、障礙位置
     三路徑（3D/2D）一律封頂 6m，6-10m 只畫淡化道路 +
     未偵測標籤，不得暗示該區已被偵測覆蓋。 */
  var DETECT_CAP_M = 6;
  /* 前方車路（Overpass）：display-only，6-10m 未偵測留空，
     障礙永不畫到 6m 外；舊殼缺欄視為 off。 */
  function roadAheadOf(p) {
    var r = p && p.roadAhead;
    if (!r || typeof r !== "object" || !Array.isArray(r.segments))
      return null;
    return r;
  }
  /* 退化段隔離（第20項）：逐段驗證顯示多邊形，畸形段
     （非陣列/點數不在 3–8/座標非數或超出 lat ±10、
     fwd [-0.5,10]/零面積共線）只丟該段，其餘段與
     nearest/膠囊照常——舊法一段畸形就把整層 roadAhead
     判 null，好段也陪葬。段數超 24 只取前 24 段有效段。
     界外容忍 1e-9 並 snap 回界上：clip 交點浮點內插
     差 1e-16 量級越界曾整段被丟少畫；真越界（>1e-9）
     仍整段丟。回傳 snap＋去重（連續/首尾，1e-9 內）
     後的副本，去重後 <3 點或零面積丟該段；segments
     本身非陣列回 null（整層畸形）。 */
  function sanitizeRoadSegments(segments) {
    if (!Array.isArray(segments)) return null;
    var EPS = 1e-9;
    var out = [];
    var seenSegKeys = {};
    for (var i = 0; i < segments.length && out.length < 24; i++) {
      var poly = segments[i];
      if (!Array.isArray(poly) || poly.length < 3 ||
          poly.length > 8) continue;
      var ok = true, pts = [];
      for (var j = 0; j < poly.length; j++) {
        var q = poly[j];
        if (!Array.isArray(q) || q.length !== 2 ||
            !isNum(q[0]) || q[0] < -10 - EPS || q[0] > 10 + EPS ||
            !isNum(q[1]) || q[1] < -0.5 - EPS ||
            q[1] > 10 + EPS) { ok = false; break; }
        var pt = [clamp(q[0], -10, 10), clamp(q[1], -0.5, 10)];
        var last = pts[pts.length - 1];
        if (!last || Math.abs(pt[0] - last[0]) > EPS ||
            Math.abs(pt[1] - last[1]) > EPS) pts.push(pt);
      }
      if (!ok) continue;
      if (pts.length > 1) {
        var first = pts[0], tail = pts[pts.length - 1];
        if (Math.abs(first[0] - tail[0]) <= EPS &&
            Math.abs(first[1] - tail[1]) <= EPS) pts.pop();
      }
      if (pts.length < 3) continue;
      var area2 = 0;
      for (var k = 0; k < pts.length; k++) {
        var cur = pts[k], nxt = pts[(k + 1) % pts.length];
        area2 += cur[0] * nxt[1] - nxt[0] * cur[1];
      }
      if (Math.abs(area2) <= 1e-9) continue;
      /* 同形段去重（第32項後半，舊殼防禦）：量化
         0.001m 旋轉/反向不變鍵，重複段不疊畫、
         不吃 24 段封頂額度（迴圈續掃後段）。 */
      var flat = pts.map(function (q) {
        return Math.round(q[0] * 1000) + "," +
          Math.round(q[1] * 1000);
      });
      var segKey = null;
      [flat, flat.slice().reverse()].forEach(function (seq) {
        for (var st = 0; st < seq.length; st++) {
          var joined = seq.slice(st).concat(
            seq.slice(0, st)).join(";");
          if (segKey === null || joined < segKey)
            segKey = joined;
        }
      });
      if (seenSegKeys[segKey]) continue;
      seenSegKeys[segKey] = true;
      out.push(pts);
    }
    return out;
  }
  /* 車路 DTO 語意驗證（第24項後半）：原生新鮮度全閘
     （WebBridge roadFresh）把 status/statusText/距離/
     精度/段/旗標/寬度/waiting/displayRangeM（含
     bev.rangeM）同進同出；JS 不可只驗 status 是字串就
     照單全收——未知 status 配 segments/display10 會畫
     未驗證語意的路面，statusText 型別錯會被當空文案
     讓膠囊無聲消失，過期組欄位半套（waiting/off 卻帶
     段/距離/10m、bev.rangeM 與 displayRangeM 不一致）
     會殘留舊宣稱。白名單與 RoadAhead.State 狀態集合、
     WaitingReason、WidthSource rawValue 同步（契約測試
     對照）；任一型別/語意不一致整層一致降級為
     waiting＋過期文案、段/距離/旗標清空、維持 6m，
     不部分採用、不無聲消失（display-only，不整包
     stale 蓋掉警告顯示）。舊殼缺欄（optional 省略
     key、onRoad/sideRoad 未加欄）視為 nil/未判定，
     不因此降級；帶了就必須型別與語意都成立。 */
  var ROAD_STATUSES = ["off", "waiting", "ok", "onRoad",
    "sideRoad", "noRoad", "poorGPS", "headingUnknown",
    "error"];
  var ROAD_WAITING_REASONS = ["locating", "querying",
    "backoff", "poorAccuracy", "loadShed"];
  /* 授權問題（第21項前半）：與 RoadAhead
     AuthorizationIssue rawValue 同步。 */
  var ROAD_AUTHORIZATION_ISSUES = ["denied", "restricted",
    "reducedAccuracy", "notDetermined"];
  var ROAD_WIDTH_SOURCES = ["width:carriageway", "width",
    "est_width", "lanes", "default", "area"];
  /* 結構化顯示語意（原生 distanceDisplay）：kind 非
     integer 不得印單點距離，side 方向不取代前方距離。
     舊殼缺欄只看 statusText 降級。 */
  var ROAD_DISTANCE_KINDS = ["integer", "interval",
    "unknown", "onRoad", "footEdge", "sideOnly"];
  var ROAD_SIDE_DIRECTIONS = ["left", "right", "center"];
  function degradedRoadAhead() {
    return { status: "waiting", displayRangeM: 6,
      nearestRoadM: null, onRoad: false, sideRoad: false,
      accuracyM: null, displayNearestM: null,
      uncertaintyM: null, distanceKind: null,
      sideDirection: null, sideShallow: null,
      widthSource: null,
      nearestWidthM: null, waitingReason: null,
      retryInS: null, authorizationIssue: null,
      statusText: "前方車路：資料過期或不一致，雷達顯示維持 6 公尺，未提示不代表無路口",
      segments: [],
      attribution: "© OpenStreetMap contributors" };
  }
  /* 語意混合式驗證輔助（第21-32項）：不做黑名單全文，
     只抓假安全形狀——noRoad 缺保留語、降級狀態假精確
     距離、文案距離與 DTO 距離矛盾、精確狀態配大誤差/
     過遠入路、段幾何與宣稱距離粗不一致。合法包（含
     「·地圖不完整」後綴、accuracy 5–7 遲滯帶、nearest
     11–12 roadExit 整數化、hold 無段、舊殼缺欄）不誤殺。 */
  function roadIncompleteSuffix(text) {
    return (typeof text === "string" &&
      text.indexOf("地圖不完整") >= 0) ? "·地圖不完整" : "";
  }
  function roadTextDistanceM(text) {
    if (typeof text !== "string") return null;
    var m = /(?:前方入路|入路|最近邊)約\s*(\d+(?:\.\d+)?)\s*公尺/
      .exec(text);
    return m ? parseFloat(m[1]) : null;
  }
  function roadSegmentMinDistM(poly) {
    /* 原點到多邊形最小距：含原點回 0，否則逐邊算
       原點到線段距離。段已 sanitize（3–8 點、界內）。 */
    var inside = false, best = Infinity;
    for (var i = 0, j = poly.length - 1; i < poly.length;
         j = i++) {
      var a = poly[j], b = poly[i];
      if (((a[1] > 0) !== (b[1] > 0)) &&
          0 < (b[0] - a[0]) * (0 - a[1]) / (b[1] - a[1]) + a[0])
        inside = !inside;
      var dx = b[0] - a[0], dy = b[1] - a[1];
      var len2 = dx * dx + dy * dy;
      var t = len2 > 0 ? clamp(-(a[0] * dx + a[1] * dy) / len2,
                               0, 1) : 0;
      var d = Math.hypot(a[0] + t * dx, a[1] + t * dy);
      if (d < best) best = d;
    }
    return inside ? 0 : best;
  }
  function sanitizeRoadAhead(ra, bevRangeM) {
    if (!ra || typeof ra !== "object" || Array.isArray(ra))
      return degradedRoadAhead();
    /* 段數封頂先於一切逐段工作：>128 整層降級（不截斷
       前段冒充完整地圖），5 萬重複段不再凍結 JS 雙重
       validate。原生合法段數遠低於此（顯示封頂 24）。 */
    if (Array.isArray(ra.segments) && ra.segments.length > 128)
      return degradedRoadAhead();
    /* 型別：status 白名單嚴格（未知 status 整層降級）、
       statusText 必為字串（原生 trunc 100；缺欄/型別錯/
       超長不當空文案吞掉）、數值欄帶了須合原生 clamp
       範圍。display-only 枚舉（distanceKind/
       sideDirection/waitingReason/widthSource/
       authorizationIssue）未知值不整層陪葬，下方逐欄
       降級（Q2 共識第9項）：新殼新增枚舉值時舊介面
       只丟該顯示欄，段/膠囊/引導照常。 */
    if (ROAD_STATUSES.indexOf(ra.status) < 0 ||
        !isStr(ra.statusText) || ra.statusText.length > 100 ||
        (ra.displayRangeM !== 6 && ra.displayRangeM !== 10) ||
        ("nearestRoadM" in ra && ra.nearestRoadM != null &&
         (!isNum(ra.nearestRoadM) || ra.nearestRoadM < 0 ||
          ra.nearestRoadM > 30)) ||
        ("accuracyM" in ra && ra.accuracyM != null &&
         (!isNum(ra.accuracyM) || ra.accuracyM < 0 ||
          ra.accuracyM > 100)) ||
        ("displayNearestM" in ra &&
         ra.displayNearestM != null &&
         (!isNum(ra.displayNearestM) ||
          ra.displayNearestM < 0 || ra.displayNearestM > 30)) ||
        ("uncertaintyM" in ra && ra.uncertaintyM != null &&
         (!isNum(ra.uncertaintyM) || ra.uncertaintyM < 0 ||
          ra.uncertaintyM > 1000)) ||
        ("sideShallow" in ra && ra.sideShallow != null &&
         !isBool(ra.sideShallow)) ||
        ("onRoad" in ra && !isBool(ra.onRoad)) ||
        ("sideRoad" in ra && !isBool(ra.sideRoad)) ||
        ("nearestWidthM" in ra && ra.nearestWidthM != null &&
         (!isNum(ra.nearestWidthM) || ra.nearestWidthM < 0 ||
          ra.nearestWidthM > 60)) ||
        ("retryInS" in ra && ra.retryInS != null &&
         (!isNum(ra.retryInS) ||
          Math.floor(ra.retryInS) !== ra.retryInS ||
          ra.retryInS < 0 || ra.retryInS > 300)) ||
        !Array.isArray(ra.segments))
      return degradedRoadAhead();
    /* display-only 未知枚舉逐欄降級（冪等）：
       distanceKind 未知→"unknown"＋display 清空（不可
       清 null：null 是舊殼缺欄語意，膠囊補句會再印
       單點）；sideDirection 未知→null 連 shallow；
       waitingReason/authorizationIssue 未知→null，
       空文案時補中性句不讓膠囊無聲消失；
       widthSource 未知→null 連寬度數值（無來源的
       寬度不可宣稱）。 */
    if (ra.distanceKind != null &&
        ROAD_DISTANCE_KINDS.indexOf(ra.distanceKind) < 0) {
      /* off 全欄清空語意：未知 kind 直接清 null，
         不以 "unknown" 殘留顯示宣稱觸發整層降級。 */
      ra.distanceKind = ra.status === "off" ? null : "unknown";
      ra.displayNearestM = null;
    }
    if (ra.sideDirection != null &&
        ROAD_SIDE_DIRECTIONS.indexOf(ra.sideDirection) < 0) {
      ra.sideDirection = null;
      ra.sideShallow = null;
    }
    if (ra.sideDirection == null) ra.sideShallow = null;
    if (ra.waitingReason != null &&
        ROAD_WAITING_REASONS.indexOf(ra.waitingReason) < 0) {
      ra.waitingReason = null;
      if (ra.status === "waiting" && !ra.statusText)
        ra.statusText = "前方車路：等待定位或地圖查詢，" +
          "雷達顯示維持 6 公尺，未提示不代表無路口";
    }
    if (ra.authorizationIssue != null &&
        ROAD_AUTHORIZATION_ISSUES
          .indexOf(ra.authorizationIssue) < 0) {
      ra.authorizationIssue = null;
      if (ra.status === "error" && !ra.statusText)
        ra.statusText = "前方車路：定位或地圖查詢失敗，" +
          "雷達顯示維持 6 公尺，未提示不代表無路口";
    }
    if (ra.widthSource != null &&
        ROAD_WIDTH_SOURCES.indexOf(ra.widthSource) < 0) {
      ra.widthSource = null;
      ra.nearestWidthM = null;
    }
    /* 退化段先逐段隔離（第20項），語意檢查以存活段為準：
       畸形段被丟後其餘欄位一致者不整層陪葬。 */
    var segments = sanitizeRoadSegments(ra.segments);
    var hasSeg = segments.length > 0;
    var nearest = ra.nearestRoadM != null ?
      ra.nearestRoadM : null;
    var extended = ra.displayRangeM === 10;
    /* 空文案只放行膠囊能合成完整句者（waiting 原因、
       入路距離，見 roadStatusLabel）；否則降級狀態
       無文案無聲消失，與型別錯同罪。off 空文案為
       原生預設 DTO，膠囊本就不顯示，放行。 */
    var textOk = ra.statusText.length > 0 ||
      ra.status === "off" || ra.status === "noRoad" ||
      (ra.status === "waiting" && ra.waitingReason != null) ||
      (ra.status === "error" &&
       ra.authorizationIssue != null) ||
      (nearest != null && nearest >= 1.5 && nearest <= 10 &&
       ra.onRoad !== true);
    /* 語意一致性（原生產出組合，見 RoadAhead recompute/
       emit 與 WebBridge 新鮮度全閘）：
       - 段/入路距離只在精確有路（ok/onRoad），段另須
         已延伸 10m；延伸只在精確狀態（ok/onRoad/
         sideRoad/noRoad，含消失 hold），降級/過期
         狀態（waiting/poorGPS/headingUnknown/error/
         off）一律 6m 無段無距離。
       - onRoad 旗標只配 onRoad/poorGPS（不精確但在
         路上），sideRoad 旗標只配 sideRoad/ok（側緣
         附註）/poorGPS；status 為 onRoad/sideRoad 時
         旗標明示 false 即矛盾（缺欄舊殼未判定放行）。
       - waitingReason/retryInS 只配 waiting；路寬
         歸屬只配有路（ok/onRoad/poorGPS），且寬度
         數值須有來源（area 可只有來源無寬度）。
       - off 全欄清空（新鮮度閘同進同出），殘留任一
         宣稱欄位即半套過期組。
       - bev.rangeM 與 displayRangeM 同源，漂移即
         新鮮度欄位不一致（一段畫 10m 一段宣稱 6m）。 */
    var consistent = textOk &&
      (!hasSeg || ((ra.status === "ok" ||
         ra.status === "onRoad") && extended)) &&
      (nearest == null || ra.status === "ok" ||
        ra.status === "onRoad") &&
      (!extended || ["ok", "onRoad", "sideRoad", "noRoad"]
        .indexOf(ra.status) >= 0) &&
      (ra.onRoad !== true || ra.status === "onRoad" ||
        ra.status === "poorGPS") &&
      (ra.status !== "onRoad" || ra.onRoad !== false) &&
      (ra.sideRoad !== true || ra.status === "sideRoad" ||
        ra.status === "ok" || ra.status === "poorGPS") &&
      (ra.status !== "sideRoad" || ra.sideRoad !== false) &&
      (ra.waitingReason == null || ra.status === "waiting") &&
      (ra.retryInS == null || ra.status === "waiting") &&
      /* 授權問題只配 error（引導文案）或 waiting
         （降載文案優先時仍帶引導欄位）；其餘狀態
         帶授權問題即半套不一致。 */
      (ra.authorizationIssue == null ||
       ra.status === "error" || ra.status === "waiting") &&
      (ra.widthSource == null || ra.status === "ok" ||
        ra.status === "onRoad" || ra.status === "poorGPS") &&
      (ra.nearestWidthM == null || ra.widthSource != null) &&
      (ra.status !== "off" || (!extended && !hasSeg &&
        nearest == null && ra.onRoad !== true &&
        ra.sideRoad !== true && ra.accuracyM == null &&
        ra.displayNearestM == null &&
        ra.uncertaintyM == null && ra.distanceKind == null &&
        ra.sideDirection == null && ra.sideShallow == null &&
        ra.widthSource == null &&
        ra.nearestWidthM == null &&
        ra.waitingReason == null && ra.retryInS == null &&
        ra.authorizationIssue == null)) &&
      (bevRangeM == null || bevRangeM === ra.displayRangeM);
    if (!consistent) return degradedRoadAhead();
    /* 精確狀態配大誤差/過遠入路＝假精確，整層降級：
       accuracy 遲滯帶到 6.5、DTO 整數化到 7 合法，故
       門檻 >7（不可用 5/6.5 卡合法包）；roadExit 上限
       11.5 整數化 12 合法，ok/onRoad nearest >12 才降級。
       舊殼缺 accuracyM（null）不誤降級。 */
    var precise = ["ok", "onRoad", "sideRoad", "noRoad"]
      .indexOf(ra.status) >= 0;
    if (precise && ra.accuracyM != null && ra.accuracyM > 7)
      return degradedRoadAhead();
    if ((ra.status === "ok" || ra.status === "onRoad") &&
        nearest != null && nearest > 12)
      return degradedRoadAhead();
    /* status×kind 矩陣（Q2 共識第1項）：矩陣不合只清
       顯示欄（kind→"unknown"、displayNearestM→null、
       side 不合清 null），保留段/膠囊/waitingReason/
       retryInS/authorizationIssue 引導，不整層降級。
       舊殼全缺欄（kind/display/side 皆 null）合法；
       WebBridge 降級產物（integer→interval、display
       清空 kind→unknown、onRoad/sideOnly display
       null）皆在矩陣內。矩陣（kind 非 null 時）：
       waiting/error/headingUnknown/noRoad 只 unknown
       且 display null；poorGPS interval/unknown/
       onRoad/sideOnly（onRoad/sideOnly display null）；
       sideRoad 只 sideOnly＋sideDirection、display
       null；onRoad 只 onRoad/footEdge/unknown 且
       display null、side 清空；ok integer/interval/
       unknown/footEdge。降級後 kind="unknown" 第二次
       validate 仍同值，冪等。 */
    var kindAllowed = {
      waiting: ["unknown"], error: ["unknown"],
      headingUnknown: ["unknown"], noRoad: ["unknown"],
      poorGPS: ["interval", "unknown", "onRoad", "sideOnly"],
      sideRoad: ["sideOnly", "unknown"],
      onRoad: ["onRoad", "footEdge", "unknown"],
      ok: ["integer", "interval", "unknown", "footEdge"]
    }[ra.status];
    if (ra.distanceKind != null && kindAllowed &&
        kindAllowed.indexOf(ra.distanceKind) < 0) {
      ra.distanceKind = "unknown";
      ra.displayNearestM = null;
    }
    if (["waiting", "error", "headingUnknown", "noRoad",
         "sideRoad", "onRoad"].indexOf(ra.status) >= 0 ||
        ra.distanceKind === "onRoad" ||
        ra.distanceKind === "sideOnly")
      ra.displayNearestM = null;
    if (["waiting", "error", "headingUnknown", "noRoad",
         "onRoad"].indexOf(ra.status) >= 0) {
      ra.sideDirection = null;
      ra.sideShallow = null;
    }
    /* integer 精度交叉（Q2 共識第3項）：uncertainty
       缺失或 >1.5、或 uncertainty 與 accuracy 皆有值
       且 uncertainty < accuracy−0.1（不確定度不可能
       小於定位誤差本身，半套/竄改）→ 降 interval
       （uncertainty≤6，原生區間上限）或 unknown，
       單點文案下方黑名單改寫；不整層降級。不收緊
       precise accuracy>7、nearest>12 門檻（遲滯帶/
       舊殼整數化合法，見上）。 */
    if (ra.distanceKind === "integer" &&
        (!(ra.uncertaintyM != null &&
           ra.uncertaintyM <= 1.5) ||
         (ra.accuracyM != null &&
          ra.uncertaintyM < ra.accuracyM - 0.1))) {
      ra.distanceKind = (ra.uncertaintyM != null &&
          ra.uncertaintyM <= 6) ? "interval" : "unknown";
      if (ra.distanceKind === "unknown")
        ra.displayNearestM = null;
    }
    /* display 與 raw 差 >1.5 清顯示欄（不整層陪葬）。 */
    if (ra.displayNearestM != null && nearest != null &&
        Math.abs(ra.displayNearestM - nearest) > 1.5) {
      ra.displayNearestM = null;
      if (ra.distanceKind === "integer" ||
          ra.distanceKind === "interval")
        ra.distanceKind = "unknown";
    }
    /* 單點文案黑名單（Q2 共識第2項）：（前方入路|
       入路|最近邊）約N公尺，在 kind 明示非 integer
       或 status 非 ok（降級集）時命中，只換距離子句
       為無法定距語意，保留降級標籤與「·地圖不完整」
       等後綴。不做 statusText 模板白名單（會誤殺
       合法組合與版本差）。排除形狀天然不命中：
       區間「約 lo–hi 公尺」數字後不是公尺、「可能
       在腳邊至 hi 公尺」無約N、onRoad「定位誤差約
       N公尺」前綴不在黑名單。舊殼 kind 缺欄＋ok＋
       單點文案合法不改。改寫後無單點形狀，冪等。 */
    if ((ra.distanceKind != null &&
         ra.distanceKind !== "integer") ||
        ra.status !== "ok") {
      ra.statusText = ra.statusText.replace(
        /(?:前方入路|入路|最近邊)約\s*\d+(?:\.\d+)?\s*公尺(?:區間)?/g,
        "前方入路距離無法定距");
      /* waiting/error/headingUnknown/noRoad 連區間
         距離宣稱都不成立（矩陣只 unknown）：區間子句
         一併改無法定距；poorGPS/ok 的合法區間保留。 */
      if (["waiting", "error", "headingUnknown", "noRoad"]
            .indexOf(ra.status) >= 0)
        ra.statusText = ra.statusText.replace(
          /(?:前方入路|入路|最近邊)(?:約\s*\d+(?:\.\d+)?\s*[–—~-]\s*\d+(?:\.\d+)?\s*公尺|可能在腳邊至\s*\d+(?:\.\d+)?\s*公尺)/g,
          "前方入路距離無法定距");
    }
    /* 文案語意：只換文案、不整層陪葬（段/距離幾何另驗）。
       合成句皆保守降級語意且冪等（雙重 validate 第二次
       原樣放行），保留「·地圖不完整」後綴不誤殺。 */
    var suffix = roadIncompleteSuffix(ra.statusText);
    if (ra.status === "noRoad" &&
        ra.statusText.indexOf("未提示不代表無路口") < 0 &&
        ra.statusText.indexOf("不代表無路口") < 0 &&
        ra.statusText.indexOf("未提示不代表") < 0) {
      ra.statusText = "前方車路：前方未提示車路，" +
        "未提示不代表無路口" + suffix;
    } else {
      var textDist = roadTextDistanceM(ra.statusText);
      var distRef = ra.displayNearestM != null ?
        ra.displayNearestM : nearest;
      if (textDist != null && distRef != null &&
          ra.distanceKind !== "interval" &&
          ra.distanceKind !== "unknown" &&
          Math.abs(textDist - distRef) > 1.5) {
        /* 文案與 DTO 距離矛盾：換降級句並清 nearest，
           不讓膠囊/播報再補出任一邊的精確距離。 */
        ra.statusText = "前方車路：距離資料不一致，" +
          "無法定距，未提示不代表無路口" + suffix;
        ra.nearestRoadM = null;
        ra.displayNearestM = null;
        nearest = null;
      }
    }
    /* 幾何粗驗：段集與宣稱入路距離粗不一致只丟 segments
       保留膠囊（不整層陪葬、不強制 onRoad、不要求 ok
       必有段）。段全遠於 nearest+容差（路寬半寬+1.5，
       下限 3）＝段不是宣稱的那條路；nearest≥1.5 卻有
       段含原點＝腳邊已有路面與入路距離矛盾。 */
    if (segments.length && nearest != null) {
      var dSegMin = Infinity, segAtOrigin = false;
      segments.forEach(function (poly) {
        var d = roadSegmentMinDistM(poly);
        if (d < dSegMin) dSegMin = d;
        if (d === 0) segAtOrigin = true;
      });
      var geoTol = Math.max(3,
        (ra.nearestWidthM != null ? ra.nearestWidthM / 2 : 0) +
        1.5);
      if (dSegMin > nearest + geoTol ||
          (nearest >= 1.5 && segAtOrigin))
        segments = [];
    }
    /* attribution 欄位驗證（第32項後半）：帶了須為
       ≤64 字且含 OpenStreetMap 的字串，畸形只刪欄
       （圖例退回固定歸屬文案），不整層陪葬、也不讓
       任意字串上畫面冒充歸屬。 */
    if ("attribution" in ra &&
        !(isStr(ra.attribution) &&
          ra.attribution.length <= 64 &&
          ra.attribution.indexOf("OpenStreetMap") >= 0))
      delete ra.attribution;
    ra.segments = segments;
    return ra;
  }
  /* 顯示多邊形真裁剪（Sutherland–Hodgman）：路面多邊形
     [lat,fwd] 裁到 2D/PiP 顯示範圍 lat ±3.8、fwd
     [-0.5, rangeM]。禁止逐點 clamp lat：長斜段界外遠角
     （lat ±10、fwd 近 -0.5）被拉到 ±3.8 同 fwd，畫成
     貼腳邊大三角形；裁剪只留範圍內真交集，界邊交點
     由原邊內插。與 PiPController 同範圍同算法，勿單邊改。
     任一點畸形整段回 []（不跳點連弦造假形狀）；結果
     <3 點呼叫端不畫。 */
  function clipRoadPoly(poly, rangeM) {
    if (!Array.isArray(poly) || poly.length < 3) return [];
    var pts = [];
    for (var i = 0; i < poly.length; i++) {
      var q = poly[i];
      if (!Array.isArray(q) || !isNum(q[0]) || !isNum(q[1]))
        return [];
      pts.push([q[0], q[1]]);
    }
    /* axis 0=lat、1=fwd；keepLE 保留 ≤bound，否則 ≥bound */
    function clipAxis(list, axis, keepLE, bound) {
      var out = [];
      for (var j = 0; j < list.length; j++) {
        var cur = list[j], prev = list[(j + list.length - 1) % list.length];
        var curIn = keepLE ? cur[axis] <= bound : cur[axis] >= bound;
        var prevIn = keepLE ? prev[axis] <= bound : prev[axis] >= bound;
        if (curIn !== prevIn) {
          var t = (bound - prev[axis]) / (cur[axis] - prev[axis]);
          var crossPt = [prev[0] + t * (cur[0] - prev[0]),
                         prev[1] + t * (cur[1] - prev[1])];
          crossPt[axis] = bound;  // snap：內插浮點差不越界
          out.push(crossPt);
        }
        if (curIn) out.push(cur);
      }
      return out;
    }
    pts = clipAxis(pts, 0, false, -3.8);
    pts = clipAxis(pts, 0, true, 3.8);
    pts = clipAxis(pts, 1, false, -0.5);
    pts = clipAxis(pts, 1, true, rangeM);
    /* 頂點恰在界上時交點與頂點重複，去重（含首尾） */
    var dedup = [];
    pts.forEach(function (pt) {
      var last = dedup[dedup.length - 1];
      if (!last || Math.abs(pt[0] - last[0]) > 1e-9 ||
          Math.abs(pt[1] - last[1]) > 1e-9) dedup.push(pt);
    });
    if (dedup.length > 1) {
      var first = dedup[0], tail = dedup[dedup.length - 1];
      if (Math.abs(first[0] - tail[0]) <= 1e-9 &&
          Math.abs(first[1] - tail[1]) <= 1e-9) dedup.pop();
    }
    return dedup;
  }
  /* 車路狀態膠囊（3D overlay / 2D 備援共用，同一位置同一文案）：
     左上堆疊為角度膠囊 y 8–38、步速 DOM 膠囊 top:42 高約
     26.5（底約 68.5，style.css .speed-chip），車路膠囊須
     下移到 y=72 才不被步速膠囊蓋住；改步速位置須同步此值。
     文案：statusText 為主，降級原因標籤在最前（截斷
     先砍尾端也不丟降級標示）；前方入路距離只在
     nearestRoadM 為 1.5–10m 且文案未含距離/腳邊/
     無法定距/已在車道時補上（原生精確狀態的
     statusText 已含距離，不重複；nearest<1.5 不補
     「前方入路約 1 公尺」與腳邊文案矛盾；無法定距時
     不補精確距離自相矛盾；>10m 不報）。statusText
     缺失但有入路距離時合成完整句，不沉默。 */
  var ROAD_CAPSULE_Y = 72;
  /* 補句距離平滑（第21-32項，fallback 專用）：candidate
     改記方向＋截止時刻，不記單一值——同方向續移（漂移
     5→4→3…）不重置計時、到期採最新值，不再落後近 2m；
     接近方向截止 250ms、遠離 500ms（接近語意不延遲、
     遠離防閃）；差 ≥2 立即換；4↔5 抖動回 shown 即清
     candidate，不閃爍。nearest 消失/onRoad 即重置。 */
  var roadNearShown = null, roadNearCandidateDir = 0,
      roadNearCandidateDeadline = 0;
  function smoothedRoadNearTextM(nearest, nowMs) {
    if (nowMs == null) nowMs = monoNow();
    if (roadNearShown === null ||
        Math.abs(nearest - roadNearShown) >= 2) {
      roadNearShown = nearest;
      roadNearCandidateDir = 0;
      return roadNearShown;
    }
    if (nearest === roadNearShown) {
      roadNearCandidateDir = 0;
      return roadNearShown;
    }
    var dir = nearest < roadNearShown ? -1 : 1;
    if (roadNearCandidateDir !== dir) {
      roadNearCandidateDir = dir;
      roadNearCandidateDeadline = nowMs + (dir < 0 ? 250 : 500);
      return roadNearShown;
    }
    if (nowMs >= roadNearCandidateDeadline) {
      roadNearShown = nearest;
      roadNearCandidateDir = 0;
    }
    return roadNearShown;
  }
  function roadStatusLabel(ra) {
    var text = (ra && typeof ra.statusText === "string") ?
      ra.statusText : "";
    var nearestRaw = (ra && isNum(ra.displayNearestM)) ?
      ra.displayNearestM :
      (ra && isNum(ra.nearestRoadM) ? ra.nearestRoadM : null);
    var nearest = (nearestRaw != null && nearestRaw >= 0 &&
        nearestRaw <= 10 &&
        (!ra.distanceKind || ra.distanceKind === "integer")) ?
      nearestRaw : null;
    /* nearest<1.5 已由原生文案區分（已在車道上/路緣
       貼腳/可能在腳邊），不補「前方入路約 1 公尺」把
       狀態重新混同或與腳邊文案矛盾；無法定距同理
       不補精確距離。 */
    /* nearest 是中心線入路距離：補句說「前方入路」，
       不說「最近邊」；文案已含入路/最近邊（舊殼）/
       側邊弱提示時不重複補距離，側邊不假報距離。 */
    /* 補句只准 status==="ok"（Q2 共識第1項）：降級
       狀態即使殘留 nearest/display 也不補單點距離。 */
    if (nearest != null && nearest >= 1.5 &&
        ra.status === "ok" &&
        ra.onRoad !== true && text.indexOf("入路") < 0 &&
        text.indexOf("最近邊") < 0 &&
        text.indexOf("側") < 0 &&
        text.indexOf("腳邊") < 0 &&
        text.indexOf("無法定距") < 0 &&
        text.indexOf("已在車道") < 0) {
      var nearText = "前方入路約 " +
        Math.round(smoothedRoadNearTextM(nearest)) + " 公尺";
      text = text ? text + " · " + nearText :
        nearText + "，請留意";
    } else if (nearest == null || nearest < 1.5 ||
               (ra && ra.onRoad === true)) {
      roadNearShown = null;
      roadNearCandidateDir = 0;
    }
    /* waiting 原因分流（DTO waitingReason/retryInS）：
       原生文案已含原因與秒數，不重複；文案缺失/舊殼
       只帶原因時依原因合成，不沉默也不假裝查詢中。 */
    if (ra.status === "waiting" && ra.waitingReason) {
      if (!text) {
        text = { locating: "前方車路：定位中…",
                 querying: "前方車路：地圖查詢中，雷達顯示維持 6 公尺",
                 backoff: "前方車路：地圖查詢退避中，雷達顯示維持 6 公尺",
                 poorAccuracy:
                   "前方車路：定位精度不足，暫不查詢，雷達顯示維持 6 公尺",
                 loadShed:
                   "前方車路：裝置降載，道路層已暫停，雷達顯示維持 6 公尺"
               }[ra.waitingReason] || "";
      }
    }
    /* 授權引導（第21-32項）：有 authorizationIssue 時
       即使 waiting 文案非空也要附加引導（舊法只在文案
       空時合成，降載文案優先時引導被吞）；放在 retry/
       降載尾註與「·地圖不完整」之前，已含系統設定/
       授權不重複，冪等（label 重複呼叫不疊加）。 */
    if (ra.authorizationIssue) {
      var guidance = {
        denied: "請至系統設定開啟定位授權",
        restricted: "請至系統設定檢查定位限制",
        reducedAccuracy: "請至系統設定開啟精確位置",
        notDetermined: "等待定位授權"
      }[ra.authorizationIssue] || "";
      if (!text) {
        text = {
          denied: "前方車路：定位未授權，道路層已縮回 " +
            "6 公尺，請至系統設定開啟定位授權",
          restricted: "前方車路：定位受系統限制，道路層已" +
            "縮回 6 公尺，請至系統設定檢查定位限制",
          reducedAccuracy: "前方車路：精確定位已關閉，道路層已" +
            "縮回 6 公尺，請至系統設定開啟精確位置",
          notDetermined: "前方車路：等待定位授權，道路層維持 " +
            "6 公尺"
        }[ra.authorizationIssue] || "";
      } else if (guidance &&
                 text.indexOf("系統設定") < 0 &&
                 text.indexOf("授權") < 0) {
        var tailAt = text.indexOf("·地圖不完整");
        if (tailAt >= 0)
          text = text.slice(0, tailAt) + " · " + guidance +
            text.slice(tailAt);
        else
          text += " · " + guidance;
      }
    }
    /* retry 尾註最後附加（授權引導在其之前）。 */
    if (ra.status === "waiting" && isNum(ra.retryInS) &&
        ra.retryInS > 0 && text &&
        text.indexOf("秒後") < 0) {
      text += " · 約 " + Math.round(ra.retryInS) + " 秒後重試";
    }
    return text;
  }
  /* 降級判定（Q2 共識第6項）：結構化欄位＋原文判定，
     fitting 前算好，不看截斷後文案（截斷砍掉標籤
     不得洗白膠囊色）。status 非 ok、kind interval/
     unknown、uncertainty>1.5、accuracy>5、原文降級
     標籤任一成立即降級色；關鍵字保留為舊殼缺結構
     欄位時的 fallback。 */
  function roadStatusHasDegradedTag(text) {
    var t = typeof text === "string" ? text : "";
    return t.indexOf("誤差") >= 0 || t.indexOf("磁北") >= 0 ||
      t.indexOf("無法定距") >= 0 ||
      t.indexOf("未全覆蓋") >= 0;
  }
  function roadStatusDegraded(ra, text) {
    if (!ra) return false;
    if (ra.status !== "ok") return true;
    if (ra.distanceKind === "interval" ||
        ra.distanceKind === "unknown") return true;
    if (isNum(ra.uncertaintyM) && ra.uncertaintyM > 1.5)
      return true;
    if (isNum(ra.accuracyM) && ra.accuracyM > 5) return true;
    return roadStatusHasDegradedTag(
      typeof text === "string" ? text : ra.statusText);
  }
  /* 不精確/降級狀態主畫面可見：poorGPS/headingUnknown/
     waiting/error 時道路層縮回 6m（rangeM=6），膠囊不可
     被 rangeM>6 擋住，否則使用者無從得知提示已降級。
     precise 遲滯帶內 noRoad 文案帶降級標籤亦可見；
     off/noRoad（精確且無路、無標籤）不顯示避噪音。 */
  function roadStatusVisible(ra, rangeM) {
    if (!ra) return false;
    if (rangeM > 6) return true;
    return ra.status === "poorGPS" ||
      ra.status === "onRoad" || ra.onRoad === true ||
      ra.status === "sideRoad" || ra.sideRoad === true ||
      ra.status === "headingUnknown" ||
      ra.status === "waiting" || ra.status === "error" ||
      (ra.status === "noRoad" &&
       roadStatusHasDegradedTag(ra.statusText));
  }
  /* OSM 歸屬＋灰面圖例（第31項後半）：attribution 欄位
     原生一直有送、顯示處卻沒畫，只在設定說明出現——
     地圖資料畫在哪、歸屬就跟到哪（3D/2D 雷達右下角，
     PiP 同步）。欄位缺失/畸形（舊殼）退回固定文案，
     不讓任意字串上畫面。深灰面實際畫出才宣稱「深灰面=車路」（全版灰底 #C8CCCF 下避免與頁面灰混淆），
     只有膠囊（waiting/降級）時只顯示歸屬。 */
  var ROAD_ATTRIBUTION = "© OpenStreetMap contributors";
  function roadAttributionText(ra) {
    var t = ra && typeof ra.attribution === "string" ?
      ra.attribution.trim() : "";
    return (t.length <= 64 &&
      t.indexOf("OpenStreetMap") >= 0) ? t : ROAD_ATTRIBUTION;
  }
  /* 圖例實測 rect（標籤 reserve 用同一矩形）：低價值
     圖例，danger 標籤不被它推離障礙（reserve 帶低
     優先，見 placeLabelCenter），繪製序在障礙標籤
     之前讓位。兩行右欄（Q1 殘留）：第一行灰面/邊
     圖例、第二行 OSM 歸屬，整欄靠右下、左緣恆
     ≥ egoX+16（ego=w/2，不蓋 ego 與走廊中心），
     欄寬上限 maxW=w/2−28；寬不足以完整放下圖例行
     時只留 OSM 歸屬一行（歸屬不可截斷、不可省略，
     圖例可丟），字級只在 10→8 間微縮、不截字。 */
  function roadLegendRect(ctx, w, h, ra, roadDrawn) {
    var egoX = w / 2;
    var maxW = Math.max(0, w / 2 - 28);
    var attribution = roadAttributionText(ra);
    /* 圖例行縮至右欄 maxW 可容納的短版（深邊=近邊
       <3m、淡邊=遠邊 ≥6m，語意與 ROAD_EDGE_GRADES
       分級一致）；仍放不下（極窄）才整行丟棄。 */
    var legendLine = roadDrawn ?
      "深灰面=車路·深邊<3m·淡邊≥6m" : "";
    var size = 10;
    function fits(text, atSize) {
      ctx.font = atSize + "px 'PingFang TC',sans-serif";
      return measureTextWidth(ctx, text) + 10 <= maxW;
    }
    while (size > 8 &&
           ((legendLine && !fits(legendLine, size)) ||
            !fits(attribution, size)))
      size -= 0.5;
    var lines = [];
    if (legendLine && fits(legendLine, size))
      lines.push(legendLine);
    /* 歸屬恆留：即使 maxW 仍不足（極窄），整行完整
       畫出靠右，不截斷；此時欄寬以歸屬實測為準，
       左緣仍守 ego+16（右緣可貼邊）。 */
    lines.push(attribution);
    ctx.font = size + "px 'PingFang TC',sans-serif";
    var tw = 0;
    lines.forEach(function (line) {
      tw = Math.max(tw, measureTextWidth(ctx, line));
    });
    var rectW = tw + 10;
    var x = Math.max(egoX + 16, w - rectW - 4);
    var lineH = size + 4;
    var rectH = lines.length * lineH + 4;
    return { x: x, y: h - rectH - 4, w: rectW, h: rectH,
             lines: lines, size: size, lineH: lineH };
  }
  /* 頂部覆蓋圖例同守右欄約束（Q1 殘留）：兩行
     （可見/未覆蓋一行、藍帶狀態一行）、左緣
     ≥ egoX+16、欄寬 ≤ w/2−28；單行仍超寬時整行
     不畫（不截斷假裝完整，降級狀態另有 banner/
     sub 揭露），不蓋 ego/走廊中心。回傳 rect 供
     標籤 reserve（同矩形）。 */
  function drawTopLegend(ctx, w, y, lines) {
    var maxW = Math.max(0, w / 2 - 28);
    ctx.font = "11px 'PingFang TC',sans-serif";
    var kept = lines.filter(function (line) {
      return line &&
        measureTextWidth(ctx, line) + 12 <= maxW;
    });
    if (!kept.length) return null;
    var tw = 0;
    kept.forEach(function (line) {
      tw = Math.max(tw, measureTextWidth(ctx, line));
    });
    var lw = tw + 12, lh = kept.length * 15 + 5;
    var x = Math.max(w / 2 + 16, w - lw - 6);
    ctx.fillStyle = "rgba(200,203,208,.78)";
    ctx.fillRect(x, y, lw, lh);
    ctx.fillStyle = "rgba(60,70,80,.95)";
    ctx.textAlign = "left"; ctx.textBaseline = "middle";
    kept.forEach(function (line, i) {
      ctx.fillText(line, x + 6, y + 10 + i * 15);
    });
    return { x: x, y: y, w: lw, h: lh };
  }
  function drawRoadLegend(ctx, w, h, ra, roadDrawn, rect) {
    var r = rect || roadLegendRect(ctx, w, h, ra, roadDrawn);
    ctx.font = r.size + "px 'PingFang TC',sans-serif";
    ctx.fillStyle = "rgba(200,203,208,.82)";
    ctx.fillRect(r.x, r.y, r.w, r.h);
    ctx.fillStyle = "rgba(60,70,80,.95)";
    ctx.textAlign = "left"; ctx.textBaseline = "middle";
    r.lines.forEach(function (line, i) {
      ctx.fillText(line, r.x + 5,
        r.y + 2 + r.lineH * i + r.lineH / 2);
    });
    return r;
  }
  /* 路緣分級（第31項後半）：每邊以「邊上離自己最近點」
     距離分三級——近邊（≤3m）深色粗線、遠邊（>6m）淡色
     細線、中段介於之間；舊法 2D 整圈同色虛線、3D/PiP
     無邊，近/遠邊分不出入路口在哪。分級只用明暗/粗細，
     不借紅黃警告色（display-only 不污染警告語意）。
     裁剪界上的邊（lat ±3.8、fwd -0.5/rangeM）是顯示
     邊界不是真路緣，不畫——畫了會假稱路在界上結束。
     3D/2D/PiP 同門檻同色，勿單邊改。 */
  var ROAD_EDGE_GRADES = [
    { maxM: 3, hex: "#141B24", alpha: 0.95, widthM: 0.09,
      px: 3, dash: [] },
    { maxM: 6, hex: "#4A5058", alpha: 0.8, widthM: 0.06,
      px: 2, dash: [6, 4] },
    { maxM: Infinity, hex: "#8A939E", alpha: 0.55,
      widthM: 0.04, px: 1.5, dash: [4, 4] }
  ];
  function roadEdgesOf(clipped, rangeM) {
    /* 長邊依距原點 3m/6m 切分再逐子段定級（第21-32
       項）：舊法整邊以最近點定級，一條由腳邊伸到 10m
       的長邊整條深粗、遠端假稱近邊。先排除裁剪界邊，
       再解 |a+t·d|=3/6 的 t 切點；每邊子段封頂 8；
       接縫內縮 2mm 避免 alpha 疊加（2D butt cap、
       3D quad 共邊同理）。3D/2D 共用本函式同步。 */
    var out = [];
    if (!Array.isArray(clipped) || clipped.length < 3)
      return out;
    function onBound(a, b, axis, bound) {
      return Math.abs(a[axis] - bound) <= 1e-9 &&
        Math.abs(b[axis] - bound) <= 1e-9;
    }
    function gradeOf(a, b) {
      /* 切分後子段最近點定級（不改中點/最遠點）；
         邊界歸屬（Q2 共識第5項）：最近點恰等於切點
         歸較遠級——dMin>=3 不得 deep、>=6 必須 pale，
         [6,10] 段不看起來像 [3,6]。1e-6 epsilon 吸收
         內插浮點差，圖例「深<3m·淡≥6m」與此一致。 */
      var dx = b[0] - a[0], dy = b[1] - a[1];
      var len2 = dx * dx + dy * dy;
      var t = len2 > 0 ?
        clamp(-(a[0] * dx + a[1] * dy) / len2, 0, 1) : 0;
      var d = Math.hypot(a[0] + t * dx, a[1] + t * dy);
      return d < ROAD_EDGE_GRADES[0].maxM - 1e-6 ? 0 :
        d < ROAD_EDGE_GRADES[1].maxM - 1e-6 ? 1 : 2;
    }
    for (var i = 0; i < clipped.length; i++) {
      var a = clipped[i],
          b = clipped[(i + 1) % clipped.length];
      if (onBound(a, b, 0, -3.8) || onBound(a, b, 0, 3.8) ||
          onBound(a, b, 1, -0.5) ||
          onBound(a, b, 1, rangeM)) continue;
      var dx = b[0] - a[0], dy = b[1] - a[1];
      var len2 = dx * dx + dy * dy;
      if (!(len2 > 1e-12)) continue;
      var cuts = [0, 1];
      [3, 6].forEach(function (r) {
        var qa = len2;
        var qb = 2 * (a[0] * dx + a[1] * dy);
        var qc = a[0] * a[0] + a[1] * a[1] - r * r;
        var disc = qb * qb - 4 * qa * qc;
        if (disc < 0) return;
        var sq = Math.sqrt(disc);
        [(-qb - sq) / (2 * qa), (-qb + sq) / (2 * qa)]
          .forEach(function (t) {
            if (t > 1e-9 && t < 1 - 1e-9) cuts.push(t);
          });
      });
      cuts.sort(function (x, y) { return x - y; });
      var uniq = cuts.filter(function (t, k) {
        return k === 0 || t - cuts[k - 1] > 1e-9;
      }).slice(0, 9);  // 子段封頂 8
      if (uniq[uniq.length - 1] !== 1) uniq.push(1);
      var edgeLen = Math.sqrt(len2);
      for (var k2 = 0; k2 + 1 < uniq.length; k2++) {
        var t0 = uniq[k2], t1 = uniq[k2 + 1];
        var inset = Math.min(0.002 / edgeLen, (t1 - t0) * 0.01);
        var s0 = t0 + (t0 > 0 ? inset : 0);
        var s1 = t1 - (t1 < 1 ? inset : 0);
        var pa = [a[0] + dx * s0, a[1] + dy * s0];
        var pb = [a[0] + dx * s1, a[1] + dy * s1];
        out.push({ a: pa, b: pb, grade: gradeOf(pa, pb) });
      }
    }
    return out;
  }
  /* 步速 DOM 膠囊實測 rect（快取）：每幀讀 offset* 會
     layout thrash；以文案+畫布寬高+dt 為鍵快取，文案/
     尺寸/字級變了才重測，resize/DT 變化清表。座標與
     canvas 同一 overlay 座標系（offsetParent 為 bevWrap，
     canvas 亦在其內左上對齊）。量不到回 null。 */
  function domChipRect(id, w) {
    var chip = $(id);
    if (!chip) return null;
    var key = id + "|" + chip.textContent + "|" + w +
      "|" + dtScale();
    if (domRectCache[key]) return domRectCache[key];
    if (!(chip.offsetHeight > 0)) return null;
    var r = { x: chip.offsetLeft, y: chip.offsetTop,
              w: chip.offsetWidth, h: chip.offsetHeight };
    if (Object.keys(domRectCache).length >= 64)
      domRectCache = Object.create(null);
    domRectCache[key] = r;
    return r;
  }
  function speedChipRect(w, h) {
    return domChipRect("speedChip", w);
  }
  function modelFpsChipRect(w, h) {
    return domChipRect("modelFpsChip", w);
  }
  /* DOM 傾角膠囊實測 rect（Q2 共識第11項）：傾角只
     畫 DOM 版（tiltOverlay），canvas 不再雙繪角度
     膠囊；標籤避讓登記 DOM 實測 rect，比照步速。
     未偵測時 overlay 隱藏（offsetHeight=0）回 null，
     idle 不顯示角度（兩路徑一致，見 renderBody）。 */
  function tiltChipRect(w, h) {
    return domChipRect("tiltOverlay", w);
  }
  /* DT 膠囊文案 fitting（第21-32項）：優先保留降級標籤
     ＋狀態＋距離/授權引導，先砍 retry/寬度來源/歸屬段；
     放不下一行改兩行 wrap（不單靠縮字，字級維持
     12*dt），仍放不下截斷保頭尾（頭=降級/狀態、尾=
     距離/引導）。rect.h 隨行數長高，reserve/pill 避讓
     用同一 rect 同步。 */
  function fitRoadCapsuleText(ctx, w, ra, dt) {
    var text = roadStatusLabel(ra);
    if (!text) return null;
    /* 降級色 fitting 前以結構化＋原文算好（第6項），
       截斷後文案不參與判定。 */
    var degraded = roadStatusDegraded(ra, text);
    ctx.font = "700 " + (12 * dt) + "px 'PingFang TC',sans-serif";
    var maxTextW = Math.max(40, w - 16 - 16 * dt);
    /* fitting 不得截掉降級關鍵詞（第6項）：含關鍵詞
       的段永遠保留，截斷時關鍵詞字元受保護，必要
       時允許 3 行。 */
    var DEGRADE_KEYWORDS = ["暫停", "縮回", "維持",
      "降級", "退避", "定位中", "查詢中", "未全覆蓋"];
    function segLow(seg) {
      return seg.indexOf("秒後重試") >= 0 ||
        seg.indexOf("寬度來源") >= 0 ||
        seg.indexOf("路寬來源") >= 0 ||
        seg.indexOf("依寬度") >= 0 ||
        seg.indexOf("OpenStreetMap") >= 0 ||
        seg.indexOf("©") >= 0;
    }
    function segKeep(seg) {
      return /誤差|無法定距|磁北|入路|公尺|系統設定|授權|未提示不代表|地圖不完整|暫停|縮回|維持|降級|退避|定位中|查詢中|未全覆蓋/
        .test(seg);
    }
    if (measureTextWidth(ctx, text) > maxTextW) {
      var segs = text.split(/\s*·\s*/);
      var kept = segs.filter(function (seg) {
        return !segLow(seg) || segKeep(seg);
      });
      if (kept.length && kept.length < segs.length)
        text = kept.join(" · ");
    }
    if (measureTextWidth(ctx, text) > maxTextW) {
      var segs2 = text.split(/\s*·\s*/);
      var prio = segs2.filter(function (seg, idx) {
        return idx === 0 || segKeep(seg);
      });
      if (prio.length && prio.length < segs2.length)
        text = prio.join(" · ");
    }
    function truncateMiddle(t, maxW) {
      if (measureTextWidth(ctx, t) <= maxW) return t;
      /* 降級關鍵詞保護：逐字移除離關鍵詞最遠的非
         關鍵詞字元（以 … 標記），關鍵詞本身永不截
         掉；無關鍵詞走下方保頭尾。 */
      var spans = [];
      DEGRADE_KEYWORDS.forEach(function (kw) {
        var at = t.indexOf(kw);
        while (at >= 0) {
          spans.push([at, at + kw.length]);
          at = t.indexOf(kw, at + kw.length);
        }
      });
      if (spans.length) {
        var chars = t.split("");
        var keep = chars.map(function (_, idx) {
          return spans.some(function (sp) {
            return idx >= sp[0] && idx < sp[1];
          });
        });
        var guard = chars.length * 2;
        while (measureTextWidth(ctx, chars.join("")) > maxW &&
               guard-- > 0) {
          var worst = -1, worstDist = -1;
          for (var ci = 0; ci < chars.length; ci++) {
            if (keep[ci] || chars[ci] === "…") continue;
            var dMin = Infinity;
            spans.forEach(function (sp) {
              dMin = Math.min(dMin,
                Math.abs(ci - sp[0]), Math.abs(ci - sp[1]));
            });
            if (dMin > worstDist) {
              worstDist = dMin; worst = ci;
            }
          }
          if (worst < 0) break;
          if (chars[worst - 1] === "…" ||
              chars[worst + 1] === "…")
            chars.splice(worst, 1), keep.splice(worst, 1);
          else chars[worst] = "…";
          /* spans 座標隨 splice 漂移：重算保護旗標以
             關鍵詞原文位置為準（… 不在關鍵詞內）。 */
          var joined = chars.join("");
          keep = chars.map(function () { return false; });
          DEGRADE_KEYWORDS.forEach(function (kw) {
            var at2 = joined.indexOf(kw);
            while (at2 >= 0) {
              for (var ki = at2; ki < at2 + kw.length; ki++)
                keep[ki] = true;
              at2 = joined.indexOf(kw, at2 + kw.length);
            }
          });
          spans = [];
          DEGRADE_KEYWORDS.forEach(function (kw) {
            var at3 = joined.indexOf(kw);
            while (at3 >= 0) {
              spans.push([at3, at3 + kw.length]);
              at3 = joined.indexOf(kw, at3 + kw.length);
            }
          });
          if (!spans.length) break;
        }
        return chars.join("");
      }
      /* 尾段是保留段（授權/距離）時整段保留，只截前段，
         不把「系統設定」截成「…統設定」。 */
      var sepAt = t.lastIndexOf(" · ");
      if (sepAt > 0) {
        var tailSeg = t.slice(sepAt + 3);
        if (segKeep(tailSeg) &&
            measureTextWidth(ctx, tailSeg) + 24 < maxW) {
          return truncateMiddle(t.slice(0, sepAt),
            maxW - measureTextWidth(ctx, " · " + tailSeg)) +
            " · " + tailSeg;
        }
      }
      var lo = 0, hi = t.length;
      while (lo < hi) {
        var mid = Math.ceil((lo + hi) / 2);
        var head = Math.ceil(mid * 0.55), tail = mid - head;
        var cand = t.slice(0, head) + "…" +
          (tail > 0 ? t.slice(t.length - tail) : "");
        if (measureTextWidth(ctx, cand) <= maxW) lo = mid;
        else hi = mid - 1;
      }
      var h2 = Math.ceil(lo * 0.55), t2 = lo - h2;
      return t.slice(0, h2) + "…" +
        (t2 > 0 ? t.slice(t.length - t2) : "");
    }
    function wrapBest(t, maxLines) {
      /* 依 ·/，斷點找最平衡切分（maxLines 2 或 3）；
         找不到斷點才逐字均分。score=最寬行寬。 */
      var best = null;
      function consider(lines) {
        if (lines.some(function (l) { return !l; })) return;
        var score = Math.max.apply(null, lines.map(
          function (l) { return measureTextWidth(ctx, l); }));
        if (!best || score < best.score)
          best = { score: score, lines: lines };
      }
      function clean(s) {
        return s.replace(/^[·，、\s]+/, "")
          .replace(/[·，、\s]+$/, "");
      }
      if (maxLines === 2) {
        for (var i = 4; i < t.length - 3; i++) {
          if ("·，、 ".indexOf(t[i]) < 0) continue;
          consider([clean(t.slice(0, i)),
                    clean(t.slice(i + 1))]);
        }
      } else {
        for (var a = 4; a < t.length - 7; a++) {
          if ("·，、 ".indexOf(t[a]) < 0) continue;
          for (var b = a + 4; b < t.length - 3; b++) {
            if ("·，、 ".indexOf(t[b]) < 0) continue;
            consider([clean(t.slice(0, a)),
                      clean(t.slice(a + 1, b)),
                      clean(t.slice(b + 1))]);
          }
        }
      }
      if (!best) {
        var per = Math.ceil(t.length / maxLines), ls = [];
        for (var k = 0; k < maxLines; k++)
          ls.push(t.slice(k * per, (k + 1) * per));
        consider(ls.filter(function (l) { return l; }));
      }
      return best;
    }
    var lines;
    if (measureTextWidth(ctx, text) <= maxTextW) {
      lines = [text];
    } else {
      var best2 = wrapBest(text, 2);
      var chosen = best2;
      /* 兩行仍須截斷且文案含降級關鍵詞：允許 3 行
         （第6項），3 行放得下或更窄就用 3 行，關鍵
         詞不靠截斷保護硬擠。 */
      var hasKeyword = DEGRADE_KEYWORDS.some(function (kw) {
        return text.indexOf(kw) >= 0;
      });
      if (best2.score > maxTextW && hasKeyword) {
        var best3 = wrapBest(text, 3);
        if (best3 && best3.score < best2.score)
          chosen = best3;
      }
      lines = chosen.lines.map(function (line) {
        return truncateMiddle(line, maxTextW);
      });
    }
    var textW = Math.max.apply(null, lines.map(function (line) {
      return measureTextWidth(ctx, line);
    }));
    return { lines: lines, text: lines.join("\n"),
             w: Math.min(textW + 16 * dt, w - 16),
             h: Math.ceil((lines.length * 15 + 7) * dt),
             degraded: degraded };
  }
  /* 膠囊矩形先算後畫：偵測上限標籤與目標 pill 都要避讓它，
     2D/3D 共用同一矩形與同一圖層序（膠囊次頂、pill 最頂）。 */
  function roadCapsuleRect(ctx, w, ra) {
    var dt = dtScale();
    var fit = fitRoadCapsuleText(ctx, w, ra, dt);
    if (!fit) return null;
    /* y 以模型 fps DOM 膠囊（左上堆疊最下）實測底邊+4
       為準（快取 rect）；量不到退步速膠囊/舊值。 */
    var chip = modelFpsChipRect(w, 0) || speedChipRect(w, 0);
    var y = chip ? chip.y + chip.h + 4 : ROAD_CAPSULE_Y;
    return { x: 8, y: y, w: fit.w, h: fit.h, text: fit.text,
             lines: fit.lines, dt: dt,
             degraded: fit.degraded };
  }
  function drawRoadStatusCapsule(ctx, w, ra, rect) {
    var r = rect || roadCapsuleRect(ctx, w, ra);
    if (!r) return null;
    var dt = r.dt || dtScale();
    ctx.font = "700 " + (12 * dt) + "px 'PingFang TC',sans-serif";
    ctx.textAlign = "left";
    ctx.fillStyle = r.degraded ? "rgba(200,203,208,.92)" :
      "rgba(200,203,208,.88)";
    ctx.fillRect(r.x, r.y, r.w, r.h);
    ctx.fillStyle = r.degraded ? "#6B4A08" : "#333A44";
    ctx.textBaseline = "middle";
    var lines = r.lines || [r.text];
    lines.forEach(function (line, idx) {
      ctx.fillText(line, r.x + 8 * dt,
        r.y + (idx * 15 + 11) * dt);
    });
    ctx.textBaseline = "alphabetic";
    return r;
  }
  /* 矩形避讓：與 avoid 重疊時先下移到 avoid 下方（不蓋步速
     DOM 膠囊、不蓋車路膠囊），放不下改右移，再放不下維持
     原位靠圖層序（pill 最頂）至少保住警告距離可讀。 */
  function avoidOverlap(px, py, pw, ph, avoid, w, h) {
    if (!avoid) return [px, py];
    var overlap = px < avoid.x + avoid.w && px + pw > avoid.x &&
      py < avoid.y + avoid.h && py + ph > avoid.y;
    if (!overlap) return [px, py];
    var belowY = avoid.y + avoid.h + 4;
    if (belowY + ph <= h - 4) return [px, belowY];
    var rightX = avoid.x + avoid.w + 4;
    if (rightX + pw <= w - 4) return [rightX, py];
    return [px, py];
  }
  /* 標籤避讓（第26項後半）：障礙/側牆標籤舊法各自
     fillText 在錨點，多障礙同區、左右未知與「?」同點
     直接互蓋。改登記已佔矩形（固定標籤/膠囊/pill 先
     reserve），障礙標籤依目標→danger→caution→clear
     優先序逐一找不撞的候選位（原位→上下→左右斜移）；
     全撞維持原位不飄移語意。回傳文字中心。 */
  function labelRectsOverlap(a, b) {
    return a.x < b.x + b.w && a.x + a.w > b.x &&
           a.y < b.y + b.h && a.y + a.h > b.y;
  }
  function reserveLabelRect(placed, x, y, w, h, prio) {
    if (w > 0 && h > 0)
      placed.push({ x: x, y: y, w: w, h: h,
                    prio: prio == null ? 5 : prio });
  }
  function placeLabelCenter(placed, cx, cy, tw, th, w, h,
                            labelPrio) {
    var offs = [[0,0],[0,-16],[0,16],[0,-32],[0,32],
      [-tw/2-8,-16],[tw/2+8,-16],[-tw/2-8,16],[tw/2+8,16],
      [0,-48],[0,48]];
    /* fallback 評分（Q2 共識第11項）：全撞時不盲取
       原位，依重疊對象優先序計罰——danger 標籤可蓋
       圖例（prio>=9 罰 0）不可蓋 danger/target 盒
       （prio 0/1 重罰）；fallback rect 帶 prio 登記，
       後續標籤避讓看得到。不全 reserve、不丟標籤。 */
    function overlapPenalty(r) {
      var penalty = 0;
      for (var j = 0; j < placed.length; j++) {
        var pp = placed[j].prio == null ? 5 : placed[j].prio;
        if (labelPrio != null && labelPrio <= 1 && pp >= 9)
          continue;
        if (!labelRectsOverlap(r, placed[j])) continue;
        penalty += pp <= 0 ? 100 : pp === 1 ? 50 :
          pp === 2 ? 10 : pp === 3 ? 5 : pp >= 9 ? 1 : 2;
      }
      return penalty;
    }
    var best = null, bestPenalty = Infinity;
    for (var i = 0; i < offs.length; i++) {
      var x = clamp(cx + offs[i][0], tw / 2 + 2,
                    Math.max(tw / 2 + 2, w - tw / 2 - 2));
      var y = clamp(cy + offs[i][1], th / 2 + 2,
                    Math.max(th / 2 + 2, h - th / 2 - 2));
      var r = { x: x - tw / 2, y: y - th / 2, w: tw, h: th };
      var penalty = overlapPenalty(r);
      if (penalty === 0) { r.prio = labelPrio; placed.push(r);
                  return [x, y]; }
      if (penalty < bestPenalty) {
        bestPenalty = penalty; best = [x, y, r];
      }
    }
    best[2].prio = labelPrio;
    placed.push(best[2]);
    return [best[0], best[1]];
  }
  function obstacleLabelPriority(o, target) {
    return o === target ? 0 : o.level === "danger" ? 1 :
      o.level === "caution" ? 2 : 3;
  }
  /* 藍帶實際面積（圖例依此宣稱）：ring 與走廊矩形交集
     bluePoly 面積近零＝藍帶實際消失（roll 使可見區偏離
     走廊等），圖例不可仍寫「藍帶60cm」。 */
  function polygonAreaAbs(poly) {
    if (!Array.isArray(poly) || poly.length < 3) return 0;
    var a2 = 0;
    for (var i = 0; i < poly.length; i++) {
      var cur = poly[i], nxt = poly[(i + 1) % poly.length];
      a2 += cur[0] * nxt[1] - nxt[0] * cur[1];
    }
    return Math.abs(a2) / 2;
  }
  /* 走廊總寬 60cm（Howard 2026-12-20）：半寬 0.3m。舊殼
     payload 仍送 ±0.6，熱更新先把藍帶封頂 60cm；原生提示
     判定同步改 ±0.3 須簽 v1.28，舊殼期間提示仍較早觸發，
     不會漏報、只會比藍線早。 */
  var CORRIDOR_HALF = 0.3;
  function corridorHalfOf(p) {
    var raw = (p.bev && isNum(p.bev.corridorHalfM) &&
        p.bev.corridorHalfM > 0 && p.bev.corridorHalfM <= 3) ?
      p.bev.corridorHalfM : CORRIDOR_HALF;
    return Math.min(raw, CORRIDOR_HALF);
  }
  var lastCanvasDpr = null;
  function fitCanvas(cv) {
    var r = cv.getBoundingClientRect();
    var dpr = Math.min(window.devicePixelRatio || 1, 2);
    if (lastCanvasDpr != null && dpr !== lastCanvasDpr)
      clearMeasureCaches();
    lastCanvasDpr = dpr;
    var w = Math.max(1, Math.round(r.width)), h = Math.max(1, Math.round(r.height));
    /* canvas 尺寸是整數：w*dpr 非整數時舊比較恆不等，每幀重設
       canvas（清空+重配置）耗電閃爍。先取整再比較。 */
    var tw = Math.round(w * dpr), th = Math.round(h * dpr);
    if (cv.width !== tw || cv.height !== th) { cv.width = tw; cv.height = th; }
    return { w: w, h: h, dpr: dpr };
  }
  /* ---------- 顯示等級（單一來源，banner/巨字卡/BEV 共用） ----------
     綠只給「偵測中 + 閘門開 + clear + 無 caution/danger 障礙」；
     等級與障礙清單不一致時以較嚴重者顯示（fail-closed），
     未校準原生恆 degraded，本層永不自行給綠。 */
  function obstacleMaxLevel(p) {
    var m = "clear";
    (p.obstacles || []).forEach(function (o) {
      if (o.level === "danger") m = "danger";
      else if (o.level === "caution" && m !== "danger") m = "caution";
    });
    return m;
  }
  /* P0 綠色前置全驗（永不洗綠）：綠色除原生 level 外，偵測器/
     相機/陀螺儀/fps/盲區/聲震雙通道/深度/校準/喚醒鎖/世代
     須各自以嚴格值成立；欄位缺失/null/型別錯（引擎未暴露或
     舊殼）一律視為未成立，不以 level clear 代替驗證。矛盾
     快照（clear 但任一前置不成立、警告目標存在、6m 內或距離
     未知障礙、傾角超出閘門遲滯帶）一律降級顯示，不給綠。
     門檻鏡像原生降級：fps<3、盲區>1.2m、深度關閉/未載入/
     圖齡>1.2 秒、聲音或震動關閉/不可用/靜音皆不可綠。 */
  function depthAgeLiveMs(p) {
    if (!isNum(p.depthAgeMs)) return null;
    /* 無錨點（非經 render 收到的快照）圖齡不可信，fail-closed */
    if (p.seq !== depthAnchorSeq || depthAgeAtReceiptMs == null)
      return Infinity;
    return depthAgeAtReceiptMs +
      Math.max(0, monoNow() - depthReceivedMono);
  }
  function depthFreshEffective(p) {
    var live = depthAgeLiveMs(p);
    /* 1200ms 鏡像原生 DepthEstimator.maxDepthAgeSeconds */
    return p.depthFresh === true && live != null && live <= 1200;
  }
  /* 實際深度後端（payload depthBackend = 原生
     actualDepthBackend 顯示名；已載入時為實際後端、與
     所選可不同，未載入時為所選名供未就緒文案帶名，
     呈現時以 depthReady 區分不冒充實際）。欄位可選：舊殼快照缺欄
     或 null = 未回報（kind "missing"），顯示/校準文案誠實
     標未確認、不宣稱校準、不給綠；未知名稱（新殼新後端、
     本包未認識）kind "unknown"，同樣不宣稱校準/不給綠，
     depthScale 輸入停用。YOLO26n-depth 與 DepthPro2-B／DepthPro2-S 是 metric
     公尺深度、depthScale 倍率與捲尺校準才適用；
     DepthAnythingV2／DA3-Small 是相對深度經地面幾何
     錨定，非公尺校準、永遠降級。 */
  function depthBackendName(p) {
    return (p && typeof p.depthBackend === "string" &&
      p.depthBackend) ? p.depthBackend : null;
  }
  function depthBackendKind(p) {
    var name = depthBackendName(p);
    if (!name) return "missing";
    if (name === "YOLO26n-depth" || name === "DepthPro2-B" ||
      name === "DepthPro2-S")
      return "metric";
    if (name === "DepthAnythingV2" || name === "DA3-Small")
      return "relative";
    return "unknown";
  }
  /* 顯示用實際後端標籤：缺欄不冒充任何後端。 */
  function depthBackendLabel(p) {
    var name = depthBackendName(p);
    return name ? "實際後端 " + name : "實際後端未回報（舊版殼）";
  }
  function calibrationOk(p) {
    /* 深度關閉不再直接通過：未知障礙層停用時永不綠（見下），
       幾何與深度尺度校準兩者皆須成立。相對/未知/未回報
       後端永不成立：相對深度不可宣稱捲尺校準，即使快照
       depthScaleCalibrated 矛盾地為 true 也不給綠。 */
    return p.geometryCalibrated === true &&
      p.depthScaleCalibrated === true &&
      depthBackendKind(p) === "metric";
  }
  /* 結構化降級清單（Q5 DTO 消費，F2）：原生
     degradedReasons[{id,severity,short,text,
     blocksDirection}] 為真相，degradedReasonTexts
     為字串相容欄。validatePayload 先 sanitize（畸形
     換 sentinel 降級項，不丟棄假裝無降級）；本函式
     再防禦性正規化供未經 validate 的路徑（harness/
     stale 合成包）共用：結構化優先、texts 中未被
     結構化涵蓋者補成項目（計數取聯集，不少報），
     severity 高→低排序。舊殼兩欄皆缺回 []，JS 前置
     檢查照舊把關，不因缺欄假裝無降級。 */
  /* Howard 定案不顯示的降級項（Swift
     HiddenDegradedDisplay 鏡像，針須同步）：聲音0、
     幾何與深度不一致、框底裁切、落差、障礙物過多
     含飽和變體（寬塊被拒/近距深度飽和/障礙飽和）。
     不列文案、不計數；安全判定仍用未濾清單，
     displayOnly 才濾。音量過低（非 0）照顯示。 */
  var HIDDEN_DEGRADED_RE =
    /音量為 0|警告聲聽不到|幾何與深度不一致|框底裁切|落差|障礙物過多|前方寬塊阻擋被拒絕判讀|近距深度飽和|障礙飽和|部分可能未列入/;
  function hiddenDegradedSegment(seg) {
    return HIDDEN_DEGRADED_RE.test(seg || "");
  }
  /* 切段濾：以 ·/；/; 切段，隱藏段移除、其餘段
     保留；無隱藏段原樣回傳（與 Swift visibleText
     同語意）。 */
  function visibleDegradedText(text) {
    var raw = typeof text === "string" ? text : "";
    var segs = raw.split(/[·；;]/).map(function (x) {
      return x.trim(); }).filter(function (x) {
      return !!x; });
    if (!segs.some(hiddenDegradedSegment)) return raw;
    return segs.filter(function (x) {
      return !hiddenDegradedSegment(x);
    }).join(raw.indexOf("·") >= 0 ? " · " : "；");
  }
  function degradedReasonItems(p, displayOnly) {
    var items = [], seenText = Object.create(null);
    var raw = p && Array.isArray(p.degradedReasons) ?
      p.degradedReasons : [];
    raw.slice(0, 32).forEach(function (it) {
      if (!it || typeof it !== "object" ||
          Array.isArray(it)) return;
      var text = typeof it.text === "string" ?
        it.text.slice(0, 500) : "";
      var short = typeof it.short === "string" &&
        it.short ? it.short.slice(0, 100) :
        (text ? text.slice(0, 24) : "降級原因未明");
      items.push({
        id: typeof it.id === "string" ? it.id.slice(0, 64)
          : "unknown",
        severity: isNum(it.severity) ? it.severity : 0,
        short: short, text: text || short,
        blocksDirection: it.blocksDirection === true });
      if (text) seenText[text] = true;
    });
    var texts = p && Array.isArray(p.degradedReasonTexts) ?
      p.degradedReasonTexts : [];
    texts.slice(0, 32).forEach(function (t) {
      if (typeof t !== "string" || !t || seenText[t])
        return;
      seenText[t] = true;
      items.push({ id: "text", severity: 0,
        short: t.slice(0, 24), text: t.slice(0, 500),
        blocksDirection: false });
    });
    items.sort(function (a, b) {
      return b.severity - a.severity; });
    if (displayOnly) {
      /* 切段濾而非整項丟：混合文案保留可見段並
         計一項；short 隱藏但 text 有可見段時以
         可見段前段為 short，不露隱藏短詞。 */
      items = items.map(function (it) {
        var text = visibleDegradedText(it.text);
        var short = visibleDegradedText(it.short);
        if (!short && text) short = text.slice(0, 24);
        return { id: it.id, severity: it.severity,
          short: short, text: text,
          blocksDirection: it.blocksDirection };
      }).filter(function (it) { return !!it.text; });
    }
    return items;
  }
  /* validate 用 sanitize：欄位缺失（舊殼）不動；帶了
     就必須合規，畸形不整包 stale 蓋掉警告、也不丟棄
     降級證據——換 sentinel 項（blocksDirection=true、
     高 severity）誠實降級，雙重 validate 冪等。 */
  function sanitizeDegradedReasons(p) {
    var sentinel = { id: "formatError", severity: 9,
      short: "降級原因格式異常",
      text: "降級原因格式異常，前方未全覆蓋，請自己看路",
      blocksDirection: true };
    if ("degradedReasons" in p) {
      if (!Array.isArray(p.degradedReasons) ||
          p.degradedReasons.length > 32) {
        p.degradedReasons = [sentinel];
      } else {
        p.degradedReasons = p.degradedReasons.map(
          function (it) {
            return (it && typeof it === "object" &&
              !Array.isArray(it) &&
              isStr(it.id) && it.id && it.id.length <= 64 &&
              isNum(it.severity) &&
              Math.floor(it.severity) === it.severity &&
              it.severity >= 0 && it.severity <= 10 &&
              isStr(it.short) && it.short &&
              it.short.length <= 100 &&
              isStr(it.text) && it.text &&
              it.text.length <= 500 &&
              isBool(it.blocksDirection)) ? it : sentinel;
          });
      }
    }
    if ("degradedReasonTexts" in p) {
      if (!Array.isArray(p.degradedReasonTexts) ||
          p.degradedReasonTexts.length > 32 ||
          p.degradedReasonTexts.some(function (t) {
            return !isStr(t) || !t || t.length > 500;
          }))
        p.degradedReasonTexts = [sentinel.text];
    }
  }
  /* 降級短詞（Q2 共識第12項）：JS 前置條件不成立時
     的結構化原因短詞，供 effectiveBanner/巨字卡/VO
     共用；全成立回 null。只看結構化欄位，不解析
     原生文案猜原因（文案版本差不誤判）。Q5 結構化
     清單非空時以原生最高 severity 短詞為準（原生
     真相優先於 JS 鏡像推測）；清單空/缺欄才走 JS
     前置檢查（JS 更嚴時仍誠實降級）。 */
  function degradedShortReason(p) {
    /* 未啟動的原生降級項（「尚未開始偵測」）不冒充
       覆蓋降級短詞；偵測中才以原生結構化短詞為準。 */
    if (!p.isRunning) return "警告未啟動";
    var items = degradedReasonItems(p, true);
    if (items.length) return items[0].short;
    if (degradedReasonItems(p).length) return null;
    var s = p.settings || {};
    if (!p.gateReady) return "警告未啟動";
    if (!p.detectorReady || !p.cameraReady || !p.gyroReady)
      return "感測未就緒";
    if (!(isNum(p.fps) && p.fps >= 3)) return "幀率過低";
    if (!(isNum(p.blindZoneM) && p.blindZoneM > 0 &&
          p.blindZoneM <= 1.2)) return "盲區過大";
    if (!(isNum(p.tiltDeg) && p.tiltDeg >= 50 &&
          p.tiltDeg <= 90 && p.tiltValid === true &&
          isNum(p.rollDeg) && Math.abs(p.rollDeg) <= 25))
      return "傾角超出範圍";
    if (s.depthOn !== true || p.depthReady !== true ||
        !depthFreshEffective(p)) return "深度未確認";
    if (s.soundOn !== true || p.soundReady !== true ||
        p.muted !== false || p.muteRemaining !== 0 ||
        s.vibrationOn !== true || p.vibrationReady !== true)
      return "警告通道未全開";
    if (!calibrationOk(p)) return "未校準";
    if (p.wakeLockHeld !== true) return "可能自動鎖屏";
    var vis = nativeVisiblePolygon(p);
    if (!vis || vis.invalid || vis.coverageOk !== true)
      return "前方覆蓋不足";
    return null;
  }
  /* effectiveBannerText 單一函式（第12項）：橫幅/
     globalBanner/巨字卡/VO 共用。eff=degraded 且
     原文含「沒有立即警告/✓」是假安全（JS 前置不
     成立卻印綠色語意），合成降級句；caution/danger
     原文保留（降級附在 sub/VO，見下）。 */
  function effectiveBannerText(p, ds) {
    var text = p.bannerText || "";
    if (ds && ds.eff === "degraded" &&
        (text.indexOf("沒有立即警告") >= 0 ||
         text.indexOf("✓") >= 0)) {
      var reason = degradedShortReason(p) || "前方未全覆蓋";
      return "⚠ 偵測中，但前方未全覆蓋（" + reason +
        "），仍請自己看路";
    }
    /* 防禦濾：定案不顯示五項不進橫幅/globalBanner/
       VO（原生 banner 本不含，殘留/舊殼防禦）。 */
    var visible = visibleDegradedText(text);
    return visible || "⚠ 無法確認前方是否安全";
  }
  /* 主畫面 banner 短版（Q1 殘留）：只留等級＋動作＋
     降級項數，一行可讀完、不靠截斷；完整理由不丟——
     globalBanner（sheet 開時）/VO/巨字 sub/sheet
     狀態列帶全文。動作由結構化阻擋與原生標題方向詞
     推導（往左/往右/停下），推不出時給保守動作
     （危險=停下、注意=放慢確認），不編造方向。
     橫向（寬>高）版面矮、banner 欄窄，再縮成
     「等級·動作·降級N」防橫向溢出換行擠壓雷達。 */
  function shortBannerText(p, ds, landscape) {
    var items = degradedReasonItems(p);
    var count = degradedReasonItems(p, true).length;
    var title = (p.nearestTitle || "") + " " +
      (p.nearestSub || "");
    var blocked = items.some(function (it) {
      return it.blocksDirection; }) ||
      title.indexOf("不給閃避方向") >= 0 ||
      title.indexOf("前方阻擋") >= 0;
    var action = blocked ? "停下" :
      title.indexOf("往左") >= 0 ? "往左閃避" :
      title.indexOf("往右") >= 0 ? "往右閃避" :
      title.indexOf("停下") >= 0 ? "停下" : null;
    var eff = ds ? ds.eff : p.level;
    var degradedSuffix = count > 0 ?
      (landscape ? "·降級" + count + "項" :
        "（降級" + count + "項）") : "";
    if (eff === "danger")
      return landscape ?
        "⚠ 危險·" + (action || "停下") + degradedSuffix :
        "⚠ 危險 — " + (action || "停下確認") +
          degradedSuffix;
    if (eff === "caution")
      return landscape ?
        "⚠ 注意·" + (action || "放慢") + degradedSuffix :
        "⚠ 注意 — " + (action || "放慢確認") +
          degradedSuffix;
    if (!p.isRunning)
      return landscape ? "尚未開始·按下方啟動" :
        "尚未開始 — 按下方啟動鏡頭";
    if (eff === "notReady" || !p.gateReady)
      return landscape ?
        "⚠ 未就緒·自己看路" + degradedSuffix :
        "⚠ 警告未就緒 — 請自己看路" + degradedSuffix;
    if (ds && ds.green)
      return landscape ? "✓ 偵測中·沒有立即警告" :
        "✓ 偵測中 — 沒有立即警告，仍請自己看路";
    /* degraded，或 clear 但綠色前置不成立（ds.green
       false）：短版同樣不給安全宣稱。 */
    var reason = degradedShortReason(p);
    return landscape ?
      "⚠ 未全覆蓋·自己看路" + degradedSuffix :
      "⚠ 前方未全覆蓋 — 請自己看路" +
        (reason ? "（" + reason +
          (count > 1 ? " 等" + count + "項" : "") + "）" :
          degradedSuffix);
  }
  /* 巨字卡 degraded：安全宣稱標題改「未確認前方
     淨空」；障礙標題（降級中仍有已知障礙）保留。 */
  function effectiveNearestTitle(p, ds) {
    var title = p.nearestTitle || "";
    if (ds && ds.eff === "degraded" &&
        /沒有.*障礙|無障礙|前方暢通|前方淨空|沒有立即警告/
          .test(title))
      return "未確認前方淨空";
    return title;
  }
  /* 主畫面 sub 短版（Howard：廢話不要）：原生 nearestSub
     串了全部降級理由全文，主畫面不照印。只留當下行動
     資訊（接近時間/不給方向/聲震失效）＋降級短詞與
     項數；完整理由在設定 sheet 逐條列、VO pill 全文。 */
  function effectiveNearestSub(p, ds) {
    var sub = p.nearestSub || "";
    var parts = [];
    var ttc = sub.match(/約\d+秒內/);
    if (ttc) parts.push(ttc[0]);
    else if (sub.indexOf("接近中") >= 0) parts.push("接近中");
    if (sub.indexOf("前方阻擋") >= 0) parts.push("前方阻擋");
    if (sub.indexOf("不給閃避方向") >= 0)
      parts.push("不給閃避方向");
    if (sub.indexOf("震動不可用") >= 0) parts.push("震動不可用");
    if (ds && (ds.eff === "caution" || ds.eff === "danger" ||
        ds.eff === "degraded")) {
      var reason = degradedShortReason(p);
      if (reason) {
        var count = degradedReasonItems(p, true).length;
        parts.push("未全覆蓋（" + reason +
          (count > 1 ? " 等" + count + "項" : "") + "）");
      }
    }
    if (parts.length) return parts.join(" · ");
    /* 無行動資訊：先切段濾定案不顯示五項，命中
       隱藏段不照留原文；濾後空改「仍請自己看路」，
       短可見原文照留，長文只留第一短句。 */
    var visibleSub = visibleDegradedText(sub);
    if (!visibleSub) return "仍請自己看路";
    if (visibleSub.length <= 24) return visibleSub;
    var first = visibleSub.split(/[·。；]/)[0].trim();
    return first.length <= 24 && first ? first :
      "仍請自己看路";
  }
  /* 方向阻擋短詞（VO 附播）：Q5 結構化
     blocksDirection 為真相優先；缺欄退回原生 sub
     的阻擋語意抽短詞，不整段重播 sub。 */
  function directionBlockedText(p) {
    if (degradedReasonItems(p).some(function (it) {
          return it.blocksDirection; }))
      return "不給閃避方向，請停下確認";
    var sub = (p && p.nearestSub) || "";
    if (sub.indexOf("前方阻擋") >= 0)
      return "前方阻擋，請停下，不給閃避方向";
    if (sub.indexOf("不給閃避方向") >= 0)
      return "不給閃避方向，請停下確認";
    return "";
  }
  /* 可見列覆蓋複驗（第12項）：多邊形到達 6m（容差
     一列 0.2m）且 3/6m 列覆蓋 ±0.3m（列間內插，
     跨 gap>0.3m 不內插橋接）。nativeVisiblePolygon
     內聯同一判定產 coverageOk（green 用，抽函式
     harness 相容）；本函式供藍帶/重建 vis 用。 */
  function visibleCoverageOk(vis) {
    if (!vis || vis.invalid) return false;
    if (vis.coverageOk != null) return vis.coverageOk === true;
    var rows = vis.rows;
    if (!rows && vis.left && vis.right &&
        vis.left.length === vis.right.length)
      rows = vis.left.map(function (pt, idx) {
        return { dist: pt.dist, left: pt.lat,
                 right: vis.right[idx].lat };
      });
    if (!Array.isArray(rows) || rows.length < 2) return false;
    if (rows[rows.length - 1].dist < DETECT_CAP_M - 0.2 - 1e-9)
      return false;
    function covers(d) {
      for (var i = 0; i < rows.length; i++) {
        if (Math.abs(rows[i].dist - d) <= 1e-9)
          return rows[i].left <= -0.3 + 1e-9 &&
            rows[i].right >= 0.3 - 1e-9;
        if (i + 1 < rows.length &&
            rows[i].dist < d && d < rows[i + 1].dist) {
          if (rows[i + 1].dist - rows[i].dist > 0.3 + 1e-9)
            return false;
          var t = (d - rows[i].dist) /
            (rows[i + 1].dist - rows[i].dist);
          var left = rows[i].left +
            (rows[i + 1].left - rows[i].left) * t;
          var right = rows[i].right +
            (rows[i + 1].right - rows[i].right) * t;
          return left <= -0.3 + 1e-9 && right >= 0.3 - 1e-9;
        }
      }
      return false;
    }
    return covers(3) && covers(6);
  }
  /* 藍帶覆蓋閘（第12項）：DTO bev.coverageReady
     存在時以它為準（===true 才實心藍，缺欄/畸形
     fail-closed）並仍做多邊形複驗；欄位尚不存在
     （舊殼/Q5 未落地）時鏡像 PiP 條件，避免藍帶
     全滅：isRunning&&gateReady&&無降級理由&&深度
     新鮮&&盲區合格&&多邊形到達 6m 且 3/6m 列覆蓋
     ±0.3m。無降級理由以結構化欄位鏡像（level 非
     degraded/notReady、感測/fps/傾角/警告通道成立、
     sub 無降級關鍵詞），不要求校準（PiP
     coverageReady 不含校準，green 才要求）。 */
  function coverageReadyOf(p, vis) {
    if (!visibleCoverageOk(vis)) return false;
    /* Q5 bev.maxCoveredM 消費：欄位存在時連續覆蓋
       須達 6m（容差一列 0.2m，與多邊形複驗同規格）
       才准實心藍；畸形/不足一律 fail-closed，不以
       coverageReady=true 單欄洗藍。舊殼缺欄不擋
       （多邊形複驗＋下方鏡像把關）。結構化降級
       非空同樣不給實心藍（原生 coverageReady 本就
       要求 degraded 空，JS 複驗防半套快照）。 */
    if (p.bev && "maxCoveredM" in p.bev &&
        !(isNum(p.bev.maxCoveredM) &&
          p.bev.maxCoveredM >= DETECT_CAP_M - 0.2 - 1e-9 &&
          p.bev.maxCoveredM <= DETECT_CAP_M + 1e-9))
      return false;
    if (degradedReasonItems(p).length) return false;
    if (p.bev && "coverageReady" in p.bev)
      return p.bev.coverageReady === true;
    var s = p.settings || {};
    var sub = (p.nearestSub || "") + (p.bannerText || "");
    return p.isRunning === true && p.gateReady === true &&
      p.level !== "degraded" && p.level !== "notReady" &&
      p.detectorReady === true && p.cameraReady === true &&
      p.gyroReady === true &&
      isNum(p.fps) && p.fps >= 3 &&
      isNum(p.tiltDeg) && p.tiltDeg >= 50 && p.tiltDeg <= 90 &&
      p.tiltValid === true &&
      isNum(p.rollDeg) && Math.abs(p.rollDeg) <= 25 &&
      s.depthOn === true && p.depthReady === true &&
      depthFreshEffective(p) &&
      isNum(p.blindZoneM) && p.blindZoneM > 0 &&
      p.blindZoneM <= 1.2 &&
      s.soundOn === true && p.soundReady === true &&
      p.muted === false && p.muteRemaining === 0 &&
      s.vibrationOn === true && p.vibrationReady === true &&
      !/深度輔助已關閉|靜音中|震動不可用|震動已關閉|警告聲音已關閉|覆蓋不足|未全覆蓋/
        .test(sub);
  }
  function greenPrerequisites(p) {
    var s = p.settings;
    if (!s || typeof s !== "object") return false;
    var obstacleBlocks = (p.obstacles || []).some(function (o) {
      return o.dist == null || o.dist <= 6 || o.tooClose || o.depthUnknown || o.lat == null;
    });
    /* 第28項 display-only 隔離：green 前提只驗固定 6m
       偵測封頂內的原生可見多邊形，完全不讀 road 驅動的
       bev.rangeM。舊法把 rangeM 傳入驗證，同一多邊形
       延伸 >6m 時 rangeM=6 判 invalid、rangeM=10 卻
       通過，道路層可間接決定綠燈資格。 */
    var nativeVis = nativeVisiblePolygon(p);
    /* Q5：結構化降級非空或 bev.maxCoveredM 未達 6m
       （欄位存在時）永不綠——原生 clear 與降級清單
       矛盾的半套快照 fail-closed。舊殼缺欄不擋，
       其餘前置照舊全驗。 */
    if (degradedReasonItems(p).length) return false;
    if (p.bev && "maxCoveredM" in p.bev &&
        !(isNum(p.bev.maxCoveredM) &&
          p.bev.maxCoveredM >= DETECT_CAP_M - 0.2 - 1e-9 &&
          p.bev.maxCoveredM <= DETECT_CAP_M + 1e-9))
      return false;
    return p.level === "clear" &&
      p.gateReady === true && p.isRunning === true &&
      p.modeLabel === "偵測中" &&
      isNum(p.gen) && Math.floor(p.gen) === p.gen && p.gen >= 1 &&
      p.detectorReady === true && p.cameraReady === true &&
      p.gyroReady === true &&
      isNum(p.fps) && p.fps >= 3 &&
      isNum(p.blindZoneM) && p.blindZoneM > 0 && p.blindZoneM <= 1.2 &&
      isNum(p.tiltDeg) && p.tiltDeg >= 50 && p.tiltDeg <= 90 && p.tiltValid === true && isNum(p.rollDeg) && Math.abs(p.rollDeg) <= 25 && !!nativeVis && !nativeVis.invalid && nativeVis.coverageOk === true &&
      s.depthOn === true && p.depthReady === true &&
      depthFreshEffective(p) && calibrationOk(p) &&
      s.soundOn === true && p.soundReady === true &&
      p.muted === false && p.muteRemaining === 0 &&
      s.vibrationOn === true && p.vibrationReady === true &&
      p.wakeLockHeld === true &&
      "warnTargetId" in p && p.warnTargetId === null &&
      !obstacleBlocks;
  }
  function displayState(p) {
    var omax = obstacleMaxLevel(p);
    var green = omax === "clear" && greenPrerequisites(p);
    var eff = p.level;
    if (p.gateReady && p.isRunning) {
      if (omax === "danger") eff = "danger";
      else if (omax === "caution" && eff !== "danger") eff = "caution";
      /* clear 與前置條件矛盾：有效等級降為 degraded，橫幅/巨字
         卡/BEV 同步非綠，不殘留 clear 的安全宣稱色。 */
      else if (eff === "clear" && !green) eff = "degraded";
    }
    var cls = eff === "danger" ? "red" : green ? "green" :
      (eff === "notReady" || !p.gateReady || !p.isRunning) ? "slate" : "";
    var card = !p.gateReady || !p.isRunning ? "unknown" :
      eff === "danger" ? "danger" :
      (eff === "caution" || eff === "degraded" || !green) ? "caution" : "ok";
    return { eff: eff, cls: cls, card: card, green: green, omax: omax };
  }
  /* BEV 標籤/chips 目標（第5輪整合D）：warnTargetId 非 null 時
     exact 採用（其次 nearestId），不近似替代——id 不在障礙
     清單（截斷/不一致）就不標，標籤不可與橫幅目標不一致。
     兩者皆 null/缺欄（引擎未暴露、或原生當下無警告/最近目標）
     維持既有誠實降級：依原生挑選規則近似（走廊內 caution+
     等級高、距離近者先；其次走廊外 caution+；其次走廊內
     最近；其次任一最近），TTC 排序無數值欄位無法複製。
     警告等級卻無對應障礙（danger 停留期）時不標任何障礙。 */
  function pickDisplayTarget(p) {
    var obs = (p.obstacles || []).slice();
    var exactId = p.warnTargetId != null ? p.warnTargetId :
      p.nearestId;
    if (exactId != null) {
      for (var i = 0; i < obs.length; i++)
        if (obs[i].id === exactId) return obs[i];
      return null;
    }
    function dist(o) { return o.dist == null ? -1 : o.dist; }
    function byUrgency(a, b) {
      var la = a.level === "danger" ? 2 : a.level === "caution" ? 1 : 0;
      var lb = b.level === "danger" ? 2 : b.level === "caution" ? 1 : 0;
      if (la !== lb) return lb - la;
      if (dist(a) !== dist(b)) return dist(a) - dist(b);
      return String(a.id) < String(b.id) ? -1 : 1;
    }
    var warn = obs.filter(function (o) {
      return o.inCorridor && o.level !== "clear";
    }).sort(byUrgency)[0];
    if (warn) return warn;
    var side = obs.filter(function (o) {
      return !o.inCorridor && o.level !== "clear";
    }).sort(byUrgency)[0];
    if (side) return side;
    if (p.level === "danger" || p.level === "caution") return null;
    var corridor = obs.filter(function (o) { return o.inCorridor; })
      .sort(byUrgency)[0];
    return corridor || obs.sort(byUrgency)[0] || null;
  }
  function sortedObstacles(p) {
    return (p.obstacles || []).slice().sort(function (a, b) {
      /* 原生警告目標置首（chips 與 BEV 標籤同目標）；無 id 時
         維持等級/走廊/距離排序。 */
      var wa = p.warnTargetId != null && a.id === p.warnTargetId ? 0 : 1;
      var wb = p.warnTargetId != null && b.id === p.warnTargetId ? 0 : 1;
      if (wa !== wb) return wa - wb;
      var la = a.level === "danger" ? 2 : a.level === "caution" ? 1 : 0;
      var lb = b.level === "danger" ? 2 : b.level === "caution" ? 1 : 0;
      if (la !== lb) return lb - la;
      if (!!a.inCorridor !== !!b.inCorridor) return a.inCorridor ? -1 : 1;
      var da = a.dist == null ? -1 : a.dist, db = b.dist == null ? -1 : b.dist;
      if (da !== db) return da - db;
      return String(a.id) < String(b.id) ? -1 : 1;
    });
  }
  /* 障礙顯示色由等級推導，不信任 o.color（驗證另把關兩者一致）；
     非綠資格時 clear 障礙改 slate，不假裝安全。 */
  function obstacleDisplayColor(o, green) {
    if (o.level === "danger") return "#ff4545";
    if (o.level === "caution") return "#ffc531";
    return green ? "#2ee66b" : "#7d94a8";
  }
  /* distText 交叉驗證（雷達圖殘留2）：distText 由原生組字
     （WarningEngine fmtDist 成熟精確值 / fmtColdDist 新目標
     粗桶，WebUI 無從得知當下是哪一種），舊寫法 BEV 標籤與
     chips 直接顯示，文字與數值 dist 脫節（竄改/半套快照/
     原生組字漂移）時會假顯示一個與雷達圖位置矛盾的距離。
     此處鏡像原生兩種組字規則複驗：文字須與 dist/tooClose
     至少一種合法組字吻合才原樣顯示，不吻合一律「距離未知」
     （只降級該標籤，不整包 stale——警告等級/位置仍照常）。
     數值型以容差驗而非字串全等：原生 %.1f 與 JS toFixed 在
     .x5 邊界捨入方向不同，且 dist 傳輸時已四捨五入到
     小數 3 位（WebBridge clampOpt），全等會誤殺合法值；
     容差 = 組字步距一半（<4m 步距 0.1、4–6m 步距 0.5）
     + 傳輸捨入 0.001，假值偏離一個步距即被擋。粗桶邊界
     同理給 0.001 傳輸捨入寬限。 */
  function verifiedDistText(o) {
    var text = o && o.distText;
    if (typeof text !== "string" || !text) return "距離未知";
    var d = o.dist;
    /* 太近只認 tooClose 旗標（原生 fmt* 首查 tooClose，
       dist 可為 null 或裁切 cap 值）；tooClose 為 false 時
       出現「太近」即不一致。反之 tooClose 為 true 但文字
       是數值/粗桶：provisional 首見障礙的 tooClose 欄位含
       dist<0.8、組字只看 det.tooClose（WarningEngine
       provisional 分支），dist<0.8 時該文字仍與數值一致，
       落入下方數值驗證，不誤殺。 */
    if (text === "太近")
      return o.tooClose === true ? text : "距離未知";
    if (!isNum(d) || d < 0) return "距離未知";
    if (o.tooClose === true && d >= 0.8) return "距離未知";
    /* cold 粗桶（fmtColdDist）：邊界 1.5/3/5，含傳輸寬限 */
    var eps = 0.001;
    if ((text === "很近" && d < 1.5 + eps) ||
        (text === "約2–3公尺" && d >= 1.5 - eps && d < 3 + eps) ||
        (text === "約3–5公尺" && d >= 3 - eps && d < 5 + eps) ||
        (text === "較遠" && d >= 5 - eps))
      return text;
    /* 成熟值（fmtDist）：>6 只給「6公尺以上」（傳輸捨入後
       6.0004 會變 6.0，故 >=6-eps 即放行）；其餘「約N.N公尺」
       嚴格格式 + 步距容差，4m 以上 N 須為 0.5 的倍數。 */
    if (text === "6公尺以上")
      return d >= 6 - eps ? text : "距離未知";
    var m = /^約(\d+\.\d)公尺$/.exec(text);
    if (!m || d > 6 + eps) return "距離未知";
    var n = parseFloat(m[1]);
    if (d >= 4 - eps) {
      if (Math.abs(n * 2 - Math.round(n * 2)) > 1e-9 ||
          Math.abs(n - d) > 0.25 + eps) return "距離未知";
    } else if (Math.abs(n - d) > 0.05 + eps) {
      return "距離未知";
    }
    return text;
  }

  /* ---------- BEV 地面可見區 ----------
     首選原生 bev.visiblePolygon（Geometry.visibleLatRangeM，
     含 tiltBias/roll、已保守內縮，第5輪整合D）；形狀/範圍/前緣
     任一不合規整區不宣稱（invalid），不退回重建掩蓋資料衝突。
     原生未給（null/缺欄）才保守重建：舊楔形以對稱 hfov 畫到 6m
     高估近處側邊覆蓋，實際地面可見區受 tilt（盲區前緣）、roll
     （左右不對稱）、vfov 限制；重建以 longEdgeFov + 直向
     720×1280 假設推 vfov 並保守縮小（焦距比 ×0.94、橫向內縮），
     與 hfov/blindZoneM 交叉驗證不符就整區不宣稱可見
     （全暗 + 標示未知）。 */
  function nativeVisiblePolygon(p) {
    /* 不接受顯示 rangeM 參數（第28項）：驗證上限恆為
       DETECT_CAP_M，road 延伸到 10m 只改比例尺/道路段，
       不可放寬或收緊可見地面與 green 的判定。生產者
       （WebBridge.webPayload）本就只產 ≤6m 列，>6m 列
       是資料衝突，整區 invalid，不截斷後冒充合規。 */
    var poly = p.bev && p.bev.visiblePolygon;
    if (poly == null) return null;      // 未給：走保守重建
    if (!p.isRunning || !p.gateReady) return null;
    var invalid = { invalid: true };
    /* 形狀（生產者契約，WebBridge.webPayload）：左緣近→遠＋右緣
       遠→近的配對列環，逐列 0.2m、至少 2 列。舊驗證只看最近點，
       三角形/蝴蝶結（自交）/單點尖刺/缺口橋接都能宣稱覆蓋；
       配對列＋dist 嚴格遞增＋每列 left<right 在數學上保證環
       簡單不自交（左右緣皆為 dist 的函數圖形、列內插值恆
       left<right），不合此形狀一律不宣稱。 */
    if (!Array.isArray(poly) || poly.length < 4 || poly.length > 128 ||
        poly.length % 2 !== 0) return invalid;
    /* 前緣交叉驗證的基準須先成立：盲區未知（0/哨兵 99）無從
       驗證；roll 超警告閘門（25°）原生不應給多邊形；直向
       hfov 超 70° 不合 720×1280 幾何（長邊上限 85° 時約 55°）。 */
    if (!(p.blindZoneM > 0 && p.blindZoneM < 90) ||
        !isNum(p.rollDeg) || Math.abs(p.rollDeg) > 25.5 ||
        !isNum(p.hfovDeg) || p.hfovDeg < 10 || p.hfovDeg > 70)
      return invalid;
    var height = (p.settings && isNum(p.settings.phoneHeightM) &&
        p.settings.phoneHeightM >= 0.8 && p.settings.phoneHeightM <= 1.4) ?
      p.settings.phoneHeightM : 1.4;
    /* 多邊形真偽驗證的覆蓋半寬與提示走廊分開：前緣須與
       ±0.6m 覆蓋帶相交才算同源；提示走廊已縮為 ±0.3m，
       若拿 0.3 驗 roll 側偏多邊形會誤殺整片可見地面。
       綠燈另有原生盲區/橫向視野閘門把關。 */
    var corridorHalf = Math.max(corridorHalfOf(p), 0.6);
    /* 範圍物理上限：地面點到鏡頭的斜距 sqrt(dist²+h²) 乘上
       橫向射線斜率。aMax=tan(hfov/2)；roll 使長邊視野混入
       橫向，bMax 以直向比例 aMax×1280/720 估（追隨原生有效
       FOV，含校準/硬體值）。係數以原生幾何掃描校準
       （tilt 50–90/roll ±25/h 0.8–1.4/長邊 40–85）：合法列寬
       ≤2·coef·斜距的 0.94 倍、|lat| ≤coef·斜距的 1.24 倍，
       此處各留約 15% 餘裕；舊 schema 的 lat ±20m/dist 20m
       宣稱在此被擋（偵測封頂外、視野外皆不宣稱）。 */
    var aMax = Math.tan(p.hfovDeg * Math.PI / 360);
    var bMax = aMax * 1280 / 720;
    var sinRoll = Math.sin(p.rollDeg * Math.PI / 180);
    var coef = Math.sqrt(aMax * aMax + bMax * bMax * sinRoll * sinRoll);
    var rows = poly.length / 2, prevDist = null;
    var nearD = null, nearLeft = null, nearRight = null;
    var rowData = [];
    for (var i = 0; i < rows; i++) {
      var lp = poly[i], rp = poly[poly.length - 1 - i];
      if (!Array.isArray(lp) || lp.length !== 2 ||
          !Array.isArray(rp) || rp.length !== 2 ||
          !isNum(lp[0]) || !isNum(lp[1]) ||
          !isNum(rp[0]) || !isNum(rp[1])) return invalid;
      var dist = lp[1];
      /* 配對列同 dist（生產者 fin 3 位小數，容差 0.01）；列距
         0.1–0.3m（生產者 0.2m）：跳列＝跨缺口橋接假可見區，
         重複列＝退化環，皆不宣稱。dist 不出雷達範圍、前緣
         不近於首列 0.2m（容差至 0.19）。 */
      if (Math.abs(rp[1] - dist) > 0.01 ||
          dist < 0.19 || dist > DETECT_CAP_M + 0.01 ||
          (prevDist != null &&
           (dist - prevDist < 0.1 || dist - prevDist > 0.3)) ||
          !(lp[0] < rp[0])) return invalid;
      var reach = Math.sqrt(dist * dist + height * height);
      if (Math.abs(lp[0]) > 1.45 * coef * reach + 0.05 ||
          Math.abs(rp[0]) > 1.45 * coef * reach + 0.05 ||
          rp[0] - lp[0] > 2.3 * coef * reach + 0.05) return invalid;
      if (i === 0) { nearD = dist; nearLeft = lp[0]; nearRight = rp[0]; }
      rowData.push({ dist: dist, left: lp[0], right: rp[0] });
      prevDist = dist;
    }
    /* 面積與繞向：左近→遠＋右遠→近的鞋帶和恆負；面積近零
       （全程髮絲寬）是退化宣稱。合法掃描最小面積約 0.73m²，
       門檻 0.05m² 只擋退化，不誤殺窄視野。 */
    var area2 = 0;
    for (var j = 0; j < poly.length; j++) {
      var cur = poly[j], nxt = poly[(j + 1) % poly.length];
      area2 += cur[0] * nxt[1] - nxt[0] * cur[1];
    }
    if (!(area2 < -0.1)) return invalid;
    /* 前緣：不可比盲區近 0.35m 以上（內縮只會更遠，宣稱看得
       更近＝假覆蓋）；也不可比盲區遠 0.45m 以上——合法首列
       至多盲區外一列（掃描 max +0.20m），更遠代表多邊形與
       盲區不同源/過期，整區不宣稱而非只畫遠處假裝近處未知
       已標示。前緣區間須與走廊相交：合法首列恆交走廊
       （roll 側邊條最偏仍交 ±0.6m 覆蓋帶），整段偏在走廊外卻以
       nearD 錨定近盲區扇形/綠色前置是假宣稱。 */
    if (nearD < p.blindZoneM - 0.35 || nearD > p.blindZoneM + 0.45 ||
        nearRight < -corridorHalf || nearLeft > corridorHalf)
      return invalid;
    /* 封頂正規化：列已驗證 ≤DETECT_CAP_M+0.01，只把
       捨入容差內的末列夾回封頂，不把亮區畫進 6-10m
       未偵測區。封頂內不足 2 列＝無可宣稱覆蓋，
       invalid。 */
    var capM = DETECT_CAP_M;
    var cappedRows = [];
    for (var ci = 0; ci < rowData.length; ci++) {
      var row = rowData[ci];
      if (row.dist <= capM + 0.001) {
        cappedRows.push({ dist: Math.min(row.dist, capM),
                          left: row.left, right: row.right });
      } else {
        var prevRow = rowData[ci - 1];
        if (prevRow && prevRow.dist < capM) {
          var t = (capM - prevRow.dist) / (row.dist - prevRow.dist);
          cappedRows.push({
            dist: capM,
            left: prevRow.left + (row.left - prevRow.left) * t,
            right: prevRow.right + (row.right - prevRow.right) * t
          });
        }
        break;
      }
    }
    if (cappedRows.length < 2) return invalid;
    var cappedRing = cappedRows.map(function (r) {
      return [r.left, r.dist];
    }).concat(cappedRows.slice().reverse().map(function (r) {
      return [r.right, r.dist];
    }));
    /* 覆蓋複驗（Q2 共識第12項，green/藍帶共用）：
       多邊形到達 6m（容差一列 0.2m）且 3/6m 列覆蓋
       ±0.3m（列間內插）。與 visibleCoverageOk 同一
       判定，內聯於此供 greenPrerequisites 直接讀
       coverageOk，不另呼叫 helper。 */
    var coverageOk = cappedRows[cappedRows.length - 1].dist >=
      DETECT_CAP_M - 0.2 - 1e-9;
    [3, 6].forEach(function (d) {
      if (!coverageOk) return;
      var covered = false;
      for (var ri = 0; ri < cappedRows.length; ri++) {
        if (Math.abs(cappedRows[ri].dist - d) <= 1e-9) {
          covered = cappedRows[ri].left <= -0.3 + 1e-9 &&
            cappedRows[ri].right >= 0.3 - 1e-9;
          break;
        }
        if (ri + 1 < cappedRows.length &&
            cappedRows[ri].dist < d &&
            d < cappedRows[ri + 1].dist) {
          var rt = (d - cappedRows[ri].dist) /
            (cappedRows[ri + 1].dist - cappedRows[ri].dist);
          var rLeft = cappedRows[ri].left +
            (cappedRows[ri + 1].left - cappedRows[ri].left) * rt;
          var rRight = cappedRows[ri].right +
            (cappedRows[ri + 1].right - cappedRows[ri].right) * rt;
          covered = rLeft <= -0.3 + 1e-9 &&
            rRight >= 0.3 - 1e-9;
          break;
        }
      }
      if (!covered) coverageOk = false;
    });
    return { ring: cappedRing, nearD: nearD, rows: cappedRows,
             coverageOk: coverageOk,
             left: [{ lat: nearLeft, dist: nearD }],
             right: [{ lat: nearRight, dist: nearD }] };
  }
  function groundVisiblePolygon(p, rangeM) {
    /* 保守重建同封頂：rangeM=10 不得重建出 6m 外可見地面 */
    rangeM = Math.min(rangeM, DETECT_CAP_M);
    if (!p.isRunning || !p.gateReady) return null;
    var tilt = p.tiltDeg, roll = p.rollDeg;
    if (!(tilt >= 50 && tilt <= 90) || Math.abs(roll) > 25) return null;
    var blind = p.blindZoneM;
    if (!(blind > 0 && blind < 90)) return null;  // 盲區未知不宣稱覆蓋
    var longEdge = p.settings && p.settings.longEdgeFovDeg;
    var height = p.settings && p.settings.phoneHeightM;
    if (!isNum(longEdge) || !isNum(height)) return null;
    /* 直向 720×1280：hfov 應與 longEdge 一致，差 >3° 代表假設失效 */
    var expectHfov = 2 * Math.atan(Math.tan(longEdge * Math.PI / 360) *
      720 / 1280) * 180 / Math.PI;
    if (Math.abs(expectHfov - p.hfovDeg) > 3) return null;
    var aMax = Math.tan(p.hfovDeg * Math.PI / 360) * 0.94;
    var bMax = Math.tan(longEdge * Math.PI / 360) * 0.94;
    var tc = (90 - tilt) * Math.PI / 180, phi = roll * Math.PI / 180;
    function ray(a, b) {
      var mix = a * Math.sin(phi) + b * Math.cos(phi);
      return { forward: Math.cos(tc) - Math.sin(tc) * mix,
               right: a * Math.cos(phi) - b * Math.sin(phi),
               up: -(Math.sin(tc) + Math.cos(tc) * mix) };
    }
    function groundPoint(u, v) {
      var r = ray((2 * u - 1) * aMax, (2 * v - 1) * bMax);
      if (!(r.up < 0) || !(r.forward > 0)) return null;
      if (Math.atan2(-r.up, r.forward) * 180 / Math.PI < 8) return null;
      var t = height / -r.up;
      return { forward: t * r.forward, lat: t * r.right };
    }
    /* 中央欄盲區與原生 blindZoneM 交叉驗證（保守縮小使本值略大） */
    var centerBlind = groundPoint(0.5, 1);
    if (!centerBlind || centerBlind.forward < blind - 0.35 ||
        centerBlind.forward > blind + 0.9) return null;
    /* 移植 visibleLatRangeM：前進距離 d 處地面可見 [left,right] */
    function latRange(d) {
      var denom = d * Math.cos(tc) + height * Math.sin(tc);
      if (!(denom > 0.01) || Math.cos(phi) <= 0.5) return null;
      var mix = (height * Math.cos(tc) - d * Math.sin(tc)) / denom;
      function edgeLat(u) {
        var a = (2 * u - 1) * aMax;
        var b = (mix - a * Math.sin(phi)) / Math.cos(phi);
        var v = 0.5 + b / (2 * bMax);
        if (v >= 0 && v <= 1) {
          var gp = groundPoint(u, v);
          if (gp) return gp.lat;
        }
        var vc = clamp(v, 0, 1), bEdge = (2 * vc - 1) * bMax;
        if (Math.abs(Math.sin(phi)) <= 0.01) return null;
        var aEdge = (mix - bEdge * Math.cos(phi)) / Math.sin(phi);
        var uEdge = 0.5 + aEdge / (2 * aMax);
        if (uEdge < 0 || uEdge > 1) return null;
        var r = ray(aEdge, bEdge);
        if (!(r.forward > 0.05)) return null;
        return d * r.right / r.forward;
      }
      var left = edgeLat(0), right = edgeLat(1);
      if (left == null || right == null || !(left < right)) return null;
      /* 保守內縮：向範圍中心縮 max(0.05m, 寬 3%) */
      var inset = Math.max(0.05, (right - left) * 0.03);
      if (right - left <= inset * 2) return null;
      return { left: left + inset, right: right - inset };
    }
    var leftPts = [], rightPts = [], nearD = null;
    for (var d = 0.2; d <= rangeM + 0.001; d += 0.2) {
      var lr = latRange(Math.min(d, rangeM));
      if (!lr) continue;
      if (nearD == null) nearD = Math.min(d, rangeM);
      leftPts.push({ lat: lr.left, dist: Math.min(d, rangeM) });
      rightPts.push({ lat: lr.right, dist: Math.min(d, rangeM) });
    }
    if (leftPts.length < 2) return null;
    return { left: leftPts, right: rightPts, nearD: nearD,
             rows: leftPts.map(function (pt, idx) {
               return { dist: pt.dist, left: pt.lat,
                        right: rightPts[idx].lat };
             }) };
  }
  function pointInPolygon(x, y, poly) {
    var inside = false;
    for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
      var xi = poly[i][0], yi = poly[i][1], xj = poly[j][0], yj = poly[j][1];
      if (((yi > y) !== (yj > y)) &&
          x < (xj - xi) * (y - yi) / (yj - yi) + xi) inside = !inside;
    }
    return inside;
  }
  /* Sutherland–Hodgman：subject 多邊形（可非凸）裁到軸對齊
     矩形（凸裁剪區）＝兩者交集。點為 [lat, dist]。3D 藍帶
     用它把走廊矩形與可見地面環求交：以環為 subject、走廊
     矩形為裁剪區，藍帶只落在實際可見地面內，不穿進近盲區
     與未覆蓋暗區宣稱覆蓋（2D 路徑已有 ctx.clip，3D 原本
     直接畫整塊矩形）。 */
  function clipPolygonToRect(poly, minX, maxX, minY, maxY) {
    var edges = [
      function (p) { return p[0] >= minX; },
      function (p) { return p[0] <= maxX; },
      function (p) { return p[1] >= minY; },
      function (p) { return p[1] <= maxY; }
    ];
    var out = poly.filter(function (p) {
      return Array.isArray(p) && isNum(p[0]) && isNum(p[1]);
    }).map(function (p) { return [p[0], p[1]]; });
    edges.forEach(function (inside, e) {
      if (!out.length) return;
      var axis = e < 2 ? 0 : 1;
      var bound = e === 0 ? minX : e === 1 ? maxX :
        e === 2 ? minY : maxY;
      var next = [];
      for (var i = 0; i < out.length; i++) {
        var cur = out[i], prev = out[(i + out.length - 1) % out.length];
        var curIn = inside(cur), prevIn = inside(prev);
        if (curIn !== prevIn) {
          var t = (bound - prev[axis]) / (cur[axis] - prev[axis]);
          var cross = [prev[0] + (cur[0] - prev[0]) * t,
                       prev[1] + (cur[1] - prev[1]) * t];
          cross[axis] = bound;
          next.push(cross);
        }
        if (curIn) next.push(cur);
      }
      out = next;
    });
    return out;
  }
  /* 簡單多邊形耳切三角化（交集可能非凸，扇形三角化會畫出
     交集外）。先去重複/共線點（裁剪在走廊邊上留下共線列），
     統一繞向後逐耳切除；找不到耳（數值退化）就停，寧可少畫
     一塊也不畫出可見區外。回傳 [[lat,dist]×3, ...]。 */
  /* 可見亮區 paired-row strip（第21-32項）：左右配對列
     逐列 quad，取代 fan——凹環（roll 側偏/盲區缺口）fan
     會溢出盲區假稱可見。列數不一致/列形狀不合回 null，
     呼叫端退 triangulatePolygon（耳切不溢出）或不宣稱
     亮區，絕不 fan。回傳 [[lat,dist]×4, ...]。 */
  /* 可見列 runs（Q2 共識第4項）：列距 gap>0.3m 切
     runs，逐 run 畫 strip/求藍帶交集，孤立單列不
     畫、不跨 gap 橋接假可見、不退耳切整環、不整片
     丟。列形狀不合回 null（呼叫端退耳切或不宣稱）。
     不動 green 判定（native 列 gap 仍由
     nativeVisiblePolygon 判 invalid）。 */
  function visibleRowRuns(vis) {
    if (!vis) return null;
    var rows = vis.rows;
    if (!rows && vis.left && vis.right) {
      if (vis.left.length !== vis.right.length ||
          vis.left.length < 2) return null;
      rows = vis.left.map(function (pt, idx) {
        return { dist: pt.dist, left: pt.lat,
                 right: vis.right[idx].lat };
      });
    }
    if (!Array.isArray(rows) || rows.length < 2) return null;
    for (var i = 0; i < rows.length; i++) {
      var r = rows[i];
      if (!r || !isNum(r.dist) || !isNum(r.left) ||
          !isNum(r.right) || !(r.left < r.right) ||
          (i > 0 && !(r.dist > rows[i - 1].dist)))
        return null;
    }
    var runs = [[rows[0]]];
    for (var k = 1; k < rows.length; k++) {
      if (rows[k].dist - rows[k - 1].dist > 0.3 + 1e-9)
        runs.push([]);
      runs[runs.length - 1].push(rows[k]);
    }
    return runs.filter(function (run) {
      return run.length >= 2;
    });
  }
  function visibleStripQuads(vis) {
    var runs = visibleRowRuns(vis);
    if (!runs) return null;
    var quads = [];
    runs.forEach(function (rows) {
      for (var k = 0; k + 1 < rows.length; k++) {
        quads.push([[rows[k].left, rows[k].dist],
                    [rows[k].right, rows[k].dist],
                    [rows[k + 1].right, rows[k + 1].dist],
                    [rows[k + 1].left, rows[k + 1].dist]]);
      }
    });
    return quads;
  }
  /* 逐 run 環（藍帶/走廊交集、2D 亮區/裁剪共用）：
     每 run 左近→遠＋右遠→近，gap 處不連。 */
  function visibleRunRings(vis) {
    var runs = visibleRowRuns(vis);
    if (!runs) return null;
    return runs.map(function (rows) {
      return rows.map(function (r) {
        return [r.left, r.dist];
      }).concat(rows.slice().reverse().map(function (r) {
        return [r.right, r.dist];
      }));
    });
  }
  /* 走廊與逐 run 可見區交集（藍帶/降級走廊共用）。 */
  function corridorPolysOf(vis, corridorHalf, detectM) {
    var rings = visibleRunRings(vis);
    if (!rings) return [];
    return rings.map(function (ring) {
      return clipPolygonToRect(ring, -corridorHalf,
        corridorHalf, 0, detectM);
    }).filter(function (poly) {
      return poly.length >= 3 &&
        polygonAreaAbs(poly) > 1e-9;
    });
  }
  function triangulatePolygon(poly) {
    var pts = [];
    poly.forEach(function (p) {
      var lastPt = pts[pts.length - 1];
      if (!lastPt || Math.abs(p[0] - lastPt[0]) > 1e-9 ||
          Math.abs(p[1] - lastPt[1]) > 1e-9) pts.push(p);
    });
    if (pts.length > 1 &&
        Math.abs(pts[0][0] - pts[pts.length - 1][0]) <= 1e-9 &&
        Math.abs(pts[0][1] - pts[pts.length - 1][1]) <= 1e-9)
      pts.pop();
    var cleaned = true;
    while (cleaned && pts.length > 3) {
      cleaned = false;
      for (var i = 0; i < pts.length; i++) {
        var a = pts[(i + pts.length - 1) % pts.length],
            b = pts[i], c = pts[(i + 1) % pts.length];
        var cross = (b[0] - a[0]) * (c[1] - b[1]) -
                    (b[1] - a[1]) * (c[0] - b[0]);
        var dot = (b[0] - a[0]) * (c[0] - b[0]) +
                  (b[1] - a[1]) * (c[1] - b[1]);
        if (Math.abs(cross) <= 1e-12 && dot >= 0) {
          pts.splice(i, 1); cleaned = true; break;
        }
      }
    }
    if (pts.length < 3) return [];
    var area2 = 0;
    for (var j = 0; j < pts.length; j++) {
      var cur = pts[j], nxt = pts[(j + 1) % pts.length];
      area2 += cur[0] * nxt[1] - nxt[0] * cur[1];
    }
    if (Math.abs(area2) <= 1e-12) return [];
    var idx = pts.map(function (_, k) { return k; });
    if (area2 < 0) idx.reverse();  // 統一 CCW，凸耳 cross > 0
    function cross3(a, b, c) {
      return (b[0] - a[0]) * (c[1] - a[1]) -
             (b[1] - a[1]) * (c[0] - a[0]);
    }
    var tris = [], guard = pts.length * pts.length + 16;
    while (idx.length > 3 && guard-- > 0) {
      var clipped = false;
      for (var e = 0; e < idx.length; e++) {
        var ia = idx[(e + idx.length - 1) % idx.length],
            ib = idx[e], ic = idx[(e + 1) % idx.length];
        var pa = pts[ia], pb = pts[ib], pc = pts[ic];
        if (cross3(pa, pb, pc) <= 1e-12) continue;  // 凹/退化耳
        var blocked = idx.some(function (k) {
          if (k === ia || k === ib || k === ic) return false;
          var q = pts[k];
          return cross3(pa, pb, q) >= -1e-12 &&
                 cross3(pb, pc, q) >= -1e-12 &&
                 cross3(pc, pa, q) >= -1e-12;
        });
        if (blocked) continue;
        tris.push([pa, pb, pc]);
        idx.splice(e, 1);
        clipped = true;
        break;
      }
      if (!clipped) break;
    }
    if (idx.length === 3)
      tris.push([pts[idx[0]], pts[idx[1]], pts[idx[2]]]);
    return tris;
  }

  /* ---------- 真 3D 空間雷達（WebGL 透視投影） ----------
     不是 2D 等角假象：障礙物正方體建在 3D 座標
     (x=左右 lat, y=高度, z=-前方距離)，經透視投影矩陣 +
     lookAt 視圖矩陣 + 深度緩衝渲染，面法線進 shader 做光照。
     相機在自己後上方俯視前方（FSD 式視角），自己在下方。
     WebGL 不可用時退回 drawBev2D（舊 2D 路徑），不假裝 3D。 */
  var gl3d = null, gl3dFailed = false, glProg = null, glBuf = null;
  /* WebGL context lost/restored（Q2 共識第7項）：
     listener 只註冊一次；lost preventDefault（允許
     restored）、清 gl 資源、當幀退 2D；restored 重
     init（下幀 drawBev3D 走 initGL3D 重建 program/
     buffer）；不每幀重試、不永久 latch gl3dFailed。 */
  var glContextLost = false, glListenersRegistered = false;
  function handleGLContextLost(e) {
    if (e && e.preventDefault) e.preventDefault();
    glContextLost = true;
    gl3d = null; glProg = null; glBuf = null;
    gl3dFailed = false;
  }
  function handleGLContextRestored() {
    glContextLost = false;
    gl3d = null; glProg = null; glBuf = null;
    gl3dFailed = false;
    if (last && !staleShown) {
      try { drawBev(last); } catch (e) {}
    }
  }
  function registerGLContextListeners(cv) {
    if (glListenersRegistered || !cv ||
        typeof cv.addEventListener !== "function") return;
    glListenersRegistered = true;
    cv.addEventListener("webglcontextlost",
      handleGLContextLost);
    cv.addEventListener("webglcontextrestored",
      handleGLContextRestored);
  }
  function hexRGB(h) {
    return [parseInt(h.slice(1, 3), 16) / 255,
            parseInt(h.slice(3, 5), 16) / 255,
            parseInt(h.slice(5, 7), 16) / 255];
  }
  function matMul(a, b) {
    var o = new Array(16);
    for (var c = 0; c < 4; c++) for (var r = 0; r < 4; r++) {
      var s = 0;
      for (var k = 0; k < 4; k++) s += a[k * 4 + r] * b[c * 4 + k];
      o[c * 4 + r] = s;
    }
    return o;
  }
  function matPerspective(fovY, aspect, near, far) {
    var f = 1 / Math.tan(fovY / 2), nf = 1 / (near - far);
    return [f / aspect, 0, 0, 0, 0, f, 0, 0,
            0, 0, (far + near) * nf, -1, 0, 0, 2 * far * near * nf, 0];
  }
  function matLookAt(eye, center, up) {
    function sub(a, b) { return [a[0]-b[0], a[1]-b[1], a[2]-b[2]]; }
    function cross(a, b) { return [a[1]*b[2]-a[2]*b[1],
      a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]]; }
    function norm(a) { var l = Math.hypot(a[0], a[1], a[2]) || 1;
      return [a[0]/l, a[1]/l, a[2]/l]; }
    var z = norm(sub(eye, center)), x = norm(cross(up, z)),
        y = cross(z, x);
    return [x[0], y[0], z[0], 0, x[1], y[1], z[1], 0,
            x[2], y[2], z[2], 0,
            -(x[0]*eye[0]+x[1]*eye[1]+x[2]*eye[2]),
            -(y[0]*eye[0]+y[1]*eye[1]+y[2]*eye[2]),
            -(z[0]*eye[0]+z[1]*eye[1]+z[2]*eye[2]), 1];
  }
  function initGL3D() {
    if (gl3d || gl3dFailed) return gl3d;
    if (glContextLost) return null;
    try {
      var cv = $("bev3d");
      if (!cv) { gl3dFailed = true; return null; }
      registerGLContextListeners(cv);
      var gl = cv.getContext("webgl", { alpha: false, antialias: true }) ||
               cv.getContext("experimental-webgl");
      if (!gl) { gl3dFailed = true; return null; }
      if (typeof gl.isContextLost === "function" &&
          gl.isContextLost()) {
        glContextLost = true;
        return null;
      }
      function sh(type, src) {
        var s = gl.createShader(type);
        gl.shaderSource(s, src); gl.compileShader(s);
        if (!gl.getShaderParameter(s, gl.COMPILE_STATUS))
          throw new Error(gl.getShaderInfoLog(s));
        return s;
      }
      var vs = sh(gl.VERTEX_SHADER,
        "attribute vec3 aPos; attribute vec3 aNorm; attribute vec4 aCol;" +
        "uniform mat4 uMVP; varying vec4 vCol; varying vec3 vNorm;" +
        "void main(){ vCol=aCol; vNorm=aNorm;" +
        " gl_Position=uMVP*vec4(aPos,1.0); }");
      var fs = sh(gl.FRAGMENT_SHADER,
        "precision mediump float; varying vec4 vCol; varying vec3 vNorm;" +
        "void main(){ vec3 n=normalize(vNorm);" +
        " float d=max(dot(n,normalize(vec3(-0.45,0.85,0.35))),0.0);" +
        " float lit=0.62+0.38*d;" +
        " gl_FragColor=vec4(vCol.rgb*lit,vCol.a); }");
      var prog = gl.createProgram();
      gl.attachShader(prog, vs); gl.attachShader(prog, fs);
      gl.linkProgram(prog);
      if (!gl.getProgramParameter(prog, gl.LINK_STATUS))
        throw new Error(gl.getProgramInfoLog(prog));
      glProg = { prog: prog,
        aPos: gl.getAttribLocation(prog, "aPos"),
        aNorm: gl.getAttribLocation(prog, "aNorm"),
        aCol: gl.getAttribLocation(prog, "aCol"),
        uMVP: gl.getUniformLocation(prog, "uMVP") };
      glBuf = gl.createBuffer();
      gl3d = gl;
    } catch (e) { gl3dFailed = true; gl3d = null; }
    return gl3d;
  }
  /* 幾何收集器：verts = [x,y,z, nx,ny,nz, r,g,b,a] * n */
  function Geo() { this.v = []; }
  Geo.prototype.tri = function (a, b, c, col) {
    var ux = b[0]-a[0], uy = b[1]-a[1], uz = b[2]-a[2];
    var vx = c[0]-a[0], vy = c[1]-a[1], vz = c[2]-a[2];
    var nx = uy*vz-uz*vy, ny = uz*vx-ux*vz, nz = ux*vy-uy*vx;
    var l = Math.hypot(nx, ny, nz) || 1;
    nx/=l; ny/=l; nz/=l;
    var self = this;
    [a, b, c].forEach(function (p) {
      self.v.push(p[0], p[1], p[2], nx, ny, nz,
                  col[0], col[1], col[2], col[3]);
    });
  };
  Geo.prototype.quad = function (a, b, c, d, col) {
    this.tri(a, b, c, col); this.tri(a, c, d, col);
  };
  /* 地面三角（y 恆定）：法線必須朝上。可見環是
     [lat,dist] 左近→遠＋右遠→近，換到 3D（z=-dist）後
     fan 繞向使法線朝下，shader 光照 dot<0 夾 0、lit 只剩
     0.62——亮區（#F4F6F8）反而比暗區地面還暗；近盲區扇形
     與耳切的路面/藍帶（[lat,dist] CCW）同病。此處以
     ny 符號自動翻轉 b/c，呼叫端不必各自記繞向。 */
  Geo.prototype.groundTri = function (a, b, c, col) {
    var ux = b[0]-a[0], uz = b[2]-a[2];
    var vx = c[0]-a[0], vz = c[2]-a[2];
    var ny = uz * vx - ux * vz;
    if (ny < 0) this.tri(a, c, b, col);
    else this.tri(a, b, c, col);
  };
  Geo.prototype.groundQuad = function (a, b, c, d, col) {
    this.groundTri(a, b, c, col); this.groundTri(a, c, d, col);
  };
  Geo.prototype.box = function (cx, y0, cz, w, h, d, col) {
    var x0=cx-w/2, x1=cx+w/2, z0=cz-d/2, z1=cz+d/2, y1=y0+h;
    this.quad([x0,y1,z1],[x1,y1,z1],[x1,y1,z0],[x0,y1,z0], col);
    this.quad([x0,y0,z1],[x1,y0,z1],[x1,y1,z1],[x0,y1,z1], col);
    this.quad([x1,y0,z0],[x0,y0,z0],[x0,y1,z0],[x1,y1,z0], col);
    this.quad([x0,y0,z0],[x0,y0,z1],[x0,y1,z1],[x0,y1,z0], col);
    this.quad([x1,y0,z1],[x1,y0,z0],[x1,y1,z0],[x1,y1,z1], col);
  };
  /* 三軸薄盒尺寸表（右牆維修 B，與 PiPController
     thinBoxDims 同一張表，static_checks 鎖兩邊）：
     widthM 是實測跨度、不是安全直徑；安全半寬
     safetyHalfWidthM 只畫地面半透明不確定帶。
     unknown w=clamp(widthM,0.15,4) nil->0.45、
     h=1.25 固定、d=0.30；vehicle h=1.55、d=0.55；
     person w<=0.6、h=1.7；static h<=1.9；
     wall（heightM 非空）h=clamp(heightM,0.15,3)、
     d=0.15。舊殼 fallback：safetyHalfWidthM 缺欄
     且 unknown 時，widthM 是舊版 halfWidth×2 安全
     直徑——核心寬縮小（×0.35、上限 0.6）畫實測
     核心，安全帶半寬取舊 widthM/2，不再畫大方塊。 */
  function thinBoxDims(o) {
    var hasSafety = isNum(o.safetyHalfWidthM);
    var safetyHalf = hasSafety ?
      clamp(o.safetyHalfWidthM, 0, 3.4) :
      (o.superClass === "unknown" && isNum(o.widthM) ?
        clamp(o.widthM / 2, 0, 3.4) : null);
    if (isNum(o.heightM)) {
      return { w: clamp(o.widthM || 0.3, 0.15, 8.0),
               h: clamp(o.heightM, 0.15, 3.0), d: 0.15,
               safetyHalf: safetyHalf };
    }
    var measured = isNum(o.widthM) ? o.widthM : null;
    if (o.superClass === "unknown" && !hasSafety &&
        measured != null) {
      measured = clamp(measured * 0.35, 0.15, 0.6);
    }
    if (o.superClass === "vehicle") {
      return { w: clamp(measured == null ? 0.45 : measured,
                        0.15, 4.0),
               h: 1.55, d: 0.55, safetyHalf: safetyHalf };
    }
    if (o.superClass === "person") {
      return { w: clamp(measured == null ? 0.45 : measured,
                        0.15, 0.6),
               h: 1.7, d: 0.30, safetyHalf: safetyHalf };
    }
    if (o.superClass === "static") {
      var sw = clamp(measured == null ? 0.45 : measured,
                     0.15, 4.0);
      return { w: sw, h: clamp(sw, 0.15, 1.9), d: 0.30,
               safetyHalf: safetyHalf };
    }
    /* unknown */
    return { w: measured == null ? 0.45 :
               clamp(measured, 0.15, 4.0),
             h: 1.25, d: 0.30, safetyHalf: safetyHalf };
  }
  /* IMU 姿態狀態標註：corrected 實線；unstable/uncorrected/
     missing（或舊殼缺欄）虛線+第二行小字，不假裝已修正。 */
  function sideWallAttitude(p) {
    var st = p.sideWalls && p.sideWalls.attitudeStatus;
    if (st === "corrected") return { dashed: false, note: "" };
    if (st === "unstable") return { dashed: true, note: "姿態不穩" };
    if (st === "uncorrected") return { dashed: true, note: "未修正" };
    return { dashed: true, note: "姿態未確認" };
  }
  function drawBev3D(p) {
    var gl = initGL3D();
    if (!gl) return false;
    if (typeof gl.isContextLost === "function" &&
        gl.isContextLost()) {
      handleGLContextLost(null);
      return false;
    }
    var cv = $("bev3d");
    var s = fitCanvas(cv), w = s.w, h = s.h;
    gl.viewport(0, 0, cv.width, cv.height);
    var rangeM = (p.bev && isNum(p.bev.rangeM)) ? p.bev.rangeM : BEV_RANGE;
    /* rangeM=10 只擴車路顯示；偵測宣稱（可見地面/藍帶/
       障礙）封頂 detectM=6m */
    var detectM = Math.min(rangeM, DETECT_CAP_M);
    var corridorHalf = corridorHalfOf(p);  // 總寬 60cm 藍帶
    var ds = displayState(p);
    /* 相機：自己後上方 10m，俯視前方 3D 空間 */
    var eye = [0, 10.0, 2.8], center = [0, 0.2, -2.0];
    var mvp = matMul(
      matPerspective(55 * Math.PI / 180, w / Math.max(1, h), 0.1, 60),
      matLookAt(eye, center, [0, 1, 0]));
    function project(x, y, z) {
      var cx = mvp[0]*x + mvp[4]*y + mvp[8]*z + mvp[12];
      var cy = mvp[1]*x + mvp[5]*y + mvp[9]*z + mvp[13];
      var cw = mvp[3]*x + mvp[7]*y + mvp[11]*z + mvp[15];
      if (!(cw > 0)) return null;
      return [(cx / cw * 0.5 + 0.5) * w, (0.5 - cy / cw * 0.5) * h];
    }
    /* 分層（2D/3D/PiP 統一堆疊序）：地面底/可見亮區 →
       路面（≤6m 深、6–10m 淡）→ 近盲區 → 藍帶 → 距離圈 →
       不確定帶 → 障礙盒 → 側牆/標籤 → 車路膠囊 → 目標 pill。
       g = 不透明（地面/可見區/障礙盒/自己，寫深度）；
       groundFx = 半透明地面疊層依上序發射（渲染時關深度
       寫入）；lines = 線條標記（距離圈/上限線/目標框）。
       原本全擠同一 buffer 且開深度寫入：藍帶 y=0.025 先畫寫入
       深度，路面 y=0.018 後畫、深度測試被藍帶擋掉，路面在
       藍帶下整片消失（半透明疊層互遮）。 */
    var g = new Geo(), groundFx = new Geo(), lines = new Geo();
    function rgba(hex, a) { var c = hexRGB(hex); return [c[0], c[1], c[2], a]; }
    /* 地面底大平面 = 未覆蓋暗區（第26項後半）：舊法淺色
       #D6DADE 與可見亮區 #F4F6F8 幾乎同亮，平面又伸到
       rangeM+14m，圖例宣稱「暗區=未覆蓋」畫面卻整片亮，
       超 cap 地面被誤讀已偵測。改暗灰（同 2D 暗罩色），
       只有可見環內亮、6–10m 只有淡路面疊在暗底上。 */
    g.groundQuad([-14,0,3],[14,0,3],[14,0,-rangeM-14],[-14,0,-rangeM-14],
           rgba("#D6DADD", 1));
    /* 可見地面多邊形（原生幾何）亮區：原生環在
       nativeVisiblePolygon 固定驗證至 6m，重建直接以
       detectM 封頂 */
    var nativeVis = nativeVisiblePolygon(p);
    var vis = nativeVis && !nativeVis.invalid ? nativeVis :
      nativeVis ? null : groundVisiblePolygon(p, detectM);
    var ring = null;
    if (vis && vis.ring) ring = vis.ring;
    else if (vis) ring = vis.left.map(function (pt) { return [pt.lat, pt.dist]; })
      .concat(vis.right.slice().reverse().map(function (pt) {
        return [pt.lat, pt.dist]; }));
    if (ring && ring.length >= 3) {
      /* paired-row strip 逐列 quad；列不一致退耳切，
         凹環不溢出盲區（舊 fan 會填滿缺口假稱可見）。 */
      var strip = visibleStripQuads(vis);
      if (strip) {
        strip.forEach(function (q) {
          g.groundQuad([q[0][0],0.012,-q[0][1]],
            [q[1][0],0.012,-q[1][1]], [q[2][0],0.012,-q[2][1]],
            [q[3][0],0.012,-q[3][1]], rgba("#D6DADD", 1));
        });
      } else {
        triangulatePolygon(ring).forEach(function (tri) {
          g.groundTri([tri[0][0],0.012,-tri[0][1]],
            [tri[1][0],0.012,-tri[1][1]],
            [tri[2][0],0.012,-tri[2][1]], rgba("#D6DADD", 1));
        });
      }
    }
    var bluePolys = [], corridorDegradedShown = false;
    var runRings3 = vis ? visibleRunRings(vis) : null;
    /* 半透明地面疊層依堆疊序發射（y 由低到高）：路面 0.018 →
       近盲區 0.02 → 藍帶 0.025 → 不確定帶 0.035（障礙迴圈）。
       渲染時 groundFx 關深度寫入、保留深度測試：疊層彼此
       依序混色（路面透藍帶可見），仍被不透明障礙盒遮擋。 */
    /* 車行路面多邊形（障礙層之下）：瀝青色半透明，
       6m 外淡化；朝向轉動由原生逐幀重投影座標即時跟隨。 */
    var road = roadAheadOf(p);
    var roadDrawn = false;
    if (p.isRunning && road && rangeM > 6) {
      road.segments.slice(0, 24).forEach(function (poly) {
        /* 先真裁剪到顯示範圍 lat ±3.8、fwd [-0.5,rangeM]
           （同 2D/PiP clipRoadPoly）：舊法直接耳切原多邊形，
           lat ±10 的遠角在 3D 畫出畫面外大片假路面；任一點
           畸形整段回 [] 只跳該段。再以 fwd=6 切成近/遠兩塊
           分別上 alpha：舊法逐三角形看任一頂點 >6 整塊淡化，
           淡化邊界沿三角形對角線斜切、不是 6m 線。 */
        var clipped = clipRoadPoly(poly, rangeM);
        if (clipped.length < 3) return;
        roadDrawn = true;
        [[clipPolygonToRect(clipped, -3.8, 3.8, -0.5, 6), 0.62],
         [clipPolygonToRect(clipped, -3.8, 3.8, 6, rangeM), 0.38]
        ].forEach(function (part) {
          /* 凹多邊形耳切三角化（第20項）：舊 fan 以 poly[0]
             為扇心，area 凹口（路口缺角/凸出最近邊）會被
             三角形溢出填滿、畫出路面外假覆蓋。耳切找不到
             耳（退化環）就少畫，不溢出。 */
          triangulatePolygon(part[0]).forEach(function (pts) {
            groundFx.groundTri([pts[0][0],0.018,-pts[0][1]],
                  [pts[1][0],0.018,-pts[1][1]],
                  [pts[2][0],0.018,-pts[2][1]],
                  rgba("#4A5058", part[1]));
          });
        });
        /* 路緣分級線（roadEdgesOf）：近邊深粗、遠邊淡細，
           地面 quad 寬度以公尺計、y 高於藍帶不被蓋。 */
        roadEdgesOf(clipped, rangeM).forEach(function (e) {
          var gde = ROAD_EDGE_GRADES[e.grade];
          var dx = e.b[0] - e.a[0], dy = e.b[1] - e.a[1];
          var len = Math.hypot(dx, dy) || 1;
          var nx = -dy / len * gde.widthM / 2;
          var ny = dx / len * gde.widthM / 2;
          lines.groundQuad(
            [e.a[0] + nx, 0.045, -(e.a[1] + ny)],
            [e.b[0] + nx, 0.045, -(e.b[1] + ny)],
            [e.b[0] - nx, 0.045, -(e.b[1] - ny)],
            [e.a[0] - nx, 0.045, -(e.a[1] - ny)],
            rgba(gde.hex, gde.alpha));
        });
      });
      /* 6m 視覺上限琥珀線 */
      lines.quad([-3.4,0.04,-6],[3.4,0.04,-6],
                 [3.4,0.06,-6],[-3.4,0.06,-6],
                 rgba("#D99A2B", 0.95));
    }
    if (ring && ring.length >= 3) {
      /* 近盲區（路面之上、藍帶之下）：盲區扇形染色蓋路面，
         不再靠深度寫入把路面整片擋掉 */
      if (vis.nearD > 0.3 && vis.left && vis.right)
        groundFx.groundTri([0,0.02,0],
              [vis.left[0].lat,0.02,-vis.left[0].dist],
              [vis.right[0].lat,0.02,-vis.right[0].dist],
              rgba("#E8D9B0", 0.85));
      /* 通道帶（Q2 共識第12項）：coverageReady 才畫
         實心藍（DTO 欄或 PiP 鏡像＋多邊形複驗，見
         coverageReadyOf）；降級時灰色斜紋/虛線走廊
         ＋圖例「走廊未全覆蓋」，不畫實心藍假稱全
         覆蓋。走廊逐 run 與可見區求交（第4項），
         封頂 detectM，近盲區/未覆蓋區不塗。 */
      bluePolys = corridorPolysOf(vis, corridorHalf,
                                  detectM);
      if (coverageReadyOf(p, vis)) {
        bluePolys.forEach(function (poly) {
          triangulatePolygon(poly).forEach(function (tri) {
            groundFx.groundTri(
              [tri[0][0],0.025,-tri[0][1]],
              [tri[1][0],0.025,-tri[1][1]],
              [tri[2][0],0.025,-tri[2][1]],
              rgba("#9CC4E8", 0.55));
          });
        });
      } else if (p.isRunning && p.gateReady &&
                 bluePolys.length) {
        corridorDegradedShown = true;
        bluePolys.forEach(function (poly) {
          triangulatePolygon(poly).forEach(function (tri) {
            groundFx.groundTri(
              [tri[0][0],0.025,-tri[0][1]],
              [tri[1][0],0.025,-tri[1][1]],
              [tri[2][0],0.025,-tri[2][1]],
              rgba("#8A939E", 0.35));
          });
          /* 斜紋：走廊內每 0.6m 一道斜線段，裁在
             交集多邊形內（兩端 pointInPolygon 才畫）。 */
          for (var hd = 0.3; hd < detectM; hd += 0.6) {
            var hx0 = -corridorHalf, hx1 = corridorHalf;
            if (pointInPolygon(hx0, hd, poly) &&
                pointInPolygon(hx1, hd + 0.3, poly))
              lines.groundQuad(
                [hx0, 0.032, -hd], [hx1, 0.032, -(hd + 0.3)],
                [hx1, 0.032, -(hd + 0.34)],
                [hx0, 0.032, -(hd + 0.04)],
                rgba("#5A646E", 0.8));
          }
        });
        bluePolys = [];
      } else {
        bluePolys = [];
      }
    }
    /* 距離圈 3/6m：3D 地面圓弧線（不超封頂），且逐段裁到
       可見環內（同 2D ctx.clip 語意）：舊法只要 ring 存在
       就畫滿 ±70°，弧線穿進近盲區/左右未覆蓋暗區，暗示
       該處也在偵測範圍。2° 細分、兩端都在環內才畫該段
       （保守，邊界段寧可缺一小段不溢出）。 */
    [3, 6].forEach(function (d) {
      if (d > detectM || !ring) return;
      var prev = null, prevIn = false;
      for (var a = -70; a <= 70; a += 2) {
        var rad = a * Math.PI / 180;
        var lat = Math.sin(rad) * d, fwd = Math.cos(rad) * d;
        var pt = [lat, 0.03, -fwd];
        var inside = runRings3 ? runRings3.some(function (rr) {
          return pointInPolygon(lat, fwd - 0.01, rr);
        }) : pointInPolygon(lat, fwd - 0.01, ring);  // 6m 弧頂在環邊界，內縮 1cm 判；逐 run 不跨 gap
        if (prev && prevIn && inside) lines.quad(
          [prev[0],0.03,prev[2]],[pt[0],0.03,pt[2]],
          [pt[0],0.045,pt[2]],[prev[0],0.045,prev[2]],
          rgba("#5A6B7A", 0.9));
        prev = pt; prevIn = inside;
      }
    });
    /* 障礙物：路人用 3D 路人模型，其他用三軸薄盒
       （thinBoxDims：實測寬×封頂高×薄深，近面錨定
       dist，地面半透明帶 = 安全半寬不確定性） */
    var obstacles = p.isRunning ? (p.obstacles || []) : [];
    var target = pickDisplayTarget(p);
    var labelPts = [];
    obstacles.forEach(function (o) {
      var dims = thinBoxDims(o), lat, dist;
      /* 牆面（heightM 非空）：寬×高 = planeExtent 實測
         （高封頂 3m），同空間比例畫薄板；位置用實際
         dist/lat，不走 tooClose 的 0.9m 近似。 */
      var isWall = isNum(o.heightM);
      /* 障礙封頂 detectM（≤6m）：>6m 只在封頂邊緣作
         標記（標籤「>6m ↑」），不推到實際 9.4m 等位置；
         lat 由 bearing 推算時用封頂後 dist，不用原始
         o.dist 放大橫向位置。 */
      if (isWall && o.dist != null) {
        dist = clamp(o.dist, 0.3, detectM);
        lat = o.lat == null ? 0 : o.lat;
      } else if (o.tooClose) {
        var br = clamp(o.bearing || 0, -60, 60) * Math.PI / 180;
        lat = Math.sin(br) * 0.9; dist = Math.cos(br) * 0.9;
      } else if (o.dist == null) {
        var a2 = clamp((o.bearing || 0) * Math.PI / 180, -1.05, 1.05);
        lat = Math.sin(a2) * detectM; dist = Math.cos(a2) * detectM;
      } else {
        dist = Math.min(o.dist, detectM);
        lat = o.lat == null ?
          Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180) * dist : o.lat;
      }
      /* 橫向 clamp（第26項後半）：lat 可達 ±20，舊法直接
         clamp 到 ±3.4 再以原寬（牆 8m/安全帶半寬 3.4m）
         畫實心盒，界外障礙被拉進畫面甚至蓋到走廊藍帶，
         冒充走廊內障礙。改記 rawLat/offSide：界外只在
         ±3.4 邊緣畫窄半透明標記＋側邊箭頭標籤（見下），
         不畫安全帶、不以原寬侵入走廊。未知距離方位 60°
         的 lat=sin60°×6≈5.2 同走此路。 */
      var rawLat = lat;
      var offSide = Math.abs(rawLat) > 3.4;
      lat = clamp(rawLat, -3.4, 3.4);
      var hex = !p.gateReady ? "#BFC6CD" :
        o.level === "danger" ? "#C2452D" :
        o.level === "caution" ? "#D99A2B" :
        ds.green ? "#2E9E57" : "#8A939E";
      /* 近面錨定：盒中心前移 d/2，近面落在 dist 平面
         （dist 是近面距離，不是盒中心）。封頂邊緣標記
         （dist 未知或 >detectM）把整盒＋地面帶移進
         detectM 內（遠面貼界）；≤detectM 的真障礙近面
         不移位，但盒深在 detectM 平面截斷——舊法只收
         edgeMarker，dist=5.8 的車（d=0.55）盒遠面與
         地面帶仍伸到 6.35m 進未偵測區。dist 恰在界上
         保留 2cm 薄片貼界內，不畫零深消失。 */
      var edgeMarker = !o.tooClose &&
        (o.dist == null || o.dist > detectM);
      var depthEff = edgeMarker ? dims.d :
        clamp(detectM - dist, 0.02, dims.d);
      var centerDist = edgeMarker ?
        Math.min(dist + dims.d / 2, detectM - dims.d / 2) :
        Math.min(dist + depthEff / 2, detectM - depthEff / 2);
      var bandNear = edgeMarker ? centerDist - dims.d / 2 :
        Math.min(dist, detectM - depthEff);
      var bandFar = edgeMarker ? centerDist + dims.d / 2 :
        Math.min(dist + depthEff, detectM);
      /* 佔位標記（第26項後半）：未知距離/>cap/界外側邊的
         位置是邊緣佔位、不是量測定位，舊法與真障礙同樣
         實心不透明，誤讀為該處真有近/遠障礙。改半透明
         （alpha 0.35）＋不畫地面安全帶（帶畫在佔位座標
         同樣假定位）；界外再收窄盒寬，clamp 後不侵走廊。 */
      var placeholder = edgeMarker || offSide;
      var boxW = offSide ? Math.min(dims.w, 0.45) : dims.w;
      var boxAlpha = placeholder ? 0.35 : 1;
      /* 地面半透明不確定帶：半寬 safetyHalf（安全
         半寬），無安全資訊退盒寬一半；widthTruncated
         時透明度更低（真寬超出帶外未知）。 */
      var bandHalf = dims.safetyHalf != null ?
        dims.safetyHalf : dims.w / 2;
      /* 佔位標記不畫帶（假定位）；真障礙帶已封頂 cap */
      if (!placeholder && bandFar > bandNear)
        groundFx.groundQuad([lat-bandHalf,0.035,-bandNear],
               [lat+bandHalf,0.035,-bandNear],
               [lat+bandHalf,0.035,-bandFar],
               [lat-bandHalf,0.035,-bandFar],
               rgba("#3A4652", o.widthTruncated ? 0.14 : 0.28));
      var height = dims.h;
      /* 佔位半透明盒走 groundFx（關深度寫入、路面/藍帶
         之後）：放不透明層 g 會寫深度，擋掉其下路面
         疊層，半透明也透不出路面。 */
      var boxGeo = placeholder ? groundFx : g;
      if (o.superClass === "person" && !isWall) {
        /* 3D 路人模型：雙腿 + 軀幹 + 頭，高固定 1.7m，
           寬封頂 0.6m（thinBoxDims）；各部深同受
           depthEff 截斷，遠面不越 detectM */
        var pw = boxW;
        boxGeo.box(lat - pw * 0.24, 0, -centerDist, pw * 0.33, 0.8,
              Math.min(0.18, depthEff), rgba(hex, boxAlpha));
        boxGeo.box(lat + pw * 0.24, 0, -centerDist, pw * 0.33, 0.8,
              Math.min(0.18, depthEff), rgba(hex, boxAlpha));
        boxGeo.box(lat, 0.8, -centerDist, pw, 0.6,
              Math.min(0.24, depthEff), rgba(hex, boxAlpha));
        boxGeo.box(lat, 1.42, -centerDist, Math.min(0.26, pw), 0.28,
              Math.min(0.26, depthEff), rgba(hex, boxAlpha));
      } else {
        /* 三軸薄盒：實測寬（界外收窄）× 封頂高 × 截斷薄深 */
        boxGeo.box(lat, 0, -centerDist, boxW, dims.h, depthEff,
              rgba(hex, boxAlpha));
      }
      if (o === target && p.gateReady) {
        /* 目標框遠緣同封頂：界邊標記不再 +0.03 越界 */
        var e = boxW / 2 + 0.03,
            ez = Math.min(dims.d / 2 + 0.03, detectM - centerDist);
        [[-e,-ez],[e,-ez],[e,ez],[-e,ez]].forEach(function (c, idx, arr) {
          var n = arr[(idx + 1) % 4];
          lines.quad([lat+c[0],height+0.02,-centerDist+c[1]],
                     [lat+n[0],height+0.02,-centerDist+n[1]],
                     [lat+n[0],height+0.07,-centerDist+n[1]],
                     [lat+c[0],height+0.07,-centerDist+c[1]], rgba("#111113", 1));
        });
      }
      var top = project(lat, height, -centerDist);
      o._bevX = top ? top[0] : w / 2;
      o._bevY = top ? top[1] : h / 2;
      labelPts.push({ o: o, lat: lat, dist: centerDist,
                      size: height, offSide: offSide,
                      rawLat: rawLat });
    });
    /* PDR 幽靈（display-only）：半透明灰藍盒，alpha
       上限 0.45×weight，恆非 target、恆不用等級色；
       身後只在原點後方畫 chevron 標記。 */
    var ghosts = p.isRunning ? (p.retainedGhosts || []) : [];
    ghosts.forEach(function (gh) {
      var alpha = 0.45 * clamp(gh.weight || 0, 0, 1);
      if (alpha <= 0.01) return;
      if (gh.behind) {
        var bx = clamp(gh.latM || 0, -2, 2);
        groundFx.groundQuad([bx-0.18,0.06,0.55],[bx+0.18,0.06,0.55],
          [bx,0.06,0.95],[bx,0.06,0.95],
          rgba("#5A6B7A", alpha));
        return;
      }
      var gd = clamp(gh.distM, 0.3, detectM);
      var gl2 = clamp(gh.latM || 0, -3.4, 3.4);
      var gw = clamp(gh.widthM || 0.5, 0.2, 2);
      groundFx.box(gl2, 0, -gd, gw, 1.0, 0.25,
        rgba("#5A6B7A", alpha));
      labelPts.push({ o: { label: "記憶",
          dist: gd, distText: "記憶 " +
          Math.round(gh.ageSeconds || 0) + "s",
          _ghost: true },
        lat: gl2, dist: gd, size: 1.0,
        offSide: false, rawLat: gl2 });
    });
    /* 自己：平面原點標記（貼地面圓點，無 3D 行人） */
    [[0.22, "#C8CCCF", 0.04], [0.15, "#2B2F36", 0.05]].forEach(function (disc) {
      var r = disc[0], col = rgba(disc[1], 1), y = disc[2];
      for (var k = 0; k < 24; k++) {
        var a0 = k / 24 * 2 * Math.PI, a1 = (k + 1) / 24 * 2 * Math.PI;
        g.groundTri([0, y, 0],
              [Math.cos(a0) * r, y, Math.sin(a0) * r],
              [Math.cos(a1) * r, y, Math.sin(a1) * r], col);
      }
    });
    /* 渲染 */
    var bg = hexRGB("#C8CCCF");
    gl.clearColor(bg[0], bg[1], bg[2], 1);
    gl.enable(gl.DEPTH_TEST);
    gl.enable(gl.BLEND);
    gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    gl.useProgram(glProg.prog);
    gl.uniformMatrix4fv(glProg.uMVP, false, mvp);
    function drawGeo(geo) {
      if (!geo.v.length) return;
      gl.bindBuffer(gl.ARRAY_BUFFER, glBuf);
      gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(geo.v),
                    gl.DYNAMIC_DRAW);
      var stride = 10 * 4;
      gl.enableVertexAttribArray(glProg.aPos);
      gl.vertexAttribPointer(glProg.aPos, 3, gl.FLOAT, false, stride, 0);
      gl.enableVertexAttribArray(glProg.aNorm);
      gl.vertexAttribPointer(glProg.aNorm, 3, gl.FLOAT, false, stride, 12);
      gl.enableVertexAttribArray(glProg.aCol);
      gl.vertexAttribPointer(glProg.aCol, 4, gl.FLOAT, false, stride, 24);
      gl.drawArrays(gl.TRIANGLES, 0, geo.v.length / 10);
    }
    /* 不透明層先畫並寫深度；半透明疊層與線條後畫、只做深度
       測試不寫入——藍帶不再擋掉其下路面，疊層仍被障礙盒遮擋 */
    drawGeo(g);
    gl.depthMask(false);
    drawGeo(groundFx); drawGeo(lines);
    gl.depthMask(true);
    /* 2D overlay：只放文字標籤（角度/距離/圖例），幾何全在 WebGL */
    var ctx = bctx;
    var os = fitCanvas(bev);
    ctx.setTransform(os.dpr, 0, 0, os.dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    ctx.textBaseline = "middle";
    ctx.textAlign = "left";
    /* 傾角只畫 DOM 版（tiltOverlay，Q2 共識第11項）：
       canvas 不再雙繪角度膠囊；DOM 實測 rect 登記
       避讓。未偵測 overlay 隱藏、不顯示角度。 */
    var tiltRect3 = tiltChipRect(w, h);
    var aw = tiltRect3 ? tiltRect3.w : 0;
    /* 車路膠囊矩形先算（畫在 pill 前一層，見尾段）：上限
       標籤與 pill 位置都避讓它。y=72 在步速膠囊（底約
       68.5）下方；不精確時 rangeM=6 仍顯示降級狀態。 */
    var capsuleRect = (p.isRunning &&
        roadStatusVisible(roadAheadOf(p), rangeM)) ?
      roadCapsuleRect(ctx, w, roadAheadOf(p)) : null;
    /* 標籤避讓登記（第26項後半）：固定元素先 reserve，
       障礙/側牆標籤再逐一 placeLabelCenter。 */
    var placedLabels = [];
    if (tiltRect3) reserveLabelRect(placedLabels,
      tiltRect3.x, tiltRect3.y, tiltRect3.w, tiltRect3.h);
    var chipRect3 = speedChipRect(w, h);
    if (chipRect3) reserveLabelRect(placedLabels,
      chipRect3.x, chipRect3.y, chipRect3.w, chipRect3.h);
    var fpsRect3 = modelFpsChipRect(w, h);
    if (fpsRect3) reserveLabelRect(placedLabels,
      fpsRect3.x, fpsRect3.y, fpsRect3.w, fpsRect3.h);
    if (capsuleRect) reserveLabelRect(placedLabels,
      capsuleRect.x, capsuleRect.y, capsuleRect.w, capsuleRect.h);
    var roadLegendRect3 = (p.isRunning && road &&
        (roadDrawn || capsuleRect)) ?
      roadLegendRect(ctx, w, h, road, roadDrawn) : null;
    if (roadLegendRect3) reserveLabelRect(placedLabels,
      roadLegendRect3.x, roadLegendRect3.y,
      roadLegendRect3.w, roadLegendRect3.h, 9);
    if (p.isRunning) {
      ctx.font = "11px 'PingFang TC',sans-serif";
      /* 圖例依藍帶實際面積：藍帶消失不宣稱「藍帶
         60cm」；降級走廊明示「走廊未全覆蓋」。 */
      var blueArea3 = bluePolys.reduce(function (sum, poly) {
        return sum + polygonAreaAbs(poly);
      }, 0);
      var blueShown = blueArea3 > 0.05;
      var legendLines = ring && (!runRings3 || runRings3.length) ?
        [vis && vis.ring ? "亮區=可見·暗區=未覆蓋" :
           "亮區=可見（保守）·暗區=未覆蓋",
         blueShown ? "藍帶60cm" :
           corridorDegradedShown ? "走廊未全覆蓋" :
           "藍帶不可見"] :
        ["地面可見區未知", "不宣稱覆蓋"];
      var legendRect3 = drawTopLegend(ctx, w, 8, legendLines);
      if (legendRect3)
        reserveLabelRect(placedLabels, legendRect3.x,
          legendRect3.y, legendRect3.w, legendRect3.h, 9);
      if (ring) [3, 6].forEach(function (d) {
        if (d > detectM) return;
        /* 距離標籤同弧線裁剪：標籤點不在可見環內不標 */
        if (!(runRings3 ? runRings3.some(function (rr) {
              return pointInPolygon(0.15, d - 0.01, rr);
            }) : pointInPolygon(0.15, d - 0.01, ring)))
          return;
        var pt = project(0.15, 0, -d);
        if (pt) { ctx.font = "12px 'PingFang TC',sans-serif";
          ctx.fillStyle = "rgba(50,62,74,.95)";
          ctx.fillText(d + "m", pt[0], pt[1]);
          reserveLabelRect(placedLabels, pt[0], pt[1] - 7, 30, 14); }
      });
      if (roadAheadOf(p) && rangeM > 6) {
        var rp = project(0, 0, -6);
        if (rp) { ctx.font = "700 11px 'PingFang TC',sans-serif";
          ctx.fillStyle = "rgba(140,90,10,.98)"; ctx.textAlign = "center";
          /* BEV 高 340–440 時 6m 投影 y≈81–105，標籤置中
             長文字與左上車路膠囊（y72–94）重疊被蓋：有膠囊
             時標籤移到琥珀線下方且不低於膠囊底+10；無膠囊
             維持線上方。 */
          var capLabelY = capsuleRect ?
            Math.max(rp[1] + 14, capsuleRect.y + capsuleRect.h + 10) :
            Math.max(46, rp[1] - 8);
          ctx.fillText("視覺偵測上限 6m · 6–10m 未偵測，不代表安全",
                       w / 2, capLabelY);
          var capTw = measureTextWidth(ctx, 
            "視覺偵測上限 6m · 6–10m 未偵測，不代表安全");
          reserveLabelRect(placedLabels, w / 2 - capTw / 2,
                           capLabelY - 8, capTw, 16);
          ctx.textAlign = "left"; }
      }
      if (ring && vis.nearD > 0.3 && isNum(p.blindZoneM)) {
        var bp = project(0.55, 0, -Math.max(0.4, vis.nearD));
        if (bp) { ctx.font = "700 11.5px 'PingFang TC',sans-serif";
          ctx.fillStyle = "rgba(124,85,20,.95)"; ctx.textAlign = "center";
          var blindText = "近盲區約 " +
            p.blindZoneM.toFixed(1) + "m";
          ctx.fillText(blindText, bp[0], bp[1]);
          var blindTw = measureTextWidth(ctx, blindText);
          reserveLabelRect(placedLabels, bp[0] - blindTw / 2,
                           bp[1] - 8, blindTw, 16);
          ctx.textAlign = "left"; }
      }
    } else {
      ctx.fillStyle = "rgba(60,70,80,.95)";
      ctx.font = "700 13px 'PingFang TC',sans-serif";
      ctx.textAlign = "center";
      ctx.fillText("未偵測 · 前方未知", w / 2, 24);
      ctx.textAlign = "left";
    }
    /* 目標 pill 矩形先算（畫仍在最頂層）：標籤避讓要
       先 reserve，否則障礙標籤畫在 pill 下被蓋。 */
    var pillRect3 = null;
    if (target && p.gateReady && p.isRunning) {
      var pillText = verifiedDistText(target);
      ctx.font = "700 " + (14 * dtScale()) +
        "px 'PingFang TC','Microsoft JhengHei',sans-serif";
      while (measureTextWidth(ctx, pillText) > w - 24 &&
             pillText.length > 4)
        pillText = pillText.slice(0, -2) + "…";
      var ppw = Math.min(measureTextWidth(ctx, pillText) + 16 * dtScale(),
                         w - 8), pph = 24 * dtScale();
      var ppx = clamp((target._bevX || w / 2) - ppw / 2, 4,
                      Math.max(4, w - ppw - 4));
      var ppy = clamp((target._bevY || h / 2) - pph - 12, 44,
                      Math.max(44, h - pph - 4));
      var pavoided = avoidOverlap(ppx, ppy, ppw, pph,
                                  capsuleRect, w, h);
      pillRect3 = { x: pavoided[0], y: pavoided[1],
                    w: ppw, h: pph, text: pillText };
      reserveLabelRect(placedLabels, pillRect3.x, pillRect3.y,
                       pillRect3.w, pillRect3.h);
    }
    /* 低價值圖例先畫讓位：danger 標籤可蓋圖例，不被
       推離障礙（reserve prio 9）。 */
    if (roadLegendRect3)
      drawRoadLegend(ctx, w, h, road, roadDrawn,
                     roadLegendRect3);
    /* 障礙標籤避讓（第26項後半）：依優先序放置；左右
       未知與 depthUnknown「?」舊法同點互蓋，合併一行；
       界外側邊加箭頭，明示標記在邊緣、真位置在界外。 */
    labelPts.slice().sort(function (a, b) {
      return obstacleLabelPriority(a.o, target) -
             obstacleLabelPriority(b.o, target);
    }).forEach(function (lp) {
      var o = lp.o, pt = project(lp.lat, lp.size, -lp.dist);
      if (!pt) return;
      var primary = null, secondary = null;
      if (o._ghost) primary = o.distText;
      else if (o.dist == null) primary = "距離未知";
      else if (o.dist > detectM)
        /* rangeM=10 時標籤仍是 >6m（封頂邊緣標記） */
        primary = ">" + detectM + "m ↑";
      if (lp.offSide) {
        var arrow = lp.rawLat < 0 ? "←" : "→";
        primary = primary ?
          (lp.rawLat < 0 ? arrow + " " + primary
                         : primary + " " + arrow) :
          (lp.rawLat < 0 ? "←側邊" : "側邊→");
      }
      if (o.lat == null && o.dist != null) secondary = "左右未知";
      if (o.depthUnknown)
        secondary = secondary ? secondary + " ?" : "?";
      [[primary, pt[1] - 14,
        o.dist == null ? "700 13px sans-serif"
                       : "700 11px sans-serif"],
       [secondary, pt[1] + 16, "700 11px sans-serif"]
      ].forEach(function (entry) {
        if (!entry[0]) return;
        ctx.font = entry[2];
        var tw = measureTextWidth(ctx, entry[0]);
        var pos = placeLabelCenter(placedLabels, pt[0],
                                   entry[1], tw, 14, w, h,
                                   obstacleLabelPriority(o, target));
        ctx.fillStyle = "#333"; ctx.textAlign = "center";
        ctx.fillText(entry[0], pos[0], pos[1]);
        ctx.textAlign = "left";
      });
    });
    /* 左右側牆細線（深度 RANSAC）：只有有牆那側畫，
       無牆側什麼都不畫；距離為參考值。 */
    if (p.isRunning && p.sideWalls) {
      [["left", -1, "左牆"], ["right", 1, "右牆"]].forEach(function (cfg) {
        var sd = p.sideWalls[cfg[0]];
        if (!sd || !sd.hasWall || !isNum(sd.distanceM)) return;
        var latW = cfg[1] * clamp(sd.distanceM, 0.1, 3.4);
        var aPt = project(latW, 0.03, -0.2);
        var bPt = project(latW, 0.03, -Math.min(rangeM, 3.2));
        if (!aPt || !bPt) return;
        var att3 = sideWallAttitude(p);
        ctx.strokeStyle = "rgba(43,94,140,.95)";
        ctx.lineWidth = 2;
        ctx.setLineDash(att3.dashed ? [6, 5] : []);
        ctx.beginPath(); ctx.moveTo(aPt[0], aPt[1]);
        ctx.lineTo(bPt[0], bPt[1]); ctx.stroke();
        ctx.setLineDash([]);
        var midPt = project(latW, 0.03, -1.6);
        if (midPt) {
          /* 姿態註記併入同一行＋標籤避讓（第26項後半）：
             舊法第二行固定 +13 與障礙標籤互蓋。 */
          var wallText3 = cfg[2] + " " +
            sd.distanceM.toFixed(1) + "m 參考" +
            (att3.note ? "·" + att3.note : "");
          ctx.font = "700 11.5px 'PingFang TC',sans-serif";
          var wallTw3 = measureTextWidth(ctx, wallText3);
          var wallCx3 = midPt[0] + (cfg[1] < 0 ?
            -4 - wallTw3 / 2 : 4 + wallTw3 / 2);
          var wallPos3 = placeLabelCenter(placedLabels,
            wallCx3, midPt[1], wallTw3, 14, w, h, 4);
          ctx.fillStyle = "rgba(43,94,140,.98)";
          ctx.textAlign = "center";
          ctx.fillText(wallText3, wallPos3[0], wallPos3[1]);
          ctx.textAlign = "left";
        }
      });
    }
    /* 統一圖層序（同 2D）：車路膠囊次頂、目標 pill 最頂；
       pill 位置先避讓膠囊矩形，不互蓋 */
    if (capsuleRect)
      drawRoadStatusCapsule(ctx, w, roadAheadOf(p), capsuleRect);
    if (pillRect3) {
      var text = pillRect3.text;
      ctx.font = "700 " + (14 * dtScale()) +
        "px 'PingFang TC','Microsoft JhengHei',sans-serif";
      var pw = pillRect3.w, ph = pillRect3.h;
      var px = pillRect3.x, py = pillRect3.y;
      ctx.fillStyle = obstacleDisplayColor(target, ds.green);
      ctx.beginPath();
      if (ctx.roundRect) ctx.roundRect(px, py, pw, ph, 9);
      else ctx.rect(px, py, pw, ph);
      ctx.fill();
      ctx.fillStyle = "#0a0e13"; ctx.textAlign = "center";
      ctx.fillText(text, px + pw / 2, py + ph / 2 + 0.5);
      ctx.textAlign = "left";
    }
    return true;
  }
  function drawBev(p) {
    try { if (drawBev3D(p)) return; } catch (e) {
      /* context lost 造成的例外不永久 latch：清資源
         等 restored 重 init；其餘例外才標失敗退 2D。 */
      if (glContextLost ||
          (gl3d && typeof gl3d.isContextLost === "function" &&
           gl3d.isContextLost()))
        handleGLContextLost(null);
      else gl3dFailed = true;
    }
    drawBev2D(p);
  }

  function drawBev2D(p) {
    var s = fitCanvas(bev), ctx = bctx, w = s.w, h = s.h;
    ctx.setTransform(s.dpr, 0, 0, s.dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    var rangeM = (p.bev && isNum(p.bev.rangeM)) ? p.bev.rangeM : BEV_RANGE;
    /* 同 3D：rangeM=10 只供車路比例尺，偵測宣稱封頂
       detectM=6m（可見地面/藍帶/障礙） */
    var detectM = Math.min(rangeM, DETECT_CAP_M);
    var corridorHalf = corridorHalfOf(p);  // 總寬 60cm 藍帶
    var egoX = w / 2, egoY = h - 30;
    var scale = Math.min(w / 7.6, Math.max(0, h - 56) / (rangeM + 0.6));
    if (!(scale > 0) || !isFinite(scale)) scale = 0.01;
    var R = detectM * scale;  // 封頂半徑，勿用 rangeM
    var ds = displayState(p);
    function toXY(lat, dist) {
      return [egoX + lat * scale, egoY - dist * scale];
    }
    /* 實際地面可見多邊形：原生優先（固定驗證至 6m）、
       保守重建次之（以 detectM 封頂）；
       算不出/閘門關/原生資料衝突 = 全暗不宣稱 */
    var nativeVis = nativeVisiblePolygon(p);
    var vis = nativeVis && !nativeVis.invalid ? nativeVis :
      nativeVis ? null : groundVisiblePolygon(p, detectM);
    /* 逐 run 可見區（Q2 共識第4項，2D 同步）：gap
       處不橋接亮區/藍帶/距離圈；run 環形狀不合退
       整環（耳切語意同 3D strip fallback）。 */
    var runRings2 = vis ? visibleRunRings(vis) : null;
    var visRing = null;
    if (vis && vis.ring) visRing = vis.ring;
    else if (vis) visRing = vis.left.map(function (pt) {
      return [pt.lat, pt.dist];
    }).concat(vis.right.slice().reverse().map(function (pt) {
      return [pt.lat, pt.dist];
    }));
    /* runRings2=[]（全孤立單列）不退整環橋接；
       null（列形狀不合）才退整環耳切語意。 */
    var visRunPolys = runRings2 ?
      (runRings2.length ? runRings2.map(function (ring) {
        return ring.map(function (pt) {
          return toXY(pt[0], pt[1]);
        });
      }) : null) : visRing ? [visRing.map(function (pt) {
        return toXY(pt[0], pt[1]);
      })] : null;
    var visPoly = visRunPolys ? visRunPolys[0] : null;
    function inVisRuns(lat, dist) {
      var rings = runRings2 ? runRings2 :
        visRing ? [visRing] : [];
      return rings.some(function (ring) {
        return pointInPolygon(lat, dist, ring);
      });
    }
    /* 走廊逐 run 交集＋覆蓋閘（同 3D 第12項）：
       coverageReady 才實心藍，降級灰斜紋走廊。 */
    var corridorPolys2 = corridorPolysOf(vis, corridorHalf,
                                         detectM);
    var blueReady2 = coverageReadyOf(p, vis);
    var bluePolys2 = blueReady2 ? corridorPolys2 : [];
    var corridorDegraded2 = !blueReady2 && p.isRunning &&
      p.gateReady && corridorPolys2.length > 0;
    var blueArea2 = bluePolys2.reduce(function (sum, poly) {
      return sum + polygonAreaAbs(poly);
    }, 0);
    /* 統一堆疊序（同 3D/PiP）：地面底/可見亮區 → 路面 →
       近盲區 → 藍帶 → 距離圈 → 不確定帶/障礙 → 側牆/標籤
       → 車路膠囊 → 目標 pill。舊 2D 路面畫在藍帶之後，
       路面蓋掉藍帶與盲區，與 3D 相反。 */
    ctx.fillStyle = "#C8CCCF"; ctx.fillRect(0, 0, w, h);
    ctx.fillStyle = "rgba(90,100,112,.42)";
    ctx.beginPath(); ctx.rect(0, 0, w, h);
    if (visRunPolys) visRunPolys.forEach(function (poly) {
      ctx.moveTo(poly[0][0], poly[0][1]);
      poly.slice(1).forEach(function (pt) {
        ctx.lineTo(pt[0], pt[1]);
      });
      ctx.closePath();
    });
    ctx.fill("evenodd");
    if (visRunPolys) visRunPolys.forEach(function (poly) {
      ctx.beginPath();
      ctx.moveTo(poly[0][0], poly[0][1]);
      poly.slice(1).forEach(function (pt) {
        ctx.lineTo(pt[0], pt[1]);
      });
      ctx.closePath();
      ctx.fillStyle = "rgba(200,203,208,.55)"; ctx.fill();
      ctx.strokeStyle = "rgba(90,105,120,.85)"; ctx.lineWidth = 2;
      ctx.stroke();
    });
    /* 車行路面（藍帶/盲區之下）：clipRoadPoly 真裁剪 ±3.8，
       fwd=6 切分近深遠淡（同 3D，不沿對角線淡化） */
    var road2 = roadAheadOf(p);
    var roadDrawn2 = false;
    if (p.isRunning && road2 && rangeM > 6) {
      road2.segments.slice(0, 24).forEach(function (poly) {
        var clipped = clipRoadPoly(poly, rangeM);
        if (clipped.length < 3) return;
        roadDrawn2 = true;
        [[clipPolygonToRect(clipped, -3.8, 3.8, -0.5, 6),
          "rgba(74,80,88,.45)"],
         [clipPolygonToRect(clipped, -3.8, 3.8, 6, rangeM),
          "rgba(74,80,88,.28)"]].forEach(function (part) {
          if (part[0].length < 3) return;
          ctx.beginPath();
          part[0].forEach(function (q, qi) {
            var xy = toXY(q[0], q[1]);
            if (qi === 0) ctx.moveTo(xy[0], xy[1]);
            else ctx.lineTo(xy[0], xy[1]);
          });
          ctx.closePath();
          ctx.fillStyle = part[1]; ctx.fill();
        });
        /* 路緣分級（roadEdgesOf，同 3D/PiP）：近邊深色
           粗實線、遠邊淡色細虛線，不再整圈同色。 */
        roadEdgesOf(clipped, rangeM).forEach(function (e) {
          var gde = ROAD_EDGE_GRADES[e.grade];
          var c = hexRGB(gde.hex);
          ctx.strokeStyle = "rgba(" + Math.round(c[0] * 255) +
            "," + Math.round(c[1] * 255) + "," +
            Math.round(c[2] * 255) + "," + gde.alpha + ")";
          ctx.lineWidth = gde.px;
          ctx.lineCap = "butt";  // 接縫不疊 alpha
          ctx.setLineDash(gde.dash);
          var xyA = toXY(e.a[0], e.a[1]);
          var xyB = toXY(e.b[0], e.b[1]);
          ctx.beginPath();
          ctx.moveTo(xyA[0], xyA[1]);
          ctx.lineTo(xyB[0], xyB[1]);
          ctx.stroke(); ctx.setLineDash([]);
        });
      });
    }
    /* 近盲區扇形（路面之上、藍帶之下；roll 時不對稱） */
    var blindLabelPt = null;
    if (visPoly && vis.nearD > 0.3) {
      var nl = toXY(vis.left[0].lat, vis.left[0].dist);
      var nr = toXY(vis.right[0].lat, vis.right[0].dist);
      ctx.beginPath(); ctx.moveTo(egoX, egoY);
      ctx.lineTo(nl[0], nl[1]); ctx.lineTo(nr[0], nr[1]);
      ctx.closePath();
      ctx.fillStyle = p.blindZoneM > 1.2 ?
        "rgba(242,201,122,.45)" : "rgba(160,170,180,.30)";
      ctx.fill();
      ctx.strokeStyle = "rgba(180,121,31,.55)"; ctx.lineWidth = 1;
      ctx.setLineDash([4, 4]); ctx.stroke(); ctx.setLineDash([]);
      blindLabelPt = [egoX + 64,
        Math.min(egoY - 16, (nl[1] + nr[1]) / 2 + 12)];
    }
    /* 通道帶與距離圈逐 run 裁在可見區內（第4項），
       不跨 gap、不暗示區外有覆蓋。實心藍只給
       coverageReady（第12項）；降級灰色斜紋＋虛線
       邊走廊，圖例「走廊未全覆蓋」。 */
    (visRunPolys || []).forEach(function (poly) {
      ctx.save();
      ctx.beginPath();
      ctx.moveTo(poly[0][0], poly[0][1]);
      poly.slice(1).forEach(function (pt) {
        ctx.lineTo(pt[0], pt[1]);
      });
      ctx.closePath(); ctx.clip();
      if (blueReady2) {
        ctx.fillStyle = "rgba(110,170,225,.30)";
        ctx.fillRect(egoX - corridorHalf * scale, egoY - R,
          corridorHalf * 2 * scale, R);
        ctx.strokeStyle = "rgba(70,110,150,.85)";
      } else if (corridorDegraded2) {
        ctx.fillStyle = "rgba(138,147,158,.30)";
        ctx.fillRect(egoX - corridorHalf * scale, egoY - R,
          corridorHalf * 2 * scale, R);
        /* 斜紋裁在走廊矩形內 */
        ctx.save();
        ctx.beginPath();
        ctx.rect(egoX - corridorHalf * scale, egoY - R,
          corridorHalf * 2 * scale, R);
        ctx.clip();
        ctx.strokeStyle = "rgba(90,100,110,.75)";
        ctx.lineWidth = 1.2; ctx.setLineDash([]);
        for (var hy = egoY - R - corridorHalf * scale;
             hy < egoY; hy += 10) {
          ctx.beginPath();
          ctx.moveTo(egoX - corridorHalf * scale, hy);
          ctx.lineTo(egoX + corridorHalf * scale,
                     hy + corridorHalf * 2 * scale);
          ctx.stroke();
        }
        ctx.restore();
        ctx.strokeStyle = "rgba(90,100,110,.9)";
      }
      if (blueReady2 || corridorDegraded2) {
        ctx.lineWidth = 1.6; ctx.setLineDash([5, 5]);
        [-corridorHalf, corridorHalf].forEach(function (lat) {
          ctx.beginPath();
          ctx.moveTo(egoX + lat * scale, egoY);
          ctx.lineTo(egoX + lat * scale, egoY - R);
          ctx.stroke();
        });
        ctx.setLineDash([]);
      }
      [3, 6].forEach(function (d) {
        if (d > detectM) return;
        ctx.strokeStyle = "rgba(80,95,110,.70)";
        ctx.lineWidth = 1.4;
        ctx.beginPath();
        ctx.arc(egoX, egoY, d * scale, Math.PI, 2 * Math.PI);
        ctx.stroke();
      });
      ctx.restore();
    });
    var blindTw2 = 0;
    if (blindLabelPt && isNum(p.blindZoneM)) {
      ctx.fillStyle = "rgba(124,85,20,.95)";
      ctx.font = "700 11.5px 'PingFang TC',sans-serif";
      ctx.textAlign = "center"; ctx.textBaseline = "middle";
      var blindText2 = "近盲區約 " + p.blindZoneM.toFixed(1) + "m";
      blindTw2 = measureTextWidth(ctx, blindText2);
      ctx.fillText(blindText2, blindLabelPt[0], blindLabelPt[1]);
      ctx.textAlign = "left";
    }
    if (p.isRunning && road2 && rangeM > 6) {
      ctx.strokeStyle = "#D99A2B"; ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.moveTo(egoX - 3.4 * scale, egoY - 6 * scale);
      ctx.lineTo(egoX + 3.4 * scale, egoY - 6 * scale); ctx.stroke();
      ctx.fillStyle = "rgba(140,90,10,.98)";
      ctx.font = "700 11px 'PingFang TC',sans-serif";
      ctx.textAlign = "center";
      ctx.fillText("視覺偵測上限 6m · 6–10m 未偵測",
                   egoX, egoY - 6 * scale - 8);
      ctx.textAlign = "left";
    }
    /* 傾角只畫 DOM 版（第11項）：canvas 不雙繪，
       DOM 實測 rect 登記避讓；未偵測不顯示。 */
    var angleRect2 = tiltChipRect(w, h);
    if (p.isRunning) {
      ctx.fillStyle = "rgba(50,62,74,.95)";
      ctx.font = "12px 'PingFang TC',sans-serif";
      ctx.textAlign = "left"; ctx.textBaseline = "middle";
      if (visRing) [3, 6].forEach(function (d) {
        /* 距離標籤同弧線裁剪：不在可見 run 內不標 */
        if (d <= detectM && inVisRuns(0.15, d - 0.01))
          ctx.fillText(d + "m", egoX + 6, egoY - d * scale);
      });
      /* 圖例依藍帶實際面積；降級走廊明示未全覆蓋。
         兩行右欄同 3D（drawTopLegend 右欄約束）。 */
      drawTopLegend(ctx, w, 6, visPoly ?
        [vis && vis.ring ? "亮區=可見·暗區=未覆蓋" :
           "亮區=可見（保守）·暗區=未覆蓋",
         blueArea2 > 0.05 ? "藍帶60cm" :
           corridorDegraded2 ? "走廊未全覆蓋" :
           "藍帶不可見"] :
        ["地面可見區未知", "不宣稱覆蓋"]);
    }
    if (!p.isRunning) { ctx.fillStyle="rgba(60,70,80,.95)"; ctx.font="700 13px 'PingFang TC',sans-serif"; ctx.textAlign="center"; ctx.fillText("未偵測 · 前方未知", egoX, 24); ctx.textAlign="left"; }
    /* 三軸薄盒 2D 投影（與 3D 同表 thinBoxDims）：
       寬/高 = 實測寬×封頂高（公尺×雷達比例），斜移
       只反映薄深 d；地面半透明帶 = 安全半寬。 */
    /* placeholder=佔位標記（未知距離/>cap/界外側邊，
       第26項後半）：半透明＋虛線框＋不畫安全帶/影子，
       不與真定位障礙同樣實心；offSide 再收窄盒寬，
       橫向 clamp 後不以原寬侵入走廊。 */
    function drawThinBox2D(cx, cy, o, isTarget, placeholder, offSide) {
      var dims = thinBoxDims(o);
      var wpx = clamp(dims.w * scale, 10, w - 16);
      if (offSide) wpx = Math.min(wpx, 18);
      var hpx = clamp(dims.h * scale, 10, h * 0.6);
      /* 盒深斜移同受 6m 線截斷（同 3D depthEff）：盒
         遠面底緣 cy-dx/2 不越 egoY-R；近界真障礙斜移
         縮小、恰在界上斜移歸零成平面，不伸進 6–10m。
         圖示高度 hpx 是垂直高度投影，不在此限。 */
      var dx = Math.min(clamp(dims.d * scale * 0.5, 3, 18),
        2 * Math.max(cy - (egoY - R), 0)), dy = -dx;
      var x0 = cx - wpx / 2 - dx / 2, y0 = cy - hpx - dy / 2;
      var faces = o.level === "danger" ? ["#E8A49A", "#D97B6C", "#C2452D"] :
        o.level === "caution" ? ["#F2D492", "#E9B45C", "#B4791F"] :
        ds.green ? ["#9FE8B4", "#5FD68A", "#2E9E57"] : ["#C9CED4", "#AEB6BF", "#8A939E"];
      if (!p.gateReady) faces = ["#E4E7EA", "#D4D9DE", "#BFC6CD"];
      ctx.lineJoin = "round";
      /* 地面半透明不確定帶（安全半寬）：遠緣截在 6m
         線 egoY-R（舊法 cy-d*scale，近界/>6m/未知車
         帶伸進 6–10m）；截後高度 ≤0 不畫退化帶 */
      if (!placeholder && dims.safetyHalf != null && dims.safetyHalf > 0) {
        var bandW = clamp(dims.safetyHalf, 0, 3.4) * 2 * scale;
        var bandTop = Math.max(cy - Math.max(dims.d * scale, 4),
                               egoY - R);
        var bandH = cy - bandTop;
        if (bandH > 0) {
          ctx.fillStyle = o.widthTruncated ?
            "rgba(58,70,82,.14)" : "rgba(58,70,82,.28)";
          ctx.fillRect(cx - bandW / 2, bandTop, bandW, bandH);
          if (o.widthTruncated) {
            ctx.strokeStyle = "rgba(58,70,82,.55)";
            ctx.lineWidth = 1; ctx.setLineDash([4, 3]);
            ctx.strokeRect(cx - bandW / 2, bandTop, bandW, bandH);
            ctx.setLineDash([]);
          }
        }
      }
      if (!placeholder) {
        ctx.fillStyle="rgba(40,50,60,.22)"; ctx.beginPath();
        ctx.ellipse(cx,cy+4,wpx*0.55,6,0,0,2*Math.PI); ctx.fill();
      }
      ctx.globalAlpha = placeholder ? 0.35 : 1;
      ctx.beginPath();
      ctx.moveTo(x0, y0); ctx.lineTo(x0 + dx, y0 + dy);
      ctx.lineTo(x0 + wpx + dx, y0 + dy); ctx.lineTo(x0 + wpx, y0);
      ctx.closePath(); ctx.fillStyle = faces[0]; ctx.fill();
      ctx.beginPath();
      ctx.moveTo(x0 + wpx, y0); ctx.lineTo(x0 + wpx + dx, y0 + dy);
      ctx.lineTo(x0 + wpx + dx, y0 + hpx + dy); ctx.lineTo(x0 + wpx, y0 + hpx);
      ctx.closePath(); ctx.fillStyle = faces[1]; ctx.fill();
      ctx.fillStyle = faces[2];
      ctx.fillRect(x0, y0, wpx, hpx);
      ctx.globalAlpha = 1;
      ctx.strokeStyle = isTarget && p.gateReady ? "#111113" : "rgba(55,65,75,.65)";
      ctx.lineWidth = isTarget ? 2.2 : 1.2;
      if (placeholder) ctx.setLineDash([4, 3]);
      ctx.strokeRect(x0, y0, wpx, hpx);
      ctx.setLineDash([]);
    }
    function drawObstacle2D(cx, cy, o, isTarget, placeholder, offSide) {
      if (o.superClass !== "person" || isNum(o.heightM)) {
        drawThinBox2D(cx, cy, o, isTarget, placeholder, offSide);
        return;
      }
      /* 2D 備援路人圖示：頭 + 軀幹 + 雙腿，寬封頂
         0.6m、高 1.7m（thinBoxDims） */
      var dims = thinBoxDims(o);
      var col = !p.gateReady ? "#BFC6CD" : o.level === "danger" ? "#C2452D" :
        o.level === "caution" ? "#D99A2B" : ds.green ? "#2E9E57" : "#8A939E";
      var wpx = clamp(dims.w * scale, 12, 48);
      if (offSide) wpx = Math.min(wpx, 18);
      var hpx = clamp(dims.h * scale, 24, h * 0.6);
      if (!placeholder && dims.safetyHalf != null &&
          dims.safetyHalf > 0) {
        /* 同薄盒：地面帶遠緣截在 6m 線，不進 6–10m */
        var bandW = clamp(dims.safetyHalf, 0, 3.4) * 2 * scale;
        var bandTop = Math.max(cy - Math.max(dims.d * scale, 4),
                               egoY - R);
        if (cy - bandTop > 0) {
          ctx.fillStyle = "rgba(58,70,82,.28)";
          ctx.fillRect(cx - bandW / 2, bandTop, bandW, cy - bandTop);
        }
      }
      if (!placeholder) {
        ctx.fillStyle = "rgba(40,50,60,.22)";
        ctx.beginPath(); ctx.ellipse(cx, cy + 4, wpx * 0.6, 6, 0, 0, 2 * Math.PI); ctx.fill();
      }
      ctx.globalAlpha = placeholder ? 0.35 : 1;
      ctx.fillStyle = col;
      ctx.fillRect(cx - wpx * 0.42, cy - hpx * 0.47, wpx * 0.3, hpx * 0.47);
      ctx.fillRect(cx + wpx * 0.12, cy - hpx * 0.47, wpx * 0.3, hpx * 0.47);
      ctx.fillRect(cx - wpx * 0.55, cy - hpx * 0.85, wpx * 1.1, hpx * 0.38);
      ctx.beginPath(); ctx.arc(cx, cy - hpx * 0.92, wpx * 0.34, 0, 2 * Math.PI); ctx.fill();
      ctx.globalAlpha = 1;
      if ((isTarget && p.gateReady) || placeholder) {
        ctx.strokeStyle = "#111113"; ctx.lineWidth = 2;
        if (placeholder) ctx.setLineDash([4, 3]);
        ctx.strokeRect(cx - wpx * 0.62, cy - hpx, wpx * 1.24, hpx);
        ctx.setLineDash([]);
      }
    }
    var obstacles = p.isRunning ? (p.obstacles || []) : [];
    var target = pickDisplayTarget(p);
    /* 障礙/側牆標籤先排隊（第26項後半）：全部盒畫完
       後依優先序避讓放置，舊法逐一 fillText 被後畫的
       盒與彼此標籤互蓋。 */
    var labelQueue2 = [];
    function queueLabel2(text, x, y, font, prio) {
      if (text) labelQueue2.push({ text: text, x: x, y: y,
                                   font: font, prio: prio });
    }
    obstacles.slice().sort(function (a, b) { if ((a===target)!==(b===target)) return a===target?1:-1; return (b.dist == null ? 99 : b.dist) - (a.dist == null ? 99 : a.dist); }).forEach(function (o) {
      var isTarget = o === target;
      var far = o.dist != null && o.dist > 4.5 && o.level === "clear";
      var col = !p.gateReady ? "#8fa3b5" :
        (far && !isTarget ? "#7d94a8" : obstacleDisplayColor(o, ds.green));
      var x, y, placeholder2 = false, offSide2 = false,
          rawX2 = null;
      if (o.tooClose) {
        var brad = clamp(o.bearing || 0, -60, 60) * Math.PI / 180;
        x = egoX + Math.sin(brad) * scale * 0.9; y = egoY - Math.cos(brad) * scale * 0.9;
        ctx.fillStyle = p.gateReady ? "rgba(255,69,69,.45)" : "rgba(143,163,181,.35)";
        ctx.beginPath(); ctx.moveTo(egoX, egoY);
        /* 扇形弧半徑封頂 R：小 scale 時固定 20px 換算
           公尺遠超 cap，弧線伸進未偵測區 */
        ctx.arc(egoX, egoY,
          Math.min(Math.max(20, scale * 1.1), Math.max(R, 1)),
          -Math.PI / 2 + brad - 0.22, -Math.PI / 2 + brad + 0.22);
        ctx.closePath(); ctx.fill();
        drawObstacle2D(x, y, o, isTarget, false, false);
      } else if (o.dist == null) {
        /* 距離未知：封頂半徑 R=detectM*scale 邊緣標記，
           不跟 rangeM=10 推到近 10m 處 */
        var a2 = clamp((o.bearing || 0) * Math.PI / 180, -1.05, 1.05);
        /* 半徑內縮等比且 ≥0：R<14 時舊法 R-14 為負，
           方位左右鏡像、y 落到自己下方；方位大時 x 出
           畫布，clamp 後標 offSide 窄標記＋箭頭，不拉回
           走廊冒充定位（第26項後半） */
        var radius2 = Math.max(0, R - Math.min(14, R * 0.2));
        rawX2 = egoX + Math.sin(a2) * radius2;
        x = clamp(rawX2, 44, Math.max(44, w - 44));
        offSide2 = Math.abs(rawX2 - x) > 0.5;
        y = egoY - Math.cos(a2) * radius2;
        placeholder2 = true;
        drawObstacle2D(x, y, o, isTarget, true, offSide2);
        queueLabel2(offSide2 ?
          (rawX2 < egoX ? "←距離未知" : "距離未知→") : "距離未知",
          x, y + 28, "700 15px sans-serif",
          obstacleLabelPriority(o, target));
      } else if (o.dist > detectM) {
        /* >6m（rangeM=10 時）：邊緣標記整盒移進界內
           （同 3D edgeMarker）：近面 y=egoY-R+d*scale、
           地面帶遠緣恰貼 6m 線，不畫到實際 9.4m 位置、
           不推到畫面頂部冒充遠距定位；舊法 y=egoY-R
           使帶與盒深斜移整段伸進 6–10m */
        rawX2 = egoX + (o.lat == null ? Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180)*detectM : o.lat) * scale;
        x = clamp(rawX2, 44, Math.max(44, w - 44));
        offSide2 = Math.abs(rawX2 - x) > 0.5;
        placeholder2 = true;
        y = egoY - R + thinBoxDims(o).d * scale;
        drawObstacle2D(x, y, o, isTarget, true, offSide2);
        queueLabel2((offSide2 && rawX2 < egoX ? "←" : "") +
          ">" + detectM + "m ↑" +
          (offSide2 && rawX2 >= egoX ? "→" : ""),
          x, y - 34, "700 11px sans-serif",
          obstacleLabelPriority(o, target));
      } else {
        rawX2 = egoX + (o.lat == null ? Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180)*o.dist : o.lat) * scale;
        x = clamp(rawX2, 44, Math.max(44, w - 44));
        /* 橫向 clamp 拉障礙（第26項後半）：lat 界外舊法
           clamp 到畫布邊再以原寬實心畫，寬牆/安全帶蓋到
           走廊。界外改窄半透明標記＋側邊箭頭，不侵走廊。 */
        offSide2 = Math.abs(rawX2 - x) > 0.5;
        placeholder2 = offSide2;
        y = clamp(egoY - o.dist * scale, 44, Math.max(44, h - 44));
        drawObstacle2D(x, y, o, isTarget, placeholder2, offSide2);
        if (offSide2) queueLabel2(rawX2 < egoX ? "←側邊" : "側邊→",
          x, y - 34, "700 11px sans-serif",
          obstacleLabelPriority(o, target));
        /* 目前地面可見區外的標記（深度/coasting 位置）加虛線圈，
           不讓人以為該處正被鏡頭看著；圈半徑封頂 36px，
           界外標記本身已虛線不另畫大圈蓋走廊 */
        if (!offSide2 && visRunPolys && !visRunPolys.some(
              function (poly) {
                return pointInPolygon(x, y, poly);
              })) {
          ctx.beginPath(); ctx.arc(x, y, Math.min(36, Math.max(20, thinBoxDims(o).w*scale*0.75)), 0, 2 * Math.PI);
          ctx.strokeStyle = "rgba(90,100,110,.8)"; ctx.lineWidth = 1.4;
          ctx.setLineDash([3, 3]); ctx.stroke(); ctx.setLineDash([]);
        }
      }
      /* 左右未知與「?」合併一行排隊避讓（第26項後半）：
         舊法「?」畫在盒中心、左右未知在下方，與他標籤
         互蓋 */
      var secondary2 = (o.lat == null && o.dist != null) ?
        "左右未知" : null;
      if (o.depthUnknown)
        secondary2 = secondary2 ? secondary2 + " ?" : "?";
      queueLabel2(secondary2, x, Math.min(h - 8, y + 34),
        "700 11px sans-serif",
        obstacleLabelPriority(o, target) + 0.5);
      o._bevX = x; o._bevY = y;
    });
    /* 左右側牆細線（2D 備援，同 3D overlay 語意） */
    if (p.isRunning && p.sideWalls) {
      [["left", -1, "左牆"], ["right", 1, "右牆"]].forEach(function (cfg) {
        var sd = p.sideWalls[cfg[0]];
        if (!sd || !sd.hasWall || !isNum(sd.distanceM)) return;
        var xw = egoX + cfg[1] * clamp(sd.distanceM, 0.1, 3.4) * scale;
        var att2 = sideWallAttitude(p);
        ctx.strokeStyle = "rgba(43,94,140,.95)"; ctx.lineWidth = 2;
        ctx.setLineDash(att2.dashed ? [6, 5] : []);
        ctx.beginPath(); ctx.moveTo(xw, egoY - 0.2 * scale);
        ctx.lineTo(xw, egoY - Math.min(rangeM, 3.2) * scale); ctx.stroke();
        ctx.setLineDash([]);
        /* 姿態註記併入一行＋排隊避讓（同 3D） */
        var wallText2 = cfg[2] + " " +
          sd.distanceM.toFixed(1) + "m 參考" +
          (att2.note ? "·" + att2.note : "");
        ctx.font = "700 11.5px 'PingFang TC',sans-serif";
        var wallTw2 = measureTextWidth(ctx, wallText2);
        queueLabel2(wallText2,
          xw + (cfg[1] < 0 ? -4 - wallTw2 / 2
                           : 4 + wallTw2 / 2),
          egoY - 1.6 * scale,
          "700 11.5px 'PingFang TC',sans-serif", 4);
      });
    }
    /* 膠囊/pill 矩形先算（畫仍在標籤之上）：標籤避讓
       先 reserve 固定元素（圖例/盲區/上限/距離/膠囊/
       歸屬/pill），障礙標籤不畫到其下被蓋。 */
    var capsuleRect2 = (p.isRunning &&
        roadStatusVisible(road2, rangeM)) ?
      roadCapsuleRect(ctx, w, road2) : null;
    var pillRect2 = null;
    if (target && p.gateReady && p.isRunning) {
      var pillText2 = verifiedDistText(target);
      ctx.font = "700 " + (14 * dtScale()) +
        "px 'PingFang TC','Microsoft JhengHei',sans-serif";
      while (measureTextWidth(ctx, pillText2) > w - 24 &&
             pillText2.length > 4)
        pillText2 = pillText2.slice(0, -2) + "…";
      var ppw2 = Math.min(measureTextWidth(ctx, pillText2) + 16 * dtScale(),
                          w - 8), pph2 = 24 * dtScale();
      var ppx2 = clamp((target._bevX || egoX) - ppw2 / 2, 4,
                       Math.max(4, w - ppw2 - 4));
      var ppy2 = clamp((target._bevY || egoY - 60) - pph2 - 12,
                       32, Math.max(32, h - pph2 - 4));
      var pavoided2 = avoidOverlap(ppx2, ppy2, ppw2, pph2,
                                   capsuleRect2, w, h);
      pillRect2 = { x: pavoided2[0], y: pavoided2[1],
                    w: ppw2, h: pph2, text: pillText2 };
    }
    /* 自己：平面原點標記（圓點，無行人圖示） */
    ctx.beginPath(); ctx.arc(egoX, egoY, 9, 0, 2 * Math.PI);
    ctx.fillStyle = "#C8CCCF"; ctx.fill();
    ctx.beginPath(); ctx.arc(egoX, egoY, 6, 0, 2 * Math.PI);
    ctx.fillStyle = "#2B2F36"; ctx.fill();
    /* 標籤避讓放置（第26項後半，同 3D placedLabels） */
    var placedLabels2 = [];
    if (angleRect2) reserveLabelRect(placedLabels2,
      angleRect2.x, angleRect2.y, angleRect2.w, angleRect2.h);
    var chipRect2 = speedChipRect(w, h);
    if (chipRect2) reserveLabelRect(placedLabels2,
      chipRect2.x, chipRect2.y, chipRect2.w, chipRect2.h);
    var fpsRect2 = modelFpsChipRect(w, h);
    if (fpsRect2) reserveLabelRect(placedLabels2,
      fpsRect2.x, fpsRect2.y, fpsRect2.w, fpsRect2.h);
    if (p.isRunning && typeof lw === "number")
      reserveLabelRect(placedLabels2, w - lw - 6, 6, lw, 20, 9);
    if (blindLabelPt && isNum(p.blindZoneM) && blindTw2 > 0)
      reserveLabelRect(placedLabels2,
                       blindLabelPt[0] - blindTw2 / 2,
                       blindLabelPt[1] - 8, blindTw2, 16);
    if (p.isRunning && road2 && rangeM > 6) {
      ctx.font = "700 11px 'PingFang TC',sans-serif";
      var capTw2 = measureTextWidth(ctx, 
        "視覺偵測上限 6m · 6–10m 未偵測");
      reserveLabelRect(placedLabels2, egoX - capTw2 / 2,
                       egoY - 6 * scale - 16, capTw2, 16);
    }
    if (p.isRunning && visRing) [3, 6].forEach(function (d) {
      if (d <= detectM && inVisRuns(0.15, d - 0.01))
        reserveLabelRect(placedLabels2, egoX + 6,
                         egoY - d * scale - 7, 30, 14);
    });
    if (capsuleRect2) reserveLabelRect(placedLabels2,
      capsuleRect2.x, capsuleRect2.y,
      capsuleRect2.w, capsuleRect2.h);
    var roadLegendRect2 = (p.isRunning && road2 &&
        (roadDrawn2 || capsuleRect2)) ?
      roadLegendRect(ctx, w, h, road2, roadDrawn2) : null;
    if (roadLegendRect2) reserveLabelRect(placedLabels2,
      roadLegendRect2.x, roadLegendRect2.y,
      roadLegendRect2.w, roadLegendRect2.h, 9);
    if (pillRect2) reserveLabelRect(placedLabels2,
      pillRect2.x, pillRect2.y, pillRect2.w, pillRect2.h);
    /* 低價值圖例先畫讓位（同 3D）。 */
    if (roadLegendRect2)
      drawRoadLegend(ctx, w, h, road2, roadDrawn2,
                     roadLegendRect2);
    labelQueue2.sort(function (a, b) { return a.prio - b.prio; })
      .forEach(function (entry) {
        ctx.font = entry.font;
        var tw2 = measureTextWidth(ctx, entry.text);
        var pos2 = placeLabelCenter(placedLabels2, entry.x,
                                    entry.y, tw2, 14, w, h,
                                    entry.prio);
        ctx.fillStyle = entry.prio >= 4 ?
          "rgba(43,94,140,.98)" : "#333";
        ctx.textAlign = "center"; ctx.textBaseline = "middle";
        ctx.fillText(entry.text, pos2[0], pos2[1]);
        ctx.textAlign = "left";
      });
    /* 統一圖層序（同 3D）：車路膠囊次頂、目標 pill 最頂；
       舊 2D 膠囊畫在 pill 之後蓋 pill，與 3D 相反。膠囊
       y=72 在步速 DOM 膠囊（底約 68.5）下方；條件與 3D
       一致（roadStatusVisible）。pill 位置避讓膠囊矩形。 */
    if (capsuleRect2)
      drawRoadStatusCapsule(ctx, w, road2, capsuleRect2);
    if (pillRect2) {
      var text = pillRect2.text;
      ctx.font = "700 " + (14 * dtScale()) +
        "px 'PingFang TC','Microsoft JhengHei',sans-serif";
      var pw = pillRect2.w, ph = pillRect2.h;
      var px = pillRect2.x, py = pillRect2.y;
      ctx.fillStyle = obstacleDisplayColor(target, ds.green);
      ctx.beginPath();
      if (ctx.roundRect) ctx.roundRect(px, py, pw, ph, 9); else ctx.rect(px, py, pw, ph);
      ctx.fill();
      ctx.fillStyle = "#0a0e13"; ctx.textAlign = "center";
      ctx.textBaseline = "middle"; ctx.fillText(text, px + pw / 2, py + ph / 2 + 0.5);
      ctx.textAlign = "left";
    }
  }

  /* ---------- 巨字自適應縮字（移植 fitNearestText） ----------
     寬度快取（Q1 殘留）：同文案＋同可用寬＋同 dt
     直接套用上次選定的 fit 級，不重跑逐級 layout
     量測（10Hz 快照文案常不變、resize 連發亦同）。
     快取鍵含 clientWidth 與 dtScale：寬或字級變了
     自動失效重算，不需外部清表。 */
  var fitNearestCache = Object.create(null);
  function fitNearestText() {
    var pill = $("nearestPill"); if (!pill) return;
    var dt = dtScale();
    pill.querySelectorAll(".nearest-line1,.nearest-line2").forEach(function (el) {
      var isLine1 = el.classList.contains("nearest-line1");
      var sizes = isLine1 ?
        [34, 32, 30, 28, 26, 24, 22, 20, 19] : [31, 29, 27, 25, 23, 21, 19];
      var cacheKey = (isLine1 ? "1|" : "2|") +
        el.clientWidth + "|" + dt + "|" + el.textContent;
      var idx = fitNearestCache[cacheKey];
      function apply() {
        sizes.forEach(function (z) { el.classList.remove("fit-" + z); });
        el.classList.add("fit-" + sizes[idx]);
      }
      if (idx != null && idx < sizes.length) { apply(); return; }
      idx = 0;
      apply();
      while (idx < sizes.length - 1 &&
             (el.scrollWidth > el.clientWidth + 1 ||
              (el.scrollHeight > el.clientHeight + 2 && el.clientHeight > 0))) {
        idx++; apply();
      }
      if (Object.keys(fitNearestCache).length >= 128)
        fitNearestCache = Object.create(null);
      fitNearestCache[cacheKey] = idx;
    });
  }
  /* 版面變化後 rAF 重算巨字（Q1 殘留）：resize/
     ResizeObserver（bevWrap/prompt 讓位）/preview
     開關/dt 變化都會改變 hero 可用寬，舊 fit 級
     可能溢出或過小。合併到單一 rAF，連發只算一次；
     快取鍵含寬/dt，重算本身廉價。 */
  var fitNearestRaf = 0;
  function scheduleFitNearest() {
    if (fitNearestRaf) return;
    fitNearestRaf = requestAnimationFrame(function () {
      fitNearestRaf = 0;
      fitNearestText();
    });
  }

  /* ---------- 設定控制項 ---------- */
  var settingEls = [
    ["heightNum", "phoneHeightM", "num"], ["heightSlider", "phoneHeightM", "num"],
    ["fovSlider", "longEdgeFovDeg", "num"], ["depthScaleNum", "depthScale", "num"],
    ["walkSlider", "walkSpeed", "num"],
    ["soundToggle", "soundOn", "bool"], ["vibToggle", "vibrationOn", "bool"],
    ["depthToggle", "depthOn", "bool"], ["previewToggle", "previewOn", "bool"],
    ["perfToggle", "perfOn", "bool"]
  ];
  function settingsNotice(msg) {
    var el = $("settingsNotice");
    if (el) el.textContent = msg || "";
  }
  /* 意圖回饋：原生節流丟棄/未確認時不可沉默（使用者以為已生效）。
     toast 同時是 polite live region，VoiceOver 也聽得到。 */
  var intentNoticeTimer = null;
  function intentNotice(msg, sticky) {
    var el = $("intentNotice"); if (!el) return;
    if (intentNoticeTimer) { clearTimeout(intentNoticeTimer); intentNoticeTimer = null; }
    el.textContent = msg || "";
    el.classList.toggle("show", !!msg);
    if (msg && !sticky) {
      intentNoticeTimer = setTimeout(function () {
        el.textContent = ""; el.classList.remove("show");
      }, 5000);
    }
  }
  /* A8b 零通道常駐揭露旗標：只清自己寫的揭露，不每幀
     清掉其他設定通知（清除設定/被擋說明等）。 */
  var zeroChannelNoticeShown = false;
  /* depthScale 輸入依實際後端停用/標示：相對後端
     （DepthAnythingV2／DA3-Small）與未知後端不套用此
     倍率、不可宣稱捲尺校準，輸入停用並明示，欄位保留
     值只是 YOLO 設定、不清除；metric（YOLO26n-depth／DepthPro2-B／DepthPro2-S）
     才可填。舊殼缺欄（missing）為相容舊包維持可填，
     但標示後端未回報、只適用 YOLO，請先看原生狀態。
     待送的 depthScale 在變成不適用時一併取消，不讓
     相對後端期間送出一個不套用的倍率冒充校準。 */
  function updateDepthScaleControl(p) {
    var el = $("depthScaleNum");
    if (!el) return;
    var kind = depthBackendKind(p);
    var name = depthBackendName(p);
    var applicable = kind === "metric" || kind === "missing";
    el.disabled = !applicable;
    el.setAttribute("aria-disabled", applicable ? "false" : "true");
    if (!applicable && typeof pendingSettings !== "undefined" &&
        pendingSettings && "depthScale" in pendingSettings)
      delete pendingSettings.depthScale;
    var stateText = kind === "metric"
        ? "（" + name + "，metric，可校準）" :
      kind === "relative"
        ? "（" + name + "，相對深度，不適用，已停用）" :
      kind === "unknown"
        ? "（實際後端 " + name + "，未知，不適用，已停用）" :
        "（實際後端未回報）";
    var stateEl = $("depthScaleState");
    if (stateEl && stateEl.textContent !== stateText)
      stateEl.textContent = stateText;
    var hintText = kind === "metric"
        ? name + "（metric 公尺深度）：此倍率乘上公尺輸出。預設 1.00；捲尺校準後填「實際距離 ÷ 顯示距離」（例如實際 3 公尺、顯示 2.5 公尺就填 1.20）。只影響深度距離，不影響地面幾何。換深度模型後舊校準自動失效，切回 YOLO 須重新捲尺校準。" :
      kind === "relative"
        ? name + "（相對深度經地面幾何錨定，非公尺校準，距離僅供參考）：此倍率不套用、不可宣稱捲尺校準，輸入已停用；欄位保留的數值是 YOLO26n-depth 的設定，切回 YOLO 後才適用且須重新捲尺校準。" :
      kind === "unknown"
        ? "實際後端 " + name + "（本介面未認識）：無法確認是否為 metric 公尺深度，此倍率不套用、輸入已停用，不可宣稱捲尺校準；請更新介面或殼後再校準。" :
        "實際後端未回報（舊版殼）：此倍率只適用 YOLO26n-depth 的 metric 公尺輸出，相對深度後端（DepthAnythingV2／DA3-Small）不套用、不可宣稱捲尺校準。填寫前請先在原生狀態確認實際後端；預設 1.00，捲尺校準後填「實際距離 ÷ 顯示距離」。";
    var hintEl = $("depthScaleHint");
    if (hintEl && hintEl.textContent !== hintText)
      hintEl.textContent = hintText;
  }
  /* 設定快照版本感知（廉價子集）：payload 無
     settings 版本欄，以 seq 為版本——只接受不舊於
     已套用 seq 的設定快照，舊快照（重送/亂序殘留）
     不覆寫較新的原生設定顯示。render 管線本身已
     seq 排序，此為第二道防線（setSheet 以 last
     重渲染等路徑）。 */
  var lastSettingsSeq = 0;
  function settingsFingerprint(settings) {
    if (!settings || typeof settings !== "object")
      return "";
    return [settings.phoneHeightM, settings.longEdgeFovDeg,
      settings.depthScale, settings.walkSpeed,
      settings.previewOn, settings.soundOn,
      settings.vibrationOn, settings.depthOn,
      settings.perfOn].join("|");
  }
  /* 清除後實際重置值的指紋（與 CLEAR_SETTINGS_HINT
     同一真相）：1.15s resend 前若快照已是此值 =
     清除已生效；之後偏離 = 使用者在原生端改了新
     設定，resend 必須取消不可覆寫。 */
  var CLEAR_SETTINGS_FINGERPRINT =
    settingsFingerprint({ phoneHeightM: 1.1,
      longEdgeFovDeg: 60, depthScale: 1, walkSpeed: 1.4,
      previewOn: true, soundOn: true, vibrationOn: true,
      depthOn: true, perfOn: true });
  function renderSettings(p) {
    if (isNum(p.seq)) {
      if (p.seq < lastSettingsSeq) return;
      lastSettingsSeq = p.seq;
    }
    updateDepthScaleControl(p);
    settingEls.forEach(function (row) {
      var el = $(row[0]); if (!el || document.activeElement === el) return;
      var v = p.settings[row[1]];
      if (row[2] === "bool") {
        /* perfOn 舊殼缺欄預設開，不被 !!undefined 關掉 */
        var want = v === undefined && row[1] === "perfOn"
          ? true : !!v;
        if (el.checked !== want) el.checked = want;
      }
      else if (parseFloat(el.value) !== v) el.value = v;
    });
    /* 使用者正操作該欄位時，標籤顯示操作值而非在途舊快照，避免跳動 */
    function shown(id, fallback) {
      var el = $(id);
      if (el && document.activeElement === el) {
        var v = parseFloat(el.value);
        if (isFinite(v)) return v;
      }
      return fallback;
    }
    var fovShown = shown("fovSlider", p.settings.longEdgeFovDeg);
    var walkShown = shown("walkSlider", p.settings.walkSpeed);
    var heightShown = shown("heightSlider",
      shown("heightNum", p.settings.phoneHeightM));
    $("fovVal").textContent = Math.round(fovShown) + "°";
    $("walkVal").textContent = walkShown.toFixed(1) + " 公尺/秒";
    $("setHeightVal").textContent = heightShown.toFixed(2) + "公尺";
    $("setFovVal").textContent = Math.round(fovShown) + "°";
    $("setWalkVal").textContent = walkShown.toFixed(1);
    /* 說明表 TTC 秒數讀原生回送的生效熱參數，不寫死預設；
       缺欄/null（舊殼）標待確認，不假裝預設值。 */
    var dangerTtcEl = $("dangerTtcVal"), cautionTtcEl = $("cautionTtcVal");
    if (dangerTtcEl) dangerTtcEl.textContent =
      isNum(p.dangerTtcSeconds)
        ? "約" + p.dangerTtcSeconds.toFixed(1) + "秒內撞上"
        : "接近時間達危險門檻（秒數待原生回報）";
    if (cautionTtcEl) cautionTtcEl.textContent =
      isNum(p.cautionTtcSeconds)
        ? "約" + p.cautionTtcSeconds.toFixed(1) + "秒內"
        : "接近時間達注意門檻（秒數待原生回報）";
    /* A8b 零警告通道明確揭露（舊持久化雙關、靜音＋震動關）：
       不只分列「靜音中（只擋聲音）」「震動已關閉」讓人誤以為
       另一通道還在；合併明示零通道、不可啟動與修復方式。
       原生啟動把關同步拒啟動，此為啟動前揭露。 */
    var zeroChannel = !p.settings.vibrationOn &&
      !(p.settings.soundOn && !p.muted);
    if (zeroChannel) {
      zeroChannelNoticeShown = true;
      settingsNotice(p.muted && p.settings.soundOn
        ? "警告：靜音中且震動已關閉，目前零警告通道" +
          (p.isRunning ? "，警告只剩畫面" : "，無法啟動偵測") +
          "。請取消靜音、等靜音結束，或開啟震動。"
        : "警告：聲音與震動皆已關閉，目前零警告通道" +
          (p.isRunning ? "，警告只剩畫面" : "，無法啟動偵測") +
          "。請至少開啟聲音或震動。");
    } else if (zeroChannelNoticeShown) {
      zeroChannelNoticeShown = false;
      settingsNotice("");
    }
  }
  /* P1 設定節流：滑桿 input 連發（可達 60Hz）只合併最新值，
     120ms 後送一次；change（放開/確認）立即送最終值。原生端另有
     同規格節流，雙邊都不被灌爆。bool 開關即時送。 */
  var pendingSettings = Object.create(null), settingsTimer = null;
  var pendingSettingsSince = 0, settingsSendRetries = 0;
  function flushSettings() {
    if (settingsTimer) { clearTimeout(settingsTimer); settingsTimer = null; }
    pendingSettingsSince = 0;
    if (!Object.keys(pendingSettings).length) return;
    var values = pendingSettings; pendingSettings = Object.create(null);
    if (send({ type: "settings", values: values })) {
      settingsSendRetries = 0;
      return;
    }
    /* send 失敗不標記已送：值還原回 pending（期間新入列的同鍵
       較新值優先，不被舊值蓋回）並有界重送；清除設定會清
       pendingSettings + settingsTimer，還原值不會在清除後復活。
       重送耗盡仍保留 pending，下次改設定/flush 再試並明示。 */
    Object.keys(values).forEach(function (key) {
      if (!(key in pendingSettings)) pendingSettings[key] = values[key];
    });
    if (++settingsSendRetries <= 10) {
      settingsTimer = setTimeout(flushSettings, 500);
    } else {
      intentNotice("設定未送出（與原生連線中斷），實際值以原生回送為準；請再調整一次。", true);
    }
  }
  function queueSetting(key, value, immediate) {
    cancelClearRetry();   // 清除重送不可覆蓋清除後的新設定
    settingsSendRetries = 0;   // 新意圖重新計重送額度
    pendingSettings[key] = value;
    if (immediate) { flushSettings(); return; }
    /* 120ms 合併窗但自最早入列最多等 500ms：連續滑桿 input
       每則重設計時器會讓設定永遠不送（餓死，與原生同規格）。 */
    var now = Date.now();
    if (!pendingSettingsSince) pendingSettingsSince = now;
    var delay = Math.min(120, Math.max(10, 500 - (now - pendingSettingsSince)));
    if (settingsTimer) clearTimeout(settingsTimer);
    settingsTimer = setTimeout(flushSettings, delay);
  }
  settingEls.forEach(function (row) {
    var el = $(row[0]); if (!el) return;
    function onSetting(commit) {
      /* P1-10：數字欄位打字中途（"1."/"0.9" 想打 0.95）不可把
         中間值送原生套用，滑桿/快照跟著跳；數字欄只在 change
         （確認/離開欄位）送，滑桿 input 照常即時合併送。 */
      if (!commit && el.type === "number") return;
      /* depthScale 只適用 metric 實際後端：相對/未知後端
         輸入已停用，此處再擋競態（停用前已聚焦/事件
         排隊），不送出不套用的倍率，並還原原生值。 */
      if (row[1] === "depthScale" && last &&
          (depthBackendKind(last) === "relative" ||
           depthBackendKind(last) === "unknown")) {
        if (last.settings) el.value = last.settings.depthScale;
        settingsNotice(depthBackendLabel(last) +
          "，深度尺度倍率不適用、未送出；相對深度不可宣稱捲尺校準。");
        return;
      }
      var value = row[2] === "bool" ? el.checked : parseFloat(el.value);
      if (row[2] === "num" && !isFinite(value)) return;
      if (row[2] === "num" && commit) {
        /* 超出欄位範圍的輸入當場夾回並顯示，不留假值等原生修正 */
        var lo = parseFloat(el.min), hi = parseFloat(el.max);
        if (isFinite(lo) && isFinite(hi)) {
          value = clamp(value, lo, hi);
          el.value = value;
        }
      }
      /* A8b 聲音與震動不可同時關，不限偵測中（未啟動雙關、
         啟動即零通道）；靜音中關震動同屬零有效通道。原生
         也會擋，此處當場還原並說明，不讓開關先顯示已關、
         下一幀又默默跳回。另一通道以開關當下顯示意圖為準
         （快照未回的快速連續切換也擋），靜音以快照為準。 */
      if (row[2] === "bool" && value === false && last &&
          (row[1] === "soundOn" || row[1] === "vibrationOn")) {
        var otherEl = $(row[1] === "soundOn" ?
          "vibToggle" : "soundToggle");
        var otherOn = otherEl ? otherEl.checked :
          (row[1] === "soundOn" ?
            last.settings.vibrationOn : last.settings.soundOn);
        var otherUsable = row[1] === "soundOn" ? otherOn :
          (otherOn && !last.muted);
        if (!otherUsable) {
          el.checked = true;
          settingsNotice(row[1] === "vibrationOn" &&
              otherOn && last.muted
            ? "靜音中關閉震動會變成零警告通道，已維持震動開啟；" +
              "請先取消靜音或等靜音結束。"
            : "聲音與震動至少要留一個警告通道，已維持開啟；" +
              "雙通道關閉無法啟動偵測。");
          return;
        }
      }
      settingsNotice("");
      queueSetting(row[1], value, row[2] === "bool" || commit);
    }
    el.addEventListener("input", function () { onSetting(false); });
    el.addEventListener("change", function () { onSetting(true); });
  });

  /* ---------- 按鈕事件 -> 原生 ---------- */
  /* P1 開始/停止防連按：舊寫法每次點擊都讀 last 快照決定送 start 還是
     stop，快照 10Hz 才更新，快速連按兩下會送出兩次同一意圖（第二次被
     原生忽略），使用者以為已切換、實際沒有。改以「送出意圖」為準：
     按下當下就更新按鈕狀態並鎖定，等原生快照 isRunning 與意圖一致才
     解鎖；鎖定期間的連按直接忽略，不送錯意圖。原生遲遲不確認（bridge
     中斷等）2 秒後解鎖並退回最後快照狀態，讓使用者能重按，不永久卡死；
     安全面此時另有 stale 橫幅把關。 */
  var pendingRun = null;   // { running, timer, retryTimer, retries }
  function paintStartButton(running, pending) {
    var start = $("btnStart");
    /* P0 停止永遠可用：啟動未確認（pending）、stale、boot 未收到
       首幀時原生實際狀態未知，按鈕一律呈現停止且永不 disabled；
       停止冪等且原生永不節流，誤按只會停、不會啟動。 */
    var stopMode = !!running || staleShown || !!$("bootLoader");
    start.textContent = stopMode ? "■ 停止" : "▶ 啟動鏡頭";
    start.className = "btn toggle-main " + (stopMode ? "stop" : "primary") +
      (pending ? " pending" : "");
    start.disabled = false;
    start.setAttribute("aria-disabled", "false");
    start.setAttribute("aria-pressed", stopMode ? "true" : "false");
    /* VoiceOver hint 依狀態:待確認/stale 未知/偵測中/未啟動
       四種點按結果不同,不可共用一句靜態 hint。 */
    setHint("startHint", pending ?
      (running ? "啟動送出中，等待原生確認；點按取消啟動並送出停止"
               : "停止送出中，等待原生確認；點按再次送出停止") :
      stopMode && !running ?
        "狀態未確認，點按送出停止；無法確認前方是否安全，請自己看路" :
      stopMode ? "立即停止相機與警告" :
        "啟動鏡頭開始偵測；第一幀結果確認前無法確認前方是否安全");
  }
  function setPendingRun(running) {
    clearPendingRun();
    intentNotice("");
    pendingRun = { running: running, retries: 0, timer: null, retryTimer: null };
    /* 原生控制節流（0.3 秒）會靜默丟棄 start：快照持續更新卻
       未確認時重送（start/stop 皆冪等，重送安全），最多 2 次；
       stale 時不重送啟動（狀態不明不啟動），停止仍可重送。 */
    function scheduleRetry() {
      pendingRun.retryTimer = setTimeout(function () {
        if (!pendingRun || pendingRun.running !== running) return;
        if (last && last.isRunning === running) return;
        if (staleShown && running) return;
        if (pendingRun.retries >= 2) return;
        pendingRun.retries++;
        intentNotice((running ? "啟動" : "停止") +
          "未獲原生確認，正在重送…");
        send({ type: running ? "start" : "stop" });
        scheduleRetry();
      }, 650);
    }
    scheduleRetry();
    pendingRun.timer = setTimeout(function () {
      pendingRun = null;
      paintStartButton(!!(last && last.isRunning), false);
      intentNotice((running ? "啟動" : "停止") +
        "未獲原生確認，請再按一次；無法確認前方是否安全，請自己看路。");
    }, 2600);
    paintStartButton(running, true);
  }
  function clearPendingRun() {
    if (!pendingRun) return;
    clearTimeout(pendingRun.timer);
    clearTimeout(pendingRun.retryTimer);
    pendingRun = null;
  }
  $("btnStart").addEventListener("click", function () {
    /* P0 停止永遠可用：啟動意圖未確認、stale、boot 未確認、
       偵測中，點按一律送 stop（啟動未確認時即取消啟動）；
       只有已確認未啟動且狀態新鮮才送 start。 */
    var unknown = staleShown || !!$("bootLoader");
    var target = !(unknown || pendingRun || (last && last.isRunning));
    setPendingRun(target);
    send({ type: target ? "start" : "stop" });
  });
  /* 靜音鈕防連按（同主按鈕模式）：原生 toggleMute 是切換語意，快照
     10Hz 才更新，快速連按兩下會靜音又取消、使用者以為已靜音。
     按下即鎖定並以送出意圖顯示，等原生快照 muted 與意圖一致才
     解鎖；鎖定期間連按忽略。原生遲遲不確認 2 秒後解鎖退回快照。 */
  var pendingMute = null;   // { muted: bool, timer }
  function paintMuteButton(muted, remaining, pending) {
    var mute = $("btnMute");
    var rem = muted ? Math.max(1, remaining || 0) : 0;
    mute.textContent = pending ? (muted ? "靜音中…" : "取消中…") :
      muted ? "剩" + rem + "秒" : "靜音30秒";
    mute.setAttribute("aria-label", pending ?
      (muted ? "靜音送出中，等待原生確認" : "取消靜音送出中，等待原生確認") :
      muted ? "靜音中，剩 " + rem + " 秒，點按取消靜音（只擋聲音，不擋震動）" :
      "靜音 30 秒（只擋聲音，不擋震動）");
    mute.className = "btn side" + (muted ? " muted" : "") +
      (pending ? " pending" : "");
    mute.disabled = !!pending || staleShown;
    mute.setAttribute("aria-disabled", pending ? "true" : "false");
    mute.setAttribute("aria-pressed", muted ? "true" : "false");
    setHint("muteHint", staleShown ?
      "狀態更新中斷，靜音狀態未知，暫不可操作" :
      pending ? (muted ? "靜音送出中，等待原生確認；只擋聲音，不擋震動"
                       : "取消靜音送出中，等待原生確認") :
      muted ? "點按取消靜音，恢復警告聲音；震動不受靜音影響" :
        "靜音 30 秒，只擋警告聲音，震動不受影響");
  }
  function clearPendingMute() {
    if (!pendingMute) return;
    clearTimeout(pendingMute.timer);
    clearTimeout(pendingMute.retryTimer);
    pendingMute = null;
  }
  $("btnMute").addEventListener("click", function () {
    if (pendingMute || staleShown) return;
    var target = !(last && last.muted);
    var seqAtSend = lastSeq;
    intentNotice("");
    pendingMute = { muted: target, retries: 0, timer: null, retryTimer: null };
    /* toggleMute 非冪等，不可盲目重送（會切回去）。只有快照有
       持續更新（seq 前進、非 stale）且 muted 仍非意圖值，證明
       原生節流丟棄了第一下，才重送一次。 */
    pendingMute.retryTimer = setTimeout(function () {
      if (!pendingMute || pendingMute.muted !== target) return;
      if (staleShown || lastSeq <= seqAtSend) return;
      if (last && last.muted === target) return;
      pendingMute.retries++;
      intentNotice("靜音未獲原生確認，正在重送…");
      send({ type: "toggleMute" });
    }, 700);
    pendingMute.timer = setTimeout(function () {
      pendingMute = null;
      paintMuteButton(!!(last && last.muted),
        last ? last.muteRemaining : 0, false);
      intentNotice("靜音未獲原生確認，請再按一次；聲音狀態以畫面為準。");
    }, 2600);
    paintMuteButton(target, 0, true);
    send({ type: "toggleMute" });
  });
  var clearRetryTimer = null;
  /* 快照感知狀態：送出當下 seq＋設定指紋、清除是否
     已被快照證實生效、期間是否偵測到原生新設定。 */
  var clearWatch = null;
  function cancelClearRetry() {
    if (clearRetryTimer) { clearTimeout(clearRetryTimer); clearRetryTimer = null; }
    clearWatch = null;
  }
  /* 每幀快照餵給 clearWatch（renderBody 呼叫）：
     seq 前進的快照設定指紋若變成重置值 = 清除已
     生效（之後偏離重置值 = 原生新設定，取消
     resend）；若未生效前指紋就偏離送出當下值且非
     重置值 = 使用者先在原生端改了設定，同樣取消
     resend，不可把新設定清掉。payload 無 settings
     版本欄，此為廉價子集：只涵蓋 Web 設定 8 鍵，
     原生專屬開關（車路/PiP/自動步速/深度模型）
     變更偵測不到，resend 仍可能重置之（殘留）。 */
  function observeClearWatch(p) {
    if (!clearWatch || !isNum(p.seq) ||
        p.seq <= clearWatch.seqAtSend) return;
    var fp = settingsFingerprint(p.settings);
    if (!fp) return;
    if (fp === CLEAR_SETTINGS_FINGERPRINT) {
      clearWatch.applied = true;
      return;
    }
    if (clearWatch.applied ||
        fp !== clearWatch.fingerprintAtSend) {
      cancelClearRetry();
      settingsNotice("偵測到清除後的新設定，已取消清除" +
        "重送，不覆寫新設定；實際值以原生回送為準。");
    }
  }
  $("btnClearSettings").addEventListener("click", function () {
    if (last && last.isRunning) {
      settingsNotice(CLEAR_SETTINGS_RUNNING_HINT);
      return;
    }
    /* 先取消本地待送設定，否則清除後計時器會把舊值送回覆蓋 */
    if (settingsTimer) { clearTimeout(settingsTimer); settingsTimer = null; }
    pendingSettings = Object.create(null);
    pendingSettingsSince = 0;
    /* 原生 clearSettings 有 1 秒節流且靜默丟棄：1.15 秒後重送
       一次（冪等；期間使用者改任何 Web 設定即取消重送，
       見 queueSetting；原生端改設定由 observeClearWatch
       快照指紋偵測取消；開始偵測也不重送）。文案不假裝
       已成功，實際值以原生回送快照為準。 */
    settingsNotice("已送出清除設定：" + CLEAR_SETTINGS_HINT +
      "實際值以原生回送為準。");
    cancelClearRetry();
    clearWatch = {
      seqAtSend: lastSeq,
      fingerprintAtSend: last ?
        settingsFingerprint(last.settings) : "",
      applied: false };
    send({ type: "clearSettings" });
    clearRetryTimer = setTimeout(function () {
      clearRetryTimer = null;
      var applied = clearWatch && clearWatch.applied;
      clearWatch = null;
      if (last && last.isRunning) return;
      if (applied) {
        /* 快照已證實清除生效：不重送，避免覆寫其後
           原生新設定（冪等重送的風險大於收益）。 */
        settingsNotice("清除設定已由原生回送確認：" +
          CLEAR_SETTINGS_HINT + "實際值以原生回送為準。");
        return;
      }
      settingsNotice("清除設定未確認，已重送一次：" +
        CLEAR_SETTINGS_HINT + "實際值以原生回送為準。");
      send({ type: "clearSettings" });
    }, 1150);
  });
  /* 真 modal：sheet 開啟或 boot 未消失時，背景 .inert-target
     （banner/BEV/巨字/按鈕列）設 inert，鍵盤與 VoiceOver 都進不去；
     live region 與 global banner 不 inert，警告照常播報/顯示。
     不支援 inert 的舊 WebView 另有下方 Tab trap 兜底。 */
  function applyModalInert() {
    var bootPresent = !!$("bootLoader");
    var modal = sheetOpen || bootPresent;
    document.querySelectorAll(".inert-target").forEach(function (el) {
      el.inert = modal;
    });
    /* P0 boot 未確認時停止路徑不可被 inert 封死：actions 列在
       boot 期間保持可達（主按鈕呈現停止），靜音/設定則停用；
       sheet 開啟時 actions 仍 inert，改由 sheet 停止鈕停止。 */
    var actions = $("btnStart").parentElement;
    if (actions) actions.inert = sheetOpen && !bootPresent;
    if (bootPresent) {
      $("btnMute").disabled = true;
      $("btnSettings").disabled = true;
    } else if (!staleShown) {
      $("btnSettings").disabled = false;
    }
    var sheet = $("settingsSheet"), backdrop = $("sheetBackdrop");
    if (sheet) sheet.inert = bootPresent;
    if (backdrop) backdrop.inert = bootPresent || !sheetOpen;
  }
  var sheetIntentTimer = null;
  function setSheet(open, fromNative) {
    if (!fromNative) sheetLocalChangeAt = Date.now();
    if (!open) flushSettings();   // 關閉前先送最終設定值，不遺失
    var wasOpen = sheetOpen;
    sheetOpen = open;
    $("settingsSheet").classList.toggle("open", open);
    $("sheetBackdrop").classList.toggle("show", open);
    $("wrap").classList.toggle("sheet-open", open);
    $("btnSettings").setAttribute("aria-expanded", open ? "true" : "false");
    setHint("settingsHint", open ? "設定已開啟" :
      last && last.isRunning ?
        "開啟設定；偵測持續進行，設定內可緊急停止" : "開啟設定");
    if (!fromNative) {
      send({ type: open ? "settingsOpen" : "settingsClose" });
      /* 原生 sheet 節流 0.2 秒靜默丟棄：快照未確認就重送一次，
         不讓 sheet 被同步邏輯無聲關掉/原生預覽狀態漂移。 */
      if (sheetIntentTimer) clearTimeout(sheetIntentTimer);
      sheetIntentTimer = setTimeout(function () {
        sheetIntentTimer = null;
        if (sheetOpen !== open) return;
        if (last && last.settingsOpen === open) return;
        send({ type: open ? "settingsOpen" : "settingsClose" });
      }, 450);
    }
    if (open && last && !staleShown) renderSettings(last);
    applyModalInert();
    /* aria-modal 須有實際焦點行為（Q1 殘留）：開啟
       焦點先落停止鈕（緊急停止是 sheet 開啟時第一
       優先動作，VoiceOver/鍵盤第一站即可停），
       關閉還焦設定鈕（原生同步關閉也還焦，焦點
       不可遺失在已隱藏的 sheet 內）。 */
    if (open && !wasOpen) {
      var stopBtn = $("btnSheetStop");
      if (stopBtn) stopBtn.focus();
    } else if (!open && wasOpen) {
      var settingsBtn = $("btnSettings");
      if (settingsBtn && !$("bootLoader")) settingsBtn.focus();
    }
  }
  document.addEventListener("keydown", function (e) {
    if (!sheetOpen) return;
    if (e.key === "Escape") { setSheet(false); return; }
    if (e.key !== "Tab") return;
    var focusables = $("settingsSheet").querySelectorAll(
      "button:not(:disabled), input:not(:disabled), summary, [tabindex]");
    if (!focusables.length) return;
    var first = focusables[0], lastEl = focusables[focusables.length - 1];
    if (e.shiftKey && document.activeElement === first) {
      e.preventDefault(); lastEl.focus();
    } else if (!e.shiftKey && document.activeElement === lastEl) {
      e.preventDefault(); first.focus();
    }
  });
  /* P1 sheet 同步：原生快照回送 settingsOpen 為真相。本地剛操作
     （800ms 內）不被在途舊快照蓋回；逾時後與原生不一致就跟隨原生
     （重載/恢復後原生歸零、JS 殘留開啟等漂移自動修正，不回送）。 */
  function syncSheetFromNative(p) {
    if (typeof p.settingsOpen !== "boolean") return;
    if (p.settingsOpen === sheetOpen) return;
    /* 本地意圖含一次重送，寬限 1.6 秒；逾時仍不一致才跟隨原生，
       並明示回饋，不無聲開/關使用者的設定頁。 */
    if (Date.now() - sheetLocalChangeAt < 1600) return;
    intentNotice("設定頁狀態未與原生同步，已依原生" +
      (p.settingsOpen ? "開啟" : "關閉") + "設定頁。");
    setSheet(p.settingsOpen, true);
  }
  $("btnSettings").addEventListener("click", function () { setSheet(true); });
  /* 原生控制入口（重複入口）：只送 openNativeControl 開
     原生控制 sheet 疊在 Web 設定上，JS 不持有車路/PiP
     開關真相、不本地切換；副標由 payload 車路狀態渲染
     （renderBody 更新 nativeControlSub）。
     失敗/逾時回饋（Q1 殘留）：send 回 false（handler
     不存在/throw）當場明示未送達；send 成功只證明交
     給 WebKit，原生 sheet 開啟無回送欄位可確認，故
     逾時不假裝失敗——1.2 秒後若 Web sheet 仍開著，
     以 settingsNotice 提示「若原生面板未開啟代表未
     送達，請再點一次」（與 hint 同語意），使用者在
     原生面板操作期間 Web sheet 被原生同步關閉則不
     提示。連點只留最後一次計時。 */
  var nativeControlTimer = null;
  var btnNativeControl = $("btnNativeControl");
  if (btnNativeControl) btnNativeControl.addEventListener("click",
    function () {
      if (nativeControlTimer) {
        clearTimeout(nativeControlTimer);
        nativeControlTimer = null;
      }
      if (!send({ type: "openNativeControl" })) {
        settingsNotice("原生控制面板未送達（與原生連線" +
          "中斷），開關狀態以原生面板為準；請再點一次。");
        intentNotice("原生控制面板未送達，請再點一次。");
        return;
      }
      settingsNotice("已送出開啟原生控制面板；若面板" +
        "未開啟，代表訊息未送達，請再點一次。");
      nativeControlTimer = setTimeout(function () {
        nativeControlTimer = null;
        if (!sheetOpen) return;
        settingsNotice("若原生控制面板仍未開啟，代表" +
          "訊息未送達，請再點一次；開關狀態以原生" +
          "面板為準。");
      }, 1200);
    });
  $("btnCloseSettings").addEventListener("click", function () { setSheet(false); });
  $("sheetBackdrop").addEventListener("click", function () { setSheet(false); });
  $("btnSheetStop").addEventListener("click", function () {
    /* P0 停止永遠可用：明確停止不是切換，啟動未確認/stale/
       未啟動/已在等停止確認一律照送 stop（冪等、原生不節流）。 */
    setPendingRun(false);
    send({ type: "stop" });
    setSheet(false);
  });

  /* ---------- 原生快照 -> 畫面 ---------- */
  /* P0 #11：先驗證 schema/seq 才准碰畫面。舊寫法 render 一進來就更新
     lastRenderAt 再存取欄位，中途 throw（欄位缺失/型別錯）會餵飽 stale
     watchdog、殘留上一幀的綠色 clear，且每秒心跳重複 throw 永遠不觸發
     stale。現在：驗證不過或 render 中途 throw，一律不更新
     last/lastRenderAt（不餵 stale watchdog、不給綠）、立即打回
     未就緒（showStale），但推進 lastSeq 並在 stale 畫面雙 rAF
     後 ack——JS/paint 存活證明與安全宣稱分開，原生不把壞包
     誤判 bridge 凍結而重載迴圈（ack 效力仍被擷取錨點封頂，
     stale 畫面非綠）。seq 重複/倒退是亂序/重送，靜默忽略，
     不 showStale 蓋掉較新畫面。只有完整 render 成功才在
     processRender 結尾計時。 */
  function isNum(v) { return typeof v === "number" && isFinite(v); }
  function isBool(v) { return typeof v === "boolean"; }
  function isStr(v) { return typeof v === "string"; }
  function validatePayload(p) {
    if (!p || typeof p !== "object" || Array.isArray(p)) return false;
    if (p.v !== 1) return false;                       // schema 版本（WebBridge.swift）
    if (!isNum(p.seq) || Math.floor(p.seq) !== p.seq || p.seq <= lastSeq)
      return false;                                    // 重複/倒退 seq 不算新快照
    if (!isNum(p.tsMs)) return false;
    /* 快照世代（ack 綁定用）：缺欄視為未知不給綠（舊殼降級
       顯示），帶了必須是非負整數，畸形整包打回。 */
    if ("gen" in p && !(isNum(p.gen) &&
        Math.floor(p.gen) === p.gen && p.gen >= 0)) return false;
    if (!isNum(p.stateAgeMs) || p.stateAgeMs < 0 || p.stateAgeMs > 86400000) return false;  // P0 #7 年齡欄位必填，缺了不可退回收到時刻判 stale
    if (["notReady", "degraded", "clear", "caution", "danger"].indexOf(p.level) < 0)
      return false;
    if (!isStr(p.bannerText) || !p.bannerText || p.bannerText.length > 500 ||
        !isStr(p.nearestArrow) || p.nearestArrow.length > 8 ||
        !isStr(p.nearestTitle) || !p.nearestTitle || p.nearestTitle.length > 200 ||
        !isStr(p.nearestDistance) || p.nearestDistance.length > 100 ||
        !isStr(p.nearestSub) || p.nearestSub.length > 500) return false;
    /* level 與 levelRaw 必須一致，防半套/竄改快照把 danger 洗成 clear */
    var rawByLevel = { notReady: 0, degraded: 1, clear: 2, caution: 3, danger: 4 };
    if (p.levelRaw !== rawByLevel[p.level]) return false;
    if (!isBool(p.settingsOpen)) return false;
    /* modeLabel 為原生模式裁決（偵測中/警告暫停/未就緒…）；舊殼若缺此欄
       不整包打回 stale，傾角覆蓋退回 gateReady 把關（見 renderBody）。 */
    if ("modeLabel" in p && (!isStr(p.modeLabel) || p.modeLabel.length > 100)) return false;
    if (!isBool(p.gateReady) || !isBool(p.isRunning) || !isBool(p.cameraReady) ||
        !isBool(p.tiltValid) || !isBool(p.detectorReady) || !isBool(p.depthReady) ||
        !isBool(p.muted)) return false;
    /* 權限列誠實狀態欄位（新殼必帶；缺了視為無效快照，不顯示假狀態） */
    if (!isBool(p.gyroReady) || !isBool(p.soundReady) ||
        !isBool(p.vibrationReady)) return false;
    /* 第5輪整合D 獨立驗證欄位：缺欄（舊殼）視為未知、fail-closed
       降級（不整包打回，顯示層永不綠）；帶了就必須型別正確，
       null=未知/無目標。id 存在性不整包把關（障礙截斷可能
       丟目標），pickDisplayTarget 查無即不標。 */
    if ("wakeLockHeld" in p && !isBool(p.wakeLockHeld)) return false;
    if ("geometryCalibrated" in p && !isBool(p.geometryCalibrated))
      return false;
    if ("depthScaleCalibrated" in p && !isBool(p.depthScaleCalibrated))
      return false;
    /* depthBackend（實際後端顯示名）欄位可選，舊殼快照
       缺欄/null 放行（顯示標未回報、不給綠），不可因缺欄
       整包打回 stale；未知名稱放行（永不白名單後端名，
       由 depthBackendKind 降級標未知、不宣稱校準）。
       畸形（非字串/空/>64）正規化為未知後端 sentinel
       （Q2 共識第8項），不整包 stale 蓋掉警告顯示；
       sentinel 為合法字串，雙重 validate 冪等。 */
    if ("depthBackend" in p && p.depthBackend != null &&
        !(isStr(p.depthBackend) && p.depthBackend &&
          p.depthBackend.length <= 64))
      p.depthBackend = "未知後端（格式異常）";
    /* 步速顯示欄位：舊殼缺欄放行（退回設定步速顯示）；帶了
       須合規，量測值 null=未量測，來源只收已知集合。 */
    if ("walkSpeedMps" in p && !(p.walkSpeedMps == null ||
        (isNum(p.walkSpeedMps) && p.walkSpeedMps >= 0 &&
         p.walkSpeedMps <= 6))) return false;
    /* walkSpeedSource 未知時 render 降級標「量測/設定」，
       不把關整包；effectiveWalkSpeedMps 缺欄（舊殼）放行，
       帶了須在原生 clamp 範圍 0.6–2.6 內（畸形整包無效，
       與 walkSpeedMps 同規格）。 */
    if ("effectiveWalkSpeedMps" in p &&
        !(isNum(p.effectiveWalkSpeedMps) &&
          p.effectiveWalkSpeedMps >= 0.6 &&
          p.effectiveWalkSpeedMps <= 2.6)) return false;
    /* TTC 門檻（熱更新生效值，說明文案用）：舊殼缺欄/null
       放行（文案標待確認、不寫死預設）；帶了須有限且
       caution > danger，否則文案與判定語意矛盾、整包無效。 */
    if (("dangerTtcSeconds" in p && !(p.dangerTtcSeconds == null ||
          (isNum(p.dangerTtcSeconds) && p.dangerTtcSeconds > 0 &&
           p.dangerTtcSeconds <= 10))) ||
        ("cautionTtcSeconds" in p && !(p.cautionTtcSeconds == null ||
          (isNum(p.cautionTtcSeconds) && p.cautionTtcSeconds > 0 &&
           p.cautionTtcSeconds <= 10))) ||
        (isNum(p.dangerTtcSeconds) && isNum(p.cautionTtcSeconds) &&
         p.cautionTtcSeconds <= p.dangerTtcSeconds)) return false;
    /* 車路層語意驗證（第24項後半，sanitizeRoadAhead）：
       status 白名單/statusText 型別/新鮮度欄位一致性
       不過，整層一致降級 waiting＋過期文案，bev.rangeM
       同步封頂回 displayRangeM（6m）——不無聲 null 讓
       膠囊消失，也不殘留 10m 縮放卻無道路段/膠囊/
       未偵測標籤解釋比例尺（障礙畫得比實際近的假象）。
       roadAhead 缺欄/null（舊殼）視為 off；但 bev 已
       延伸 10m 卻無車路 DTO 同樣是新鮮度欄位不一致，
       一併降級揭露。bev 本身畸形由下方 bev 驗證整包
       打回，此處只讀 rangeM 做一致性對照。 */
    var bevRangeV = (p.bev && typeof p.bev === "object" &&
        !Array.isArray(p.bev) && isNum(p.bev.rangeM)) ?
      p.bev.rangeM : null;
    if ("roadAhead" in p && p.roadAhead != null) {
      p.roadAhead = sanitizeRoadAhead(p.roadAhead, bevRangeV);
    } else if (bevRangeV != null && bevRangeV > 6) {
      p.roadAhead = degradedRoadAhead();
    }
    if (p.roadAhead && bevRangeV != null &&
        bevRangeV !== p.roadAhead.displayRangeM)
      p.bev.rangeM = p.roadAhead.displayRangeM;
    /* Q5 結構化降級：sanitize 畸形換 sentinel，不整包
       打回也不丟棄降級證據（見 sanitizeDegradedReasons）。 */
    sanitizeDegradedReasons(p);
    if ("warnTargetId" in p && !(p.warnTargetId == null ||
        (isStr(p.warnTargetId) && p.warnTargetId &&
         p.warnTargetId.length <= 128))) return false;
    if ("nearestId" in p && !(p.nearestId == null ||
        (isStr(p.nearestId) && p.nearestId &&
         p.nearestId.length <= 128))) return false;
    if ("depthFresh" in p && !(p.depthFresh == null ||
        isBool(p.depthFresh))) return false;
    /* 深度實時 fps：舊殼缺欄/null 放行（顯示 —）；
       帶了須 0–240 有限值，畸形整包無效。 */
    if ("depthFps" in p && !(p.depthFps == null ||
        (isNum(p.depthFps) && p.depthFps >= 0 &&
         p.depthFps <= 240))) return false;
    /* 效能監測 display-only：舊殼缺欄/null 放行顯示 —；
       gpuPercent iOS 無公開 API 恆 null，帶值須 0–100。 */
    if ("cpuPercent" in p && !(p.cpuPercent == null ||
        (isNum(p.cpuPercent) && p.cpuPercent >= 0 &&
         p.cpuPercent <= 100))) return false;
    if ("gpuPercent" in p && !(p.gpuPercent == null ||
        (isNum(p.gpuPercent) && p.gpuPercent >= 0 &&
         p.gpuPercent <= 100))) return false;
    if ("memoryMB" in p && !(p.memoryMB == null ||
        (isNum(p.memoryMB) && p.memoryMB >= 0 &&
         p.memoryMB <= 8192))) return false;
    if ("thermalState" in p && !(p.thermalState == null ||
        ["nominal", "fair", "serious", "critical", "unknown"]
          .indexOf(p.thermalState) >= 0)) return false;
    if ("depthAgeMs" in p && !(p.depthAgeMs == null ||
        (isNum(p.depthAgeMs) && Math.floor(p.depthAgeMs) === p.depthAgeMs &&
         p.depthAgeMs >= 0 && p.depthAgeMs <= 86400000))) return false;
    if (!isNum(p.tiltDeg) || p.tiltDeg < -180 || p.tiltDeg > 180 ||
        !isNum(p.rollDeg) || p.rollDeg < -180 || p.rollDeg > 180 ||
        !isNum(p.blindZoneM) || p.blindZoneM < 0 || p.blindZoneM > 99 ||
        !isNum(p.hfovDeg) || p.hfovDeg < 10 || p.hfovDeg > 180 ||
        !isNum(p.fps) || p.fps < 0 || p.fps > 240 ||
        !isNum(p.muteRemaining) || Math.floor(p.muteRemaining) !== p.muteRemaining ||
        p.muteRemaining < 0 || p.muteRemaining > 30) return false;
    /* BEV 參數與頂層欄位同源，漂移即整包無效（fail-closed）。
       例外 bev.rangeM（第24項）：它只是道路顯示層的比例尺
       （原生與 roadAhead.displayRangeM 同源同值，只出 6/10），
       畸形/交叉不一致不殺整包——警告/障礙照常，只降道路層
       並縮回 6m。舊法 rangeM 超出 1–20 整包 stale 蓋掉警告，
       1–20 內的非 6/10 值（如 7/20）與 displayRangeM 不一致
       也照單全收，比例尺與膠囊/標籤互相矛盾。 */
    var bevP = p.bev;
    if (!bevP || typeof bevP !== "object" || Array.isArray(bevP)) return false;
    if (!isNum(bevP.corridorHalfM) || bevP.corridorHalfM <= 0 ||
        bevP.corridorHalfM > 3 ||
        !isNum(bevP.hfovDeg) || Math.abs(bevP.hfovDeg - p.hfovDeg) > 0.2 ||
        !isNum(bevP.blindZoneM) ||
        Math.abs(bevP.blindZoneM - p.blindZoneM) > 0.02 ||
        bevP.gateReady !== p.gateReady) return false;
    /* Q5 bev.maxCoveredM/coverageReady：舊殼缺欄放行
       （coverageReadyOf/green 複驗把關）；帶了須合規
       （0–6m 連續覆蓋、布林），畸形整包無效，不讓
       任意值進覆蓋判定。 */
    if ("maxCoveredM" in bevP &&
        !(isNum(bevP.maxCoveredM) &&
          bevP.maxCoveredM >= 0 &&
          bevP.maxCoveredM <= DETECT_CAP_M)) return false;
    if ("coverageReady" in bevP &&
        !isBool(bevP.coverageReady)) return false;
    /* rangeM × displayRangeM 交叉驗證：道路層存在（已通過
       上方驗證，displayRangeM ∈ {6,10}）時 rangeM 須與之
       嚴格相等；道路層缺欄/null/已降級拿掉時只准 6（舊殼
       無道路層，10m 縮放無標籤可解釋）。不一致（含
       rangeM 非數/缺欄/非 6、10）一律縮回 6：道路層本就
       宣稱 6m 者保留（waiting/error/poorGPS 降級膠囊在
       6m 本就可見，段繪製以 rangeM>6 把關不畫），抹掉它
       反而讓降級無聲；宣稱 10m 者與縮回的比例尺矛盾，
       整層一致降級 waiting＋過期文案（第24項後半），
       不信任半套值續畫道路段/膠囊、也不無聲拿掉。
       此正規化冪等：render/processRender 雙重驗證第
       二次看到的是 6＋6 或 null＋6，一致放行。 */
    var expectRangeM = p.roadAhead ? p.roadAhead.displayRangeM
                                   : BEV_RANGE;
    if (bevP.rangeM !== expectRangeM) {
      if (expectRangeM !== BEV_RANGE)
        p.roadAhead = degradedRoadAhead();
      bevP.rangeM = BEV_RANGE;
    }
    /* bev.visiblePolygon：null/缺欄=原生未給（保守重建）；帶了
       必須是 3–128 點 [lat,dist] 有限值環，型別畸形整包無效，
       不畫半套覆蓋宣稱。此處只把關型別/粗範圍，形狀（配對列
       環）/物理範圍（rangeM、FOV 斜率上限）/前緣（盲區雙向、
       走廊相交）的語意驗證在 nativeVisiblePolygon——不合規只
       不宣稱覆蓋（全暗+未知、綠色前置不成立），不整包 stale
       蓋掉警告顯示。 */
    if ("visiblePolygon" in bevP && bevP.visiblePolygon != null) {
      var vp = bevP.visiblePolygon;
      if (!Array.isArray(vp) || vp.length < 3 || vp.length > 128)
        return false;
      for (var vi = 0; vi < vp.length; vi++) {
        var vpt = vp[vi];
        if (!Array.isArray(vpt) || vpt.length !== 2 ||
            !isNum(vpt[0]) || vpt[0] < -20 || vpt[0] > 20 ||
            !isNum(vpt[1]) || vpt[1] < 0 || vpt[1] > 20) return false;
      }
    }
    var s = p.settings;
    if (!s || typeof s !== "object" || Array.isArray(s)) return false;
    if (!isNum(s.phoneHeightM) || s.phoneHeightM < 0.8 || s.phoneHeightM > 1.4 ||
        !isNum(s.longEdgeFovDeg) || s.longEdgeFovDeg < 40 || s.longEdgeFovDeg > 85 ||
        !isNum(s.depthScale) || s.depthScale < 0.5 || s.depthScale > 2.0 ||
        !isNum(s.walkSpeed) || s.walkSpeed < 0.6 || s.walkSpeed > 2.2) return false;
    if (!isBool(s.soundOn) || !isBool(s.vibrationOn) || !isBool(s.depthOn) ||
        !isBool(s.previewOn)) return false;
    if ("perfOn" in s && !isBool(s.perfOn)) return false;
    if (!Array.isArray(p.obstacles) || p.obstacles.length > 64) return false;
    /* Set 而非 {}：id="__proto__"/"constructor"/"toString" 不可
       prototype pollution 或被繼承屬性誤判重複而整包 stale */
    var seenIds = new Set();
    for (var i = 0; i < p.obstacles.length; i++) {
      var o = p.obstacles[i];
      if (!o || typeof o !== "object" || Array.isArray(o)) return false;
      if (!isStr(o.id) || !o.id || o.id.length > 128 || seenIds.has(o.id))
        return false;
      seenIds.add(o.id);
      /* superClass 未知→"unknown"（Q2 共識第9項）：
         display-only 分級，新殼新類別走 thinBox
         unknown fallback，不整包 stale；level 維持
         嚴格（下方）。 */
      if (["vehicle", "person", "static", "unknown"]
            .indexOf(o.superClass) < 0)
        o.superClass = "unknown";
      if (!isStr(o.label) || !o.label || o.label.length > 100 ||
          !isStr(o.distText) || o.distText.length > 100 ||
          !isStr(o.distRangeText) || o.distRangeText.length > 100 ||
          !isStr(o.ttcText) || o.ttcText.length > 100 ||
          !isStr(o.srcText) || o.srcText.length > 100) return false;
      /* 顏色必須與等級一致（danger 紅/caution 黃/clear 綠）：
         只驗三色集合會放行 danger 障礙配綠色，假安全。 */
      var colorByLevel = { danger: "#ff4545", caution: "#ffc531",
                           clear: "#2ee66b" };
      if (o.color !== colorByLevel[o.level]) return false;
      if (!(o.dist == null || (isNum(o.dist) && o.dist >= 0 && o.dist <= 50)))
        return false;
      if (!(o.lat == null || (isNum(o.lat) && o.lat >= -20 && o.lat <= 20)))
        return false;
      if (!isNum(o.bearing) || o.bearing < -180 || o.bearing > 180) return false;
      if (!(o.widthM == null || (isNum(o.widthM) && o.widthM >= 0.05 && o.widthM <= 12))) return false;
      /* heightM：ARKit 牆面 planeExtent.height，舊殼無此欄 */
      if (!(o.heightM == null || (isNum(o.heightM) && o.heightM >= 0.05 && o.heightM <= 12))) return false;
      /* safetyHalfWidthM/widthTruncated（右牆維修 B）：
         缺欄（舊殼）放行——unknown 走舊安全直徑縮小
         fallback；present 必須合規（null=未知放行，
         數值驗範圍、截斷旗標驗布林），畸形整包無效。 */
      if ("safetyHalfWidthM" in o && o.safetyHalfWidthM != null &&
          !(isNum(o.safetyHalfWidthM) &&
            o.safetyHalfWidthM >= 0 &&
            o.safetyHalfWidthM <= 6)) return false;
      if ("widthTruncated" in o && o.widthTruncated != null &&
          !isBool(o.widthTruncated)) return false;
      if (["clear", "caution", "danger"].indexOf(o.level) < 0) return false;
      if (o.levelRaw !== rawByLevel[o.level]) return false;
      if (!isBool(o.inCorridor) || !isBool(o.tooClose) || !isBool(o.depthUnknown))
        return false;
    }
    /* retainedGhosts（PDR display-only 幽靈）：舊殼缺欄
       放行=空；present 逐筆驗，畸形筆丟棄不整包打回
       （幽靈是顯示層，不可拖垮警告快照）。 */
    if ("retainedGhosts" in p && p.retainedGhosts != null) {
      if (!Array.isArray(p.retainedGhosts)) p.retainedGhosts = [];
      else p.retainedGhosts = p.retainedGhosts.filter(function (g) {
        return g && typeof g === "object" &&
          isNum(g.distM) && g.distM >= -20 && g.distM <= 20 &&
          isNum(g.latM) && g.latM >= -20 && g.latM <= 20 &&
          isNum(g.weight) && g.weight >= 0 && g.weight <= 1 &&
          isNum(g.ageSeconds) && g.ageSeconds >= 0 &&
          g.ageSeconds <= 60;
      }).slice(0, 16);
    }
    /* sideWalls（深度點雲 RANSAC 左右側牆）：舊殼缺欄放行
       （不畫線）；帶了須合規，hasWall 時距離必填。 */
    if ("sideWalls" in p && p.sideWalls != null) {
      var sw = p.sideWalls;
      if (!sw || typeof sw !== "object" || Array.isArray(sw)) return false;
      var swSides = [sw.left, sw.right];
      for (var si = 0; si < 2; si++) {
        var sd = swSides[si];
        if (!sd || typeof sd !== "object" || Array.isArray(sd)) return false;
        if (!isBool(sd.hasWall)) return false;
        if (!(sd.distanceM == null ||
              (isNum(sd.distanceM) && sd.distanceM >= 0 &&
               sd.distanceM <= 20))) return false;
        if (sd.hasWall && sd.distanceM == null) return false;
        if (!isNum(sd.confidence) || sd.confidence < 0 ||
            sd.confidence > 1) return false;
      }
      /* attitudeStatus 新欄：缺欄（舊殼）放行標未確認；
         未知值降級標註不整包打回；型別錯才拒。 */
      if ("attitudeStatus" in sw && sw.attitudeStatus != null &&
          typeof sw.attitudeStatus !== "string") return false;
      if ("imuDelayMs" in sw && sw.imuDelayMs != null &&
          !(isNum(sw.imuDelayMs) && sw.imuDelayMs >= 0)) return false;
    }
    return true;
  }

  /* VoiceOver 播報：liveAlert（assertive）寫警告，liveStatus（polite）
     寫一般狀態。只在 renderBody 完整成功後呼叫（見 renderBody 尾），
     不可在畫面還沒畫好/中途 throw 前先播假安全。
     key 去數字（距離/TTC/盲區公尺/降級項數每秒變）；degraded 原因
     清單會抖動（深度更新中、FPS、靜音倒數），同等級 degraded/
     notReady 原因變化至少間隔 20 秒才重播，升級/換方向/換障礙
     （danger/caution key 變化）立即播。離開該狀態清空對側
     live region 並重置 key，同一狀態再出現能再播。 */
  var lastLiveAlertKey = "", lastLiveStatusKey = "";
  var lastLiveRoadKey = "", lastLiveRoadAt = 0;
  var lastLiveRoadStatus = "";
  var lastLiveAlertAt = 0, lastLiveStatusAt = 0, lastLiveLevel = "";
  var recentLiveKeys = Object.create(null);
  function recentlyAnnounced(key, now) {
    var t = recentLiveKeys[key];
    return t != null && now - t < 20000;
  }
  function markAnnounced(key, now) {
    recentLiveKeys[key] = now;
    Object.keys(recentLiveKeys).forEach(function (k) {
      if (now - recentLiveKeys[k] >= 20000) delete recentLiveKeys[k];
    });
  }
  /* stale 播報 epoch 閘門（第21-32項）：stale 進入只清
     一次去重（同 epoch 重複 announceStale 不重清/不重
     播），恢復同文案可再播；stale 抖動（3 秒內再入）
     不洗版；恢復播報最短間隔 3 秒、urgent 例外。 */
  function createStaleAnnounceGate() {
    var state = "live", epoch = 0;
    var lastStaleAnnounceAt = -1e18, lastRecoveryAt = -1e18;
    return {
      enterStale: function (now) {
        if (state === "stale")
          return { announce: false, clear: false, epoch: epoch };
        if (state === "recoveryPending") {
          state = "stale";
          return { announce: false, clear: false, epoch: epoch };
        }
        state = "stale"; epoch++;
        var announce = now - lastStaleAnnounceAt >= 3000;
        if (announce) lastStaleAnnounceAt = now;
        return { announce: announce, clear: true, epoch: epoch };
      },
      tryRecovery: function (now, urgent) {
        if (state === "live") return true;
        if (!urgent && now - lastRecoveryAt < 3000) {
          state = "recoveryPending";
          return false;
        }
        state = "live"; lastRecoveryAt = now;
        return true;
      },
      epoch: function () { return epoch; }
    };
  }
  var staleAnnounceGate = createStaleAnnounceGate();
  /* announce 節流決策（Q2 共識第12/13項）：urgent
     不繞過全部節流——同內容去重恆擋；首次進入
     （等級/狀態變化）不被 20 秒去重擋；同等級內容
     變化至少間隔 1 秒合併重複；非 urgent 維持
     20 秒去重＋等級變化。now 一律 monotonic
     （performance.now），不用 wall clock。 */
  function announceDecision(key, lastKey, recent,
                            levelChanged, urgent,
                            now, lastAt) {
    if (key === lastKey) return false;
    if (urgent) {
      if (levelChanged) return true;
      if (recent) return false;
      return now - lastAt >= 1000;
    }
    return !recent &&
      (levelChanged || now - lastAt >= 20000);
  }
  function liveKeyText(t) {
    return String(t || "").replace(/[0-9]+(\.[0-9]+)?/g, "#")
      .replace(/等#項/g, "").replace(/\s+/g, " ");
  }
  /* 前方車路 VoiceOver 播報（第23項）：車路膠囊只畫在
     canvas，VO 使用者原本完全聽不到入路/onRoad/側邊/
     降級狀態。獨立 polite region（liveRoad）不與警告
     assertive/一般狀態互搶，display-only 不升級 assertive。
     可見條件與膠囊同一謂詞（roadStatusVisible）：off/
     精確 noRoad 不播避噪音，離開可見狀態清空 region 並
     重置 key，同狀態再出現能再播。key 去數字防距離逐秒
     洗版，改以入路距離粗分桶（>6/3–6/1.5–3/<1.5）觸發
     接近進展播報；onRoad/側邊再入立即播，其餘同 key
     20 秒內不重播、相鄰播報至少間隔 3 秒（GPS 跳動
     防抖，未播不落 key，後續幀補播）。顯示擴大到
     10m 時明示僅地圖層、偵測上限仍 6m，不讓播報
     暗示 6–10m 已偵測。BEV canvas aria-label 同步帶
     車路狀態，VO 巡覽到雷達圖也讀得到（只在變化時寫）。 */
  function announceRoad(p, now) {
    var roadEl = $("liveRoad");
    var ra = roadAheadOf(p);
    var rangeM = (p.bev && isNum(p.bev.rangeM)) ?
      p.bev.rangeM : BEV_RANGE;
    var label = (p.isRunning && ra &&
        roadStatusVisible(ra, rangeM)) ?
      roadStatusLabel(ra) : "";
    var bevEl = $("bev");
    if (bevEl) {
      var bevLabel = "3D 雷達圖：障礙物相對你的位置與距離" +
        (label ? "。" + label : "");
      if (bevEl.getAttribute("aria-label") !== bevLabel)
        bevEl.setAttribute("aria-label", bevLabel);
    }
    if (!roadEl) return;
    if (!label) {
      if (lastLiveRoadKey) {
        lastLiveRoadKey = "";
        lastLiveRoadStatus = "";
        roadEl.textContent = "";
      }
      return;
    }
    var nearest = (isNum(ra.nearestRoadM) &&
        ra.nearestRoadM >= 0 && ra.nearestRoadM <= 10) ?
      ra.nearestRoadM : null;
    var bucket = nearest == null ? "na" :
      nearest > 6 ? "far" : nearest > 3 ? "mid" :
      nearest >= 1.5 ? "near" : "edge";
    var key = ra.status + "|" + (ra.onRoad === true) + "|" +
      (ra.sideRoad === true) + "|" + bucket + "|" +
      liveKeyText(label);
    if (key === lastLiveRoadKey) return;
    var urgent = ra.onRoad === true || ra.status === "onRoad" ||
      ra.sideRoad === true || ra.status === "sideRoad";
    /* urgent 不繞過全部節流（第13項）：首次進入該
       status 立即播，同 status 重複合併/20 秒去重；
       非 urgent 另守相鄰 3 秒。 */
    var statusChanged = ra.status !== lastLiveRoadStatus;
    if (urgent) {
      if (!announceDecision(key, lastLiveRoadKey,
            recentlyAnnounced("R|" + key, now),
            statusChanged, true, now, lastLiveRoadAt))
        return;
    } else if (recentlyAnnounced("R|" + key, now) ||
        now - lastLiveRoadAt < 3000) return;
    lastLiveRoadKey = key;
    lastLiveRoadStatus = ra.status;
    lastLiveRoadAt = now;
    markAnnounced("R|" + key, now);
    roadEl.textContent = label +
      (rangeM > 6 && label.indexOf("未偵測") < 0 &&
       label.indexOf("偵測上限") < 0 ?
        "。雷達顯示擴大至 10 公尺僅為地圖道路層，" +
        "障礙偵測上限仍為 6 公尺，6 到 10 公尺未偵測，" +
        "不代表安全" : "");
  }
  function announceLive(p) {
    var alertEl = $("liveAlert"), statusEl = $("liveStatus");
    if (!alertEl || !statusEl) return;
    var ds = displayState(p);
    var eff = ds.eff;
    var assertive = eff === "danger" || eff === "caution" ||
      eff === "notReady" || (p.isRunning && !p.gateReady);
    /* monotonic 時鐘（第13項）：牆鐘跳變不延長/縮短
       去重窗。 */
    var now = monoNow();
    /* 恢復播報閘門：stale 後首播受最短間隔約束
       （恢復穩定後播），danger/caution urgent 例外；
       被擋不落 key，後續幀到期補播。stale epoch 已
       清 20 秒去重，恢復不被去重擋。 */
    if (!staleAnnounceGate.tryRecovery(
          now, eff === "danger" || eff === "caution"))
      return;
    var levelChanged = eff !== lastLiveLevel;
    /* VO 與橫幅同源 effectiveBannerText（第12項）；
       danger/caution 原文保留，附降級與方向阻擋
       短詞。 */
    var banner = effectiveBannerText(p, ds);
    var title = effectiveNearestTitle(p, ds);
    if (assertive) {
      var vibOff = p.nearestSub && p.nearestSub.indexOf("震動不可用") >= 0;
      var reason = (eff === "danger" || eff === "caution") ?
        degradedShortReason(p) : null;
      var blocked = directionBlockedText(p);
      var key = eff + "|" + liveKeyText(banner) + "|" +
        liveKeyText(title) + "|" + (vibOff ? "vibOff" : "") +
        "|" + (reason || "") + "|" + blocked;
      var urgent = eff === "danger" || eff === "caution";
      if (announceDecision(key, lastLiveAlertKey,
            recentlyAnnounced("A|" + key, now),
            levelChanged, urgent, now, lastLiveAlertAt)) {
        lastLiveAlertKey = key;
        lastLiveAlertAt = now;
        markAnnounced("A|" + key, now);
        alertEl.textContent = banner +
          (title && banner.indexOf(title) < 0 ?
            "。" + title +
            (p.nearestDistance ? "，" + p.nearestDistance : "") : "") +
          (blocked && banner.indexOf("不給閃避方向") < 0 ?
            "。" + blocked : "") +
          (reason ? "。前方未全覆蓋（" + reason +
            (degradedReasonItems(p, true).length > 1 ?
              " 等" + degradedReasonItems(p, true).length +
              "項" : "") + "）" : "") +
          (vibOff ? "。震動不可用，請靠聲音與畫面" : "");
      }
      if (lastLiveStatusKey) { lastLiveStatusKey = ""; statusEl.textContent = ""; }
    } else {
      var skey = eff + "|" + liveKeyText(banner);
      if (skey !== lastLiveStatusKey &&
          !recentlyAnnounced("S|" + skey, now) &&
          (levelChanged || eff !== "degraded" ||
           now - lastLiveStatusAt >= 20000)) {
        lastLiveStatusKey = skey;
        lastLiveStatusAt = now;
        markAnnounced("S|" + skey, now);
        statusEl.textContent = banner;
      }
      if (lastLiveAlertKey) { lastLiveAlertKey = ""; alertEl.textContent = ""; }
    }
    lastLiveLevel = eff;
    /* 車路獨立 polite region：警告 assertive 期間亦照常
       更新，VO 依 polite 排隊不打斷警告播報。 */
    announceRoad(p, now);
  }
  /* stale 是 assertive 警告：狀態中斷本身要播報，不只畫面變灰。 */
  function announceStale(msg) {
    try {
      var gate = staleAnnounceGate.enterStale(monoNow());
      var alertEl = $("liveAlert");
      if (gate.announce && alertEl) {
        lastLiveAlertKey = "stale";
        alertEl.textContent = msg;
      } else if (gate.clear) {
        lastLiveAlertKey = "stale";
      }
      if (!gate.clear) return;  // 同 epoch 只清一次
      /* 清去重一次：恢復後同文案可再播（20 秒去重不擋）。 */
      recentLiveKeys = Object.create(null);
      lastLiveStatusKey = "";
      lastLiveLevel = "stale"; lastLiveAlertAt = monoNow();
      var statusEl = $("liveStatus");
      if (statusEl) statusEl.textContent = "";
      /* 車路狀態同屬中斷前殘留：清空不冒充即時提示，
         重置 key 使恢復後同狀態能再播。 */
      lastLiveRoadKey = "";
      lastLiveRoadStatus = "";
      var roadEl = $("liveRoad");
      if (roadEl) roadEl.textContent = "";
      var bevEl = $("bev");
      if (bevEl) bevEl.setAttribute("aria-label",
        "3D 雷達圖：狀態更新中斷，前方未知");
    } catch (e) {}
  }

  /* fail-closed 畫面：狀態中斷/快照無效/render 例外共用。本身永不 throw
     （它就是例外路徑的落點）；安全面（橫幅/巨字卡）先寫，BEV 最後且
     獨立 try，畫布壞掉不擋橫幅。冪等只限「已畫完」：DOM/BEV 任一
     重畫失敗不 latch，後續呼叫/重試計時器補畫失敗的那一半，
     避免壞快照 10Hz 重複刷 DOM、也不讓舊畫面永久殘留。 */
  /* stale 期間停用啟動/靜音/設定控制（停止鈕保留）：狀態不明時
     不讓使用者以為操作有生效；恢復 render 成功後重新啟用。 */
  function setControlsEnabled(enabled) {
    try {
      settingEls.forEach(function (row) {
        var el = $(row[0]); if (el) el.disabled = !enabled;
      });
      /* 恢復啟用不可把相對/未知後端的 depthScale 一併
         啟用：依最新快照實際後端重套停用/標示。 */
      if (enabled && last) updateDepthScaleControl(last);
      $("btnClearSettings").disabled = !enabled;
      /* 設定鈕保持可用：sheet 內的停止鈕是 stale 時的第二停止路徑，
         設定欄位本身已停用，不會誤改。 */
      $("btnSettings").disabled = false;
      if (!enabled) {
        /* P0 停止永遠可用：stale/未啟動/狀態未知皆不封停止鈕 */
        $("btnStart").disabled = false;
        $("btnMute").disabled = true;
      }
    } catch (e) {}
  }
  /* stale BEV 重畫：先試完整 drawBev（閘門關/未偵測/無障礙的
     灰色圖；last 為 null 時用合成空快照，不再跳過不畫）。完整
     重畫 throw（payload 欄位異常/canvas 尺寸異常等）時退回不
     依賴 payload 的最小清除：清畫布 + 灰底 + 未知文案，保證
     舊雷達不殘留。兩者皆 throw（context 失效等）回 false，
     由 showStale 排重試，不 latch。最小清除成功即算畫完，
     不每 500ms 重試注定失敗的完整 drawBev 造成閃爍。 */
  function drawStaleBev() {
    try {
      drawBev(last ? Object.assign({}, last,
        { gateReady: false, isRunning: false, obstacles: [] }) :
        { level: "notReady", gateReady: false, isRunning: false,
          obstacles: [] });
      return true;
    } catch (e) {}
    try {
      if (!bctx) bctx = bev.getContext("2d");
      var s = fitCanvas(bev);
      bctx.setTransform(s.dpr, 0, 0, s.dpr, 0, 0);
      bctx.clearRect(0, 0, s.w, s.h);
      bctx.fillStyle = "#C8CCCF"; bctx.fillRect(0, 0, s.w, s.h);
      bctx.fillStyle = "rgba(60,70,80,.95)";
      bctx.font = "700 13px 'PingFang TC',sans-serif";
      bctx.textAlign = "center"; bctx.textBaseline = "middle";
      bctx.fillText("狀態未知 · 前方未知", s.w / 2, Math.min(24, s.h / 2));
      bctx.textAlign = "left";
      return true;
    } catch (e) {}
    /* fitCanvas 本身失敗時用畫布現有尺寸硬清，不依賴版面量測 */
    try {
      if (!bctx) bctx = bev.getContext("2d");
      if (!(bev.width > 0) || !(bev.height > 0)) return false;
      bctx.setTransform(1, 0, 0, 1, 0, 0);
      bctx.clearRect(0, 0, bev.width, bev.height);
      bctx.fillStyle = "#C8CCCF";
      bctx.fillRect(0, 0, bev.width, bev.height);
      return true;
    } catch (e) { return false; }
  }
  /* stale 未畫完時的自癒重試：不靠下一個外部事件（驗證失敗
     進 stale 時 100ms 輪詢未必再呼叫 showStale）。500ms 節奏
     有界重試，畫完或新快照恢復（staleShown 清除）即停。 */
  function scheduleStaleRetry() {
    if (staleRetryTimer) return;
    staleRetryTimer = setTimeout(function () {
      staleRetryTimer = null;
      if (staleShown && !(staleDomPainted && staleBevPainted))
        showStale();
    }, 500);
  }
  function showStale() {
    /* 已 stale 且 DOM/BEV 都真的畫完才冪等返回；任一半失敗
       就只補畫失敗的那一半（見 staleDomPainted 註解）。 */
    if (staleShown && staleDomPainted && staleBevPainted) return;
    var firstEntry = !staleShown;
    staleShown = true;
    if (firstEntry) {
      /* 強制重畫路徑（failRender forceRedraw/過期快照）先把
         staleShown 清掉再進來，此處重置畫完旗標確保全重畫，
         不被上一輪的 painted 旗標跳過。副作用（取消未確認
         意圖/停用控制）只在首次進入做：補畫重試不可取消
         使用者在 stale 期間按下的停止意圖。 */
      staleDomPainted = false; staleBevPainted = false;
      if (depthExpiryTimer) {
        clearTimeout(depthExpiryTimer); depthExpiryTimer = null;
      }
      /* 未確認意圖一律取消：stale 時不可重送啟動/靜音/清除，
         按鈕退回最後已知狀態（停止路徑保留）。 */
      clearPendingRun();
      clearPendingMute();
      cancelClearRetry();
      if (sheetIntentTimer) { clearTimeout(sheetIntentTimer); sheetIntentTimer = null; }
      setControlsEnabled(false);
      lastBannerKey = ""; lastNearestHtml = ""; lastListKey = "";
    }
    var wasRunning = !!(last && last.isRunning);
    var msg = "⚠ 狀態更新中斷，無法確認前方是否安全";
    var sub = wasRunning ?
      "警告聲音與震動狀態未知，請停下並自己看路；可按「停止」，持續中斷請重新開啟 App" :
      "請自己看路；持續中斷請重新開啟 App";
    if (!staleDomPainted) try {
      announceStale(msg + "。" + sub);
      var boot = $("bootLoader");
      if (boot && !last) {
        boot.innerHTML =
          "<div>⚠ 介面未收到原生狀態</div><p>無法確認前方是否安全，請自己看路並重新開啟 App</p>";
      }
      /* 全面清除：banner/巨字/BEV/傾角覆蓋/idle/按鈕/設定頁狀態
         一律打回未知，不殘留上一幀的綠色、距離、權限或模型狀態 */
      $("banner").textContent = msg;
      $("banner").className = "banner inert-target show slate";
      $("globalBanner").textContent = msg;
      $("globalBanner").className = "global-banner show slate";
      $("bevWrap").className = "bev-wrap inert-target paused";
      $("tiltOverlay").classList.remove("show");
      $("tiltOverlay").innerHTML = "";
      var staleSpeed = $("speedChip");
      lastSpeedChipHtml = "";
      if (staleSpeed) {
        staleSpeed.textContent = "步速 —";
        staleSpeed.setAttribute("aria-label", "走路速度未知");
      }
      $("idleMsg").classList.add("hidden");
      $("nearestCard").className = "nearest-card inert-target level-unknown";
      $("nearestPill").innerHTML =
        '<span class="nearest-arrow" aria-hidden="true">?</span>' +
        '<span class="nearest-text"><b class="nearest-line1">無法確認前方</b>' +
        '<div class="nearest-sub">' + esc(sub) + '</div></span>';
      paintStartButton(wasRunning, false);
      var mute = $("btnMute");
      mute.textContent = "靜音未知";
      mute.className = "btn side";
      mute.disabled = true;
      mute.setAttribute("aria-pressed", "false");
      mute.setAttribute("aria-label", "靜音未知，狀態更新中斷");
      setHint("muteHint", "狀態更新中斷，靜音狀態未知，暫不可操作");
      setHint("sheetStopHint",
        "狀態更新中斷；點按送出停止並關閉設定");
      setHint("settingsHint",
        "開啟設定；狀態更新中斷，設定欄位已停用，設定內可停止");
      setHint("clearSettingsHint",
        "狀態更新中斷，設定已停用，暫不可清除；實際狀態以原生恢復回送為準。");
      var sheetStop = $("btnSheetStop");
      /* P0 凍結/未啟動/stale 停止永遠可用（原生實際狀態未知） */
      sheetStop.textContent = "停止";
      sheetStop.disabled = false;
      ["permCamera", "permGyro", "permAudio", "permVib", "permWake"]
        .forEach(function (id) { var el = $(id); if (el) el.textContent = "狀態未知"; });
      $("modelStatusText").textContent =
        "狀態更新中斷，模型與深度狀態未知，未知障礙層不可確認。" +
        IMAGE_PRIVACY_TEXT + "。";
      $("dotModel").className = "dot err";
      $("modelState").textContent = "狀態未知";
      $("dotCam").className = "dot err";
      $("camState").textContent = "狀態未知";
      $("fpsPill").classList.remove("fps-warn");
      $("fpsVal").textContent = "狀態未知";
      $("dotDepth").className = "dot err";
      $("depthState").textContent = "狀態未知";
      /* stale 時實際後端同樣未知：depthScale 標籤不殘留
         上一幀後端名冒充現況（輸入已由 setControlsEnabled
         停用，恢復 render 時依新快照重寫）。 */
      var dsState = $("depthScaleState");
      if (dsState) dsState.textContent = "（狀態更新中斷，實際後端未知）";
      $("angleNum").textContent = "—°";
      var st = $("angleState");
      st.textContent = "狀態未知";
      st.className = "angle-state bad";
      $("angleSrc").textContent = "—";
      $("needle").classList.add("needle-off");
      $("angleHint").textContent =
        "狀態更新中斷，傾角與盲區無法確認，請停下並自己看路。";
      var list = $("obsList");
      if (list) {
        list.innerHTML = "";
        var empty = document.createElement("span");
        empty.className = "obs-empty paused";
        empty.textContent = "狀態更新中斷，障礙物狀態未知";
        list.appendChild(empty);
      }
      settingsNotice("狀態更新中斷，設定已停用；實際狀態以原生恢復回送為準。");
      applyModalInert();
      staleDomPainted = true;
    } catch (e) { staleDomPainted = false; }
    /* BEV 與 DOM 分開補畫：DOM 中途 throw 不擋雷達清除，
       雷達失敗也不重刷已畫好的橫幅/巨字。 */
    if (!staleBevPainted) staleBevPainted = drawStaleBev();
    if (!(staleDomPainted && staleBevPainted)) scheduleStaleRetry();
  }

  function renderBody(p) {
    observeClearWatch(p);
    /* 狀態帶 + 設定開著時的全域橫幅（同源同文案）。
       cache key 含全部顏色輸入（等級/文案/閘門/啟動/障礙最高
       等級/有效等級）：只含 level+text 時 gateReady 翻轉而文案
       不變，綠色會殘留且與巨字卡不一致。 */
    var ds = displayState(p);
    /* 橫幅/globalBanner/巨字卡/VO 共用 effective
       文案（第12項）；bannerKey 納入 effective 文字，
       降級原因變化即重畫不殘留 ✓。 */
    var bannerText = effectiveBannerText(p, ds);
    /* 主畫面短版（等級+動作+降級項數，橫向再縮）；
       globalBanner（sheet 開時可見）保留全文，
       VO 同全文——完整理由不因短版遺失。key 含
       短版與方向，旋轉/降級項數變化即重畫。 */
    var landscapeNow = window.innerWidth >
      window.innerHeight;
    var bannerShort = shortBannerText(p, ds, landscapeNow);
    var bannerKey = [p.level, ds.eff, ds.cls, bannerText,
      bannerShort, landscapeNow,
      p.gateReady, p.isRunning, ds.omax, ds.green].join("|");
    if (bannerKey !== lastBannerKey) {
      lastBannerKey = bannerKey;
      $("banner").textContent = bannerShort;
      $("banner").className = "banner inert-target show" +
        (ds.cls ? " " + ds.cls : "");
      $("globalBanner").textContent = bannerText;
      $("globalBanner").className = "global-banner show" +
        (ds.cls ? " " + ds.cls : "");
    }
    /* announceLive 移到 renderBody 尾：畫面完整畫好才播報 */

    /* BEV 邊框 / 預覽小窗狀態 */
    var wrapEl = $("bevWrap");
    wrapEl.classList.toggle("danger", p.gateReady && ds.eff === "danger");
    wrapEl.classList.toggle("caution", p.gateReady && ds.eff === "caution");
    wrapEl.classList.toggle("paused", p.isRunning && !p.gateReady);
    var previewOnNow = !!(p.isRunning && p.settings &&
      p.settings.previewOn);
    if ($("wrap").classList.contains("preview-on") !==
        previewOnNow) {
      $("wrap").classList.toggle("preview-on", previewOnNow);
      /* preview 開關改變 hero/banner 讓位寬：巨字
         rAF 重算（banner 短版下幀 key 含方向重畫）。 */
      scheduleFitNearest();
    }
    /* 原生控制入口副標（Q2 共識第14項）：不持有開關
       真相。roadAheadEnabled 欄位（Q5 原生補，頂層
       或 roadAhead DTO 內）有布林值才講開/關；缺欄
       且 status off/idle/未授權顯示中性文案，不誤報
       「前方車路關閉」（off 也可能是未偵測/未授權）。
       status 非 off 本身即已啟用證據，照常顯示狀態。 */
    var ncSub = $("nativeControlSub");
    if (ncSub) {
      var raStatus = p.roadAhead && p.roadAhead.status;
      var roadEnabled = typeof p.roadAheadEnabled === "boolean" ?
        p.roadAheadEnabled :
        (p.roadAhead &&
         typeof p.roadAhead.roadAheadEnabled === "boolean" ?
          p.roadAhead.roadAheadEnabled : null);
      var ncText = roadEnabled === false
        ? "前方車路關閉 · PiP、自動步速、深度與 AR 在原生面板開關"
        : raStatus === "onRoad"
        ? "⚠ 前方車路：在車道 · 點按開原生面板處理"
        : raStatus && raStatus !== "off"
        ? "前方車路：" + (p.roadAhead.statusText || raStatus) +
          " · PiP 等開關在原生面板"
        : roadEnabled === true
        ? "前方車路已開啟（未偵測）· PiP、自動步速、深度與 AR 在原生面板開關"
        : "車路與背景控制 · PiP、自動步速、深度與 AR 在原生面板開關";
      if (ncSub.textContent !== ncText) ncSub.textContent = ncText;
    }
    $("idleMsg").classList.toggle("hidden", !!p.isRunning);

    /* P1 傾角覆蓋以原生裁決為準，不自行判定：payload 的 tiltValid 是
       瞬時 50–90°，但原生警告閘門帶 ±2° 遲滯（48–92° 才退出、回到
       50–90° 才恢復，另含側傾暫停）。舊寫法 !tiltValid 就蓋「警告暫停」，
       49°/91° 遲滯帶內會與原生橫幅（偵測中）自相矛盾。改看原生
       modeLabel「警告暫停」+ gateReady，文案直接用原生 nearestSub 原因；
       舊殼缺 modeLabel 時退回「閘門已關且瞬時角度無效」——閘門開著時
       絕不宣稱暫停。 */
    var ov = $("tiltOverlay");
    var tiltPaused = p.isRunning && !p.gateReady &&
      (p.modeLabel ? p.modeLabel === "警告暫停" : !p.tiltValid);
    /* idle 語意（第11項，選定）：未偵測不顯示傾角
       膠囊（DOM 隱藏、canvas 已刪雙繪，兩路徑一致）；
       偵測中陀螺儀未就緒顯示 —°。 */
    ov.classList.toggle("show", !!p.isRunning);
    if (p.isRunning) {
      ov.innerHTML = '<span class="tilt-num mono">' +
        (p.gyroReady ? Math.round(p.tiltDeg) + '°' : '—°') + '</span>';
    } else ov.innerHTML = "";

    /* 走路速度膠囊（雷達左上，角度下方）：量測值優先並標來源
       （GPS/步態/靜止）；無量測顯示設定步速並標「設定」，
       自動步速量測中標「量測中」。舊殼缺欄退回設定值。 */
    var speedChip = $("speedChip");
    if (speedChip) {
      var srcLabel = { gps: "GPS", pedometer: "步態",
        stationary: "靜止", setting: "設定", waiting: "量測中" };
      var measured = isNum(p.walkSpeedMps) ? p.walkSpeedMps : null;
      var shownSpeed = measured != null ? measured :
        (p.settings ? p.settings.walkSpeed : null);
      var shownSrc = measured != null ?
        (["gps", "pedometer", "stationary"]
          .indexOf(p.walkSpeedSource) >= 0 ?
          srcLabel[p.walkSpeedSource] : "量測") :
        (p.walkSpeedSource === "waiting" ? "設定 · 量測中" : "設定");
      var speedHtml = shownSpeed != null && isFinite(shownSpeed) ?
        "步速 " + shownSpeed.toFixed(1) +
          ' <span class="speed-src">m/s · ' + shownSrc + "</span>" :
        "步速 —";
      /* 變更守衛：10Hz 快照不可無條件重寫 DOM/aria-label */
      if (speedHtml !== lastSpeedChipHtml) {
        lastSpeedChipHtml = speedHtml;
        speedChip.innerHTML = speedHtml;
        speedChip.setAttribute("aria-label", shownSpeed != null ?
          "走路速度 " + shownSpeed.toFixed(1) + " 公尺每秒，" + shownSrc :
          "走路速度未知");
      }
    }

    /* 模型實時幀率膠囊（雷達左上，步速下方）：偵測
       p.fps＋深度 p.depthFps（舊殼缺欄顯示 —，不假裝
       目標值）；深度帶實際後端名。 */
    var fpsChip = $("modelFpsChip");
    if (fpsChip) {
      var detTxt = p.isRunning && isNum(p.fps) ?
        Math.round(p.fps) : "—";
      var depTxt = p.isRunning && isNum(p.depthFps) ?
        Math.round(p.depthFps) : "—";
      var depName = p.depthBackend ? esc(p.depthBackend) : "深度";
      var cpuTxt = isNum(p.cpuPercent) ?
        Math.round(p.cpuPercent) + "%" : "—";
      var gpuTxt = isNum(p.gpuPercent) ?
        Math.round(p.gpuPercent) + "%" : "—";
      var memTxt = isNum(p.memoryMB) ?
        Math.round(p.memoryMB) + "MB" : "—";
      var thMap = { nominal: "正常", fair: "溫熱",
        serious: "過熱", critical: "嚴重過熱" };
      var thTxt = thMap[p.thermalState] || "—";
      var fpsHtml = "偵測 " + detTxt +
        ' <span class="fps-src">fps</span> · ' + depName +
        " " + depTxt + ' <span class="fps-src">fps</span>' +
        ((p.settings && p.settings.perfOn === false) ? "" :
          "<br>CPU " + cpuTxt + " · GPU " + gpuTxt +
          " · " + memTxt + " · " + thTxt);
      if (fpsHtml !== lastModelFpsHtml) {
        lastModelFpsHtml = fpsHtml;
        fpsChip.innerHTML = fpsHtml;
        fpsChip.setAttribute("aria-label",
          "偵測幀率 " + detTxt + "，深度幀率 " + depTxt +
          "，CPU " + cpuTxt + "，GPU " + gpuTxt +
          "，記憶體 " + memTxt + "，熱狀態 " + thTxt);
      }
    }

    drawBev(p);

    /* 巨字卡（第12項）：degraded 安全標題改「未確認
       前方淨空」，caution/danger 原文保留、sub 附
       降級短詞，與橫幅/VO 同源 effective 函式。 */
    var html = '<span class="nearest-arrow" aria-hidden="true">' + esc(p.nearestArrow) + '</span>' +
      '<span class="nearest-text"><b class="nearest-line1">' +
      esc(effectiveNearestTitle(p, ds)) + '</b>' +
      (p.nearestDistance ? '<b class="nearest-line2">' + esc(p.nearestDistance) + '</b>' : '') +
      '<div class="nearest-sub">' +
      esc(effectiveNearestSub(p, ds)) + '</div></span>';
    if (html !== lastNearestHtml) {
      lastNearestHtml = html;
      $("nearestPill").innerHTML = html;
      fitNearestText();
    }
    /* 巨字卡與 banner 同源 displayState：banner 非綠時卡片永不 ok */
    $("nearestCard").className = "nearest-card inert-target level-" + ds.card;

    /* 三按鈕：主按鈕在意圖待確認期間以送出意圖顯示，不被在途的舊快照
       （isRunning 尚未反映剛送出的 start/stop）蓋回去。 */
    paintStartButton(pendingRun ? pendingRun.running : p.isRunning, !!pendingRun);
    /* 靜音鈕同理：意圖待確認期間以送出意圖顯示，不被在途舊快照蓋回 */
    paintMuteButton(pendingMute ? pendingMute.muted : p.muted,
      p.muteRemaining, !!pendingMute);

    var sheetStop = $("btnSheetStop");
    /* P0 停止永遠可用：未啟動/啟動未確認亦可送 stop（冪等） */
    sheetStop.textContent = "停止";
    sheetStop.disabled = false;
    setHint("sheetStopHint", p.isRunning ?
      "立即停止偵測並關閉設定" :
      "目前未偵測；點按送出停止並關閉設定");
    if (!sheetOpen) setHint("settingsHint", p.isRunning ?
      "開啟設定；偵測持續進行，設定內可緊急停止" : "開啟設定");
    setHint("clearSettingsHint", p.isRunning ?
      CLEAR_SETTINGS_RUNNING_HINT : CLEAR_SETTINGS_HINT);
    /* 設定頁狀態（唯讀顯示，原生真相） */
    $("permCamera").textContent = p.cameraReady ? "已開啟" : (p.isRunning ? "未就緒（授權/中斷）" : "尚未開啟");
    $("permGyro").textContent = p.gyroReady ? "已就緒" : (p.isRunning ? "無資料/未就緒" : "尚未啟動");
    $("permAudio").textContent = !p.settings.soundOn ? "已關閉" :
      p.muted ? "靜音中（剩 " + Math.max(1, p.muteRemaining) + " 秒，只擋聲音）" :
      (p.soundReady ? "已就緒" : (p.isRunning ? "未就緒" : "尚未啟動"));
    $("permVib").textContent = !p.settings.vibrationOn ? "已關閉" :
      (p.vibrationReady ? "已就緒" :
        (p.isRunning ? "不可用（請靠聲音與畫面）" : "尚未啟動"));
    /* 喚醒列用原生實測 wakeLockHeld（isIdleTimerDisabled）；
       缺欄（舊殼）不宣稱，偵測中未持有明示可能自動鎖屏。 */
    $("permWake").textContent = p.wakeLockHeld === true ?
        (p.isRunning ? "已保持喚醒（原生實測）" :
         "已保持喚醒（原生實測，未偵測）") :
      p.wakeLockHeld === false ?
        (p.isRunning ? "未保持喚醒，螢幕可能自動鎖定" :
         "未啟動（前景定位）") :
        (p.isRunning ? "偵測中（原生未回報喚醒鎖實測）" :
         "未啟動（前景定位）");
    /* P1 模型載入失敗無重試按鈕：原生 prepare 只載入一次（latch），
       協定也沒有重試事件，WebUI 送任何「重試」都是假的；唯一自動
       重載是模型下載成功後 reloadModelsFromStoreIfIdle。文案與
       實際一致：無重試按鈕、下載成功自動重載、否則重開 App。 */
    /* 深度誠實狀態：關閉/未就緒/新鮮/未更新/新鮮度未知分開，
       一律帶實際後端名（depthBackend，未就緒亦然；舊殼缺欄
       標未回報不冒充）。depthFresh/depthAgeMs 為原生真值時
       顯示圖齡並獨立複驗（fresh 但圖齡 >1.2 秒算未更新）；
       null/缺欄維持「已載入不等於新鮮」降級文案。校準文案
       分後端：metric 才談捲尺校準/未校準偏差，相對後端明示
       非公尺校準不可宣稱，未知/未回報不可確認（與永不綠
       同一真相）。depthScale 輸入停用/標示同步重套。 */
    updateDepthScaleControl(p);
    var backendKind = depthBackendKind(p);
    var backendName = depthBackendName(p);
    var backendLabel = depthBackendLabel(p);
    var depthLiveMs = depthAgeLiveMs(p);
    var depthAgeText = depthLiveMs != null && isFinite(depthLiveMs) ?
      "（圖齡約 " + (depthLiveMs / 1000).toFixed(1) + " 秒）" : "";
    /* 未就緒/已關閉時 payload 名可能是所選佔位（未載入），
       只帶後端名、不宣稱「實際」；已載入/新鮮才用
       backendLabel 明示實際後端。 */
    var backendNameLabel = backendName || "後端未回報";
    var depthText = !p.settings.depthOn ?
        "深度輔助已關閉（" + backendNameLabel + "），未知障礙層停用" :
      !p.depthReady ?
        "深度模型尚未就緒（" + backendNameLabel + "），未知障礙層停用" :
      depthFreshEffective(p) ?
        backendLabel + "，深度資料新鮮" + depthAgeText :
      p.depthFresh === false || isNum(p.depthAgeMs) ?
        backendLabel + "，深度資料未更新" + depthAgeText +
          "，未知障礙層未確認" :
        backendLabel +
          "，深度模型已載入（資料新鮮度以橫幅降級原因為準）";
    var depthCalibText = backendKind === "relative" ?
        backendName +
          " 相對深度經地面幾何錨定，非公尺校準、不可宣稱捲尺校準，距離僅供參考" :
      backendKind === "metric" ?
        "深度尺度（" + backendName + "）" +
          (p.depthScaleCalibrated === true ? "已捲尺校準" :
           p.depthScaleCalibrated === false ?
             "未捲尺校準，深度距離可能偏差" : "校準狀態未回報") :
      backendKind === "unknown" ?
        "深度校準（實際後端 " + backendName +
          " 未知）不可確認、不可宣稱捲尺校準，距離僅供參考" :
        "深度校準實際後端未回報（舊版殼），不可確認、距離僅供參考";
    var calibText =
      "地面幾何" + (p.geometryCalibrated === true ? "已校準" :
        p.geometryCalibrated === false ? "未捲尺校準，距離僅供參考" :
        "校準狀態未回報") +
      " · " + depthCalibText;
    /* sheet 完整理由（Q1/Q5）：結構化降級全文逐項
       列在狀態列，主畫面短版只給項數不丟資訊。 */
    var degradedItems = degradedReasonItems(p, true);
    var degradedFullText = degradedItems.length ?
      " 降級原因（" + degradedItems.length + "項）：" +
        degradedItems.map(function (it) {
          return it.text; }).join("；") + "。" : "";
    $("modelStatusText").textContent =
      (p.detectorReady ? "YOLO26n 已載入" :
        "YOLO26n 載入失敗，未就緒（App 內沒有重試按鈕；下載新版模型成功會自動重載，否則重新開啟 App 才會重新載入）") +
      " · " + depthText + " · " + calibText + "。" +
      IMAGE_PRIVACY_TEXT + "。" + degradedFullText;
    $("dotModel").className = "dot " + (p.detectorReady ? "on" : "err");
    $("modelState").textContent = p.detectorReady ? "已載入" : "未載入";
    $("dotCam").className = "dot " + (p.cameraReady ? "on" : "warn");
    $("camState").textContent = p.cameraReady ? "開啟" : "未開啟";
    /* FPS pill 手機也顯示（文案說在設定狀態列）；未啟動誠實標示 */
    $("fpsPill").classList.toggle("fps-warn", p.isRunning && p.fps < 3);
    $("fpsVal").textContent = p.isRunning ?
      Math.round(p.fps) + " FPS" + (p.fps < 3 ? "（過慢，降級）" : "") : "未啟動";
    /* 深度 dot 綠只給「開啟＋已載入＋資料新鮮（獨立複驗）」；
       已載入但未更新/新鮮度未知一律 warn，不假裝未知層在看。 */
    $("dotDepth").className = "dot " +
      (p.settings.depthOn && p.depthReady && depthFreshEffective(p) ?
       "on" : "warn");
    /* pill 亦帶實際後端名（未就緒/已關閉同樣），缺欄標
       未回報，不只寫狀態讓人猜是哪顆模型。 */
    $("depthState").textContent =
      (backendName || "後端未回報") + " · " +
      (!p.settings.depthOn ? "已關閉" :
       !p.depthReady ? "尚未就緒" :
       depthFreshEffective(p) ? "資料新鮮" :
       (p.depthFresh === false || isNum(p.depthAgeMs)) ? "未更新" :
       "已載入");
    $("angleNum").textContent = p.isRunning ? Math.round(p.tiltDeg) + "°" : "—°";
    /* P1 角度狀態同樣以原生裁決為準：閘門開（gateReady）就是有效，
       即使瞬時 tiltValid 在遲滯帶內為 false；閘門關則顯示原生
       modeLabel（警告暫停/啟動中/未就緒），不自行用 tiltValid/roll
       門檻再判一次，避免與橫幅矛盾。 */
    var st = $("angleState");
    st.textContent = !p.isRunning ? "待機" :
      p.gateReady ? "有效" :
      (p.modeLabel && p.modeLabel !== "偵測中" ? p.modeLabel : "未就緒");
    st.className = "angle-state " + (!p.isRunning ? "neutral" :
      (p.gateReady ? "ok" : "bad"));
    $("angleSrc").textContent = p.isRunning ? "陀螺儀" : "—";
    $("scaleMin").textContent = "50°"; $("scaleMax").textContent = "90°";
    /* 針位置是連續值，用 CSS 變數（CSSOM，非 style 屬性，
       CSP style-src 不擋）；顯隱用 class。 */
    $("needle").classList.toggle("needle-off", !p.isRunning);
    $("needle").style.setProperty("--needle-left",
      clamp(p.tiltDeg, 0, 100) + "%");
    /* P1 盲區未知（99 哨兵/尚無資料）不可洩漏成「99.0 公尺」：誠實
       顯示無法估算。暫停判定文案也不寫死瞬時門檻，指向原生橫幅。 */
    var blindText = !p.isRunning ? "" :
      (p.blindZoneM > 0 && p.blindZoneM < 90) ?
        "盲區約 " + p.blindZoneM.toFixed(1) + " 公尺。" :
        (p.blindZoneM >= 90 ?
          "目前角度超出可計算範圍，盲區無法估算，請調整手機傾角。" :
          "尚無傾角資料，盲區無法估算。");
    $("angleHint").textContent = p.isRunning ?
      "目前 " + Math.round(p.tiltDeg) + "°，建議 58–66°；是否暫停警告以原生橫幅為準（邊界附近有遲滯）。" +
        blindText :
      "啟動後即時監測傾角，建議 58–66°；是否暫停警告以原生橫幅為準（邊界附近有遲滯）。";

    /* 障礙 chips（設定頁）：依警告優先序排序後取前 3，
       不可照快照原序把 danger 擠出顯示 */
    var items = sortedObstacles(p).slice(0, 3).map(function (o) {
      var dir = o.lat == null ? "左右未知" : (o.lat < -0.45 ? "左前" : (o.lat > 0.45 ? "右前" : "正前"));
      var chipCls = !p.gateReady ? "chip-slate" :
        o.level === "danger" ? "chip-danger" :
        o.level === "caution" ? "chip-caution" :
        ds.green ? "chip-clear" : "chip-slate";
      return { text: dir, dist: verifiedDistText(o), cls: chipCls };
    });
    if ((p.obstacles || []).length > 3)
      items.push({ text: "另有 " + (p.obstacles.length - 3) + " 個", dist: "", cls: "" });
    var key = JSON.stringify(items) + "|" + p.isRunning + "|" + ds.cls;
    if (key !== lastListKey) {
      lastListKey = key;
      var list = $("obsList");
      list.innerHTML = "";
      if (!items.length) {
        var empty = document.createElement("span");
        empty.className = "obs-empty";
        empty.textContent = p.isRunning ? "沒有偵測到障礙物，仍請自己看路" : "尚未開始偵測";
        list.appendChild(empty);
      }
      items.forEach(function (it) {
        var el = document.createElement("span");
        el.className = "obs-chip" + (it.cls ? " " + it.cls : "");
        el.appendChild(document.createTextNode(it.text));
        if (it.dist) {
          var b = document.createElement("b");
          b.className = "mono" + (it.cls ? " " + it.cls : "");
          b.textContent = it.dist;
          el.appendChild(b);
        }
        list.appendChild(el);
      });
    }
    if (sheetOpen) renderSettings(p);
    /* 全部畫完才播報：中途 throw 時由 showStale 播中斷，
       不會先播出未落地的 clear/警告 */
    announceLive(p);
  }

  /* 原生入口 render()：seq 排序 -> 驗證 -> latest-only
     coalescing -> processRender 畫最新包。驗證不過/收到即過期
     立即 showStale，render 中途 throw 亦然，皆不餵 watchdog、
     推進 lastSeq 並 ack stale 畫面；部分 render 已寫入的綠色
     也會被 showStale 覆蓋，不殘留假安全。 */
  /* P0 #7：快照收到當下的有效年齡 = 組包年齡（錨定擷取）+
     傳輸/佇列時間。傳輸以同機牆鐘差計（收到牆鐘 - tsMs）：
     卡在 eval 佇列 1.9 秒的舊 clear 收到時年齡即 >1.2 秒，
     不再當新鮮綠再顯示一窗。tsMs 在未來 >50ms = 牆鐘倒跳，
     年齡不可信，回 Infinity 整包 stale（fail-closed）。 */
  function ageAtReceiptMs(p, receivedWallMs) {
    var transportMs = receivedWallMs - p.tsMs;
    if (transportMs < -50) return Infinity;
    return p.stateAgeMs + Math.max(0, transportMs);
  }
  /* 這份狀態是否已過期到不可顯示。notReady 本身就是
     fail-closed，不以年齡覆蓋原生給的原因文案；未啟動不判。
     ageAtReceipt 為收到當下年齡，之後以單調時鐘累加。 */
  function stateStale(p, ageAtReceipt, receivedAtMono, nowMono) {
    return p.isRunning && p.level !== "notReady" &&
      ageAtReceipt + (nowMono - receivedAtMono) > STALE_STATE_MS;
  }
  function lastStale(nowMono) {
    return last && stateStale(last, lastAgeAtReceiptMs,
      lastRenderAt, nowMono);
  }
  /* 精確到期：綠窗剩餘時間一到就打回 stale，不等 100ms 輪詢
     把殘留再拖一格；新快照 render 時重排（seq 不符的舊計時
     自行失效）。JS 本身凍結時計時不跑，靠原生 paint-ack
     期限切備援遮罩（見 WebBridge.swift）。 */
  var staleExpiryTimer = null;
  function scheduleStaleExpiry(p, ageAtReceipt, receivedMono) {
    if (staleExpiryTimer) {
      clearTimeout(staleExpiryTimer); staleExpiryTimer = null;
    }
    if (!p.isRunning || p.level === "notReady") return;
    var seq = p.seq;
    /* delay 扣除收到後已流逝時間（含 coalescing 等待），
       到期點錨定收到時刻不因 drain 延後而延長綠窗。 */
    var elapsed = receivedMono == null ? 0 :
      Math.max(0, monoNow() - receivedMono);
    var delay = Math.max(0, STALE_STATE_MS - ageAtReceipt - elapsed + 1);
    staleExpiryTimer = setTimeout(function () {
      staleExpiryTimer = null;
      if (lastSeq === seq && lastStale(monoNow())) showStale();
    }, delay);
  }
  /* P0 深度圖齡到期降級：收到時新鮮的深度圖在顯示期間老化
     超過 1.2 秒、且無新快照接替時，立即打回 stale，不讓
     clear 以過期深度圖繼續顯示（100ms 輪詢為備援，見下）。 */
  function scheduleDepthExpiry(p) {
    if (depthExpiryTimer) {
      clearTimeout(depthExpiryTimer); depthExpiryTimer = null;
    }
    if (!p.isRunning || p.level !== "clear" ||
        !depthFreshEffective(p)) return;
    var seq = p.seq;
    var delay = Math.max(0, 1200 - depthAgeLiveMs(p) + 1);
    depthExpiryTimer = setTimeout(function () {
      depthExpiryTimer = null;
      if (lastSeq === seq && !staleShown && last &&
          !depthFreshEffective(last)) showStale();
    }, delay);
  }
  /* paint 確認 ack：雙 rAF——第一幀回呼在該次 DOM 寫入後的
     下一次繪製前，第二幀回呼在該繪製已呈現後；ack 綁該快照
     seq + 世代 gen，只認第一幀當下已寫入的快照，期間新到的
     快照另排一輪。雙 rAF 本身不證明 compositor 已上屏：
     hidden 時不送 ack（未上屏不宣稱），原生另以擷取錨點
     deadline 上限 ack 的續期效力（見 WebBridge.swift），
     ack 無法把舊狀態的綠窗無限延長。compositor 凍結（JS
     存活但不上屏）時 rAF 不觸發、ack 停擺，原生到期切備援。
     多鏈並行 + seq 去重：watchdog/visibility 強制重排只新增
     一條鏈，永不作廢已進展的鏈（rAF1 已觸發只等 rAF2 的鏈
     被舊 round token 作廢，是降頻下 ack 永遠送不出的主因）；
     每條鏈各自完成雙 rAF 才有資格 ack，先完成者送出並推進
     lastAckSentSeq，其餘鏈見 ackSeq <= lastAckSentSeq 直接
     收尾不重送。鏈數有上限，rAF 真凍結時不無限增生、ack
     照常停擺供原生判死。hidden 世代（ackEpoch）跨越的鏈
     不得 ack：hidden 期間沒有 paint，回前景須以新鏈重新
     雙 rAF 證明 stale/現行畫面上屏。
     render 結果隨 pending 保存、chain 在 rAF1 與 seq/gen
     一併捕捉：pending 之後被新包推進、或 watchdog/heartbeat/
     回前景重排，都不可把舊包的 invalid/exception/stale/hidden
     洗成新包的 ok（反之亦然）。每 seq 的結果只在 pending
     推進到該 seq 時標定一次；重排呼叫傳 null 沿用已標結果，
     不重新判定、不改標。 */
  var pendingAckSeq = 0, pendingAckGen = null, pendingAckRender = null;
  var lastAckSentSeq = 0, ackEpoch = 0;
  var paintAckChains = [];   // 進行中的 ack 鏈（上限 PAINT_ACK_MAX_CHAINS）
  var PAINT_ACK_WATCHDOG_MS = 1500;  // 自舊 500ms 拉長：容納降頻/熱節流下 >500ms 的幀間隔
  var PAINT_ACK_MAX_CHAINS = 3;
  function paintAckScheduled() { return paintAckChains.length > 0; }
  /* ack gen 解析：快照 gen 合法整數原樣用（舊世代 gen 不冒充
     現行世代，gate 擋下即不認）；缺失/畸形（驗證失敗包）才
     退回原生注入本頁的載入世代——ack 證明的是本頁 stale
     畫面已 paint，世代屬本頁屬實，且原生仍以 pendingSnapshot
     查 seq+世代把關，偽造/舊 seq 不被認。兩者皆無才無 gen
     送出（舊殼 best effort）。 */
  function resolveAckGen(gen) {
    if (isNum(gen) && Math.floor(gen) === gen && gen >= 0) return gen;
    var loadGen = window.__pedestrianLoadGeneration;
    if (typeof loadGen === "number" && Math.floor(loadGen) === loadGen &&
        loadGen >= 1) return loadGen;
    return null;
  }
  function finishPaintAckChain(chain) {
    if (chain.done) return;
    chain.done = true;
    if (chain.watchdog) { clearTimeout(chain.watchdog); chain.watchdog = null; }
    var idx = paintAckChains.indexOf(chain);
    if (idx >= 0) paintAckChains.splice(idx, 1);
  }
  /* hidden/pagehide：作廢全部進行中鏈並清旗標（鏈陣列即旗標），
     pendingAckSeq 保留，回前景由 visibilitychange 強制重排新鏈。
     舊寫法 hidden 時 watchdog 直接 return 不清 paintAckScheduled，
     旗標永久卡 true，heartbeat 與回前景補排都被擋死。 */
  function abandonPaintAckChains() {
    ackEpoch++;
    paintAckChains.slice().forEach(finishPaintAckChain);
  }
  /* ack 版面幾何（v1.44 空白修復）：render=ok 只證明 JS
     畫完，不證明版面沒塌（WebView 零高/CSS 高度鏈塌陷時
     DOM 全在、像素全無，舊 ack 照樣 ok、原生照樣
     confirmHealthy）。ack 帶 innerH 與 wrap/bev/actions
     rect，原生退化判定（任一關鍵高度近零）走 loadFailed
     備援、不確認健康。只在原生注入 __pedestrianAckGeo
     時送 geo 欄：舊殼 gate body 上限 4 欄，多一欄整筆
     ack 被丟、凍結恢復迴圈，故舊殼維持 4 欄 ack（CSS
     修復本身對舊殼亦生效）。rect 取整、缺元素回 null
     讓原生 fail-closed，不猜測幾何。 */
  function ackRect(el) {
    if (!el) return null;
    var r = el.getBoundingClientRect();
    return [Math.round(r.x), Math.round(r.y),
            Math.round(r.width), Math.round(r.height)];
  }
  function ackGeometry() {
    var startBtn = $("btnStart");
    return {
      innerH: Math.round(window.innerHeight || 0),
      wrap: ackRect($("wrap")),
      bev: ackRect($("bevWrap")),
      actions: ackRect(startBtn && startBtn.parentElement)
    };
  }
  function validAckRender(r) {
    return r === "ok" || r === "stale" || r === "invalid" ||
      r === "exception" || r === "hidden";
  }
  function schedulePaintAck(seq, gen, renderResult, force) {
    if (isNum(seq) && seq > pendingAckSeq) {
      pendingAckSeq = seq;
      pendingAckGen = resolveAckGen(gen);
      /* 未標/標錯結果一律 invalid，永不預設 ok 冒充健康。 */
      pendingAckRender = validAckRender(renderResult) ?
        renderResult : "invalid";
    }
    if (pendingAckSeq <= lastAckSentSeq) return;
    if (document.visibilityState !== "visible") return;
    if (paintAckChains.length >= PAINT_ACK_MAX_CHAINS) return;
    if (paintAckScheduled() && !force) return;
    var chain = { done: false, stage: 0, epoch: ackEpoch,
                  ackSeq: 0, ackGen: null, ackRender: null,
                  watchdog: null };
    paintAckChains.push(chain);
    /* watchdog（門檻拉長至 1.5 秒，原生 ack 存活逾時 2.5 秒內）：
       不作廢已進展的鏈——rAF1 已觸發（stage 1）只等 rAF2，
       本鏈照常有資格 ack，watchdog 只另開平行鏈（受鏈數上限）
       以防單鏈 rAF 回呼遺失，多鏈以 seq 去重。鏈滿時只回收
       stage 0（rAF1 遲遲未觸發、無進展可作廢）的鏈換新鏈，
       stage 1 鏈永遠保留等 rAF2。hidden 時清本鏈旗標且不
       重排，pending 保留待回前景強制重排。compositor 真凍結
       時所有鏈 rAF 永不觸發、ack 照常停擺，原生仍能判死；
       watchdog 以 1.5 秒節奏有界回收，不忙迴圈增生。 */
    (function armWatchdog() {
      chain.watchdog = setTimeout(function () {
        chain.watchdog = null;
        if (chain.done) return;
        if (document.visibilityState !== "visible") {
          finishPaintAckChain(chain);
          return;
        }
        if (pendingAckSeq <= lastAckSentSeq) {
          finishPaintAckChain(chain);   // 已被平行鏈 ack，去重收尾
          return;
        }
        if (paintAckChains.length >= PAINT_ACK_MAX_CHAINS &&
            chain.stage === 0) {
          finishPaintAckChain(chain);   // 只回收無進展的 stage 0 鏈
          schedulePaintAck(pendingAckSeq, pendingAckGen, null, true);
          return;
        }
        schedulePaintAck(pendingAckSeq, pendingAckGen, null, true);
        if (!chain.done) armWatchdog();
      }, PAINT_ACK_WATCHDOG_MS);
    })();
    requestAnimationFrame(function (ts1) {
      if (chain.done) return;
      chain.stage = 1;   // 已進展：之後只等 rAF2，watchdog 不作廢
      chain.ackSeq = pendingAckSeq;
      chain.ackGen = pendingAckGen;
      chain.ackRender = pendingAckRender;
      if (chain.ackSeq <= lastAckSentSeq) {
        finishPaintAckChain(chain);   // 平行鏈已 ack 同 seq，去重收尾
        return;
      }
      requestAnimationFrame(function (ts2) {
        if (chain.done) return;
        var ackSeq = chain.ackSeq, ackGen = chain.ackGen,
            ackRender = chain.ackRender;
        var epochOk = chain.epoch === ackEpoch;
        finishPaintAckChain(chain);
        /* 雙 rAF 本身即兩幀證據；timestamp 相等（同幀註冊/
           高更新率裝置取整）不代表未 paint，只擋倒退。跨
           hidden 世代/hidden 中/倒退一律不 ack，pending 保留
           由 heartbeat/回前景新鏈補排。send 失敗不標記已送：
           lastAckSentSeq 不推進，改由 250ms heartbeat 補排
           重試（不以幀率忙迴圈重送）。 */
        var ackSendFailed = false;
        if (epochOk && ackSeq > lastAckSentSeq && ts2 >= ts1 &&
            document.visibilityState === "visible") {
          var msg = { type: "ack", seq: ackSeq,
                      render: validAckRender(ackRender) ?
                        ackRender : "invalid" };
          if (ackGen != null) msg.gen = ackGen;
          if ((window.__pedestrianAckGeo || 0) === 1) {
            try { msg.geo = ackGeometry(); } catch (e) { /* 幾何量測失敗不擋 ack 存活；新殼缺 geo 會 fail-closed 退化判定 */ }
          }
          if (send(msg)) lastAckSentSeq = ackSeq;
          else ackSendFailed = true;
        }
        if (!ackSendFailed && pendingAckSeq > lastAckSentSeq &&
            document.visibilityState === "visible")
          schedulePaintAck(pendingAckSeq, pendingAckGen, null);
      });
    });
  }
  /* ack heartbeat：未送出的 pending ack 每 250ms 補排
     （send 失敗、rAF 倒退丟棄、鏈全數收尾後皆然），與原生
     0.25 秒心跳快照同節奏；已送出不重送、不洗原生 ack
     節流桶。靜止畫面靠此維持存活證明。 */
  setInterval(function () {
    if (pendingAckSeq > lastAckSentSeq && !paintAckScheduled() &&
        document.visibilityState === "visible")
      schedulePaintAck(pendingAckSeq, pendingAckGen, null);
  }, 250);

  /* ---------- render latest-only coalescing ----------
     原生 10Hz 推送在 JS 忙碌/eval 佇列積壓時會連續進來，逐包
     同步畫（drawBev 等）只會讓畫面落後更多。pending 只保留
     最新一包（seq 最大者），以 rAF drain（DOM 寫入在該幀
     paint 前完成，不比同步畫慢一幀）；rAF 被降頻/遮擋拖延
     時 50ms 計時器兜底 drain，年齡以收到時刻起算、drain 時
     重判 stale，等待時間計入綠窗不延長。被合併掉的舊包不
     畫、不逐包 ack——ack 最新 seq 即涵蓋其前 seq（原生以
     ackSeq 推進並修剪 pending）。驗證失敗/收到即過期的包
     不進 pending：立即 showStale + 推進 lastSeq + ack，
     不讓壞包/舊包在 pending 裡延後 fail-closed，也不讓它
     蓋掉後到更新的合法包（seq 順序把關在入口）。 */
  var highestSeqSeen = 0;   // 入口見過的最大 seq（含 pending/失敗包）
  var pendingRender = null; // { p, receivedMono, receivedWall }
  var pendingRenderRaf = null, pendingRenderTimer = null;
  function cancelPendingRender() {
    pendingRender = null;
    if (pendingRenderRaf != null) {
      cancelAnimationFrame(pendingRenderRaf);
      pendingRenderRaf = null;
    }
    if (pendingRenderTimer) {
      clearTimeout(pendingRenderTimer);
      pendingRenderTimer = null;
    }
  }
  function drainPendingRender() {
    var item = pendingRender;
    cancelPendingRender();
    if (item) processRender(item.p, item.receivedMono, item.receivedWall);
  }
  function schedulePendingRender() {
    if (pendingRenderRaf == null)
      pendingRenderRaf = requestAnimationFrame(drainPendingRender);
    if (!pendingRenderTimer)
      pendingRenderTimer = setTimeout(drainPendingRender, 50);
  }
  /* 失敗共用落點：畫面打回 stale、推進 lastSeq、stale
     畫面雙 rAF 後 ack，renderResult 由呼叫點標實際結果
     （invalid/exception/hidden），ack 只作存活證明、不是
     健康證明。不更新 last/lastRenderAt（不餵 stale
     watchdog、不殘留綠色宣稱）；forceRedraw 時即使 staleShown
     已真也重畫（renderBody 部分寫入可能已上綠色）。 */
  function failRender(p, forceRedraw, renderResult) {
    cancelPendingRender();
    if (p.seq > lastSeq) lastSeq = p.seq;
    if (forceRedraw) staleShown = false;
    showStale();
    /* ack 先排（雙 rAF 在同步步驟全跑完後才觸發），後續
       applyModalInert 即使 throw 也不遺失存活證明。 */
    schedulePaintAck(p.seq, p.gen, renderResult);
    try { applyModalInert(); } catch (e) {}
  }
  function processRender(p, receivedMono, receivedWall) {
    /* drain 時重驗（pending 期間物件若被竄改/狀態漂移仍把關；
       seq 已在入口以 highestSeqSeen 把關，此處 validate 的
       seq > lastSeq 仍成立，因 lastSeq 尚未推進到本包）。 */
    if (!validatePayload(p)) { failRender(p, false, "invalid"); return; }
    /* hidden 時不畫快照（未上屏不宣稱、回前景第一幀不可是
       背景期間畫好的舊綠）：打回 stale、推進 seq，ack 記入
       pending 待回前景強制重排新鏈雙 rAF 後送，render=hidden
       只作存活證明，不冒充該包已 paint 健康。 */
    if (document.visibilityState !== "visible") {
      failRender(p, false, "hidden");
      return;
    }
    var ageAtReceipt = ageAtReceiptMs(p, receivedWall);
    /* P0 深度圖齡錨定收到時刻：組包圖齡 + 傳輸時間，之後
       depthAgeLiveMs 以單調時鐘老化（含 coalescing 等待）；
       牆鐘倒跳（傳輸為負大值）圖齡不可信記 Infinity。 */
    depthAnchorSeq = p.seq;
    depthReceivedMono = receivedMono;
    depthAgeAtReceiptMs = isNum(p.depthAgeMs) ?
      (receivedWall - p.tsMs < -50 ? Infinity :
       p.depthAgeMs + Math.max(0, receivedWall - p.tsMs)) : null;
    /* 已過期的快照不先畫再蓋：直接進 stale，但 seq/ack 照常
       推進（ack render=stale，等 stale 畫面 paint 後才送，
       只作存活證明、不續綠窗不確認健康；paint 凍結時原生
       仍能偵測），不誤判 bridge 死亡。年齡含 coalescing 等待
       （receivedMono 起算），等待不延長綠窗。 */
    if (stateStale(p, ageAtReceipt, receivedMono, monoNow())) {
      last = p; lastSeq = p.seq; lastRenderAt = receivedMono;
      lastAgeAtReceiptMs = ageAtReceipt;
      scheduleStaleExpiry(p, ageAtReceipt, receivedMono);
      var staleBoot = $("bootLoader");
      if (staleBoot) staleBoot.remove();
      staleShown = false;
      showStale();
      schedulePaintAck(p.seq, p.gen, "stale");
      try { applyModalInert(); } catch (e) {}
      return;
    }
    try {
      renderBody(p);
    } catch (e) {
      /* render 例外也要 ack + 推進 lastSeq：render=exception
         ack 只證明 JS/paint 存活、不冒充健康（連續 20 筆
         exception/invalid 原生走 evalFailure 恢復）；last 不
         更新，綠色不殘留（forceRedraw 覆蓋部分寫入）。 */
      failRender(p, true, "exception");
      return;
    }
    last = p;
    lastSeq = p.seq;
    /* 年齡以收到時刻起算（coalescing 等待 + renderBody 耗時
       都算在綠窗內，不以畫完時刻重新起算）。 */
    lastRenderAt = receivedMono;
    lastAgeAtReceiptMs = ageAtReceipt;
    /* 快照確認：render 完整成功才 ack render=ok（雙 rAF，
       綁 seq+gen），這是唯一 paint 健康證明，原生以 ok ack
       期限偵測 JS/paint 凍結並續綠窗/認指紋/確認健康。ack
       先排，後續同步步驟（意圖解鎖/到期計時/sheet 同步）
       即使 throw 也不遺失存活證明；雙 rAF 在同步步驟全跑
       完後才觸發，ack 仍涵蓋其 DOM 寫入。 */
    schedulePaintAck(p.seq, p.gen, "ok");
    /* 原生快照確認了送出意圖才解鎖主按鈕（render 成功後才清，例外路徑
       不留下已解鎖卻仍 disabled 的按鈕）；在途舊快照（isRunning 與意圖
       相反）不解鎖、不蓋按鈕，逾時解鎖見 setPendingRun。 */
    if (pendingRun && p.isRunning === pendingRun.running) {
      clearPendingRun();
      paintStartButton(p.isRunning, false);
    }
    if (pendingMute && p.muted === pendingMute.muted) {
      clearPendingMute();
      paintMuteButton(p.muted, p.muteRemaining, false);
    }
    scheduleStaleExpiry(p, ageAtReceipt, receivedMono);
    scheduleDepthExpiry(p);
    syncSheetFromNative(p);
    var boot = $("bootLoader");
    if (boot) {
      boot.remove(); applyModalInert();
      /* boot 期間主按鈕呈現停止，首幀確認後依實際狀態重繪 */
      paintStartButton(pendingRun ? pendingRun.running : p.isRunning,
        !!pendingRun);
      paintMuteButton(pendingMute ? pendingMute.muted : p.muted,
        p.muteRemaining, !!pendingMute);
    }
    if (staleShown) {
      staleShown = false;
      /* 恢復成功：停掉 stale 補畫重試（計時器回呼本身也有
         staleShown 把關，此處清掉不留懸空計時器）。 */
      if (staleRetryTimer) {
        clearTimeout(staleRetryTimer); staleRetryTimer = null;
      }
      setControlsEnabled(true);
      paintStartButton(pendingRun ? pendingRun.running : p.isRunning,
        !!pendingRun);
      paintMuteButton(pendingMute ? pendingMute.muted : p.muted,
        p.muteRemaining, !!pendingMute);
    }
  }
  function render(p) {
    var receivedMono = monoNow(), receivedWall = Date.now();
    /* seq 順序把關先於驗證：重複/倒退 seq 是亂序或重送，
       靜默忽略——不 showStale 蓋掉較新畫面、不 ack 舊 seq、
       不進 pending。seq 本身畸形（缺失/非整數）無從排序與
       ack，整包 fail-closed 立即 stale 並取消 pending
       （不畫可能已被壞包取代的舊 pending）。 */
    if (!p || typeof p !== "object" || Array.isArray(p) ||
        !isNum(p.seq) || Math.floor(p.seq) !== p.seq || p.seq <= 0) {
      cancelPendingRender();
      showStale();
      return;
    }
    if (p.seq <= highestSeqSeen) return;
    highestSeqSeen = p.seq;
    /* 驗證失敗立即 fail-closed（不進 coalescing pending 延後
       stale）：推進 lastSeq、取消較舊 pending、stale 畫面
       paint 後 ack render=invalid（只存活、不確認健康）。
       後到 seq 更大的合法包照常恢復。 */
    if (!validatePayload(p)) { failRender(p, false, "invalid"); return; }
    /* 收到即過期同樣立即 stale，不進 pending 佔位延後恢復包。 */
    if (stateStale(p, ageAtReceiptMs(p, receivedWall),
        receivedMono, receivedMono)) {
      processRender(p, receivedMono, receivedWall);
      return;
    }
    /* latest-only：pending 只留最新包，舊 pending 直接取代
       不畫。收到時刻隨包保留，年齡/深度圖齡不因等待重置。 */
    pendingRender = { p: p, receivedMono: receivedMono,
                      receivedWall: receivedWall };
    schedulePendingRender();
  }

  /* P0 假安全防線：狀態有效年齡 >1.2 秒（引擎停止發布、bridge 只剩
     心跳重送舊狀態、或快照完全中斷）時，強制把畫面打回未就緒，
     不殘留最後一幀的綠色/危險色。精確到期計時為主、100ms
     輪詢為備援（計時被節流/遺失時仍有界）。boot 階段 6 秒無
     首幀同樣誠實報錯，不無限轉圈；連本檔都沒跑起來（ready
     未送）則由原生 ready timeout 接手重載。 */
  setInterval(function () {
    var now = monoNow();
    if (!last) {
      if (now - bootAt > 6000) showStale();
      return;
    }
    if (lastStale(now)) { showStale(); return; }
    /* P0 深度圖齡顯示中老化備援：收到時新鮮、顯示期間越過
       1.2 秒且無新快照接替，降級 stale（精確計時為主）。 */
    if (!staleShown && last.isRunning && last.level === "clear" &&
        depthAgeAtReceiptMs != null && depthAgeAtReceiptMs <= 1200 &&
        !depthFreshEffective(last)) showStale();
  }, 100);

  window.PedestrianUI = {
    render: render
  };
  /* bevWrap ResizeObserver 保險：版面變化（提示區讓位/
     旋轉/字級）不一定觸發 window resize；rAF 節流、
     尺寸真變才清 cache 重畫（同 resize 路徑判年齡，
     不閃舊綠）。 */
  var bevResizeRaf = 0, bevLastW = 0, bevLastH = 0;
  /* bev-low-note 顯示改 JS dataset（原 @container +
     container-type:size 已移除：size containment 讓
     bev 高度不依剩餘高、塌陷時歸零，是空白根源之一）。
     門檻同舊 container query：bev 高 <=230px 顯示。 */
  function updateBevLowNote() {
    var wrapEl = $("bevWrap");
    if (!wrapEl) return;
    var h = wrapEl.getBoundingClientRect().height;
    wrapEl.dataset.bevLow = h <= 230 ? "1" : "0";
  }
  function onBevResize() {
    bevResizeRaf = 0;
    var wrapEl = $("bevWrap");
    if (!wrapEl) return;
    updateBevLowNote();
    var r = wrapEl.getBoundingClientRect();
    var w = Math.round(r.width), h = Math.round(r.height);
    if (w === bevLastW && h === bevLastH) return;
    bevLastW = w; bevLastH = h;
    clearMeasureCaches();
    dtScaleCache = null;
    if (staleShown) { staleBevPainted = false; showStale(); return; }
    if (!last) return;
    if (lastStale(monoNow())) { showStale(); return; }
    try { drawBev(last); } catch (e) { showStale(); }
  }
  if (typeof ResizeObserver === "function" && $("bevWrap")) {
    new ResizeObserver(function () {
      if (!bevResizeRaf)
        bevResizeRaf = requestAnimationFrame(onBevResize);
      /* bev 尺寸變 = 版面讓位（preview/prompt/dt）：
         巨字可用寬可能已變，rAF 重算 fit。 */
      scheduleFitNearest();
    }).observe($("bevWrap"));
  }
  /* --actions-h 實測注入（Q1 殘留）：CSS var fallback
     是 DT 公式推導，實際操作列高（兩行鈕/橫向兩列/
     字級）以 ResizeObserver 實測 .actions 高寫 inline
     覆寫，sheet bottom 只讀 var 即自動跟隨，不再靠
     公式猜。--chrome-h 由原生 pill 列實測注入 inline
     （CSS fallback 公式），JS 不覆寫它、只消費版面
     結果（bev RO/resize 已涵蓋其引起的尺寸變化）。
     實測值與現值差 <0.5px 不重寫，避免 RO 迴圈。 */
  var actionsMeasuredH = 0;
  function measureActionsHeight() {
    var actions = $("btnStart") &&
      $("btnStart").parentElement;
    if (!actions) return;
    var h = actions.getBoundingClientRect().height;
    if (!(h > 0) || Math.abs(h - actionsMeasuredH) < 0.5)
      return;
    actionsMeasuredH = h;
    document.documentElement.style.setProperty(
      "--actions-h", h + "px");
  }
  if (typeof ResizeObserver === "function" &&
      $("btnStart") && $("btnStart").parentElement) {
    new ResizeObserver(function () {
      measureActionsHeight();
      scheduleFitNearest();
    }).observe($("btnStart").parentElement);
  }
  measureActionsHeight();
  updateBevLowNote();
  window.addEventListener("resize", function () {
    updateBevLowNote();
    clearMeasureCaches();
    dtScaleCache = null;
    measureActionsHeight();
    scheduleFitNearest();
    /* stale 中 resize/旋轉：畫布尺寸已變，舊 stale 圖被拉伸/
       裁切且舊寫法直接 return 永不重畫。強制補畫 stale BEV
       （灰圖/最小清除，不閃舊綠），失敗由重試計時器接手。 */
    if (staleShown) { staleBevPainted = false; showStale(); return; }
    if (!last) return;
    /* resize 重畫舊快照前先判年齡，過期直接 stale 不閃舊綠 */
    if (lastStale(monoNow())) { showStale(); return; }
    try { drawBev(last); } catch (e) { showStale(); }
  });
  /* 前景 stale flash 防線：切背景/鎖屏/來電時原生會暫停，
     回前景第一幀若還是舊綠就是假安全。隱藏當下就打回 stale
     （偵測中），回前景看到的第一幀必是未就緒，等原生新快照
     （seq 前進且未過期）才恢復；pageshow(bfcache) 同理檢查。 */
  document.addEventListener("visibilitychange", function () {
    if (document.visibilityState === "hidden") {
      /* 清 ack 鏈旗標 + 世代作廢跨 hidden 的鏈，pending render
         取消（不畫背景舊包）；pendingAckSeq 保留待回前景補 ack。
         偵測中（含 pending 偵測包未畫）當下打回 stale。 */
      var pendingRunning = !!(pendingRender && pendingRender.p.isRunning);
      abandonPaintAckChains();
      cancelPendingRender();
      if ((last && last.isRunning) || pendingRunning) showStale();
    } else {
      /* 回前景：先 drain pending（年齡重判，過期進 stale），
         無 pending 且舊狀態過期同樣 stale；之後強制重排 ack
         新鏈（不論舊鏈旗標狀態，平行鏈 seq 去重），仍須雙
         rAF 證明現行/stale 畫面上屏才送，不以計時器冒充。 */
      if (pendingRender) drainPendingRender();
      /* 已 stale 時回前景強制補畫 BEV：背景期間 canvas 可能被
         系統回收清空，painted 旗標還在不代表像素還在。 */
      else if (staleShown) { staleBevPainted = false; showStale(); }
      else if (lastStale(monoNow())) showStale();
      schedulePaintAck(pendingAckSeq, pendingAckGen, null, true);
    }
  });
  window.addEventListener("pagehide", function () {
    var pendingRunning = !!(pendingRender && pendingRender.p.isRunning);
    abandonPaintAckChains();
    cancelPendingRender();
    if ((last && last.isRunning) || pendingRunning) showStale();
  });
  window.addEventListener("pageshow", function (e) {
    if (pendingRender) drainPendingRender();
    else if (staleShown) { staleBevPainted = false; showStale(); }
    else if (e.persisted && last && last.isRunning) showStale();
    else if (lastStale(monoNow())) showStale();
    /* bfcache 恢復時舊 ack 鏈已死，強制重排新鏈補 ack。 */
    schedulePaintAck(pendingAckSeq, pendingAckGen, null, true);
  });
  applyModalInert();   // boot 期間背景 inert（真 modal，停止列除外）
  paintStartButton(false, false);  // boot 未確認：呈現停止且可用
  /* ready 重送：首送可能在原生 didCommit 前到達被保留逾時
     丟棄、或冷啟 launch inactive 期間被壓住；只送一次會
     等不到第二個 ready 而原生 ready 逾時重載迴圈。首幀
     快照成功 render（last 非 null）前每 300ms 重送，原生
     gate 每世代只轉交一次、重複 ready 不吃節流；上限
     40 次（12 秒）後停，仍無首幀由原生恢復接手重載。
     ready 不宣稱安全：boot 畫面保留到首幀 render，綠色
     仍須原生快照全驗證（greenPrerequisites）。
     A4 ready 綁世代：gen 為原生在該導航 didCommit 後 eval
     注入本頁的 __pedestrianLoadGeneration，送出當下重讀並
     原樣回帶；token 未到（commit 前/舊殼未注入）不送無
     gen 的 ready——原生 gate 會丟棄舊/無 gen，舊頁遲到
     ready 無法冒充新世代。重送每輪重讀，token 遲到即補送。 */
  function sendReady() {
    var gen = window.__pedestrianLoadGeneration;
    if (typeof gen !== "number" || Math.floor(gen) !== gen || gen < 1)
      return;
    send({ type: "ready", gen: gen });
  }
  var readyRetries = 0;
  sendReady();
  var readyRetryTimer = setInterval(function () {
    if (last || ++readyRetries > 40) {
      clearInterval(readyRetryTimer);
      return;
    }
    sendReady();
  }, 300);
})();
