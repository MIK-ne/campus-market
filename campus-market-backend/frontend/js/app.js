
(function () {
  'use strict';

  const { createApp } = Vue;
  const { createRouter, createWebHashHistory } = VueRouter;

  const AppRoot = {
    data() {
      return { q: '', drawer: false };
    },
    computed: {
      user() { return Store.currentUser; },
      isAdmin() { return Store.isAdmin; },
      unread() { return Store.totalUnread; },
      initial() { return this.user ? this.user.nickname.slice(0, 1) : ''; }
    },
    watch: {
      /* 游客打开首页再登录时，mounted 里那次 _openSocket 因为没登录直接返回了，
         靠这个 watch 在登录态出现后补建连接，聊天才不用等 10 秒轮询。
         退出登录（user 变 null）时必须主动关连接：否则 socket 还挂着，
         服务端会话已经删了，前端却仍显示「实时在线」，下次收到 4401 才反应过来。 */
      user(v) { if (v) this._openSocket(); else this._closeSocket(); }
    },
    mounted() {
      /* 兜底轮询：每 10 秒刷新一次私有数据。正常情况下靠 WebSocket 即时刷新，
         这条只是断线/浏览器不支持 WebSocket 时的降级路径。
         页面在后台时暂停，减少无谓请求；用 light 接口避免重拉全量商品。 */
      this._pollTimer = setInterval(() => {
        if (document.hidden || !Store.currentUser) return;
        // 断网期间拉也是失败，等 online 事件回来再补
        if (navigator.onLine === false) return;
        // 长连接活着就不轮询：WS 已经在推，再每 10 秒拉一次只是白烧请求
        if (this._ws && this._ws.readyState === 1) return;
        Store.reload(false);
      }, 10000);
      // api.js 里任何请求拿到 401 都会发这个事件：本地会话已清，这里把页面送回登录页
      this._on401 = () => this._kicked();
      window.addEventListener('campus:unauthorized', this._on401);
      // 网线插回来 / 切回前台时立刻补一次连接，不用等退避到 60 秒
      this._onOnline = () => { this._openSocket(); Store.currentUser && Store.reload(false); };
      window.addEventListener('online', this._onOnline);
      this._openSocket();
    },
    beforeUnmount() {
      if (this._pollTimer) clearInterval(this._pollTimer);
      if (this._heartbeat) clearInterval(this._heartbeat);
      if (this._wsTimer) clearTimeout(this._wsTimer);
      if (this._wsFlush) clearTimeout(this._wsFlush);
      window.removeEventListener('campus:unauthorized', this._on401);
      window.removeEventListener('online', this._onOnline);
      if (this._ws) { this._ws.onclose = null; this._ws.close(); this._ws = null; }
    },
    methods: {
      /* 实时通道：后端 /api/ws 用同一个 session cookie 鉴权。
         收到新消息 → 节流 200ms 后刷一次轻量数据，未读数、会话排序、气泡一起更新。
         断开后 3 秒重连；登录态失效时服务端直接关连接，重连由未登录判断自然止住。 */
      /* 会话失效统一出口：关连接、清状态、回登录页并记住原地址。
         4401（WS 鉴权失败）和各接口 401 走同一套，避免「页面还显示已登录」的假状态。 */
      _kicked() {
        if (this._kickedDone) return;       // 轮询 + WS + 多个请求可能同时触发
        this._kickedDone = true;
        try { Store.state.session.userId = null; Store.state.session.expiresAt = 0; } catch (e) {}
        this._closeSocket();
        const here = this.$route ? this.$route.fullPath : '/';
        if (this.$route && this.$route.path !== '/login') {
          this.$message ? this.$message.warning('登录已失效，请重新登录') : null;
          this.$router.push({ path: '/login', query: { redirect: here } });
        }
        setTimeout(() => { this._kickedDone = false; }, 3000);
      },
      _closeSocket() {
        clearInterval(this._heartbeat);
        clearTimeout(this._wsTimer);
        // 已经排队的那次 200ms 刷新也要撤掉：登出后它还会 Store.reload 一次
        clearTimeout(this._wsFlush);
        if (this._ws) {
          this._ws.onclose = null;   // 主动关闭，别触发重连
          try { this._ws.close(); } catch (e) {}
          this._ws = null;
        }
        this._wsRetry = 0;
      },
      _openSocket() {
        if (!Store.currentUser) return;
        if (this._ws && (this._ws.readyState === 0 || this._ws.readyState === 1)) return;
        // 地址统一由 api.js 推导：分端口/分域名部署时 WS 也要跟着 API_BASE 走
        const url = (window.Api && Api.wsUrl) ? Api.wsUrl('/api/ws')
          : ((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/api/ws');
        let ws;
        try {
          ws = new WebSocket(url);
        } catch (e) { return; }
        this._ws = ws;
        ws.onopen = () => {
          this._wsRetry = 0;                 // 连上就重置退避
          clearInterval(this._heartbeat);
          this._heartbeat = setInterval(() => {
            if (ws.readyState === 1) ws.send('ping');
          }, 30000);
        };
        ws.onmessage = (ev) => {
          let d = null;
          try { d = JSON.parse(ev.data); } catch (e) { return; }
          if (!d || d.type !== 'message') return;
          clearTimeout(this._wsFlush);
          this._wsFlush = setTimeout(() => Store.reload(false), 200);
        };
        ws.onclose = (ev) => {
          clearInterval(this._heartbeat);
          this._ws = null;
          // 4401 会话失效：停止重连，等下一次 401 回登录页；其余按 3s→6s→12s 退避，上限 60s。
          if (ev && ev.code === 4401) { this._kicked(); return; }
          this._wsRetry = Math.min((this._wsRetry || 1) * 2, 20);   // 1,2,4,…→20 次
          const delay = Math.min(3000 * Math.pow(1.6, this._wsRetry - 1), 60000);
          clearTimeout(this._wsTimer);
          this._wsTimer = setTimeout(() => this._openSocket(), delay);
        };
        ws.onerror = () => { try { ws.close(); } catch (e) {} };
      },
      doSearch() {
        const q = this.q.trim();
        this.$router.push({ path: '/', query: q ? { q } : {} });
      },
      go(path) {
        this.drawer = false;
        this.$router.push(path);
      },
      async onCommand(cmd) {
        if (cmd === 'logout') {
          await Store.logout();
          this.$message.success('已退出登录');
          this.$router.push('/');
          return;
        }
        if (cmd === 'mine') { this.$router.push({ path: '/me', query: { tab: 'mine' } }); return; }
        if (cmd === 'favs') { this.$router.push({ path: '/me', query: { tab: 'favs' } }); return; }
        if (cmd === 'orders') { this.$router.push('/orders'); return; }
        if (cmd === 'chat') { this.$router.push('/chat'); return; }
        if (cmd === 'admin') { this.$router.push('/admin'); return; }
        if (cmd === 'publish') { this.$router.push('/publish'); return; }
        this.$router.push('/me');
      }
    },
    template: `
      <div>
        <header class="site-header">
          <div class="container header-inner">
            <router-link to="/" class="logo">
              <span class="logo-mark">集</span>
              <span class="logo-text">
                <b>校园集市</b>
                <span>CAMPUS MARKET</span>
              </span>
            </router-link>

            <nav class="nav">
              <router-link to="/">市场</router-link>
              <!-- 管理员只做审核与运营：发布、订单、消息、个人中心一律不出现 -->
              <template v-if="!isAdmin">
                <router-link to="/publish">发布闲置</router-link>
                <router-link to="/orders">订单</router-link>
                <router-link to="/chat">消息<span v-if="unread" class="nav-badge">{{ unread }}</span></router-link>
                <router-link to="/me">我的</router-link>
              </template>
              <router-link v-if="isAdmin" to="/admin">管理后台</router-link>
            </nav>

            <div class="header-right">
              <div class="hdr-search">
                <el-input v-model="q" placeholder="搜索商品名称或描述" clearable @keyup.enter="doSearch">
                  <template #prefix><span style="color:#8b9a96">🔍</span></template>
                </el-input>
              </div>

              <el-dropdown v-if="user" trigger="click" @command="onCommand">
                <span class="user-chip">
                  <span class="avatar xs" :style="{ background: user.color || '#076653' }">{{ initial }}</span>
                  <span class="uname">{{ user.nickname }}</span>
                  <span style="color:#9aa8a4;font-size:10px">▼</span>
                </span>
                <template #dropdown>
                  <el-dropdown-menu>
                    <template v-if="!isAdmin">
                      <el-dropdown-item command="me">个人中心</el-dropdown-item>
                      <el-dropdown-item command="mine">我的闲置</el-dropdown-item>
                      <el-dropdown-item command="orders">我的订单</el-dropdown-item>
                      <el-dropdown-item command="chat">我的消息</el-dropdown-item>
                      <el-dropdown-item command="favs">我的收藏</el-dropdown-item>
                      <el-dropdown-item command="publish">发布闲置</el-dropdown-item>
                    </template>
                    <el-dropdown-item v-if="isAdmin" command="admin">管理后台</el-dropdown-item>
                    <el-dropdown-item command="logout" divided>退出登录</el-dropdown-item>
                  </el-dropdown-menu>
                </template>
              </el-dropdown>

              <el-button v-else type="primary" style="border-radius:999px" @click="$router.push('/login')">登录 / 注册</el-button>
              <button class="hamburger" @click="drawer = true">☰</button>
            </div>
          </div>
        </header>

        <router-view v-slot="{ Component }">
          <!-- 用 path 而非 fullPath：query 变化不再整页重建，页面内的 watcher 生效，
               保住搜索时的输入焦点和滚动位置 -->
          <component :is="Component" :key="$route.path" />
        </router-view>

        <footer class="site-footer">
          <div class="container">
            <div><b>校园集市 · 校园二手物品信息撮合平台</b></div>
          </div>
        </footer>

        <el-drawer v-model="drawer" size="72%" title="导航">
          <nav class="mobile-nav">
            <a @click="go('/')">市场首页</a>
            <template v-if="!isAdmin">
              <a @click="go('/publish')">发布闲置</a>
              <a @click="go('/orders')">订单中心</a>
              <a @click="go('/chat')">消息中心</a>
              <a @click="go('/me')">个人中心</a>
            </template>
            <a v-if="isAdmin" @click="go('/admin')">管理后台</a>
            <a v-if="!user" @click="go('/login')">登录 / 注册</a>
          </nav>
        </el-drawer>

      </div>
    `
  };

  const routes = [
    { path: '/', name: 'market', component: MarketView },
    { path: '/item/:id', name: 'item', component: ItemView },
    { path: '/notice/:id', name: 'notice', component: NoticeView },
    { path: '/publish', name: 'publish', component: PublishView, meta: { auth: true } },
    { path: '/edit/:id', name: 'edit', component: PublishView, meta: { auth: true } },
    { path: '/me', name: 'me', component: MeView, meta: { auth: true } },
    { path: '/orders', name: 'orders', component: OrdersView, meta: { auth: true } },
    { path: '/chat', name: 'chat', component: ChatView, meta: { auth: true } },
    { path: '/chat/:id', name: 'chat-detail', component: ChatView, meta: { auth: true } },
    { path: '/login', name: 'login', component: LoginView },
    { path: '/admin', name: 'admin', component: AdminView, meta: { auth: true, admin: true } },
    { path: '/:pathMatch(.*)*', redirect: '/' }
  ];

  const router = createRouter({
    history: createWebHashHistory(),
    routes,
    scrollBehavior(to, from, saved) {
      if (saved) return saved;
      return { top: 0 };
    }
  });

  router.beforeEach(async (to) => {
    if (to.meta.auth && !Store.currentUser) {
      return { path: '/login', query: { redirect: to.fullPath } };
    }
    /* 编辑页要按「这件商品归谁」判断，光有登录态不够；商品不在内存里就先补拉一件。 */
    if (to.name === 'edit' && Store.currentUser) {
      const it = await Store.ensureItem(to.params.id);
      if (!it) {
        return { path: '/me', query: { tab: 'mine' } };
      }
      const me = Store.currentUser;
      if (String(it.sellerId) !== String(me.id) && !Store.isAdmin) {
        return { path: '/item/' + encodeURIComponent(to.params.id) };
      }
    }
    if (to.meta.admin && !Store.isAdmin) {
      return { path: '/' };
    }
    /* 管理员只做审核与运营：从地址栏硬闯交易页时拉回后台 */
    if (Store.isAdmin && /^\/(publish|orders|chat|me)(\/|$)/.test(to.path)) {
      return { path: '/admin' };
    }
    return true;
  });

  /* 埋点：页面切换上报 t_shop_event，数仓侧还原成 page/start 日志；
   * 同设备相邻上报间隔超过 30 分钟算新会话。 */
  const Track = {
    deviceId() {
      let id = localStorage.getItem('campus_device_id');
      if (!id) {
        id = 'dev_' + Math.random().toString(36).slice(2, 10) + Date.now().toString(36);
        localStorage.setItem('campus_device_id', id);
      }
      return id;
    },
    sessionId() {
      const KEY = 'campus_session';
      const now = Date.now();
      let s = null;
      try { s = JSON.parse(localStorage.getItem(KEY) || 'null'); } catch (e) { s = null; }
      if (!s || !s.id || now - s.t > 30 * 60 * 1000) {
        s = { id: 'sess_' + Math.random().toString(36).slice(2, 10) + now.toString(36), t: now };
      } else {
        s.t = now;
      }
      localStorage.setItem(KEY, JSON.stringify(s));
      return s.id;
    },
    channel() {
      const ref = document.referrer || '';
      if (!ref) return 'direct';
      if (/baidu|bing|google|sogou|so\.com|search/i.test(ref)) return 'search';
      if (ref.indexOf(location.host) >= 0) return 'direct';
      return 'share';
    },
    pageOf(path) {
      if (!path || path === '/') return 'home';
      const seg = (path.split('/')[1] || 'home').replace(/[^a-z]/gi, '');
      return seg || 'home';
    },
    /* 卸载时用 sendBeacon：普通 fetch 在页面销毁时会被浏览器直接取消，
       最后一条停留时长就白记了。失败再退回 fetch。 */
    beacon(route, stayMs) {
      if (!route || !navigator.sendBeacon) return false;
      const id = route.params && route.params.id ? Number(route.params.id) : null;
      const body = JSON.stringify({
        page_id: this.pageOf(route.path),
        page_name: this.pageOf(route.path),
        referrer: '',
        channel: this.channel(),
        goods_id: (id && !isNaN(id)) ? id : null,
        keyword: route.query && route.query.q ? String(route.query.q).slice(0, 40) : null,
        stay_ms: Math.max(0, Math.min(stayMs || 0, 3600000)),
        device_id: this.deviceId(),
        session_id: this.sessionId(),
        device: 'Web'
      });
      try {
        const base = (window.Api && window.Api.base) ? String(window.Api.base).replace(/\/+$/, '') : '';
        return navigator.sendBeacon(base + '/api/track', new Blob([body], { type: 'application/json' }));
      } catch (e) {
        return false;
      }
    },
    send(route, stayMs, referrer) {
      if (!window.Api || !window.Api.track || !route) return;
      const id = route.params && route.params.id ? Number(route.params.id) : null;
      window.Api.track({
        page_id: this.pageOf(route.path),
        page_name: this.pageOf(route.path),
        referrer: referrer || '',
        channel: this.channel(),
        goods_id: (id && !isNaN(id)) ? id : null,
        keyword: route.query && route.query.q ? String(route.query.q).slice(0, 40) : null,
        stay_ms: Math.max(0, Math.min(stayMs || 0, 3600000)),
        device_id: this.deviceId(),
        session_id: this.sessionId(),
        device: 'Web'
      });
    }
  };

  let _lastRoute = null;
  let _enterAt = Date.now();
  router.afterEach((to, from) => {
    const now = Date.now();
    if (_lastRoute) Track.send(_lastRoute, now - _enterAt, from ? from.path : '');
    _lastRoute = to;
    _enterAt = now;
  });
  const flushLeave = () => {
    if (!_lastRoute) return;
    if (!Track.beacon(_lastRoute, Date.now() - _enterAt)) {
      Track.send(_lastRoute, Date.now() - _enterAt, '');
    }
    _lastRoute = null;
  };
  window.addEventListener('beforeunload', flushLeave);
  window.addEventListener('pagehide', flushLeave);   // iOS/Safari 不触发 beforeunload
  /* 切到后台/切标签页时浏览器不保证触发 beforeunload，
     手机端「按住不动直接切走」会让最后一个页面的停留时长整段丢失。
     这里先补报一次并把计时起点挪到当下，回到前台继续累加，不重复计数。 */
  const flushStay = () => {
    if (!_lastRoute) return;
    const ms = Date.now() - _enterAt;
    if (ms < 1000) return;
    if (!Track.beacon(_lastRoute, ms)) Track.send(_lastRoute, ms, '');
    _enterAt = Date.now();
  };
  document.addEventListener('visibilitychange', () => { if (document.hidden) flushStay(); });

  const app = createApp(AppRoot);
  // 让所有模板都能直接访问数据层（模板里写 Store.xxx）
  app.config.globalProperties.Store = Store;
  const epOpts = (typeof ElementPlusLocaleZhCn !== 'undefined') ? { locale: ElementPlusLocaleZhCn } : {};
  app.use(ElementPlus, epOpts);
  app.component('ItemCard', ItemCard);

  // 先加载后端数据再装路由、再挂载：否则刷新 #/admin 时守卫看到用户还没到，会误踢去登录页。
  // 后端未启动时 Store.init 会降级到本地演示数据。
  Store.init().then(async (r) => {
    app.use(router);            // 用户先到，路由后装
    await router.isReady();     // 等首次导航完成再挂载，避免守卫误判
    Track.send(router.currentRoute.value, 0, '');   // 首屏也算一次浏览
    app.mount('#app');
    if (!r.online) {
      console.warn('当前使用本地演示数据。启动后端后刷新页面即可切换到接口数据。');
    }
  });
})();
