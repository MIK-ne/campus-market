
(function () {
  'use strict';

  /* ---------------- 登录 / 注册 ---------------- */
  const LoginView = {
    data() {
      return {
        mode: 'login',
        // 演示口令默认不预填；仅当网址带 ?demo=1 时才展示快捷入口（避免公开口令）
        showDemo: new URLSearchParams(location.search).get('demo') === '1',
        loginForm: { phone: '', password: '' },
        regForm: { phone: '', password: '', password2: '', nickname: '', qq: '', college: '', campus: '东校区' },
        loading: false
      };
    },
    methods: {
      async doLogin() {
        this.loading = true;
        const r = await Store.login(this.loginForm.phone, this.loginForm.password);
        this.loading = false;
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success('登录成功，登录状态保持 24 小时');
        const redirect = this.$route.query.redirect;
        /* 管理员登录后直接进后台，不回跳到买家的交易页 */
        this.$router.push(r.user.power >= 90 ? '/admin' : (redirect || '/me'));
      },
      async doRegister() {
        if (this.regForm.password !== this.regForm.password2) {
          this.$message.error('两次输入的密码不一致');
          return;
        }
        this.loading = true;
        const r = await Store.register(this.regForm);
        this.loading = false;
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success('注册成功，已自动登录');
        this.$router.push('/me');
      },
      fill(phone, pwd) {
        this.mode = 'login';
        this.loginForm.phone = phone;
        this.loginForm.password = pwd;
      }
    },
    template: `
      <div class="page login-page">
        <div class="login-card">
          <div class="login-left">
            <h2>校园集市</h2>
            <p>把闲置发出去，<br>让它在下一个人手里继续用。</p>
          </div>
          <div class="login-right">
            <el-tabs v-model="mode">
              <el-tab-pane label="登录" name="login">
                <el-form label-position="top" @submit.prevent>
                  <el-form-item label="手机号">
                    <el-input v-model="loginForm.phone" maxlength="11" placeholder="11 位手机号" />
                  </el-form-item>
                  <el-form-item label="密码">
                    <el-input v-model="loginForm.password" type="password" show-password
                      placeholder="请输入密码" @keyup.enter="doLogin" />
                  </el-form-item>
                  <el-button type="primary" size="large" style="width:100%" @click="doLogin">登录</el-button>
                </el-form>

                <div class="demo-accounts" v-if="showDemo">
                  <div style="font-size:12px;color:#888;margin-bottom:6px">演示账号（仅 ?demo=1 显示）</div>
                  <div class="ln" @click="fill('00000000228', '123456')"><b>普通同学</b></div>
                  <div class="ln" @click="fill('00000000009', '123456')"><b>管理员</b></div>
                  <div class="ln" @click="fill('00000000006', '123456')"><b>已冻结</b></div>
                </div>
              </el-tab-pane>

              <el-tab-pane label="注册" name="register">
                <el-form label-position="top" @submit.prevent>
                  <el-form-item label="手机号">
                    <el-input v-model="regForm.phone" maxlength="11" placeholder="11 位手机号" />
                  </el-form-item>
                  <div style="display:grid;grid-template-columns:1fr 1fr;gap:12px">
                    <el-form-item label="密码">
                      <el-input v-model="regForm.password" type="password" show-password placeholder="至少 6 位" />
                    </el-form-item>
                    <el-form-item label="确认密码">
                      <el-input v-model="regForm.password2" type="password" show-password placeholder="再输一次" />
                    </el-form-item>
                  </div>
                  <div style="display:grid;grid-template-columns:1fr 1fr;gap:12px">
                    <el-form-item label="用户名">
                      <el-input v-model="regForm.nickname" placeholder="展示用的昵称" />
                    </el-form-item>
                    <el-form-item label="QQ（选填）">
                      <el-input v-model="regForm.qq" placeholder="方便买家联系你" />
                    </el-form-item>
                  </div>
                  <el-form-item label="校区">
                    <el-select v-model="regForm.campus" style="width:100%">
                      <el-option v-for="c in Store.campuses" :key="c" :label="c" :value="c" />
                    </el-select>
                  </el-form-item>
                  <el-button type="primary" size="large" style="width:100%" @click="doRegister">注册并登录</el-button>
                </el-form>
              </el-tab-pane>
            </el-tabs>
          </div>
        </div>
      </div>
    `
  };

  /* ---------------- 发布 / 编辑商品 ---------------- */
  const PublishView = {
    data() {
      return {
        isEdit: false,
        submitting: false,
        form: {
          title: '', price: '', originPrice: '', category: 'digital',
          condition: '九成新', campus: '东校区', desc: '', images: []
        }
      };
    },
    computed: {
      cat() { return Store.cat(this.form.category); },
      preview() {
        return {
          title: this.form.title || '商品标题会显示在这里',
          price: this.form.price || 0,
          originPrice: this.form.originPrice || null,
          condition: this.form.condition,
          campus: this.form.campus,
          images: this.form.images
        };
      }
    },
    async mounted() {
      const id = this.$route.params.id;
      if (id) {
        /* 后台商品管理是分页的，编辑的商品可能还没进内存，先按 id 补拉 */
        const it = Store.itemById(id) || (await Store.ensureItem(id));
        if (!it) { this.$message.error('商品不存在'); this.$router.replace('/me'); return; }
        const me = Store.currentUser;
        if (!me || (it.sellerId !== me.id && me.power < 90)) {
          this.$message.error('只能编辑自己发布的商品');
          this.$router.replace('/');
          return;
        }
        if (it.tradeStatus && it.tradeStatus !== 'available') {
          this.$message.error(it.tradeStatus === 'reserved' ? '商品有进行中的订单，暂不能编辑' : '已售出的商品不能编辑');
          this.$router.replace('/item/' + it.id);
          return;
        }
        this.isEdit = true;
        this.form = {
          title: it.title, price: it.price, originPrice: it.originPrice || '',
          category: it.category, condition: it.condition, campus: it.campus,
          desc: it.desc, images: it.images.slice()
        };
      }
    },
    methods: {
      aiGenerate() {
        if (!this.form.title.trim()) {
          this.$message.warning('请先填写商品标题，AI 会结合标题生成描述');
          return;
        }
        if (this.form.desc.trim() && !window.confirm('已有描述内容会被覆盖，确定重新生成？')) return;
        this.form.desc = Store.generateDescription(this.form);
        this.$message.success('已生成描述，可按实际情况继续修改');
      },
      pickFile() { this.$refs.fileInput.click(); },
      readImage(file) {
        return new Promise((resolve) => {
          const reader = new FileReader();
          reader.onload = () => {
            const img = new Image();
            img.onload = () => {
              const max = 900;
              const ratio = Math.min(1, max / Math.max(img.width, img.height));
              const cv = document.createElement('canvas');
              cv.width = Math.round(img.width * ratio);
              cv.height = Math.round(img.height * ratio);
              cv.getContext('2d').drawImage(img, 0, 0, cv.width, cv.height);
              resolve(cv.toDataURL('image/jpeg', 0.72));
            };
            img.onerror = () => resolve('');
            img.src = reader.result;
          };
          reader.onerror = () => resolve('');
          reader.readAsDataURL(file);
        });
      },
      async onFiles(e) {
        const files = Array.from(e.target.files || []);
        for (const f of files) {
          if (!/^image\//.test(f.type)) { this.$message.error(f.name + ' 不是图片文件'); continue; }
          /* 需求：单文件上限 10MB */
          if (f.size > Store.imgMax) {
            this.$message.error(f.name + ' 大小 ' + (f.size / 1048576).toFixed(1) + 'MB，超过 10MB 限制');
            continue;
          }
          if (this.form.images.length >= 5) { this.$message.warning('最多上传 5 张图片'); break; }
          const src = await this.readImage(f);
          if (!src) { this.$message.error(f.name + ' 读取失败'); continue; }
          const ext = '.' + ((f.name.split('.').pop() || 'jpg').toLowerCase());
          /* 需求：图片以 UUID 重命名存储 */
          this.form.images.push({ name: Store.uuidName(ext), src });
        }
        e.target.value = '';
      },
      removeImage(i) { this.form.images.splice(i, 1); },
      validate() {
        const f = this.form;
        if (!f.title.trim()) return '请填写商品标题';
        if (!f.price || Number(f.price) <= 0) return '请填写正确的价格';
        if (!f.desc.trim()) return '请填写商品描述，便于同学了解成色和配件';
        if (Number(f.originPrice) && Number(f.originPrice) < Number(f.price)) return '原价不应低于售价';
        return '';
      },
      async submit() {
        const err = this.validate();
        if (err) { this.$message.error(err); return; }
        this.submitting = true;
        try {
          /* 图片先落到服务器：dataURL 逐张上传换成 /static/uploads/ 路径，
             避免把 100KB+ 的 base64 塞进数据库、每次 bootstrap 重复下发。
             已经是 /static/uploads/ 的（编辑时读出的原图）原样保留。 */
          const uploaded = [];
          for (const im of this.form.images) {
            if (im && typeof im.src === 'string' && im.src.startsWith('data:image/')) {
              const r = await Api.uploadBase64(im.src);
              if (!r || !r.src) throw new Error('图片上传失败，请重试');
              uploaded.push({ name: r.name, src: r.src });
            } else {
              uploaded.push(im);
            }
          }
          this.form.images = uploaded;
          if (this.isEdit) {
            const r = await Store.updateItem(this.$route.params.id, this.form);
            if (!r.ok) { this.$message.error(r.msg); return; }
            this.$alert('修改已保存，商品重新进入待审核状态，通过后会再次出现在首页。', '已提交审核', {
              confirmButtonText: '去我的闲置',
              callback: () => this.$router.push({ path: '/me', query: { tab: 'mine' } })
            });
          } else {
            const r = await Store.publish(this.form);
            if (!r.ok) { this.$message.error(r.msg); return; }
            this.$alert('新商品需要管理员审核，一般在 24 小时内完成。可在「我的闲置」查看审核状态。', '发布成功，等待审核', {
              confirmButtonText: '查看我的闲置',
              callback: () => this.$router.push({ path: '/me', query: { tab: 'mine' } })
            });
          }
        } catch (e) {
          this.$message.error((e && e.message) || '提交失败，请稍后重试');
        } finally {
          this.submitting = false;
        }
      }
    },
    template: `
      <div class="page">
        <div class="container">
          <div class="section-title" style="margin-bottom:14px">
            {{ isEdit ? '编辑商品' : '发布闲置' }}
            <span class="muted" style="font-weight:400;font-size:13px;margin-left:8px">
              {{ isEdit ? '修改后需要重新审核' : '提交后进入待审核，通过后展示在首页' }}
            </span>
          </div>

          <div class="publish-grid">
            <div class="section-card">
              <el-form label-position="top">
                <el-form-item label="商品标题">
                  <el-input v-model="form.title" maxlength="40" show-word-limit
                    placeholder="例如：iPad Air 4 64G 深空灰 + 保护壳" />
                </el-form-item>

                <div style="display:grid;grid-template-columns:1fr 1fr;gap:14px">
                  <el-form-item label="所属分类">
                    <el-select v-model="form.category" style="width:100%">
                      <el-option v-for="c in Store.categories" :key="c.key"
                        :label="c.emoji + ' ' + c.label" :value="c.key" />
                    </el-select>
                  </el-form-item>
                  <el-form-item label="成色">
                    <el-select v-model="form.condition" style="width:100%">
                      <el-option v-for="c in Store.conditions" :key="c" :label="c" :value="c" />
                    </el-select>
                  </el-form-item>
                </div>

                <div style="display:grid;grid-template-columns:1fr 1fr 1fr;gap:14px">
                  <el-form-item label="售价（元）">
                    <el-input v-model="form.price" type="number" placeholder="0" />
                  </el-form-item>
                  <el-form-item label="原价（选填）">
                    <el-input v-model="form.originPrice" type="number" placeholder="0" />
                  </el-form-item>
                  <el-form-item label="校区">
                    <el-select v-model="form.campus" style="width:100%">
                      <el-option v-for="c in Store.campuses" :key="c" :label="c" :value="c" />
                    </el-select>
                  </el-form-item>
                </div>

                <el-form-item label="商品描述">
                  <el-input v-model="form.desc" type="textarea" :rows="5" maxlength="500" show-word-limit
                    placeholder="写清楚成色、配件、使用时长、交易地点，写得多一些更容易卖出去" />
                </el-form-item>
                <div class="ai-gen-row" style="margin-top:-14px;margin-bottom:18px;padding-left:110px">
                  <el-button size="small" type="primary" plain @click="aiGenerate">✨ AI 一键生成描述</el-button>
                  <span class="muted">根据标题、分类、成色、价格自动撰写，可再手动修改</span>
                </div>

                <el-form-item label="商品图片（最多 5 张，单张不超过 10MB）">
                  <div class="upload-row">
                    <div class="upload-box" v-for="(im, i) in form.images" :key="im.name">
                      <img :src="im.src" :alt="im.name">
                      <button class="upload-del" @click="removeImage(i)">×</button>
                      <span class="upload-name">{{ im.name.slice(0, 8) }}…</span>
                    </div>
                    <button v-if="form.images.length < 5" class="upload-add" @click="pickFile">
                      <span style="font-size:22px;line-height:1">＋</span>
                      <span style="font-size:12px">上传图片</span>
                    </button>
                  </div>
                  <input ref="fileInput" type="file" accept="image/*" multiple hidden @change="onFiles">
                  <div class="muted" style="font-size:12px;margin-top:8px;flex-basis:100%">
                    图片会按 UUID 重命名后存储，选填；没有图片会以分类图形占位。
                  </div>
                </el-form-item>
              </el-form>

              <div class="form-actions">
                <el-button size="large" @click="$router.back()">取消</el-button>
                <el-button type="primary" size="large" :loading="submitting" @click="submit">
                  {{ isEdit ? '保存修改' : '提交审核' }}
                </el-button>
              </div>
            </div>

            <div>
              <div class="section-card">
                <div class="section-title">发布预览</div>
                <div class="item-card" style="cursor:default">
                  <div class="cover" :style="{ background: 'linear-gradient(135deg,' + cat.g1 + ',' + cat.g2 + ')' }">
                    <img v-if="preview.images.length" class="cover-img" :src="preview.images[0].src" alt="">
                    <template v-else>
                      <span class="cover-emoji">{{ cat.emoji }}</span>
                      <span class="cover-caption">{{ cat.label }}</span>
                    </template>
                    <span class="cond-tag">{{ form.condition }}</span>
                  </div>
                  <div class="card-body">
                    <div class="card-title">{{ preview.title }}</div>
                    <div class="price-row">
                      <span class="price"><i>¥</i>{{ Store.money(preview.price) }}</span>
                      <s v-if="preview.originPrice" class="origin">¥{{ Store.money(preview.originPrice) }}</s>
                    </div>
                    <div class="card-meta">
                      <span class="seller">{{ Store.currentUser ? Store.currentUser.nickname : '你' }}</span>
                      <span class="dot">·</span><span>{{ form.campus }}</span>
                      <span class="dot">·</span><span>刚刚</span>
                    </div>
                  </div>
                </div>
              </div>

              <div class="section-card" style="background:#fbfdfc">
                <div class="section-title">发布前后</div>
                <ul class="mini-list">
                  <li>新商品先进入 <b>待审核</b>，管理后台通过后才出现在首页分类里</li>
                  <li>被拒绝时可在「我的闲置」看到原因，改完重新提交</li>
                  <li>平台不做在线交易，描述里写清楚交易地点可以减少扯皮</li>
                </ul>
              </div>
            </div>
          </div>
        </div>
      </div>
    `
  };

  /* ---------------- 个人中心 ---------------- */
  const MeView = {
    data() {
      return {
        tab: 'mine',
        profile: { nickname: '', qq: '', college: '', campus: '东校区' },
        pwd: { old: '', next: '', next2: '' }
      };
    },
    computed: {
      me() { return Store.currentUser; },
      myItems() { return Store.queryItems({ scope: 'mine' }).sort((a, b) => b.createdAt - a.createdAt); },
      myComments() { return Store.myComments(); },
      myFavs() { return Store.myFavorites(); },
      myHistory() { return Store.myHistory(); },
      orderStats() { return Store.orderStats; },
      counts() {
        const list = this.myItems;
        return {
          all: list.length,
          on: list.filter((i) => i.status === 'on').length,
          pending: list.filter((i) => i.status === 'pending').length,
          rejected: list.filter((i) => i.status === 'rejected').length
        };
      },
      hoursLeft() { return Store.sessionHoursLeft; }
    },
    watch: {
      '$route.query.tab'(v) { if (v) this.tab = v; }
    },
    mounted() {
      if (this.$route.query.tab) this.tab = this.$route.query.tab;
      this.syncProfile();
      Store.loadMyComments();
      this.hydrateItems();
    },
    methods: {
      /* 收藏 / 浏览历史的商品大多不在 bootstrap 首屏 60 件里；
         两个列表接口自带商品快照，一次补齐，已下架的商品保持空对象显示「已删除」 */
      async hydrateItems() {
        if (!this.me) return;
        await Store.hydrateFavoritesAndHistory();
      },
      syncProfile() {
        if (!this.me) return;
        this.profile = {
          nickname: this.me.nickname,
          qq: this.me.qq,
          college: this.me.college,
          campus: this.me.campus
        };
      },
      async saveProfile() {
        const r = await Store.updateProfile(this.profile);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success('资料已保存');
      },
      async savePwd() {
        if (this.pwd.next !== this.pwd.next2) { this.$message.error('两次输入的新密码不一致'); return; }
        const r = await Store.changePassword(this.pwd.old, this.pwd.next);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.pwd = { old: '', next: '', next2: '' };
        // 改密后所有会话（包括当前这条）都已被后端作废，必须重新登录，
        // 否则页面还显示「已登录」，但下一次请求就是 401
        this.$message.success('密码已修改，请用新密码重新登录');
        if (this.$router) this.$router.push('/login');
      },
      removeItem(it) {
        this.$confirm('删除后不可恢复，同时会删除该商品下的留言与收藏记录。确定删除「' + it.title + '」？', '删除商品',
          { type: 'warning' }).then(async () => {
          const r = await Store.removeItem(it.id);
          if (!r.ok) { this.$message.error(r.msg || '删除失败'); return; }
          this.$message.success('已删除');
        }).catch(() => {});
      },
      async toggleShelf(it) {
        const next = it.shelf === 'off' ? 'on' : 'off';
        const r = await Store.setShelf(it.id, next);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success(next === 'off' ? '已下架，首页不再展示' : '已重新上架');
      },
      async unfav(f) {
        const r = await Store.toggleFavorite(f.itemId);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success('已取消收藏');
      },
      clearHistory() {
        this.$confirm('清空全部浏览记录？', '清空浏览历史', { type: 'warning' }).then(async () => {
          const r = await Store.clearHistory();
          if (!r.ok) { this.$message.error(r.msg || '清空失败'); return; }
          this.$message.success('已清空');
        }).catch(() => {});
      },
      async logout() {
        await Store.logout();
        this.$router.push('/');
        this.$message.success('已退出登录');
      },
      editComment(c) {
        this.$prompt('修改评论内容', '修改评论', {
          inputValue: c.content,
          inputType: 'textarea',
          confirmButtonText: '保存'
        }).then(async ({ value }) => {
          const r = await Store.updateComment(c.id, value);
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.$message.success('评论已修改');
        }).catch(() => {});
      },
      removeComment(c) {
        this.$confirm('删除这条评论？', '删除评论', { type: 'warning' }).then(async () => {
          const r = await Store.removeComment(c.id);
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.$message.success('已删除');
        }).catch(() => {});
      }
    },
    template: `
      <div class="page" v-if="me">
        <div class="container me-layout">
          <div>
            <div class="profile-card">
              <div class="profile-banner"></div>
              <div class="profile-body">
                <div class="avatar" :style="{ background: me.color || '#076653' }">{{ me.nickname.slice(0, 1) }}</div>
                <h3>{{ me.nickname }}</h3>
                <div class="role">
                  {{ me.college }} · {{ me.campus }}
                  <span class="power-tag" :class="{ adm: me.power >= 90 }">power {{ me.power }}</span>
                </div>
                <div class="profile-stats">
                  <div><b>{{ counts.all }}</b><span>发布</span></div>
                  <div><b>{{ counts.on }}</b><span>已通过</span></div>
                  <div><b>{{ myFavs.length }}</b><span>收藏</span></div>
                  <div><b>{{ orderStats.bought + orderStats.sold }}</b><span>订单</span></div>
                </div>
                <div class="me-sideline">
                  <div><span>手机号</span><b>{{ Store.maskPhone(me.phone) }}</b></div>
                  <div><span>QQ</span><b>{{ me.qq || '未填写' }}</b></div>
                  <div><span>登录状态</span><b>剩余 {{ hoursLeft }} 小时</b></div>
                </div>
                <div style="display:flex;gap:8px;margin-bottom:8px">
                  <el-button style="flex:1" @click="$router.push('/orders')">我的订单</el-button>
                  <el-button style="flex:1" @click="tab = 'favs'">我的收藏</el-button>
                </div>
                <el-button v-if="me.power >= 90" type="primary" style="width:100%;margin-bottom:8px"
                  @click="$router.push('/admin')">进入管理后台</el-button>
                <el-button style="width:100%" @click="logout">退出登录</el-button>
              </div>
            </div>
          </div>

          <div class="tab-card">
            <el-tabs v-model="tab">
              <el-tab-pane label="我的闲置" name="mine">
                <div class="me-toolbar">
                  <span class="muted">共 {{ counts.all }} 件 · 已通过 {{ counts.on }} · 待审核 {{ counts.pending }} · 已拒绝 {{ counts.rejected }}</span>
                  <el-button type="primary" size="small" @click="$router.push('/publish')">发布新商品</el-button>
                </div>

                <div class="list-row" v-for="it in myItems" :key="it.id">
                  <div class="row-thumb" :style="{ background: 'linear-gradient(135deg,' + Store.cat(it.category).g1 + ',' + Store.cat(it.category).g2 + ')' }">
                    <img v-if="it.images.length" :src="it.images[0].src" alt="">
                    <span v-else>{{ Store.cat(it.category).emoji }}</span>
                  </div>
                  <div class="row-main">
                    <h4>{{ it.title }}</h4>
                    <div class="sub" title="这件商品收到的全部讨论条数，主留言和回复都算；详情页顶部的「留言 N」只数主留言">
                      ¥{{ Store.money(it.price) }} · {{ Store.cat(it.category).label }} · {{ it.condition }} ·
                      {{ Store.timeAgo(it.createdAt) }} · {{ it.commentCount || 0 }} 条留言
                    </div>
                    <div class="audit-note" v-if="it.status === 'rejected'">
                      拒绝原因：{{ it.auditNote }}
                    </div>
                  </div>
                  <div class="row-ops">
                    <el-tag size="small" :type="Store.itemStatus[it.status].type" effect="plain">
                      {{ Store.itemStatus[it.status].label }}
                    </el-tag>
                    <el-tag size="small" :type="Store.tradeStatus[it.tradeStatus || 'available'].type" effect="light">
                      {{ Store.tradeStatus[it.tradeStatus || 'available'].label }}
                    </el-tag>
                    <el-tag v-if="it.shelf === 'off'" size="small" type="info" effect="plain">已下架</el-tag>
                    <el-button size="small" @click="$router.push('/item/' + it.id)">查看</el-button>
                    <el-button size="small" @click="$router.push('/edit/' + it.id)">编辑</el-button>
                    <el-button size="small" @click="toggleShelf(it)"
                      :disabled="it.tradeStatus === 'sold' || (it.shelf === 'on' && it.tradeStatus === 'reserved')">
                      {{ it.shelf === 'off' ? '重新上架' : '下架' }}
                    </el-button>
                    <el-button size="small" type="danger" plain @click="removeItem(it)">删除</el-button>
                  </div>
                </div>
                <div class="empty-box" v-if="!myItems.length">
                  还没有发布过商品，<a @click="$router.push('/publish')">去发第一件 ›</a>
                </div>
              </el-tab-pane>

              <el-tab-pane :label="'我的留言 ' + myComments.length" name="comments">
                <div class="list-row" v-for="c in myComments" :key="c.id">
                  <div class="row-main">
                    <div class="cmt-text">{{ c.content }}</div>
                    <div class="sub">
                      留言于《{{ c.item ? c.item.title : '已删除的商品' }}》 ·
                      {{ Store.fullTime(c.createdAt) }}
                      <span v-if="c.editedAt"> · 已编辑</span>
                      <span v-if="c.parentId"> · 这是一条回复</span>
                    </div>
                  </div>
                  <div class="row-ops">
                    <el-button size="small" v-if="c.item" @click="$router.push('/item/' + c.item.id)">去商品页</el-button>
                    <el-button size="small" @click="editComment(c)">修改</el-button>
                    <el-button size="small" type="danger" plain @click="removeComment(c)">删除</el-button>
                  </div>
                </div>
                <div class="empty-box" v-if="!myComments.length">还没有发表过留言</div>
              </el-tab-pane>

              <el-tab-pane :label="'我的收藏 ' + myFavs.length" name="favs">
                <div class="list-row" v-for="f in myFavs" :key="f.id">
                  <div class="row-thumb"
                    :style="{ background: f.item ? 'linear-gradient(135deg,' + Store.cat(f.item.category).g1 + ',' + Store.cat(f.item.category).g2 + ')' : '#f2f5f4' }">
                    <img v-if="f.item && f.item.images.length" :src="f.item.images[0].src" alt="">
                    <span v-else>{{ f.item ? Store.cat(f.item.category).emoji : '🗑️' }}</span>
                  </div>
                  <div class="row-main">
                    <h4>{{ f.item ? f.item.title : '商品已下架或删除' }}</h4>
                    <div class="sub" v-if="f.item">
                      ¥{{ Store.money(f.item.price) }} · {{ Store.tradeStatus[f.item.tradeStatus || 'available'].label }}
                      · 卖家 {{ Store.userById(f.item.sellerId).nickname }} · 收藏于 {{ Store.timeAgo(f.createdAt) }}
                    </div>
                    <div class="sub" v-else>收藏于 {{ Store.timeAgo(f.createdAt) }}</div>
                  </div>
                  <div class="row-ops">
                    <el-button size="small" v-if="f.item" @click="$router.push('/item/' + f.item.id)">查看</el-button>
                    <el-button size="small" type="danger" plain @click="unfav(f)">取消收藏</el-button>
                  </div>
                </div>
                <div class="empty-box" v-if="!myFavs.length">
                  还没有收藏的商品，在详情页点「☆ 收藏」就会出现在这里
                </div>
              </el-tab-pane>

              <el-tab-pane :label="'浏览历史 ' + myHistory.length" name="history">
                <div class="me-toolbar">
                  <span class="muted">按最近浏览排序，同一件商品只保留最后一次</span>
                  <el-button size="small" @click="clearHistory" :disabled="!myHistory.length">清空记录</el-button>
                </div>
                <div class="list-row" v-for="h in myHistory" :key="h.itemId">
                  <div class="row-thumb"
                    :style="{ background: h.item ? 'linear-gradient(135deg,' + Store.cat(h.item.category).g1 + ',' + Store.cat(h.item.category).g2 + ')' : '#f2f5f4' }">
                    <img v-if="h.item && h.item.images.length" :src="h.item.images[0].src" alt="">
                    <span v-else>{{ h.item ? Store.cat(h.item.category).emoji : '🗑️' }}</span>
                  </div>
                  <div class="row-main">
                    <h4>{{ h.item ? h.item.title : '商品已下架或删除' }}</h4>
                    <div class="sub" v-if="h.item">
                      ¥{{ Store.money(h.item.price) }} · {{ h.item.condition }} · 浏览于 {{ Store.timeAgo(h.viewedAt) }}
                    </div>
                  </div>
                  <div class="row-ops">
                    <el-button size="small" v-if="h.item" @click="$router.push('/item/' + h.item.id)">再看一次</el-button>
                  </div>
                </div>
                <div class="empty-box" v-if="!myHistory.length">还没有浏览记录</div>
              </el-tab-pane>

              <el-tab-pane label="资料设置" name="profile">
                <el-form label-position="top" style="max-width:460px">
                  <el-form-item label="用户名">
                    <el-input v-model="profile.nickname" maxlength="16" show-word-limit />
                  </el-form-item>
                  <el-form-item label="QQ">
                    <el-input v-model="profile.qq" maxlength="15" placeholder="买家通过 QQ 联系你" />
                  </el-form-item>
                  <el-form-item label="学院">
                    <el-input v-model="profile.college" maxlength="30" />
                  </el-form-item>
                  <el-form-item label="校区">
                    <el-select v-model="profile.campus" style="width:100%">
                      <el-option v-for="c in Store.campuses" :key="c" :label="c" :value="c" />
                    </el-select>
                  </el-form-item>
                  <el-form-item label="手机号">
                    <el-input :model-value="me.phone" disabled placeholder="未绑定" />
                    <div class="muted" style="font-size:12px;line-height:1.7;margin-top:4px">
                      手机号即登录账号，暂不支持自助换绑；需要更换请联系管理员。
                    </div>
                  </el-form-item>
                  <el-button type="primary" @click="saveProfile">保存资料</el-button>
                </el-form>

                <el-divider />
                <div class="section-title" style="font-size:14px;margin-bottom:12px">修改登录密码</div>
                <el-form label-position="top" style="max-width:460px">
                  <el-form-item label="原密码">
                    <el-input v-model="pwd.old" type="password" show-password />
                  </el-form-item>
                  <div style="display:grid;grid-template-columns:1fr 1fr;gap:12px">
                    <el-form-item label="新密码">
                      <el-input v-model="pwd.next" type="password" show-password placeholder="至少 6 位" />
                    </el-form-item>
                    <el-form-item label="确认新密码">
                      <el-input v-model="pwd.next2" type="password" show-password />
                    </el-form-item>
                  </div>
                  <el-button @click="savePwd">修改密码</el-button>
                </el-form>
              </el-tab-pane>
            </el-tabs>
          </div>
        </div>
      </div>
      <div class="page" v-else><div class="container"><el-empty description="请先登录" /></div></div>
    `
  };

  /* ---------------- 订单中心 ---------------- */
  const OrdersView = {
    data() {
      /* 订单走后端分页：每页 10 条，总数与各状态计数都由 SQL 算，前端不再拉全量 */
      return { tab: 'bought', status: '', rows: [], total: 0, pages: 1, page: 1,
               serverCounts: null, totals: null, loading: false };
    },
    computed: {
      me() { return Store.currentUser; },
      list() { return this.rows; },
      stats() {
        // 顶部卡片和服务端筛选条同一口径；接口还没回来时先退回本地统计
        return this.totals || Store.orderStats;
      },
      counts() {
        if (this.serverCounts) return this.serverCounts;
        // 接口失败时退回本地统计，页面不至于空着
        const all = Store.ordersOf(this.tab);
        return {
          all: all.length,
          created: all.filter((o) => o.status === 'created').length,
          paid: all.filter((o) => o.status === 'paid').length,
          done: all.filter((o) => o.status === 'done').length,
          cancelled: all.filter((o) => o.status === 'cancelled').length
        };
      }
    },
    watch: {
      tab() {
        this.page = 1;
        if (this.status) this.status = '';   // 触发 status 的 watch 去加载
        else this.load();
      },
      status() { this.page = 1; this.load(); },
      page() { this.load(); }
    },
    mounted() {
      const t = this.$route.query.tab;
      if (t === 'sold' || t === 'bought') this.tab = t;
      this.load();
      this.loadTotals();
    },
    methods: {
      /* 取消方标签：后端 cancel_by 有 buyer / seller / admin / system 四种，
         admin 是管理员在后台取消，不能再显示成「买家」。 */
      cancelByLabel(by) {
        return { buyer: '买家', seller: '卖家', admin: '管理员', system: '系统' }[by] || '系统';
      },
      /* 顶部「我买到的 / 我卖出的 / 待处理」与筛选条同一口径：
         统一用 /api/orders/page 的服务端 counts，不用本地快照现算。 */
      async loadTotals() {
        if (!Store.currentUser) return;
        try {
          const [b, s] = await Promise.all([
            Store.fetchOrders({ scope: 'bought', page: 1, pageSize: 1 }),
            Store.fetchOrders({ scope: 'sold', page: 1, pageSize: 1 })
          ]);
          const bc = (b && b.counts) || {};
          const sc = (s && s.counts) || {};
          this.totals = {
            bought: bc.all || 0,
            sold: sc.all || 0,
            todo: (bc.created || 0) + (bc.paid || 0) + (sc.paid || 0)
          };
        } catch (e) {
          this.totals = null;      // 失败就退回本地，页面不至于空着
        }
      },
      async load() {
        if (!Store.currentUser) return;
        this.loading = true;
        try {
          const r = await Store.fetchOrders({
            scope: this.tab, status: this.status, page: this.page, pageSize: 10
          });
          this.rows = r.rows;
          this.total = r.total;
          this.pages = r.pages;
          this.serverCounts = r.counts;
          if (r.page !== this.page) this.page = r.page;
        } catch (e) {
          console.warn('订单分页加载失败，回退本地：', e.message);
          this.rows = Store.ordersOf(this.tab, this.status);
          this.serverCounts = null;
          this.total = this.rows.length;
          this.pages = 1;
        } finally {
          this.loading = false;
        }
      },
      /* 支付/取消/确认成交后，订单状态和计数都变了，重新拉当前页 */
      pay(o) {
        if (this._acting) return;          // 连点两次支付会发两次请求
        this._acting = true;
        this.$confirm('这是模拟支付，不会产生真实扣款。确认支付 ¥' + Store.money(o.price) + '？', '模拟支付', {
          confirmButtonText: '确认支付'
        }).then(async () => {
          const r = await Store.payOrder(o.id);
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.$message.success('支付成功，等待卖家交付后确认成交');
          this.load();
          this.loadTotals();
        }).catch(() => {}).finally(() => { this._acting = false; });
      },
      confirmDone(o) {
        if (this._acting) return;
        this._acting = true;
        this.$confirm('确认已经当面验货并完成交易？确认后商品会标记为「已售出」。', '确认成交', {
          confirmButtonText: '确认成交'
        }).then(async () => {
          const r = await Store.confirmOrder(o.id);
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.$message.success('交易完成，商品已标记为已售出');
          this.load();
          this.loadTotals();
        }).catch(() => {}).finally(() => { this._acting = false; });
      },
      cancel(o) {
        if (this._acting) return;
        this._acting = true;
        this.$prompt('取消后商品会回到「在售」，交易结束。', '取消订单', {
          inputPlaceholder: '填写取消原因（选填）',
          confirmButtonText: '确认取消',
          cancelButtonText: '再想想'
        }).then(async ({ value }) => {
          const r = await Store.cancelOrder(o.id, value, this.tab === 'sold' ? 'seller' : 'buyer');
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.$message.success('订单已取消');
          this.load();
          this.loadTotals();
        }).catch(() => {}).finally(() => { this._acting = false; });
      },
    },
    template: `
      <div class="page" v-if="me">
        <div class="container">
          <div class="page-head">
            <h2>订单中心</h2>
            <p>下单 → 模拟支付 → 确认成交，商品状态会跟着订单走：已预订 → 已售出，取消后回到在售</p>
          </div>

          <div class="order-summary">
            <div><b>{{ stats.bought }}</b><span>我买到的</span></div>
            <div><b>{{ stats.sold }}</b><span>我卖出的</span></div>
            <div><b>{{ stats.todo }}</b><span>待处理</span></div>
            <div><b>{{ Store.stats.done }}</b><span>平台已完成</span></div>
          </div>

          <div class="tab-card">
            <el-tabs v-model="tab">
              <el-tab-pane :label="'我买到的 ' + stats.bought" name="bought" />
              <el-tab-pane :label="'我卖出的 ' + stats.sold" name="sold" />
            </el-tabs>

            <div class="order-filter">
              <el-radio-group v-model="status" size="small">
                <el-radio-button label="">全部 {{ counts.all }}</el-radio-button>
                <el-radio-button label="created">待付款 {{ counts.created }}</el-radio-button>
                <el-radio-button label="paid">待交付 {{ counts.paid }}</el-radio-button>
                <el-radio-button label="done">已完成 {{ counts.done }}</el-radio-button>
                <el-radio-button label="cancelled">已取消 {{ counts.cancelled }}</el-radio-button>
              </el-radio-group>
            </div>

            <div class="order-card" v-for="o in list" :key="o.id">
              <div class="oc-head">
                <span class="oc-no">订单号 <code>{{ o.orderNo }}</code></span>
                <span class="muted">{{ Store.fullTime(o.createdAt) }}</span>
                <el-tag size="small" :type="Store.orderStatus[o.status].type" effect="light">
                  {{ Store.orderStatus[o.status].label }}
                </el-tag>
              </div>

              <div class="oc-body">
                <div class="oc-cover"
                  :style="{ background: o.item ? 'linear-gradient(135deg,' + Store.cat(o.item.category).g1 + ',' + Store.cat(o.item.category).g2 + ')' : '#f2f5f4' }">
                  <img v-if="o.item && o.item.images.length" :src="o.item.images[0].src" alt="">
                  <span v-else>{{ o.item ? Store.cat(o.item.category).emoji : '🗑️' }}</span>
                </div>
                <div class="oc-main">
                  <div class="oc-title">{{ o.item ? o.item.title : '商品已删除' }}</div>
                  <div class="muted oc-meta" v-if="o.item">
                    {{ Store.cat(o.item.category).label }} · {{ o.item.condition }} · {{ o.item.campus }}
                  </div>
                  <div class="oc-meta" v-if="o.remark">买家备注：{{ o.remark }}</div>
                  <div class="oc-meta" v-if="o.status === 'cancelled' && o.cancelReason">
                    取消原因：{{ o.cancelReason }}
                    <span class="muted">（{{ cancelByLabel(o.cancelBy) }}取消）</span>
                  </div>
                  <div class="oc-meta" v-if="o.paidAt">支付时间：{{ Store.fullTime(o.paidAt) }} · {{ o.payMethod }}</div>
                  <div class="oc-meta" v-if="o.finishedAt">成交时间：{{ Store.fullTime(o.finishedAt) }}</div>
                </div>
                <div class="oc-right">
                  <div class="oc-price">¥{{ Store.money(o.price) }}</div>
                  <div class="muted oc-party">
                    {{ tab === 'bought' ? '卖家' : '买家' }}：{{ tab === 'bought' ? o.seller.nickname : o.buyer.nickname }}
                  </div>
                </div>
              </div>

              <div class="oc-foot">
                <el-button size="small" v-if="o.item" @click="$router.push('/item/' + o.item.id)">查看商品</el-button>
                <template v-if="tab === 'bought'">
                  <el-button size="small" type="primary" v-if="o.status === 'created'" @click="pay(o)">去支付</el-button>
                  <el-button size="small" type="success" v-if="o.status === 'paid'" @click="confirmDone(o)">确认成交</el-button>
                  <el-button size="small" v-if="o.status === 'created' || o.status === 'paid'" @click="cancel(o)">取消订单</el-button>
                </template>
                <template v-else>
                  <el-button size="small" v-if="o.status === 'created' || o.status === 'paid'" @click="cancel(o)">取消订单</el-button>
                  <span class="muted oc-hint" v-if="o.status === 'created'">等待买家付款</span>
                  <span class="muted oc-hint" v-if="o.status === 'paid'">已付款，请与买家约定当面交付</span>
                </template>
              </div>
            </div>

            <div class="pager" v-if="pages > 1">
              <el-pagination background layout="prev, pager, next, total" :total="total"
                :page-size="10" :current-page="page" @current-change="page = $event" />
            </div>
            <el-empty v-if="!list.length" :description="loading ? '加载中…' : '这里还没有订单，去市场看看有什么需要的'" />
          </div>
        </div>
      </div>
      <div class="page" v-else><div class="container"><el-empty description="请先登录" /></div></div>
    `
  };

  /* ---------------- 管理后台 ---------------- */
  const AdminView = {
    data() {
      return {
        tab: 'audit',
        itemQuery: { keyword: '', category: '' },
        itemPage: 1,
        /* 商品管理走后端分页：库里 1.3 万件，前端只留当前页和总数 */
        adminRows: [], adminTotal: 0, adminPages: 1, adminLoading: false,
        /* 用户管理走后端分页：库里 2000 人，bootstrap 下发的是脱敏数据（无手机号） */
        userQuery: '',
        userPage: 1,
        userStatus: '',
        userRole: '',
        userRows: [], userTotal: 0, userLoading: false,
        userDetailVisible: false,
        userDetail: null, userDetailStat: null,
        auditPage: 1,
        noticeDialog: false,
        noticeForm: { id: '', title: '', content: '' },
        rejectDialog: false,
        rejectTarget: null,
        rejectNote: '',
        /* 数仓元数据：概览 / 血缘 / 质量，切到 tab 时按需拉 */
        dwOverview: { layers: [], recentRuns: [], quality: { PASS: 0, WARN: 0, FAIL: 0 }, tasks: [] },
        dwLineage: { nodes: [], edges: [], generatedAt: null },
        dwQuality: { daily: [], latest: [] },
        dwLayer: 'DWD',
        dwTable: '',
        dwRunLayer: 'DWD',
        dwRunning: false,
        dwTail: '',
        dwLoaded: false,
        /* Hadoop/Hive 回流结果（/api/hive）：与上面 MySQL 五层并行，互不覆盖 */
        hiveData: { available: false },
        hiveTables: [],
        hiveLoaded: false,
        opsCharts: {},
        opsRendered: false,
        /* 商品互动与页面停留（/api/stats/engagement，三张 ADS 回流表） */
        engagement: { comment: [], favorite: [], page: [] },
        kpiVals: { income: 0, doneOrders: 0, onSale: 0, userCount: 0, pv: 0, rate: 0 }
      };
    },
    computed: {
      kpiCards() {
        const v = this.kpiVals || {};
        const d = this.dashboard || {};
        const t = d.traffic || {};
        const r = d.repurchase || {};
        const prev = d.prevStats || null;
        const delta = (cur, old) => (prev && old > 0 ? (cur - old) / old * 100 : null);
        const ic = (p) => '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" '
          + 'stroke-linecap="round" stroke-linejoin="round">' + p + '</svg>';
        return [
          { key: 'income', label: '平台成交总额', text: this.fmtMoney(v.income),
            icon: ic('<rect x="2.5" y="6" width="19" height="12" rx="2"/><circle cx="12" cy="12" r="2.6"/>'),
            delta: prev ? delta(Number(d.income) || 0, Number(prev.income) || 0) : null },
          { key: 'doneOrders', label: '成交订单', text: this.fmtInt(v.doneOrders),
            icon: ic('<path d="M6 3.5h9l4 4V20.5H6z"/><path d="M15 3.5v4h4"/><path d="M9 12h6M9 16h4"/>'),
            delta: prev ? delta(Number(d.doneOrders) || 0, Number(prev.doneOrders) || 0) : null },
          { key: 'onSale', label: '在售商品', text: this.fmtInt(v.onSale),
            icon: ic('<path d="M3.5 7.5 12 3l8.5 4.5v9L12 21 3.5 16.5z"/><path d="M3.5 7.5 12 12l8.5-4.5M12 12v9"/>'),
            delta: prev ? delta(Number(d.onSale) || 0, Number(prev.onSale) || 0) : null },
          { key: 'userCount', label: '注册用户', text: this.fmtInt(v.userCount),
            icon: ic('<circle cx="12" cy="8" r="3.6"/><path d="M4.5 20c0-4 3.4-6.4 7.5-6.4S19.5 16 19.5 20"/>'),
            delta: prev ? delta(Number(d.userCount) || 0, Number(prev.userCount) || 0) : null },
          { key: 'pv', label: '30 天浏览量', text: this.fmtInt(v.pv),
            icon: ic('<path d="M2 12s3.6-6.5 10-6.5S22 12 22 12s-3.6 6.5-10 6.5S2 12 2 12z"/><circle cx="12" cy="12" r="2.8"/>'),
            delta: prev ? delta(Number(t.pv) || 0, Number(prev.pv) || 0) : null },
          { key: 'rate', label: '30 日复购率', text: this.fmtPct(v.rate),
            icon: ic('<path d="M20 11a8 8 0 0 0-13.7-5.3L4 8"/><path d="M4 4v4h4"/><path d="M4 13a8 8 0 0 0 13.7 5.3L20 16"/><path d="M20 20v-4h-4"/>'),
            delta: prev ? delta(Number(r.rate) || 0, Number(prev.rate) || 0) : null }
        ];
      },
      me() { return Store.currentUser; },
      stats() { return Store.stats; },
      pendingList() { return Store.queryItems({ scope: 'admin', status: 'pending', sort: 'latest' }); },
      pendingPaged() { return Store.pageOf(this.pendingList, this.auditPage, 6); },
      allItems() { return this.adminRows; },
      itemPaged() {
        return { rows: this.adminRows, total: this.adminTotal,
          pages: this.adminPages, page: this.itemPage };
      },
      users() { return this.userRows; },
      announces() { return Store.announces; },
      catCounts() { return Store.categoryCounts; },
      dashboard() { return Store.dashboard; },
      trafficTrend() {
        const t = this.dashboard && this.dashboard.traffic;
        return (t && t.trend) || [];
      },
      trafficMaxPv() {
        return this.trafficTrend.reduce((m, d) => Math.max(m, d.pv || 0), 1);
      },
      weekdayAvgPv() {
        const t = this.trafficTrend; if (!t.length) return 0;
        const y = new Date().getFullYear();
        const wk = t.filter((d) => { const [m, dd] = d.day.split('/').map(Number); const w = new Date(y, m - 1, dd).getDay(); return w > 0 && w < 6; });
        return wk.length ? Math.round(wk.reduce((s, d) => s + d.pv, 0) / wk.length) : 0;
      },
      weekendAvgPv() {
        const t = this.trafficTrend; if (!t.length) return 0;
        const y = new Date().getFullYear();
        const we = t.filter((d) => { const [m, dd] = d.day.split('/').map(Number); const w = new Date(y, m - 1, dd).getDay(); return w === 0 || w === 6; });
        return we.length ? Math.round(we.reduce((s, d) => s + d.pv, 0) / we.length) : 0;
      },
      trafficPeak() {
        return this.trafficTrend.reduce((a, d) => (d.pv > (a ? a.pv : -1) ? d : a), null);
      },
      dashboardSource() {
        // Vue 会把 reactive 对象里的 ref 自动解包，这里两种形态都要兼容
        const d = Store.adsDashboard && (Store.adsDashboard.value || Store.adsDashboard);
        return d ? (d.source || 'ads') : 'local';
      },
      /* 分类环形图的 conic-gradient 分段 */
      donutStyle() {
        const rows = this.dashboard.byCategory.filter((c) => c.count > 0);
        const total = rows.reduce((s, c) => s + c.count, 0) || 1;
        let acc = 0;
        const stops = rows.map((c) => {
          const from = acc / total * 100;
          acc += c.count;
          const to = acc / total * 100;
          return `${c.color} ${from.toFixed(1)}% ${to.toFixed(1)}%`;
        });
        return { background: `conic-gradient(${stops.join(',') || '#e8f4ef 0% 100%'})` };
      },
      dwPicked() {
        if (!this.dwTable) return null;
        return this.dwLineage.nodes.find((n) => n.table === this.dwTable) || null;
      },
      dayTrend() {
        // ADS 的 7 日趋势只落「当天有订单」的日期，没订单的那天直接缺行；
        // 图上是少一根柱子、标签也断号。这里以最后一天为右端往前推 7 天补齐，
        // 缺的日期补 0，柱数固定 7 根（orders/done 为 0，label 沿用 M/D 写法）。
        const src = this.dashboard.days || [];
        if (!src.length) return [];
        const last = String(src[src.length - 1].label || '').match(/^(\d{1,2})\/(\d{1,2})$/);
        if (!last) return src;
        const now = new Date();
        const mon = Number(last[1]);
        const day = Number(last[2]);
        let end = new Date(now.getFullYear(), mon - 1, day);
        if (end.getTime() - now.getTime() > 86400000) {
          end = new Date(now.getFullYear() - 1, mon - 1, day);  // 跨年：1 月的标签去年
        }
        const byLabel = {};
        src.forEach((d) => { byLabel[d.label] = d; });
        const out = [];
        for (let i = 6; i >= 0; i -= 1) {
          const d = new Date(end.getFullYear(), end.getMonth(), end.getDate() - i);
          const label = (d.getMonth() + 1) + '/' + d.getDate();
          out.push(byLabel[label] || { label: label, orders: 0, done: 0 });
        }
        return out;
      },
      maxDayOrders() {
        return Math.max(1, ...this.dayTrend.map((d) => d.orders));
      },
      maxMonthOrders() {
        return Math.max(1, ...(this.dashboard.monthlyOrders || []).map((m) => m.orders));
      }
    },
    watch: {
      '$route.query.tab'(v) { if (v) this.tab = v; },
      tab(v) {
        if (v === 'stats' || v === 'analysis') { Store.loadDashboard(); this.loadHive(); }
        if (v === 'ops') {
          this.resetKpi();
          Promise.all([Store.loadDashboard().catch(() => {}), this.loadEngagement()]).then(() => {
            this.$nextTick(() => this.renderOpsCharts());
          });
        } else {
          this.disposeOpsCharts();
        }
        if (v === 'users' && !this.userRows.length) this.loadAdminUsers();
        if (v === 'dw') {
          // 每次进数仓页都重拉：Hive 重跑后行数、血缘、质检都会变，缓存一次就看不到新数据
          this.loadDw();
          // Hive 回流是另一套数据（Hadoop 跑完才更新），每次进数仓页都重拉一次
          this.loadHive();
        }
      },
      'itemQuery.keyword'() { this.itemPage = 1; this.scheduleItemSearch(); },
      'itemQuery.category'() { this.itemPage = 1; this.loadAdminItems(); },
      itemPage() { this.loadAdminItems(); },
      userQuery() { this.scheduleUserSearch(); },
      userStatus() { this.searchUsers(); },
      userRole() { this.searchUsers(); },
    },
    mounted() {
      if (this.$route.query.tab) this.tab = this.$route.query.tab;
      // 商品管理首屏：只拉第 1 页 8 条，不依赖 bootstrap 下发的首屏数据
      this.loadAdminItems();
      if (this.tab === 'users') this.loadAdminUsers();
      // 留存曲线也来自同一份大屏快照，进后台顺手拉一次（失败自动回退）
      Store.loadDashboard();
      // 数仓那台虚拟机的回流结果（没跑过 9 号脚本时接口返回 available=false）
      this.loadHive();
    },
    methods: {
      /* ---------------- 运营大屏（ECharts） ---------------- */
      /* 商品互动与页面停留：三张 ADS 表一次拉回（留言热度 / 收藏转化 / 页面 PV） */
      async loadEngagement() {
        try {
          const r = await Api.statsEngagement();
          if (r && (r.comment || r.favorite || r.page)) {
            this.engagement = { comment: r.comment || [],
                                favorite: r.favorite || [],
                                page: r.page || [] };
          }
        } catch (e) {
          this.engagement = { comment: [], favorite: [], page: [] };
        }
      },
      /* ECharts 按需加载：首屏不再引 326KB 的 vendor，进大屏页才拉一次；
         加载失败置 __echartsFailed，后续调用不再重发请求 */
      ensureEcharts() {
        if (window.echarts) return Promise.resolve();
        if (window.__echartsFailed) return Promise.resolve();
        if (!window.__echartsLoading) {
          window.__echartsLoading = new Promise((resolve) => {
            const s = document.createElement('script');
            s.src = (window.__ASSET_BASE || '') + '/vendor/echarts.min.js';
            s.async = true;
            s.onload = () => {
              window.__echartsLoading = null;
              if (!window.echarts) window.__echartsFailed = true;
              resolve();
            };
            s.onerror = () => {
              window.__echartsFailed = true;
              window.__echartsLoading = null;
              resolve();
            };
            document.head.appendChild(s);
          });
        }
        return window.__echartsLoading;
      },
      opsChart(id) {
        const el = document.getElementById(id);
        if (!el || !window.echarts) return null;
        if (!this.opsCharts[id]) {
          const inst = window.echarts.init(el);
          // 容器尺寸一变（全屏、窗口缩放、分栏变化）立即重算画布
          if (window.ResizeObserver) {
            const ro = new ResizeObserver(() => { try { inst.resize(); } catch (e) {} });
            ro.observe(el);
            inst.__ro = ro;
          }
          this.opsCharts[id] = inst;
        }
        return this.opsCharts[id];
      },
      opsBase() {
        return {
          backgroundColor: 'transparent',
          // 大屏九张图共用这一份基座。关掉入场动画：投影、录屏、后台预渲染等
          // 环境里 requestAnimationFrame 可能不推进，动画帧停在起点，柱高与半径
          // 都是 0，画面上只剩坐标轴和图例。数据大屏本来就该秒出，动画不是必需。
          animation: false,
          textStyle: { color: '#c8e8ff', fontFamily: 'inherit' },
          tooltip: {
            trigger: 'item',
            backgroundColor: 'rgba(4,15,35,.96)',
            borderColor: 'rgba(0,212,255,.55)',
            textStyle: { color: '#eaf7ff' }
          },
          legend: { textStyle: { color: '#8fc9ea' }, top: 0 },
          grid: { left: 48, right: 24, top: 42, bottom: 36 }
        };
      },
      opsEmpty(hasData) {
        return hasData ? [] : [{
          type: 'text', left: 'center', top: 'middle', silent: true,
          style: { text: '暂无数据', fill: '#6f8f85', fontSize: 14 }
        }];
      },
      /* ---------------- 运营大屏：数字与格式化 ---------------- */
      fmtMoney(v) {
        const n = Number(v) || 0;
        return '¥' + n.toLocaleString('zh-CN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
      },
      fmtInt(v) { return Math.round(Number(v) || 0).toLocaleString('zh-CN'); },
      fmtPct(v) { return ((Number(v) || 0) * 100).toFixed(1) + '%'; },
      // KPI 归零：每次进入大屏先显示 0，等数据到位再往上滚
      resetKpi() {
        if (this._kpiTimer) { clearInterval(this._kpiTimer); this._kpiTimer = 0; }
        this.kpiVals = { income: 0, doneOrders: 0, onSale: 0, userCount: 0, pv: 0, rate: 0 };
      },
      // KPI 数字从 0 滚到目标值；目标取自 dashboard 现有字段。
      // 用定时器推进而不是 requestAnimationFrame：标签页被判定不可见时 rAF 会挂起，
      // 恢复后一次跳到终点，等于没有动画。
      startKpiAnim() {
        if (this._kpiTimer) { clearInterval(this._kpiTimer); this._kpiTimer = 0; }
        const d = this.dashboard || {};
        const t = d.traffic || {};
        const r = d.repurchase || {};
        const goal = {
          income: Number(d.income) || 0,
          doneOrders: Number(d.doneOrders) || 0,
          onSale: Number(d.onSale) || 0,
          userCount: Number(d.userCount) || 0,
          pv: Number(t.pv) || 0,
          rate: Number(r.rate) || 0
        };
        const keys = Object.keys(goal);
        const t0 = performance.now();
        const dur = 1000;
        const zero = {};
        keys.forEach(k => { zero[k] = 0; });
        this.kpiVals = zero;
        this._kpiTimer = setInterval(() => {
          const p = Math.min(1, (performance.now() - t0) / dur);
          const e = 1 - Math.pow(1 - p, 3);
          const next = {};
          keys.forEach(k => { next[k] = goal[k] * e; });
          this.kpiVals = next;
          if (p >= 1) { clearInterval(this._kpiTimer); this._kpiTimer = 0; }
        }, 33);
      },
      // 容器尺寸变了（全屏、窗口缩放）就按新尺寸重建画布
      rebuildOpsCharts() {
        Object.keys(this.opsCharts || {}).forEach((id) => {
          try { if (this.opsCharts[id].__ro) this.opsCharts[id].__ro.disconnect(); } catch (err) {}
          try { this.opsCharts[id].dispose(); } catch (err) {}
          delete this.opsCharts[id];
        });
        this.opsRendered = false;
        this.renderOpsCharts(true);
      },
      // 面板全屏：单击按钮铺满改窗，再点还原；画布按新容器尺寸重建
      zoomPanel(e) {
        const btn = e && e.currentTarget;
        const panel = btn && btn.closest('.ops-panel');
        if (!panel) return;
        const on = panel.classList.toggle('ops-panel--zoom');
        if (btn) btn.textContent = on ? '✕' : '⛶';
        const rebuild = () => this.rebuildOpsCharts();
        setTimeout(rebuild, 120);
      },
      renderOpsCharts(keepKpi) {
        if (!window.echarts) {
          if (window.__echartsFailed) return;
          this.ensureEcharts().then(() => this.renderOpsCharts(keepKpi));
          return;
        }
        const host = document.getElementById('opsTrend');
        if (!host) return;
        this.opsRendered = true;
        if (!keepKpi) this.startKpiAnim();
        const d = this.dashboard || {};
        const base = this.opsBase();

        // 1) 近 7 日订单趋势：下单数（青柱）+ 成交数（暖橙线），十字准星对比
        const days = this.dayTrend;   // 缺订单的日期已补 0，横轴固定 7 天
        const trend = this.opsChart('opsTrend');
        if (trend) trend.setOption({
          ...base,
          tooltip: { ...base.tooltip, trigger: 'axis' },
          axisPointer: { type: 'cross', label: { backgroundColor: '#0b2b45', color: '#c8e8ff' } },
          legend: { data: ['下单数', '成交数'], textStyle: { color: '#8fc9ea' }, top: 0 },
          grid: { left: 44, right: 20, top: 42, bottom: 30 },
          xAxis: {
            type: 'category', data: days.map(x => x.label),
            axisLine: { lineStyle: { color: 'rgba(0,212,255,.35)' } },
            axisLabel: { color: '#8fc9ea' }
          },
          yAxis: {
            type: 'value',
            splitLine: { lineStyle: { color: 'rgba(0,212,255,.07)' } },
            axisLabel: { color: '#8fc9ea' }
          },
          series: [
            { name: '下单数', type: 'bar', barMaxWidth: 26,
              data: days.map(x => x.orders),
              itemStyle: { color: '#00d4ff', borderRadius: [4, 4, 0, 0] } },
            { name: '成交数', type: 'line', smooth: true, symbolSize: 7,
              data: days.map(x => x.done),
              lineStyle: { color: '#ff9f43', width: 3 },
              itemStyle: { color: '#ff9f43' } }
          ],
          graphic: this.opsEmpty(days.length)
        }, true);

        // 2) 商品类目分布：占比不足 3% 并入「其他」，避免标签互相遮挡
        const rawCats = (d.byCategory || []).filter(x => Number(x.count) > 0);
        const catTotal = rawCats.reduce((s, x) => s + Number(x.count), 0);
        const cats = [];
        let otherCnt = 0;
        rawCats.forEach((x) => {
          if (catTotal && Number(x.count) / catTotal < 0.03) otherCnt += Number(x.count);
          else cats.push(x);
        });
        if (otherCnt > 0) cats.push({ label: '其他', count: otherCnt });
        const pieColors = ['#00d4ff', '#0066ff', '#7c4dff', '#ff4d94', '#ffb347', '#00e5c0', '#4d9fff', '#b06cff', '#5c7cfa'];
        const pie = this.opsChart('opsCategory');
        if (pie) pie.setOption({
          ...base,
          tooltip: { ...base.tooltip, formatter: p => p.name + '：' + p.value + ' 件（' + p.percent + '%）' },
          series: [{
            name: '商品数', type: 'pie', roseType: 'radius', radius: ['24%', '56%'], center: ['50%', '54%'],
            avoidLabelOverlap: true, minShowLabelAngle: 12,
            labelLayout: { hideOverlap: true },
            label: { color: '#c8e8ff', fontSize: 11, formatter: '{b}\n{d}%', alignTo: 'edge', edgeDistance: 2 },
            labelLine: { length: 8, length2: 8, lineStyle: { color: 'rgba(0,212,255,.4)' } },
            itemStyle: { borderColor: '#040b1a', borderWidth: 2, borderRadius: 4 },
            data: cats.map((x, i) => ({
              name: x.label, value: x.count,
              itemStyle: { color: pieColors[i % pieColors.length] }
            }))
          }],
          graphic: this.opsEmpty(cats.length)
        }, true);

        // 3) 校区成交对比：柱顶金额 + 悬浮显示占全平台比重
        // tooltip 走 axis：逐项触发时 ECharts 会对柱顶标签取 itemVisual，渐变柱拿不到样式会抛错
        const campus = d.campusRank || [];
        const campusTotal = campus.reduce((s, x) => s + Number(x.income || 0), 0);
        const campusChart = this.opsChart('opsCampus');
        if (campusChart) campusChart.setOption({
          ...base,
          tooltip: { ...base.tooltip, trigger: 'axis', axisPointer: { type: 'shadow' },
            formatter: (ps) => {
              const p = Array.isArray(ps) ? ps[0] : ps;
              if (!p) return '';
              return p.name + '<br/>成交额 ' + (p.value / 10000).toFixed(1) + ' 万（占全平台 '
                + (campusTotal ? (p.value / campusTotal * 100).toFixed(1) : '0.0') + '%）';
            } },
          grid: { left: 56, right: 24, top: 36, bottom: 44 },
          xAxis: {
            type: 'category', data: campus.map(x => x.campus),
            axisLine: { lineStyle: { color: 'rgba(0,212,255,.35)' } },
            axisLabel: { color: '#8fc9ea', interval: 0 }
          },
          yAxis: {
            type: 'value', name: '成交额（万元）',
            nameTextStyle: { color: '#8fc9ea' },
            splitLine: { lineStyle: { color: 'rgba(0,212,255,.07)' } },
            axisLabel: { color: '#8fc9ea', formatter: v => (v / 10000).toFixed(1) }
          },
          series: [{
            type: 'bar', barMaxWidth: 34,
            data: campus.map(x => x.income),
            itemStyle: {
              color: {
                type: 'linear', x: 0, y: 0, x2: 0, y2: 1,
                colorStops: [{ offset: 0, color: '#00d4ff' }, { offset: 1, color: '#0055ff' }]
              },
              borderRadius: [5, 5, 0, 0]
            },
            label: { show: true, position: 'top', color: '#c8e8ff',
              formatter: p => (p.value < 1000 ? Math.round(p.value) + '元' : (p.value / 10000).toFixed(1) + '万') }
          }],
          graphic: this.opsEmpty(campus.length)
        }, true);

        // 4) 交易转化漏斗：右侧标环节转化率（取 conv_rate，与数据分析页同口径）
        const funnel = d.funnel || [];
        const funnelChart = this.opsChart('opsFunnel');
        if (funnelChart) funnelChart.setOption({
          ...base,
          tooltip: { ...base.tooltip,
            formatter: p => p.name + '<br/>用户 ' + p.value + ' 人 / 事件 ' + (p.data.events || 0) + ' 次'
              + (p.data.rate !== null && p.data.rate !== undefined ? '<br/>环节转化 ' + (p.data.rate * 100).toFixed(1) + '%' : '') },
          series: [{
            type: 'funnel', left: '6%', width: '58%', top: 24, bottom: 16,
            minSize: '26%', gap: 3, sort: 'descending',
            label: { position: 'right', color: '#c8e8ff', fontSize: 11, lineHeight: 15,
              formatter: p => p.name + ' ' + p.value
                + (p.data.rate !== null && p.data.rate !== undefined && p.data.rate < 1
                    ? '\n环节转化 ' + (p.data.rate * 100).toFixed(1) + '%' : '') },
            labelLine: { length: 8, length2: 6, lineStyle: { color: 'rgba(0,212,255,.35)' } },
            itemStyle: { borderColor: '#040b1a', borderWidth: 2, borderRadius: 5 },
            data: funnel.map((x, i) => ({
              name: x.step_name, value: x.user_cnt,
              events: x.event_cnt,
              rate: (x.conv_rate === null || x.conv_rate === undefined) ? null : Number(x.conv_rate),
              itemStyle: { color: ['#00d4ff', '#00b8ff', '#7c4dff', '#d97757'][i % 4] }
            }))
          }],
          graphic: this.opsEmpty(funnel.length)
        }, true);

        // 5) 卖家成交 TOP 10：横条长度按成交额（元）排，单数作为副标
        // 为什么不用单数做主指标：单日/少量数据下前 10 名往往都是「1 单」，柱长全一样，
        // 图完全看不出差异；成交额能把同样 1 单但价格 20 元和 500 元的卖家区分开。
        const sellers = (d.sellerRank || []).slice()
          .sort((a, b) => Number(b.income || 0) - Number(a.income || 0))
          .slice(0, 10).reverse();
        const medal = ['#ffd54a', '#cfd8e3', '#e0874a'];
        const sellerChart = this.opsChart('opsSeller');
        if (sellerChart) sellerChart.setOption({
          ...base,
          // tooltip 走 axis：逐项触发（trigger: 'item'）时 ECharts 对柱元素取 itemVisual 拿不到样式，
          // 控制台抛 Cannot read properties of undefined (reading 'fill')，提示框也出不来
          tooltip: { ...base.tooltip, trigger: 'axis', axisPointer: { type: 'shadow' },
            formatter: (ps) => {
              const p = Array.isArray(ps) ? ps[0] : ps;
              if (!p) return '';
              const rank = sellers.length - p.dataIndex;
              const row = sellers[p.dataIndex] || {};
              return p.name + '<br/>成交额 ¥' + (Number(row.income || 0)).toFixed(2)
                + '<br/>成交 ' + (row.sold || 0) + ' 单'
                + (rank <= 3 ? '（第 ' + rank + ' 名）' : '');
            } },
          grid: { left: 100, right: 96, top: 18, bottom: 26 },
          xAxis: {
            type: 'value',
            splitLine: { lineStyle: { color: 'rgba(0,212,255,.07)' } },
            axisLabel: { color: '#8fc9ea', formatter: v => '¥' + v }
          },
          yAxis: {
            type: 'category', data: sellers.map(x => x.nickname),
            axisLine: { show: false }, axisTick: { show: false },
            axisLabel: { color: '#c8e8ff', width: 84, overflow: 'truncate' }
          },
          series: [{
            type: 'bar', barMaxWidth: 14,
            data: sellers.map((x, i) => {
              const rank = sellers.length - i;
              return {
                value: Number(x.income || 0),
                rank: rank,
                itemStyle: { color: rank <= 3 ? medal[rank - 1] : '#00b8ff', borderRadius: [0, 4, 4, 0] }
              };
            }),
            label: { show: true, position: 'right', color: '#c8e8ff',
              formatter: p => {
                const row = sellers[p.dataIndex] || {};
                return (p.data.rank <= 3 ? 'No.' + p.data.rank + '  ' : '')
                  + '¥' + (Number(row.income || 0)).toFixed(0) + ' · ' + (row.sold || 0) + ' 单';
              } }
          }],
          graphic: this.opsEmpty(sellers.length)
        }, true);

        // 6) 流量 PV / UV 趋势：UV 走右轴，避免被 PV 量级压平
        const traffic = (d.traffic && d.traffic.trend) || [];
        const trafficChart = this.opsChart('opsTraffic');
        if (trafficChart) trafficChart.setOption({
          ...base,
          tooltip: { ...base.tooltip, trigger: 'axis' },
          axisPointer: { type: 'cross', label: { backgroundColor: '#0b2b45', color: '#c8e8ff' } },
          legend: { data: ['PV', 'UV'], textStyle: { color: '#8fc9ea' }, top: 0 },
          grid: { left: 52, right: 46, top: 42, bottom: 30 },
          xAxis: {
            type: 'category', boundaryGap: false, data: traffic.map(x => x.label || x.day),
            axisLine: { lineStyle: { color: 'rgba(0,212,255,.35)' } },
            axisLabel: { color: '#8fc9ea', interval: Math.max(0, Math.ceil(traffic.length / 8) - 1) }
          },
          yAxis: [
            { type: 'value', name: 'PV',
              nameTextStyle: { color: '#00d4ff', padding: [0, 0, 0, -28] },
              splitLine: { lineStyle: { color: 'rgba(0,212,255,.07)' } },
              axisLabel: { color: '#8fc9ea' } },
            { type: 'value', name: 'UV', position: 'right',
              nameTextStyle: { color: '#ff9f43' },
              splitLine: { show: false },
              axisLabel: { color: '#ff9f43' } }
          ],
          series: [
            { name: 'PV', type: 'line', smooth: true, symbol: 'circle', symbolSize: 5,
              data: traffic.map(x => x.pv), lineStyle: { color: '#00d4ff', width: 3 },
              itemStyle: { color: '#00d4ff' },
              areaStyle: { color: {
                type: 'linear', x: 0, y: 0, x2: 0, y2: 1,
                colorStops: [{ offset: 0, color: 'rgba(0,212,255,.32)' },
                             { offset: 1, color: 'rgba(0,212,255,0)' }]
              } } },
            { name: 'UV', type: 'line', smooth: true, symbol: 'circle', symbolSize: 5, yAxisIndex: 1,
              data: traffic.map(x => x.uv), lineStyle: { color: '#ff9f43', width: 2 },
              itemStyle: { color: '#ff9f43' } }
          ],
          graphic: this.opsEmpty(traffic.length)
        }, true);

        // 7) 类目留言热度 TOP：横向条，条右写留言总数，悬浮看涉及商品数/平均字数
        const cmts = (this.engagement.comment || []).slice().reverse();
        const cmChart = this.opsChart('opsComment');
        if (cmChart) cmChart.setOption({
          ...base,
          tooltip: { ...base.tooltip, trigger: 'axis', axisPointer: { type: 'shadow' },
            formatter: (ps) => {
              const p = Array.isArray(ps) ? ps[0] : ps;
              if (!p) return '';
              const r = cmts[p.dataIndex] || {};
              return (r.category || r.title || '') + ' 类目<br/>留言 ' + p.value + ' 条 · '
                + '涉及 ' + (r.goodsCnt || 0) + ' 件商品'
                + '<br/>平均 ' + (r.avgLen || 0) + ' 字/条';
            } },
          grid: { left: 122, right: 66, top: 16, bottom: 24 },
          xAxis: { type: 'value',
            splitLine: { lineStyle: { color: 'rgba(0,212,255,.07)' } },
            axisLabel: { color: '#8fc9ea' } },
          yAxis: { type: 'category', data: cmts.map(x => x.title),
            axisLine: { show: false }, axisTick: { show: false },
            axisLabel: { color: '#c8e8ff', width: 108, overflow: 'truncate', fontSize: 11 } },
          series: [{
            type: 'bar', barMaxWidth: 13, data: cmts.map(x => x.cnt),
            itemStyle: {
              color: { type: 'linear', x: 0, y: 0, x2: 1, y2: 0,
                colorStops: [{ offset: 0, color: '#7c4dff' }, { offset: 1, color: '#00d4ff' }] },
              borderRadius: [0, 4, 4, 0]
            },
            label: { show: true, position: 'right', color: '#c8e8ff', fontSize: 11,
              formatter: p => p.value + ' 条' }
          }],
          graphic: this.opsEmpty(cmts.length)
        }, true);

        // 8) 收藏 → 成交转化：按类目汇总「有收藏的商品数」与「其中已成交的商品数」
        // 单日粒度下这批商品的收藏数清一色是 1、成交数也清一色是 1，逐商品散点
        // 无论怎么画都会整片压在 100% 一格上，没有可读性；改按类目汇总后，纵轴
        // 是件数，类目之间的量级差异能正常体现，转化率由 tooltip 按类目给出。
        const CAT_CN = { digital: '闲置数码', appliance: '电器日用', book: '图书教材',
          ticket: '票券小物', sport: '运动棋牌', beauty: '美妆衣物', commute: '校园代步' };
        const favs = (this.engagement.favorite || []).slice();
        const favMap = {};
        favs.forEach(r => {
          const k = r.category || 'other';
          if (!favMap[k]) favMap[k] = { cat: CAT_CN[k] || k, fav: 0, sold: 0, n: 0 };
          favMap[k].fav += Number(r.fav || 0);
          favMap[k].sold += Number(r.sold || 0);
          favMap[k].n += 1;
        });
        const favCats = Object.values(favMap).sort((a, b) => b.fav - a.fav);
        const favChart = this.opsChart('opsFavorite');
        if (favChart) favChart.setOption({
          ...base,
          tooltip: { ...base.tooltip, trigger: 'axis', axisPointer: { type: 'shadow' },
            formatter: (ps) => {
              const k = favCats[(ps[0] || {}).dataIndex] || {};
              return (k.cat || '') + '<br/>收藏商品 ' + k.n + ' 个 · 收藏 ' + k.fav + ' 次'
                + '<br/>已成交 ' + k.sold + ' 件 · 转化 '
                + (k.fav ? (k.sold / k.fav * 100).toFixed(1) : '0.0') + '%';
            } },
          legend: { data: ['收藏', '成交'], textStyle: { color: '#8fc9ea' }, top: 4, right: 8 },
          grid: { left: 48, right: 20, top: 44, bottom: 46 },
          xAxis: { type: 'category', data: favCats.map(x => x.cat),
            axisLabel: { color: '#8fc9ea', fontSize: 10, interval: 0, rotate: 20 },
            axisTick: { show: false },
            axisLine: { lineStyle: { color: 'rgba(0,212,255,.18)' } } },
          yAxis: { type: 'value', name: '件', nameTextStyle: { color: '#8fc9ea' },
            splitLine: { lineStyle: { color: 'rgba(0,212,255,.07)' } },
            axisLabel: { color: '#8fc9ea' } },
          series: [
            { name: '收藏', type: 'bar', barMaxWidth: 16, data: favCats.map(x => x.fav),
              itemStyle: { color: { type: 'linear', x: 0, y: 0, x2: 0, y2: 1,
                colorStops: [{ offset: 0, color: '#00d4ff' }, { offset: 1, color: 'rgba(0,212,255,.3)' }] },
                borderRadius: [3, 3, 0, 0] } },
            { name: '成交', type: 'bar', barMaxWidth: 16, data: favCats.map(x => x.sold),
              itemStyle: { color: { type: 'linear', x: 0, y: 0, x2: 0, y2: 1,
                colorStops: [{ offset: 0, color: '#ff9f43' }, { offset: 1, color: 'rgba(255,159,67,.3)' }] },
                borderRadius: [3, 3, 0, 0] } }
          ],
          graphic: this.opsEmpty(favCats.length)
        }, true);

        // 9) 页面停留 TOP：横条是 PV，条右标「PV / 平均停留秒」
        const pgs = (this.engagement.page || []).slice().reverse();
        const pgChart = this.opsChart('opsPage');
        if (pgChart) pgChart.setOption({
          ...base,
          tooltip: { ...base.tooltip, trigger: 'axis', axisPointer: { type: 'shadow' },
            formatter: (ps) => {
              const p = Array.isArray(ps) ? ps[0] : ps;
              if (!p) return '';
              const r = pgs[p.dataIndex] || {};
              return (r.pageId || '') + '<br/>PV ' + r.pv + ' · UV ' + r.uv
                + '<br/>平均停留 ' + r.avgDuration + ' 秒';
            } },
          grid: { left: 82, right: 74, top: 16, bottom: 24 },
          xAxis: { type: 'value',
            splitLine: { lineStyle: { color: 'rgba(0,212,255,.07)' } },
            axisLabel: { color: '#8fc9ea' } },
          yAxis: { type: 'category', data: pgs.map(x => x.pageId),
            axisLine: { show: false }, axisTick: { show: false },
            axisLabel: { color: '#c8e8ff', fontSize: 11 } },
          series: [{
            type: 'bar', barMaxWidth: 13, data: pgs.map(x => x.pv),
            itemStyle: {
              color: { type: 'linear', x: 0, y: 0, x2: 1, y2: 0,
                colorStops: [{ offset: 0, color: '#0066ff' }, { offset: 1, color: '#00e5c0' }] },
              borderRadius: [0, 4, 4, 0]
            },
            label: { show: true, position: 'right', color: '#c8e8ff', fontSize: 11,
              formatter: (p) => p.value + ' / ' + (pgs[p.dataIndex] ? pgs[p.dataIndex].avgDuration : 0) + 's' }
          }],
          graphic: this.opsEmpty(pgs.length)
        }, true);
      },
      disposeOpsCharts() {
        if (this._kpiTimer) { clearInterval(this._kpiTimer); this._kpiTimer = 0; }
        Object.keys(this.opsCharts || {}).forEach(id => {
          try { if (this.opsCharts[id].__ro) this.opsCharts[id].__ro.disconnect(); } catch (e) {}
          try { this.opsCharts[id].dispose(); } catch (e) {}
          delete this.opsCharts[id];
        });
        this.opsRendered = false;
      },
      /* ---------------- Hadoop/Hive 回流（只读） ---------------- */
      async loadHive() {
        try {
          const [ov, tb] = await Promise.all([Api.hiveOverview(), Api.hiveTables()]);
          if (ov && !ov.detail) this.hiveData = ov;
          if (tb && tb.tables) this.hiveTables = tb.tables;
          this.hiveLoaded = true;
        } catch (e) { /* 数仓未跑或虚拟机没开：静默降级，不影响其他卡片 */ }
      },
      /* ---- 质检日历：一天一格 ---- */
      /* 格内写「日期 / 通过率 / 通过数÷规则数」，颜色只区分通过 / 告警 / 失败 / 当天没跑 */
      qualityTotal(d) { return (d.pass || 0) + (d.warn || 0) + (d.fail || 0); },
      qualityAbnormal(d) { return (d.warn || 0) + (d.fail || 0); },
      qualityRate(d) {
        const t = this.qualityTotal(d);
        return t ? Math.round((d.pass || 0) / t * 100) + '%' : '—';
      },
      qualityRuleTotal() {
        return ((this.dwQuality && this.dwQuality.daily) || [])
          .reduce((s, d) => s + this.qualityTotal(d), 0);
      },
      qualityAvgRate() {
        const list = (this.dwQuality && this.dwQuality.daily) || [];
        const tot = list.reduce((s, d) => s + this.qualityTotal(d), 0);
        if (!tot) return '—';
        const pass = list.reduce((s, d) => s + (d.pass || 0), 0);
        return (Math.round(pass / tot * 1000) / 10) + '%';
      },
      qualityCells() {
        const list = (this.dwQuality && this.dwQuality.daily) || [];
        if (!list.length) return [];
        const map = {};
        list.forEach((d) => { map[d.day] = d; });
        /* 以最后一天为右端往前铺满 30 格：中间缺的天补「无任务」，断档不被折叠掉 */
        const end = new Date(list[list.length - 1].day + 'T00:00:00');
        const pad = (n) => String(n).padStart(2, '0');
        const cells = [];
        for (let i = 29; i >= 0; i--) {
          const t = new Date(end.getTime() - i * 86400000);
          const day = `${t.getFullYear()}-${pad(t.getMonth() + 1)}-${pad(t.getDate())}`;
          const d = map[day];
          if (!d) {
            cells.push({ day, label: day.slice(5), rate: '—', detail: '无任务', cls: 'empty',
              tip: `${day} 没有质检记录（当天没跑批或没落库）` });
            continue;
          }
          const cls = (d.fail || 0) > 0 ? 'fail' : (this.qualityAbnormal(d) > 0 ? 'warn' : '');
          cells.push({ day, label: day.slice(5), rate: this.qualityRate(d),
            detail: `${d.pass}/${this.qualityTotal(d)}`, cls, tip: this.qualityTip(d) });
        }
        return cells;
      },
      qualityCleanDays() {
        return ((this.dwQuality && this.dwQuality.daily) || [])
          .filter((d) => this.qualityAbnormal(d) === 0).length;
      },
      qualityBadTotal() {
        return ((this.dwQuality && this.dwQuality.daily) || [])
          .reduce((s, d) => s + this.qualityAbnormal(d), 0);
      },
      qualityTip(d) {
        const t = this.qualityTotal(d);
        return `${d.day} 共 ${t} 条规则 · PASS ${d.pass} · WARN ${d.warn} · FAIL ${d.fail}`;
      },
      /* ---------------- 数仓元数据 ---------------- */
      async loadDw() {
        try {
          const [ov, ln, qu] = await Promise.all([Api.dwOverview(), Api.dwLineage(), Api.dwQuality(30)]);
          if (ov && !ov.detail) this.dwOverview = ov;
          if (ln && !ln.detail) this.dwLineage = ln;
          if (qu && !qu.detail) this.dwQuality = qu;
          if (!this.dwTable && this.dwLineage.nodes.length) {
          /* 默认挑一张"上下游都非空"的中间表，一进来就能看到完整链路 */
          const mid = this.dwLineage.nodes.find((n) => n.upstream.length && n.downstream.length
            && n.layer === 'DWD');
          this.dwTable = mid ? mid.table : this.dwLineage.nodes[0].table;
        }
        this.dwLoaded = true;
        } catch (e) { /* 数仓未部署时静默降级，不弹错 */ }
      },
      fmtRows(n) {
        n = Number(n || 0);
        if (n >= 10000) return (n / 10000).toFixed(1) + ' 万';
        return String(n);
      },
      async runDw() {
        this.dwRunning = true;
        try {
          const payload = this.dwRunLayer === 'ALL' ? { all: true } : { layer: this.dwRunLayer };
          const r = await Api.dwRun(payload);
          if (!r.ok) {
            this.$message.error(r.detail || r.msg || '启动失败');
            this.dwRunning = false;
            return;
          }
          const what = this.dwRunLayer === 'ALL'
            ? '全链'
            : this.dwRunLayer + ' 层（自动补上游）';
          this.$message.success('已开始装载 ' + what + '，Hive 跑完才结束，期间请不要关页面');
          /* 后端只负责 SSH 起后台脚本并立即返回，成败要看远程日志的 __ALL_OK__：
             判断依据是 result.finished；每 4 秒探一次，最长等 60 分钟。 */
          let ticks = 0;
          const tick = async () => {
            let st = null;
            try { st = await Api.dwRunStatus(); } catch (e) {}
            const res = (st && st.result) || null;
            if (res && res.tail) this.dwTail = res.tail.slice(-6).join('\n');
            if (res && res.finished === true) {
              this.dwRunning = false;
              await this.loadDw();
              this.$message[res.ok ? 'success' : 'error'](
                res.ok ? '装载完成，概览已刷新' : '装载有失败步骤，请查看最近装载'
              );
              return;
            }
            if (++ticks > 900) {
              this.dwRunning = false;
              await this.loadDw();
              this.$message.warning('等待超时（60 分钟），请到 hadoop102 看 /tmp/dw_web.log');
              return;
            }
            setTimeout(tick, 4000);
          };
          setTimeout(tick, 5000);
        } catch (e) { this.$message.error(e.message); this.dwRunning = false; }
      },
      /* 后台「商品管理」：关键词 + 分类 + 页码全部交给 /api/items，服务端分页 */
      /* 商品名搜索防抖：停手 400ms 才发请求；分类下拉是点选，无需防抖 */
      scheduleItemSearch() {
        clearTimeout(this._itemSearchTimer);
        this._itemSearchTimer = setTimeout(() => this.loadAdminItems(), 400);
      },
      async loadAdminItems() {
        this.adminLoading = true;
        try {
          const r = await Store.fetchItems({
            scope: 'admin',
            keyword: this.itemQuery.keyword || '',
            category: this.itemQuery.category || '',
            sort: 'latest',
            page: this.itemPage,
            pageSize: 8
          });
          this.adminRows = r.rows;
          this.adminTotal = r.total;
          this.adminPages = r.pages;
          if (r.page !== this.itemPage) this.itemPage = r.page;
        } catch (e) {
          console.warn('后台商品分页加载失败：', e.message);
          this.adminRows = []; this.adminTotal = 0; this.adminPages = 1;
        } finally {
          this.adminLoading = false;
        }
      },
      pct(v, d) { return ((Number(v) || 0) * 100).toFixed(d === undefined ? 1 : d) + '%'; },
      num(v) { return (Number(v) || 0).toLocaleString('zh-CN'); },
      isKeyCohort(m) { return m === '2026-09' || m === '2026-06'; },
      async pass(it) {
        const r = await Store.auditItem(it.id, true);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.$message.success('已通过，商品已显示在首页');
      },
      askReject(it) {
        this.rejectTarget = it;
        this.rejectNote = '';
        this.rejectDialog = true;
      },
      async confirmReject() {
        if (!this.rejectNote.trim()) { this.$message.error('请填写拒绝原因，便于卖家修改'); return; }
        const r = await Store.auditItem(this.rejectTarget.id, false, this.rejectNote.trim());
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.rejectDialog = false;
        this.$message.success('已拒绝，卖家可在「我的闲置」看到原因');
      },
      removeItem(it) {
        this.$confirm('删除后不可恢复，商品下的评论与收藏一并删除。确定删除？', '删除商品',
          { type: 'warning' }).then(async () => {
          const r = await Store.removeItem(it.id);
          if (!r.ok) { this.$message.error(r.msg || '删除失败'); return; }
          this.$message.success('已删除');
        }).catch(() => {});
      },
      /* ---------------- 用户管理 ---------------- */
      loadAdminUsers() {
        this.userLoading = true;
        Store.adminUsers(this.userQuery, this.userPage, 20, this.userStatus, this.userRole).then((r) => {
          this.userLoading = false;
          if (!r || !r.ok) { this.$message.error((r && r.msg) || '用户列表加载失败'); return; }
          this.userRows = r.rows || [];
          this.userTotal = r.total || 0;
        });
      },
      scheduleUserSearch() {
        /* 输入即搜，300ms 防抖，避免每敲一个字打一次库 */
        clearTimeout(this._userTimer);
        this._userTimer = setTimeout(() => this.searchUsers(), 300);
      },
      searchUsers() {
        this.userPage = 1;
        this.loadAdminUsers();
      },
      changeUserPage(p) {
        this.userPage = p;
        this.loadAdminUsers();
      },
      async openUserDetail(u) {
        this.userDetail = u;
        this.userDetailStat = null;
        this.userDetailVisible = true;
        const r = await Store.adminUserDetail(u.id);
        if (!r || !r.ok) { this.$message.error((r && r.msg) || '详情加载失败'); return; }
        this.userDetail = r.user;
        this.userDetailStat = r.stat;
      },
      resetPwd(u) {
        this.$confirm('把「' + u.nickname + '」的密码重置为一次性临时口令？口令只在结果里显示一次，原登录态会立即失效。', '重置密码',
          { type: 'warning' }).then(async () => {
          const r = await Store.resetUserPassword(u.id);
          if (!r.ok) { this.$message.error(r.msg || '重置失败'); return; }
          this.$message.success(r.msg || '已重置');
          this.loadAdminUsers();
        }).catch(() => {});
      },
      setPower(u, level) {
        const word = level >= 90 ? '设为管理员' : '撤销管理员';
        this.$confirm('确定把「' + u.nickname + '」' + word + '？该用户需重新登录。', word,
          { type: 'warning' }).then(async () => {
          const r = await Store.setUserPower(u.id, level);
          if (!r.ok) { this.$message.error(r.msg || '操作失败'); return; }
          this.$message.success(r.msg || '已更新');
          this.loadAdminUsers();
        }).catch(() => {});
      },
      async toggleUser(u) {
        const next = u.status === 'frozen' ? 'active' : 'frozen';
        const r = await Store.setUserStatus(u.id, next);
        if (!r.ok) { this.$message.error(r.msg || '操作失败'); return; }
        this.$message.success(next === 'frozen' ? '账号已冻结，无法登录' : '账号已解冻');
        this.loadAdminUsers();
      },
      removeUser(u) {
        this.$confirm('删除用户将同时删除其发布的商品与评论，确定删除「' + u.nickname + '」？', '删除用户',
          { type: 'warning' }).then(async () => {
          const r = await Store.removeUser(u.id);
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.$message.success('已删除');
        }).catch(() => {});
      },
      openNotice(a) {
        this.noticeForm = a ? { id: a.id, title: a.title, content: a.content } : { id: '', title: '', content: '' };
        this.noticeDialog = true;
      },
      async saveNotice() {
        const r = await Store.saveAnnounce(this.noticeForm);
        if (!r.ok) { this.$message.error(r.msg); return; }
        this.noticeDialog = false;
        this.$message.success('公告已保存，首页立即生效');
      },
      removeNotice(a) {
        this.$confirm('删除公告「' + a.title + '」？', '删除公告', { type: 'warning' }).then(async () => {
          const r = await Store.removeAnnounce(a.id);
          if (!r.ok) { this.$message.error(r.msg || '删除失败'); return; }
          this.$message.success('已删除');
        }).catch(() => {});
      }
    },
    created() {
      this._opsResize = () => {
        clearTimeout(this._opsResizeT);
        this._opsResizeT = setTimeout(() => {
          if (this.opsCharts && Object.keys(this.opsCharts).length) this.rebuildOpsCharts();
        }, 200);
      };
      window.addEventListener('resize', this._opsResize);
      // 直接以 ?tab=ops 进入时不经过 watch，这里补一次归零与渲染
      this.$nextTick(() => {
        if (this.tab === 'ops') {
          this.resetKpi();
          Promise.all([Store.loadDashboard().catch(() => {}), this.loadEngagement()]).then(() => {
            this.$nextTick(() => this.renderOpsCharts());
          });
        }
      });
    },
    beforeUnmount() {
      window.removeEventListener('resize', this._opsResize);
      this.disposeOpsCharts();
    },
    template: `
      <div class="page">
        <div class="container">
          <div class="admin-stats">
            <div class="stat-card"><span>注册用户</span><b>{{ stats.users }}</b></div>
            <div class="stat-card"><span>可售商品</span><b>{{ stats.onSale }}</b></div>
            <div class="stat-card"><span>已预订</span><b>{{ stats.reserved }}</b></div>
            <div class="stat-card" title="商品口径：trade_status='sold' 的件数。历史订单对应的商品被删除后仍保留订单，因此该值会略小于「成交订单」数"><span>已售出</span><b>{{ stats.sold }}</b></div>
            <div class="stat-card"><span>待审核</span><b>{{ stats.pending }}</b></div>
            <div class="stat-card"><span>订单总数</span><b>{{ stats.orders }}</b></div>
            <div class="stat-card" title="全站留言表的总行数，主留言和楼中楼回复都算一条。商品详情页的「留言 N」只数主留言，不含回复，所以同一件商品在这个卡里看不到对应数字"><span>留言数</span><b>{{ stats.comments }}</b></div>
            <div class="stat-card"><span>公告数</span><b>{{ stats.announces }}</b></div>
          </div>

          <div class="tab-card">
            <el-tabs v-model="tab">
              <el-tab-pane :label="'商品审核 ' + pendingList.length" name="audit">
                <el-table :data="pendingPaged.rows" style="width:100%" v-if="pendingList.length">
                  <el-table-column label="商品" min-width="240">
                    <template #default="{ row }">
                      <div class="table-item">
                        <div class="table-cover" :style="{ background: 'linear-gradient(135deg,' + Store.cat(row.category).g1 + ',' + Store.cat(row.category).g2 + ')' }">
                          <img v-if="row.images.length" :src="row.images[0].src" alt="">
                          <span v-else>{{ Store.cat(row.category).emoji }}</span>
                        </div>
                        <div>
                          <div class="ti-title">{{ row.title }}</div>
                          <div class="muted">{{ Store.cat(row.category).label }} · {{ row.condition }} · {{ row.campus }}</div>
                        </div>
                      </div>
                    </template>
                  </el-table-column>
                  <el-table-column label="价格" width="90">
                    <template #default="{ row }">¥{{ Store.money(row.price) }}</template>
                  </el-table-column>
                  <el-table-column label="发布者" width="130">
                    <template #default="{ row }">
                      {{ Store.userById(row.sellerId).nickname }}
                      <div class="muted">
                        <el-button size="small" text type="primary"
                                   @click="openUserDetail(Store.userById(row.sellerId) || { id: row.sellerId })">
                          联系方式
                        </el-button>
                      </div>
                    </template>
                  </el-table-column>
                  <el-table-column label="提交时间" width="110">
                    <template #default="{ row }"><span class="muted">{{ Store.timeAgo(row.createdAt) }}</span></template>
                  </el-table-column>
                  <el-table-column label="描述" min-width="160">
                    <template #default="{ row }">
                      <div class="desc-clip">{{ row.desc }}</div>
                    </template>
                  </el-table-column>
                  <el-table-column label="操作" width="216" fixed="right">
                    <template #default="{ row }">
                      <el-button size="small" type="primary" @click="pass(row)">通过</el-button>
                      <el-button size="small" type="danger" plain @click="askReject(row)">拒绝</el-button>
                      <el-button size="small" text @click="$router.push('/item/' + row.id)">查看</el-button>
                    </template>
                  </el-table-column>
                </el-table>
                <div class="pager" v-if="pendingPaged.pages > 1">
                  <el-pagination background layout="prev, pager, next" :total="pendingPaged.total"
                    :page-size="6" :current-page="auditPage" @current-change="auditPage = $event" />
                </div>
                <el-empty v-if="!pendingList.length" description="没有待审核的商品" />
              </el-tab-pane>

              <el-tab-pane label="商品管理" name="items">
                <div class="admin-toolbar">
                  <el-input v-model="itemQuery.keyword" placeholder="按商品名称 / 描述搜索" clearable style="width:250px" />
                  <el-select v-model="itemQuery.category" clearable placeholder="全部分类" style="width:140px">
                    <el-option v-for="c in Store.categories" :key="c.key" :label="c.label" :value="c.key" />
                  </el-select>
                  <span class="muted" style="font-size:12.5px">共 {{ adminTotal }} 件</span>
                </div>
                <el-table :data="itemPaged.rows" style="width:100%">
                  <el-table-column label="商品" min-width="240">
                    <template #default="{ row }">
                      <div class="table-item">
                        <div class="table-cover" :style="{ background: 'linear-gradient(135deg,' + Store.cat(row.category).g1 + ',' + Store.cat(row.category).g2 + ')' }">
                          <img v-if="row.images.length" :src="row.images[0].src" alt="">
                          <span v-else>{{ Store.cat(row.category).emoji }}</span>
                        </div>
                        <div>
                          <div class="ti-title">{{ row.title }}</div>
                          <div class="muted">{{ Store.cat(row.category).label }} · {{ Store.timeAgo(row.createdAt) }}</div>
                        </div>
                      </div>
                    </template>
                  </el-table-column>
                  <el-table-column label="发布者" width="130">
                    <template #default="{ row }">
                      {{ Store.userById(row.sellerId).nickname }}
                      <div class="muted">共 {{ row.sellerItemCount || 0 }} 件</div>
                    </template>
                  </el-table-column>
                  <el-table-column label="价格" width="88">
                    <template #default="{ row }">¥{{ Store.money(row.price) }}</template>
                  </el-table-column>
                  <el-table-column label="状态" width="92">
                    <template #default="{ row }">
                      <el-tag size="small" :type="Store.itemStatus[row.status].type" effect="plain">
                        {{ Store.itemStatus[row.status].label }}
                      </el-tag>
                    </template>
                  </el-table-column>
                  <el-table-column label="评论" width="70">
                    <template #default="{ row }">{{ row.commentCount || 0 }}</template>
                  </el-table-column>
                  <el-table-column label="操作" width="150" fixed="right">
                    <template #default="{ row }">
                      <el-button size="small" @click="$router.push('/item/' + row.id)">查看</el-button>
                      <el-button size="small" type="danger" plain @click="removeItem(row)">删除</el-button>
                    </template>
                  </el-table-column>
                </el-table>
                <div class="pager" v-if="itemPaged.pages > 1">
                  <el-pagination background layout="prev, pager, next" :total="itemPaged.total"
                    :page-size="8" :current-page="itemPage" @current-change="itemPage = $event" />
                </div>
              </el-tab-pane>

              <el-tab-pane label="用户管理" name="users">
                <div class="admin-toolbar">
                  <el-input v-model="userQuery" placeholder="按昵称 / 手机号 / 学院搜索" clearable
                    style="width:250px" @keyup.enter="searchUsers" />
                  <el-select v-model="userStatus" placeholder="状态" clearable style="width:110px">
                    <el-option label="正常" value="active" />
                    <el-option label="已冻结" value="frozen" />
                  </el-select>
                  <el-select v-model="userRole" placeholder="角色" clearable style="width:118px">
                    <el-option label="普通用户" value="normal" />
                    <el-option label="管理员" value="admin" />
                  </el-select>
                  <span class="muted" style="margin-left:auto;font-size:12.5px">共 {{ userTotal }} 人</span>
                </div>
                <el-table :data="userRows" v-loading="userLoading" style="width:100%">
                  <el-table-column label="用户" min-width="150">
                    <template #default="{ row }">
                      <div class="user-cell">
                        <span class="avatar xs" :style="{ background: row.color || '#076653' }">{{ row.nickname.slice(0, 1) }}</span>
                        <div>
                          <div class="ti-title">{{ row.nickname }}</div>
                          <div class="muted">{{ row.college }}</div>
                        </div>
                      </div>
                    </template>
                  </el-table-column>
                  <el-table-column prop="phone" label="手机号" width="124" />
                  <el-table-column label="权限" width="96">
                    <template #default="{ row }">
                      <span class="power-tag" :class="{ adm: row.power >= 90 }">power {{ row.power }}</span>
                    </template>
                  </el-table-column>
                  <el-table-column label="商品" width="70">
                    <template #default="{ row }">{{ row.itemCount || 0 }}</template>
                  </el-table-column>
                  <el-table-column label="状态" width="88">
                    <template #default="{ row }">
                      <el-tag size="small" :type="row.status === 'frozen' ? 'danger' : 'success'" effect="plain">
                        {{ row.status === 'frozen' ? '已冻结' : '正常' }}
                      </el-tag>
                    </template>
                  </el-table-column>
                  <el-table-column label="最近登录" width="112">
                    <template #default="{ row }">
                      <span class="muted">{{ row.lastLogin ? Store.fullTime(row.lastLogin).slice(0, 10) : '—' }}</span>
                    </template>
                  </el-table-column>
                  <el-table-column label="操作" width="296" fixed="right">
                    <template #default="{ row }">
                      <el-button size="small" @click="openUserDetail(row)">详情</el-button>
                      <template v-if="row.power < 90">
                        <el-button size="small" @click="toggleUser(row)">
                          {{ row.status === 'frozen' ? '解冻' : '冻结' }}
                        </el-button>
                        <el-button size="small" @click="resetPwd(row)">重置密码</el-button>
                        <el-button size="small" type="danger" plain @click="removeUser(row)">删除</el-button>
                      </template>
                      <template v-else>
                        <!-- 自己这一行不显示「撤销管理员」：后端明确拒绝改自己权限，
                             显示了只会点了报错 -->
                        <el-button v-if="String(row.id) !== String((me || {}).id)"
                          size="small" type="warning" plain @click="setPower(row, 10)">撤销管理员</el-button>
                        <el-tag v-else size="small" type="info" effect="plain">当前账号</el-tag>
                      </template>
                    </template>
                  </el-table-column>
                </el-table>
                <div class="pager" v-if="userTotal > 20">
                  <el-pagination background layout="total, prev, pager, next" :total="userTotal"
                    :page-size="20" :current-page="userPage" @current-change="changeUserPage" />
                </div>

                <el-drawer v-model="userDetailVisible" title="用户详情" size="430px" append-to-body>
                  <div v-if="userDetail">
                    <div class="user-cell" style="margin-bottom:16px">
                      <span class="avatar" :style="{ background: userDetail.color || '#076653' }">
                        {{ userDetail.nickname.slice(0, 1) }}</span>
                      <div>
                        <div class="ti-title">{{ userDetail.nickname }}
                          <span class="power-tag" :class="{ adm: userDetail.power >= 90 }" style="margin-left:6px">
                            power {{ userDetail.power }}</span>
                        </div>
                        <div class="muted">{{ userDetail.phone }} · {{ userDetail.college }}</div>
                      </div>
                    </div>
                    <el-descriptions :column="2" border size="small">
                      <el-descriptions-item label="校区">{{ userDetail.campus || '—' }}</el-descriptions-item>
                      <el-descriptions-item label="状态">
                        {{ userDetail.status === 'frozen' ? '已冻结' : '正常' }}</el-descriptions-item>
                      <el-descriptions-item label="注册">
                        {{ Store.fullTime(userDetail.joinedAt).slice(0, 10) }}</el-descriptions-item>
                      <el-descriptions-item label="最近登录">
                        {{ userDetail.lastLogin ? Store.fullTime(userDetail.lastLogin).slice(5, 16) : '—' }}</el-descriptions-item>
                      <el-descriptions-item label="QQ">{{ userDetail.qq || '—' }}</el-descriptions-item>
                      <el-descriptions-item label="角色">
                        {{ userDetail.power >= 90 ? '管理员' : '普通用户' }}</el-descriptions-item>
                    </el-descriptions>
                    <div style="margin:18px 0 10px;font-weight:600">交易画像</div>
                    <el-descriptions v-if="userDetailStat" :column="2" border size="small">
                      <el-descriptions-item label="发布商品">{{ userDetailStat.goods }}</el-descriptions-item>
                      <el-descriptions-item label="在售">{{ userDetailStat.onSale }}</el-descriptions-item>
                      <el-descriptions-item label="卖出成交">{{ userDetailStat.soldOrders }}</el-descriptions-item>
                      <el-descriptions-item label="成交金额">¥{{ Store.money(userDetailStat.soldIncome) }}</el-descriptions-item>
                      <el-descriptions-item label="买入订单">{{ userDetailStat.boughtOrders }}</el-descriptions-item>
                      <el-descriptions-item label="买入成交">{{ userDetailStat.boughtDone }}</el-descriptions-item>
                      <el-descriptions-item label="留言">{{ userDetailStat.comments }}</el-descriptions-item>
                      <el-descriptions-item label="收藏">{{ userDetailStat.favorites }}</el-descriptions-item>
                      <el-descriptions-item label="退款单" :span="2">{{ userDetailStat.refunds }}</el-descriptions-item>
                    </el-descriptions>
                  </div>
                </el-drawer>
              </el-tab-pane>

              <el-tab-pane label="公告管理" name="notice">
                <div class="admin-toolbar">
                  <el-button type="primary" size="small" style="margin-left:auto" @click="openNotice(null)">
                    新增公告
                  </el-button>
                </div>
                <el-table :data="announces" style="width:100%">
                  <el-table-column label="标题" min-width="260">
                    <template #default="{ row }">
                      <router-link :to="'/notice/' + row.id" class="link-strong">{{ row.title }}</router-link>
                      <div class="muted desc-clip">{{ row.content.slice(0, 60) }}…</div>
                    </template>
                  </el-table-column>
                  <el-table-column label="发布人" width="110">
                    <template #default="{ row }">{{ Store.userById(row.authorId).nickname }}</template>
                  </el-table-column>
                  <el-table-column label="发布时间" width="156">
                    <template #default="{ row }"><span class="muted">{{ Store.fullTime(row.createdAt) }}</span></template>
                  </el-table-column>
                  <el-table-column label="操作" width="150" fixed="right">
                    <template #default="{ row }">
                      <el-button size="small" @click="openNotice(row)">编辑</el-button>
                      <el-button size="small" type="danger" plain @click="removeNotice(row)">删除</el-button>
                    </template>
                  </el-table-column>
                </el-table>
              </el-tab-pane>

              <el-tab-pane label="数据统计" name="stats">
                <div style="display:flex;align-items:center;gap:10px;margin-bottom:12px;flex-wrap:wrap">
                  <span class="src-badge"
                        :class="dashboardSource === 'local' ? 'src-badge--warn' : 'src-badge--ok'">
                    <i class="src-badge__dot"></i>
                    {{ dashboardSource === 'local' ? '本地实时计算'
                       : dashboardSource === 'hive' ? 'Hive 离线层回流' : '数仓 ADS 回流' }}
                  </span>
                  <span class="muted" v-if="dashboard.hive && dashboard.hive.dt"
                        :title="'来源：' + (dashboard.hive.tables || []).join('、')">
                    Hive 数据日期 {{ dashboard.hive.dt }} · 回流 {{ Store.fullTime(dashboard.hive.syncedAt) }}
                  </span>
                  <span class="muted" v-else-if="dashboard.generatedAt">
                    快照生成：{{ Store.fullTime(dashboard.generatedAt) }} · 跨度 {{ dashboard.dataRange || '—' }}
                  </span>
                </div>
                <div class="dash-grid">
                  <div class="dash-kpi" title="成交订单（status=done）的金额合计">
                    <div class="dk-label">平台成交总额</div>
                    <div class="dk-value">¥{{ Store.money(dashboard.income) }}</div>
                  </div>
                  <div class="dash-kpi" title="成交总额 − 已同意退款金额；申请中、已拒绝的退款不计入">
                    <div class="dk-label">净成交额</div>
                    <div class="dk-value">¥{{ Store.money(dashboard.netIncome) }}</div>
                  </div>
                  <div class="dash-kpi" title="退款单数 ÷ 订单总数（下单数）。不用成交单数作分母：退款单里有一部分是未成交即取消的，除以成交数会算出偏高的比例">
                    <div class="dk-label">退款率（笔数）</div>
                    <div class="dk-value">{{ pct(dashboard.refundRate, 2) }}</div>
                  </div>
                  <div class="dash-kpi" title="累计下单数（含已成交与已取消），同时是退款率的分母">
                    <div class="dk-label">订单总数</div>
                    <div class="dk-value">{{ dashboard.totalOrders }}</div>
                  </div>
                  <div class="dash-kpi" title="成交总额 ÷ 成交订单数（status=done），不是除以订单总数">
                    <div class="dk-label">客单价</div>
                    <div class="dk-value">¥{{ Store.money(dashboard.avgPrice || 0) }}</div>
                  </div>
                  <div class="dash-kpi">
                    <div class="dk-label">注册用户</div>
                    <div class="dk-value">{{ dashboard.userCount }}</div>
                  </div>
                  <div class="dash-kpi">
                    <div class="dk-label">可售商品</div>
                    <div class="dk-value">{{ dashboard.onSale }}</div>
                  </div>
                  <div class="dash-kpi">
                    <div class="dk-label">{{ (dashboard.repurchase || {}).window_days || 30 }} 日复购率</div>
                    <div class="dk-value">{{ pct((dashboard.repurchase || {}).rate) }}</div>
                  </div>
                </div>

                <div class="dash-panels">
                  <div class="dash-panel">
                    <h4>近 7 天订单趋势</h4>
                    <div class="bar-chart">
                      <div class="bar-col" v-for="d in dayTrend" :key="d.label">
                        <span class="bar-num">{{ d.orders }}</span>
                        <div class="bar" :style="{ height: (d.orders / maxDayOrders * 130) + 'px' }"></div>
                        <span class="bar-label">{{ d.label }}</span>
                      </div>
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>商品分类分布</h4>
                    <div class="donut-wrap">
                      <div class="donut" :style="donutStyle">
                        <div class="donut-center">
                          <div><b>{{ dashboard.onSale }}</b><br><span>件在售商品</span></div>
                        </div>
                      </div>
                      <div class="donut-legend">
                        <div class="dl-item" v-for="c in dashboard.byCategory" :key="c.key">
                          <span class="dl-dot" :style="{ background: c.color }"></span>
                          {{ c.label }} <b>{{ c.count }}</b>
                        </div>
                      </div>
                    </div>
                  </div>

                  <div class="dash-panel">
                    <!-- 口径：byCampus 来自 ads_trade_campus_1d 的 goods_count，
                         是「各校区在售商品数」，不是用户数；
                         成交额在下方「校区成交对比」面板（ads_campus_trade_1d）。
                         两张表名极像，别混：trade_campus=商品分布，campus_trade=成交。 -->
                    <h4>{{ (dashboard.byCampus[0] && dashboard.byCampus[0].gmv) ? '校区成交额' : '各校区在售商品' }}</h4>
                    <div class="bar-chart">
                      <div class="bar-col" v-for="c in dashboard.byCampus" :key="c.label">
                        <span class="bar-num">{{ c.gmv ? '¥' + Store.money(c.gmv) : c.count }}</span>
                        <div class="bar alt" :style="{ height: ((c.gmv || c.count) / Math.max(1, ...dashboard.byCampus.map(x => x.gmv || x.count)) * 130) + 'px' }"></div>
                        <span class="bar-label">{{ c.label }}</span>
                      </div>
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>卖家成交排行</h4>
                    <div class="rank-list">
                      <div class="rank-row" v-for="(r, i) in dashboard.sellerRank" :key="r.user.id">
                        <span class="rank-no">{{ i + 1 }}</span>
                        <span class="avatar xs" :style="{ background: r.user.color || '#076653' }">
                          {{ r.user.nickname.slice(0, 1) }}
                        </span>
                        <b>{{ r.user.nickname }}</b>
                        <span class="muted">成交 {{ r.sold }} 单 · ¥{{ Store.money(r.income) }}</span>
                      </div>
                      <el-empty v-if="!dashboard.sellerRank.length" description="暂无成交记录" :image-size="60" />
                    </div>
                  </div>
                </div>

                <div class="dash-panels" style="margin-top:14px" v-if="dashboard.traffic">
                  <div class="dash-panel">
                    <h4>流量 · 近 {{ dashboard.traffic.days }} 天</h4>
                    <div class="flow-kpi">
                      <div><b>{{ num(dashboard.traffic.pv) }}</b><span>浏览量 PV</span></div>
                      <div><b>{{ num(dashboard.traffic.uv) }}</b><span>访客 UV</span></div>
                      <div><b>{{ num(dashboard.traffic.sessions) }}</b><span>会话数</span></div>
                      <div><b>{{ pct(dashboard.traffic.bounceRate) }}</b><span>跳出率</span></div>
                      <div><b>{{ dashboard.traffic.pagesPerSession }}</b><span>页/会话</span></div>
                      <div><b>{{ dashboard.traffic.avgStay }}s</b><span>页均停留</span></div>
                    </div>
                    <div v-if="trafficTrend.length" style="margin-top:16px">
                      <div style="font-size:12px;color:#8b9a96;margin-bottom:6px">
                        每日访问趋势
                      </div>
                      <div class="bar-chart" style="height:132px">
                        <div class="bar-col" v-for="d in trafficTrend" :key="d.day"
                             :title="d.day + '  PV ' + d.pv + ' / UV ' + d.uv + ' / 会话 ' + d.sessions">
                          <div class="bar" :class="{ alt: d.pv < trafficMaxPv * 0.5 }"
                               :style="{ height: Math.max(3, Math.round(d.pv / trafficMaxPv * 96)) + 'px' }"></div>
                          <span class="bar-label" v-if="trafficTrend.length <= 12">{{ d.day }}</span>
                        </div>
                      </div>
                      <div style="display:flex;justify-content:space-between;font-size:11px;color:#8b9a96;margin-top:4px">
                        <span>{{ trafficTrend[0].day }}</span>
                        <span>{{ trafficTrend[trafficTrend.length - 1].day }}</span>
                      </div>
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>渠道：会话量与跳出率</h4>
                    <div class="rp-list">
                      <div class="rp-row" v-for="c in dashboard.traffic.channel" :key="c.channel">
                        <span class="rp-m">{{ c.channel }}</span>
                        <div class="rp-bar"><i :style="{ width: Math.min(100, c.share * 280) + '%' }"></i></div>
                        <span class="rp-v">{{ pct(c.bounceRate) }}</span>
                        <span class="rp-n">{{ num(c.sessions) }} 会话</span>
                      </div>
                    </div>
                  </div>
                </div>

                <div class="dash-panels" style="margin-top:14px" v-if="dashboard.traffic || dashboard.refund">
                  <div class="dash-panel" v-if="dashboard.traffic">
                    <h4>页面路径 Top {{ dashboard.traffic.path.length }} · 与下单转化</h4>
                    <el-table :data="dashboard.traffic.path" size="small" style="width:100%">
                      <el-table-column label="路径" min-width="220">
                        <template #default="{ row }">
                          <span style="font-family:ui-monospace,monospace;font-size:12px">{{ row.path }}</span>
                        </template>
                      </el-table-column>
                      <el-table-column label="会话" width="76">
                        <template #default="{ row }">{{ num(row.sessions) }}</template>
                      </el-table-column>
                      <el-table-column label="占比" width="70">
                        <template #default="{ row }">{{ pct(row.share, 1) }}</template>
                      </el-table-column>
                      <el-table-column label="下单转化" width="88">
                        <template #default="{ row }">
                          <span :style="{ color: row.convRate > 0.025 ? 'var(--green)' : '#8b9a96' }">
                            {{ pct(row.convRate, 2) }}
                          </span>
                        </template>
                      </el-table-column>
                    </el-table>
                  </div>

                  <div class="dash-panel" v-if="dashboard.refund">
                    <h4>退款原因（{{ dashboard.refund.cnt }} 笔 · ¥{{ Store.money(dashboard.refund.amount) }}）</h4>
                    <div class="rp-list">
                      <div class="rp-row" v-for="r in dashboard.refund.reason" :key="r.reason">
                        <span class="rp-m" style="width:104px">{{ r.reason }}</span>
                        <div class="rp-bar"><i :style="{ width: Math.min(100, r.share * 280) + '%' }"></i></div>
                        <span class="rp-v">{{ r.cnt }} 笔</span>
                        <span class="rp-n">同意 {{ pct(r.agreeRate) }}</span>
                      </div>
                    </div>
                  </div>
                </div>
              </el-tab-pane>

              <el-tab-pane label="运营大屏" name="ops">
                <div class="ops-screen">
                  <div class="ops-head">
                    <div>
                      <h3>校园集市 · 运营数据大屏</h3>
                    </div>
                    <div class="ops-update">
                      <span>数据日期 {{ dashboard.hive && dashboard.hive.dt || '—' }}</span>
                      <span>更新时间 {{ dashboard.hive && dashboard.hive.syncedAt ? Store.fullTime(dashboard.hive.syncedAt) : '—' }}</span>
                    </div>
                  </div>

                  <div class="ops-kpis">
                    <div class="ops-kpi" v-for="k in kpiCards" :key="k.key">
                      <span class="ops-kpi-ico" v-html="k.icon"></span>
                      <div class="ops-kpi-main">
                        <span class="ops-kpi-label">{{ k.label }}</span>
                        <b class="ops-kpi-num">{{ k.text }}</b>
                        <em v-if="k.delta !== null" :class="['ops-kpi-delta', k.delta >= 0 ? 'up' : 'down']">
                          {{ k.delta >= 0 ? '▲' : '▼' }} {{ Math.abs(k.delta).toFixed(1) }}%
                        </em>
                      </div>
                    </div>
                  </div>

                  <div class="ops-grid">
                    <div class="ops-panel">
                      <h4>近 7 日订单趋势<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsTrend" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>商品类目分布<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsCategory" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>校区成交对比<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsCampus" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>交易转化漏斗<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsFunnel" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>卖家成交 TOP 10<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsSeller" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>流量 PV / UV 趋势<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsTraffic" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>类目留言热度 TOP<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsComment" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>收藏 → 成交转化<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsFavorite" class="ops-chart"></div>
                    </div>
                    <div class="ops-panel">
                      <h4>页面停留 TOP<button class="ops-expand" title="全屏查看" @click="zoomPanel">⛶</button></h4>
                      <div id="opsPage" class="ops-chart"></div>
                    </div>
                  </div>
                </div>
              </el-tab-pane>

              <el-tab-pane label="数据分析" name="analysis">
                <div v-if="!dashboard.funnel || !dashboard.funnel.length"
                     style="padding:30px;text-align:center;color:#7a8b8f">
                  暂无数据
                </div>
                <div class="dash-panels" v-else>
                  <div class="dash-panel" style="grid-column:1 / -1">
                    <!-- 口径：ads_monthly_order 出的是「下单量」（含 9999 未完成订单池），
                         并按 created_at 的业务月聚合，所以跨年会有 13 个月（上年 12 月 + 本年 12 个月）。
                         若只想要 12 个月，需在 SQL 里剔除最早那个月，别在前端截断。 -->
                    <h4>近 13 个月订单量</h4>
                    <div class="bar-chart">
                      <div class="bar-col" v-for="m in dashboard.monthlyOrders" :key="m.month">
                        <span class="bar-num">{{ m.orders }}</span>
                        <div class="bar" :class="{ alt: m.month === '2026-09' }"
                             :style="{ height: (m.orders / maxMonthOrders * 130) + 'px' }"></div>
                        <span class="bar-label">{{ m.month.slice(5) }}月</span>
                      </div>
                    </div>
                    <div class="muted" style="margin-top:10px">
                      9 月开学季订单 {{ dashboard.rules['订单_9月'] }} 单，是 3 月
                      {{ dashboard.rules['订单_3月'] }} 单的 {{ dashboard.rules['订单_9月比3月倍数'] }} 倍；
                      6 月毕业季商品发布量是 3 月的 {{ dashboard.rules['发布_6月比3月倍数'] }} 倍；
                      累计下单用户 {{ dashboard.rules['累计下单用户'] }} 人，其中
                      {{ dashboard.rules['累计复购用户'] }} 人下过 2 单及以上。
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>转化漏斗</h4>
                    <el-table :data="dashboard.funnel" size="small" style="width:100%">
                      <el-table-column prop="step_name" label="环节" width="70" />
                      <el-table-column label="事件数">
                        <template #default="{ row }">{{ num(row.event_cnt) }}</template>
                      </el-table-column>
                      <el-table-column label="参与人数">
                        <template #default="{ row }">{{ num(row.user_cnt) }}</template>
                      </el-table-column>
                      <el-table-column label="环节转化率">
                        <template #default="{ row }">{{ pct(row.conv_rate) }}</template>
                      </el-table-column>
                    </el-table>
                    <div class="muted" style="margin-top:8px">
                      {{ num(dashboard.funnel[0].event_cnt) }} 次浏览成交 {{ num(dashboard.funnel[dashboard.funnel.length - 1].event_cnt) }} 单，
                      浏览→下单转化 {{ pct(dashboard.funnel[1].conv_rate) }}；下单后 {{ pct(dashboard.funnel[2].conv_rate) }} 完成支付。
                      按人头看：{{ num(dashboard.funnel[0].user_cnt) }} 人浏览 → {{ num(dashboard.funnel[1].user_cnt) }} 人下单
                      （{{ pct(dashboard.funnel[1].user_cnt / dashboard.funnel[0].user_cnt) }}）。
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>新客留存</h4>
                    <el-table :data="dashboard.retention" size="small" height="260" style="width:100%">
                      <el-table-column label="首单月">
                        <template #default="{ row }">
                          <span :style="{ color: isKeyCohort(row.cohort_month) ? '#c0563c' : '', fontWeight: isKeyCohort(row.cohort_month) ? 700 : 400 }">
                            {{ row.cohort_month }}
                          </span>
                        </template>
                      </el-table-column>
                      <el-table-column prop="cohort_users" label="新客" width="70" />
                      <el-table-column label="次月复购率">
                        <template #header>
                          <span title="首单当月的新客里，次月再次下单的比例（次月留存）；与右侧逐月「当月内复购」不是同一指标">次月复购率</span>
                        </template>
                        <template #default="{ row }">{{ pct(row.retention_rate) }}</template>
                      </el-table-column>
                    </el-table>
                    <div class="muted" style="margin-top:8px">
                      9 月新客次月复购 {{ pct((dashboard.retention.find(r => r.cohort_month === '2026-09') || {}).retention_rate) }}，
                      毕业季（6 月）新客仅 {{ pct((dashboard.retention.find(r => r.cohort_month === '2026-06') || {}).retention_rate) }}。
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>复购率</h4>
                    <div class="rp-head">
                      <div class="rp-big">{{ pct((dashboard.repurchase || {}).rate) }}</div>
                      <div class="rp-cap">
                        近 {{ (dashboard.repurchase || {}).window_days || 30 }} 日窗口：{{ num((dashboard.repurchase || {}).repeat_buyers) }} / {{ num((dashboard.repurchase || {}).buyers) }} 位买家下单 2 次以上
                      </div>
                    </div>
                    <div class="rp-list" v-if="((dashboard.repurchase || {}).monthly || []).length">
                      <div class="rp-list-h">近 13 个月逐月：当月内下单 ≥2 次的买家占比（与上方 30 日窗口、左侧「次月复购率」是三个不同口径）</div>
                      <div class="rp-row" v-for="m in dashboard.repurchase.monthly" :key="m.month">
                        <span class="rp-m">{{ m.month.slice(2) }}</span>
                        <div class="rp-bar">
                          <i :style="{ width: Math.min(100, (m.rate || 0) / 0.35 * 100) + '%' }"></i>
                        </div>
                        <span class="rp-n">{{ m.repeat_buyers }}/{{ m.buyers }} 人</span>
                        <span class="rp-v">{{ pct(m.rate) }}</span>
                      </div>
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>商品周转</h4>
                    <el-table :data="dashboard.goodsCycle" size="small" style="width:100%">
                      <el-table-column prop="label" label="品类" />
                      <el-table-column label="平均天数">
                        <template #default="{ row }">{{ row.avg_days }} 天</template>
                      </el-table-column>
                      <el-table-column prop="deal_cnt" label="成交数" width="80" />
                      <el-table-column prop="bucket" label="分桶" />
                    </el-table>
                    <div class="muted" style="margin-top:8px">
                      教材平均 {{ (dashboard.goodsCycle.find(r => r.category === 'book') || {}).avg_days }} 天卖出，
                      数码平均 {{ (dashboard.goodsCycle.find(r => r.category === 'digital') || {}).avg_days }} 天，压货主要在数码。
                    </div>
                  </div>
                </div>
              </el-tab-pane>

              <el-tab-pane label="数仓" name="dw">
                <div class="admin-toolbar">
                  <div style="margin-left:auto;display:flex;gap:8px;align-items:center">
                    <el-select v-model="dwRunLayer" size="small" style="width:128px">
                      <el-option label="全部" value="ALL" />
                      <el-option v-for="l in ['ODS','DIM','DWD','DWS','ADS']" :key="l" :label="l" :value="l" />
                    </el-select>
                    <el-button type="primary" size="small" :loading="dwRunning" @click="runDw">跑这一层</el-button>
                    <el-button size="small" @click="loadDw(); loadHive()">刷新</el-button>
                  </div>
                </div>

                <!-- 卡片行数取自快照：_1d 表只保留最新一天，行数等于该维度的取值个数
                     （overview 1 行、channel 5 行、page_top 6 行），不是覆盖天数 -->
                <div class="dw-cards">
                  <div class="dw-card" v-for="l in dwOverview.layers" :key="l.layer"
                       :class="{ on: dwLayer === l.layer }" @click="dwLayer = l.layer">
                    <b>{{ l.layer }}</b>
                    <span>{{ l.tables }} 张表</span>
                    <span>{{ fmtRows(l.rows) }} 行</span>
                  </div>
                </div>

                <div class="dash-panels" style="grid-template-columns: 1fr 1.08fr">
                  <div class="dash-panel">
                    <h4>表级血缘 · 上游 / 下游</h4>
                    <el-select v-model="dwTable" filterable clearable placeholder="选择表" size="small" style="width:100%">
                      <el-option v-for="n in dwLineage.nodes" :key="n.table"
                                 :label="n.table + '（' + n.layer + '）'" :value="n.table" />
                    </el-select>
                    <div v-if="dwPicked" style="margin-top:12px">
                      <div class="dw-flow">
                        <div class="dw-col">
                          <div class="dw-col-h">上游 {{ dwPicked.upstream.length }}</div>
                          <div class="dw-node up" v-for="t in dwPicked.upstream" :key="t" @click="dwTable = t">{{ t }}</div>
                          <div class="muted" v-if="!dwPicked.upstream.length" style="font-size:12px">无（源表）</div>
                        </div>
                        <div class="dw-arrow">→</div>
                        <div class="dw-col cur-col">
                          <div class="dw-col-h">当前</div>
                          <div class="dw-node cur">{{ dwPicked.table }}</div>
                          <div class="muted" style="font-size:12px">{{ fmtRows(dwPicked.rows) }} 行</div>
                        </div>
                        <div class="dw-arrow">→</div>
                        <div class="dw-col">
                          <div class="dw-col-h">下游 {{ dwPicked.downstream.length }}</div>
                          <div class="dw-node down" v-for="t in dwPicked.downstream" :key="t" @click="dwTable = t">{{ t }}</div>
                          <div class="muted" v-if="!dwPicked.downstream.length" style="font-size:12px">无（终点）</div>
                        </div>
                      </div>
                    </div>
                    <div class="muted" v-else style="margin-top:10px;font-size:12.5px">
                      共 {{ dwLineage.nodes.length }} 张表、{{ dwLineage.edges.length }} 条血缘边
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>最近装载</h4>
                    <el-table :data="dwOverview.recentRuns" size="small" style="width:100%" max-height="260">
                      <el-table-column prop="layer" label="层" width="46" />
                      <el-table-column label="任务" show-overflow-tooltip>
                        <template #default="{ row }">
                          <span :title="row.message || ''">{{ row.job_name }}</span>
                        </template>
                      </el-table-column>
                      <el-table-column label="行数" width="62">
                        <template #default="{ row }">{{ num(row.row_count) }}</template>
                      </el-table-column>
                      <el-table-column label="耗时" width="72">
                        <template #default="{ row }">
                          <span :title="row.end_time ? '完成于 ' + String(row.end_time).replace('T', ' ').slice(0, 19) : ''">
                            {{ row.seconds ? row.seconds + 's' : (row.end_time ? String(row.end_time).slice(11, 19) : '—') }}
                          </span>
                        </template>
                      </el-table-column>
                      <el-table-column label="状态" width="84">
                        <template #default="{ row }">
                          <el-tag :type="row.status === 'SUCCESS' || row.status === 'OK' ? 'success' : 'danger'" size="small">
                            {{ row.status === 'SUCCESS' ? 'OK' : row.status }}
                          </el-tag>
                        </template>
                      </el-table-column>
                    </el-table>
                    <div class="muted" style="margin-top:8px;font-size:12.5px">
                      质检最近一次：PASS {{ dwOverview.quality.PASS }} / WARN {{ dwOverview.quality.WARN }} / FAIL {{ dwOverview.quality.FAIL }}
                    </div>
                  </div>
                </div>

                <div class="dw-cards" v-if="hiveTables.length" style="margin-top:12px">
                  <div class="dw-card" v-for="t in hiveTables" :key="t.key">
                    <div class="dw-layer" style="font-size:11px">{{ t.table }}</div>
                    <div class="dw-count">{{ t.exists ? num(t.rows) + ' 行' : '未生成' }}</div>
                  </div>
                </div>

                <div class="dash-panels" style="margin-top:14px" v-if="hiveData.available">
                  <div class="dash-panel">
                    <h4>
                      Hive 数仓 · {{ hiveData.stat_days > 1 ? '近 ' + hiveData.stat_days + ' 日（' + hiveData.from_dt + ' ~ ' + hiveData.to_dt + '）' : hiveData.dt }}
                    </h4>
                    <div class="flow-kpi">
                      <div><b>{{ num(hiveData.overview.pv) }}</b><span>浏览量 PV</span></div>
                      <div><b>{{ num(hiveData.overview.uv) }}</b><span>访客 UV</span></div>
                      <div><b>{{ num(hiveData.overview.session_cnt) }}</b><span>会话数</span></div>
                      <div><b>{{ hiveData.overview.jump_rate }}%</b><span>跳出率</span></div>
                      <div><b>{{ hiveData.overview.pages_per_session }}</b><span>页/会话</span></div>
                      <div><b>{{ hiveData.overview.avg_page_sec }}s</b><span>页均停留</span></div>
                    </div>
                  </div>

                  <div class="dash-panel">
                    <h4>交易</h4>
                    <div class="flow-kpi">
                      <div><b>{{ num(hiveData.trade.order_cnt) }}</b><span>订单</span></div>
                      <div><b>{{ num(hiveData.trade.deal_cnt) }}</b><span>成交</span></div>
                      <div><b>¥{{ Store.money(hiveData.trade.gmv) }}</b><span>GMV</span></div>
                      <div><b>¥{{ Store.money(hiveData.trade.avg_price) }}</b><span>客单价</span></div>
                      <div><b>{{ num(hiveData.trade.on_sale_cnt) }}</b><span>在售</span></div>
                    </div>
                  </div>
                </div>

                <div class="dash-panels" style="margin-top:14px" v-if="hiveData.available">
                  <div class="dash-panel">
                    <h4>会话路径</h4>
                    <el-table :data="hiveData.path" size="small" style="width:100%" max-height="320">
                      <el-table-column label="路径" min-width="190">
                        <template #default="{ row }">
                          <span style="font-family:ui-monospace,monospace;font-size:12px">{{ row.path }}</span>
                        </template>
                      </el-table-column>
                      <el-table-column label="会话" width="66">
                        <template #default="{ row }">{{ num(row.session_cnt) }}</template>
                      </el-table-column>
                      <el-table-column label="占比" width="66">
                        <template #default="{ row }">{{ pct(row.path_share, 1) }}</template>
                      </el-table-column>
                      <el-table-column label="下单会话" width="80">
                        <template #default="{ row }">{{ num(row.conv_cnt) }}</template>
                      </el-table-column>
                      <el-table-column label="转化" width="66">
                        <template #default="{ row }">
                          <span :style="{ color: row.conv_rate > 0.2 ? 'var(--green)' : '#8b9a96' }">
                            {{ pct(row.conv_rate, 2) }}
                          </span>
                        </template>
                      </el-table-column>
                    </el-table>
                  </div>

                  <div class="dash-panel">
                    <h4>机型 Top {{ hiveData.device.length }} · 近 30 日</h4>
                    <div class="rp-list">
                      <div class="rp-row" v-for="d in hiveData.device" :key="d.rank_no">
                        <span class="rp-m" style="width:152px">{{ d.brand }} {{ d.model }}</span>
                        <div class="rp-bar"><i :style="{ width: Math.min(100, d.pv_ratio * 5) + '%' }"></i></div>
                        <span class="rp-v">{{ d.os }}</span>
                        <span class="rp-n">{{ num(d.pv) }} · {{ d.pv_ratio }}%</span>
                      </div>
                    </div>
                  </div>
                </div>

                <div class="dash-panels" style="margin-top:14px" v-if="hiveData.available">
                  <div class="dash-panel">
                    <h4>启动日志 · 近 30 日 · 渠道 × 入口</h4>
                    <el-table :data="hiveData.start" size="small" style="width:100%" max-height="260">
                      <el-table-column prop="channel" label="渠道" width="90" />
                      <el-table-column prop="entry" label="入口" width="88" />
                      <el-table-column label="启动" width="70">
                        <template #default="{ row }">{{ num(row.starts) }}</template>
                      </el-table-column>
                      <el-table-column label="用户" width="70">
                        <template #default="{ row }">{{ num(row.users) }}</template>
                      </el-table-column>
                      <el-table-column label="设备" width="70">
                        <template #default="{ row }">{{ num(row.devices) }}</template>
                      </el-table-column>
                      <el-table-column label="加载 ms" width="88">
                        <template #default="{ row }">{{ row.avg_loading_ms }}</template>
                      </el-table-column>
                      <el-table-column label="开屏广告" width="88">
                        <template #default="{ row }">{{ num(row.ad_starts) }}</template>
                      </el-table-column>
                    </el-table>
                  </div>
                </div>

                <div class="dash-panels" style="margin-top:14px">
                  <div class="dash-panel" style="grid-column:1 / -1">
                    <h4>数据质量 · 六性（最近一批 {{ dwQuality.total || 0 }} 条规则）</h4>
                    <div class="dim-grid" v-if="dwQuality.dimensions && dwQuality.dimensions.length">
                      <div class="dim-card" v-for="d in dwQuality.dimensions" :key="d.dimension">
                        <b>{{ d.dimension }}</b>
                        <span>{{ d.total }} 条</span>
                        <em :class="{ bad: d.fail > 0, warn: d.fail === 0 && d.warn > 0 }">
                          {{ d.fail > 0 ? (d.fail + ' 条异常') : (d.warn > 0 ? (d.warn + ' 条告警') : '全部通过') }}
                        </em>
                      </div>
                    </div>
                  </div>

                  <div class="dash-panel" style="grid-column:1 / -1">
                    <div class="dq-head">
                      <h4>数据质量 · 近 30 天</h4>
                      <div class="dq-kpis" v-if="dwQuality.daily.length">
                        <span class="kpi"><b>{{ dwQuality.daily.length }}</b>/30 天有质检</span>
                        <span class="kpi"><b>{{ qualityRuleTotal() }}</b>条规则累计执行</span>
                        <span class="kpi"><b>{{ qualityAvgRate() }}</b>平均通过率</span>
                        <span class="kpi"><b>{{ qualityBadTotal() }}</b>条异常</span>
                      </div>
                    </div>
                    <div class="dq-cal" v-if="dwQuality.daily.length">
                      <div class="dq-cell" v-for="c in qualityCells()" :key="c.day"
                           :class="c.cls" :title="c.tip">
                        <span class="d">{{ c.label }}</span>
                        <b>{{ c.rate }}</b>
                        <span class="n">{{ c.detail }}</span>
                      </div>
                    </div>
                    <div class="dq-legend" v-if="dwQuality.daily.length">
                      <span><i class="p"></i>全部通过</span>
                      <span><i class="w"></i>有告警</span>
                      <span><i class="f"></i>有失败</span>
                      <span><i class="e"></i>当天没跑</span>
                    </div>
                    <div class="muted" v-if="!dwQuality.daily.length" style="padding:12px">暂无数据</div>
                  </div>

                  <div class="dash-panel" style="grid-column:1 / -1">
                    <h4>最近一次质检明细</h4>
                    <el-table :data="dwQuality.latest" size="small" style="width:100%">
                      <el-table-column prop="dimension" label="维度" width="72">
                        <template #default="{ row }">
                          <span style="font-size:12px;color:#465a55">{{ row.dimension || '—' }}</span>
                        </template>
                      </el-table-column>
                      <el-table-column prop="layer" label="层" width="52" />
                      <el-table-column prop="check_name" label="规则" width="170" />
                      <el-table-column prop="table_name" label="表" width="200" />
                      <el-table-column prop="message" label="结果" show-overflow-tooltip />
                      <el-table-column label="状态" width="70">
                        <template #default="{ row }">
                          <el-tag :type="row.status === 'PASS' ? 'success' : (row.status === 'WARN' ? 'warning' : 'danger')" size="small">
                            {{ row.status }}
                          </el-tag>
                        </template>
                      </el-table-column>
                    </el-table>
                  </div>
                </div>
              </el-tab-pane>
            </el-tabs>
          </div>
        </div>

        <el-dialog v-model="rejectDialog" title="拒绝审核" width="440px">
          <p style="margin:0 0 10px;color:#52666c;font-size:13px">
            《{{ rejectTarget ? rejectTarget.title : '' }}》
          </p>
          <el-input v-model="rejectNote" type="textarea" :rows="3" maxlength="120" show-word-limit
            placeholder="填写原因，卖家会在「我的闲置」中看到，例如：描述过于简单、疑似违禁物品" />
          <template #footer>
            <el-button @click="rejectDialog = false">取消</el-button>
            <el-button type="danger" @click="confirmReject">确认拒绝</el-button>
          </template>
        </el-dialog>

        <el-dialog v-model="noticeDialog" :title="noticeForm.id ? '编辑公告' : '新增公告'" width="520px">
          <el-form label-position="top">
            <el-form-item label="公告标题">
              <el-input v-model="noticeForm.title" maxlength="40" show-word-limit />
            </el-form-item>
            <el-form-item label="公告内容">
              <el-input v-model="noticeForm.content" type="textarea" :rows="6" maxlength="800" show-word-limit />
            </el-form-item>
          </el-form>
          <template #footer>
            <el-button @click="noticeDialog = false">取消</el-button>
            <el-button type="primary" @click="saveNotice">保存</el-button>
          </template>
        </el-dialog>
      </div>
    `
  };

  window.LoginView = LoginView;
  window.PublishView = PublishView;
  window.MeView = MeView;
  window.OrdersView = OrdersView;
  window.AdminView = AdminView;
})();
