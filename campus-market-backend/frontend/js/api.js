
(function () {
  'use strict';

  // 前端由后端同源托管：接口一律走当前域名，手机/公网访问都不会指向访客本机。
  const API_BASE = (window.CAMPUS_API_BASE != null) ? window.CAMPUS_API_BASE : '';

  /* 实时通道地址：默认与页面同源；配了 CAMPUS_API_BASE（前后端分端口/分域名）
     时必须跟着 API_BASE 走，否则 WS 还在连「前端这个 host」，聊天只能靠 10 秒轮询兜底。

     约定 CAMPUS_API_BASE 只写 origin（http://host:8000）；万一有人写成
     http://host:8000/api，这里把结尾的 /api 去掉，否则拼出 /api/api/ws。
     也接受协议相对写法 //host:8000（部署页常这么注入）：fetch 认，但
     WebSocket 构造器只收绝对 ws:// / wss://，必须按页面协议补全。 */
  function wsUrl(path) {
    let base = API_BASE;
    if (!base) {
      const proto = location.protocol === 'https:' ? 'wss://' : 'ws://';
      return proto + location.host + path;
    }
    base = String(base).replace(/\/+$/, '').replace(/\/api$/i, '');
    if (/^\/\//.test(base)) {
      base = (location.protocol === 'https:' ? 'wss:' : 'ws:') + base;
    } else if (!/^wss?:\/\//i.test(base)) {
      base = base.replace(/^http/i, 'ws');
    }
    return base + path;
  }

  /* 路径参数一律编码：id 里混进 / 或 ? 会把请求打到别的路由上 */
  function seg(v) {
    return encodeURIComponent(String(v));
  }

  /* 401 统一处理：清本地会话 + 广播事件，让外壳把用户送回登录页。 */
  function onUnauthorized() {
    try {
      const S = window.Store;
      if (S && S.state && S.state.session) {
        S.state.session.userId = null;
        S.state.session.expiresAt = 0;
      }
    } catch (e) { /* Store 还没加载完也要能广播 */ }
    try {
      window.dispatchEvent(new CustomEvent('campus:unauthorized'));
    } catch (e) { /* 老浏览器没有 CustomEvent 就只清状态 */ }
  }

  /* 把对象拼成查询串，空值自动丢掉，避免 ?cat=&min= 这种脏参数 */
  function qs(obj) {
    const parts = [];
    Object.keys(obj || {}).forEach((k) => {
      const v = obj[k];
      if (v === undefined || v === null || v === '') return;
      parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(v));
    });
    return parts.join('&');
  }

  /* 超时按请求传：普通接口 15 秒，AI 30 秒（后端 20 秒 + 网络余量），前端不能比后端短。 */
const DEFAULT_TIMEOUT = 15000;

/* 数仓页那几个接口背后是 Hive 大表聚合：15 秒不够，
   前端先超时会让用户以为「数仓挂了」，实际后端还在算。单列一档 45 秒。 */
const DW_TIMEOUT = 45000;

async function request(method, path, data, opt) {
    const opts = {
      method,
      credentials: 'include',
      headers: { 'Accept': 'application/json' }
    };
    if (data !== undefined) {
      opts.headers['Content-Type'] = 'application/json';
      opts.body = JSON.stringify(data);
    }
    const timeout = (opt && opt.timeout) || DEFAULT_TIMEOUT;
    const ctrl = (typeof AbortController !== 'undefined') ? new AbortController() : null;
    if (ctrl) { opts.signal = ctrl.signal; }
    let res, body, timedOut = false, parseFail = false;
    // 一律带超时：计时器罩到「读完 body」为止，响应头回来但 body 卡住也能中断。
    const timer = setTimeout(() => { timedOut = true; if (ctrl) ctrl.abort(); }, timeout);
    try {
      if (ctrl) {
        res = await fetch(API_BASE + path, opts);
      } else {
        // 无 AbortController 的老内核用 Promise.race 兜底，超时直接 reject 成 AbortError。
        let raceId = null;
        const guard = new Promise((_, rej) => {
          raceId = setTimeout(() => {
            timedOut = true;
            rej(Object.assign(new Error('abort'), { name: 'AbortError' }));
          }, timeout);
        });
        guard.catch(() => {});
        try {
          res = await Promise.race([fetch(API_BASE + path, opts), guard]);
        } finally {
          clearTimeout(raceId);
        }
      }
      try {
        body = await res.json();
      } catch (e) {
        parseFail = true;      // 非 JSON（HTML 错误页 / 空响应），下面按状态码兜底
        body = {};
      }
    } catch (e) {
      // 端口不写死：页面跟后端同源部署时端口就是 location.port，
      // 写「8000」只会让用户在 3001 上看到一句错误提示
      if (timedOut || (e && e.name === 'AbortError')) {
        throw new Error('请求超时（' + Math.round(timeout / 1000) +
          ' 秒无响应），后端可能卡住或没启动');
      }
      throw new Error('无法连接后端服务，请确认后端已启动（当前页面同源地址 ' +
        (window.location.origin || API_BASE) + '）');
    } finally {
      clearTimeout(timer);
    }
    // 401 最先处理：后端此时可能返回 HTML 错误页，先走 parseFail 会让会话一直不清。
    if (res.status === 401) {
      onUnauthorized();
      const m401 = (body && (body.detail || body.msg)) || '登录已失效，请重新登录';
      const err401 = new Error(typeof m401 === 'string' ? m401 : JSON.stringify(m401));
      err401.status = 401;
      throw err401;
    }
    if (parseFail && !res.ok) throw new Error('服务返回异常（HTTP ' + res.status + '）');
    if (!res.ok) {
      // 登录接口自己处理口令错误（返回 200 + ok:false），这里的非 401 一般是参数/权限问题
      const msg = (body && (body.detail || body.msg)) || ('请求失败（HTTP ' + res.status + '）');
      const err = new Error(typeof msg === 'string' ? msg : JSON.stringify(msg));
      err.status = res.status;
      throw err;
    }
    return body;
  }

  const Api = {
    base: API_BASE,
    wsUrl: wsUrl,
    get: (p, opt) => request('GET', p, undefined, opt),
    post: (p, d) => request('POST', p, d === undefined ? {} : d),
    put: (p, d) => request('PUT', p, d === undefined ? {} : d),
    del: (p) => request('DELETE', p),

    bootstrap: () => request('GET', '/api/bootstrap'),
    // 写操作后的轻量刷新：只拉私有数据，不重拉全量商品/用户
    bootstrapLight: () => request('GET', '/api/bootstrap?light=1'),
    // 首页 7 个分类分区（每类最新 N 件 + 该类在售总数）
    itemBlocks: (limit) => request('GET', '/api/items/blocks?limit=' + (limit || 6)),
    // 商品列表后端分页：{rows,total,pages,page}
    itemsPage: (params) => request('GET', '/api/items?' + qs(params)),
    // 订单列表后端分页：scope=bought|sold|admin
    ordersPage: (params) => request('GET', '/api/orders/page?' + qs(params)),
    me: () => request('GET', '/api/auth/me'),
    login: (phone, password) => request('POST', '/api/auth/login', { phone, password }),
    register: (payload) => request('POST', '/api/auth/register', payload),
    logout: () => request('POST', '/api/auth/logout'),
    updateProfile: (payload) => request('PUT', '/api/auth/profile', payload),
    changePassword: (old, next) => request('PUT', '/api/auth/password', { old, next }),

    items: (params) => request('GET', '/api/items' + (params ? '?' + (typeof params === 'string' ? params : qs(params)) : '')),
    item: (id) => request('GET', '/api/items/' + seg(id)),
    publish: (payload) => request('POST', '/api/items', payload),
    updateItem: (id, payload) => request('PUT', '/api/items/' + seg(id), payload),
    removeItem: (id) => request('DELETE', '/api/items/' + seg(id)),
    setShelf: (id, shelf) => request('PUT', '/api/items/' + seg(id) + '/shelf', { shelf }),
    auditItem: (id, pass, note) => request('PUT', '/api/items/' + seg(id) + '/audit',
      { pass, status: pass ? 'on' : 'rejected', note }),
    viewItem: (id) => request('POST', '/api/items/' + seg(id) + '/view'),
    itemRecommend: (id, n) => request('GET', '/api/items/' + seg(id) + '/recommend?n=' + (n || 4)),
    // 图片先上传换成 /static/uploads/ 路径再随商品提交；格式不符或超 10MB 直接拦，省一次大上行
    uploadBase64: (src) => {
      const s = String(src || '');
      const m = /^data:image\/(png|jpe?g|gif|webp|bmp);base64,([A-Za-z0-9+/=]+)$/.exec(s);
      if (!m) return Promise.reject(new Error('只支持 PNG / JPG / GIF / WEBP / BMP 图片'));
      const bytes = Math.floor(m[2].length * 3 / 4);
      const max = (window.Store && window.Store.imgMax) || 10 * 1024 * 1024;
      if (bytes > max) {
        return Promise.reject(new Error('图片 ' + (bytes / 1048576).toFixed(1) +
          'MB，超过上限 ' + Math.round(max / 1048576) + 'MB，请压缩后再上传'));
      }
      return request('POST', '/api/upload/base64', { src: s });
    },

    toggleFavorite: (itemId) => request('POST', '/api/favorites/toggle', { itemId }),
    favorites: () => request('GET', '/api/favorites'),
    history: () => request('GET', '/api/history'),
    recordView: (itemId) => request('POST', '/api/history', { itemId }),
    clearHistory: () => request('DELETE', '/api/history'),

    orders: (params) => request('GET', '/api/orders' + (params ? '?' + (typeof params === 'string' ? params : qs(params)) : '')),
    createOrder: (itemId, remark) => request('POST', '/api/orders', { itemId, remark }),
    payOrder: (id) => request('POST', '/api/orders/' + seg(id) + '/pay'),
    cancelOrder: (id, reason, by) => request('POST', '/api/orders/' + seg(id) + '/cancel', { reason, by }),
    confirmOrder: (id) => request('POST', '/api/orders/' + seg(id) + '/confirm'),

    comments: (itemId) => request('GET', '/api/items/' + seg(itemId) + '/comments'),
    meComments: () => request('GET', '/api/me/comments'),
    addComment: (itemId, content, mentions, parentId) => request('POST', '/api/comments',
      { itemId, content, mentions, parentId }),
    updateComment: (id, content) => request('PUT', '/api/comments/' + seg(id), { content }),
    removeComment: (id) => request('DELETE', '/api/comments/' + seg(id)),

    announces: () => request('GET', '/api/announces'),
    saveAnnounce: (payload) => request('POST', '/api/announces', payload),
    removeAnnounce: (id) => request('DELETE', '/api/announces/' + seg(id)),

    /* 后台用户列表：服务端分页 + 关键词/状态/角色筛选（bootstrap 那份是脱敏的，手机号为空） */
    adminUsers: (q, page, size, status, role) => {
      const p = new URLSearchParams();
      if (q) p.set('q', q);
      p.set('page', page || 1);
      p.set('page_size', size || 20);
      if (status) p.set('status', status);
      if (role) p.set('role', role);
      return request('GET', '/api/admin/users?' + p.toString());
    },
    adminUserDetail: (id) => request('GET', '/api/admin/users/' + seg(id)),
    resetUserPassword: (id) => request('PUT', '/api/admin/users/' + seg(id) + '/password', {}),
    setUserPower: (id, power) => request('PUT', '/api/admin/users/' + seg(id) + '/power', { power }),
    setUserStatus: (id, status) => request('PUT', '/api/admin/users/' + seg(id) + '/status', { status }),
    removeUser: (id) => request('DELETE', '/api/admin/users/' + seg(id)),

    conversations: () => request('GET', '/api/chats'),
    openConversation: (itemId) => request('POST', '/api/chats/open', { itemId }),
    messages: (convId) => request('GET', '/api/chats/' + seg(convId) + '/messages'),
    sendMessage: (convId, content) => request('POST', '/api/chats/' + seg(convId) + '/messages', { content }),
    markRead: (convId) => request('POST', '/api/chats/' + seg(convId) + '/read'),

    // 后端要等 AI 上游最多 20 秒，前端给 30 秒，别自己先超时
    description: (form) => request('POST', '/api/ai/description', { form }, { timeout: 30000 }),
    // 大屏汇总走的是 Hive 回流表 + 跨库聚合，给 45 秒
    stats: () => request('GET', '/api/stats/dashboard', undefined, { timeout: DW_TIMEOUT }),
    // 商品互动与页面停留：留言热度、收藏转化、页面 PV/UV，读 ADS 回流表
    statsEngagement: () => request('GET', '/api/stats/engagement', undefined, { timeout: DW_TIMEOUT }),

    /* 数仓元数据：概览 / 血缘 / 质量 / 触发装载 */
    dwOverview: () => request('GET', '/api/dw/overview', undefined, { timeout: DW_TIMEOUT }),
    dwLineage: () => request('GET', '/api/dw/lineage', undefined, { timeout: DW_TIMEOUT }),
    dwQuality: (days) => request('GET', '/api/dw/quality?days=' + (days || 30), undefined,
      { timeout: DW_TIMEOUT }),
    dwRun: (payload) => request('POST', '/api/dw/run', payload || {}, { timeout: 60000 }),
    dwRunStatus: () => request('GET', '/api/dw/run/status', undefined, { timeout: 20000 }),
    /* Hadoop/Hive 那套数仓的回流结果（campus_market_dw.ads_*） */
    hiveOverview: () => request('GET', '/api/hive/overview', undefined, { timeout: DW_TIMEOUT }),
    hiveTables: () => request('GET', '/api/hive/tables', undefined, { timeout: DW_TIMEOUT }),
    /* 埋点上报：失败静默，不能因为埋点影响页面 */
    track: (payload) => request('POST', '/api/track', payload).catch(() => {}),

    publicStats: () => request('GET', '/api/stats'),

    /* 数仓反哺：首页热榜读 Hive ADS 回流表，与答辩大屏同一口径 */
    hotBoard: () => request('GET', '/api/hot/board'),
    /* 卖家信任标识：已完成单数 + 在校身份，按商品卡片批量查 */
    sellerTrust: (ids) => request('GET', '/api/trust/sellers?ids=' +
      encodeURIComponent((ids || []).map(String).join(','))),
  };

  window.Api = Api;
})();
