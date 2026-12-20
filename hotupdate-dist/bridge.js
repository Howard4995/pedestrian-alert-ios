"use strict";
/* 顯示層 bridge（原生核心 + 網頁介面層）
   原生 Swift 負責：相機 / CoreML 雙模型 / 陀螺儀 / 警告決策 / 聲音 / 震動。
   本檔只負責：把原生推送的 WarningState 畫出來（狀態帶 / BEV / 巨字 /
   預覽小窗 / 設定），並把按鈕與設定事件回傳原生。
   本檔不含任何警告邏輯、不載模型、不連網路；熱更新只能換顯示層檔案，
   碰不到 safetyGate（見 HotUpdate.swift 邊界）。
   協定：
     JS -> 原生：window.webkit.messageHandlers.native.postMessage({type, ...})
       type: ready {gen} | ack {seq, gen, render} | start | stop | toggleMute |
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
  var lastSpeedChipHtml = "";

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
      if (Math.abs(area2) > 1e-9) out.push(pts);
    }
    return out;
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
  function roadStatusLabel(ra) {
    var text = (ra && typeof ra.statusText === "string") ?
      ra.statusText : "";
    var nearest = (ra && isNum(ra.nearestRoadM) &&
        ra.nearestRoadM >= 0 && ra.nearestRoadM <= 10) ?
      ra.nearestRoadM : null;
    /* nearest<1.5 已由原生文案區分（已在車道上/路緣
       貼腳/可能在腳邊），不補「前方入路約 1 公尺」把
       狀態重新混同或與腳邊文案矛盾；無法定距同理
       不補精確距離。 */
    /* nearest 是中心線入路距離：補句說「前方入路」，
       不說「最近邊」；文案已含入路/最近邊（舊殼）/
       側邊弱提示時不重複補距離，側邊不假報距離。 */
    if (nearest != null && nearest >= 1.5 &&
        ra.onRoad !== true && text.indexOf("入路") < 0 &&
        text.indexOf("最近邊") < 0 &&
        text.indexOf("側") < 0 &&
        text.indexOf("腳邊") < 0 &&
        text.indexOf("無法定距") < 0 &&
        text.indexOf("已在車道") < 0) {
      var nearText = "前方入路約 " + Math.round(nearest) + " 公尺";
      text = text ? text + " · " + nearText :
        nearText + "，請留意";
    }
    /* waiting 原因分流（DTO waitingReason/retryInS）：
       原生文案已含原因與秒數，不重複；文案缺失/舊殼
       只帶原因時依原因合成，不沉默也不假裝查詢中。 */
    if (ra.status === "waiting" && ra.waitingReason) {
      if (!text) {
        text = { locating: "前方車路：定位中…",
                 querying: "前方車路：地圖查詢中，維持 6 公尺",
                 backoff: "前方車路：地圖查詢退避中，維持 6 公尺",
                 poorAccuracy:
                   "前方車路：定位精度不足，暫不查詢，維持 6 公尺",
                 loadShed:
                   "前方車路：裝置降載，道路層已暫停，維持 6 公尺"
               }[ra.waitingReason] || "";
      }
      if (isNum(ra.retryInS) && ra.retryInS > 0 &&
          text.indexOf("秒後") < 0) {
        text += " · 約 " + Math.round(ra.retryInS) + " 秒後重試";
      }
    }
    return text;
  }
  /* 降級判定：status 非 ok，或文案帶前置降級標籤
     （precise 但在精度遲滯帶內/不確定度大時 status
     仍 ok/onRoad，靠標籤判降級色，不白底假精確）。 */
  function roadStatusHasDegradedTag(text) {
    var t = typeof text === "string" ? text : "";
    return t.indexOf("誤差") >= 0 || t.indexOf("磁北") >= 0 ||
      t.indexOf("無法定距") >= 0;
  }
  function roadStatusDegraded(ra, text) {
    if (!ra) return false;
    if (ra.status !== "ok") return true;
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
  /* 膠囊矩形先算後畫：偵測上限標籤與目標 pill 都要避讓它，
     2D/3D 共用同一矩形與同一圖層序（膠囊次頂、pill 最頂，
     見 drawBev3D/drawBev2D 尾段），不再一邊 pill 蓋膠囊、
     一邊膠囊蓋 pill。 */
  function roadCapsuleRect(ctx, w, ra) {
    var text = roadStatusLabel(ra);
    if (!text) return null;
    ctx.font = "700 12px 'PingFang TC',sans-serif";
    while (ctx.measureText(text).width > w - 32 && text.length > 4)
      text = text.slice(0, -2) + "…";
    var rw = Math.min(ctx.measureText(text).width + 16, w - 16);
    return { x: 8, y: ROAD_CAPSULE_Y, w: rw, h: 22, text: text,
             degraded: roadStatusDegraded(ra, text) };
  }
  function drawRoadStatusCapsule(ctx, w, ra, rect) {
    var r = rect || roadCapsuleRect(ctx, w, ra);
    if (!r) return null;
    ctx.font = "700 12px 'PingFang TC',sans-serif";
    ctx.textAlign = "left";
    ctx.fillStyle = r.degraded ? "rgba(255,243,214,.92)" :
      "rgba(255,255,255,.88)";
    ctx.fillRect(r.x, r.y, r.w, r.h);
    ctx.fillStyle = r.degraded ? "#6B4A08" : "#333A44";
    ctx.fillText(r.text, r.x + 8, r.y + 11.5);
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
     depthScale 輸入停用。只有 YOLO26n-depth 是 metric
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
    if (name === "YOLO26n-depth") return "metric";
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
      isNum(p.tiltDeg) && p.tiltDeg >= 50 && p.tiltDeg <= 90 && p.tiltValid === true && isNum(p.rollDeg) && Math.abs(p.rollDeg) <= 25 && !!nativeVisiblePolygon(p,(p.bev&&isNum(p.bev.rangeM))?p.bev.rangeM:BEV_RANGE) && !nativeVisiblePolygon(p,(p.bev&&isNum(p.bev.rangeM))?p.bev.rangeM:BEV_RANGE).invalid &&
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
       （tilt 50–90/roll ±25/h 0.8–1.4/長邊 40–85）：合法列寬
       ≤2·coef·斜距的 0.94 倍、|lat| ≤coef·斜距的 1.24 倍，
       此處各留約 15% 餘裕；舊 schema 的 lat ±20m/dist 20m
       宣稱在此被擋（雷達 rangeM 外、視野外皆不宣稱）。 */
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
          dist < 0.19 || dist > rangeM + 0.01 ||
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
    /* 封頂截斷：原生多邊形可延伸到 rangeM=10（車路顯示
       範圍），但可見地面宣稱只到 DETECT_CAP_M。逐列保留
       ≤封頂列，跨封頂處線性插值左右緣在封頂距離的值，
       不整區 invalid（保留 6m 內真覆蓋），也不把亮區
       畫進 6-10m 未偵測區。封頂內不足 2 列＝無可宣稱
       覆蓋，invalid。 */
    var capM = Math.min(rangeM, DETECT_CAP_M);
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
    return { ring: cappedRing, nearD: nearD,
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
    /* 地面：淺色底大平面（未覆蓋區） */
    g.groundQuad([-14,0,3],[14,0,3],[14,0,-rangeM-14],[-14,0,-rangeM-14],
           rgba("#D6DADE", 1));
    /* 可見地面多邊形（原生幾何）亮區：原生環在
       nativeVisiblePolygon 內截斷至 6m，重建直接以
       detectM 封頂 */
    var nativeVis = nativeVisiblePolygon(p, rangeM);
    var vis = nativeVis && !nativeVis.invalid ? nativeVis :
      nativeVis ? null : groundVisiblePolygon(p, detectM);
    var ring = null;
    if (vis && vis.ring) ring = vis.ring;
    else if (vis) ring = vis.left.map(function (pt) { return [pt.lat, pt.dist]; })
      .concat(vis.right.slice().reverse().map(function (pt) {
        return [pt.lat, pt.dist]; }));
    if (ring && ring.length >= 3) {
      /* groundTri 修 fan 繞向：法線朝上亮區才真的亮 */
      var c0 = [ring[0][0], 0.012, -ring[0][1]];
      for (var i = 1; i + 1 < ring.length; i++)
        g.groundTri(c0, [ring[i][0],0.012,-ring[i][1]],
              [ring[i+1][0],0.012,-ring[i+1][1]], rgba("#F4F6F8", 1));
    }
    var bluePoly = [];
    /* 半透明地面疊層依堆疊序發射（y 由低到高）：路面 0.018 →
       近盲區 0.02 → 藍帶 0.025 → 不確定帶 0.035（障礙迴圈）。
       渲染時 groundFx 關深度寫入、保留深度測試：疊層彼此
       依序混色（路面透藍帶可見），仍被不透明障礙盒遮擋。 */
    /* 車行路面多邊形（障礙層之下）：瀝青色半透明，
       6m 外淡化；朝向轉動由原生逐幀重投影座標即時跟隨。 */
    var road = roadAheadOf(p);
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
      /* 通道帶（藍色走廊）：走廊矩形與可見地面環求交後才畫，
         封頂 detectM；近盲區與左右未覆蓋區不畫藍，不暗示
         區外有覆蓋（同 2D clip 語意）。交集非凸，耳切三角化。
         bluePoly 同時供圖例判斷藍帶是否實際存在。 */
      bluePoly = clipPolygonToRect(ring, -corridorHalf,
        corridorHalf, 0, detectM);
      triangulatePolygon(bluePoly).forEach(function (tri) {
        groundFx.groundTri(
          [tri[0][0],0.025,-tri[0][1]],
          [tri[1][0],0.025,-tri[1][1]],
          [tri[2][0],0.025,-tri[2][1]],
          rgba("#9CC4E8", 0.55));
      });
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
        var inside = pointInPolygon(lat, fwd - 0.01, ring);  // 6m 弧頂在環邊界，內縮 1cm 判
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
        lat = clamp(o.lat == null ? 0 : o.lat, -3.4, 3.4);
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
        lat = clamp(lat, -3.4, 3.4);
      }
      var hex = !p.gateReady ? "#BFC6CD" :
        o.level === "danger" ? "#C2452D" :
        o.level === "caution" ? "#D99A2B" :
        ds.green ? "#2E9E57" : "#8A939E";
      /* 近面錨定：盒中心前移 d/2，近面落在 dist 平面
         （dist 是近面距離，不是盒中心）。封頂邊緣標記
         （dist 未知或 >detectM）另把盒遠面與地面帶遠緣
         收在 detectM 內，不讓盒深伸進未偵測區；≤detectM
         的真障礙維持近面錨定不移位。 */
      var edgeMarker = !o.tooClose &&
        (o.dist == null || o.dist > detectM);
      var centerDist = edgeMarker ?
        Math.min(dist + dims.d / 2, detectM - dims.d / 2) :
        dist + dims.d / 2;
      var bandFar = edgeMarker ?
        Math.min(dist + dims.d, detectM) : dist + dims.d;
      /* 地面半透明不確定帶：半寬 safetyHalf（安全
         半寬），無安全資訊退盒寬一半；widthTruncated
         時透明度更低（真寬超出帶外未知）。 */
      var bandHalf = dims.safetyHalf != null ?
        dims.safetyHalf : dims.w / 2;
      groundFx.groundQuad([lat-bandHalf,0.035,-dist],
             [lat+bandHalf,0.035,-dist],
             [lat+bandHalf,0.035,-bandFar],
             [lat-bandHalf,0.035,-bandFar],
             rgba("#3A4652", o.widthTruncated ? 0.14 : 0.28));
      var height = dims.h;
      if (o.superClass === "person" && !isWall) {
        /* 3D 路人模型：雙腿 + 軀幹 + 頭，高固定 1.7m，
           寬封頂 0.6m（thinBoxDims） */
        var pw = dims.w;
        g.box(lat - pw * 0.24, 0, -centerDist, pw * 0.33, 0.8, 0.18, rgba(hex, 1));
        g.box(lat + pw * 0.24, 0, -centerDist, pw * 0.33, 0.8, 0.18, rgba(hex, 1));
        g.box(lat, 0.8, -centerDist, pw, 0.6, 0.24, rgba(hex, 1));
        g.box(lat, 1.42, -centerDist, 0.26, 0.28, 0.26, rgba(hex, 1));
      } else {
        /* 三軸薄盒：實測寬 × 封頂高 × 薄深 */
        g.box(lat, 0, -centerDist, dims.w, dims.h, dims.d, rgba(hex, 1));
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
        g.groundTri([0, y, 0],
              [Math.cos(a0) * r, y, Math.sin(a0) * r],
              [Math.cos(a1) * r, y, Math.sin(a1) * r], col);
      }
    });
    /* 渲染 */
    var bg = hexRGB("#E9EBEE");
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
    /* 角度：雷達圖左上角一個數字 */
    ctx.font = "700 20px 'PingFang TC',sans-serif";
    ctx.textAlign = "left";
    ctx.fillStyle = "rgba(255,255,255,.82)";
    var ang = (p.isRunning && isNum(p.tiltDeg)) ?
      Math.round(p.tiltDeg) + "°" : "—°";
    var aw = ctx.measureText(ang).width + 16;
    ctx.beginPath();
    if (ctx.roundRect) ctx.roundRect(8, 8, aw, 30, 9);
    else ctx.rect(8, 8, aw, 30);
    ctx.fill();
    ctx.fillStyle = "#22282F";
    ctx.fillText(ang, 16, 24);
    /* 車路膠囊矩形先算（畫在 pill 前一層，見尾段）：上限
       標籤與 pill 位置都避讓它。y=72 在步速膠囊（底約
       68.5）下方；不精確時 rangeM=6 仍顯示降級狀態。 */
    var capsuleRect = (p.isRunning &&
        roadStatusVisible(roadAheadOf(p), rangeM)) ?
      roadCapsuleRect(ctx, w, roadAheadOf(p)) : null;
    if (p.isRunning) {
      ctx.font = "11px 'PingFang TC',sans-serif";
      /* 圖例依 bluePoly 實際面積：藍帶消失（交集近零）
         不再宣稱「藍帶60cm」 */
      var blueShown = polygonAreaAbs(bluePoly) > 0.05;
      var legend = ring ?
        ((vis && vis.ring ? "亮區=可見·暗區=未覆蓋·" :
          "亮區=可見（保守）·暗區=未覆蓋·") +
         (blueShown ? "藍帶60cm" : "藍帶不可見")) :
        "地面可見區未知，不宣稱覆蓋";
      var lw = Math.min(ctx.measureText(legend).width + 12, w - aw - 24);
      ctx.fillStyle = "rgba(255,255,255,.78)";
      ctx.fillRect(w - lw - 6, 8, lw, 20);
      ctx.fillStyle = "rgba(60,70,80,.95)";
      ctx.fillText(legend, w - lw, 18.5);
      if (ring) [3, 6].forEach(function (d) {
        if (d > detectM) return;
        /* 距離標籤同弧線裁剪：標籤點不在可見環內不標 */
        if (!pointInPolygon(0.15, d - 0.01, ring)) return;
        var pt = project(0.15, 0, -d);
        if (pt) { ctx.font = "12px 'PingFang TC',sans-serif";
          ctx.fillStyle = "rgba(50,62,74,.95)";
          ctx.fillText(d + "m", pt[0], pt[1]); }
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
          ctx.textAlign = "left"; }
      }
      if (ring && vis.nearD > 0.3 && isNum(p.blindZoneM)) {
        var bp = project(0.55, 0, -Math.max(0.4, vis.nearD));
        if (bp) { ctx.font = "700 11.5px 'PingFang TC',sans-serif";
          ctx.fillStyle = "rgba(124,85,20,.95)"; ctx.textAlign = "center";
          ctx.fillText("近盲區約 " + p.blindZoneM.toFixed(1) + "m",
                       bp[0], bp[1]); ctx.textAlign = "left"; }
      }
    } else {
      ctx.fillStyle = "rgba(60,70,80,.95)";
      ctx.font = "700 13px 'PingFang TC',sans-serif";
      ctx.textAlign = "center";
      ctx.fillText("未偵測 · 前方未知", w / 2, 24);
      ctx.textAlign = "left";
    }
    labelPts.forEach(function (lp) {
      var o = lp.o, pt = project(lp.lat, lp.size, -lp.dist);
      if (!pt) return;
      ctx.textAlign = "center";
      if (o.dist == null) {
        ctx.fillStyle = "#333"; ctx.font = "700 13px sans-serif";
        ctx.fillText("距離未知", pt[0], pt[1] - 14);
      } else if (o.dist > detectM) {
        /* rangeM=10 時標籤仍是 >6m（封頂邊緣標記），
           不是 >10m、也不把障礙推到實際遠距位置 */
        ctx.fillStyle = "#333"; ctx.font = "700 11px sans-serif";
        ctx.fillText(">" + detectM + "m ↑", pt[0], pt[1] - 14);
      }
      if (o.lat == null && o.dist != null) {
        ctx.fillStyle = "#333"; ctx.font = "700 11px sans-serif";
        ctx.fillText("左右未知", pt[0], pt[1] + 16);
      }
      if (o.depthUnknown) {
        ctx.fillStyle = "#111113"; ctx.font = "700 13px sans-serif";
        ctx.fillText("?", pt[0], pt[1] + 16);
      }
      ctx.textAlign = "left";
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
          ctx.font = "700 11.5px 'PingFang TC',sans-serif";
          ctx.textAlign = cfg[1] < 0 ? "right" : "left";
          ctx.fillStyle = "rgba(43,94,140,.98)";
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
    /* 統一圖層序（同 2D）：車路膠囊次頂、目標 pill 最頂；
       pill 位置先避讓膠囊矩形，不互蓋 */
    if (capsuleRect)
      drawRoadStatusCapsule(ctx, w, roadAheadOf(p), capsuleRect);
    if (target && p.gateReady && p.isRunning) {
      var text = verifiedDistText(target);
      ctx.font = "700 14px 'PingFang TC','Microsoft JhengHei',sans-serif";
      while (ctx.measureText(text).width > w - 24 && text.length > 4)
        text = text.slice(0, -2) + "…";
      var pw = Math.min(ctx.measureText(text).width + 16, w - 8), ph = 24;
      var px = clamp((target._bevX || w/2) - pw / 2, 4, Math.max(4, w - pw - 4));
      var py = clamp((target._bevY || h/2) - ph - 12, 44,
        Math.max(44, h - ph - 4));
      var avoided = avoidOverlap(px, py, pw, ph, capsuleRect, w, h);
      px = avoided[0]; py = avoided[1];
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
    try { if (drawBev3D(p)) return; } catch (e) { gl3dFailed = true; }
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
    /* 實際地面可見多邊形：原生優先（環內截斷至 6m）、
       保守重建次之（以 detectM 封頂）；
       算不出/閘門關/原生資料衝突 = 全暗不宣稱 */
    var nativeVis = nativeVisiblePolygon(p, rangeM);
    var vis = nativeVis && !nativeVis.invalid ? nativeVis :
      nativeVis ? null : groundVisiblePolygon(p, detectM);
    var visPoly = null;
    if (vis && vis.ring) {
      visPoly = vis.ring.map(function (pt) { return toXY(pt[0], pt[1]); });
    } else if (vis) {
      visPoly = vis.left.map(function (pt) { return toXY(pt.lat, pt.dist); })
        .concat(vis.right.slice().reverse().map(function (pt) {
          return toXY(pt.lat, pt.dist);
        }));
    }
    /* [lat,dist] 環與藍帶交集：圖例依 bluePoly 實際面積
       宣稱（同 3D），藍帶消失不寫「藍帶60cm」 */
    var visRing = null;
    if (vis && vis.ring) visRing = vis.ring;
    else if (vis) visRing = vis.left.map(function (pt) {
      return [pt.lat, pt.dist];
    }).concat(vis.right.slice().reverse().map(function (pt) {
      return [pt.lat, pt.dist];
    }));
    var bluePoly2 = visRing ? clipPolygonToRect(visRing,
      -corridorHalf, corridorHalf, 0, detectM) : [];
    /* 統一堆疊序（同 3D/PiP）：地面底/可見亮區 → 路面 →
       近盲區 → 藍帶 → 距離圈 → 不確定帶/障礙 → 側牆/標籤
       → 車路膠囊 → 目標 pill。舊 2D 路面畫在藍帶之後，
       路面蓋掉藍帶與盲區，與 3D 相反。 */
    ctx.fillStyle = "#E9EBEE"; ctx.fillRect(0, 0, w, h);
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
      ctx.fillStyle = "rgba(255,255,255,.55)"; ctx.fill();
      ctx.strokeStyle = "rgba(90,105,120,.85)"; ctx.lineWidth = 2;
      ctx.stroke();
    }
    /* 車行路面（藍帶/盲區之下）：clipRoadPoly 真裁剪 ±3.8，
       fwd=6 切分近深遠淡（同 3D，不沿對角線淡化） */
    var road2 = roadAheadOf(p);
    if (p.isRunning && road2 && rangeM > 6) {
      road2.segments.slice(0, 24).forEach(function (poly) {
        var clipped = clipRoadPoly(poly, rangeM);
        if (clipped.length < 3) return;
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
        ctx.beginPath();
        clipped.forEach(function (q, qi) {
          var xy = toXY(q[0], q[1]);
          if (qi === 0) ctx.moveTo(xy[0], xy[1]);
          else ctx.lineTo(xy[0], xy[1]);
        });
        ctx.closePath();
        ctx.strokeStyle = "rgba(74,80,88,.8)";
        ctx.setLineDash([5, 4]); ctx.stroke(); ctx.setLineDash([]);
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
    [3, 6].forEach(function (d) {
      if (d > detectM) return;
      ctx.strokeStyle = "rgba(80,95,110,.70)"; ctx.lineWidth = 1.4;
      ctx.beginPath(); ctx.arc(egoX, egoY, d * scale, Math.PI, 2 * Math.PI);
      ctx.stroke();
    });
    ctx.restore();
    if (blindLabelPt && isNum(p.blindZoneM)) {
      ctx.fillStyle = "rgba(124,85,20,.95)";
      ctx.font = "700 11.5px 'PingFang TC',sans-serif";
      ctx.textAlign = "center"; ctx.textBaseline = "middle";
      ctx.fillText("近盲區約 " + p.blindZoneM.toFixed(1) + "m",
        blindLabelPt[0], blindLabelPt[1]);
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
    if (p.isRunning) {
      ctx.fillStyle = "rgba(50,62,74,.95)";
      ctx.font = "12px 'PingFang TC',sans-serif";
      ctx.textAlign = "left"; ctx.textBaseline = "middle";
      if (visRing) [3, 6].forEach(function (d) {
        /* 距離標籤同弧線裁剪：不在可見環內不標 */
        if (d <= detectM && pointInPolygon(0.15, d - 0.01, visRing))
          ctx.fillText(d + "m", egoX + 6, egoY - d * scale);
      });
      /* 圖例依 bluePoly2：藍帶消失不宣稱藍帶60cm */
      ctx.font = "11px 'PingFang TC',sans-serif";
      ctx.fillStyle = "rgba(255,255,255,.78)";
      var legend = visPoly ?
        ((vis && vis.ring ? "亮區=可見·暗區=未覆蓋·" :
          "亮區=可見（保守）·暗區=未覆蓋·") +
         (polygonAreaAbs(bluePoly2) > 0.05 ?
          "藍帶60cm" : "藍帶不可見")) :
        "地面可見區未知，不宣稱覆蓋";
      var lw = Math.min(ctx.measureText(legend).width + 12, w - 12);
      ctx.fillRect(w - lw - 6, 6, lw, 20);
      ctx.fillStyle = "rgba(60,70,80,.95)";
      ctx.fillText(legend, w - lw, 16.5);
    }
    if (!p.isRunning) { ctx.fillStyle="rgba(60,70,80,.95)"; ctx.font="700 13px 'PingFang TC',sans-serif"; ctx.textAlign="center"; ctx.fillText("未偵測 · 前方未知", egoX, 24); ctx.textAlign="left"; }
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
    obstacles.slice().sort(function (a, b) { if ((a===target)!==(b===target)) return a===target?1:-1; return (b.dist == null ? 99 : b.dist) - (a.dist == null ? 99 : a.dist); }).forEach(function (o) {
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
        /* 距離未知：封頂半徑 R=detectM*scale 邊緣標記，
           不跟 rangeM=10 推到近 10m 處 */
        var a2 = clamp((o.bearing || 0) * Math.PI / 180, -1.05, 1.05);
        x = egoX + Math.sin(a2) * (R - 14); y = egoY - Math.cos(a2) * (R - 14);
        drawObstacle2D(x, y, o, isTarget);
        ctx.fillStyle = "#333"; ctx.font = "700 15px sans-serif"; ctx.textAlign = "center";
        ctx.textBaseline = "middle"; ctx.fillText("距離未知", x, y + 28);
        ctx.textAlign = "left";
      } else if (o.dist > detectM) {
        /* >6m（rangeM=10 時）：封頂邊緣 y=egoY-6m*scale
           標記 + 「>6m ↑」，不畫到實際 9.4m 位置、
           不推到畫面頂部冒充遠距定位 */
        x = clamp(egoX + (o.lat == null ? Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180)*detectM : o.lat) * scale, 44, w - 44);
        y = egoY - R;
        drawObstacle2D(x, y, o, isTarget);
        ctx.fillStyle="#333"; ctx.font="700 11px sans-serif"; ctx.textAlign="center"; ctx.fillText(">" + detectM + "m ↑", x, y - 34); ctx.textAlign="left";
      } else {
        var rawX = egoX + (o.lat == null ? Math.sin(clamp(o.bearing||0,-60,60)*Math.PI/180)*o.dist : o.lat) * scale;
        x = clamp(rawX, 44, w - 44); y = clamp(egoY - o.dist * scale, 44, h - 44);
drawObstacle2D(x, y, o, isTarget);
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
        ctx.fillStyle = "#111113";
        ctx.font = "700 13px sans-serif"; ctx.textAlign = "center";
        ctx.textBaseline = "middle"; ctx.fillText("?", x, y + 0.5);
        ctx.textAlign = "left";
      }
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
        ctx.font = "700 11.5px 'PingFang TC',sans-serif";
        ctx.textAlign = cfg[1] < 0 ? "right" : "left";
        ctx.fillStyle = "rgba(43,94,140,.98)";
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
    /* 自己：平面原點標記（圓點，無行人圖示） */
    ctx.beginPath(); ctx.arc(egoX, egoY, 9, 0, 2 * Math.PI);
    ctx.fillStyle = "#FFFFFF"; ctx.fill();
    ctx.beginPath(); ctx.arc(egoX, egoY, 6, 0, 2 * Math.PI);
    ctx.fillStyle = "#2B2F36"; ctx.fill();
    /* 統一圖層序（同 3D）：車路膠囊次頂、目標 pill 最頂；
       舊 2D 膠囊畫在 pill 之後蓋 pill，與 3D 相反。膠囊
       y=72 在步速 DOM 膠囊（底約 68.5）下方；條件與 3D
       一致（roadStatusVisible）。pill 位置避讓膠囊矩形。 */
    var capsuleRect2 = (p.isRunning &&
        roadStatusVisible(road2, rangeM)) ?
      roadCapsuleRect(ctx, w, road2) : null;
    if (capsuleRect2)
      drawRoadStatusCapsule(ctx, w, road2, capsuleRect2);
    if (target && p.gateReady && p.isRunning) {
      var text = verifiedDistText(target);
      ctx.font = "700 14px 'PingFang TC','Microsoft JhengHei',sans-serif";
      while (ctx.measureText(text).width > w - 24 && text.length > 4)
        text = text.slice(0, -2) + "…";
      var pw = Math.min(ctx.measureText(text).width + 16, w - 8), ph = 24;
      var px = clamp((target._bevX || egoX) - pw / 2, 4, Math.max(4, w - pw - 4));
      var py = clamp((target._bevY || egoY - 60) - ph - 12, 32,
        Math.max(32, h - ph - 4));
      var avoided = avoidOverlap(px, py, pw, ph, capsuleRect2, w, h);
      px = avoided[0]; py = avoided[1];
      ctx.fillStyle = obstacleDisplayColor(target, ds.green);
      ctx.beginPath();
      if (ctx.roundRect) ctx.roundRect(px, py, pw, ph, 9); else ctx.rect(px, py, pw, ph);
      ctx.fill();
      ctx.fillStyle = "#0a0e13"; ctx.textAlign = "center";
      ctx.textBaseline = "middle"; ctx.fillText(text, px + pw / 2, py + ph / 2 + 0.5);
      ctx.textAlign = "left";
    }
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
    ["walkSlider", "walkSpeed", "num"],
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
  /* depthScale 輸入依實際後端停用/標示：相對後端
     （DepthAnythingV2／DA3-Small）與未知後端不套用此
     倍率、不可宣稱捲尺校準，輸入停用並明示，欄位保留
     值只是 YOLO 設定、不清除；metric（YOLO26n-depth）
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
  function renderSettings(p) {
    updateDepthScaleControl(p);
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
  function cancelClearRetry() {
    if (clearRetryTimer) { clearTimeout(clearRetryTimer); clearRetryTimer = null; }
  }
  $("btnClearSettings").addEventListener("click", function () {
    if (last && last.isRunning) {
      settingsNotice("偵測中不可清除設定，請先停止偵測。清除會把深度模型重置為 YOLO26n-depth（預設），並撤銷校準。");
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
    settingsNotice("已送出清除設定：深度模型將重置為 YOLO26n-depth（預設）、校準撤銷，實際值以原生回送為準。");
    send({ type: "clearSettings" });
    cancelClearRetry();
    clearRetryTimer = setTimeout(function () {
      clearRetryTimer = null;
      if (last && last.isRunning) return;
      settingsNotice("清除設定未確認，已重送一次：深度模型將重置為 YOLO26n-depth（預設）、校準撤銷，實際值以原生回送為準。");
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
    /* depthBackend（實際後端顯示名）欄位可選，舊殼快照
       缺欄/null 放行（顯示標未回報、不給綠），不可因缺欄
       整包打回 stale；帶了須是非空字串（未知名稱放行，
       由 depthBackendKind 降級標未知、不宣稱校準），
       型別畸形才整包無效。 */
    if ("depthBackend" in p && p.depthBackend != null &&
        !(isStr(p.depthBackend) && p.depthBackend &&
          p.depthBackend.length <= 64)) return false;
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
    if ("roadAhead" in p && p.roadAhead != null) {
      var raV = p.roadAhead;
      if (!raV || typeof raV !== "object" || Array.isArray(raV) ||
          !isStr(raV.status) || raV.status.length > 32 ||
          !isNum(raV.displayRangeM) ||
          (raV.displayRangeM !== 6 && raV.displayRangeM !== 10) ||
          ("onRoad" in raV && !isBool(raV.onRoad)) ||
          ("sideRoad" in raV && !isBool(raV.sideRoad)) ||
          ("widthSource" in raV && raV.widthSource != null &&
           (!isStr(raV.widthSource) ||
            raV.widthSource.length > 32)) ||
          ("nearestWidthM" in raV && raV.nearestWidthM != null &&
           (!isNum(raV.nearestWidthM) ||
            raV.nearestWidthM < 0 || raV.nearestWidthM > 60)) ||
          ("waitingReason" in raV && raV.waitingReason != null &&
           (!isStr(raV.waitingReason) ||
            raV.waitingReason.length > 32)) ||
          ("retryInS" in raV && raV.retryInS != null &&
           (!isNum(raV.retryInS) ||
            Math.floor(raV.retryInS) !== raV.retryInS ||
            raV.retryInS < 0 || raV.retryInS > 300)) ||
          !Array.isArray(raV.segments)) {
        p.roadAhead = null;  // display-only 畸形只降級道路層
      } else {
        // 退化段隔離（第20項）：逐段過濾畸形段，好段與
        // nearest/膠囊保留，不因一段退化殺掉整層。
        raV.segments = sanitizeRoadSegments(raV.segments);
      }
    }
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
      bctx.fillStyle = "#E9EBEE"; bctx.fillRect(0, 0, s.w, s.h);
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
      bctx.fillStyle = "#E9EBEE";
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
      /* stale 時實際後端同樣未知：depthScale 標籤不殘留
         上一幀後端名冒充現況（輸入已由 setControlsEnabled
         停用，恢復 render 時依新快照重寫）。 */
      var dsState = $("depthScaleState");
      if (dsState) dsState.textContent = "（狀態更新中斷，實際後端未知）";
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
       瞬時 50–90°，但原生警告閘門帶 ±2° 遲滯（48–92° 才退出、回到
       50–90° 才恢復，另含側傾暫停）。舊寫法 !tiltValid 就蓋「警告暫停」，
       49°/91° 遲滯帶內會與原生橫幅（偵測中）自相矛盾。改看原生
       modeLabel「警告暫停」+ gateReady，文案直接用原生 nearestSub 原因；
       舊殼缺 modeLabel 時退回「閘門已關且瞬時角度無效」——閘門開著時
       絕不宣稱暫停。 */
    var ov = $("tiltOverlay");
    var tiltPaused = p.isRunning && !p.gateReady &&
      (p.modeLabel ? p.modeLabel === "警告暫停" : !p.tiltValid);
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

    drawBev(p);

    /* 巨字卡（原生已組好文案，顯示層只排版） */
    var html = '<span class="nearest-arrow" aria-hidden="true">' + esc(p.nearestArrow) + '</span>' +
      '<span class="nearest-text"><b class="nearest-line1">' + esc(p.nearestTitle) + '</b>' +
      (p.nearestDistance ? '<b class="nearest-line2">' + esc(p.nearestDistance) + '</b>' : '') +
      '<div class="nearest-sub">' + esc(p.nearestSub) + '</div></span>';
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
