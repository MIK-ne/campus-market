
(function () {
  'use strict';

  const ChatView = {
    data() {
      return {
        text: '',
        activeId: this.$route.params.id || '',
        box: null
      };
    },
    computed: {
      me() { return Store.currentUser; },
      conversations() { return Store.myConversations(); },
      active() {
        return Store.state.conversations.find((c) => c.id === this.activeId) || null;
      },
      messages() { return this.active ? Store.messagesOf(this.active.id) : []; },
      other() {
        if (!this.active || !this.me) return {};
        const id = this.active.buyerId === this.me.id ? this.active.sellerId : this.active.buyerId;
        return Store.userById(id) || {};
      },
      item() { return this.active ? Store.itemById(this.active.itemId) : null; },
      cat() { return this.item ? Store.cat(this.item.category) : Store.categories[0]; }
    },
    watch: {
      '$route.params.id'(id) { this.activeId = id; this.scrollBottom(); }
    },
    mounted() {
      if (!this.me) {
        this.$router.push({ path: '/login', query: { redirect: this.$route.fullPath } });
        return;
      }
      if (!this.activeId && this.conversations.length) this.activeId = this.conversations[0].id;
      this.markRead();
      this.scrollBottom();
    },
    methods: {
      openConversation(id) {
        this.activeId = id;
        this.$router.push('/chat/' + id);
        this.markRead();
      },
      async markRead() {
        if (this.activeId) await Store.markConversationRead(this.activeId);
      },
      peerName(c) {
        if (!this.me || !c) return '';
        const id = c.buyerId === this.me.id ? c.sellerId : c.buyerId;
        const u = Store.userById(id);
        return u ? u.nickname : '已注销用户';
      },
      peerAvatar(c) {
        if (!this.me || !c) return '#076653';
        const id = c.buyerId === this.me.id ? c.sellerId : c.buyerId;
        const u = Store.userById(id);
        return u ? (u.color || '#076653') : '#9aa8a4';
      },
      lastMessage(c) {
        const list = Store.messagesOf(c.id);
        return list.length ? list[list.length - 1].content : '开始聊聊吧';
      },
      async send() {
        // 回车也会走到这里：空内容不发；连按/双击用 _sending 挡住，避免重复提交
        if (this._sending) return;
        const text = String(this.text || '').trim();
        if (!text) return;
        if (!this.activeId) { this.$message.info('先选一个会话'); return; }
        this._sending = true;
        try {
          const r = await Store.sendMessage(this.activeId, text);
          if (!r.ok) { this.$message.error(r.msg); return; }
          this.text = '';
          this.$nextTick(this.scrollBottom);
        } finally {
          this._sending = false;
        }
      },
      scrollBottom() {
        this.$nextTick(() => {
          const el = this.$refs.msgList;
          if (el) el.scrollTop = el.scrollHeight;
        });
      },
      goItem() { if (this.item) this.$router.push('/item/' + this.item.id); }
    },
    template: `
      <div class="page">
        <div class="container">
          <div class="chat-shell">
            <aside class="chat-side">
              <div class="chat-side-head">
                <b>消息</b>
                <span class="muted">共 {{ conversations.length }} 个会话</span>
              </div>
              <div class="chat-conv-list">
                <div v-for="c in conversations" :key="c.id"
                     class="chat-conv" :class="{ on: c.id === activeId }"
                     @click="openConversation(c.id)">
                  <span class="avatar xs" :style="{ background: peerAvatar(c) }">
                    {{ peerName(c).slice(0, 1) }}
                  </span>
                  <div class="cc-main">
                    <div class="cc-top">
                      <b>{{ peerName(c) }}</b>
                      <span class="muted">{{ Store.timeAgo(c.updatedAt) }}</span>
                    </div>
                    <div class="cc-last">{{ lastMessage(c) }}</div>
                  </div>
                  <span v-if="Store.unreadCount(c.id)" class="cc-badge">{{ Store.unreadCount(c.id) }}</span>
                </div>
                <el-empty v-if="!conversations.length" description="还没有会话，去商品详情页联系卖家吧" :image-size="60" />
              </div>
            </aside>

            <section class="chat-main" v-if="active">
              <header class="chat-head">
                <div class="ch-who">
                  <span class="avatar xs" :style="{ background: other.color || '#076653' }">
                    {{ (other.nickname || '?').slice(0, 1) }}
                  </span>
                  <div>
                    <b>{{ other.nickname || '已注销用户' }}</b>
                    <div class="muted" style="font-size:11.5px">{{ other.college }}</div>
                  </div>
                </div>
                <el-button size="small" @click="goItem">查看商品</el-button>
              </header>

              <div class="chat-item-bar" v-if="item" @click="goItem">
                <span class="chat-item-cover" :style="{ background: 'linear-gradient(135deg,' + cat.g1 + ',' + cat.g2 + ')' }">
                  {{ cat.emoji }}
                </span>
                <span class="ci-title">{{ item.title }}</span>
                <b class="ci-price">¥{{ Store.money(item.price) }}</b>
              </div>

              <div class="chat-msgs" ref="msgList">
                <div v-for="m in messages" :key="m.id" class="chat-msg"
                     :class="{ mine: m.senderId === me.id }">
                  <span class="avatar xs" :style="{ background: m.senderId === me.id ? (me.color || '#076653') : (other.color || '#2f6fa8') }">
                    {{ m.senderId === me.id ? (me.nickname || '我').slice(0, 1) : (other.nickname || '?').slice(0, 1) }}
                  </span>
                  <div class="cm-body">
                    <div class="cm-bubble">{{ m.content }}</div>
                    <div class="cm-time">{{ Store.fullTime(m.createdAt) }}</div>
                  </div>
                </div>
                <el-empty v-if="!messages.length" description="还没有消息，打个招呼吧" :image-size="60" />
              </div>

              <footer class="chat-compose">
                <el-input v-model="text" type="textarea" :rows="2" maxlength="500"
                          placeholder="输入消息，回车发送，Shift+回车换行"
                          @keydown.enter.exact.prevent="send" />
                <el-button type="primary" @click="send" :disabled="!text.trim()">发送</el-button>
              </footer>
            </section>

            <section class="chat-main chat-empty" v-else>
              <el-empty description="选择一个会话开始聊天，或前往商品详情页联系卖家" />
            </section>
          </div>
        </div>
      </div>
    `
  };

  window.ChatView = ChatView;
})();
