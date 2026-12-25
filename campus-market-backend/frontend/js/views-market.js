
(function () {
  'use strict';

  /* ---------------- 商品卡片 ---------------- */
  const ItemCard = {
    props: {
      item: { type: Object, required: true },
      showStatus: { type: Boolean, default: false }
    },
    computed: {
      cat() { return Store.cat(this.item.category); },
      seller() { return Store.userById(this.item.sellerId); },
      cover() { return this.item.images && this.item.images.length ? this.item.images[0].src : ''; },
      commentCount() { return typeof this.item.commentCount === 'number' ? this.item.commentCount : Store.commentCount(this.item.id); },
      /* 卖家信任标识：已完成单数 + 在校身份，来自 /api/trust/sellers，未加载到就不显示 */
      trust() { return Store.trustOf(this.item.sellerId); }
    },
    template: `
      <router-link :to="'/item/' + item.id" class="item-card">
        <div class="cover" :style="{ background: 'linear-gradient(135deg,' + cat.g1 + ',' + cat.g2 + ')' }">
          <img v-if="cover" class="cover-img" :src="cover" :alt="item.title">
          <template v-else>
            <span class="cover-emoji">{{ cat.emoji }}</span>
            <span class="cover-caption">{{ cat.label }}</span>
          </template>
          <span class="cond-tag">{{ item.condition }}</span>
          <span v-if="showStatus" class="status-tag" :class="item.status">
            {{ Store.itemStatus[item.status].label }}
          </span>
          <span v-if="item.tradeStatus && item.tradeStatus !== 'available'"
            class="trade-tag" :class="item.tradeStatus">
            {{ Store.tradeStatus[item.tradeStatus].label }}
          </span>
        </div>
        <div class="card-body">
          <div class="card-title">{{ item.title }}</div>
          <div class="price-row">
            <span class="price"><i>¥</i>{{ Store.money(item.price) }}</span>
            <s v-if="item.originPrice" class="origin">¥{{ Store.money(item.originPrice) }}</s>
            <span class="card-cmt">{{ commentCount }} 条留言</span>
          </div>
          <div class="card-meta">
            <span class="seller">{{ seller.nickname }}</span>
            <span class="dot">·</span>
            <span>{{ item.campus }}</span>
            <span class="dot">·</span>
            <span>{{ Store.timeAgo(item.createdAt) }}</span>
          </div>
          <div class="card-trust" v-if="trust && (trust.sold > 0 || trust.verified)">
            <span v-if="trust.verified" class="ct-on">在校认证</span>
            <span v-if="trust.sold > 0" class="ct-sold">已完成 {{ trust.sold }} 单</span>
          </div>
        </div>
      </router-link>
    `
  };

  /* ---------------- 首页 / 搜索结果 ---------------- */
  const MarketView = {
    data() {
      return {
        q: '', category: '', sort: 'latest', min: '', max: '', condition: '', page: 1,
        /* 搜索结果走后端分页：rows/total/pages 来自 /api/items */
        rows: [], total: 0, pages: 1, loading: false
      };
    },
    computed: {
      routeQuery() { return this.$route.query; },
      /* 路由里的筛选条件（不含 page）：改它才重置页码，避免翻页反过来触发重置 */
      filterKey() {
        const q = this.routeQuery;
        return [q.q, q.cat, q.sort, q.min, q.max, q.cond].join('|');
      },
      searching() {
        const q = this.routeQuery;
        return !!(q.q || q.cat || q.sort || q.min || q.max || q.cond);
      },
      blocks() { return Store.categoryBlocks(6); },
      results() { return this.rows; },
      paged() {
        return { rows: this.rows, total: this.total, pages: this.pages, page: this.page };
      },
      latestAnnounce() { return Store.latestAnnounce; },
      /* 热榜：Store.hotBoard 由 /api/hot/board 填充，未加载时模块整块不渲染 */
      hot() { return Store.hotBoard; },
      /* 首页三个数字读后端 /api/stats：游客本地 state.orders 为空，不能用来算成交量 */
      stats() {
        const live = Store.siteStats && (Store.siteStats.value || Store.siteStats);
        return live || Store.stats;
      },
      /* 当前这一页结果里已预订的件数：全站已预订数只与未筛选的首页相关，筛选后必须按行重算 */
      pageReserved() {
        return (this.rows || []).filter((i) => i.tradeStatus === 'reserved').length;
      }
    },
    watch: {
      filterKey() { this.syncFromRoute(); this.load(); },
      /* 只在同一页面里改 hash（/ ?page=3 → ?page=4）不会触发 filterKey，这里单独跟页码 */
      '$route.query.page'(v) {
        const n = Math.max(1, parseInt(v, 10) || 1);
        if (n !== this.page) this.page = n;
      },
      page() { this.load(); }
    },
    async mounted() {
      this.syncFromRoute();
      Store.loadHotBoard();
      await Store.loadBlocks(6);
      await this.load();
      this.warmTrust();
    },
    methods: {
      /* 信任标识按商品卡片批量取：首屏分类块 + 搜索结果里的卖家一次查完，
         漏掉的等翻页时再补（Store 里带缓存，不会重复请求） */
      warmTrust() {
        const ids = [];
        (this.rows || []).forEach((r) => ids.push(r.sellerId));
        (this.blocks || []).forEach((b) => (b.items || []).forEach((r) => ids.push(r.sellerId)));
        if (ids.length) Store.loadSellerTrust(ids);
      },
      /* 页码写回路由：刷新/回退都还能停在同一页 */
      goPage(p) {
        this.page = p;
        const q = Object.assign({}, this.$route.query);
        if (p > 1) q.page = String(p); else delete q.page;
        this.$router.push({ path: '/', query: q });
      },
      /* 搜索结果：筛选条件 + 页码交给后端，前端不再持有全量商品 */
      async load() {
        this.loading = true;
        const q = this.routeQuery;
        try {
          const r = await Store.fetchItems({
            keyword: q.q || '', category: q.cat || '', condition: q.cond || '',
            sort: q.sort || 'latest', min: q.min || '', max: q.max || '',
            page: this.page, pageSize: Store.pageSize
          });
          this.rows = r.rows;
          this.total = r.total;
          this.pages = r.pages;
          if (r.page !== this.page) this.page = r.page;
        } catch (e) {
          console.warn('商品分页加载失败：', e.message);
          this.rows = []; this.total = 0; this.pages = 1;
        } finally {
          this.loading = false;
          this.warmTrust();
        }
      },
      syncFromRoute() {
        const q = this.routeQuery;
        /* 深链 / 刷新带 page 时恢复页码；换筛选条件时由 filterKey 触发、query 里没有 page → 回第 1 页 */
        this.page = Math.max(1, parseInt(q.page, 10) || 1);
        this.q = q.q || '';
        this.category = q.cat || '';
        this.sort = q.sort || 'latest';
        this.min = q.min || '';
        this.max = q.max || '';
        this.condition = q.cond || '';
        this.$nextTick(() => {
          const el = document.querySelector('.result-anchor');
          if (el && (q.cat || q.cond) && !q.q) window.scrollTo({ top: el.offsetTop - 76, behavior: 'smooth' });
        });
      },
      apply(patch) {
        /* 价格区间先在前端校验：非法值不该打到后端换回一个 400 */
        const minV = String(this.min == null ? '' : this.min).trim();
        const maxV = String(this.max == null ? '' : this.max).trim();
        const num = (v) => (/^\d+(\.\d{1,2})?$/.test(v) ? Number(v) : NaN);
        if (minV !== '' && !(num(minV) >= 0)) { this.$message.warning('最低价只能填非负数字，最多两位小数'); return; }
        if (maxV !== '' && !(num(maxV) >= 0)) { this.$message.warning('最高价只能填非负数字，最多两位小数'); return; }
        if (minV !== '' && maxV !== '' && num(minV) > num(maxV)) { this.$message.warning('最低价不能大于最高价'); return; }
        this.min = minV; this.max = maxV;
        const next = {
          q: this.q || undefined,
          cat: this.category || undefined,
          cond: this.condition || undefined,
          sort: this.sort === 'latest' ? undefined : this.sort,
          min: this.min === '' ? undefined : this.min,
          max: this.max === '' ? undefined : this.max
        };
        Object.assign(next, patch || {});
        Object.keys(next).forEach((k) => next[k] === undefined && delete next[k]);
        this.page = 1;
        this.$router.push({ path: '/', query: next });
      },
      reset() {
        this.q = ''; this.category = ''; this.sort = 'latest'; this.min = ''; this.max = ''; this.condition = '';
        this.$router.push({ path: '/' });
      },
      goCategory(key) {
        this.category = key;
        this.apply({ cat: key });
      }
    },
    template: `
      <div class="page">
        <div class="container">

          <section class="hero">
            <div>
              <h1>校园里的闲置，交给隔壁宿舍</h1>
              <div class="hero-actions">
                <el-input v-model="q" size="large" placeholder="搜商品名称或描述，例如：教材 / 山地车 / 台灯"
                  clearable @keyup.enter="apply()">
                  <template #prefix><span style="color:#8b9a96">🔍</span></template>
                </el-input>
                <el-button type="primary" size="large" @click="apply()">搜索</el-button>
              </div>
              <div class="hero-stats">
                <div class="stat"><b>{{ stats.onSale }}</b><span>件可售商品</span></div>
                <div class="stat"><b>{{ stats.users }}</b><span>位注册同学</span></div>
                <div class="stat"><b>{{ stats.buyers }}</b><span>位成交买家</span></div>
                <div class="stat"><b>{{ stats.done }}</b><span>笔成交订单</span></div>
              </div>
            </div>
            <div class="hero-side" v-if="latestAnnounce">
              <div class="notice-box" @click="$router.push('/notice/' + latestAnnounce.id)">
                <div class="nb-head"><span class="nb-tag">最新公告</span><span class="nb-more">查看 ›</span></div>
                <div class="nb-title">{{ latestAnnounce.title }}</div>
                <div class="nb-text">{{ latestAnnounce.content.slice(0, 46) }}…</div>
                <div class="nb-time">{{ Store.fullTime(latestAnnounce.createdAt) }}</div>
              </div>
            </div>
          </section>

          <!-- 数仓反哺：这几行的数字不在页面里现算，直接读 Hive ADS 回流表，
               和答辩大屏（trade_overview / seller_rank）是同一份结果 -->
          <section class="hot-board" v-if="hot">
            <div class="hb-head">
              <b>校园热榜</b>
            </div>
            <div class="hb-cols">
              <div class="hb-col">
                <div class="hb-title">类目成交</div>
                <div class="hb-row" v-for="(c, i) in hot.categories.slice(0, 4)" :key="c.key"
                  @click="goCategory(c.key)">
                  <span class="hb-rank">{{ i + 1 }}</span>
                  <span class="hb-name">{{ c.label }}</span>
                  <span class="hb-val">{{ c.sold }} 件成交</span>
                </div>
              </div>
              <div class="hb-col">
                <div class="hb-title">卖家成交</div>
                <div class="hb-row" v-for="(s, i) in hot.sellers.slice(0, 4)" :key="s.userId">
                  <span class="hb-rank">{{ i + 1 }}</span>
                  <span class="hb-name">{{ s.nickname }}<i v-if="s.college" class="hb-v">在校</i></span>
                  <span class="hb-val">{{ s.sold }} 单</span>
                </div>
              </div>
            </div>
          </section>

          <div class="cat-nav">
            <button class="cat-nav-item" :class="{ on: !category }" @click="reset()">
              <span class="cn-emoji">🗂️</span>
              <span class="cn-label">全部</span>
              <span class="cn-count">{{ Store.goodsVisibleCount }}</span>
            </button>
            <button v-for="c in Store.categories" :key="c.key" class="cat-nav-item"
              :class="{ on: category === c.key }" @click="goCategory(c.key)">
              <span class="cn-emoji">{{ c.emoji }}</span>
              <span class="cn-label">{{ c.label }}</span>
              <span class="cn-count">{{ Store.categoryCounts[c.key] }}</span>
            </button>
          </div>

          <template v-if="searching">
            <div class="result-anchor"></div>
            <div class="filter-card">
              <div class="filter-row">
                <span class="fr-label">关键词</span>
                <el-input v-model="q" class="grow" placeholder="商品名称 / 描述" clearable @keyup.enter="apply()" />
                <span class="fr-label">分类</span>
                <el-select v-model="category" clearable placeholder="全部" style="width:132px">
                  <el-option v-for="c in Store.categories" :key="c.key" :label="c.label" :value="c.key" />
                </el-select>
                <span class="fr-label">成色</span>
                <el-select v-model="condition" clearable placeholder="不限" style="width:118px">
                  <el-option v-for="c in Store.conditions" :key="c" :label="c" :value="c" />
                </el-select>
                <span class="fr-label">价格</span>
                <el-input v-model="min" placeholder="最低" style="width:78px" />
                <span class="fr-label">—</span>
                <el-input v-model="max" placeholder="最高" style="width:78px" />
              </div>
              <div class="filter-row">
                <span class="fr-label">排序</span>
                <el-radio-group v-model="sort" @change="apply()">
                  <el-radio-button label="latest">最新发布</el-radio-button>
                  <el-radio-button label="priceAsc">价格从低到高</el-radio-button>
                  <el-radio-button label="priceDesc">价格从高到低</el-radio-button>
                  <el-radio-button label="hot">最多浏览</el-radio-button>
                </el-radio-group>
                <div style="margin-left:auto;display:flex;gap:8px">
                  <el-button @click="apply()">应用筛选</el-button>
                  <el-button @click="reset()">清空</el-button>
                </div>
              </div>
            </div>

            <div class="result-bar">
              <span v-if="routeQuery.q">“{{ routeQuery.q }}” 的搜索结果</span>
              <span v-else-if="routeQuery.cat">{{ Store.cat(routeQuery.cat).label }}</span>
              <span v-else>全部商品</span>
              <span v-if="routeQuery.cond" class="muted">· 成色 {{ routeQuery.cond }}</span>
              <span class="muted">共 {{ total }} 件<template v-if="pageReserved">（本页含 {{ pageReserved }} 件已预订）</template>；已下架、已售出不进入列表</span>
            </div>

            <div class="item-grid" v-if="paged.rows.length">
              <ItemCard v-for="it in paged.rows" :key="it.id" :item="it" />
            </div>
            <el-empty v-else description="没有找到符合条件的商品，换个关键词试试" />

            <div class="pager" v-if="paged.pages > 1">
              <el-pagination background layout="prev, pager, next" :total="paged.total"
                :page-size="Store.pageSize" :current-page="page" @current-change="goPage" />
            </div>
          </template>

          <template v-else>
            <div class="cat-block" v-for="b in blocks" :key="b.cat.key">
              <div class="cat-block-head">
                <div class="cbh-left">
                  <span class="cbh-emoji" :style="{ background: 'linear-gradient(135deg,' + b.cat.g1 + ',' + b.cat.g2 + ')' }">{{ b.cat.emoji }}</span>
                  <div>
                    <div class="cbh-title">{{ b.cat.label }}</div>
                    <div class="cbh-sub">{{ b.total }} 件在售</div>
                  </div>
                </div>
                <el-button text @click="goCategory(b.cat.key)">查看全部 ›</el-button>
              </div>
              <div class="item-grid" v-if="b.items.length">
                <ItemCard v-for="it in b.items" :key="it.id" :item="it" />
              </div>
              <div class="empty-box" v-else>这个分类还没有审核通过的商品，欢迎来发第一件</div>
            </div>
          </template>

        </div>
      </div>
    `
  };

  /* ---------------- 商品详情 ---------------- */
  const ItemView = {
    data() {
      return {
        imgIndex: 0, comment: '', mentions: [],
        editingId: '', editingText: '', contactVisible: false,
        replyTo: null, replyText: '',
        buyDialog: false, buyRemark: '', buyAgree: false, paying: false,
        relatedItems: []
      };
    },
    computed: {
      item() { return Store.itemById(this.$route.params.id); },
      cat() { return this.item ? Store.cat(this.item.category) : Store.categories[0]; },
      seller() { return this.item ? Store.userById(this.item.sellerId) : {}; },
      me() { return Store.currentUser; },
      canManage() {
        return !!(this.me && this.item && (this.me.id === this.item.sellerId || this.me.power >= 90));
      },
      canSee() {
        if (!this.item) return false;
        return (this.item.status === 'on' && this.item.shelf !== 'off') || this.canManage;
      },
      isFav() { return this.item ? Store.isFavorite(this.item.id) : false; },
      favCount() { return this.item ? (typeof this.item.favCount === 'number' ? this.item.favCount : Store.favoriteCount(this.item.id)) : 0; },
      trade() { return this.item ? (this.item.tradeStatus || 'available') : 'available'; },
      /* 当前买家在这件商品上的进行中订单 */
      myOrder() {
        if (!this.item || !this.me) return null;
        const o = Store.activeOrderOf(this.item.id);
        return o && o.buyerId === this.me.id ? o : null;
      },
      isSeller() { return !!(this.me && this.item && this.me.id === this.item.sellerId); },
      comments() { return this.item ? Store.topComments(this.item.id) : []; },
      candidates() { return this.item ? Store.mentionCandidates(this.item.id) : []; },
      recommend() { return this.relatedItems; },
      cover() {
        return this.item && this.item.images.length ? this.item.images[this.imgIndex] : null;
      }
    },
    watch: {
      '$route.params.id'() {
        this.imgIndex = 0; this.comment = ''; this.mentions = [];
        this.replyTo = null; this.replyText = '';
        this.relatedItems = [];
        this.loadRelated();
      }
    },
    async mounted() {
      /* 从搜索结果深链进来时商品可能不在内存（bootstrap 只有首屏 60 件），先补拉 */
      if (!this.item) await Store.ensureItem(this.$route.params.id);
      if (this.item) Store.loadComments(this.item.id);
      if (this.item && this.item.status === 'on') {
        // 只调 /view：后端在同一事务里做「浏览量 +1」和「写浏览历史」。
        Store.viewItem(this.item.id);
      }
      this.loadRelated();
    },
    methods: {
      async loadRelated() {
        /* 走后端打分接口：类目 0.35 + 校区 0.10 + 新鲜度 0.25 + 热度 0.18 + 价格 0.12 */
        const id = this.$route.params.id;
        try {
          const r = await Api.itemRecommend(id, 4);
          this.relatedItems = Array.isArray(r) ? r : [];
        } catch (e) { this.relatedItems = []; }
      },
      async openChat() {
        if (!this.me) {
          this.$router.push({ path: '/login', query: { redirect: this.$route.fullPath } });
          return;
        }
        if (this.isSeller) { this.$message.info('这是你自己发布的商品'); return; }
        const r = await Store.openConversation(this.item.id);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$router.push('/chat/' + r.conversation.id);
      },
      repliesOf(id) { return Store.repliesOf(this.item.id, id); },
      async toggleFav() {
        if (!this.me) {
          this.$router.push({ path: '/login', query: { redirect: this.$route.fullPath } });
          return;
        }
        const r = await Store.toggleFavorite(this.item.id);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success(r.msg);
      },
      openBuy() {
        if (!this.me) {
          this.$router.push({ path: '/login', query: { redirect: this.$route.fullPath } });
          return;
        }
        if (this.myOrder) { this.$router.push('/orders'); return; }
        this.buyRemark = '';
        this.buyAgree = false;
        this.buyDialog = true;
      },
      /* 需求：发起购买 → 生成订单（待付款），支付留给订单中心 */
      async submitOrder() {
        if (!this.buyAgree) { this.$message.warning('请先阅读并同意交易须知'); return; }
        this.paying = true;
        const r = await Store.createOrder(this.item.id, this.buyRemark);
        this.paying = false;
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.buyDialog = false;
        // 这里只下单不支付，支付动作留给订单中心。
        this.$message.success('下单成功，请在订单中心完成模拟支付');
        this.$router.push('/orders');
      },
      startReply(c) { this.replyTo = c; this.replyText = ''; },
      async submitReply(c) {
        const text = this.replyText.trim();
        if (!text) { this.$message.warning('请填写回复内容'); return; }
        const r = await Store.addComment(this.item.id, text, [], c.id);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.replyTo = null;
        this.replyText = '';
        this.$message.success('回复已发布');
      },
      async setShelf(shelf) {
        const r = await Store.setShelf(this.item.id, shelf);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success(shelf === 'off' ? '商品已下架，首页不再展示' : '商品已重新上架');
      },
      pickMention(u) {
        this.comment = (this.comment ? this.comment.replace(/\s+$/, '') + ' ' : '') + '@' + u.nickname + ' ';
        if (!this.mentions.includes(u.id)) this.mentions.push(u.id);
        const ta = this.$refs.ta && this.$refs.ta.textarea;
        if (ta) ta.focus();
      },
      async submitComment() {
        if (!this.me) {
          this.$router.push({ path: '/login', query: { redirect: this.$route.fullPath } });
          return;
        }
        const r = await Store.addComment(this.item.id, this.comment, this.mentions);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.comment = '';
        this.mentions = [];
        this.$message.success('评论已发布');
      },
      startEdit(c) { this.editingId = c.id; this.editingText = c.content; },
      async saveEdit(c) {
        const r = await Store.updateComment(c.id, this.editingText);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.editingId = '';
        this.$message.success('评论已修改');
      },
      removeComment(c) {
        this.$confirm('删除这条评论？', '删除评论', { type: 'warning' }).then(async () => {
          const r = await Store.removeComment(c.id);
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.$message.success('已删除');
        }).catch(() => {});
      },
      removeItem() {
        this.$confirm('删除后不可恢复，该商品下的评论也会一并删除。确定删除？', '删除商品', { type: 'warning' })
          .then(async () => {
            const r = await Store.removeItem(this.item.id);
            if (!r.ok) { this.$message.error(r.msg || '删除失败'); return; }
            this.$message.success('商品已删除');
            this.$router.push(this.me.power >= 90 ? '/admin' : '/me');
          }).catch(() => {});
      },
      async copyQQ() {
        const qq = this.seller.qq;
        if (!qq) { this.$message.info('卖家还没有填写 QQ'); return; }
        // 复制是异步的：不 await 的话，浏览器拒绝（非 HTTPS / 无权限）也会提示"已复制"
        try {
          if (!navigator.clipboard || !navigator.clipboard.writeText) throw new Error('当前浏览器不支持自动复制');
          await navigator.clipboard.writeText(String(qq));
          this.$message.success('已复制 QQ：' + qq);
        } catch (e) {
          this.$message.warning('复制失败，请手动记下 QQ：' + qq);
        }
      },
      renderText(text) {
        const esc = String(text).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
        return esc.replace(/@([\u4e00-\u9fa5A-Za-z0-9_]{1,12})/g, '<span class="mention">@$1</span>');
      },
      isMine(c) { return !!(this.me && (c.userId === this.me.id || this.me.power >= 90)); }
    },
    template: `
      <div class="page" v-if="item">
        <div class="container" v-if="canSee">
          <el-alert v-if="item.status !== 'on'" style="margin-bottom:16px" :closable="false"
            :type="item.status === 'pending' ? 'warning' : 'error'" show-icon
            :title="item.status === 'pending' ? '该商品正在等待管理员审核，通过后才会出现在首页' : '该商品未通过审核，首页不展示'"
            :description="item.auditNote || ''" />
          <el-alert v-if="item.shelf === 'off'" style="margin-bottom:16px" :closable="false"
            type="info" show-icon title="该商品已被卖家下架"
            description="下架商品不会出现在首页列表和搜索结果中，卖家重新上架后恢复展示。" />
          <el-alert v-if="trade === 'reserved'" style="margin-bottom:16px" :closable="false"
            type="warning" show-icon title="该商品已被预订"
            :description="seller.nickname + ' 正在与买家完成交易，交易取消后会自动回到在售。'" />
          <el-alert v-if="trade === 'sold'" style="margin-bottom:16px" :closable="false"
            type="success" show-icon title="该商品已售出"
            :description="'成交时间 ' + Store.fullTime(item.soldAt)" />

          <div class="detail-main">
            <div>
              <div class="gallery-cover" :style="{ background: 'linear-gradient(135deg,' + cat.g1 + ',' + cat.g2 + ')' }">
                <img v-if="cover" :src="cover.src" style="width:100%;height:100%;object-fit:cover" :alt="item.title">
                <template v-else>
                  <span class="cover-emoji">{{ cat.emoji }}</span>
                  <span class="cover-caption">{{ cat.label }}</span>
                </template>
              </div>
              <div class="thumbs" v-if="item.images.length > 1">
                <button v-for="(im, i) in item.images" :key="im.name" class="thumb" :class="{ on: i === imgIndex }"
                  @click="imgIndex = i">
                  <img :src="im.src" :alt="im.name">
                </button>
              </div>
              <div class="img-note" v-if="item.images.length">
                第 {{ imgIndex + 1 }} / {{ item.images.length }} 张
              </div>
            </div>

            <div class="buy-panel">
              <h1>{{ item.title }}</h1>
              <div class="price-line">
                <span class="big"><i>¥</i>{{ Store.money(item.price) }}</span>
                <s v-if="item.originPrice">原价 ¥{{ Store.money(item.originPrice) }}</s>
                <el-tag size="small" :type="Store.tradeStatus[trade].type" effect="light" style="margin-left:8px">
                  {{ Store.tradeStatus[trade].label }}
                </el-tag>
                <span class="view-count">{{ item.views }} 次浏览 · {{ favCount }} 人收藏</span>
              </div>

              <div class="chips" style="margin:14px 0 4px">
                <span class="chip">{{ item.condition }}</span>
                <span class="chip">{{ cat.label }}</span>
                <span class="chip">{{ item.campus }}</span>
                <span class="chip">发布于 {{ Store.timeAgo(item.createdAt) }}</span>
              </div>

              <div class="seller-card">
                <div class="avatar" :style="{ background: seller.color || '#076653' }">{{ seller.nickname.slice(0, 1) }}<span v-if="seller.power >= 90" class="adm">管</span></div>
                <div class="who">
                  <b>{{ seller.nickname }}</b>
                  <span>{{ seller.college }}</span>
                </div>
                <el-button size="small" @click="contactVisible = true">联系方式</el-button>
              </div>

              <div class="detail-actions">
                <template v-if="canManage">
                  <el-button size="large" @click="$router.push('/edit/' + item.id)">编辑</el-button>
                  <el-button size="large" v-if="item.shelf === 'on'" @click="setShelf('off')">下架</el-button>
                  <el-button size="large" v-else type="primary" plain @click="setShelf('on')">重新上架</el-button>
                  <el-button size="large" type="danger" plain @click="removeItem">删除</el-button>
                </template>
                <template v-else>
                  <el-button class="buy" type="primary" size="large" :disabled="trade !== 'available'"
                    @click="openBuy">
                    {{ trade === 'available' ? '立即购买' : (trade === 'reserved' ? '已被预订' : '已售出') }}
                  </el-button>
                  <el-button size="large" type="primary" plain @click="openChat">💬 在线聊聊</el-button>
                  <el-button size="large" @click="contactVisible = true">联系方式</el-button>
                </template>
                <el-button v-if="!Store.isAdmin" size="large" :type="isFav ? 'warning' : ''" plain @click="toggleFav">
                  {{ isFav ? '★ 已收藏' : '☆ 收藏' }}
                </el-button>
                <el-button v-if="myOrder" size="large" @click="$router.push('/orders')">我的订单</el-button>
              </div>
            </div>
          </div>

          <div class="detail-bottom">
            <div class="section-card desc-card">
              <div class="section-title">商品描述</div>
              <div class="desc-text">{{ item.desc }}</div>
            </div>

            <div class="section-card">
              <div class="section-title" title="这里数的是主留言条数，下面的回复不单独计入；后台的「留言数」按留言表全量统计，主留言和回复都算">留言 {{ comments.length }}</div>
              <div class="msg-form">
                <el-input ref="ta" v-model="comment" type="textarea" :rows="3" maxlength="200"
                  placeholder="想问点什么？可以点下方 @ 提到其他同学，比如成色、配件、能否小刀…" />
                <div class="mf-row">
                  <el-dropdown v-if="candidates.length" trigger="click" @command="pickMention">
                    <el-button size="small">@ 提到同学</el-button>
                    <template #dropdown>
                      <el-dropdown-menu>
                        <el-dropdown-item v-for="u in candidates" :key="u.id" :command="u">
                          {{ u.nickname }}<span class="muted" style="margin-left:6px">{{ u.college }}</span>
                        </el-dropdown-item>
                      </el-dropdown-menu>
                    </template>
                  </el-dropdown>
                  <span class="muted" style="font-size:12px">卖家可以直接回复任意一条留言</span>
                  <el-button type="primary" style="margin-left:auto" @click="submitComment">
                    {{ me ? '发表留言' : '登录后留言' }}
                  </el-button>
                </div>
              </div>

              <div class="msg-list" v-if="comments.length">
                <div class="msg" v-for="c in comments" :key="c.id">
                  <div class="avatar sm" :style="{ background: Store.userById(c.userId).color || '#076653' }">{{ Store.userById(c.userId).nickname.slice(0, 1) }}</div>
                  <div class="msg-body">
                    <div class="msg-head">
                      <b>{{ Store.userById(c.userId).nickname }}</b>
                      <span v-if="c.userId === item.sellerId" class="seller-badge">卖家</span>
                      <span class="muted">{{ Store.timeAgo(c.createdAt) }}</span>
                      <span class="muted" v-if="c.editedAt">已编辑</span>
                      <span class="msg-ops">
                        <button v-if="me && me.id !== c.userId" @click="startReply(c)">回复</button>
                        <template v-if="isMine(c)">
                          <button @click="startEdit(c)">修改</button>
                          <button @click="removeComment(c)">删除</button>
                        </template>
                      </span>
                    </div>
                    <div v-if="editingId === c.id" class="edit-box">
                      <el-input v-model="editingText" type="textarea" :rows="2" />
                      <div style="display:flex;gap:8px;margin-top:8px">
                        <el-button size="small" type="primary" @click="saveEdit(c)">保存</el-button>
                        <el-button size="small" @click="editingId = ''">取消</el-button>
                      </div>
                    </div>
                    <div v-else class="msg-bubble" v-html="renderText(c.content)"></div>

                    <div class="reply-form" v-if="replyTo && replyTo.id === c.id">
                      <el-input v-model="replyText" type="textarea" :rows="2" maxlength="200"
                        :placeholder="'回复 ' + Store.userById(c.userId).nickname + '：'" />
                      <div style="display:flex;gap:8px;margin-top:8px">
                        <el-button size="small" type="primary" @click="submitReply(c)">发布回复</el-button>
                        <el-button size="small" @click="replyTo = null">取消</el-button>
                      </div>
                    </div>

                    <div class="reply-list" v-if="repliesOf(c.id).length">
                      <div class="reply-item" v-for="r in repliesOf(c.id)" :key="r.id">
                        <span class="reply-who">{{ Store.userById(r.userId).nickname }}</span>
                        <span v-if="r.userId === item.sellerId" class="seller-badge">卖家回复</span>
                        <span class="reply-text" v-html="renderText(r.content)"></span>
                        <span class="reply-time">{{ Store.timeAgo(r.createdAt) }}</span>
                      </div>
                    </div>
                  </div>
                </div>
              </div>
              <div class="empty-box" v-else>还没有留言，来问第一句吧</div>
            </div>

            <div class="section-card" v-if="recommend.length">
              <div class="section-title">看了又看</div>
              <div class="item-grid sm">
                <ItemCard v-for="it in recommend" :key="it.id" :item="it" />
              </div>
            </div>
          </div>
        </div>

        <div class="container" v-else>
          <el-result icon="warning" title="无法查看该商品" sub-title="商品可能已被删除，或还在等待审核">
            <template #extra><el-button type="primary" @click="$router.push('/')">回到首页</el-button></template>
          </el-result>
        </div>

        <el-dialog v-model="contactVisible" title="联系卖家" width="380px">
          <div style="font-size:13.5px;line-height:2;color:#465a55">
            <div><b>{{ seller.nickname }}</b> <span class="muted">{{ seller.college }}</span></div>
            <div>QQ：<code>{{ seller.qq || '未填写' }}</code></div>
            <div>校区：{{ item.campus }}</div>
          </div>
          <template #footer>
            <el-button @click="contactVisible = false">关闭</el-button>
            <el-button type="primary" @click="copyQQ">复制 QQ</el-button>
          </template>
        </el-dialog>

        <el-dialog v-model="buyDialog" title="确认下单" width="440px">
          <div class="order-item-mini">
            <div class="oim-cover" :style="{ background: 'linear-gradient(135deg,' + cat.g1 + ',' + cat.g2 + ')' }">
              <img v-if="item.images.length" :src="item.images[0].src" alt="">
              <span v-else>{{ cat.emoji }}</span>
            </div>
            <div>
              <div class="oim-title">{{ item.title }}</div>
              <div class="muted" style="font-size:12.5px">{{ cat.label }} · {{ item.condition }} · {{ item.campus }}</div>
              <div class="oim-price">¥{{ Store.money(item.price) }}</div>
            </div>
          </div>

          <el-form label-position="top" style="margin-top:6px">
            <el-form-item label="给卖家留言（选填）">
              <el-input v-model="buyRemark" type="textarea" :rows="2" maxlength="80" show-word-limit
                placeholder="例如：今晚 7 点图书馆门口可以吗" />
            </el-form-item>
            <el-form-item label="交易方式">
              <div class="pay-mock">
                <span class="pay-icon">券</span>
                <div>
                  <b>模拟支付</b>
                  <span>课程作业环境，不接入真实支付渠道，点击后订单直接变为「待交付」</span>
                </div>
              </div>
            </el-form-item>
            <el-checkbox v-model="buyAgree" class="agree-line">
              我已知晓：下单后商品进入「已预订」，取消订单可恢复到「在售」
            </el-checkbox>
          </el-form>

          <div class="order-total">
            <span>应付金额</span>
            <b>¥{{ Store.money(item.price) }}</b>
          </div>

          <template #footer>
            <el-button @click="buyDialog = false">再想想</el-button>
            <el-button type="primary" :loading="paying" @click="submitOrder">
              {{ paying ? '提交中…' : '提交订单' }}
            </el-button>
          </template>
        </el-dialog>
      </div>

      <div class="page" v-else>
        <div class="container">
          <el-result icon="warning" title="商品不存在" sub-title="它可能已经被卖家删除了">
            <template #extra><el-button type="primary" @click="$router.push('/')">回到首页</el-button></template>
          </el-result>
        </div>
      </div>
    `
  };

  /* ---------------- 公告详情 ---------------- */
  const NoticeView = {
    computed: {
      notice() { return Store.announceById(this.$route.params.id); },
      others() {
        return this.notice ? Store.announces.filter((a) => a.id !== this.notice.id) : [];
      }
    },
    template: `
      <div class="page" v-if="notice">
        <div class="container">
          <div class="notice-detail">
            <el-button text @click="$router.back()" style="padding-left:0">‹ 返回</el-button>
            <h1>{{ notice.title }}</h1>
            <div class="nd-meta">
              发布人：{{ Store.userById(notice.authorId).nickname }} ·
              {{ Store.fullTime(notice.createdAt) }}
              <span v-if="notice.updatedAt > notice.createdAt"> · 更新于 {{ Store.fullTime(notice.updatedAt) }}</span>
            </div>
            <div class="nd-body">{{ notice.content }}</div>
            <div class="nd-foot">
              <el-button @click="$router.push('/')">回到首页</el-button>
              <el-button v-if="Store.isAdmin" type="primary"
                @click="$router.push({ path: '/admin', query: { tab: 'notice' } })">前往公告管理</el-button>
            </div>
          </div>

          <div class="section-card" style="margin-top:18px" v-if="others.length">
            <div class="section-title">其他公告</div>
            <router-link v-for="a in others" :key="a.id" class="notice-row" :to="'/notice/' + a.id">
              <span class="nr-title">{{ a.title }}</span>
              <span class="muted">{{ Store.fullTime(a.createdAt) }}</span>
            </router-link>
          </div>
        </div>
      </div>
      <div class="page" v-else>
        <div class="container">
          <el-result icon="warning" title="公告不存在" sub-title="它可能已被管理员删除">
            <template #extra><el-button type="primary" @click="$router.push('/')">回到首页</el-button></template>
          </el-result>
        </div>
      </div>
    `
  };

  window.ItemCard = ItemCard;
  window.MarketView = MarketView;
  window.ItemView = ItemView;
  window.NoticeView = NoticeView;
})();
