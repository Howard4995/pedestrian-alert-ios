"use strict";
/* 顯示層 bridge（原生核心 + 網頁介面層）
   原生 Swift 負責：相機 / CoreML 雙模型 / 陀螺儀 / 警告決策 / 聲音 / 震動。
   本檔只負責：把原生推送的 WarningState 畫出來（狀態帶 / BEV / 巨字 /
   預覽小窗 / 設定），並把按鈕與設定事件回傳原生。
   本檔不含任何警告邏輯、不載模型、不連網路；熱更新只能換顯示層檔案，
   碰不到 safetyGate（見 HotUpdate.swift 邊界）。
   協定：
     JS -> 原生：window.webkit.messageHandlers.native.postMessage({type, ...})
       type: ready {gen} | ack {seq, gen, render} | start | stop |
             settingsOpen | settingsClose | settings {values:{...}} |
             clearSettings（單一定版，無別名）
     原生 -> JS：window.PedestrianUI.render(payload)   // 10Hz 快照，見 WebBridge.swift
       render 經 latest-only coalescing 只畫最新 pending；處理完
       經雙 requestAnimationFrame 回 ack{seq,gen,render} 並推進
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
  var lastNearestTitle = null, lastNearestDistance = null, lastNearestSub = null;
  var lastSpeedChipHtml = "";
  var lastBevRectKey = "", lastBevRectSentAt = 0;
  var lastTiltHtml = null, lastFpsChipHtml = "";
  /* cloudAge 獨立 span 的 DOM guard：量化後文字不變
     不寫 DOM（age 不進 fpsHtml，避免每包改主文字）。 */
  var lastCloudAgeText = null;

  /* ---------- BEV 鳥瞰圖（移植網頁版 drawBev，資料來自原生） ---------- */
  var BEV_RANGE = 8;
  /* 雷達顯示範圍 8m（Howard 2026-12-23 晚，5m->8m 都顯示）：
     原生 payload rangeM 與此對齊；舊殼送 5 時 min 封頂 5，
     8m 外（含雲端柵格 8–10m）裁切不顯示。警告/綠燈判定
     距離不隨顯示範圍改變（雲端警告仍掃 <=5m，門檻不變）。 */
  function bevRangeOf(p) {
    var raw = (p.bev && isNum(p.bev.rangeM)) ? p.bev.rangeM : BEV_RANGE;
    return Math.min(raw, BEV_RANGE);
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
  function fitCanvas(cv) {
    var r = cv.getBoundingClientRect();
    var dpr = Math.min(window.devicePixelRatio || 1, 2);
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
  /* v2.38 非阻擋雲端（isCloud && !inCorridor，側邊
     雲端障礙）：只顯示，永不升警告等級/頂卡。等級
     本身不降級保留，greenPrerequisites obstacleBlocks
     仍以其距離擋綠，不假綠。舊殼缺 isCloud 欄時
     退 id 前綴判雲端（cloud-* 為原生雲端 id）。 */
  function isNonBlockingCloud(o) {
    var cloud = o.isCloud === true ||
      (o.isCloud == null && typeof o.id === "string" &&
       o.id.indexOf("cloud-") === 0);
    return cloud && !o.inCorridor;
  }
  function obstacleMaxLevel(p) {
    var m = "clear";
    (p.obstacles || []).forEach(function (o) {
      if (isNonBlockingCloud(o)) return;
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
  function calibrationOk(p) {
    /* 深度關閉不再直接通過：未知障礙層停用時永不綠（見下），
       幾何與深度尺度校準兩者皆須成立。 */
    return p.geometryCalibrated === true &&
      p.depthScaleCalibrated === true;
  }
  function greenPrerequisites(p) {
    var s = p.settings;
    if (!s || typeof s !== "object") return false;
    var obstacleBlocks = (p.obstacles || []).some(function (o) {
      return o.dist == null || o.dist <= 6 || o.tooClose || o.depthUnknown || o.lat == null;
    });
    return p.level === "clear" &&
      p.gateReady === true && p.isRunning === true &&
      p.modeLabel === "偵測中" &&
      isNum(p.gen) && Math.floor(p.gen) === p.gen && p.gen >= 1 &&
      p.detectorReady === true && p.cameraReady === true &&
      p.gyroReady === true &&
      isNum(p.fps) && p.fps >= 3 &&
      isNum(p.blindZoneM) && p.blindZoneM > 0 && p.blindZoneM <= 1.2 &&
      isNum(p.tiltDeg) && p.tiltDeg >= 50 && p.tiltDeg <= 120 && p.tiltValid === true && isNum(p.rollDeg) && Math.abs(p.rollDeg) <= 25 && !!nativeVisiblePolygon(p,bevRangeOf(p)) && !nativeVisiblePolygon(p,bevRangeOf(p)).invalid &&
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
    /* v2.38 fallback 排除非阻擋雲端：側邊雲端不作
       side 目標、不作最近/頂卡目標（本地側邊行人
       照舊）。 */
    var side = obs.filter(function (o) {
      return !o.inCorridor && o.level !== "clear" &&
        !isNonBlockingCloud(o);
    }).sort(byUrgency)[0];
    if (side) return side;
    if (p.level === "danger" || p.level === "caution") return null;
    var corridor = obs.filter(function (o) { return o.inCorridor; })
      .sort(byUrgency)[0];
    return corridor || obs.filter(function (o) {
      return !isNonBlockingCloud(o);
    }).sort(byUrgency)[0] || null;
  }
  function sortedObstacles(p) {
    return (p.obstacles || []).slice().sort(function (a, b) {
      /* 原生警告目標置首（chips 與 BEV 標籤同目標）；無 id 時
         維持等級/走廊/距離排序。 */
      var wa = p.warnTargetId != null && a.id === p.warnTargetId ? 0 : 1;
      var wb = p.warnTargetId != null && b.id === p.warnTargetId ? 0 : 1;
      if (wa !== wb) return wa - wb;
      /* v2.38 非阻擋雲端 chips 沉底（仍列出顯示，
         不搶警告/頂卡位置）。 */
      var ca = isNonBlockingCloud(a) ? 1 : 0;
      var cb = isNonBlockingCloud(b) ? 1 : 0;
      if (ca !== cb) return ca - cb;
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
  function nativeVisiblePolygon(p, rangeM) {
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
    if (!isNum(rangeM) || rangeM < 1 || rangeM > 20 ||
        !Array.isArray(poly) || poly.length < 4 || poly.length > 128 ||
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
       （tilt 50–120/roll ±25/h 0.8–1.4/長邊 40–85）：合法列寬
       ≤2·coef·斜距的 0.94 倍、|lat| ≤coef·斜距的 1.24 倍，
       此處各留約 15% 餘裕；舊 schema 的 lat ±20m/dist 20m
       宣稱在此被擋（雷達 rangeM 外、視野外皆不宣稱）。 */
    var aMax = Math.tan(p.hfovDeg * Math.PI / 360);
    var bMax = aMax * 1280 / 720;
    var sinRoll = Math.sin(p.rollDeg * Math.PI / 180);
    var coef = Math.sqrt(aMax * aMax + bMax * bMax * sinRoll * sinRoll);
    var rows = poly.length / 2, prevDist = null;
    /* 顯示範圍 8m：多邊形驗證全列，回傳環裁切到
       rangeM 內（子集宣稱，不擴大覆蓋）；超出
       max(rangeM,6)m 上限仍整區不宣稱。 */
    var clipLeft = [], clipRight = [];
    var nearD = null, nearLeft = null, nearRight = null;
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
          dist < 0.19 || dist > Math.max(rangeM, 6) + 0.01 ||
          (prevDist != null &&
           (dist - prevDist < 0.1 || dist - prevDist > 0.3)) ||
          !(lp[0] < rp[0])) return invalid;
      var reach = Math.sqrt(dist * dist + height * height);
      if (Math.abs(lp[0]) > 1.45 * coef * reach + 0.05 ||
          Math.abs(rp[0]) > 1.45 * coef * reach + 0.05 ||
          rp[0] - lp[0] > 2.3 * coef * reach + 0.05) return invalid;
      if (i === 0) { nearD = dist; nearLeft = lp[0]; nearRight = rp[0]; }
      if (dist <= rangeM + 0.01) {
        clipLeft.push(lp); clipRight.push(rp);
      }
      prevDist = dist;
    }
    /* 面積與繞向：左近→遠＋右遠→近的鞋帶和恆負；面積近零
       （全程髮絲寬）是退化宣稱。合法掃描最小面積約 0.73m²，
       門檻 0.05m² 只擋退化，不誤殺窄視野。 */
    if (clipLeft.length < 2) return invalid;
    var ring = clipLeft.concat(clipRight.slice().reverse());
    var area2 = 0;
    for (var j = 0; j < ring.length; j++) {
      var cur = ring[j], nxt = ring[(j + 1) % ring.length];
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
    return { ring: ring, nearD: nearD,
             left: [{ lat: nearLeft, dist: nearD }],
             right: [{ lat: nearRight, dist: nearD }] };
  }
  function groundVisiblePolygon(p, rangeM) {
    if (!p.isRunning || !p.gateReady) return null;
    var tilt = p.tiltDeg, roll = p.rollDeg;
    if (!(tilt >= 50 && tilt <= 120) || Math.abs(roll) > 25) return null;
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
    return { left: leftPts, right: rightPts, nearD: nearD };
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
  /* v1.80 P0-4：配對列 ring（左近→遠＋右遠→近）摺成
     80 個 0.1m 距離 bin 的保守左右邊界（bin 內左界取
     L(dist) 最大、右界取 R(dist) 最小，端點與列 dist
     處評估，再內縮 0.5mm；bin 未完全落在 [near,far]
     內即空區間），fragment 以 dist 直接索引 O(1) 判
     未知區，不再逐像素跑最多 80 邊 PIP。bin 判 inside
     必為真 inside，邊界只往更未知偏，alpha 上限 0.28
     語意不變。與 MetalRadar.ringBins 同演算法，
     ci/test_map_ring_bins.py 逐像素比對原 PIP 驗證。
     無 ring 回 null；形狀不符回全空 bin（整區未知）。 */
  function ringBins(ring) {
    if (!ring) return null;
    /* 形狀不符：全空 bin（整區未知），不回 null 讓
       alpha 上限被跳過。 */
    function emptyBins() {
      var f = [];
      for (var k = 0; k < 80; k++) f.push(1e9, -1e9);
      return f;
    }
    if (ring.length < 4 || ring.length % 2 !== 0)
      return emptyBins();
    var rows = ring.length / 2;
    var dists = [], lefts = [], rights = [];
    for (var i = 0; i < rows; i++) {
      var lp = ring[i], rp = ring[ring.length - 1 - i];
      if (!lp || !rp || lp.length !== 2 || rp.length !== 2 ||
          !isNum(lp[0]) || !isNum(lp[1]) ||
          !isNum(rp[0]) || !isNum(rp[1]) ||
          Math.abs(rp[1] - lp[1]) > 0.01 || !(lp[0] < rp[0]) ||
          (dists.length && !(lp[1] > dists[dists.length - 1])))
        return emptyBins();
      dists.push(lp[1]); lefts.push(lp[0]); rights.push(rp[0]);
    }
    function interp(values, d) {
      if (d <= dists[0]) return values[0];
      if (d >= dists[rows - 1]) return values[rows - 1];
      var lo = 0, hi = rows - 1;
      while (hi - lo > 1) {
        var mid = (lo + hi) >> 1;
        if (dists[mid] <= d) lo = mid; else hi = mid;
      }
      var t = (d - dists[lo]) / (dists[hi] - dists[lo]);
      return values[lo] + t * (values[hi] - values[lo]);
    }
    var flat = [];
    for (var b = 0; b < 80; b++) {
      var d0 = b * 0.1, d1 = d0 + 0.1;
      if (!(d0 >= dists[0] && d1 <= dists[rows - 1])) {
        flat.push(1e9, -1e9);
        continue;
      }
      var samples = [d0, d1];
      dists.forEach(function (d) {
        if (d > d0 && d < d1) samples.push(d);
      });
      var l = -Infinity, r = Infinity;
      samples.forEach(function (d) {
        l = Math.max(l, interp(lefts, d));
        r = Math.min(r, interp(rights, d));
      });
      l += 0.0005; r -= 0.0005;
      if (l < r) flat.push(l, r); else flat.push(1e9, -1e9);
    }
    return flat;
  }
  /* bin 邊界編進 80x1 RGBA8 紋理供 fragment 取樣
     （WebGL1 fragment 動態索引 uniform 陣列不可靠，
     紋理取樣 O(1) 且相容）：R=左界、G=右界，範圍
     [-8,8]m、步階 16/255≈6.3cm，左界無條件進位、
     右界無條件捨去，量化只往更未知偏。 */
  function encodeRingBins(flat) {
    var px = new Uint8Array(80 * 4);
    for (var b = 0; b < 80; b++) {
      var l = flat[b * 2], r = flat[b * 2 + 1];
      px[b * 4] = Math.max(0, Math.min(255,
        Math.ceil((l + 8) / 16 * 255)));
      px[b * 4 + 1] = Math.max(0, Math.min(255,
        Math.floor((r + 8) / 16 * 255)));
      px[b * 4 + 3] = 255;
    }
    return px;
  }

  /* ---------- 真 3D 空間雷達（WebGL 透視投影） ----------
     不是 2D 等角假象：障礙物正方體建在 3D 座標
     (x=左右 lat, y=高度, z=-前方距離)，經透視投影矩陣 +
     lookAt 視圖矩陣 + 深度緩衝渲染，面法線進 shader 做光照。
     相機在自己後上方俯視前方（FSD 式視角），自己在下方。
     WebGL 不可用時退回 drawBev2D（舊 2D 路徑），不假裝 3D。 */
  var gl3d = null, gl3dFailed = false, glProg = null, glBuf = null;
  var glPtProg = null, glPtBuf = null;
  var glMapProg = null, glMapBuf = null, glMapBinTex = null;
  /* Apple 地圖貼雷達（顯示 only，絕不進警告/綠燈/方向
     決策）：原生 MKMapSnapshotter 北向快照經獨立 eval
     setMapImage 送入，WebGL 地面 quad 共用雷達 MVP
     （eye 3.6/center -2.4/fov 50），GPS 中心點釘雷達
     原點、1 公尺對 1 公尺（可見半徑 14m）。
     座標/heading 不進 JS：payload 只帶雷達座標四角。
     雙紋理 ping-pong 單 pass crossfade 300ms，避免
     alpha 凹陷；紋理 640x640 上傳，記憶體只留
     current+pending。 */
  var mapTex = { cur: null, prev: null, curSeq: 0, prevSeq: 0,
                 fadeStart: 0, canvas: null, pendingCanvas: null,
                 pendingSeq: 0,
                 shownSeq: 0, shownCorners: null, failedSeq: 0 };
  function mapFieldsValid(p) {
    var c = p.mapCorners;
    return isNum(p.mapSeq) && p.mapSeq > 0 &&
      Array.isArray(c) && c.length === 4 &&
      c.every(function (pt) {
        return Array.isArray(pt) && pt.length === 2 &&
          isNum(pt[0]) && isNum(pt[1]) &&
          Math.abs(pt[0]) <= 40 && Math.abs(pt[1]) <= 40;
      }) &&
      isNum(p.mapSpanM) && p.mapSpanM >= 5 && p.mapSpanM <= 60;
  }
  function mapAlphaBase(p, hasRing) {
    /* GPS accuracy 分級 alpha（v1.82 Howard：太淡，
       前面確實有路）：地圖近乎不透明當地面，精度只
       小幅分級＋文字標示，不再用淡化表不確定：
       <=5m 0.97、5-10 0.95、10-15 0.93、15-25 0.88、
       >25 0.82；未知區（無 ring）上限 0.88。
       報警不壓 alpha（v1.79）。 */
    var acc = isNum(p.mapAccuracyM) ? p.mapAccuracyM : 99;
    var a = acc <= 5 ? 0.97 : acc <= 10 ? 0.95 :
      acc <= 15 ? 0.93 : acc <= 25 ? 0.88 : 0.82;
    var ageMs = isNum(p.mapAgeMs) ? p.mapAgeMs : 0;
    if (ageMs > 30000) a *= 0.85;
    if (!hasRing) a = Math.min(a, 0.88);
    return a;
  }
  function setMapImage(seq, b64) {
    /* JS 驗上限才解碼：seq 正整數、b64 長度上限
       204800（150KB 硬上限對應）、charset 合法；
       同 seq/舊 seq 忽略。CSP img-src data:。 */
    if (!isNum(seq) || seq <= 0 || Math.floor(seq) !== seq)
      return;
    if (typeof b64 !== "string" || b64.length > 204800 ||
        !/^[A-Za-z0-9+/=]+$/.test(b64)) return;
    if (seq <= Math.max(mapTex.curSeq, mapTex.pendingSeq))
      return;
    var img = new Image();
    img.onload = function () {
      /* 競態：onload 遲到時若已有更新 seq，不覆蓋。 */
      if (seq <= Math.max(mapTex.curSeq, mapTex.pendingSeq))
        return;
      if (!img.naturalWidth || img.naturalWidth > 2048 ||
          !img.naturalHeight || img.naturalHeight > 2048) {
        mapTex.failedSeq = seq;
        return;
      }
      try {
        var cv = document.createElement("canvas");
        cv.width = 640; cv.height = 640;
        cv.getContext("2d").drawImage(img, 0, 0, 640, 640);
        mapTex.pendingCanvas = cv;
        mapTex.pendingSeq = seq;
        if (mapTex.failedSeq === seq) mapTex.failedSeq = 0;
      } catch (e) { mapTex.failedSeq = seq; }
    };
    img.onerror = function () {
      /* 載入失敗（如 rule list/CSP 擋下）：清 pending
         誠實標示，不假裝顯示中；原生圖齡/
         位移觸發重產後新 seq 可再試。 */
      if (mapTex.pendingSeq === seq) {
        mapTex.pendingCanvas = null;
        mapTex.pendingSeq = 0;
      }
      mapTex.failedSeq = seq;
    };
    img.src = "data:image/jpeg;base64," + b64;
  }
  /* 地圖固定標示（雷達左下，不被裁/遮）：狀態、GPS
     ±Xm、「地圖僅供參考，障礙以點雲警告為準」，地圖
     實際顯示時加「Apple 地圖」attribution。背景不用
     白色（零白維持）。 */
  /* v1.85 Howard：雷達向下擴張不是放大。投影以參考高
     href=min(h, w*0.97) 錨定頂部：原點/使用者/公尺標籤
     位置與比例不隨擴張改變，擴張區只延續地面/地圖背景。
     Metal 同公式（Sources/MetalRadar.swift）。
     v1.87 修正：0.97 為 Howard 真機 v1.84 截圖實量
     （雷達高363pt/寬374pt）；v1.85 誤用 1.04 使原點
     下移約21pt，Howard 實機指出後改回上版位置。
     上方也擴張（橫幅佔位移除、雷達向上長高）後，
     top offset E=h-1.173w 把原點錨在距雷達底固定
     位置：h 變大多少、E 就變大多少，原點絕對位置、
     視角高度、距離比例全不變，多的高度只在上方
     露出更遠地面/地圖。橫向（h<=1.15w）不擴張，
     href=h、E=0，投影與 v1.84 完全一致。 */
  function radarRefH(w, h) {
    // 直向畫布恆 0.97w：小螢幕/hero 高度變化不漂移
    return h > w ? w * 0.97 : h;
  }
  function radarTopOffset(w, h) {
    return h > w ? Math.max(0, h - w * 1.173) : 0;
  }
  function drawMapLabel(ctx, p, w, h, mapShowing) {
    if (typeof p.mapStatus !== "string" ||
        p.mapStatus === "off" || !p.mapStatus) return;
    var lines = [p.mapStatus];
    if (isNum(p.mapAccuracyM))
      lines.push("GPS ±" + Math.round(p.mapAccuracyM) + "m");
    lines.push("地圖僅供參考，障礙以點雲警告為準");
    if (mapTex.failedSeq && isNum(p.mapSeq) &&
        mapTex.failedSeq >= p.mapSeq)
      lines.push("地圖圖載入失敗，等待重產");
    if (mapShowing) lines.push("Apple 地圖");
    ctx.font = "700 9px 'PingFang TC',sans-serif";
    var lw = 0;
    lines.forEach(function (t) {
      lw = Math.max(lw, ctx.measureText(t).width);
    });
    lw = Math.min(lw + 10, w * 0.42);
    var lh = lines.length * 12 + 6;
    ctx.fillStyle = "rgba(233,235,238,.88)";
    ctx.fillRect(6, h - lh - 6, lw, lh);
    ctx.fillStyle = "rgba(35,48,62,.98)";
    ctx.textAlign = "left"; ctx.textBaseline = "middle";
    lines.forEach(function (t, i) {
      ctx.fillText(t, 11, h - lh + 6 + i * 12, lw - 8);
    });
  }
  var cloudPtCache = { key: null, data: null, uploaded: null };
  /* v1.70 點雲重建預分配：ping-pong 兩塊 buffer 索引直寫，
     不再 pts.push 增長 + Float32Array 全複製（尖峰 11-23ms
     主因）。高度 LUT 開機預算 256 條（RGB/柱點 y/yl）。 */
  var cloudPtBufs = [new Float32Array(9000 * 8),
                     new Float32Array(9000 * 8)];
  var cloudPtBufFlip = 0, glPtBufAlloc = false;
  /* v1.72 平滑過渡（5人研究共識）：ego-motion shader 補償
     + 新幀淡入 + rAF 重畫。顯示層 only，警告不動。
     shift=v*age 上限0.25m，age上限400ms，淡入50ms。 */
  var cloudFrameAt = 0, cloudBaseAgeMs = 0, smoothRaf = 0;
  /* v1.74 smooth 降 30Hz 總量上限：舊版 smooth rAF 以
     15ms 門檻全量 drawBev ~60次/秒 + renderBody 30次/秒
     = 60-90次/秒全量重建靜態幾何/bufferData/雙canvas
     合成，主因卡頓。改以「距上次任一 drawBev >=33ms」
     把關，render+smooth 合計 <=~30Hz；點雲 ego 補償/
     淡入 30Hz 更新（雲端實收 17-22fps 本就低於此）。
     顯示層 only，警告不動。 */
  var lastBevDrawAt = 0;
  var jsRenderMsRing = [];
  function cloudCompMatrix(p) {
    var ageMs = cloudBaseAgeMs +
      (cloudFrameAt ? performance.now() - cloudFrameAt : 0);
    var v = 0;
    if (p && p.walkSpeedSource !== "stationary") {
      v = isNum(p.walkSpeedMps) ? p.walkSpeedMps :
        (p.settings && isNum(p.settings.walkSpeed)
          ? p.settings.walkSpeed * 0.7 : 0);
    }
    var shift = Math.max(0, Math.min(0.25,
      v * Math.max(0, Math.min(ageMs, 400)) / 1000));
    var m = [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,shift,1];
    return m;
  }
  function scheduleSmooth() {
    if (smoothRaf) return;
    smoothRaf = requestAnimationFrame(function (ts) {
      smoothRaf = 0;
      if (ts - lastBevDrawAt < 33) { scheduleSmooth(); return; }
      if (!last || !last.isRunning || staleShown ||
          !cloudPtCache.data ||
          document.visibilityState !== "visible") return;
      try { drawBev(last); } catch (e) { return; }
      var ageMs = cloudBaseAgeMs +
        (performance.now() - cloudFrameAt);
      if (ageMs < 420) scheduleSmooth();
    });
  }
  var heightLUT = null;
  function buildHeightLUT() {
    var ramp = [[0, 0.18, 0.62, 0.56], [0.5, 0.34, 0.72, 0.29],
                [1.0, 0.89, 0.79, 0.23], [1.7, 0.88, 0.47, 0.25],
                [2.5, 0.78, 0.29, 0.78]];
    var lut = new Float32Array(256 * 28); // r,g,b,n, y/yl x12
    for (var code = 0; code < 256; code++) {
      var known = code > 0;
      var hgt = known ? (code >= 255 ? 5.1 : code * 0.02) : 0.3;
      var cr = 0.78, cg = 0.29, cb = 0.78;
      for (var k = 1; k < ramp.length; k++) {
        if (hgt <= ramp[k][0] || k === ramp.length - 1) {
          var a = ramp[k - 1], b = ramp[k];
          var t = Math.max(0, Math.min(1,
            (hgt - a[0]) / (b[0] - a[0])));
          cr = a[1] + (b[1] - a[1]) * t;
          cg = a[2] + (b[2] - a[2]) * t;
          cb = a[3] + (b[3] - a[3]) * t;
          break;
        }
      }
      if (!known) {
        var grey = (cr + cg + cb) / 3;
        cr = cr * 0.45 + grey * 0.55;
        cg = cg * 0.45 + grey * 0.55;
        cb = cb * 0.45 + grey * 0.55;
      }
      var o = code * 28;
      lut[o] = cr; lut[o + 1] = cg; lut[o + 2] = cb;
      var step = Math.max(0.26, hgt / 9), n = 0;
      for (var y = 0.09; y <= hgt + 0.01 && n < 12; y += step) {
        lut[o + 4 + n * 2] = y;
        lut[o + 5 + n * 2] = 0.82 + 0.18 * Math.min(1, y / hgt);
        n++;
      }
      lut[o + 3] = n;
    }
    return lut;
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
    try {
      var cv = $("bev3d");
      if (!cv) { gl3dFailed = true; return null; }
      var gl = cv.getContext("webgl", { alpha: false, antialias: true }) ||
               cv.getContext("experimental-webgl");
      if (!gl) { gl3dFailed = true; return null; }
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
      /* 雲端高斯點雲 program：gl_Points 軟圓 splat，
         點大小依透視距離（aSize 為世界尺寸公尺）。 */
      var pvs = sh(gl.VERTEX_SHADER,
        "attribute vec3 aPos; attribute vec4 aCol;" +
        " attribute float aSize;" +
        "uniform mat4 uMVP; uniform float uScale;" +
        "uniform mat4 uComp; uniform float uFade;" +
        " varying vec4 vCol;" +
        "void main(){ vCol=vec4(aCol.rgb,aCol.a*uFade);" +
        " vec4 mv=uMVP*uComp*vec4(aPos,1.0); gl_Position=mv;" +
        " gl_PointSize=clamp(aSize*uScale/max(1.0,mv.w)," +
        " 2.0, 34.0); }");
      var pfs = sh(gl.FRAGMENT_SHADER,
        "precision mediump float; varying vec4 vCol;" +
        "void main(){ float d=length(gl_PointCoord-vec2(0.5));" +
        " float a=vCol.a*smoothstep(0.5,0.22,d);" +
        " if(a<0.01) discard;" +
        " gl_FragColor=vec4(vCol.rgb,a); }");
      var pprog = gl.createProgram();
      gl.attachShader(pprog, pvs); gl.attachShader(pprog, pfs);
      gl.linkProgram(pprog);
      if (!gl.getProgramParameter(pprog, gl.LINK_STATUS))
        throw new Error(gl.getProgramInfoLog(pprog));
      glPtProg = { prog: pprog,
        aPos: gl.getAttribLocation(pprog, "aPos"),
        aCol: gl.getAttribLocation(pprog, "aCol"),
        aSize: gl.getAttribLocation(pprog, "aSize"),
        uMVP: gl.getUniformLocation(pprog, "uMVP"),
        uScale: gl.getUniformLocation(pprog, "uScale"),
        uComp: gl.getUniformLocation(pprog, "uComp"),
        uFade: gl.getUniformLocation(pprog, "uFade") };
      glPtBuf = gl.createBuffer(); glPtBufAlloc = false;
      /* 地圖 quad program：雙紋理 crossfade，fragment 依
         世界座標做走廊減半/近區低/5-8m 淡/14-15.5m radial
         fade out/behind ego 淡化。UV NW(0,0) NE(1,0)
         SE(1,1) SW(0,1)，UNPACK_FLIP_Y_WEBGL=false。
         shader 失敗只停地圖，不拖垮 3D 雷達。 */
      try {
      var mvs = sh(gl.VERTEX_SHADER,
        "attribute vec3 aPos; attribute vec2 aUV;" +
        "uniform mat4 uMVP; varying vec2 vUV;" +
        " varying vec2 vWorld;" +
        "void main(){ vUV=aUV; vWorld=vec2(aPos.x,-aPos.z);" +
        " gl_Position=uMVP*vec4(aPos,1.0); }");
      var mfs = sh(gl.FRAGMENT_SHADER,
        "precision mediump float; varying vec2 vUV;" +
        " varying vec2 vWorld;" +
        "uniform sampler2D uPrev; uniform sampler2D uCur;" +
        "uniform float uFade; uniform float uAlpha;" +
        "uniform float uCorridorHalf;" +
        "uniform sampler2D uRingBins; uniform int uHasRing;" +
        "void main(){" +
        " vec4 c=mix(texture2D(uPrev,vUV)," +
        " texture2D(uCur,vUV),uFade);" +
        " float d=vWorld.y;" +
        " float r=length(vWorld);" +
        " float a=uAlpha;" +
        /* 未知區（可見 ring 外）alpha 上限 0.28。v1.80
           P0-4：uRingBins 為 80x1 bin 邊界紋理（R=左界
           G=右界，[-8,8]m 保守量化），dist 直接取樣
           O(1) 判 inside，不再逐像素 PIP；邊界只往更
           未知偏。 */
        " if(uHasRing==1){" +
        "  bool inside=false;" +
        "  if(d>=0.0&&d<8.0){" +
        "   vec4 enc=texture2D(uRingBins," +
        "vec2((floor(d*10.0)+0.5)/80.0,0.5));" +
        "   float bl=enc.r*16.0-8.0;" +
        "   float br=enc.g*16.0-8.0;" +
        "   inside=vWorld.x>bl&&vWorld.x<br;" +
        "  }" +
        "  if(!inside) a=min(a,0.88);" +
        " }" +
        /* v1.82 衰減全刪＋飽和增強＋不乘紋理 alpha */
        " a*=1.0-smoothstep(14.0,15.5,r);" +
        " float luma=dot(c.rgb,vec3(0.299,0.587,0.114));" +
        " vec3 boosted=clamp(" +
        " mix(vec3(luma),c.rgb,1.25),0.0,1.0);" +
        " gl_FragColor=vec4(boosted,a); }");
      var mprog = gl.createProgram();
      gl.attachShader(mprog, mvs); gl.attachShader(mprog, mfs);
      gl.linkProgram(mprog);
      if (!gl.getProgramParameter(mprog, gl.LINK_STATUS))
        throw new Error(gl.getProgramInfoLog(mprog));
      glMapProg = { prog: mprog,
        aPos: gl.getAttribLocation(mprog, "aPos"),
        aUV: gl.getAttribLocation(mprog, "aUV"),
        uMVP: gl.getUniformLocation(mprog, "uMVP"),
        uPrev: gl.getUniformLocation(mprog, "uPrev"),
        uCur: gl.getUniformLocation(mprog, "uCur"),
        uFade: gl.getUniformLocation(mprog, "uFade"),
        uAlpha: gl.getUniformLocation(mprog, "uAlpha"),
        uCorridorHalf: gl.getUniformLocation(
          mprog, "uCorridorHalf"),
        uRingBins: gl.getUniformLocation(mprog, "uRingBins"),
        uHasRing: gl.getUniformLocation(mprog, "uHasRing") };
      glMapBuf = gl.createBuffer();
      glMapBinTex = gl.createTexture();
      } catch (e) { glMapProg = null; glMapBuf = null; }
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
  function drawBev3D(p, labelsOnly) {
    /* labelsOnly：Metal 雷達層渲染場景，WebUI 只畫 2D
       標籤 overlay（距離/圖例/地圖標示/側牆），不跑
       WebGL 幾何與點雲重建。 */
    var gl = labelsOnly ? null : initGL3D();
    if (!gl && !labelsOnly) return false;
    var cv = $("bev3d");
    var s = fitCanvas(cv), w = s.w, h = s.h;
    if (gl) gl.viewport(0, 0, cv.width, cv.height);
    var rangeM = bevRangeOf(p);
    var corridorHalf = corridorHalfOf(p);  // 總寬 60cm 藍帶
    var ds = displayState(p);
    /* mapShowing 以實際畫出的 quad 定義（供可見 alpha/
       斜紋/Apple 標籤）：新圖未 ready 時續畫舊圖舊四角
       避免消失閃爍；pending 未畫不宣稱；payload 四角
       無效（GPS 過期/heading 失效/精度不足）不續畫。 */
    var mapDrawCorners = null, mapDrawSeq = 0;
    if (labelsOnly && mapFieldsValid(p)) {
      mapDrawCorners = p.mapCorners;
      mapDrawSeq = p.mapSeq;
    } else if (mapFieldsValid(p) && glMapProg) {
      if (mapTex.curSeq === p.mapSeq ||
          mapTex.pendingSeq === p.mapSeq) {
        mapDrawCorners = p.mapCorners;
        mapDrawSeq = p.mapSeq;
      } else if (mapTex.shownCorners &&
                 mapTex.shownSeq > 0 &&
                 mapTex.shownSeq < p.mapSeq &&
                 mapTex.curSeq === mapTex.shownSeq) {
        mapDrawCorners = mapTex.shownCorners;
        mapDrawSeq = mapTex.shownSeq;
      }
    }
    var mapActive = !!mapDrawCorners;
    /* 相機：自己後上方，俯視前方 8m 3D 空間（Howard
       2026-12-23：雷達 8m、眼高 3.6）。眼高 4.2->3.6
       （研究：3.6 約成人身高 2.1 倍，人物/點雲高度不
       壓扁）；8m 取景 center -1.6->-2.4、fov 52->50，
       地面 0m 約 80% 高、8m 約 21%、8m 人物頭頂約 4%
       入框，0-1.2m 近區間距約 17.7% 優於舊 16.5%。
       近大遠小由真透視投影決定，障礙/點雲/網格同源。 */
    var eye = [0, 3.6, 3.2], center = [0, 0, -2.4];
    var href = radarRefH(w, h);
    var mvp = matMul(
      matPerspective(50 * Math.PI / 180, w / Math.max(1, href), 0.1, 60),
      matLookAt(eye, center, [0, 1, 0]));
    /* 錨定：clipY' = a*clipY + (1-a-2E/h)*clipW，
       a=href/h、E=上方擴張量。原點/公尺像素位置不變，
       上下擴張區由地面/地圖幾何自然延續（不拉伸）。 */
    var anchorA = href / Math.max(1, h);
    var anchorB = 1 - anchorA
      - 2 * radarTopOffset(w, h) / Math.max(1, h);
    for (var mc = 0; mc < 4; mc++)
      mvp[mc * 4 + 1] = anchorA * mvp[mc * 4 + 1] +
        anchorB * mvp[mc * 4 + 3];
    function project(x, y, z) {
      var cx = mvp[0]*x + mvp[4]*y + mvp[8]*z + mvp[12];
      var cy = mvp[1]*x + mvp[5]*y + mvp[9]*z + mvp[13];
      var cw = mvp[3]*x + mvp[7]*y + mvp[11]*z + mvp[15];
      if (!(cw > 0)) return null;
      return [(cx / cw * 0.5 + 0.5) * w, (0.5 - cy / cw * 0.5) * h];
    }
    /* 圖層順序：底色地面 -> 地圖 quad -> 未知斜紋 ->
       可見淡白/走廊/格線/距離圈 -> 人物/ego（寫深度
       遮擋點雲）-> 點雲 -> 2D 標籤。透明層 depthWrite
       關、depthTest 開。 */
    var groundG = new Geo(), g = new Geo(), lines = new Geo();
    var hatchG = new Geo(), solidG = new Geo();
    function rgba(hex, a) { var c = hexRGB(hex); return [c[0], c[1], c[2], a]; }
    /* 地面：深色儀器底大平面（未覆蓋區） */
    groundG.quad([-14,0,3],[14,0,3],[80,0,-120],[-80,0,-120],
           rgba(mapActive ? "#2D333F" : "#1d1d1f", 1));
    /* 可見地面多邊形（原生幾何）亮區 */
    var nativeVis = nativeVisiblePolygon(p, rangeM);
    var vis = nativeVis && !nativeVis.invalid ? nativeVis :
      nativeVis ? null : groundVisiblePolygon(p, rangeM);
    var ring = null;
    if (vis && vis.ring) ring = vis.ring;
    else if (vis) ring = vis.left.map(function (pt) { return [pt.lat, pt.dist]; })
      .concat(vis.right.slice().reverse().map(function (pt) {
        return [pt.lat, pt.dist]; }));
    if (ring && ring.length >= 3) {
      var c0 = [ring[0][0], 0.012, -ring[0][1]];
      for (var i = 1; i + 1 < ring.length; i++)
        g.tri(c0, [ring[i][0],0.012,-ring[i][1]],
              [ring[i+1][0],0.012,-ring[i+1][1]],
              rgba("#3A3A3C", mapActive ? 0.0 : 1));
      /* 近盲區 */
      if (vis.nearD > 0.3 && vis.left && vis.right)
        g.tri([0,0.02,0], [vis.left[0].lat,0.02,-vis.left[0].dist],
              [vis.right[0].lat,0.02,-vis.right[0].dist],
              rgba("#E8D9B0", mapActive ? 0.4 : 0.85));
    }
    /* 覆蓋上限：可見多邊形實際掃到的最遠列；走廊/格線/
       距離圈只畫到覆蓋內，不在未覆蓋暗區暗示覆蓋（8m
       遠列幾何算不出時 ring 截斷，此處跟著截）。 */
    var coverM = rangeM;
    if (ring) {
      coverM = 0;
      ring.forEach(function (pt) {
        if (pt[1] > coverM) coverM = pt[1];
      });
      coverM = Math.min(coverM, rangeM);
    }
    /* 通道帶 */
    if (ring) g.quad([-corridorHalf,0.025,0],[corridorHalf,0.025,0],
      [corridorHalf,0.025,-coverM],[-corridorHalf,0.025,-coverM],
      rgba("#9CC4E8", mapActive ? 0.25 : 0.55));
    /* 地面比例網格（v1.60）：0.5m 交替色帶 + 縱線每
       0.5m（x -2..2）+ 橫線每 0.5m，1m 主線加深。
       距離一眼可讀：數格子即公尺，不靠猜透視。 */
    if (ring) {
      for (var bd = 0; bd < coverM; bd += 0.5) {
        if (Math.round(bd * 2) % 2 === 0) continue;
        g.quad([-2.5, 0.028, -bd], [2.5, 0.028, -bd],
               [2.5, 0.028, -Math.min(coverM, bd + 0.5)],
               [-2.5, 0.028, -Math.min(coverM, bd + 0.5)],
                   rgba("#8E8E93", mapActive ? 0.0 : 0.28));
      }
      for (var gx = -2; gx <= 2.001; gx += 0.5) {
        var majorX = Math.abs(gx % 1) < 0.01;
        lines.quad([gx - 0.008, 0.032, 0], [gx + 0.008, 0.032, 0],
                   [gx + 0.008, 0.032, -coverM],
                   [gx - 0.008, 0.032, -coverM],
                   rgba(majorX ? "#AEAEB2" : "#636366",
                        majorX ? 0.75 : 0.45));
      }
      for (var gd = 0.5; gd <= coverM + 0.001; gd += 0.5) {
        var majorD = Math.abs(gd % 1) < 0.01;
        lines.quad([-2.5, 0.032, -gd - 0.008],
                   [2.5, 0.032, -gd - 0.008],
                   [2.5, 0.032, -gd + 0.008],
                   [-2.5, 0.032, -gd + 0.008],
                   rgba(majorD ? "#AEAEB2" : "#636366",
                        majorD ? 0.9 : 0.45));
      }
    }
    /* 距離圈 1–8m：3D 地面圓弧線（逐米） */
    [1, 2, 3, 4, 5, 6, 7, 8].forEach(function (d) {
      if (d > rangeM) return;
      if (ring && d > coverM) return;
      var prev = null;
      for (var a = -70; a <= 70; a += 5) {
        var rad = a * Math.PI / 180;
        var pt = [Math.sin(rad) * d, 0.03, -Math.cos(rad) * d];
        if (prev) lines.quad(
          [prev[0],0.03,prev[2]],[pt[0],0.03,pt[2]],
          [pt[0],0.045,pt[2]],[prev[0],0.045,prev[2]],
          rgba("#FFFFFF", 0.16));
        prev = pt;
      }
    });
    /* 未知斜紋（地圖之上、只在未知區）：diagonal 線段
       中點以 pointInPolygon 判是否在可見 ring 內；
       無 ring 時整體未知、斜紋全覆蓋。地圖 active 才畫，
       不改變無地圖時的既有視覺。 */
    if (mapActive) {
      for (var hx = -9; hx <= 9; hx += 0.45) {
        for (var hd = -1; hd <= rangeM; hd += 0.45) {
          var mx = hx + 0.16, md = hd + 0.16;
          if (ring && pointInPolygon(mx, md, ring)) continue;
          hatchG.quad([hx,0.016,-hd],[hx+0.05,0.016,-hd],
            [hx+0.37,0.016,-hd-0.32],[hx+0.32,0.016,-hd-0.32],
            rgba("#5A6B7A", 0.12));
        }
      }
      /* GPS 精度圈 1:1 半徑畫在原點周圍：超過 8m 部分
         裁切只標文字，不縮圈假裝精確。 */
      if (isNum(p.mapAccuracyM) && p.mapAccuracyM > 0) {
        var accR = p.mapAccuracyM, prevA = null;
        for (var aa = -180; aa <= 180; aa += 6) {
          var arad = aa * Math.PI / 180;
          var apt = [Math.sin(arad) * accR, 0.034,
                     -Math.cos(arad) * accR];
          if (prevA && Math.hypot(apt[0], apt[2]) <= 9.5 &&
              Math.hypot(prevA[0], prevA[2]) <= 9.5)
            lines.quad([prevA[0],0.034,prevA[2]],
              [apt[0],0.034,apt[2]],[apt[0],0.05,apt[2]],
              [prevA[0],0.05,prevA[2]], rgba("#5C82C0", 0.95));
          prevA = apt;
        }
      }
    }
    /* 雲端高斯真 3D 點雲層：柵格尺寸/cell 以 header
       為準（cloudGridW/H/cellM，舊殼缺欄退 100x100/0.1），
       x[-gw*cell/2, +gw*cell/2)、y[0, gh*cell)、row0=遠，
       伺服器柵格變細（例 200x200/0.05）自動適應。
       每佔據格沿真高度（proto2 code*0.02m，255>=5.1m）
       以 0.18m 步距疊密柱軟圓 splat，點大小依透視距離
       且隨 cell 縮小，顏色高度色階分明（低青綠->綠->
       黃->橘->高紫紅）再依距離淡化，半透明疊加。
       高度未知（舊 server/code=0）示意高度 + alpha
       減半 + 灰化，不冒充量測。點數上限 22000 抽稀，
       同幀（cloudGridSeq）快取點陣列且 GPU buffer 只
       在新幀上傳，雷達重繪不重算不重傳、不卡幀。
       僅顯示不進警告；stale 原生移除。 */
    var cloudPts = null, cloudKey = null;
    if (p.cloudGridCleared) {
      cloudPtCache = { key: null, data: null, uploaded: null };
    } else if (!p.cloudGridB64 && cloudPtCache.data) {
      /* 原生顯示柵格 30Hz delta（v1.70），無新柵格沿用
         快取點雲；cleared 才清（上方），不閃爍不卡。 */
      cloudPts = cloudPtCache.data;
      cloudKey = cloudPtCache.key;
    }
    if (p.cloudGridB64 && !labelsOnly) {
      var gw = isNum(p.cloudGridW) && p.cloudGridW > 0 ?
        Math.floor(p.cloudGridW) : 100;
      var gh = isNum(p.cloudGridH) && p.cloudGridH > 0 ?
        Math.floor(p.cloudGridH) : 100;
      var cell = isNum(p.cloudCellM) && p.cloudCellM >= 0.01 &&
        p.cloudCellM <= 1 ? p.cloudCellM : 0.1;
      cloudKey = (isNum(p.cloudGridSeq) ? "s" + p.cloudGridSeq :
        "b" + p.cloudGridB64.length + "_" +
        p.cloudGridB64.slice(0, 48)) +
        "|" + gw + "x" + gh + "@" + cell + "|" + rangeM;
      if (cloudPtCache.key === cloudKey) {
        cloudPts = cloudPtCache.data;
      } else {
        try {
          var bin = atob(p.cloudGridB64);
          var hbin = p.cloudHeightB64 ?
            atob(p.cloudHeightB64) : null;
          var cells = gw * gh;
          if (bin.length === cells) {
            if (hbin && hbin.length !== cells) hbin = null;
            /* v1.70 單遍預分配重建：列範圍算術算出，佔據
               計數與寫入同遍（keepMod 抽稀需先計數，故先
               掃一遍計數、再寫入；兩遍皆只 charCodeAt，
               重活全查 LUT/列快取，索引直寫預分配 buffer）。 */
            if (!heightLUT) heightLUT = buildHeightLUT();
            var rLo = Math.max(0, Math.ceil(
              (gh * cell - rangeM) / cell - 0.5));
            var rHi = Math.min(gh - 1, Math.floor(
              (gh * cell - 0.15) / cell - 0.5));
            /* v1.77 8m：keepMod 只以 <=5m 近區佔據計，
               5-8m 遠區另 x3 抽稀，近距點雲密度不被
               遠區稀釋；9000 點上限不放大（保效能），
               近而遠寫入觸頂先截遠處。 */
            var occupied = 0, yMax0 = gh * cell;
            for (var r0 = rLo; r0 <= rHi; r0++) {
              if (yMax0 - (r0 + 0.5) * cell > 5) continue;
              var base0 = r0 * gw;
              for (var c0 = 0; c0 < gw; c0++)
                if (bin.charCodeAt(base0 + c0)) occupied++;
            }
            var keepMod = Math.max(1, Math.ceil(occupied / 1400));
            cloudPtBufFlip ^= 1;
            var buf = cloudPtBufs[cloudPtBufFlip];
            var o = 0, xMin = -gw * cell / 2, yMax = gh * cell;
            var sizeBase = Math.max(0.065, cell * 1.15);
            outer:
            for (var r = rHi; r >= rLo; r--) {
              var distC = yMax - (r + 0.5) * cell;
              var fade = Math.max(0.5,
                Math.min(1, 1.18 - distC / 13));
              var aFade = Math.max(0.5,
                Math.min(1, 1.15 - distC / 14));
              var alphaK = 0.78 * aFade, alphaU = 0.34 * aFade;
              var size = sizeBase + 0.035 * Math.exp(-distC / 1.5);
              var rowBase = r * gw, r3 = r * 3;
              for (var c = 0; c < gw; c++) {
                var idx = rowBase + c;
                if (!bin.charCodeAt(idx)) continue;
                var mod = distC > 5 ? keepMod * 3 : keepMod;
                if (mod > 1 && ((r3 + c) % mod)) continue;
                var hCode = hbin ? hbin.charCodeAt(idx) : 0;
                var lo = hCode * 28;
                var cr = heightLUT[lo] * fade;
                var cg = heightLUT[lo + 1] * fade;
                var cb = heightLUT[lo + 2] * fade;
                var alpha = hCode > 0 ? alphaK : alphaU;
                var latC = xMin + (c + 0.5) * cell;
                var hh = (r * 374761393 + c * 668265263) >>> 0;
                hh = ((hh ^ (hh >>> 13)) * 1274126177) >>> 0;
                var jx = (((hh >>> 22) & 1023) / 1023 - 0.5) *
                  cell * 0.5;
                var jz = (((hh >>> 12) & 1023) / 1023 - 0.5) *
                  cell * 0.5;
                var n = heightLUT[lo + 3];
                for (var k2 = 0; k2 < n; k2++) {
                  if (o >= 9000 * 8) break outer;
                  var yl = heightLUT[lo + 5 + k2 * 2];
                  buf[o++] = latC + jx;
                  buf[o++] = heightLUT[lo + 4 + k2 * 2];
                  buf[o++] = -distC + jz;
                  buf[o++] = cr * yl;
                  buf[o++] = cg * yl;
                  buf[o++] = cb * yl;
                  buf[o++] = alpha;
                  buf[o++] = size;
                }
              }
            }
            cloudPts = buf.subarray(0, o);
          }
        } catch (e) { cloudPts = null; }
        cloudPtCache = { key: cloudKey, data: cloudPts,
                         uploaded: cloudPtCache.uploaded };
        cloudFrameAt = performance.now();
        cloudBaseAgeMs = isNum(p.cloudAgeMs) ? p.cloudAgeMs : 0;
        scheduleSmooth();
      }
    }
    /* 障礙物：路人用 3D 路人模型，其他用三軸薄盒
       （thinBoxDims：實測寬×封頂高×薄深，近面錨定
       dist，地面半透明帶 = 安全半寬不確定性） */
    var obstacles = p.isRunning ? (p.obstacles || []) : [];
    var target = pickDisplayTarget(p);
    var labelPts = [];
    obstacles.forEach(function (o) {
      /* Howard v1.63：取消正方形/方塊障礙顯示（不準），
         雷達只留高斯點雲 + 行人模型；警告邏輯在原生不變。 */
      if (o.superClass !== "person") return;
      var dims = thinBoxDims(o), lat, dist;
      /* 牆面（heightM 非空）：寬×高 = planeExtent 實測
         （高封頂 3m），同空間比例畫薄板；位置用實際
         dist/lat，不走 tooClose 的 0.9m 近似。 */
      var isWall = isNum(o.heightM);
      if (isWall && o.dist != null) {
        dist = clamp(o.dist, 0.3, rangeM);
        lat = clamp(o.lat == null ? 0 : o.lat, -3.4, 3.4);
      } else if (o.tooClose) {
        var br = clamp(o.bearing || 0, -60, 60) * Math.PI / 180;
        lat = Math.sin(br) * 0.9; dist = Math.cos(br) * 0.9;
      } else if (o.dist == null) {
        var a2 = clamp((o.bearing || 0) * Math.PI / 180, -1.05, 1.05);
        lat = Math.sin(a2) * rangeM; dist = Math.cos(a2) * rangeM;
      } else {
        dist = Math.min(o.dist, rangeM);
        lat = o.lat == null ?
          Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180) * o.dist : o.lat;
        lat = clamp(lat, -3.4, 3.4);
      }
      var hex = !p.gateReady ? "#BFC6CD" :
        o.level === "danger" ? "#C2452D" :
        o.level === "caution" ? "#D99A2B" :
        ds.green ? "#2E9E57" : "#8A939E";
      /* 近面錨定：盒中心前移 d/2，近面落在 dist 平面
         （dist 是近面距離，不是盒中心）。 */
      var centerDist = dist + dims.d / 2;
      /* 地面半透明不確定帶：半寬 safetyHalf（安全
         半寬），無安全資訊退盒寬一半；widthTruncated
         時透明度更低（真寬超出帶外未知）。 */
      var bandHalf = dims.safetyHalf != null ?
        dims.safetyHalf : dims.w / 2;
      g.quad([lat-bandHalf,0.035,-dist],
             [lat+bandHalf,0.035,-dist],
             [lat+bandHalf,0.035,-dist-dims.d],
             [lat-bandHalf,0.035,-dist-dims.d],
             rgba("#3A4652", o.widthTruncated ? 0.14 : 0.28));
      var height = dims.h;
      if (o.superClass === "person" && !isWall) {
        /* 3D 路人模型：雙腿 + 軀幹 + 頭，高固定 1.7m，
           寬封頂 0.6m（thinBoxDims） */
        var pw = dims.w;
        solidG.box(lat - pw * 0.24, 0, -centerDist, pw * 0.33, 0.8, 0.18, rgba(hex, 1));
        solidG.box(lat + pw * 0.24, 0, -centerDist, pw * 0.33, 0.8, 0.18, rgba(hex, 1));
        solidG.box(lat, 0.8, -centerDist, pw, 0.6, 0.24, rgba(hex, 1));
        solidG.box(lat, 1.42, -centerDist, 0.26, 0.28, 0.26, rgba(hex, 1));
      } else {
        /* 三軸薄盒：實測寬 × 封頂高 × 薄深 */
        solidG.box(lat, 0, -centerDist, dims.w, dims.h, dims.d, rgba(hex, 1));
      }
      if (o === target && p.gateReady) {
        var e = dims.w / 2 + 0.03, ez = dims.d / 2 + 0.03;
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
      labelPts.push({ o: o, lat: lat, dist: centerDist, size: height });
    });
    /* 自己：平面原點標記（貼地面圓點，無 3D 行人） */
    [[0.22, "#FFFFFF", 0.04], [0.15, "#2B2F36", 0.05]].forEach(function (disc) {
      var r = disc[0], col = rgba(disc[1], 1), y = disc[2];
      for (var k = 0; k < 24; k++) {
        var a0 = k / 24 * 2 * Math.PI, a1 = (k + 1) / 24 * 2 * Math.PI;
        solidG.tri([0, y, 0],
              [Math.cos(a0) * r, y, Math.sin(a0) * r],
              [Math.cos(a1) * r, y, Math.sin(a1) * r], col);
      }
    });
    /* 渲染（labelsOnly 跳過 WebGL，Metal 層負責場景） */
    if (!labelsOnly) {
    var bg = hexRGB("#1d1d1f");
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
    drawGeo(groundG);
    /* 地圖 quad（y=0.008，depthTest 開、depthWrite 關）：
       四角 NW/NE/SE/SW 雷達座標，UV (0,0)/(1,0)/(1,1)/
       (0,1)，FLIP_Y=false。pending 圖在 payload seq
       對上時上傳換圖，雙紋理 crossfade 300ms。 */
    if (mapActive && glMapProg) {
      var nowMs = performance.now();
      if (mapTex.pendingCanvas &&
          mapTex.pendingSeq === p.mapSeq) {
        var uploadTex = function (canvas) {
          var tex = gl.createTexture();
          gl.bindTexture(gl.TEXTURE_2D, tex);
          gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
          gl.texParameteri(gl.TEXTURE_2D,
            gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
          gl.texParameteri(gl.TEXTURE_2D,
            gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
          gl.texParameteri(gl.TEXTURE_2D,
            gl.TEXTURE_MAG_FILTER, gl.LINEAR);
          gl.texParameteri(gl.TEXTURE_2D,
            gl.TEXTURE_MIN_FILTER, gl.LINEAR);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA,
            gl.RGBA, gl.UNSIGNED_BYTE, canvas);
          return tex;
        };
        if (mapTex.prev) gl.deleteTexture(mapTex.prev);
        mapTex.prev = mapTex.cur;
        mapTex.prevSeq = mapTex.curSeq;
        mapTex.cur = uploadTex(mapTex.pendingCanvas);
        mapTex.curSeq = mapTex.pendingSeq;
        mapTex.canvas = mapTex.pendingCanvas;
        mapTex.pendingCanvas = null;
        mapTex.fadeStart = nowMs;
      }
      if (mapTex.cur && mapTex.curSeq === mapDrawSeq) {
        var fade = !mapTex.prev ? 1 :
          Math.min(1, (nowMs - mapTex.fadeStart) / 300);
        var mc = mapDrawCorners;
        var mv = [];
        /* NW,NE,SE / NW,SE,SW 兩三角 */
        [[0,0,0],[1,1,0],[2,1,1],[0,0,0],[2,1,1],[3,0,1]]
          .forEach(function (vtx) {
            var pt = mc[vtx[0]];
            mv.push(pt[0], 0.008, -pt[1], vtx[1], vtx[2]);
          });
        gl.useProgram(glMapProg.prog);
        gl.uniformMatrix4fv(glMapProg.uMVP, false, mvp);
        gl.uniform1f(glMapProg.uFade, fade);
        gl.uniform1f(glMapProg.uAlpha,
          mapAlphaBase(p, !!ring));
        gl.uniform1f(glMapProg.uCorridorHalf, corridorHalf);
        if (glMapProg.uHasRing) {
          var bins = ringBins(ring);
          gl.uniform1i(glMapProg.uHasRing, bins ? 1 : 0);
          if (bins && glMapProg.uRingBins && glMapBinTex) {
            gl.activeTexture(gl.TEXTURE2);
            gl.bindTexture(gl.TEXTURE_2D, glMapBinTex);
            gl.texParameteri(gl.TEXTURE_2D,
              gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
            gl.texParameteri(gl.TEXTURE_2D,
              gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
            gl.texParameteri(gl.TEXTURE_2D,
              gl.TEXTURE_MAG_FILTER, gl.NEAREST);
            gl.texParameteri(gl.TEXTURE_2D,
              gl.TEXTURE_MIN_FILTER, gl.NEAREST);
            gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 80, 1,
              0, gl.RGBA, gl.UNSIGNED_BYTE,
              encodeRingBins(bins));
            gl.uniform1i(glMapProg.uRingBins, 2);
          }
        }
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, mapTex.prev || mapTex.cur);
        gl.uniform1i(glMapProg.uPrev, 0);
        gl.activeTexture(gl.TEXTURE1);
        gl.bindTexture(gl.TEXTURE_2D, mapTex.cur);
        gl.uniform1i(glMapProg.uCur, 1);
        gl.bindBuffer(gl.ARRAY_BUFFER, glMapBuf);
        gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(mv),
                      gl.DYNAMIC_DRAW);
        gl.enableVertexAttribArray(glMapProg.aPos);
        gl.vertexAttribPointer(glMapProg.aPos, 3, gl.FLOAT,
                               false, 20, 0);
        gl.enableVertexAttribArray(glMapProg.aUV);
        gl.vertexAttribPointer(glMapProg.aUV, 2, gl.FLOAT,
                               false, 20, 12);
        if (glProg.aNorm >= 0)
          gl.disableVertexAttribArray(glProg.aNorm);
        if (glProg.aCol >= 0)
          gl.disableVertexAttribArray(glProg.aCol);
        gl.depthMask(false);
        gl.drawArrays(gl.TRIANGLES, 0, 6);
        gl.depthMask(true);
        mapTex.shownSeq = mapDrawSeq;
        mapTex.shownCorners = mapDrawCorners;
        gl.disableVertexAttribArray(glMapProg.aUV);
        gl.activeTexture(gl.TEXTURE0);
        gl.useProgram(glProg.prog);
        gl.uniformMatrix4fv(glProg.uMVP, false, mvp);
        if (fade < 1 && last) {
          requestAnimationFrame(function () {
            if (last && performance.now() - lastBevDrawAt >= 33)
              try { drawBev(last); } catch (e) {}
          });
        }
      }
    }
    gl.depthMask(false);
    drawGeo(hatchG);
    drawGeo(g);
    gl.depthMask(true);
    drawGeo(solidG);
    /* 雲端點雲：半透明疊加，不寫深度（避免 splat 互相
       挖洞），深度測試保留讓本地障礙物正確遮擋。 */
    if (cloudPts && cloudPts.length && glPtProg) {
      if (glProg.aNorm >= 0)
        gl.disableVertexAttribArray(glProg.aNorm);
      gl.useProgram(glPtProg.prog);
      gl.uniformMatrix4fv(glPtProg.uMVP, false, mvp);
      gl.uniform1f(glPtProg.uScale, cv.height * anchorA * 0.96);
      if (glPtProg.uComp)
        gl.uniformMatrix4fv(glPtProg.uComp, false,
                            cloudCompMatrix(p));
      if (glPtProg.uFade)
        gl.uniform1f(glPtProg.uFade, cloudFrameAt
          ? 0.7 + 0.3 * Math.min(1,
              (performance.now() - cloudFrameAt) / 50)
          : 1);
      gl.bindBuffer(gl.ARRAY_BUFFER, glPtBuf);
      if (cloudPtCache.uploaded !== cloudKey) {
        if (!glPtBufAlloc) {
          gl.bufferData(gl.ARRAY_BUFFER, 9000 * 8 * 4,
                        gl.DYNAMIC_DRAW);
          glPtBufAlloc = true;
        }
        gl.bufferSubData(gl.ARRAY_BUFFER, 0, cloudPts);
        cloudPtCache.uploaded = cloudKey;
      }
      var pstride = 8 * 4;
      gl.enableVertexAttribArray(glPtProg.aPos);
      gl.vertexAttribPointer(glPtProg.aPos, 3, gl.FLOAT,
                             false, pstride, 0);
      gl.enableVertexAttribArray(glPtProg.aCol);
      gl.vertexAttribPointer(glPtProg.aCol, 4, gl.FLOAT,
                             false, pstride, 12);
      gl.enableVertexAttribArray(glPtProg.aSize);
      gl.vertexAttribPointer(glPtProg.aSize, 1, gl.FLOAT,
                             false, pstride, 28);
      gl.depthMask(false);
      gl.drawArrays(gl.POINTS, 0, cloudPts.length / 8);
      gl.depthMask(true);
      gl.disableVertexAttribArray(glPtProg.aSize);
      gl.useProgram(glProg.prog);
      gl.uniformMatrix4fv(glProg.uMVP, false, mvp);
    }
    drawGeo(lines);
    }
    /* 2D overlay：只放文字標籤（角度/距離/圖例），幾何全在 WebGL/Metal */
    var ctx = bctx;
    var os = fitCanvas(bev);
    ctx.setTransform(os.dpr, 0, 0, os.dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    ctx.textBaseline = "middle";
    /* 主畫面不畫傾角／覆蓋圖例除錯字；遙測只在設定頁。
       走廊契約字串保留：藍帶60cm */
    var aw = 0;
    if (p.isRunning && ring) {
      [1, 2, 3, 4, 5, 6, 7, 8].forEach(function (d) {
        if (d > coverM) return;
        [-1.15, 1.15].forEach(function (lx) {
          var pt = project(lx, 0, -d);
          if (!pt) return;
          ctx.font = "600 " + (d > 5 ? 11 : 13) +
            "px 'PingFang TC',sans-serif";
          ctx.textAlign = "center";
          ctx.fillStyle = "rgba(255,255,255,.72)";
          ctx.fillText(d + "m", pt[0], pt[1]);
          ctx.textAlign = "left";
        });
      });
    }
    labelPts.forEach(function (lp) {
      var o = lp.o, pt = project(lp.lat, lp.size, -lp.dist);
      if (!pt) return;
      ctx.textAlign = "center";
      if (o.dist == null) {
        ctx.fillStyle = mapActive ? "#F2F5F8" : "#333"; ctx.font = "700 13px sans-serif";
        ctx.fillText("距離未知", pt[0], pt[1] - 14);
      } else if (o.dist > rangeM) {
        ctx.fillStyle = mapActive ? "#F2F5F8" : "#333"; ctx.font = "700 11px sans-serif";
        ctx.fillText(">" + rangeM + "m ↑", pt[0], pt[1] - 14);
      }
      if (o.lat == null && o.dist != null) {
        ctx.fillStyle = mapActive ? "#F2F5F8" : "#333"; ctx.font = "700 11px sans-serif";
        ctx.fillText("左右未知", pt[0], pt[1] + 16);
      }
      if (o.depthUnknown) {
        ctx.fillStyle = mapActive ? "#F2F5F8" : "#111113"; ctx.font = "700 13px sans-serif";
        ctx.fillText("?", pt[0], pt[1] + 16);
      }
      ctx.textAlign = "left";
    });
    /* IMU 姿態狀態標註：corrected 實線；unstable/uncorrected/
       missing（或舊殼缺欄）虛線+第二行小字，不假裝已修正。 */
    function sideWallAttitude(p) {
      var st = p.sideWalls && p.sideWalls.attitudeStatus;
      if (st === "corrected") return { dashed: false, note: "" };
      if (st === "unstable") return { dashed: true, note: "姿態不穩" };
      if (st === "uncorrected") return { dashed: true, note: "未修正" };
      return { dashed: true, note: "姿態未確認" };
    }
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
        ctx.strokeStyle = mapActive ?
          "rgba(147,197,253,.95)" : "rgba(43,94,140,.95)";
        ctx.lineWidth = 2;
        ctx.setLineDash(att3.dashed ? [6, 5] : []);
        ctx.beginPath(); ctx.moveTo(aPt[0], aPt[1]);
        ctx.lineTo(bPt[0], bPt[1]); ctx.stroke();
        ctx.setLineDash([]);
        var midPt = project(latW, 0.03, -1.6);
        if (midPt) {
          ctx.font = "700 11.5px 'PingFang TC',sans-serif";
          ctx.textAlign = cfg[1] < 0 ? "right" : "left";
          ctx.fillStyle = mapActive ?
            "rgba(147,197,253,.98)" : "rgba(43,94,140,.98)";
          ctx.fillText(cfg[2] + " " + sd.distanceM.toFixed(1) + "m 參考",
                       midPt[0] + (cfg[1] < 0 ? -4 : 4), midPt[1]);
          if (att3.note) {
            ctx.font = "700 10px 'PingFang TC',sans-serif";
            ctx.fillText(att3.note,
                         midPt[0] + (cfg[1] < 0 ? -4 : 4), midPt[1] + 13);
          }
          ctx.textAlign = "left";
        }
      });
    }
    if (target && p.gateReady && p.isRunning) {
      var text = verifiedDistText(target);
      ctx.font = "700 14px 'PingFang TC','Microsoft JhengHei',sans-serif";
      while (ctx.measureText(text).width > w - 24 && text.length > 4)
        text = text.slice(0, -2) + "…";
      var pw = Math.min(ctx.measureText(text).width + 16, w - 8), ph = 24;
      var px = clamp((target._bevX || w/2) - pw / 2, 4, Math.max(4, w - pw - 4));
      var py = clamp((target._bevY || h/2) - ph - 12, 44,
        Math.max(44, h - ph - 4));
      ctx.fillStyle = obstacleDisplayColor(target, ds.green);
      ctx.beginPath();
      if (ctx.roundRect) ctx.roundRect(px, py, pw, ph, 9);
      else ctx.rect(px, py, pw, ph);
      ctx.fill();
      ctx.fillStyle = "#0a0e13"; ctx.textAlign = "center";
      ctx.fillText(text, px + pw / 2, py + ph / 2 + 0.5);
      ctx.textAlign = "left";
    }
    drawMapLabel(ctx, p, w, h, mapActive);
    return true;
  }
  function drawBev(p) {
    lastBevDrawAt = performance.now();
    if (p.metalRadar) {
      try { drawBev3D(p, true); } catch (e) { drawBev2D(p); }
      return;
    }
    try { if (drawBev3D(p)) return; } catch (e) { gl3dFailed = true; }
    drawBev2D(p);
  }

  function drawBev2D(p) {
    var s = fitCanvas(bev), ctx = bctx, w = s.w, h = s.h;
    ctx.setTransform(s.dpr, 0, 0, s.dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    var rangeM = bevRangeOf(p);
    var corridorHalf = corridorHalfOf(p);  // 總寬 60cm 藍帶
    var href = radarRefH(w, h);
    var egoX = w / 2, egoY = radarTopOffset(w, h) + href - 30;
    var scale = Math.min(w / 7.6, Math.max(0, href - 56) / (rangeM + 0.6));
    if (!(scale > 0) || !isFinite(scale)) scale = 0.01;
    var R = rangeM * scale;
    var ds = displayState(p);
    function toXY(lat, dist) {
      return [egoX + lat * scale, egoY - dist * scale];
    }
    /* 實際地面可見多邊形：原生優先、保守重建次之；
       算不出/閘門關/原生資料衝突 = 全暗不宣稱 */
    var nativeVis = nativeVisiblePolygon(p, rangeM);
    var vis = nativeVis && !nativeVis.invalid ? nativeVis :
      nativeVis ? null : groundVisiblePolygon(p, rangeM);
    var visPoly = null;
    if (vis && vis.ring) {
      visPoly = vis.ring.map(function (pt) { return toXY(pt[0], pt[1]); });
    } else if (vis) {
      visPoly = vis.left.map(function (pt) { return toXY(pt.lat, pt.dist); })
        .concat(vis.right.slice().reverse().map(function (pt) {
          return toXY(pt.lat, pt.dist);
        }));
    }
    ctx.fillStyle = "#1d1d1f"; ctx.fillRect(0, 0, w, h);
    /* 2D fallback 地圖：四角 NW/NE/SW affine 貼圖
       （bg -> 地圖 -> 未知 overlay -> 可見/走廊），
       無法畫時只顯示 map status，不假裝有地圖。 */
    var mapShowing2D = false;
    if (mapFieldsValid(p)) {
      if (mapTex.pendingCanvas &&
          mapTex.pendingSeq === p.mapSeq) {
        mapTex.canvas = mapTex.pendingCanvas;
        mapTex.curSeq = mapTex.pendingSeq;
        mapTex.pendingCanvas = null;
      }
      var corners2D = mapTex.curSeq === p.mapSeq ?
        p.mapCorners :
        (mapTex.shownCorners && mapTex.shownSeq > 0 &&
         mapTex.shownSeq < p.mapSeq &&
         mapTex.curSeq === mapTex.shownSeq ?
         mapTex.shownCorners : null);
      if (mapTex.canvas && corners2D) {
        var nw = toXY(corners2D[0][0], corners2D[0][1]);
        var ne = toXY(corners2D[1][0], corners2D[1][1]);
        var sw = toXY(corners2D[3][0], corners2D[3][1]);
        ctx.save();
        ctx.globalAlpha = mapAlphaBase(p, !!visPoly);
        ctx.transform((ne[0] - nw[0]) / 640,
                      (ne[1] - nw[1]) / 640,
                      (sw[0] - nw[0]) / 640,
                      (sw[1] - nw[1]) / 640, nw[0], nw[1]);
        ctx.drawImage(mapTex.canvas, 0, 0);
        ctx.restore();
        mapShowing2D = true;
        mapTex.shownSeq = mapTex.curSeq;
        mapTex.shownCorners = corners2D;
      }
    }
    ctx.fillStyle = "rgba(90,100,112,.42)";
    ctx.beginPath(); ctx.rect(0, 0, w, h);
    if (visPoly) {
      ctx.moveTo(visPoly[0][0], visPoly[0][1]);
      visPoly.slice(1).forEach(function (pt) { ctx.lineTo(pt[0], pt[1]); });
      ctx.closePath();
    }
    ctx.fill("evenodd");
    if (visPoly) {
      ctx.beginPath();
      ctx.moveTo(visPoly[0][0], visPoly[0][1]);
      visPoly.slice(1).forEach(function (pt) { ctx.lineTo(pt[0], pt[1]); });
      ctx.closePath();
      ctx.fillStyle = mapShowing2D ?
        "rgba(244,246,248,0)" : "rgba(255,255,255,.12)";
      ctx.fill();
      ctx.strokeStyle = "rgba(90,105,120,.85)"; ctx.lineWidth = 2;
      ctx.stroke();
      /* 近盲區形狀：ego 到可見區前緣之間的扇形（roll 時不對稱） */
      if (vis.nearD > 0.3) {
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
        ctx.fillStyle = "rgba(124,85,20,.95)";
        ctx.font = "700 11.5px 'PingFang TC',sans-serif";
        ctx.textAlign = "center"; ctx.textBaseline = "middle";
        ctx.fillText("近盲區約 " + p.blindZoneM.toFixed(1) + "m",
          egoX + 64, Math.min(egoY - 16, (nl[1] + nr[1]) / 2 + 12));
        ctx.textAlign = "left";
      }
    }
    /* 通道帶與距離圈只畫在可見區內，不暗示區外有覆蓋 */
    ctx.save();
    if (visPoly) {
      ctx.beginPath();
      ctx.moveTo(visPoly[0][0], visPoly[0][1]);
      visPoly.slice(1).forEach(function (pt) { ctx.lineTo(pt[0], pt[1]); });
      ctx.closePath(); ctx.clip();
    } else {
      ctx.beginPath(); ctx.rect(0, 0, 0, 0); ctx.clip();
    }
    ctx.fillStyle = "rgba(110,170,225,.30)";
    ctx.fillRect(egoX - corridorHalf * scale, egoY - R,
      corridorHalf * 2 * scale, R);
    ctx.strokeStyle = "rgba(70,110,150,.85)"; ctx.lineWidth=1.6; ctx.setLineDash([5, 5]);
    [-corridorHalf, corridorHalf].forEach(function (lat) {
      ctx.beginPath(); ctx.moveTo(egoX + lat * scale, egoY);
      ctx.lineTo(egoX + lat * scale, egoY - R); ctx.stroke();
    });
    ctx.setLineDash([]);
    [1, 2, 3, 4, 5, 6, 7, 8].forEach(function (d) {
      if (d > rangeM) return;
      ctx.strokeStyle = "rgba(255,255,255,.16)"; ctx.lineWidth = 1.4;
      ctx.beginPath(); ctx.arc(egoX, egoY, d * scale, Math.PI, 2 * Math.PI);
      ctx.stroke();
    });
    ctx.restore();
    [1, 2, 3].forEach(function (d) {
      if (d > rangeM) return;
      ctx.strokeStyle = "rgba(255,255,255,.16)"; ctx.lineWidth = 1.2;
      ctx.beginPath(); ctx.arc(egoX, egoY, d * scale, Math.PI, 2 * Math.PI);
      ctx.stroke();
      ctx.fillStyle = "rgba(255,255,255,.55)";
      ctx.font = "600 12px ui-rounded,'SF Pro Rounded','Hiragino Maru Gothic ProN','PingFang TC',sans-serif";
      ctx.fillText(d + "m", egoX + 8, egoY - d * scale);
    });
    if (p.isRunning) {
      ctx.fillStyle = "rgba(255,255,255,.72)";
      ctx.font = "12px 'PingFang TC',sans-serif";
      ctx.textAlign = "left"; ctx.textBaseline = "middle";
      if (visPoly) {
        var cover2 = 0;
        if (vis && vis.ring) vis.ring.forEach(function (pt) {
          if (pt[1] > cover2) cover2 = pt[1];
        });
        else if (vis && vis.left) vis.left.forEach(function (pt) {
          if (pt.dist > cover2) cover2 = pt.dist;
        });
        [1, 2, 3, 4, 5, 6, 7, 8].forEach(function (d) {
          if (d <= Math.min(rangeM, cover2))
            ctx.fillText(d + "m", egoX + 6, egoY - d * scale);
        });
      }
      /* 主畫面不畫覆蓋圖例除錯字。 */
    }
    if (!p.isRunning) { /* 暫停文案由 idle-msg 呈現，主雷達不疊除錯字 */ }
    /* 三軸薄盒 2D 投影（與 3D 同表 thinBoxDims）：
       寬/高 = 實測寬×封頂高（公尺×雷達比例），斜移
       只反映薄深 d；地面半透明帶 = 安全半寬。 */
    function drawThinBox2D(cx, cy, o, isTarget) {
      var dims = thinBoxDims(o);
      var wpx = clamp(dims.w * scale, 10, w - 16);
      var hpx = clamp(dims.h * scale, 10, h * 0.6);
      var dx = clamp(dims.d * scale * 0.5, 3, 18), dy = -dx;
      var x0 = cx - wpx / 2 - dx / 2, y0 = cy - hpx - dy / 2;
      var faces = o.level === "danger" ? ["#E8A49A", "#D97B6C", "#C2452D"] :
        o.level === "caution" ? ["#F2D492", "#E9B45C", "#B4791F"] :
        ds.green ? ["#9FE8B4", "#5FD68A", "#2E9E57"] : ["#C9CED4", "#AEB6BF", "#8A939E"];
      if (!p.gateReady) faces = ["#E4E7EA", "#D4D9DE", "#BFC6CD"];
      ctx.lineJoin = "round";
      /* 地面半透明不確定帶（安全半寬） */
      if (dims.safetyHalf != null && dims.safetyHalf > 0) {
        var bandW = clamp(dims.safetyHalf, 0, 3.4) * 2 * scale;
        ctx.fillStyle = o.widthTruncated ?
          "rgba(58,70,82,.14)" : "rgba(58,70,82,.28)";
        ctx.fillRect(cx - bandW / 2, cy - dims.d * scale,
                     bandW, Math.max(dims.d * scale, 4));
        if (o.widthTruncated) {
          ctx.strokeStyle = "rgba(58,70,82,.55)";
          ctx.lineWidth = 1; ctx.setLineDash([4, 3]);
          ctx.strokeRect(cx - bandW / 2, cy - dims.d * scale,
                         bandW, Math.max(dims.d * scale, 4));
          ctx.setLineDash([]);
        }
      }
      ctx.fillStyle="rgba(40,50,60,.22)"; ctx.beginPath();
      ctx.ellipse(cx,cy+4,wpx*0.55,6,0,0,2*Math.PI); ctx.fill();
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
      ctx.strokeStyle = isTarget && p.gateReady ? "#111113" : "rgba(55,65,75,.65)";
      ctx.lineWidth = isTarget ? 2.2 : 1.2;
      ctx.strokeRect(x0, y0, wpx, hpx);
    }
    function drawObstacle2D(cx, cy, o, isTarget) {
      if (o.superClass !== "person" || isNum(o.heightM)) {
        drawThinBox2D(cx, cy, o, isTarget); return;
      }
      /* 2D 備援路人圖示：頭 + 軀幹 + 雙腿，寬封頂
         0.6m、高 1.7m（thinBoxDims） */
      var dims = thinBoxDims(o);
      var col = !p.gateReady ? "#BFC6CD" : o.level === "danger" ? "#C2452D" :
        o.level === "caution" ? "#D99A2B" : ds.green ? "#2E9E57" : "#8A939E";
      var wpx = clamp(dims.w * scale, 12, 48);
      var hpx = clamp(dims.h * scale, 24, h * 0.6);
      if (dims.safetyHalf != null && dims.safetyHalf > 0) {
        var bandW = clamp(dims.safetyHalf, 0, 3.4) * 2 * scale;
        ctx.fillStyle = "rgba(58,70,82,.28)";
        ctx.fillRect(cx - bandW / 2, cy - dims.d * scale,
                     bandW, Math.max(dims.d * scale, 4));
      }
      ctx.fillStyle = "rgba(40,50,60,.22)";
      ctx.beginPath(); ctx.ellipse(cx, cy + 4, wpx * 0.6, 6, 0, 0, 2 * Math.PI); ctx.fill();
      ctx.fillStyle = col;
      ctx.fillRect(cx - wpx * 0.42, cy - hpx * 0.47, wpx * 0.3, hpx * 0.47);
      ctx.fillRect(cx + wpx * 0.12, cy - hpx * 0.47, wpx * 0.3, hpx * 0.47);
      ctx.fillRect(cx - wpx * 0.55, cy - hpx * 0.85, wpx * 1.1, hpx * 0.38);
      ctx.beginPath(); ctx.arc(cx, cy - hpx * 0.92, wpx * 0.34, 0, 2 * Math.PI); ctx.fill();
      if (isTarget && p.gateReady) {
        ctx.strokeStyle = "#111113"; ctx.lineWidth = 2;
        ctx.strokeRect(cx - wpx * 0.62, cy - hpx, wpx * 1.24, hpx);
      }
    }
    var obstacles = p.isRunning ? (p.obstacles || []) : [];
    var target = pickDisplayTarget(p);
    var liveIds = {};
    obstacles.slice().sort(function (a, b) { if ((a===target)!==(b===target)) return a===target?1:-1; return (b.dist == null ? 99 : b.dist) - (a.dist == null ? 99 : a.dist); }).forEach(function (o) {
      var sm = smoothObstacle(o);
      liveIds[o.id || (o.label + ":" + (o.dist || 0))] = true;
      var drawDist = sm.dist;
      var drawLat = sm.lat;
      var isTarget = o === target;
      var far = o.dist != null && o.dist > 4.5 && o.level === "clear";
      var col = !p.gateReady ? "#8fa3b5" :
        (far && !isTarget ? "#7d94a8" : obstacleDisplayColor(o, ds.green));
      var x, y;
      if (o.tooClose) {
        var brad = clamp(o.bearing || 0, -60, 60) * Math.PI / 180;
        x = egoX + Math.sin(brad) * scale * 0.9; y = egoY - Math.cos(brad) * scale * 0.9;
        ctx.fillStyle = p.gateReady ? "rgba(255,69,69,.45)" : "rgba(143,163,181,.35)";
        ctx.beginPath(); ctx.moveTo(egoX, egoY);
        ctx.arc(egoX, egoY, Math.max(20, scale * 1.1),
          -Math.PI / 2 + brad - 0.22, -Math.PI / 2 + brad + 0.22);
        ctx.closePath(); ctx.fill();
        drawObstacle2D(x, y, o, isTarget);
      } else if (o.dist == null) {
        var a2 = clamp((o.bearing || 0) * Math.PI / 180, -1.05, 1.05);
        x = egoX + Math.sin(a2) * (R - 14); y = egoY - Math.cos(a2) * (R - 14);
        drawObstacle2D(x, y, o, isTarget);
        ctx.fillStyle = mapActive ? "#F2F5F8" : "#333"; ctx.font = "700 15px sans-serif"; ctx.textAlign = "center";
        ctx.textBaseline = "middle"; ctx.fillText("距離未知", x, y + 28);
        ctx.textAlign = "left";
      } else if (o.dist > rangeM) {
        x = clamp(egoX + (o.lat == null ? Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180)*rangeM : o.lat) * scale, 44, w - 44); y = 64;
        drawObstacle2D(x, y, o, isTarget);
        ctx.fillStyle="#333"; ctx.font="700 11px sans-serif"; ctx.textAlign="center"; ctx.fillText(">" + rangeM + "m ↑", x, y - 34); ctx.textAlign="left";
      } else {
        var rawX = egoX + (drawLat == null ? Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180)*drawDist : drawLat) * scale;
        x = clamp(rawX, 44, w - 44); y = clamp(egoY - drawDist * scale, 44, h - 44);
        ctx.save();
        ctx.translate(x, y);
        ctx.scale(sm.scale || 1, sm.scale || 1);
        ctx.translate(-x, -y);
        drawObstacle2D(x, y, o, isTarget);
        ctx.restore();
        /* 目前地面可見區外的標記（深度/coasting 位置）加虛線圈，
           不讓人以為該處正被鏡頭看著 */
        if (visPoly && !pointInPolygon(x, y, visPoly)) {
          ctx.beginPath(); ctx.arc(x, y, Math.max(20, thinBoxDims(o).w*scale*0.75), 0, 2 * Math.PI);
          ctx.strokeStyle = "rgba(90,100,110,.8)"; ctx.lineWidth = 1.4;
          ctx.setLineDash([3, 3]); ctx.stroke(); ctx.setLineDash([]);
        }
      }
      if (o.lat == null && o.dist != null) { ctx.fillStyle="#333"; ctx.font="700 11px sans-serif"; ctx.textAlign="center"; ctx.fillText("左右未知", x, Math.min(h-8,y+34)); ctx.textAlign="left"; }
      if (o.depthUnknown) {
        ctx.fillStyle = mapActive ? "#F2F5F8" : "#111113";
        ctx.font = "700 13px sans-serif"; ctx.textAlign = "center";
        ctx.textBaseline = "middle"; ctx.fillText("?", x, y + 0.5);
        ctx.textAlign = "left";
      }
      o._bevX = x; o._bevY = y;
    });
    if (target && p.gateReady && p.isRunning) {
      var text = verifiedDistText(target);
      ctx.font = "700 14px 'PingFang TC','Microsoft JhengHei',sans-serif";
      while (ctx.measureText(text).width > w - 24 && text.length > 4)
        text = text.slice(0, -2) + "…";
      var pw = Math.min(ctx.measureText(text).width + 16, w - 8), ph = 24;
      var px = clamp((target._bevX || egoX) - pw / 2, 4, Math.max(4, w - pw - 4));
      var py = clamp((target._bevY || egoY - 60) - ph - 12, 32,
        Math.max(32, h - ph - 4));
      ctx.fillStyle = obstacleDisplayColor(target, ds.green);
      ctx.beginPath();
      if (ctx.roundRect) ctx.roundRect(px, py, pw, ph, 9); else ctx.rect(px, py, pw, ph);
      ctx.fill();
      ctx.fillStyle = "#0a0e13"; ctx.textAlign = "center";
      ctx.textBaseline = "middle"; ctx.fillText(text, px + pw / 2, py + ph / 2 + 0.5);
      ctx.textAlign = "left";
    }
    /* 左右側牆細線（2D 備援，同 3D overlay 語意） */
    if (p.isRunning && p.sideWalls) {
      [["left", -1, "左牆"], ["right", 1, "右牆"]].forEach(function (cfg) {
        var sd = p.sideWalls[cfg[0]];
        if (!sd || !sd.hasWall || !isNum(sd.distanceM)) return;
        var xw = egoX + cfg[1] * clamp(sd.distanceM, 0.1, 3.4) * scale;
        var att2 = sideWallAttitude(p);
        ctx.strokeStyle = mapActive ?
          "rgba(147,197,253,.95)" : "rgba(43,94,140,.95)"; ctx.lineWidth = 2;
        ctx.setLineDash(att2.dashed ? [6, 5] : []);
        ctx.beginPath(); ctx.moveTo(xw, egoY - 0.2 * scale);
        ctx.lineTo(xw, egoY - Math.min(rangeM, 3.2) * scale); ctx.stroke();
        ctx.setLineDash([]);
        ctx.font = "700 11.5px 'PingFang TC',sans-serif";
        ctx.textAlign = cfg[1] < 0 ? "right" : "left";
        ctx.fillStyle = mapActive ?
            "rgba(147,197,253,.98)" : "rgba(43,94,140,.98)";
        ctx.fillText(cfg[2] + " " + sd.distanceM.toFixed(1) + "m 參考",
                     xw + (cfg[1] < 0 ? -4 : 4), egoY - 1.6 * scale);
        if (att2.note) {
          ctx.font = "700 10px 'PingFang TC',sans-serif";
          ctx.fillText(att2.note,
                       xw + (cfg[1] < 0 ? -4 : 4), egoY - 1.6 * scale + 13);
        }
        ctx.textAlign = "left";
      });
    }
    if (mapShowing2D && isNum(p.mapAccuracyM) &&
        p.mapAccuracyM > 0) {
      ctx.beginPath();
      ctx.arc(egoX, egoY, p.mapAccuracyM * scale, 0,
              2 * Math.PI);
      ctx.strokeStyle = "rgba(180,121,31,.95)";
      ctx.lineWidth = 2; ctx.stroke();
    }
    drawMapLabel(ctx, p, w, h, mapShowing2D);
    /* 自己：平面原點標記（圓點，無行人圖示） */
    pruneRadarMotion(liveIds);
    var pulseR = 14 + (radarMotion.pulse % 1) * (p.isRunning ? 46 : 22);
    ctx.beginPath(); ctx.arc(egoX, egoY, pulseR, Math.PI, 2 * Math.PI);
    ctx.strokeStyle = p.isRunning ? "rgba(0,102,204,.35)" : "rgba(255,255,255,.18)";
    ctx.lineWidth = 1.6; ctx.stroke();
    if (target && target.level === "danger" && target.dist != null) {
      var dangerPulse = 10 + (radarMotion.pulse % 1) * 16;
      var tx = egoX + (target.lat || 0) * scale;
      var ty = egoY - target.dist * scale;
      ctx.beginPath(); ctx.arc(tx, ty, dangerPulse, 0, 2 * Math.PI);
      ctx.strokeStyle = "rgba(215,0,21,.55)"; ctx.lineWidth = 2; ctx.stroke();
    }
    ctx.beginPath(); ctx.arc(egoX, egoY, 9, 0, 2 * Math.PI);
    ctx.fillStyle = "#FFFFFF"; ctx.fill();
    ctx.beginPath(); ctx.arc(egoX, egoY, 6, 0, 2 * Math.PI);
    ctx.fillStyle = "#2B2F36"; ctx.fill();
    scheduleRadarMotion();
  }

  /* ---------- 巨字自適應縮字（移植 fitNearestText） ---------- */
  function fitNearestText() {
    var pill = $("nearestPill"); if (!pill) return;
    pill.querySelectorAll(".nearest-line1,.nearest-line2").forEach(function (el) {
      var sizes = el.classList.contains("nearest-line1") ?
        [34, 32, 30, 28, 26, 24, 22, 20, 19] : [31, 29, 27, 25, 23, 21, 19];
      var idx = 0;
      function apply() {
        sizes.forEach(function (z) { el.classList.remove("fit-" + z); });
        el.classList.add("fit-" + sizes[idx]);
      }
      apply();
      while (idx < sizes.length - 1 &&
             (el.scrollWidth > el.clientWidth + 1 ||
              (el.scrollHeight > el.clientHeight + 2 && el.clientHeight > 0))) {
        idx++; apply();
      }
    });
  }

  /* ---------- 設定控制項 ---------- */
  var settingEls = [
    ["heightNum", "phoneHeightM", "num"], ["heightSlider", "phoneHeightM", "num"],
    ["fovSlider", "longEdgeFovDeg", "num"], ["depthScaleNum", "depthScale", "num"],
    ["walkSlider", "walkSpeed", "num"], ["cloudFpsSlider", "cloudFpsTarget", "num"],
    ["soundToggle", "soundOn", "bool"], ["vibToggle", "vibrationOn", "bool"],
    ["depthToggle", "depthOn", "bool"], ["previewToggle", "previewOn", "bool"]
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
  function renderSettings(p) {
    settingEls.forEach(function (row) {
      var el = $(row[0]); if (!el || document.activeElement === el) return;
      var v = p.settings[row[1]];
      if (row[2] === "bool") { if (el.checked !== !!v) el.checked = !!v; }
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
    var cfEl = $("cloudFpsVal");
    if (cfEl) cfEl.textContent = Math.round(shown("cloudFpsSlider",
      isNum(p.settings.cloudFpsTarget) ? p.settings.cloudFpsTarget : 30)) + " fps";
    $("setHeightVal").textContent = heightShown.toFixed(2) + "公尺";
    $("setFovVal").textContent = Math.round(fovShown) + "°";
    $("setWalkVal").textContent = walkShown.toFixed(1);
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
  function reduceMotion() {
    return window.matchMedia &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  }
  var rollTimers = typeof WeakMap === "function" ? new WeakMap() : null;
  function rollLabel(el, next) {
    if (!el) return;
    var prev = el.getAttribute("data-roll");
    if (prev == null) prev = el.textContent || "";
    if (rollTimers && rollTimers.has(el)) {
      clearTimeout(rollTimers.get(el));
      rollTimers.delete(el);
    }
    if (prev === next) {
      el.classList.remove("rolling", "roll-clip");
      el.textContent = next;
      el.setAttribute("data-roll", next);
      return;
    }
    el.setAttribute("data-roll", next);
    if (reduceMotion()) { el.textContent = next; return; }
    el.classList.add("roll-clip");
    el.innerHTML = '<span class="roll-track"><span>' + esc(prev) +
      '</span><span>' + esc(next) + '</span></span>';
    requestAnimationFrame(function () { el.classList.add("rolling"); });
    var timer = setTimeout(function () {
      if (rollTimers) rollTimers.delete(el);
      if (el.getAttribute("data-roll") !== next) return;
      el.classList.remove("rolling", "roll-clip");
      el.textContent = next;
    }, 270);
    if (rollTimers) rollTimers.set(el, timer);
  }
  var radarMotion = { items: {}, raf: 0, pulse: 0 };
  function smoothObstacle(o) {
    var id = o.id || (o.label + ":" + (o.dist || 0));
    var now = performance.now();
    var cur = radarMotion.items[id];
    if (!cur) {
      cur = { dist: o.dist, lat: o.lat, widthM: o.widthM,
              born: now, seen: now, scale: reduceMotion() ? 1 : 0.65 };
      radarMotion.items[id] = cur;
    }
    var k = reduceMotion() ? 1 : 0.22;
    if (o.dist != null && cur.dist != null) cur.dist += (o.dist - cur.dist) * k;
    else cur.dist = o.dist;
    if (o.lat != null && cur.lat != null) cur.lat += (o.lat - cur.lat) * k;
    else cur.lat = o.lat;
    if (o.widthM != null && cur.widthM != null)
      cur.widthM += (o.widthM - cur.widthM) * k;
    else cur.widthM = o.widthM;
    cur.seen = now;
    var age = now - cur.born;
    if (!reduceMotion() && age < 260) {
      var t = age / 260;
      cur.scale = t < 0.7 ? 0.65 + (1.04 - 0.65) * (t / 0.7)
        : 1.04 - 0.04 * ((t - 0.7) / 0.3);
    } else cur.scale = 1;
    return cur;
  }
  function pruneRadarMotion(liveIds) {
    var now = performance.now();
    Object.keys(radarMotion.items).forEach(function (id) {
      if (liveIds[id]) return;
      var cur = radarMotion.items[id];
      if (!cur.dying) cur.dying = now;
      if (now - cur.dying > 200) delete radarMotion.items[id];
    });
  }
  function scheduleRadarMotion() {
    if (reduceMotion() || radarMotion.raf) return;
    radarMotion.raf = requestAnimationFrame(function () {
      radarMotion.raf = 0;
      radarMotion.pulse += 0.035;
      if (last && !staleShown) {
        try { drawBev(last); } catch (e) {}
      }
    });
  }
  function paintStartButton(running, pending) {
    var start = $("btnStart");
    /* P0 停止永遠可用：啟動未確認（pending）、stale、boot 未收到
       首幀時原生實際狀態未知，按鈕一律呈現停止且永不 disabled；
       停止冪等且原生永不節流，誤按只會停、不會啟動。 */
    var stopMode = !!running || staleShown || !!$("bootLoader");
    rollLabel(start, stopMode ? "■ 停止" : "▶ 啟動鏡頭");
    start.setAttribute("aria-label", stopMode ? "停止" : "啟動鏡頭");
    start.className = "btn toggle-main " + (stopMode ? "stop" : "primary") +
      (pending ? " pending" : "");
    start.disabled = false;
    start.setAttribute("aria-disabled", "false");
    start.setAttribute("aria-pressed", stopMode ? "true" : "false");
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
  /* v2.00 Howard：「靜音30秒」改停用聲音開關，取代 30 秒
     靜音。按鈕切換 soundOn 設定（持久化），防連按鎖定等
     原生快照 settings.soundOn 與意圖一致才解鎖。 */
  var pendingMute = null;   // { soundOn: bool, timer }
  function paintMuteButton(soundOn, pending) {
    var mute = $("btnMute");
    mute.textContent = pending ? "切換中…" :
      soundOn ? "停用聲音" : "啟用聲音";
    mute.setAttribute("aria-label", pending ?
      "聲音開關送出中，等待原生確認" :
      soundOn ? "停用警告聲音（只擋聲音，不擋震動，狀態會保存）" :
      "警告聲音已停用，點按啟用");
    mute.className = "btn side" + (soundOn ? "" : " muted") +
      (pending ? " pending" : "");
    mute.disabled = !!pending || staleShown;
    mute.setAttribute("aria-disabled", pending ? "true" : "false");
    mute.setAttribute("aria-pressed", soundOn ? "false" : "true");
  }
  function clearPendingMute() {
    if (!pendingMute) return;
    clearTimeout(pendingMute.timer);
    pendingMute = null;
  }
  $("btnMute").addEventListener("click", function () {
    if (pendingMute || staleShown) return;
    var target = !(last && last.settings && last.settings.soundOn);
    if (!target && last && last.settings &&
        !last.settings.vibrationOn) {
      intentNotice("震動已關閉，停用聲音會變成零警告通道，已維持聲音開啟；請先開啟震動。");
      return;
    }
    intentNotice("");
    pendingMute = { soundOn: target, timer: null };
    pendingMute.timer = setTimeout(function () {
      pendingMute = null;
      paintMuteButton(!!(last && last.settings &&
        last.settings.soundOn), false);
      intentNotice("聲音開關未獲原生確認，請再按一次；狀態以畫面為準。");
    }, 2600);
    paintMuteButton(target, true);
    queueSetting("soundOn", target, true);
  });
  var clearRetryTimer = null;
  function cancelClearRetry() {
    if (clearRetryTimer) { clearTimeout(clearRetryTimer); clearRetryTimer = null; }
  }
  $("btnClearSettings").addEventListener("click", function () {
    if (last && last.isRunning) {
      settingsNotice("偵測中不可清除設定，請先停止偵測。");
      return;
    }
    /* 先取消本地待送設定，否則清除後計時器會把舊值送回覆蓋 */
    if (settingsTimer) { clearTimeout(settingsTimer); settingsTimer = null; }
    pendingSettings = Object.create(null);
    pendingSettingsSince = 0;
    /* 原生 clearSettings 有 1 秒節流且靜默丟棄：1.15 秒後重送
       一次（冪等；期間使用者改任何設定即取消重送，見
       queueSetting；開始偵測也不重送）。文案不假裝已成功，
       實際值以原生回送快照為準。 */
    settingsNotice("已送出清除設定，實際值以原生回送為準。");
    send({ type: "clearSettings" });
    cancelClearRetry();
    clearRetryTimer = setTimeout(function () {
      clearRetryTimer = null;
      if (last && last.isRunning) return;
      settingsNotice("清除設定未確認，已重送一次，實際值以原生回送為準。");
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
  var sheetCloseTimer = null;
  function setSheet(open, fromNative) {
    if (!fromNative) sheetLocalChangeAt = Date.now();
    if (!open) flushSettings();   // 關閉前先送最終設定值，不遺失
    var wasOpen = sheetOpen;
    sheetOpen = open;
    if (sheetCloseTimer) { clearTimeout(sheetCloseTimer); sheetCloseTimer = null; }
    var sheetEl = $("settingsSheet");
    sheetEl.classList.remove("closing");
    if (open) {
      sheetEl.classList.add("open");
      $("sheetBackdrop").classList.add("show");
    } else if (wasOpen && !reduceMotion()) {
      sheetEl.classList.add("closing");
      sheetEl.classList.remove("open");
      $("sheetBackdrop").classList.remove("show");
      sheetCloseTimer = setTimeout(function () {
        sheetCloseTimer = null;
        if (!sheetOpen) sheetEl.classList.remove("closing");
      }, 400);
    } else {
      sheetEl.classList.remove("open", "closing");
      $("sheetBackdrop").classList.remove("show");
    }
    $("wrap").classList.toggle("sheet-open", open);
    $("btnSettings").setAttribute("aria-expanded", open ? "true" : "false");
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
    /* aria-modal 須有實際焦點行為：開啟聚焦完成鈕、關閉還焦設定鈕
       （原生同步關閉也還焦，焦點不可遺失在已隱藏的 sheet 內） */
    if (open && !wasOpen) {
      var closeBtn = $("btnCloseSettings");
      if (closeBtn) closeBtn.focus();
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
    if ("warnTargetId" in p && !(p.warnTargetId == null ||
        (isStr(p.warnTargetId) && p.warnTargetId &&
         p.warnTargetId.length <= 128))) return false;
    if ("nearestId" in p && !(p.nearestId == null ||
        (isStr(p.nearestId) && p.nearestId &&
         p.nearestId.length <= 128))) return false;
    if ("depthFresh" in p && !(p.depthFresh == null ||
        isBool(p.depthFresh))) return false;
    if ("depthAgeMs" in p && !(p.depthAgeMs == null ||
        (isNum(p.depthAgeMs) && Math.floor(p.depthAgeMs) === p.depthAgeMs &&
         p.depthAgeMs >= 0 && p.depthAgeMs <= 86400000))) return false;
    if ("depthFps" in p && !(p.depthFps == null ||
        (isNum(p.depthFps) && p.depthFps >= 0 &&
         p.depthFps <= 240))) return false;
    /* v1.67 深度常駐狀態：舊殼缺欄放行，帶了只收已知集合 */
    if ("depthLoadState" in p && !(p.depthLoadState == null ||
        ["loaded", "deferredCloud", "loading", "failed"]
          .indexOf(p.depthLoadState) >= 0)) return false;
    if (!isNum(p.tiltDeg) || p.tiltDeg < -180 || p.tiltDeg > 180 ||
        !isNum(p.rollDeg) || p.rollDeg < -180 || p.rollDeg > 180 ||
        !isNum(p.blindZoneM) || p.blindZoneM < 0 || p.blindZoneM > 99 ||
        !isNum(p.hfovDeg) || p.hfovDeg < 10 || p.hfovDeg > 180 ||
        !isNum(p.fps) || p.fps < 0 || p.fps > 240 ||
        !isNum(p.muteRemaining) || Math.floor(p.muteRemaining) !== p.muteRemaining ||
        p.muteRemaining < 0 || p.muteRemaining > 30) return false;
    /* BEV 參數與頂層欄位同源，漂移即整包無效（fail-closed） */
    var bevP = p.bev;
    if (!bevP || typeof bevP !== "object" || Array.isArray(bevP)) return false;
    if (!isNum(bevP.rangeM) || bevP.rangeM < 1 || bevP.rangeM > 20 ||
        !isNum(bevP.corridorHalfM) || bevP.corridorHalfM <= 0 ||
        bevP.corridorHalfM > 3 ||
        !isNum(bevP.hfovDeg) || Math.abs(bevP.hfovDeg - p.hfovDeg) > 0.2 ||
        !isNum(bevP.blindZoneM) ||
        Math.abs(bevP.blindZoneM - p.blindZoneM) > 0.02 ||
        bevP.gateReady !== p.gateReady) return false;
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
    if ("cloudFpsTarget" in s && (!isNum(s.cloudFpsTarget) ||
        s.cloudFpsTarget < 10 || s.cloudFpsTarget > 30)) return false;
    if (!isBool(s.soundOn) || !isBool(s.vibrationOn) || !isBool(s.depthOn) ||
        !isBool(s.previewOn)) return false;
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
      if (!isStr(o.label) || !o.label || o.label.length > 100 ||
          ["vehicle", "person", "static", "unknown"].indexOf(o.superClass) < 0 ||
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
      /* v2.38 isCloud：缺欄（舊殼）放行，present 須布林 */
      if ("isCloud" in o && o.isCloud != null && !isBool(o.isCloud))
        return false;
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
  function liveKeyText(t) {
    return String(t || "").replace(/[0-9]+(\.[0-9]+)?/g, "#")
      .replace(/等#項/g, "").replace(/\s+/g, " ");
  }
  function announceLive(p) {
    var alertEl = $("liveAlert"), statusEl = $("liveStatus");
    if (!alertEl || !statusEl) return;
    var eff = displayState(p).eff;
    var assertive = eff === "danger" || eff === "caution" ||
      eff === "notReady" || (p.isRunning && !p.gateReady);
    var now = Date.now();
    var levelChanged = eff !== lastLiveLevel;
    if (assertive) {
      var vibOff = p.nearestSub && p.nearestSub.indexOf("震動不可用") >= 0;
      var key = eff + "|" + liveKeyText(p.bannerText) + "|" +
        liveKeyText(p.nearestTitle) + "|" + (vibOff ? "vibOff" : "");
      var urgent = eff === "danger" || eff === "caution";
      /* danger/caution 再入永遠立即播，防抖只壓非急迫 assertive */
      if (key !== lastLiveAlertKey &&
          (urgent || (!recentlyAnnounced("A|" + key, now) &&
            (levelChanged || now - lastLiveAlertAt >= 20000)))) {
        lastLiveAlertKey = key;
        lastLiveAlertAt = now;
        markAnnounced("A|" + key, now);
        alertEl.textContent = p.bannerText +
          (p.nearestTitle && p.bannerText.indexOf(p.nearestTitle) < 0 ?
            "。" + p.nearestTitle +
            (p.nearestDistance ? "，" + p.nearestDistance : "") : "") +
          (vibOff ? "。震動不可用，請靠聲音與畫面" : "");
      }
      if (lastLiveStatusKey) { lastLiveStatusKey = ""; statusEl.textContent = ""; }
    } else {
      var skey = eff + "|" + liveKeyText(p.bannerText);
      if (skey !== lastLiveStatusKey &&
          !recentlyAnnounced("S|" + skey, now) &&
          (levelChanged || eff !== "degraded" ||
           now - lastLiveStatusAt >= 20000)) {
        lastLiveStatusKey = skey;
        lastLiveStatusAt = now;
        markAnnounced("S|" + skey, now);
        statusEl.textContent = p.bannerText;
      }
      if (lastLiveAlertKey) { lastLiveAlertKey = ""; alertEl.textContent = ""; }
    }
    lastLiveLevel = eff;
  }
  /* stale 是 assertive 警告：狀態中斷本身要播報，不只畫面變灰。 */
  function announceStale(msg) {
    try {
      var alertEl = $("liveAlert");
      if (alertEl && lastLiveAlertKey !== "stale") {
        lastLiveAlertKey = "stale";
        alertEl.textContent = msg;
      }
      lastLiveStatusKey = "";
      lastLiveLevel = "stale"; lastLiveAlertAt = Date.now();
      var statusEl = $("liveStatus");
      if (statusEl) statusEl.textContent = "";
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
      bctx.fillStyle = "#1d1d1f"; bctx.fillRect(0, 0, s.w, s.h);
      bctx.fillStyle = "rgba(204,204,204,.95)";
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
      bctx.fillStyle = "#1d1d1f";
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
      lastFpsChipHtml = ""; lastTiltHtml = null;
      lastCloudAgeText = "";
      var staleFps = $("fpsChip");
      if (staleFps) {
        var staleLine1 = $("fpsLine1"), staleRest = $("fpsRest");
        if (staleLine1 && staleRest) {
          staleLine1.textContent = "偵測 — · 深度 — fps";
          staleRest.textContent = "";
        } else if (staleFps.firstChild) {
          staleFps.firstChild.nodeValue = "偵測 — · 深度 — fps";
        }
        var staleAge = $("cloudAge");
        if (staleAge) staleAge.textContent = "";
        staleFps.setAttribute("aria-label", "模型實時幀率未知");
      }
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
      mute.textContent = "聲音未知";
      mute.className = "btn side";
      mute.disabled = true;
      mute.setAttribute("aria-pressed", "false");
      mute.setAttribute("aria-label", "聲音狀態未知，狀態更新中斷");
      var sheetStop = $("btnSheetStop");
      /* P0 凍結/未啟動/stale 停止永遠可用（原生實際狀態未知） */
      sheetStop.textContent = "停止";
      sheetStop.disabled = false;
      ["permCamera", "permGyro", "permAudio", "permVib", "permWake"]
        .forEach(function (id) { var el = $(id); if (el) el.textContent = "狀態未知"; });
      $("modelStatusText").textContent =
        "狀態更新中斷，模型與深度狀態未知，未知障礙層不可確認。影像不會上傳。";
      $("dotModel").className = "dot err";
      $("modelState").textContent = "狀態未知";
      $("dotCam").className = "dot err";
      $("camState").textContent = "狀態未知";
      $("fpsPill").classList.remove("fps-warn");
      $("fpsVal").textContent = "狀態未知";
      $("dotDepth").className = "dot err";
      $("depthState").textContent = "狀態未知";
      $("angleNum").textContent = "—";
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
    /* sheet verBox 顯示與頂部膠囊同一組真版號（原生
       蓋章 versionText）；缺欄保留原文字，不假版號。 */
    /* Metal 雷達：雷達區透明露出原生 Metal 層，並回報
       bevWrap rect 供 Metal viewport 對齊（變化才送）。 */
    var metalOn = p.metalRadar === true;
    document.documentElement.classList.toggle(
      "metal-radar", metalOn);
    document.body.classList.toggle("metal-radar", metalOn);
    if (metalOn) {
      var wrapRect = $("bevWrap").getBoundingClientRect();
      var rectKey = [wrapRect.x, wrapRect.y,
        wrapRect.width, wrapRect.height]
        .map(function (v) { return Math.round(v); }).join(",");
      /* 變化即送＋每秒重送：首送若在原生 Metal 層建立前
         被丟/節流，Metal rect 未到不畫（不退 bounds 亂對齊），
         靠週期重送自癒，不必等版面變化。 */
      var nowMs = performance.now();
      if (rectKey !== lastBevRectKey ||
          nowMs - lastBevRectSentAt >= 1000) {
        lastBevRectKey = rectKey;
        lastBevRectSentAt = nowMs;
        send({ type: "bevRect", rect: [wrapRect.x, wrapRect.y,
          wrapRect.width, wrapRect.height] });
      }
    } else {
      /* 關閉即清 key：重新啟用首幀立即重送 rect。 */
      lastBevRectKey = "";
      lastBevRectSentAt = 0;
    }
    if (typeof p.versionText === "string" && p.versionText) {
      var verEl = $("verBox");
      if (verEl && verEl.textContent !== p.versionText)
        verEl.textContent = p.versionText;
    }
    /* 狀態帶 + 設定開著時的全域橫幅（同源同文案）。
       cache key 含全部顏色輸入（等級/文案/閘門/啟動/障礙最高
       等級/有效等級）：只含 level+text 時 gateReady 翻轉而文案
       不變，綠色會殘留且與巨字卡不一致。 */
    var ds = displayState(p);
    var bannerKey = [p.level, ds.eff, ds.cls, p.bannerText,
      p.gateReady, p.isRunning, ds.omax, ds.green].join("|");
    if (bannerKey !== lastBannerKey) {
      lastBannerKey = bannerKey;
      $("banner").textContent = p.bannerText;
      $("banner").className = "banner inert-target show" +
        (ds.cls ? " " + ds.cls : "");
      $("globalBanner").textContent = p.bannerText;
      $("globalBanner").className = "global-banner show" +
        (ds.cls ? " " + ds.cls : "");
    }
    /* announceLive 移到 renderBody 尾：畫面完整畫好才播報 */

    /* BEV 邊框 / 預覽小窗狀態 */
    var wrapEl = $("bevWrap");
    wrapEl.classList.toggle("danger", p.gateReady && ds.eff === "danger");
    wrapEl.classList.toggle("caution", p.gateReady && ds.eff === "caution");
    wrapEl.classList.toggle("paused", p.isRunning && !p.gateReady);
    $("wrap").classList.toggle("preview-on", !!(p.isRunning && p.settings && p.settings.previewOn));
    $("idleMsg").classList.toggle("hidden", !!p.isRunning);

    /* P1 傾角覆蓋以原生裁決為準，不自行判定：payload 的 tiltValid 是
       瞬時 50–120°，但原生警告閘門帶 ±2° 遲滯（48–122° 才退出、回到
       50–120° 才恢復，另含側傾暫停）。舊寫法 !tiltValid 就蓋「警告暫停」，
       49°/91° 遲滯帶內會與原生橫幅（偵測中）自相矛盾。改看原生
       modeLabel「警告暫停」+ gateReady，文案直接用原生 nearestSub 原因；
       舊殼缺 modeLabel 時退回「閘門已關且瞬時角度無效」——閘門開著時
       絕不宣稱暫停。 */
    var ov = $("tiltOverlay");
    var tiltPaused = p.isRunning && !p.gateReady &&
      (p.modeLabel ? p.modeLabel === "警告暫停" : !p.tiltValid);
    ov.classList.remove("show");
    var tiltHtml = p.isRunning ?
      '<span class="tilt-num mono">' +
        (p.gyroReady ? Math.round(p.tiltDeg) + '°' : '—°') +
        '</span>' : "";
    if (tiltHtml !== lastTiltHtml) {
      lastTiltHtml = tiltHtml;
      ov.innerHTML = tiltHtml;
    }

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

    /* 模型實時 fps 膠囊（雷達左上，步速下方）：偵測 fps 為
       原生實測、深度 fps 為模型完成率實測（舊殼缺欄顯示 —）；
       display-only，不進綠燈/降級判定。 */
    var fpsChip = $("fpsChip");
    if (fpsChip) {
      var detTxt = p.isRunning && isNum(p.fps) ?
        Math.round(p.fps) : "—";
      var depTxt = p.isRunning && isNum(p.depthFps) ?
        Math.round(p.depthFps) : "—";
      /* v1.70 年齡拆獨立 span：主文字守衛，age 只寫一個
         文字節點，不每包全寫 textContent+aria-label。 */
      var jsP95 = null;
      if (jsRenderMsRing.length >= 10) {
        var sortedJs = jsRenderMsRing.slice().sort(
          function (a, b) { return a - b; });
        /* nearest-rank p95（與原生 PerfSignpost/ack 統一）：
           rank = ceil(95n/100)（1-based，整數運算）。 */
        var jsRank = Math.floor((95 * sortedJs.length + 99) / 100);
        jsP95 = sortedJs[Math.min(sortedJs.length - 1,
          Math.max(jsRank - 1, 0))];
      }
      /* 膠囊三行固定排版、不折行壓雷達：CSS max-width
         58vw + pre-line 時長行（perfLine/網路行）會軟
         折行增高、壓住雷達。JS 以 CSSOM 設 whiteSpace
         pre（只認 \n）+ maxWidth 放寬至螢幕寬，膠囊
         高度恆等於行數（<=3 行），寬度依內容左展。
         displayHz 實為 ok paint-ack 到達 Hz，標 ackHz
         不冒充上屏 fps；ackP95 標 p95 避免混淆。 */
      if (fpsChip.style.whiteSpace !== "pre") {
        fpsChip.style.whiteSpace = "pre";
        fpsChip.style.maxWidth = "calc(100vw - 16px)";
      }
      var cloudOn = p.cloudStatus &&
        p.cloudStatus !== "雲端關閉";
      var line1 = "偵" + detTxt + " 深" + depTxt +
        (cloudOn
          ? " 雲" + (isNum(p.cloudFps) ?
              Math.round(p.cloudFps) : "—") +
            (p.cloudCodec ? p.cloudCodec : "")
          : "") +
        (isNum(p.displayHz)
          ? " ackHz" + Math.round(p.displayHz) : "");
      var line2Parts = [];
      if (cloudOn && isNum(p.cloudUpMbps) &&
          isNum(p.cloudDownMbps))
        line2Parts.push("↑" + p.cloudUpMbps.toFixed(1) +
          " ↓" + p.cloudDownMbps.toFixed(1) + "M");
      if (isNum(p.cpuPct))
        line2Parts.push("CPU" + Math.round(p.cpuPct) + "%");
      if (p.vioStatus) line2Parts.push("VIO " + p.vioStatus);
      if (isNum(p.ackP95Ms))
        line2Parts.push("p95 " + Math.round(p.ackP95Ms));
      if (jsP95 != null)
        line2Parts.push("JS" + Math.round(jsP95));
      /* cloudAge span 固定在第一行尾（fpsLine1 之後、
         fpsRest 之前）：舊結構 span 在整段多行文字之後，
         age 落在 perfLine 尾端加長最長行、溢出膠囊。
         perfLine 的 NBSP 換普通空格＋fpsRest pre-wrap
         （style.css）：平常不折行，超寬才折、不溢出螢幕。 */
      var restLines = [];
      if (line2Parts.length) restLines.push(line2Parts.join(" "));
      if (p.perfLine)
        restLines.push(String(p.perfLine).replace(/\u00a0/g, " "));
      var fpsHtml = line1 + "\n" + restLines.join("\n");
      var ageEl = $("cloudAge");
      if (fpsHtml !== lastFpsChipHtml) {
        lastFpsChipHtml = fpsHtml;
        var line1El = $("fpsLine1"), restEl = $("fpsRest");
        if (line1El && restEl) {
          line1El.textContent = line1;
          restEl.textContent = restLines.length
            ? "\n" + restLines.join("\n") : "";
        } else if (ageEl && fpsChip.firstChild) {
          fpsChip.firstChild.nodeValue =
            [line1].concat(restLines).join("\n");
        } else {
          fpsChip.textContent =
            [line1].concat(restLines).join("\n");
        }
        fpsChip.setAttribute("aria-label",
          "偵測 " + detTxt + " fps，深度 " + depTxt + " fps");
      }
      /* cloudAge guard 恢復：age 量化 100ms 後只寫獨立
         span，量化文字不變不碰 DOM；age 不再進 fpsHtml，
         主文字/aria 不被每包 age 變化觸發重寫。停滯時
         age 每 100ms 進一格，仍看得出雲端停滯。 */
      var ageText = cloudOn && isNum(p.cloudAgeMs)
        ? " (" + Math.round(p.cloudAgeMs / 100) * 100 + "ms)"
        : "";
      if (ageText !== lastCloudAgeText) {
        lastCloudAgeText = ageText;
        if (ageEl) ageEl.textContent = ageText;
      }
    }

    drawBev(p);

    /* 巨字卡（原生已組好文案，顯示層只排版） */
    var html = '<span class="nearest-arrow" aria-hidden="true">' + esc(p.nearestArrow) + '</span>' +
      '<span class="nearest-text"><b class="nearest-line1">' + esc(p.nearestTitle) + '</b>' +
      (p.nearestDistance ? '<b class="nearest-line2">' + esc(p.nearestDistance) + '</b>' : '') +
      '<div class="nearest-sub">' + esc(p.nearestSub) + '</div></span>';
    if (html !== lastNearestHtml) {
      var prevTitle = lastNearestTitle;
      var prevDist = lastNearestDistance;
      var prevSub = lastNearestSub;
      lastNearestHtml = html;
      lastNearestTitle = p.nearestTitle || "";
      lastNearestDistance = p.nearestDistance || "";
      lastNearestSub = p.nearestSub || "";
      $("nearestPill").innerHTML = html;
      var arrow = $("nearestPill").querySelector(".nearest-arrow");
      if (arrow && !reduceMotion()) {
        var deg = ({ "←": -28, "↖": -18, "↑": 0, "↗": 18, "→": 28 })[p.nearestArrow] || 0;
        arrow.style.transform = "rotate(" + deg + "deg)";
      }
      if (prevTitle != null) {
        var line1 = $("nearestPill").querySelector(".nearest-line1");
        var line2 = $("nearestPill").querySelector(".nearest-line2");
        var sub = $("nearestPill").querySelector(".nearest-sub");
        if (line1) line1.setAttribute("data-roll", prevTitle);
        if (line2) line2.setAttribute("data-roll", prevDist || "");
        if (sub) sub.setAttribute("data-roll", prevSub || "");
        rollLabel(line1, lastNearestTitle);
        if (lastNearestDistance) rollLabel(line2, lastNearestDistance);
        rollLabel(sub, lastNearestSub);
      }
      fitNearestText();
    }
    /* 巨字卡與 banner 同源 displayState：banner 非綠時卡片永不 ok */
    $("nearestCard").className = "nearest-card inert-target level-" + ds.card;

    /* 三按鈕：主按鈕在意圖待確認期間以送出意圖顯示，不被在途的舊快照
       （isRunning 尚未反映剛送出的 start/stop）蓋回去。 */
    paintStartButton(pendingRun ? pendingRun.running : p.isRunning, !!pendingRun);
    /* 靜音鈕同理：意圖待確認期間以送出意圖顯示，不被在途舊快照蓋回 */
    paintMuteButton(pendingMute ? pendingMute.soundOn :
      p.settings.soundOn, !!pendingMute);

    /* v1.70 sheet 關閉時跳過整塊設定頁 DOM（約 45 個操作），
       開 sheet 時原生 force 快照補畫第一幀。 */
    if (sheetOpen) {
    var sheetStop = $("btnSheetStop");
    /* P0 停止永遠可用：未啟動/啟動未確認亦可送 stop（冪等） */
    sheetStop.textContent = "停止";
    sheetStop.disabled = false;
    /* 設定頁狀態（唯讀顯示，原生真相） */
    $("permCamera").textContent = p.cameraReady ? "已開啟" : (p.isRunning ? "未就緒（授權/中斷）" : "尚未開啟");
    $("permGyro").textContent = p.gyroReady ? "已就緒" : (p.isRunning ? "無資料/未就緒" : "尚未啟動");
    $("permAudio").textContent = !p.settings.soundOn ? "已關閉" :
      p.muted ? "靜音中（剩 " + Math.max(1, p.muteRemaining) + " 秒，只擋聲音）" :
      (p.soundReady ? "已就緒" : (p.isRunning ? "未就緒（音量/中斷）" : "尚未啟動"));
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
    /* 深度誠實狀態：關閉/未載入/新鮮/未更新/新鮮度未知分開。
       depthFresh/depthAgeMs 為原生真值時顯示圖齡並獨立複驗
       （fresh 但圖齡 >1.2 秒算未更新）；null/缺欄（引擎未暴露）
       維持「已載入不等於新鮮」降級文案。校準旗標獨立列示，
       未校準明示距離僅供參考/可能偏差（與永不綠同一真相）。 */
    var depthLiveMs = depthAgeLiveMs(p);
    var depthAgeText = depthLiveMs != null && isFinite(depthLiveMs) ?
      "（圖齡約 " + (depthLiveMs / 1000).toFixed(1) + " 秒）" : "";
    var depthText = !p.settings.depthOn ?
        "深度輔助已關閉，未知障礙層停用" :
      !p.depthReady ?
        (p.depthLoadState === "deferredCloud" ?
          "本地深度未載入（雲端模式，斷線自動載入）" :
         p.depthLoadState === "loading" ?
          "本地深度載入中，未知障礙層未確認" :
          "深度未載入，未知障礙層停用") :
      depthFreshEffective(p) ?
        "深度資料新鮮" + depthAgeText :
      p.depthFresh === false || isNum(p.depthAgeMs) ?
        "深度資料未更新" + depthAgeText + "，未知障礙層未確認" :
        "深度模型已載入（資料新鮮度以橫幅降級原因為準）";
    var calibText =
      "地面幾何" + (p.geometryCalibrated === true ? "已校準" :
        p.geometryCalibrated === false ? "未捲尺校準，距離僅供參考" :
        "校準狀態未回報") +
      " · 深度尺度" + (p.depthScaleCalibrated === true ? "已校準" :
        p.depthScaleCalibrated === false ?
          "未捲尺校準，深度距離可能偏差" : "校準狀態未回報");
    $("modelStatusText").textContent =
      (p.detectorReady ? "YOLO26n 已載入" :
        "YOLO26n 載入失敗，未就緒（App 內沒有重試按鈕；下載新版模型成功會自動重載，否則重新開啟 App 才會重新載入）") +
      " · " + depthText + " · " + calibText + "。影像不會上傳。";
    $("dotModel").className = "dot " + (p.detectorReady ? "on" : "err");
    $("modelState").textContent = p.detectorReady ? "已載入" : "未載入";
    $("dotCam").className = "dot " + (p.cameraReady ? "on" : "warn");
    $("camState").textContent = p.cameraReady ? "開啟" : "未開啟";
    /* FPS pill 手機也顯示（文案說在設定狀態列）；未啟動誠實標示 */
    $("fpsPill").classList.toggle("fps-warn", p.isRunning && p.fps < 3);
    $("fpsVal").textContent = p.isRunning ?
      "偵測 " + Math.round(p.fps) + " · 深度 " +
      (isNum(p.depthFps) ? Math.round(p.depthFps) : "—") + " FPS" +
      (p.fps < 3 ? "（過慢，降級）" : "") : "未啟動";
    /* 深度 dot 綠只給「開啟＋已載入＋資料新鮮（獨立複驗）」；
       已載入但未更新/新鮮度未知一律 warn，不假裝未知層在看。 */
    $("dotDepth").className = "dot " +
      (p.settings.depthOn && p.depthReady && depthFreshEffective(p) ?
       "on" : "warn");
    $("depthState").textContent = !p.settings.depthOn ? "已關閉" :
      !p.depthReady ?
        (p.depthLoadState === "deferredCloud" ? "雲端模式未載入" :
         p.depthLoadState === "loading" ? "載入中" : "未載入") :
      depthFreshEffective(p) ? "資料新鮮" :
      (p.depthFresh === false || isNum(p.depthAgeMs)) ? "未更新" :
      "已載入";
    $("angleNum").textContent = p.isRunning ? Math.round(p.tiltDeg) + "°" : "—";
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
    $("scaleMin").textContent = "50°"; $("scaleMax").textContent = "120°";
    /* 針位置是連續值，用 CSS 變數（CSSOM，非 style 屬性，
       CSP style-src 不擋）；顯隱用 class。 */
    $("needle").classList.toggle("needle-off", !p.isRunning);
    $("needle").style.setProperty("--needle-left",
      (clamp(p.tiltDeg, 0, 130) / 130 * 100) + "%");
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
    renderSettings(p);
    } /* sheetOpen */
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
    /* v1.89 Howard：正常路徑也允許三條平行鏈（上限
       PAINT_ACK_MAX_CHAINS=3）。舊單鏈 guard 使雙 rAF
       串行：一輪約 66ms、上屏量化卡在約 15Hz，雲端
       32fps 也只 ack 15 次/秒。三鏈各自雙 rAF 才 ack、
       seq 去重（同 seq 只送一次、原生亦要求 seq 遞增），
       displayHz 不灌水；rAF 真凍結時三鏈全停、ack 照常
       停擺，原生凍結判死不變。force 參數保留相容呼叫點。 */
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
    if (item) processRender(item.p, item.receivedMono,
      item.receivedWall, item.validated);
  }
  function schedulePendingRender() {
    if (pendingRenderRaf == null)
      pendingRenderRaf = requestAnimationFrame(drainPendingRender);
    if (!pendingRenderTimer)
      pendingRenderTimer = setTimeout(drainPendingRender, 33);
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
  function processRender(p, receivedMono, receivedWall, validated) {
    /* seq 廉價防禦：stale 新包處理後 pending 舊包不得復活 */
    if (p.seq <= lastSeq) return;
    /* v1.70 入口已驗證的包不重驗（validate 每包兩次是
       30Hz 下的無效成本）；seq 順序入口已把關。 */
    if (!validated && !validatePayload(p)) {
      failRender(p, false, "invalid"); return;
    }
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
      var jsT0 = performance.now();
      renderBody(p);
      jsRenderMsRing.push(performance.now() - jsT0);
      if (jsRenderMsRing.length > 300)
        jsRenderMsRing.splice(0, jsRenderMsRing.length - 300);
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
    if (pendingMute && p.settings.soundOn === pendingMute.soundOn) {
      clearPendingMute();
      paintMuteButton(p.settings.soundOn, false);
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
      paintMuteButton(pendingMute ? pendingMute.soundOn :
        p.settings.soundOn, !!pendingMute);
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
      paintMuteButton(pendingMute ? pendingMute.soundOn :
        p.settings.soundOn, !!pendingMute);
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
      cancelPendingRender();
      processRender(p, receivedMono, receivedWall, true);
      return;
    }
    /* latest-only：pending 只留最新包，舊 pending 直接取代
       不畫。收到時刻隨包保留，年齡/深度圖齡不因等待重置。 */
    pendingRender = { p: p, receivedMono: receivedMono,
                      receivedWall: receivedWall, validated: true };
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
    render: render,
    setMapImage: setMapImage
  };
  window.addEventListener("resize", function () {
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
