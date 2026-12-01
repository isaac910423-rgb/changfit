/*
 * chang.fit 動作測試分析程式庫（在學員自己的手機上跑，影片不上傳）
 * 模型：MoveNet SinglePose Thunder（Google，Apache-2.0），用 TF.js WebGL 執行
 * 算法與雲端 SpinePose 版相同（2026-11-20 教練審閱版）：
 *   側彎   = 骨盆中點→兩肩中點連線與垂直線夾角（背面拍）
 *   胸椎旋轉 = 肩寬法 arccos(肩寬/中立肩寬)，肩寬先除以軀幹長抵銷前後移動
 *   骨盆旋轉 = 髖寬法 arccos(髖寬/中立髖寬)，髖寬先除以大腿長（正面拍）
 *   左右橫移 = 兩踝中點→骨盆中點連線與垂直線夾角（正面拍，絕對角）
 *   肩外展   = 上臂與軀幹往下方向的夾角（背面拍）
 * 正負號：+ = 受測者左側，- = 受測者右側
 * 用法：IsaacPose.analyze(videoUrl, testId, { modelUrl, weightUrls, onProgress }) → Promise<結果>
 */
(function () {
  'use strict';
  var KP = ['nose', 'l_eye', 'r_eye', 'l_ear', 'r_ear', 'l_sh', 'r_sh', 'l_elb', 'r_elb', 'l_wri', 'r_wri',
    'l_hip', 'r_hip', 'l_knee', 'r_knee', 'l_ank', 'r_ank'];
  var IDX = {}; KP.forEach(function (k, i) { IDX[k] = i; });
  var SIZE = 256, FPS = 10, MIN_SCORE = 0.3;

  // ===== 判讀門檻（教練可以直接改這裡）=====
  var RULES = {
    'test-sidebend': { view: 'back', kind: 'sidebend', unit: '°', diffOk: 5, diffWarn: 10, std: null },
    'test-trot': { view: 'back', kind: 'trot', unit: '°', diffOk: 5, diffWarn: 10, std: 35, firstSide: -1 },
    'test-pelvis-rot': { view: 'front', kind: 'prot', unit: '°', diffOk: 5, diffWarn: 10, std: null, firstSide: 1,
      note: '骨盆旋轉是用髖寬變化推算，髖關節點被褲子蓋住，誤差可能到 ±10°，請以左右差和教練目測為主' },
    'test-pelvis-shift': { view: 'front', kind: 'pshift', unit: '°', diffOk: 2, diffWarn: 4, std: null },
    'test-abd': { view: 'back', kind: 'abd', unit: '°', diffOk: 5, diffWarn: 10, std: 170 }
  };

  // ---------- 小工具 ----------
  function nanArr(n) { var a = new Array(n); for (var i = 0; i < n; i++) a[i] = NaN; return a; }
  function fill(x) { // NaN 線性內插
    var n = x.length, out = x.slice(), idx = [];
    for (var i = 0; i < n; i++) if (isFinite(out[i])) idx.push(i);
    if (idx.length < 2) return out;
    for (i = 0; i < n; i++) {
      if (isFinite(out[i])) continue;
      if (i < idx[0]) { out[i] = out[idx[0]]; continue; }
      if (i > idx[idx.length - 1]) { out[i] = out[idx[idx.length - 1]]; continue; }
      var j = 0; while (idx[j + 1] < i) j++;
      var a = idx[j], b = idx[j + 1]; out[i] = out[a] + (out[b] - out[a]) * (i - a) / (b - a);
    }
    return out;
  }
  function medfilt(x, k) {
    var h = (k - 1) / 2, out = x.slice();
    for (var i = 0; i < x.length; i++) {
      var w = []; for (var j = i - h; j <= i + h; j++) w.push(x[Math.min(x.length - 1, Math.max(0, j))]);
      w.sort(function (p, q) { return p - q; }); out[i] = w[h];
    }
    return out;
  }
  var SG9 = [-21, 14, 39, 54, 59, 54, 39, 14, -21].map(function (c) { return c / 231; });
  function savgol(x) {
    if (x.length < 9) return x.slice();
    var out = x.slice();
    for (var i = 0; i < x.length; i++) {
      var s = 0; for (var j = -4; j <= 4; j++) s += SG9[j + 4] * x[Math.min(x.length - 1, Math.max(0, i + j))];
      out[i] = s;
    }
    return out;
  }
  function smooth(x) { var f = fill(x); return f.some(isFinite) ? savgol(medfilt(f, 5)) : f; }
  function pct(x, p) { var a = x.filter(isFinite).sort(function (m, n) { return m - n; }); if (!a.length) return NaN; return a[Math.min(a.length - 1, Math.floor(p / 100 * (a.length - 1)))]; }
  function argmax(x) { var b = -1, v = -Infinity; for (var i = 0; i < x.length; i++) if (x[i] > v) { v = x[i]; b = i; } return b; }
  function argmin(x) { var b = -1, v = Infinity; for (var i = 0; i < x.length; i++) if (x[i] < v) { v = x[i]; b = i; } return b; }
  function deg(r) { return r * 180 / Math.PI; }
  function r1(v) { return Math.round(v * 10) / 10; }

  // ---------- 模型 ----------
  var modelPromise = null;
  function b64ToBytes(s) { var bin = atob(s), n = bin.length, u = new Uint8Array(n); for (var i = 0; i < n; i++) u[i] = bin.charCodeAt(i); return u; }
  function loadModel(opt) {
    if (modelPromise) return modelPromise;
    modelPromise = (async function () {
      var tf = window.tf;
      if (!tf) throw new Error('TF.js 沒有載入');
      try { await tf.setBackend('webgl'); } catch (e) { await tf.setBackend('cpu'); }
      await tf.ready();
      var mj = await (await fetch(opt.modelUrl)).json();
      var parts = await Promise.all(opt.weightUrls.map(function (u) { return fetch(u).then(function (r) { return r.json(); }); }));
      var total = 0, bufs = parts.map(function (p) { var b = b64ToBytes(p.b64); total += b.length; return b; });
      var all = new Uint8Array(total), off = 0; bufs.forEach(function (b) { all.set(b, off); off += b.length; });
      var specs = []; mj.weightsManifest.forEach(function (g) { specs = specs.concat(g.weights); });
      return tf.loadGraphModel(tf.io.fromMemory({ modelTopology: mj.modelTopology, weightSpecs: specs, weightData: all.buffer, format: mj.format, generatedBy: mj.generatedBy, convertedBy: mj.convertedBy }));
    })();
    modelPromise.catch(function () { modelPromise = null; });
    return modelPromise;
  }

  // 一格：在 crop 方框（原圖座標的正方形）內跑 MoveNet，回傳 17 點原圖座標
  function runFrame(model, canvas, ctx, video, crop) {
    var tf = window.tf;
    ctx.fillStyle = '#000'; ctx.fillRect(0, 0, SIZE, SIZE);
    ctx.drawImage(video, crop.x, crop.y, crop.s, crop.s, 0, 0, SIZE, SIZE);
    var out = tf.tidy(function () {
      var img = tf.browser.fromPixels(canvas).toInt().expandDims(0);
      return model.execute(img);
    });
    var d = out.dataSync(); out.dispose();
    var kp = [];
    for (var i = 0; i < 17; i++) {
      var y = d[i * 3], x = d[i * 3 + 1], s = d[i * 3 + 2];
      kp.push([crop.x + x * crop.s, crop.y + y * crop.s, s]);
    }
    return kp;
  }
  function cropFrom(kp, W, H) { // 依上一格關鍵點決定下一格的正方形裁切（人放大，準度高）
    var xs = [], ys = [];
    kp.forEach(function (p) { if (p[2] > MIN_SCORE) { xs.push(p[0]); ys.push(p[1]); } });
    if (xs.length < 5) return { x: (W - Math.max(W, H)) / 2, y: (H - Math.max(W, H)) / 2, s: Math.max(W, H) };
    var x0 = Math.min.apply(null, xs), x1 = Math.max.apply(null, xs), y0 = Math.min.apply(null, ys), y1 = Math.max.apply(null, ys);
    var cx = (x0 + x1) / 2, cy = (y0 + y1) / 2, s = Math.max(x1 - x0, y1 - y0) * 1.45;
    s = Math.max(s, Math.min(W, H) * 0.5); s = Math.min(s, Math.max(W, H));
    return { x: cx - s / 2, y: cy - s / 2, s: s };
  }
  // 跳到某一秒，並等到「那一格真的畫出來」才回傳（只等 seeked 時，部分瀏覽器拿到的還是舊畫面）
  function seek(video, t) {
    return new Promise(function (res) {
      var done = false, seeked = false;
      var finish = function () { if (!done) { done = true; res(); } };
      var onSeeked = function () {
        video.removeEventListener('seeked', onSeeked); seeked = true;
        if (video.requestVideoFrameCallback) { video.requestVideoFrameCallback(function () { finish(); }); setTimeout(finish, 250); }
        else { setTimeout(finish, 60); }
      };
      video.addEventListener('seeked', onSeeked); video.currentTime = t; setTimeout(finish, 2500);
    });
  }

  // ---------- 角度計算 ----------
  function series(K, name) { var i = IDX[name]; return K.map(function (k) { return k ? k[i] : [NaN, NaN, 0]; }); }
  function clean(P) { return P.map(function (p) { return p[2] > MIN_SCORE ? p : [NaN, NaN, p[2]]; }); }
  function lrByX(A, B) { // 依畫面 x 分左右，不靠模型左右標籤
    var L = [], R = [];
    for (var i = 0; i < A.length; i++) { if (A[i][0] < B[i][0]) { L.push(A[i]); R.push(B[i]); } else { L.push(B[i]); R.push(A[i]); } }
    return [L, R];
  }
  function mid(A, B) { return A.map(function (a, i) { return [(a[0] + B[i][0]) / 2, (a[1] + B[i][1]) / 2]; }); }
  function dist(A, B) { return A.map(function (a, i) { return Math.hypot(B[i][0] - a[0], B[i][1] - a[1]); }); }
  function tiltFromVertical(base, top) { return base.map(function (b, i) { return deg(Math.atan2(-(top[i][0] - b[0]), b[1] - top[i][1])); }); }
  function lineTilt(L, R) { return L.map(function (l, i) { return deg(Math.atan2(-(R[i][1] - l[1]), R[i][0] - l[0])); }); }

  // 方向：每段明顯轉開（>12°）的區段，取方向線索的加權多數決；判不出時依示範影片的先後順序
  function signBySegments(mag, cue, firstSide) {
    var n = mag.length, sign = new Array(n).fill(0), segs = [], on = false, s0 = 0;
    for (var i = 0; i <= n; i++) {
      var o = i < n && mag[i] > 12;
      if (o && !on) { s0 = i; on = true; }
      if (!o && on) { segs.push([s0, i]); on = false; }
    }
    // 只留最大的兩段（一左一右）
    segs.sort(function (a, b) { return Math.max.apply(null, mag.slice(b[0], b[1])) - Math.max.apply(null, mag.slice(a[0], a[1])); });
    var main = segs.slice(0, 2).sort(function (a, b) { return a[0] - b[0]; });
    var votes = main.map(function (sg) { var v = 0; for (var j = sg[0]; j < sg[1]; j++) v += (cue[j] || 0) * mag[j]; return v; });
    var sg = votes.map(function (v) { return v >= 0 ? 1 : -1; });
    if (main.length === 2 && sg[0] === sg[1]) { sg = [firstSide, -firstSide]; }   // 線索失敗：用先後順序
    if (main.length === 2 && Math.abs(votes[0]) + Math.abs(votes[1]) === 0) { sg = [firstSide, -firstSide]; }
    segs.forEach(function (s) {
      var k = main.indexOf(s), v = k >= 0 ? sg[k] : 0;
      if (k < 0) { var vv = 0; for (var j = s[0]; j < s[1]; j++) vv += (cue[j] || 0) * mag[j]; v = vv >= 0 ? 1 : -1; }
      for (var j2 = s[0]; j2 < s[1]; j2++) sign[j2] = v;
    });
    var last = main.length ? sg[0] : 1;
    for (i = 0; i < n; i++) {
      if (sign[i] === 0) {
        var nx = 0; for (var q = i; q < n; q++) if (sign[q] !== 0) { nx = sign[q]; break; }
        sign[i] = (nx && mag[i] > 3) ? nx : last;
      }
      last = sign[i];
    }
    return mag.map(function (m, i2) { return m * sign[i2]; });
  }

  // ===== 肌肉判讀規則 =====
  // 依據：教練《關節耦合 3D 模型資料彙整》第二部分「動作反查」與第三部分「筋膜鏈」。
  // 主動測試做不到某一側時，常見兩種可能：
  //   ① 做這個動作的肌肉（主動肌）出力不足或控制不好；
  //   ② 動作時被拉長的那一群肌肉太緊（反方向動作的肌肉）。
  // 「同側」= 動作較差的那一側，「對側」= 另一側。僅供教練進一步觸診與徒手測試參考。
  // 動作 → 肌肉（主要／次要），照教練文件第二部分「動作反查」表
  var ACTIONS = {
    '軀幹同側側屈': ['豎脊肌、腰方肌', '腹外斜肌、腹內斜肌'],
    '軀幹同側旋轉': ['腹內斜肌', ''],
    '軀幹對側旋轉': ['腹外斜肌', ''],
    '髖內旋': ['臀小肌、闊筋膜張肌', '臀中肌、恥骨肌、內收短肌、內收長肌'],
    '髖外旋': ['臀大肌、閉孔內肌、閉孔外肌、孖上肌／孖下肌、股方肌、梨狀肌', '縫匠肌'],
    '髖內收': ['股薄肌、恥骨肌、內收短肌、內收長肌、大收肌、內收大肌（前側頭）、內收大肌（後側頭）', ''],
    '髖外展': ['臀中肌、臀小肌、闊筋膜張肌', '縫匠肌、梨狀肌'],
    '肩外展': ['三角肌中束、棘上肌', ''],
    '肩外旋': ['小圓肌、棘下肌', '三角肌後束'],
    '肩胛上轉': ['上斜方肌、前鋸肌（下部）', '前鋸肌（上部）、下斜方肌'],
    '肩胛後傾': ['', '前鋸肌（下部）、下斜方肌'],
    '肩內收': ['胸大肌（胸骨部）、背闊肌、大圓肌', '喙肱肌'],
    '肩內旋': ['胸大肌（胸骨部）、背闊肌、大圓肌、肩胛下肌', '胸大肌（鎖骨部）、三角肌前束'],
    '肩胛下轉': ['胸小肌、菱形肌', '提肩胛肌'],
    '肩胛前傾': ['胸小肌', ''],
    '軀幹屈曲': ['腹直肌', '腹外斜肌、腹內斜肌'],
    '軀幹伸展': ['豎脊肌', ''],
    '髖伸展': ['臀大肌、內收大肌（後側頭）、股二頭肌、半腱肌／半膜肌', '大收肌'],
    '髖屈曲': ['腰大肌、髂肌、闊筋膜張肌、縫匠肌、恥骨肌、股直肌', '內收短肌、內收長肌']
  };
  // 每個測試：較差的一側（同側）做不到時，哪些動作的肌肉可能出力不足、哪些可能太緊（被拉長的一方）
  var MUSCLE_RULES = {
    'test-sidebend': {
      move: '側彎',
      weak: [['同側', '軀幹同側側屈']],
      tight: [['對側', '軀幹同側側屈']],
      chain: '側線 LS：對側腰方肌＋同側臀中肌、內收肌負責中軸穩定；坐姿骨盆若跟著傾斜，可能是腰方肌或髖側邊在代償。'
    },
    'test-trot': {
      move: '旋轉',
      weak: [['同側', '軀幹同側旋轉'], ['對側', '軀幹對側旋轉']],
      tight: [['同側', '軀幹對側旋轉'], ['對側', '軀幹同側旋轉']],
      chain: '前旋轉鏈 AOS：腹外斜肌＋對側腹內斜肌＋內收肌；後旋轉鏈 POS：背闊肌＋對側臀大肌。骨盆若跟著轉，代表胸椎本身轉得少、由骨盆代償。'
    },
    'test-pelvis-rot': {
      move: '骨盆旋轉',
      note: '腳固定、骨盆往某一側轉 = 那一側髖內旋＋另一側髖外旋。',
      weak: [['同側', '髖內旋'], ['對側', '髖外旋']],
      tight: [['同側', '髖外旋'], ['對側', '髖內旋']],
      chain: '後旋轉鏈 POS：背闊肌＋對側臀大肌；轉骨盆時膝蓋若往內倒，代表旋轉跑到膝蓋而不是髖關節。'
    },
    'test-pelvis-shift': {
      move: '骨盆橫移',
      note: '腳固定、骨盆往某一側移 = 那一側髖內收＋另一側髖外展。',
      weak: [['同側', '髖內收'], ['對側', '髖外展']],
      tight: [['同側', '髖外展'], ['對側', '髖內收']],
      chain: '側線 LS（單腳中軸動態穩定）：對側腰方肌 → 同側臀中肌、臀小肌、內收長肌、大收肌、腰大肌。重心轉移到這一側的能力不好，常和這條鏈有關。'
    },
    'test-abd': {
      move: '肩外展',
      note: '手舉過頭時，肱骨會一起外轉，肩胛骨要上轉並後傾。',
      weak: [['同側', '肩外展'], ['同側', '肩外旋'], ['同側', '肩胛上轉'], ['同側', '肩胛後傾']],
      tight: [['同側', '肩內收'], ['同側', '肩內旋'], ['同側', '肩胛下轉'], ['同側', '肩胛前傾']],
      chain: '若肩胛前傾（胸小肌太緊）或肱骨轉不出去（內旋肌太緊），常見舉不高或用聳肩代償。'
    }
  };
  function actionText(act) {
    var a = ACTIONS[act], parts = [];
    if (a[0]) parts.push('主要：' + a[0]);
    if (a[1]) parts.push('次要：' + a[1]);
    return act + '　' + parts.join('；');
  }
  // ===== 1～5 分（預設規則，教練可以改這裡）=====
  // 5：左右對稱且達標準；4：輕微不對稱，或未達標準 10° 以內；3：明顯不對稱，或未達標準 10～20°；
  // 2：左右差超過「明顯不對稱」門檻的兩倍，或未達標準超過 20°；1：做不出動作或動作時疼痛（由學員自評或教練判定，自動分析不會給 1 分）。
  function scoreOf(out, rule) {
    var sc = 5, d = out.diff;
    if (d > rule.diffWarn * 2) sc = Math.min(sc, 2);
    else if (d > rule.diffWarn) sc = Math.min(sc, 3);
    else if (d > rule.diffOk) sc = Math.min(sc, 4);
    if (rule.std) {
      var gap = rule.std - Math.min(out.left, out.right);
      if (gap > 20) sc = Math.min(sc, 2); else if (gap > 10) sc = Math.min(sc, 3); else if (gap > 0) sc = Math.min(sc, 4);
    }
    return sc;
  }
  var CN = { L: '左', R: '右' };
  function interpret(testId, out, rule) {
    var mr = MUSCLE_RULES[testId];
    if (!mr) return null;
    var worse = null;
    if (out.diff > rule.diffOk) worse = out.left < out.right ? 'L' : 'R';
    var below = [];
    if (rule.std) { if (out.left < rule.std) below.push('L'); if (out.right < rule.std) below.push('R'); }
    var sides = worse ? [worse] : below;
    if (!sides.length) {
      var sm = '左右' + mr.move + '大致對稱（差 ' + out.diff + '°，在 ' + rule.diffOk + '° 以內）';
      if (out.diff >= 1) sm += '，' + (out.left > out.right ? '左' : '右') + '側稍好';
      sm += '，不判讀特定肌肉。';
      if (testId === 'test-sidebend') {
        var pm = Math.max(out.pelL || 0, out.pelR || 0);
        if (pm > 4) sm += '不過往' + ((out.pelL || 0) > (out.pelR || 0) ? '左' : '右') + '彎時骨盆傾斜 ' + r1(pm) + '°，骨盆有跟著代償，可看腰方肌與髖側邊。';
      }
      return { summary: sm, groups: [], chain: '', note: '', sides: [], worse: null };
    }
    var groups = [];
    sides.forEach(function (sd) {
      var other = sd === 'L' ? 'R' : 'L';
      var name = function (rel) { return CN[rel === '同側' ? sd : other] + '側 '; };
      groups.push({ title: CN[sd] + '側' + mr.move + '較差：建議練向心（負責這個動作、可能出力不足的肌肉）', items: mr.weak.map(function (w) { return name(w[0]) + actionText(w[1]); }) });
      groups.push({ title: CN[sd] + '側' + mr.move + '較差：建議練離心（動作時被拉長、可能太緊的肌肉）', items: mr.tight.map(function (w) { return name(w[0]) + actionText(w[1]); }) });
    });
    var summary;
    if (worse) summary = CN[worse] + '側' + mr.move + '比' + CN[worse === 'L' ? 'R' : 'L'] + '側少 ' + out.diff + '°，' + CN[worse === 'L' ? 'R' : 'L'] + '側做得比較好。';
    else summary = '兩側差不多，但' + below.map(function (b) { return CN[b]; }).join('、') + '側未達標準 ' + rule.std + '°。';
    if (testId === 'test-sidebend' && worse) {
      var pw = worse === 'L' ? out.pelL : out.pelR;
      if (pw > 4) summary += '往' + CN[worse] + '彎時骨盆傾斜 ' + r1(pw) + '°，骨盆有跟著代償。';
    }
    return { summary: summary, groups: groups, chain: mr.chain, note: mr.note || '', sides: sides, worse: worse,
      focus: sides.map(function (x) { return CN[x]; }).join('、') + '側較差' };
  }

  function compute(K, t, testId) {
    var rule = RULES[testId]; var flip = rule.view === 'back' ? 1 : -1;
    var sh = lrByX(clean(series(K, 'l_sh')), clean(series(K, 'r_sh')));
    var hp = lrByX(clean(series(K, 'l_hip')), clean(series(K, 'r_hip')));
    var shMid = mid(sh[0], sh[1]), hipMid = mid(hp[0], hp[1]);
    var out = { testId: testId, unit: rule.unit, t: t };
    var a, iL, iR;
    if (rule.kind === 'sidebend') {
      a = smooth(tiltFromVertical(hipMid, shMid).map(function (v) { return v * flip; }));
      var pel = smooth(lineTilt(hp[0], hp[1]).map(function (v) { return v * flip; }));
      iL = argmax(a); iR = argmin(a);
      out.left = a[iL]; out.right = -a[iR];
      out.extra = [['左彎時骨盆傾斜', r1(Math.abs(pel[iL])) + '°'], ['右彎時骨盆傾斜', r1(Math.abs(pel[iR])) + '°']];
      out.pelL = Math.abs(pel[iL]); out.pelR = Math.abs(pel[iR]);
      out.labels = ['左側彎', '右側彎'];
    } else if (rule.kind === 'trot' || rule.kind === 'prot') {
      var A, B, len, cue;
      if (rule.kind === 'trot') {
        A = sh[0]; B = sh[1]; len = dist(shMid, hipMid);
        var face = series(K, 'nose').map(function (p, i) {
          var e1 = K[i] ? K[i][IDX.l_eye] : null, e2 = K[i] ? K[i][IDX.r_eye] : null;
          var pts = [p, e1, e2].filter(function (q) { return q && q[2] > 0.15; });
          return pts.length ? pts.reduce(function (s, q) { return s + q[0]; }, 0) / pts.length : NaN;
        });
        var dx = smooth(face.map(function (f, i) { return f - shMid[i][0]; }));
        cue = dx.map(function (v) { return isFinite(v) ? -Math.sign(v) * flip : 0; });   // 背面看臉露在畫面右 = 向受測者右轉
      } else {
        A = hp[0]; B = hp[1];
        var kn = mid(clean(series(K, 'l_knee')), clean(series(K, 'r_knee')));
        var an = mid(clean(series(K, 'l_ank')), clean(series(K, 'r_ank')));
        len = dist(hipMid, kn);
        var off = smooth(kn.map(function (k, i) { return k[0] - an[i][0]; }));
        var md = pct(off, 50);
        cue = off.map(function (v) { return isFinite(v) ? -Math.sign(v - md) * flip : 0; });
      }
      var w = smooth(dist(A, B).map(function (v, i) { return v / len[i]; }));
      var w0 = pct(w, 95);
      var mag = w.map(function (v) { return deg(Math.acos(Math.max(0, Math.min(1, v / w0)))); });
      a = signBySegments(mag, cue, rule.firstSide);
      iL = argmax(a); iR = argmin(a);
      out.left = a[iL]; out.right = -a[iR];
      out.labels = ['左轉', '右轉'];
      out.extra = [];
    } else if (rule.kind === 'pshift') {
      var an2 = mid(clean(series(K, 'l_ank')), clean(series(K, 'r_ank')));
      a = smooth(tiltFromVertical(an2, hipMid).map(function (v) { return v * flip; }));
      // tiltFromVertical 正 = 上端往畫面左；正面拍畫面左 = 受測者右
      var hw = dist(hp[0], hp[1]);
      var pc = smooth(hipMid.map(function (h, i) { return (h[0] - an2[i][0]) / hw[i] * 100 * -flip; }));
      iL = argmax(a); iR = argmin(a);
      out.left = a[iL]; out.right = -a[iR];
      out.labels = ['向左移', '向右移'];
      out.extra = [['向左移（髖寬 %）', Math.round(pc[iL]) + '%'], ['向右移（髖寬 %）', Math.round(-pc[iR]) + '%']];
    } else if (rule.kind === 'abd') {
      var el = lrByX(clean(series(K, 'l_elb')), clean(series(K, 'r_elb')));
      var up = shMid.map(function (s, i) { return [s[0] - hipMid[i][0], s[1] - hipMid[i][1]]; });
      var arm = function (S, E) {
        return smooth(S.map(function (s, i) {
          var v = [E[i][0] - s[0], E[i][1] - s[1]], u = up[i];
          var c = (v[0] * -u[0] + v[1] * -u[1]) / (Math.hypot(v[0], v[1]) * Math.hypot(u[0], u[1]));
          return deg(Math.acos(Math.max(-1, Math.min(1, c))));
        }));
      };
      var imgL = arm(sh[0], el[0]), imgR = arm(sh[1], el[1]);
      var pl = flip === 1 ? imgL : imgR, pr = flip === 1 ? imgR : imgL;
      iL = argmax(pl); iR = argmax(pr);
      out.left = pl[iL]; out.right = pr[iR];
      out.labels = ['左肩外展', '右肩外展'];
      out.extra = [];
      a = pl.map(function (v, i) { return v - pr[i]; });
    }
    out.series = a; out.iL = iL; out.iR = iR;
    out.diff = Math.abs(out.left - out.right);
    // 判讀
    var level, text;
    if (out.diff <= rule.diffOk) { level = 'ok'; text = '左右大致對稱'; }
    else if (out.diff <= rule.diffWarn) { level = 'mild'; text = '輕微不對稱：' + (out.left < out.right ? '左' : '右') + '側較少'; }
    else { level = 'warn'; text = '明顯不對稱：' + (out.left < out.right ? '左' : '右') + '側較少'; }
    if (rule.std) {
      var low = [];
      if (out.left < rule.std) low.push('左'); if (out.right < rule.std) low.push('右');
      if (low.length) { text += '；' + low.join('、') + '側未達標準 ' + rule.std + '°'; if (level === 'ok') level = 'mild'; }
    }
    if (rule.note) out.extra = (out.extra || []).concat([['注意', rule.note]]);
    out.level = level; out.verdict = text;
    out.left = r1(out.left); out.right = r1(out.right); out.diff = r1(out.diff);
    out.interp = interpret(testId, out, rule);
    out.score = scoreOf(out, rule);
    return out;
  }

  // ---------- 截圖：在最大角度那一格畫骨架 ----------
  var PROF_S = [0, 0.19, 0.39, 0.61, 0.82, 1], PROF_V = [0, 0.56, 0.89, 1, 0.75, 0], K_CURVE = 0.317;
  function interp(x, xs, ys) { for (var i = 1; i < xs.length; i++) if (x <= xs[i]) return ys[i - 1] + (ys[i] - ys[i - 1]) * (x - xs[i - 1]) / (xs[i] - xs[i - 1]); return ys[ys.length - 1]; }
  function spineCurve(b, tp) { // 教練標註校正過的側彎脊椎曲線樣板
    var v = [tp[0] - b[0], tp[1] - b[1]], L = Math.hypot(v[0], v[1]);
    var al = deg(Math.atan2(-v[0], -v[1])), u = [v[0] / L, v[1] / L], nrm = [-u[1], u[0]];
    var side = al > 0 ? 1 : -1; if (nrm[0] * side < 0) nrm = [-nrm[0], -nrm[1]];
    var pts = [];
    for (var i = 0; i <= 20; i++) {
      var s = i / 20, h = K_CURVE * Math.abs(al) * Math.PI / 180 * L * interp(s, PROF_S, PROF_V);
      pts.push([b[0] + v[0] * s + nrm[0] * h, b[1] + v[1] * s + nrm[1] * h]);
    }
    return pts;
  }
  async function snapshot(video, kp, label, value, testId) {
    var W = video.videoWidth, H = video.videoHeight, sc = 540 / W;
    var c = document.createElement('canvas'); c.width = 540; c.height = Math.round(H * sc);
    var g = c.getContext('2d'); g.drawImage(video, 0, 0, c.width, c.height);
    var P = function (n) { var p = kp[IDX[n]]; return p[2] > MIN_SCORE ? [p[0] * sc, p[1] * sc] : null; };
    var bones = [['l_sh', 'r_sh'], ['l_hip', 'r_hip'], ['l_sh', 'l_hip'], ['r_sh', 'r_hip'], ['l_sh', 'l_elb'], ['l_elb', 'l_wri'], ['r_sh', 'r_elb'], ['r_elb', 'r_wri'],
      ['l_hip', 'l_knee'], ['l_knee', 'l_ank'], ['r_hip', 'r_knee'], ['r_knee', 'r_ank']];
    g.lineWidth = 4; g.strokeStyle = 'rgba(243,237,227,0.9)';
    bones.forEach(function (bn) { var a = P(bn[0]), b = P(bn[1]); if (a && b) { g.beginPath(); g.moveTo(a[0], a[1]); g.lineTo(b[0], b[1]); g.stroke(); } });
    var ls = P('l_sh'), rs = P('r_sh'), lh = P('l_hip'), rh = P('r_hip');
    if (ls && rs && lh && rh && RULES[testId].view === 'back' && testId !== 'test-abd') {
      var top = [(ls[0] + rs[0]) / 2, (ls[1] + rs[1]) / 2], base = [(lh[0] + rh[0]) / 2, (lh[1] + rh[1]) / 2];
      if (testId === 'test-sidebend') {
        var cp = spineCurve(base, top); g.strokeStyle = '#DC3C3C'; g.lineWidth = 5; g.beginPath();
        cp.forEach(function (p, i) { if (i) g.lineTo(p[0], p[1]); else g.moveTo(p[0], p[1]); }); g.stroke();
        g.strokeStyle = '#FFC94A'; g.lineWidth = 4; g.beginPath(); g.moveTo(base[0], base[1]); g.lineTo(top[0], top[1]); g.stroke();
      } else {
        g.strokeStyle = '#DC3C3C'; g.lineWidth = 5; g.beginPath(); g.moveTo(base[0], base[1]); g.lineTo(top[0], top[1]); g.stroke();
      }
    }
    kp.forEach(function (p, i) { if (i >= 5 && p[2] > MIN_SCORE) { g.fillStyle = '#6B1E2A'; g.strokeStyle = '#F3EDE3'; g.lineWidth = 2; g.beginPath(); g.arc(p[0] * sc, p[1] * sc, 6, 0, 7); g.fill(); g.stroke(); } });
    g.fillStyle = 'rgba(30,10,14,0.78)'; g.fillRect(0, c.height - 64, c.width, 64);
    g.fillStyle = '#FFC94A'; g.font = '700 30px "Noto Sans TC", sans-serif'; g.fillText(label + ' ' + Math.round(value) + '°', 18, c.height - 22);
    return c.toDataURL('image/jpeg', 0.82);
  }

  // ---------- 主流程 ----------
  async function analyze(src, testId, opt) {
    opt = opt || {};
    var prog = opt.onProgress || function () {};
    if (!RULES[testId]) throw new Error('沒有這個測試的算法：' + testId);
    prog(0.02, '載入分析模型…');
    var model = await loadModel(opt);
    var video = document.createElement('video');
    video.muted = true; video.playsInline = true; video.setAttribute('playsinline', ''); video.preload = 'auto'; video.crossOrigin = 'anonymous';
    video.src = src;
    await new Promise(function (res, rej) { video.onloadedmetadata = res; video.onerror = function () { rej(new Error('影片讀不到')); }; });
    if (video.readyState < 2) await new Promise(function (res) { video.onloadeddata = res; setTimeout(res, 2000); });
    // iPhone Safari：影片沒播過一次，暫停狀態下跳格不會更新畫面，所以先靜音播一下再暫停
    try { await video.play(); } catch (e) {}
    video.pause();
    var W = video.videoWidth, H = video.videoHeight, dur = video.duration;
    if (!isFinite(dur) || dur <= 0) throw new Error('影片長度讀不到');
    var canvas = document.createElement('canvas'); canvas.width = SIZE; canvas.height = SIZE;
    var ctx = canvas.getContext('2d', { willReadFrequently: true });
    var n = Math.max(10, Math.floor(dur * (opt.fps || FPS))), K = [], t = [];
    var crop = cropFrom([], W, H);
    for (var i = 0; i < n; i++) {
      var ti = Math.min(dur - 0.05, (i + 0.5) * dur / n);
      await seek(video, ti);
      var kp = runFrame(model, canvas, ctx, video, crop);
      var kp2 = opt.passes === 1 && i > 0 ? kp : runFrame(model, canvas, ctx, video, cropFrom(kp, W, H));   // 放大再跑一次，提高準度
      K.push(kp2); t.push(ti); crop = cropFrom(kp2, W, H);
      if (i % 3 === 0) prog(0.05 + 0.85 * i / n, '分析中 ' + Math.round(100 * i / n) + '%');
      if (i % 5 === 0) await new Promise(function (r) { setTimeout(r, 0); });
    }
    prog(0.92, '計算角度…');
    var res = compute(K, t, testId);
    await seek(video, t[res.iL]); res.snapL = await snapshot(video, K[res.iL], res.labels[0], res.left, testId);
    await seek(video, t[res.iR]); res.snapR = await snapshot(video, K[res.iR], res.labels[1], res.right, testId);
    res.keypoints = K;
    video.removeAttribute('src'); video.load();
    prog(1, '完成');
    return res;
  }

  // ===== 骨盆前後傾（側面拍）：學員點褲頭前、後兩點，網頁追蹤兩點算褲頭連線角度 =====
  // 角度 = 褲頭「後→前」連線與水平線的夾角；正 = 前面褲頭比較低（往前傾），0 ≈ 水平（後傾到位）
  var TW = 360, PATCH = 12, SEARCH = 22;
  function grayFrame(video, ctx, W, H) {
    ctx.drawImage(video, 0, 0, W, H);
    var d = ctx.getImageData(0, 0, W, H).data, g = new Float32Array(W * H);
    for (var i = 0, j = 0; i < g.length; i++, j += 4) g[i] = 0.299 * d[j] + 0.587 * d[j + 1] + 0.114 * d[j + 2];
    return g;
  }
  function patchAt(g, W, H, x, y) {
    var p = new Float32Array((2 * PATCH + 1) * (2 * PATCH + 1)), k = 0;
    for (var dy = -PATCH; dy <= PATCH; dy++) for (var dx = -PATCH; dx <= PATCH; dx++) {
      var xx = Math.min(W - 1, Math.max(0, Math.round(x + dx))), yy = Math.min(H - 1, Math.max(0, Math.round(y + dy)));
      p[k++] = g[yy * W + xx];
    }
    return p;
  }
  function track(g, W, H, pt, t0, tPrev) {
    var best = Infinity, bx = pt[0], by = pt[1];
    for (var oy = -SEARCH; oy <= SEARCH; oy++) for (var ox = -SEARCH; ox <= SEARCH; ox++) {
      var cx = Math.round(pt[0] + ox), cy = Math.round(pt[1] + oy), sad = 0, k = 0;
      if (cx < PATCH || cy < PATCH || cx >= W - PATCH || cy >= H - PATCH) continue;
      for (var dy = -PATCH; dy <= PATCH; dy++) {
        var row = (cy + dy) * W;
        for (var dx = -PATCH; dx <= PATCH; dx++, k++) {
          var v = g[row + cx + dx];
          sad += Math.abs(v - t0[k]) + Math.abs(v - tPrev[k]);
        }
        if (sad >= best) break;
      }
      if (sad < best) { best = sad; bx = cx; by = cy; }
    }
    return [bx, by];
  }
  async function grabFrame(src, t) {
    var v = document.createElement('video'); v.muted = true; v.playsInline = true; v.setAttribute('playsinline', ''); v.preload = 'auto'; v.src = src;
    await new Promise(function (res, rej) { v.onloadedmetadata = res; v.onerror = function () { rej(new Error('影片讀不到')); }; });
    if (v.readyState < 2) await new Promise(function (res) { v.onloadeddata = res; setTimeout(res, 2000); });
    try { await v.play(); } catch (e) {} v.pause();
    await seek(v, Math.min(v.duration - 0.05, t || 0.3));
    var c = document.createElement('canvas'); c.width = 540; c.height = Math.round(540 * v.videoHeight / v.videoWidth);
    c.getContext('2d').drawImage(v, 0, 0, c.width, c.height);
    var out = { url: c.toDataURL('image/jpeg', 0.85), t: v.currentTime, aspect: v.videoHeight / v.videoWidth };
    v.removeAttribute('src'); v.load();
    return out;
  }
  // 骨盆後傾＝髖伸，前傾＝髖屈（教練定義）。做不出後傾：練髖伸肌向心＋髖屈肌離心；做不出前傾：相反。
  function tiltGroups(problem, sideName) {
    var g = [], A = function (n) { return sideName + actionText(n); };
    if (problem === 'post' || problem === 'both') {
      g.push({ title: sideName + '後傾不到位：建議練髖伸肌向心', items: [A('髖伸展')] });
      g.push({ title: sideName + '後傾不到位：建議練髖屈肌離心（被拉長、可能太緊）', items: [A('髖屈曲')] });
    }
    if (problem === 'ant' || problem === 'both') {
      g.push({ title: sideName + '前傾幅度不足：建議練髖屈肌向心', items: [A('髖屈曲')] });
      g.push({ title: sideName + '前傾幅度不足：建議練髖伸肌離心（被拉長、可能太緊）', items: [A('髖伸展')] });
    }
    return g;
  }
  var TILT_RULE = { postOk: 10, rangeOk: 12 };   // 後傾到位：褲頭角度 ≤ 10°；前後傾活動範圍 ≥ 12°（依教練示範影片校正的預設，教練可改）
  async function analyzeTilt(src, pts, opt) {
    opt = opt || {}; var prog = opt.onProgress || function () {};
    prog(0.03, '讀取影片…');
    var video = document.createElement('video');
    video.muted = true; video.playsInline = true; video.setAttribute('playsinline', ''); video.preload = 'auto'; video.src = src;
    await new Promise(function (res, rej) { video.onloadedmetadata = res; video.onerror = function () { rej(new Error('影片讀不到')); }; });
    if (video.readyState < 2) await new Promise(function (res) { video.onloadeddata = res; setTimeout(res, 2000); });
    try { await video.play(); } catch (e) {} video.pause();
    var W = TW, H = Math.round(TW * video.videoHeight / video.videoWidth), dur = video.duration;
    var c = document.createElement('canvas'); c.width = W; c.height = H; var ctx = c.getContext('2d', { willReadFrequently: true });
    var t0 = Math.max(0, Math.min(dur - 0.05, pts.t || 0.3));
    await seek(video, t0);
    var g = grayFrame(video, ctx, W, H);
    var P = [[pts.front[0] * W, pts.front[1] * H], [pts.back[0] * W, pts.back[1] * H]];
    var T0 = P.map(function (p) { return patchAt(g, W, H, p[0], p[1]); }), TP = T0.slice();
    // 從點選那一格往後、再往前追蹤
    var step = 1 / (opt.fps || FPS), times = [];
    for (var tt = t0; tt < dur - 0.05; tt += step) times.push(tt);
    var back = []; for (tt = t0 - step; tt > 0.05; tt -= step) back.push(tt);
    var rec = {};
    var runDir = async function (list, base) {
      var cur = base.map(function (p) { return p.slice(); }), tp = T0.slice();
      for (var i = 0; i < list.length; i++) {
        await seek(video, list[i]);
        var gg = grayFrame(video, ctx, W, H);
        cur = cur.map(function (p, k) { return track(gg, W, H, p, T0[k], tp[k]); });
        tp = cur.map(function (p) { return patchAt(gg, W, H, p[0], p[1]); });
        rec[list[i].toFixed(3)] = cur.map(function (p) { return p.slice(); });
        if (i % 4 === 0) { prog(0.05 + 0.85 * (Object.keys(rec).length / (times.length + back.length)), '追蹤褲頭 ' + Math.round(100 * Object.keys(rec).length / (times.length + back.length)) + '%'); await new Promise(function (r) { setTimeout(r, 0); }); }
      }
    };
    rec[t0.toFixed(3)] = P.map(function (p) { return p.slice(); });
    await runDir(times.slice(1), P);
    await runDir(back, P);
    var keys = Object.keys(rec).map(Number).sort(function (a, b) { return a - b; });
    var ang = keys.map(function (k) {
      var f = rec[k.toFixed(3)][0], b = rec[k.toFixed(3)][1];
      return deg(Math.atan2(f[1] - b[1], Math.abs(f[0] - b[0])));
    });
    var sm = smooth(ang);
    // 去掉頭尾各 0.4 秒（開始錄、按停止時人和手機在動），極值取第 97／3 百分位，避免單格追蹤跑掉
    var dur2 = keys[keys.length - 1];
    var ok = keys.map(function (k) { return k > 0.4 && k < dur2 - 0.4; });
    var core = sm.filter(function (v, i) { return ok[i]; });
    if (core.length < 10) { core = sm; ok = sm.map(function () { return true; }); }
    var ant = pct(core, 97), post = pct(core, 3), range = ant - post;
    var near = function (target) { var bi = -1, bd = Infinity; sm.forEach(function (v, i) { if (ok[i] && Math.abs(v - target) < bd) { bd = Math.abs(v - target); bi = i; } }); return bi; };
    var iA = near(ant), iP = near(post);
    var postOk = post <= TILT_RULE.postOk, rangeOk = range >= TILT_RULE.rangeOk;
    var score = postOk && rangeOk ? 5 : (postOk || rangeOk) ? 4 : (range >= 10 ? 3 : 2);
    var problem = !postOk && !rangeOk ? 'both' : !postOk ? 'post' : !rangeOk ? 'ant' : null;
    var groups = tiltGroups(problem, '');
    var summary = (postOk ? '後傾時褲頭接近水平（' + r1(post) + '°），後傾到位。' : '後傾時褲頭還有 ' + r1(post) + '°，沒有接近水平，後傾不到位。') +
      (rangeOk ? '前後傾活動範圍 ' + r1(range) + '°，足夠。' : '前後傾活動範圍只有 ' + r1(range) + '°（建議 ≥ ' + TILT_RULE.rangeOk + '°），前傾時前面褲頭掉得不夠。');
    var focus = problem === 'post' ? '後傾不到位' : problem === 'ant' ? '前傾幅度不足' : problem === 'both' ? '前後傾都不足' : '';
    var res = {
      testId: 'test-pelvis-tilt', labels: ['前傾端', '後傾端'], left: r1(ant), right: r1(post), diff: r1(range), diffLabel: '活動範圍',
      level: problem ? (problem === 'both' ? 'warn' : 'mild') : 'ok', verdict: problem ? focus : '前後傾都做得到', score: score,
      extra: [['褲頭角度', '正值 = 前面褲頭比較低；0° = 水平']],
      interp: { summary: summary, groups: groups, sides: problem ? ['P'] : [], worse: null, focus: focus, problem: problem,
        chain: '', note: '骨盆後傾＝髖伸，骨盆前傾＝髖屈。' },
      post: r1(post), ant: r1(ant), range: r1(range), problem: problem,
      t: keys, series: sm
    };
    // 截圖：前傾端、後傾端
    var snap = async function (k, label, val) {
      await seek(video, keys[k]);
      var sc = 540 / video.videoWidth, cc = document.createElement('canvas'); cc.width = 540; cc.height = Math.round(video.videoHeight * sc);
      var q = cc.getContext('2d'); q.drawImage(video, 0, 0, cc.width, cc.height);
      var pp = rec[keys[k].toFixed(3)].map(function (p) { return [p[0] / W * cc.width, p[1] / H * cc.height]; });
      q.strokeStyle = '#FFC94A'; q.lineWidth = 5; q.beginPath(); q.moveTo(pp[1][0], pp[1][1]); q.lineTo(pp[0][0], pp[0][1]); q.stroke();
      q.strokeStyle = 'rgba(243,237,227,0.8)'; q.lineWidth = 2; q.setLineDash([8, 6]); q.beginPath(); q.moveTo(pp[1][0], pp[1][1]); q.lineTo(pp[0][0], pp[1][1]); q.stroke(); q.setLineDash([]);
      pp.forEach(function (p) { q.fillStyle = '#6B1E2A'; q.strokeStyle = '#F3EDE3'; q.lineWidth = 3; q.beginPath(); q.arc(p[0], p[1], 9, 0, 7); q.fill(); q.stroke(); });
      q.fillStyle = 'rgba(30,10,14,0.78)'; q.fillRect(0, cc.height - 64, cc.width, 64);
      q.fillStyle = '#FFC94A'; q.font = '700 30px "Noto Sans TC", sans-serif'; q.fillText(label + ' ' + Math.round(val) + '°', 18, cc.height - 22);
      return cc.toDataURL('image/jpeg', 0.82);
    };
    prog(0.93, '產生截圖…');
    res.snapL = await snap(iA, '前傾端', ant); res.snapR = await snap(iP, '後傾端', post);
    video.removeAttribute('src'); video.load();
    prog(1, '完成');
    return res;
  }

  // 合併左右兩側的骨盆前後傾結果（R、L 為 analyzeTilt 的結果，可缺一側）
  var TILT_DIFF = 4;   // 左右差超過 4° 視為不對稱（預設，教練可改）
  function combineTilt(R, L) {
    var sides = { R: R, L: L }, groups = [], parts = [], probs = {};
    ['R', 'L'].forEach(function (k) {
      var x = sides[k]; if (!x) return;
      var nm = CN[k] + '側';
      parts.push(nm + '：後傾端 ' + x.post + '°、前傾端 ' + x.ant + '°、活動範圍 ' + x.range + '°' + (x.problem ? '（' + x.verdict + '）' : '（前後傾都做得到）'));
      if (x.problem) probs[k] = x.problem;
    });
    var asym = '';
    if (R && L) {
      // 兩側都過門檻時，再比較左右：後傾端比較高的一側後傾較差；前傾端比較低的一側前傾較差
      if (Math.abs(R.post - L.post) > TILT_DIFF) {
        var kp = R.post > L.post ? 'R' : 'L';
        probs[kp] = probs[kp] === 'ant' || probs[kp] === 'both' ? 'both' : (probs[kp] || 'post');
        asym += CN[kp] + '側後傾比另一側少 ' + r1(Math.abs(R.post - L.post)) + '°。';
      }
      if (Math.abs(R.ant - L.ant) > TILT_DIFF) {
        var ka = R.ant < L.ant ? 'R' : 'L';
        probs[ka] = probs[ka] === 'post' || probs[ka] === 'both' ? 'both' : (probs[ka] || 'ant');
        asym += CN[ka] + '側前傾比另一側少 ' + r1(Math.abs(R.ant - L.ant)) + '°。';
      }
    }
    Object.keys(probs).forEach(function (k) { groups = groups.concat(tiltGroups(probs[k], CN[k] + '側 ')); });
    var pk = Object.keys(probs);
    var score = Math.min(R ? R.score : 5, L ? L.score : 5);
    if (asym && score > 4) score = 4;
    var focus = pk.map(function (k) { return CN[k] + '側' + (probs[k] === 'post' ? '後傾不到位' : probs[k] === 'ant' ? '前傾不足' : '前後傾都不足'); }).join('、');
    var summary = parts.join('。') + '。' + (asym || (R && L ? '左右大致對稱。' : '還差另一側沒拍，兩側都拍才能比較左右。'));
    return {
      testId: 'test-pelvis-tilt', labels: ['左側活動範圍', '右側活動範圍'],
      left: L ? L.range : '—', right: R ? R.range : '—', diff: R && L ? r1(Math.abs(R.range - L.range)) : '—', diffLabel: '左右差',
      level: pk.length ? (pk.length > 1 || asym ? 'warn' : 'mild') : 'ok', verdict: pk.length ? focus : (R && L ? '前後傾都做得到、左右對稱' : '這一側前後傾都做得到（另一側還沒拍）'),
      score: score, extra: [['褲頭角度', '正值 = 前面褲頭比較低；0° = 水平']],
      snapL: L ? L.snapR : '', snapR: R ? R.snapR : '',
      interp: { summary: summary, groups: groups, sides: pk, problems: probs, worse: null, focus: focus, chain: '', note: '骨盆後傾＝髖伸，骨盆前傾＝髖屈；兩側分開拍，因為可能只有一側骨盆前傾。' }
    };
  }

  window.IsaacPose = { analyze: analyze, analyzeTilt: analyzeTilt, combineTilt: combineTilt, grabFrame: grabFrame, tiltRule: TILT_RULE, compute: compute, interpret: interpret, scoreOf: scoreOf, muscleRules: MUSCLE_RULES, rules: RULES, version: '2026-12-02' };
})();
