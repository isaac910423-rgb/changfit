/*
 * chang.fit 學員私人檔案（只在 GitHub 公開網站載入；設計畫布沒有這個檔案，相關功能會自動隱藏）
 * 學員用教練給的私人連結（#k=代碼）＋ 4 位數密碼讀寫自己的檔案，不用登入。
 * 代碼與密碼只存在這台裝置（localStorage），資料庫只存雜湊值。
 */
(function () {
  'use strict';
  var cfg = window.CHANGFIT_CONFIG;
  if (!cfg || !window.supabase) return;
  var sb = window.supabase.createClient(cfg.url, cfg.key, { auth: { persistSession: false, autoRefreshToken: false } });
  var LS_T = 'changfit.token', LS_P = 'changfit.pin';
  var store = {
    get: function (k) { try { return localStorage.getItem(k); } catch (e) { return null; } },
    set: function (k, v) { try { localStorage.setItem(k, v); } catch (e) {} },
    del: function (k) { try { localStorage.removeItem(k); } catch (e) {} }
  };
  var m = (location.hash || '').match(/k=([0-9a-f]{32})/i);
  var token = m ? m[1].toLowerCase() : store.get(LS_T);
  if (m) {
    if (store.get(LS_T) && store.get(LS_T) !== token) store.del(LS_P);   // 換了一條新連結：舊密碼作廢
    store.set(LS_T, token);
    try { history.replaceState(null, '', location.pathname + location.search); } catch (e) {}   // 網址列不留代碼，避免截圖外流
  }
  var MSG = {
    invalid_link: '這條連結已經失效，請跟教練拿新的連結。',
    wrong_pin: '密碼不對，請再試一次。',
    locked: '密碼錯太多次，請 15 分鐘後再試。',
    no_consent: '請先同意個資說明。',
    too_large: '資料太大，存不進去。',
    too_many: '今天存太多次了，明天再存。'
  };
  function call(fn, args) {
    return sb.rpc(fn, args).then(function (r) {
      if (r.error) return { error: 'network', message: '連線失敗，請確認網路後再試。' };
      var d = r.data || {};
      if (d.error) return { error: d.error, message: MSG[d.error] || '發生錯誤：' + d.error };
      return d;
    }, function () { return { error: 'network', message: '連線失敗，請確認網路後再試。' }; });
  }
  window.ChangfitCloud = {
    token: token,
    savedPin: function () { return store.get(LS_P); },
    open: function (pin) {
      return call('student_open', { p_token: token, p_pin: pin }).then(function (d) {
        if (!d.error) store.set(LS_P, pin);
        else if (d.error === 'invalid_link') { store.del(LS_T); store.del(LS_P); }
        else if (d.error === 'wrong_pin') store.del(LS_P);
        return d;
      });
    },
    consent: function (pin) { return call('student_consent', { p_token: token, p_pin: pin }); },
    save: function (pin, data) { return call('student_save_assessment', { p_token: token, p_pin: pin, p_data: data }); },
    forget: function () { store.del(LS_T); store.del(LS_P); }
  };
})();
