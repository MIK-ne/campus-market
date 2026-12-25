/* 前端数据层：读接口读 state 缓存（init() 从 /api/bootstrap 装载），写接口 async 调 /api 后刷新缓存。
 * 商品三维度独立：审核 audit / 上下架 shelf / 交易 trade；首页只出「审核通过 + 上架 + 未售出」。 */
(function () {
  'use strict';

  const KEY = 'campus_market_v3';
  const SESSION_HOURS = 24;   // 需求：Session 保持 24 小时
  const IMG_MAX = 10 * 1024 * 1024; // 需求：单文件上限 10MB
  const PAGE_SIZE = 8;

  const CATEGORIES = [
    { key: 'digital', label: '闲置数码', emoji: '💻', g1: '#eaf1fd', g2: '#d3e2fb' },
    { key: 'commute', label: '校园代步', emoji: '🛴', g1: '#e9f8f1', g2: '#cdeee0' },
    { key: 'appliance', label: '电器日用', emoji: '🔌', g1: '#fff4e8', g2: '#ffe2c8' },
    { key: 'book', label: '图书教材', emoji: '📚', g1: '#eaf7f0', g2: '#cfeade' },
    { key: 'beauty', label: '美妆衣物', emoji: '👗', g1: '#fdf0f6', g2: '#f8dceb' },
    { key: 'sport', label: '运动棋牌', emoji: '🏸', g1: '#eef6e8', g2: '#dbeccc' },
    { key: 'ticket', label: '票券小物', emoji: '🎫', g1: '#f4f0fb', g2: '#e5dcf7' }
  ];

  const CONDITIONS = ['全新', '几乎全新', '九成新', '八成新', '六成新'];
  const CAMPUSES = ['东校区', '西校区', '南校区', '北校区', '校外周边'];

  const ITEM_STATUS = {
    pending: { label: '待审核', type: 'warning' },
    on: { label: '已通过', type: 'success' },
    rejected: { label: '已拒绝', type: 'danger' }
  };

  /* 需求：商品交易状态与订单状态保持一致 */
  const TRADE_STATUS = {
    available: { label: '在售', type: 'success' },
    reserved: { label: '已预订', type: 'warning' },
    sold: { label: '已售出', type: 'info' }
  };

  const SHELF_STATUS = {
    on: { label: '已上架', type: 'success' },
    off: { label: '已下架', type: 'info' }
  };

  /* 订单状态机：created 待付款 → paid 待交付 → done 已完成；created/paid 可取消 → cancelled */
  const ORDER_STATUS = {
    created: { label: '待付款', type: 'warning' },
    paid: { label: '待交付', type: '' },
    done: { label: '已完成', type: 'success' },
    cancelled: { label: '已取消', type: 'info' }
  };

  const t = (days) => Date.now() - Math.round(days * 86400000);

  function seed() {
    const d = {
      version: 3,
      users: [
        { id: 'u1', color: '#076653', phone: '13800136621', password: '123456', nickname: '金同学', qq: '861234507', college: '计算机学院 · 2024级', campus: '东校区', power: 10, status: 'active', joinedAt: t(160) },
        { id: 'u2', color: '#2f6fa8', phone: '13900003382', password: '123456', nickname: '陈亦然', qq: '55201934', college: '外国语学院 · 2023级', campus: '西校区', power: 10, status: 'active', joinedAt: t(320) },
        { id: 'u3', color: '#a15c1e', phone: '13700009014', password: '123456', nickname: '周予安', qq: '1002377581', college: '机械工程学院 · 2022级', campus: '南校区', power: 10, status: 'active', joinedAt: t(420) },
        { id: 'u4', color: '#8c3f5e', phone: '13500007729', password: '123456', nickname: '苏念', qq: '2874011663', college: '艺术设计学院 · 2023级', campus: '北校区', power: 10, status: 'active', joinedAt: t(210) },
        { id: 'u5', color: '#5b4b8a', phone: '13600004451', password: '123456', nickname: '赵明宇', qq: '1120345788', college: '经济管理学院 · 2024级', campus: '东校区', power: 10, status: 'active', joinedAt: t(95) },
        { id: 'u6', color: '#7a8380', phone: '13355550088', password: '123456', nickname: '违规账号示例', qq: '', college: '—', campus: '东校区', power: 10, status: 'frozen', joinedAt: t(60) },
        { id: 'u9', color: '#3a4b47', phone: '13900000090', password: '123456', nickname: '平台管理员', qq: '', college: '校园集市运营组', campus: '东校区', power: 90, status: 'active', joinedAt: t(500) }
      ],
      items: [
        { id: 'i01', title: 'iPad Air 4 64G 深空灰 + 原装保护壳', price: 1750, originPrice: 4399, category: 'digital', condition: '九成新', campus: '东校区', sellerId: 'u3', status: 'on', views: 780, createdAt: t(0.25), images: [], desc: '屏幕无划痕，一直贴膜带壳，电池健康度 92%。\n配原装保护壳、第三方触控笔，可以当面验机。' },
        { id: 'i02', title: '罗技 MX Keys 无线键盘（含原装手托）', price: 260, originPrice: 699, category: 'digital', condition: '九成新', campus: '西校区', sellerId: 'u2', status: 'on', views: 341, createdAt: t(2), images: [], desc: '自用半年，无磕碰，蓝牙和接收器都在。打字手感好，写代码写论文都合适。' },
        { id: 'i03', title: '富士 Instax mini11 拍立得 + 20 张相纸', price: 360, originPrice: 799, category: 'digital', condition: '九成新', campus: '北校区', sellerId: 'u4', status: 'on', views: 402, createdAt: t(5), images: [], desc: '机身无划痕，快门正常，送 20 张相纸和挂绳。毕业照、社团活动很好用。' },
        { id: 'i04', title: 'Redmi 27 英寸 2K 显示器（含支架）', price: 520, originPrice: 899, category: 'digital', condition: '八成新', campus: '东校区', sellerId: 'u1', status: 'on', views: 188, createdAt: t(1.2), images: [], desc: '宿舍用过一年，无亮点无坏点，接口 HDMI + DP。搬宿舍出了，自提优先。' },
        { id: 'i05', title: 'AirPods 2 代（充电盒有使用痕迹）', price: 200, originPrice: 999, category: 'digital', condition: '八成新', campus: '南校区', sellerId: 'u5', status: 'on', views: 96, createdAt: t(3.4), images: [], desc: '左右耳续航正常，充电盒外壳有细微划痕，不影响使用。可当面测试连麦。' },
        { id: 'i06', title: 'Kindle 青春版 8G 带保护套', price: 190, originPrice: 558, category: 'digital', condition: '九成新', campus: '西校区', sellerId: 'u2', status: 'on', views: 141, createdAt: t(6), images: [], desc: '看完几本书就吃灰了，屏幕无划痕，已恢复出厂设置，送保护套。' },

        { id: 'i07', title: '捷安特 ATX 山地车 21 速，刚保养完', price: 420, originPrice: 1580, category: 'commute', condition: '八成新', campus: '南校区', sellerId: 'u3', status: 'on', views: 512, createdAt: t(1), images: [], desc: '骑了两年，链条刹车刚上油，变速顺畅。送车锁和打气筒，南校区车棚看车。' },
        { id: 'i08', title: '小米电动滑板车 3 代（续航 20km）', price: 680, originPrice: 1999, category: 'commute', condition: '八成新', campus: '东校区', sellerId: 'u1', status: 'on', views: 264, createdAt: t(2.6), images: [], desc: '上学期通勤用，电池健康，轮胎刚换。折叠扣有点松，已用胶带加固。' },
        { id: 'i09', title: '折叠自行车 20 寸（可进电梯）', price: 260, originPrice: 780, category: 'commute', condition: '七成新', campus: '北校区', sellerId: 'u4', status: 'on', views: 87, createdAt: t(4.5), images: [], desc: '车架有正常使用掉漆，骑行正常，适合宿舍到教学楼代步。' },
        { id: 'i10', title: '头盔 + 车灯套装（全新未拆）', price: 45, originPrice: 129, category: 'commute', condition: '全新', campus: '西校区', sellerId: 'u5', status: 'on', views: 42, createdAt: t(0.8), images: [], desc: '买重了，包装未拆，头盔可调节头围，车灯前后一套。' },

        { id: 'i11', title: '小米米家台灯 Pro 护眼版，全新未拆', price: 65, originPrice: 199, category: 'appliance', condition: '全新', campus: '东校区', sellerId: 'u5', status: 'on', views: 96, createdAt: t(0.2), images: [], desc: '买重了，包装都没拆，可以当面拆封验货。原价 199。' },
        { id: 'i12', title: '膳魔师保温杯 500ml 雾霾蓝', price: 60, originPrice: 159, category: 'appliance', condition: '全新', campus: '东校区', sellerId: 'u1', status: 'on', views: 64, createdAt: t(0.5), images: [], desc: '全新未使用，包装齐全，当时凑单买多了，原价一半出。' },
        { id: 'i13', title: '折叠收纳箱 三件套（宿舍神器）', price: 30, originPrice: 89, category: 'appliance', condition: '九成新', campus: '东校区', sellerId: 'u5', status: 'on', views: 27, createdAt: t(6), images: [], desc: '大中小三个，可折叠，搬宿舍特别方便，无破损。' },
        { id: 'i14', title: '宿舍小风扇 USB 供电（静音款）', price: 22, originPrice: 69, category: 'appliance', condition: '九成新', campus: '南校区', sellerId: 'u3', status: 'on', views: 33, createdAt: t(7.2), images: [], desc: '三档风速，噪音很小，USB 供电，线齐全。' },
        { id: 'i15', title: '迷你电煮锅 1.2L（宿舍可用）', price: 48, originPrice: 139, category: 'appliance', condition: '八成新', campus: '西校区', sellerId: 'u2', status: 'on', views: 158, createdAt: t(3), images: [], desc: '煮面煮粥都行，自动断电，内胆有不粘涂层，无糊底。' },

        { id: 'i16', title: '高数教材 + 同步辅导（同济第七版）', price: 35, originPrice: 128, category: 'book', condition: '九成新', campus: '东校区', sellerId: 'u2', status: 'on', views: 268, createdAt: t(3.1), images: [], desc: '上下册 + 习题全解，上册有少量铅笔笔记，不影响使用。' },
        { id: 'i17', title: '考研英语一真题全套（2010—2024）', price: 48, originPrice: 160, category: 'book', condition: '九成新', campus: '东校区', sellerId: 'u1', status: 'on', views: 156, createdAt: t(8), images: [], desc: '全套真题 + 解析，我做完一遍就上岸了，答案部分有少量红笔批注。' },
        { id: 'i18', title: '四六级词汇书 + 真题（全新未写）', price: 15, originPrice: 59, category: 'book', condition: '全新', campus: '南校区', sellerId: 'u3', status: 'on', views: 33, createdAt: t(1), images: [], desc: '买来没翻开过，一次四级就过了，转给需要的同学。' },
        { id: 'i19', title: '数据结构与算法 教材 + 课程笔记', price: 28, originPrice: 89, category: 'book', condition: '八成新', campus: '东校区', sellerId: 'u4', status: 'on', views: 71, createdAt: t(5.5), images: [], desc: '教材有划线，笔记是手写的重点整理，期末复习好用。' },

        { id: 'i20', title: '带灯化妆镜（三色光，可充电）', price: 30, originPrice: 99, category: 'beauty', condition: '九成新', campus: '北校区', sellerId: 'u4', status: 'on', views: 51, createdAt: t(7), images: [], desc: '三色光可调亮度，充一次电用一周，镜面无磕碰。' },
        { id: 'i21', title: '加绒连帽卫衣 男款 L 码（仅试穿）', price: 55, originPrice: 199, category: 'beauty', condition: '几乎全新', campus: '西校区', sellerId: 'u2', status: 'on', views: 38, createdAt: t(2.2), images: [], desc: '尺码买大了，只试穿过一次，吊牌还在，颜色是深灰。' },

        { id: 'i22', title: '迪卡侬羽毛球拍 双拍套装', price: 55, originPrice: 159, category: 'sport', condition: '八成新', campus: '北校区', sellerId: 'u4', status: 'on', views: 120, createdAt: t(3.3), images: [], desc: '两支拍 + 三个球，拉线还很有弹性，适合新手约球。' },
        { id: 'i23', title: '可调节哑铃 一对 2×10kg', price: 120, originPrice: 299, category: 'sport', condition: '八成新', campus: '南校区', sellerId: 'u3', status: 'on', views: 64, createdAt: t(4.1), images: [], desc: '在家练够用，配重片齐全，自提（有点重）。' },
        { id: 'i24', title: '木质象棋 一副 + 折叠棋盘', price: 25, originPrice: 88, category: 'sport', condition: '九成新', campus: '东校区', sellerId: 'u5', status: 'on', views: 19, createdAt: t(9), images: [], desc: '棋子完整，棋盘可折叠，宿舍楼下就能开局。' },

        { id: 'i25', title: '校园话剧社公演门票 2 张（周五场）', price: 20, originPrice: 40, category: 'ticket', condition: '全新', campus: '东校区', sellerId: 'u4', status: 'on', views: 45, createdAt: t(1.5), images: [], desc: '周五 19:00 大学生活动中心，位置靠前。临时有课去不了，原价转。' },
        { id: 'i26', title: '电影兑换券 4 张（校内影院通用）', price: 60, originPrice: 120, category: 'ticket', condition: '全新', campus: '西校区', sellerId: 'u2', status: 'on', views: 30, createdAt: t(2.8), images: [], desc: '有效期到明年 3 月，不限场次，一次性出。' },

        { id: 'i27', title: '宿舍床上折叠小桌板', price: 25, originPrice: 69, category: 'appliance', condition: '几乎全新', campus: '南校区', sellerId: 'u5', status: 'pending', views: 6, createdAt: t(0.1), images: [], desc: '用了不到一个月，桌面无划痕，可折叠收起来不占地。' },
        { id: 'i28', title: '机械键盘 87 键 茶轴', price: 180, originPrice: 499, category: 'digital', condition: '九成新', campus: '东校区', sellerId: 'u1', status: 'pending', views: 3, createdAt: t(0.05), images: [], desc: '键帽有轻微使用痕迹，轴体正常，无卡键。' },
        { id: 'i29', title: '自行车 便宜出 有意私聊', price: 100, originPrice: null, category: 'commute', condition: '六成新', campus: '东校区', sellerId: 'u1', status: 'rejected', views: 12, createdAt: t(2), images: [], desc: '车。', auditNote: '商品描述过于简单，请补充品牌型号、成色与实拍图片后重新提交。' }
      ],
      comments: [
        { id: 'c1', itemId: 'i01', userId: 'u1', content: '电池健康度大概多少呀？能不能当面验机？', mentions: [], createdAt: t(0.2) },
        { id: 'c2', itemId: 'i01', userId: 'u3', content: '@金同学 92%，可以在东校区图书馆门口验机，带笔记本过来测都行。', mentions: ['u1'], createdAt: t(0.18) },
        { id: 'c3', itemId: 'i01', userId: 'u2', content: '同问，配件还在吗？', mentions: [], createdAt: t(0.1) },
        { id: 'c4', itemId: 'i16', userId: 'u1', content: '这套书习题册的答案部分也包含吗？', mentions: [], createdAt: t(2.4) },
        { id: 'c5', itemId: 'i16', userId: 'u2', content: '@金同学 包含的，习题全解单独一本，都在照片里那堆。', mentions: ['u1'], createdAt: t(2.2) },
        { id: 'c6', itemId: 'i07', userId: 'u5', content: '车架是几寸的？我 175 骑着合不合适', mentions: [], createdAt: t(3) },
        { id: 'c7', itemId: 'i07', userId: 'u3', content: '@赵明宇 M 号车架，175 正好，可以先来试骑。', mentions: ['u5'], createdAt: t(2.9) },
        { id: 'c8', itemId: 'i11', userId: 'u4', content: '台灯还在吗？想今晚就来自提', mentions: [], createdAt: t(0.15) }
      ],
      announces: [
        {
          id: 'a1', title: '关于冬季学期二手集市线下活动的通知', authorId: 'u9',
          content: '本周六 9:00—16:00 在大学生活动中心一层举办线下二手集市，已在平台发布商品的同学可携带物品现场摆摊，摊位免费。\n请提前在平台确认商品状态，现场交易请注意财物安全。',
          createdAt: t(0.6), updatedAt: t(0.6)
        },
        {
          id: 'a2', title: '平台上线商品审核机制说明', authorId: 'u9',
          content: '自本周起，新发布的商品需要管理员审核通过后才会在首页展示，审核一般在 24 小时内完成。\n若商品被拒绝，可在「我的闲置」中查看原因，修改后重新提交。',
          createdAt: t(3.2), updatedAt: t(3.2)
        },
        {
          id: 'a3', title: '关于禁止发布违禁物品的公告', authorId: 'u9',
          content: '平台禁止发布管制刀具、仿真枪、易燃易爆品、代写代考、银行卡及账号交易等信息。\n一经发现将直接删除商品并冻结账号，情节严重的移交学校相关部门处理。',
          createdAt: t(12), updatedAt: t(12)
        }
      ],
      /* 需求：收藏 + 浏览历史 + 订单，均按 userId 归属 */
      favorites: [
        { id: 'f1', userId: 'u1', itemId: 'i01', createdAt: t(1.2) },
        { id: 'f2', userId: 'u1', itemId: 'i07', createdAt: t(0.9) },
        { id: 'f3', userId: 'u1', itemId: 'i16', createdAt: t(0.4) },
        { id: 'f4', userId: 'u2', itemId: 'i01', createdAt: t(0.6) }
      ],
      history: [
        { userId: 'u1', itemId: 'i01', viewedAt: t(0.15) },
        { userId: 'u1', itemId: 'i07', viewedAt: t(0.5) },
        { userId: 'u1', itemId: 'i16', viewedAt: t(1.1) },
        { userId: 'u1', itemId: 'i22', viewedAt: t(2.4) }
      ],
      orders: [
        { id: 'o1', orderNo: 'CM20261203000001', itemId: 'i12', buyerId: 'u5', sellerId: 'u1', price: 60,
          status: 'paid', createdAt: t(1.4), paidAt: t(1.35), payMethod: '模拟支付' },
        { id: 'o2', orderNo: 'CM20261128000002', itemId: 'i19', buyerId: 'u2', sellerId: 'u4', price: 28,
          status: 'done', createdAt: t(5.2), paidAt: t(5.1), finishedAt: t(4.6), payMethod: '模拟支付' },
        { id: 'o3', orderNo: 'CM20261125000003', itemId: 'i24', buyerId: 'u3', sellerId: 'u5', price: 25,
          status: 'cancelled', createdAt: t(8.4), cancelledAt: t(8.2), cancelBy: 'buyer', cancelReason: '约的时间对不上' }
      ],
      /* 即时聊天：会话以 buyerId+sellerId+itemId 唯一，消息挂在会话下 */
      conversations: [
        { id: 'v1', itemId: 'i01', buyerId: 'u1', sellerId: 'u3', createdAt: t(0.3), updatedAt: t(0.05) },
        { id: 'v2', itemId: 'i07', buyerId: 'u5', sellerId: 'u3', createdAt: t(0.6), updatedAt: t(0.2) }
      ],
      messages: [
        { id: 'm1', conversationId: 'v1', senderId: 'u1', content: '你好，iPad 还在吗？电池健康度 92% 确认能验机吗？', createdAt: t(0.3), read: true },
        { id: 'm2', conversationId: 'v1', senderId: 'u3', content: '在的，明天下午图书馆门口可以当面验，带电脑来测都行。', createdAt: t(0.2), read: true },
        { id: 'm3', conversationId: 'v1', senderId: 'u1', content: '好，那我明天下课过去。', createdAt: t(0.05), read: false },
        { id: 'm4', conversationId: 'v2', senderId: 'u5', content: '山地车车架是 M 号吗？', createdAt: t(0.6), read: true },
        { id: 'm5', conversationId: 'v2', senderId: 'u3', content: '对，M 号，175 骑着正合适，可以先来试骑。', createdAt: t(0.2), read: false }
      ],
      session: { userId: null, expiresAt: 0 }
    };

    /* 种子商品补交易状态，保证与订单一致 */
    const tradeOf = { i12: 'reserved', i19: 'sold' };
    d.items.forEach((it) => {
      it.shelf = 'on';
      it.tradeStatus = tradeOf[it.id] || 'available';
      it.soldAt = it.tradeStatus === 'sold' ? t(4.6) : null;
    });
    return d;
  }

  function load() {
    try {
      const raw = localStorage.getItem(KEY);
      if (!raw) return seed();
      const d = JSON.parse(raw);
      if (!d || d.version !== 3 || !Array.isArray(d.items)) return seed();
      if (!Array.isArray(d.announces)) d.announces = [];
      if (!Array.isArray(d.comments)) d.comments = [];
      if (!Array.isArray(d.favorites)) d.favorites = [];
      if (!Array.isArray(d.orders)) d.orders = [];
      if (!Array.isArray(d.history)) d.history = [];
      if (!Array.isArray(d.conversations)) d.conversations = [];
      if (!Array.isArray(d.messages)) d.messages = [];
      d.items.forEach((it) => {
        if (!it.shelf) it.shelf = 'on';
        if (!it.tradeStatus) it.tradeStatus = 'available';
        if (it.soldAt === undefined) it.soldAt = null;
      });
      return d;
    } catch (e) {
      return seed();
    }
  }

  /* 真实数据源是后端 MySQL：state 初始为空，init() 拉取 /api/bootstrap 灌入。 */
  const emptyState = () => ({
    version: 3, users: [], items: [], comments: [], announces: [],
    favorites: [], history: [], orders: [], conversations: [], messages: [],
    /* 首页分类分区与分类角标由后端 /api/items/blocks 提供 */
    blocks: [], catCounts: null, itemTotal: 0,
    session: { userId: null, expiresAt: 0 }
  });
  const state = Vue.reactive(emptyState());
  /* 大屏指标来自数仓 ADS 回流（/api/stats/dashboard）；
     未加载或后端不可用时，dashboard getter 回退到本地计算。 */
  const adsDashboard = Vue.ref(null);
  /* 首页 hero 的平台统计（游客也能看）：来自 /api/stats，不用 state.orders 现算。 */
  const siteStats = Vue.ref(null);
  /* 首页热榜：类目成交榜 + 卖家成交榜，读 Hive ADS 回流表（/api/hot/board），与大屏同口径。 */
  const hotBoard = Vue.ref(null);
  /* 卖家信任标识（已完成单数 / 在校身份），按商品卡片批量拉，key 是字符串 id */
  const sellerTrust = Vue.ref({});
  /* 每个卖家信任标识的拉取时间：缓存 5 分钟，完成新订单后标签不会一直是旧的 */
  const sellerTrustAt = {};

  const uid = (p) => p + Math.random().toString(36).slice(2, 7) + Date.now().toString(36).slice(-3);

  /* 需求：图片以 UUID 重命名存储 */
  function uuidName(ext) {
    const hex = '0123456789abcdef';
    let s = '';
    for (let i = 0; i < 32; i++) s += hex[Math.floor(Math.random() * 16)];
    return s + (ext || '.jpg');
  }

  const money = (n) => {
    const v = Number(n) || 0;
    return Number.isInteger(v) ? String(v) : v.toFixed(2);
  };

  function timeAgo(ts) {
    if (!ts) return '';
    const min = Math.floor((Date.now() - ts) / 60000);
    if (min < 1) return '刚刚';
    if (min < 60) return min + ' 分钟前';
    const h = Math.floor(min / 60);
    if (h < 24) return h + ' 小时前';
    const d = Math.floor(h / 24);
    if (d < 30) return d + ' 天前';
    return new Date(ts).toLocaleDateString('zh-CN');
  }

  function fullTime(ts) {
    if (!ts) return '—';
    const d = new Date(ts);
    const p = (x) => String(x).padStart(2, '0');
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
  }

  const maskPhone = (p) => (p ? String(p).replace(/^(\d{3})\d{4}(\d{4})$/, '$1****$2') : '');

  const Store = Vue.reactive({
    state,
    adsDashboard,
    siteStats,
    hotBoard,
    sellerTrust,
    categories: CATEGORIES,
    conditions: CONDITIONS,
    campuses: CAMPUSES,
    itemStatus: ITEM_STATUS,
    tradeStatus: TRADE_STATUS,
    shelfStatus: SHELF_STATUS,
    orderStatus: ORDER_STATUS,
    imgMax: IMG_MAX,
    pageSize: PAGE_SIZE,
    money, timeAgo, fullTime, maskPhone, uuidName,

    /* ---------------- 后端数据装载 ---------------- */
    /* 启动时调用：拉取全部数据到 state。离线时降级到本地种子数据（便于无后端演示）。 */
    async init() {
      try {
        // /api/stats 是公开接口，游客也能拿到真实成交数；与 bootstrap 并行拉取，不增加首屏等待
        const [data, stats] = await Promise.all([
          Api.bootstrap(),
          Api.publicStats().catch(() => null)
        ]);
        this.applyBootstrap(data);
        siteStats.value = stats;
        return { ok: true, online: true };
      } catch (e) {
        console.warn('后端未连接，使用本地演示数据：', e.message);
        Object.keys(state).forEach((k) => delete state[k]);
        Object.assign(state, seed());
        return { ok: true, online: false, msg: e.message };
      }
    },

    /* 大屏指标：拉数仓 ADS 回流结果。失败时清除缓存，回退到本地计算。 */
    async loadDashboard() {
      try {
        const data = await Api.stats();
        /* 回流表的 rank_no 按成交额排，而大屏列表与 TOP10 图标注的是成交单数，
           不重排会出现“12 单排在 18 单前面”。统一按单数降序、同单数比成交额。 */
        if (data && Array.isArray(data.sellerRank)) {
          data.sellerRank = data.sellerRank.slice().sort((a, b) =>
            Number(b.sold || 0) - Number(a.sold || 0) || Number(b.income || 0) - Number(a.income || 0));
        }
        adsDashboard.value = data;
        return data;
      } catch (e) {
        console.warn('ADS 大屏指标未加载，回退本地计算：', e.message);
        adsDashboard.value = null;
        return null;
      }
    },

    /* 首页热榜：读 Hive ADS 回流表。数仓没跑 / 回流表为空时返回 null，首页隐藏该模块。 */
    async loadHotBoard() {
      try {
        const data = await Api.hotBoard();
        /* 首页榜显示的是「单」，排序也必须按单数，否则名次与数字自相矛盾 */
        if (data && Array.isArray(data.sellers)) {
          data.sellers = data.sellers.slice().sort((a, b) =>
            Number(b.sold || 0) - Number(a.sold || 0) || Number(b.income || 0) - Number(a.income || 0));
        }
        hotBoard.value = (data && (data.categories.length || data.sellers.length)) ? data : null;
        return hotBoard.value;
      } catch (e) {
        console.warn('热榜未加载（数仓回流表可能还没同步）：', e.message);
        hotBoard.value = null;
        return null;
      }
    },
    /* 卖家信任标识：一页最多 60 个卖家，已拉过的直接复用缓存，翻页不重复请求 */
    async loadSellerTrust(ids, force) {
      const uniq = Array.from(new Set((ids || []).map(String).filter(Boolean)));
      const now = Date.now();
      const TTL = 5 * 60 * 1000;
      const fresh = (id) => (id in sellerTrust.value) && (now - (sellerTrustAt[id] || 0) < TTL);
      const need = uniq.filter((id) => force || !fresh(id));
      if (!need.length) return sellerTrust.value;
      try {
        const data = await Api.sellerTrust(need.slice(0, 60));
        const got = (data && data.sellers) || {};
        sellerTrust.value = Object.assign({}, sellerTrust.value, got);
        Object.keys(got).forEach((id) => { sellerTrustAt[id] = now; });
      } catch (e) {
        /* 拿不到标识就不显示，绝不能让信任标签挡住正常的商品浏览 */
        console.warn('卖家信任标识未加载：', e.message);
      }
      return sellerTrust.value;
    },
    trustOf(id) {
      return sellerTrust.value[String(id)] || null;
    },
    /* 把后端一次装载的数据写入 state；session 从 /api/auth/me 单独恢复 */
    applyBootstrap(data) {
      /* 后端 MySQL 的 id 是数字，而路由参数（$route.params.id）和本地种子数据都是字符串。
         统一把 id 类字段转成字符串，保证 itemById('1')、me.id === item.sellerId 等
         所有 === 比较在「后端数据 / 路由参数 / 种子数据」之间一致。 */
      const ID_KEYS = ['id', 'sellerId', 'buyerId', 'userId', 'itemId', 'goodsId',
        'parentId', 'authorId', 'conversationId', 'senderId', 'toUserId', 'mentionId'];
      const norm = (row) => {
        if (!row || typeof row !== 'object') return row;
        const out = Object.assign({}, row);
        ID_KEYS.forEach((k) => {
          if (out[k] !== null && out[k] !== undefined) out[k] = String(out[k]);
        });
        return out;
      };
      /* 图片只存在后端 static/uploads，前端不再保留第二份：
         后端返回的 src 是 /static/uploads/xxx，这里拼上后端地址。 */
      const withApiImage = (row) => {
        if (!row || !Array.isArray(row.images)) return row;
        const out = Object.assign({}, row);
        out.images = row.images.map((im) => {
          if (!im || typeof im.src !== 'string' || !im.src.startsWith('/static/uploads/')) return im;
          return Object.assign({}, im, { src: Api.base + im.src });
        });
        return out;
      };
      const map = (arr) => Array.isArray(arr) ? arr.map((r) => withApiImage(norm(r))) : [];
      /* 轻量刷新（data.light）只带私有字段，不动 items/users/comments，避免全量重拉 */
      /* 公开用户列表按 public_user_dict 下发，没有手机号/QQ；
         自己的那份（data.me）走 user_dict 带联系方式，必须并回 users，
         否则「个人中心」的手机号一栏和资料设置里的手机号都是空的。 */
      if (data.me) {
        state.me = norm(data.me);
        const meId = String(data.me.id);
        const self = (state.users || []).find((u) => String(u.id) === meId);
        if (self) Object.assign(self, state.me);
      }
      if (!data.light) {
        state.users = map(data.users);
        if (data.me) {
          const meId = String(data.me.id);
          const self = state.users.find((u) => String(u.id) === meId);
          if (self) Object.assign(self, state.me);
          else state.users.push(state.me);
        }
        state.items = map(data.items);
        state.announces = map(data.announces);
        if (data.itemTotal != null) state.itemTotal = Number(data.itemTotal) || 0;
        state.catCounts = data.catCounts && typeof data.catCounts === 'object' ? data.catCounts : null;
      }
      ['favorites', 'history', 'orders', 'conversations', 'messages'].forEach((k) => {
        if (Array.isArray(data[k])) state[k] = map(data[k]);
      });
      /* 留言按商品懒加载：bootstrap 不再下发，轻量刷新也不会把它冲掉 */
      if (Array.isArray(data.comments) && data.comments.length) state.comments = map(data.comments);
      if (!data.light || data.me) {
        state.session.userId = data.me ? String(data.me.id) : null;
        state.session.expiresAt = data.me ? Date.now() + SESSION_HOURS * 3600000 : 0;
      }
    },
    /* 写操作成功后刷新：默认只拉私有数据（收藏/留言/订单/消息），
       响应从 ~58KB 降到几 KB；涉及商品变更时传 full=true 拉全量。 */
    async reload(full) {
      try {
        const data = full ? await Api.bootstrap() : await Api.bootstrapLight();
        this.applyBootstrap(data);
      } catch (e) {
        console.warn('刷新数据失败：', e.message);
      }
    },

    /* ---------------- 用户与会话 ---------------- */
    get currentUser() {
      const s = state.session;
      if (!s.userId) return null;
      if (s.expiresAt && Date.now() > s.expiresAt) {
        s.userId = null;
        s.expiresAt = 0;
        return null;
      }
      return state.users.find((u) => u.id === s.userId) || null;
    },
    get isAdmin() {
      const u = this.currentUser;
      return !!(u && u.power >= 90);
    },
    get sessionHoursLeft() {
      const s = state.session;
      if (!s.userId || !s.expiresAt) return 0;
      return Math.max(0, Math.round((s.expiresAt - Date.now()) / 3600000));
    },
    userById(id) {
      return state.users.find((u) => String(u.id) === String(id)) ||
        { nickname: '已注销用户', college: '', qq: '', campus: '', power: 10, status: 'active' };
    },
    findUserList(q) {
      const k = (q || '').trim().toLowerCase();
      if (!k) return state.users.slice();
      return state.users.filter((u) =>
        u.nickname.toLowerCase().includes(k) || u.phone.includes(k) || (u.college || '').toLowerCase().includes(k)
      );
    },
    /* 需求：手机号登录，Session 保持 24 小时（服务端 Cookie + 本地缓存同步） */
    async login(phone, password) {
      try {
        const r = await Api.login(String(phone || '').trim(), String(password || ''));
        if (!r.ok) return r;
        /* 身份变化要整包重拉：bootstrap 只给首屏 60 件，自己的商品要靠登录态补进来 */
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async register(payload) {
      try {
        const r = await Api.register(payload);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async logout() {
      try { await Api.logout(); } catch (e) { /* 网络异常也清理本地会话 */ }
      state.session.userId = null;
      state.session.expiresAt = 0;
      await this.reload(true);
      return { ok: true };
    },
    async updateProfile(patch) {
      if (!this.currentUser) return { ok: false, msg: '请先登录' };
      try {
        const r = await Api.updateProfile(patch);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async changePassword(oldPwd, newPwd) {
      if (!this.currentUser) return { ok: false, msg: '请先登录' };
      try {
        const r = await Api.changePassword(oldPwd, newPwd);
        if (!r.ok) return r;
        // 后端改密会作废该用户全部会话（含当前这条），本地同步清掉，避免页面假登录。
        state.session.userId = null;
        state.session.expiresAt = 0;
        try { await this.reload(true); } catch (e) { /* 刷新失败也保持登出态 */ }
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },

    /* ---------------- 商品 ---------------- */
    cat(key) {
      return CATEGORIES.find((c) => c.key === key) || CATEGORIES[CATEGORIES.length - 1];
    },
    itemById(id) {
      return state.items.find((i) => i.id === id) || null;
    },
    /* 首页可见 = 审核通过 + 已上架 + 未售出（已预订仍展示，但标注不可直接下单） */
    get publicItems() {
      return state.items.filter((i) => i.status === 'on' && i.shelf !== 'off' && i.tradeStatus !== 'sold');
    },
    /* 需求：首页按分类展示，每类最新 6 件，按上架时间倒序 */
    categoryBlocks(limit) {
      /* 后端已给分区（/api/items/blocks）：直接返回，每类 6 件 + 该类在售总数 */
      if (state.blocks && state.blocks.length) return state.blocks;
      const n = limit || 6;
      return CATEGORIES.map((c) => ({
        cat: c,
        items: this.publicItems
          .filter((i) => i.category === c.key)
          .sort((a, b) => b.createdAt - a.createdAt)
          .slice(0, n),
        total: this.publicItems.filter((i) => i.category === c.key).length
      }));
    },
    /* 需求：按商品名称/描述模糊搜索 + 分类 + 成色 + 价格区间筛选 */
    queryItems(opts) {
      const o = opts || {};
      let list;
      if (o.scope === 'mine') {
        const me = this.currentUser;
        list = state.items.filter((i) => me && i.sellerId === me.id);
      } else if (o.scope === 'admin') {
        list = state.items.slice();
      } else {
        list = this.publicItems.slice();
      }
      if (o.status) list = list.filter((i) => i.status === o.status);
      if (o.shelf) list = list.filter((i) => (i.shelf || 'on') === o.shelf);
      if (o.tradeStatus) list = list.filter((i) => (i.tradeStatus || 'available') === o.tradeStatus);
      if (o.category) list = list.filter((i) => i.category === o.category);
      if (o.condition) list = list.filter((i) => i.condition === o.condition);
      if (o.sellerId) list = list.filter((i) => i.sellerId === o.sellerId);
      if (o.keyword) {
        const k = o.keyword.trim().toLowerCase();
        if (k) list = list.filter((i) => (i.title + ' ' + i.desc).toLowerCase().includes(k));
      }
      if (o.min !== '' && o.min != null) list = list.filter((i) => i.price >= Number(o.min));
      if (o.max !== '' && o.max != null) list = list.filter((i) => i.price <= Number(o.max));
      const sort = o.sort || 'latest';
      if (sort === 'latest') list.sort((a, b) => b.createdAt - a.createdAt);
      if (sort === 'priceAsc') list.sort((a, b) => a.price - b.price);
      if (sort === 'priceDesc') list.sort((a, b) => b.price - a.price);
      if (sort === 'hot') list.sort((a, b) => b.views - a.views);
      return list;
    },
    /* ---------------- 单品补拉（分页后必备） ---------------- */
    /* bootstrap 只下发首屏 60 件：从搜索结果第 3 页点进详情、后台点「编辑」，
       商品都不在内存里。这里按 id 补拉一次并塞回 state，视图照旧读 itemById。 */
    async ensureItem(id) {
      const key = String(id);
      const hit = this.itemById(key);
      if (hit) return hit;
      try {
        const raw = await Api.item(key);
        const it = this._normItem(raw);
        if (it && it.id) state.items.unshift(it);
        return it;
      } catch (e) {
        return null;
      }
    },

    /* 收藏 / 浏览历史里引用的商品常常不在首屏 60 件里。
       后端这两个列表接口已经带商品快照，直接把快照塞回 state 即可；
       不能按 id 逐条补拉：已下架商品每次都回 404，整屏列表要刷十几条报错。 */
    async hydrateFavoritesAndHistory() {
      const jobs = [Api.favorites, Api.history];
      for (const call of jobs) {
        try {
          const list = await call();
          (list || []).forEach((row) => {
            const it = row && row.item;
            /* 接口回来的是数字 id，state.items 里全是字符串，查重前必须统一成字符串 */
            if (it && it.id && !this.itemById(String(it.id))) state.items.push(this._normItem(it));
          });
        } catch (e) {
          /* 未登录或接口不可用：沿用 bootstrap 下发的那份收藏与历史 */
        }
      }
    },

    /* ---------------- 后端分页（商品 / 订单） ---------------- */
    /* 首页 7 个分类分区：每类最新 6 件 + 该类在售总数，一次请求拿齐 */
    async loadBlocks(limit) {
      try {
        const list = await Api.itemBlocks(limit || 6);
        state.blocks = (list || []).map((b) => ({
          cat: b.cat,
          total: Number(b.total || 0),
          items: (b.items || []).map((it) => this._normItem(it))
        }));
        return state.blocks;
      } catch (e) {
        console.warn('分类分区加载失败，回退本地：', e.message);
        return [];
      }
    },
    /* 单条商品归一化：id 转字符串、图片补后端前缀，与 bootstrap 保持一致 */
    _normItem(row) {
      if (!row) return row;
      const out = Object.assign({}, row);
      ['id', 'sellerId'].forEach((k) => {
        if (out[k] !== null && out[k] !== undefined) out[k] = String(out[k]);
      });
      if (Array.isArray(out.images)) {
        out.images = out.images.map((im) => {
          if (!im || typeof im.src !== 'string' || !im.src.startsWith('/static/uploads/')) return im;
          return Object.assign({}, im, { src: Api.base + im.src });
        });
      }
      return out;
    },
    /* 商品列表分页：把筛选条件原样交给后端，返回 {rows,total,pages,page} */
    async fetchItems(params) {
      const r = await Api.itemsPage(params || {});
      return {
        rows: (r.rows || []).map((it) => this._normItem(it)),
        total: Number(r.total || 0),
        pages: Number(r.pages || 1),
        page: Number(r.page || 1)
      };
    },
    /* 订单列表分页：scope=bought|sold|admin，返回 {rows,total,pages,page,counts} */
    async fetchOrders(params) {
      const r = await Api.ordersPage(params || {});
      return {
        rows: (r.rows || []).map((o) => Object.assign({}, o, {
          item: o.item ? this._normItem(o.item) : null
        })),
        total: Number(r.total || 0),
        pages: Number(r.pages || 1),
        page: Number(r.page || 1),
        counts: r.counts || null
      };
    },
    pageOf(list, page, size) {
      const s = size || PAGE_SIZE;
      const total = list.length;
      const pages = Math.max(1, Math.ceil(total / s));
      const p = Math.min(Math.max(1, page || 1), pages);
      return { rows: list.slice((p - 1) * s, p * s), total, pages, page: p };
    },
    /* 发布：新商品进入待审核 */
    async publish(payload) {
      if (!this.currentUser) return { ok: false, msg: '请先登录' };
      try {
        const r = await Api.publish(payload);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async updateItem(id, payload) {
      if (!this.itemById(id)) return { ok: false, msg: '商品不存在' };
      try {
        const r = await Api.updateItem(id, payload);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    /* 删除商品：后端级联处理评论/收藏/进行中订单 */
    async removeItem(id) {
      try {
        const r = await Api.removeItem(id);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    /* 需求：卖家可以下架 / 重新上架自己的商品；有进行中订单时不允许下架 */
    async setShelf(id, shelf) {
      if (!this.itemById(id)) return { ok: false, msg: '商品不存在' };
      try {
        const r = await Api.setShelf(id, shelf);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async auditItem(id, pass, note) {
      if (!this.itemById(id)) return { ok: false, msg: '商品不存在' };
      try {
        const r = await Api.auditItem(id, pass, note);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async viewItem(id) {
      /* 加不加以后端为准：接口返回 counted=true 才 +1。
         本地先加会出现「详情页 61、刷新回 60」——后端对已下架商品直接 404、
         对同一用户 30 分钟内的重复访问不计，本地无从判断。 */
      const it = this.itemById(id);
      try {
        const r = await Api.viewItem(id);
        if (it && r && r.counted) it.views += 1;
      } catch (e) { /* 已下架/不存在：后端 404，不涨浏览数也不进历史 */ }
    },
    recommend(item, n) {
      if (!item) return [];
      const same = this.publicItems.filter((i) => i.category === item.category && i.id !== item.id);
      const other = this.publicItems.filter((i) => i.category !== item.category && i.id !== item.id);
      return same.concat(other).slice(0, n || 4);
    },

    /* ---------------- 收藏 ---------------- */
    isFavorite(itemId) {
      const me = this.currentUser;
      if (!me) return false;
      return state.favorites.some((f) => f.userId === me.id && f.itemId === itemId);
    },
    favoriteCount(itemId) {
      return state.favorites.filter((f) => f.itemId === itemId).length;
    },
    async toggleFavorite(itemId) {
      if (!this.currentUser) return { ok: false, msg: '登录后才能收藏' };
      try {
        const r = await Api.toggleFavorite(itemId);
        if (!r.ok) return r;
        /* 收藏成功后立刻改内存里的 favCount，再拉一次私有数据：
           轻量刷新不会重拉 items，不乐观更新的话卡片数字要等刷新页面才动。 */
        const it = this.itemById(itemId) || (await this.ensureItem(itemId));
        if (it) {
          const base = typeof it.favCount === 'number' ? it.favCount : this.favoriteCount(itemId);
          it.favCount = Math.max(0, base + (r.favored ? 1 : -1));
          it.favored = !!r.favored;
        }
        await this.reload();
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    myFavorites() {
      const me = this.currentUser;
      if (!me) return [];
      return state.favorites
        .filter((f) => f.userId === me.id)
        .map((f) => ({ ...f, item: this.itemById(f.itemId) }))
        .sort((a, b) => b.createdAt - a.createdAt);
    },

    /* ---------------- 浏览历史（拓展功能） ---------------- */
    async recordView(itemId) {
      if (!this.currentUser) return;
      try { await Api.recordView(itemId); } catch (e) { /* 历史同步失败不影响浏览 */ }
    },
    myHistory() {
      const me = this.currentUser;
      if (!me) return [];
      return state.history
        .filter((h) => h.userId === me.id)
        .map((h) => ({ ...h, item: this.itemById(h.itemId) }))
        /* 商品被删/下架后只剩一条空壳，列表里会刷出一整屏「商品已删除」，直接不显示 */
        .filter((h) => h.item)
        .sort((a, b) => b.viewedAt - a.viewedAt);
    },
    async clearHistory() {
      if (!this.currentUser) return { ok: false };
      try {
        await Api.clearHistory();
        await this.reload();
        return { ok: true };
      } catch (e) { return { ok: false, msg: e.message }; }
    },

    /* ---------------- 订单 / 交易 ---------------- */
    activeOrderOf(itemId) {
      return state.orders.find((o) =>
        o.itemId === itemId && (o.status === 'created' || o.status === 'paid')) || null;
    },
    orderNo() {
      const d = new Date();
      const p = (x) => String(x).padStart(2, '0');
      const day = '' + d.getFullYear() + p(d.getMonth() + 1) + p(d.getDate());
      const seq = String(state.orders.length + 1).padStart(3, '0');
      return 'CM' + day + seq;
    },
    /* 需求：发起购买并生成订单；生成订单后商品进入「已预订」，避免被重复下单 */
    async createOrder(itemId, remark) {
      if (!this.currentUser) return { ok: false, msg: '请先登录' };
      try {
        const r = await Api.createOrder(itemId, remark);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    /* 需求：模拟支付——不接真实支付渠道，只推进订单状态 */
    async payOrder(id) {
      try {
        const r = await Api.payOrder(id);
        if (!r.ok) return r;
        await this.reload();
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    /* 需求：取消订单；取消后商品回到在售，交易结束 */
    async cancelOrder(id, reason, by) {
      if (!this.currentUser) return { ok: false, msg: '请先登录' };
      try {
        // 把调用方给的 by 一起传下去：卖家/买家在同一单里都能点取消，
        // 后端只能靠身份推断，管理员代操作时会记错成 buyer
        const r = await Api.cancelOrder(id, reason, by);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    /* 需求：确认成交——买家确认后订单完成，商品状态同步为已售出 */
    async confirmOrder(id) {
      try {
        const r = await Api.confirmOrder(id);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    /* scope: bought 我买到的 / sold 我卖出的 */
    ordersOf(scope, status) {
      const me = this.currentUser;
      if (!me) return [];
      const list = state.orders
        .filter((o) => (scope === 'sold' ? o.sellerId === me.id : o.buyerId === me.id))
        .map((o) => ({
          ...o,
          item: this.itemById(o.itemId),
          buyer: this.userById(o.buyerId),
          seller: this.userById(o.sellerId)
        }))
        .sort((a, b) => b.createdAt - a.createdAt);
      return status ? list.filter((o) => o.status === status) : list;
    },
    get orderStats() {
      const me = this.currentUser;
      if (!me) return { bought: 0, sold: 0, todo: 0 };
      const bought = state.orders.filter((o) => o.buyerId === me.id);
      const sold = state.orders.filter((o) => o.sellerId === me.id);
      return {
        bought: bought.length,
        sold: sold.length,
        todo: bought.filter((o) => o.status === 'created' || o.status === 'paid').length +
          sold.filter((o) => o.status === 'paid').length
      };
    },

    /* ---------------- 评论（支持 @ 用户） ---------------- */
    /* 留言按商品懒加载，不随 bootstrap 全量下发（1.4 万条约 3MB） */
    /* 接口给的 id/userId/itemId/parentId 是数字，state 里统一归一化成字符串，
       所有进 state.comments 的留言都必须过这个函数，否则 === 比较会永远不相等 */
    _normComment(c) {
      return Object.assign({}, c, {
        id: String(c.id),
        itemId: c.itemId === null || c.itemId === undefined ? c.itemId : String(c.itemId),
        userId: c.userId === null || c.userId === undefined ? c.userId : String(c.userId),
        parentId: c.parentId === null || c.parentId === undefined ? c.parentId : String(c.parentId)
      });
    },
    async loadComments(itemId) {
      if (itemId === undefined || itemId === null) return [];
      try {
        const r = await Api.comments(itemId);
        const list = ((r && r.rows) || []).map((c) => this._normComment(c));
        const kept = state.comments.filter((c) => String(c.itemId) !== String(itemId));
        state.comments = kept.concat(list);
        return list;
      } catch (e) {
        console.warn('留言加载失败：', e.message);
        return [];
      }
    },
    async loadMyComments() {
      if (!this.currentUser) return [];
      try {
        const rows = ((await Api.meComments()) || []).map((c) => this._normComment(c));
        const ids = new Set(rows.map((x) => x.id));
        state.comments = state.comments.filter((c) => !ids.has(String(c.id))).concat(rows);
        return rows;
      } catch (e) { return []; }
    },
    commentsOf(itemId) {
      return state.comments
        .filter((c) => String(c.itemId) === String(itemId))
        .sort((a, b) => b.createdAt - a.createdAt);
    },
    /* 需求：留言支持发布者回复，一级留言 + 两级回复 */
    repliesOf(itemId, parentId) {
      return state.comments
        .filter((c) => String(c.itemId) === String(itemId) && c.parentId === parentId)
        .sort((a, b) => a.createdAt - b.createdAt);
    },
    topComments(itemId) {
      return state.comments
        .filter((c) => String(c.itemId) === String(itemId) && !c.parentId)
        .sort((a, b) => b.createdAt - a.createdAt);
    },
    commentCount(itemId) {
      const it = this.itemById(itemId);
      if (it && typeof it.commentCount === 'number') return it.commentCount;
      return state.comments.filter((c) => String(c.itemId) === String(itemId)).length;
    },
    async addComment(itemId, content, mentions, parentId) {
      if (!this.currentUser) return { ok: false, msg: '登录后才能留言' };
      try {
        const r = await Api.addComment(itemId, content, mentions, parentId);
        if (!r.ok) return r;
        await this.loadComments(itemId);
        const it = this.itemById(itemId);
        if (it) it.commentCount = (typeof it.commentCount === 'number' ? it.commentCount : 0) + 1;
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async updateComment(id, content) {
      try {
        const before = state.comments.find((c) => c.id === id);
        const itemId = before ? before.itemId : null;
        const r = await Api.updateComment(id, content);
        if (!r.ok) return r;
        if (itemId !== null) await this.loadComments(itemId);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async removeComment(id) {
      try {
        const before = state.comments.find((c) => c.id === id);
        const itemId = before ? before.itemId : null;
        const r = await Api.removeComment(id);
        if (!r.ok) return r;
        if (itemId !== null) await this.loadComments(itemId);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    myComments() {
      const me = this.currentUser;
      if (!me) return [];
      return state.comments
        .filter((c) => String(c.userId) === String(me.id))
        .map((c) => ({ ...c, item: this.itemById(c.itemId) }))
        .sort((a, b) => b.createdAt - a.createdAt);
    },
    /* 评论里可以 @ 的对象：本站其他用户 */
    mentionCandidates(itemId) {
      const me = this.currentUser;
      const it = this.itemById(itemId);
      const ids = new Set();
      if (it) ids.add(it.sellerId);
      this.commentsOf(itemId).forEach((c) => ids.add(c.userId));
      if (me) ids.delete(me.id);
      return [...ids]
        .map((id) => this.userById(id))
        .filter((u) => u && u.id)
        .slice(0, 8);
    },

    /* ---------------- 公告 ---------------- */
    get announces() {
      return state.announces.slice().sort((a, b) => b.createdAt - a.createdAt);
    },
    get latestAnnounce() {
      return this.announces[0] || null;
    },
    announceById(id) {
      return state.announces.find((a) => a.id === id) || null;
    },
    async saveAnnounce(payload) {
      if (!this.isAdmin) return { ok: false, msg: '没有权限' };
      try {
        const r = await Api.saveAnnounce(payload);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async removeAnnounce(id) {
      if (!this.isAdmin) return { ok: false, msg: '没有权限' };
      try {
        await Api.removeAnnounce(id);
        await this.reload(true);
        return { ok: true };
      } catch (e) { return { ok: false, msg: e.message }; }
    },

    /* ---------------- 后台用户管理 ---------------- */
    async setUserStatus(id, status) {
      try {
        const r = await Api.setUserStatus(id, status);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async removeUser(id) {
      try {
        const r = await Api.removeUser(id);
        if (!r.ok) return r;
        await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async adminUsers(q, page, size, status, role) {
      try { return await Api.adminUsers(q, page, size, status, role); }
      catch (e) { return { ok: false, msg: e.message, rows: [], total: 0 }; }
    },
    async adminUserDetail(id) {
      try { return await Api.adminUserDetail(id); }
      catch (e) { return { ok: false, msg: e.message }; }
    },
    async resetUserPassword(id) {
      try { return await Api.resetUserPassword(id); }
      catch (e) { return { ok: false, msg: e.message }; }
    },
    async setUserPower(id, power) {
      try {
        const r = await Api.setUserPower(id, power);
        if (r.ok) await this.reload(true);
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },

    /* ---------------- 统计 ---------------- */
    get stats() {
      /* 平台口径一律读 /api/stats（启动时已拉一次）：bootstrap 只下发首屏 60 件，
         若还从 state.items 里数，后台卡片会显示「在售 48」这种明显错的数。 */
      const live = siteStats.value;
      if (live) {
        return {
          onSale: live.onSale, reserved: live.reserved, sold: live.sold,
          pending: live.pending, users: live.users, comments: live.comments,
          announces: live.announces, orders: live.orders, done: live.done,
          buyers: live.buyers
        };
      }
      return {
        onSale: this.publicItems.filter((i) => i.tradeStatus === 'available').length,
        reserved: state.items.filter((i) => i.status === 'on' && i.tradeStatus === 'reserved').length,
        sold: state.items.filter((i) => i.tradeStatus === 'sold').length,
        pending: state.items.filter((i) => i.status === 'pending').length,
        users: state.users.filter((u) => u.power < 90).length,
        comments: (siteStats.value && siteStats.value.comments) || state.comments.length,
        announces: state.announces.length,
        orders: state.orders.length,
        done: state.orders.filter((o) => o.status === 'done').length,
        buyers: new Set(state.orders.filter((o) => o.status === 'done').map((o) => o.buyerId)).size
      };
    },
    /* 「全部」的数字必须等于各分类之和，否则 5395 和 7 个分类加起来 5403 对不上 */
    get goodsVisibleCount() {
      return Object.values(this.categoryCounts || {}).reduce((a, b) => a + (Number(b) || 0), 0);
    },
    /* 需求：删除商品同步减少分类计数 */
    get categoryCounts() {
      const out = {};
      CATEGORIES.forEach((c) => { out[c.key] = 0; });
      if (state.catCounts) {
        CATEGORIES.forEach((c) => { out[c.key] = Number(state.catCounts[c.key] || 0); });
        return out;
      }
      this.publicItems.forEach((i) => { out[i.category] = (out[i.category] || 0) + 1; });
      return out;
    },

    /* ---------------- 即时聊天 ---------------- */
    /* 会话按「买家 + 卖家 + 商品」唯一；买家点「联系卖家」时自动创建 */
    conversationOf(itemId, buyerId, sellerId) {
      return state.conversations.find((c) =>
        c.itemId === itemId && c.buyerId === buyerId && c.sellerId === sellerId) || null;
    },
    async openConversation(itemId) {
      try {
        const r = await Api.openConversation(itemId);
        if (!r.ok) return r;
        await this.reload();
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    /* 当前用户参与的所有会话，按最后消息时间倒序 */
    myConversations() {
      const me = this.currentUser;
      if (!me) return [];
      return state.conversations
        .filter((c) => c.buyerId === me.id || c.sellerId === me.id)
        .slice()
        .sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0));
    },
    messagesOf(conversationId) {
      return state.messages
        .filter((m) => m.conversationId === conversationId)
        .slice()
        .sort((a, b) => a.createdAt - b.createdAt);
    },
    unreadCount(conversationId) {
      const me = this.currentUser;
      if (!me) return 0;
      return state.messages.filter((m) =>
        m.conversationId === conversationId && m.senderId !== me.id && !m.read).length;
    },
    get totalUnread() {
      const me = this.currentUser;
      if (!me) return 0;
      const mine = state.conversations
        .filter((c) => c.buyerId === me.id || c.sellerId === me.id)
        .map((c) => c.id);
      return state.messages.filter((m) => mine.indexOf(m.conversationId) >= 0 &&
        m.senderId !== me.id && !m.read).length;
    },
    async sendMessage(conversationId, content) {
      if (!this.currentUser) return { ok: false, msg: '请先登录' };
      try {
        const r = await Api.sendMessage(conversationId, content);
        if (!r.ok) return r;
        await this.reload();
        return r;
      } catch (e) { return { ok: false, msg: e.message }; }
    },
    async markConversationRead(conversationId) {
      if (!this.currentUser) return;
      try {
        await Api.markRead(conversationId);
        await this.reload();
      } catch (e) { /* 已读同步失败不影响浏览 */ }
    },

    /* ---------------- AI 商品描述生成（离线规则模板，无需 API Key） ---------------- */
    /* 参考校易通的「AI 商品描述生成」，按分类/成色/价格拼出结构完整的描述，
       用户可在文本框继续修改；后端 /api/ai/description 提供同样的规则逻辑。 */
    generateDescription(form) {
      const f = form || {};
      const title = String(f.title || '').trim() || '这件闲置';
      const catKey = f.category || 'digital';
      const cat = CATEGORIES.find((c) => c.key === catKey);
      const catLabel = cat ? cat.label.replace('闲置', '') : '闲置好物';
      const condition = f.condition || '九成新';
      const campus = f.campus || '东校区';
      const price = Number(f.price) || 0;
      const originPrice = Number(f.originPrice) || 0;
      const discount = originPrice > 0 && price > 0 ? Math.round(price / originPrice * 100) / 10 : 0;
      const scenes = {
        digital: '自用闲置，功能完好，配件齐全，支持当面验机测试。',
        commute: '日常通勤使用，车况/功能正常，已做基础保养，可现场试骑试用。',
        appliance: '宿舍可用，功能正常，包装或配件尽量齐全，支持当面通电测试。',
        book: '教材/资料完整，笔记仅作重点标注，不影响正常阅读使用。',
        beauty: '仅少量使用，干净整洁，支持当面查看实物。',
        sport: '器材完好无损坏，适合日常锻炼与社团活动，可现场试用。',
        ticket: '票券真实有效，因时间冲突转让，可按约定方式交付。'
      };
      const care = condition === '全新' || condition === '几乎全新'
        ? '几乎未使用，成色很新。'
        : condition === '九成新' ? '使用痕迹轻微，成色保持得不错。'
          : condition === '八成新' ? '有正常使用痕迹，功能不受影响。'
            : '使用时间较长，成色一般但功能正常，价格已相应优惠。';
      const parts = [
        `${title}，` + (discount ? `原价 ${originPrice} 元，现 ${price} 元（约 ${discount} 折），` : `售价 ${price} 元，`) + `属于${catLabel}类。`,
        care + (scenes[catKey] || scenes.digital),
        `交易地点在${campus}，支持校内当面交付，可先验货再付款。`,
        '因毕业/换新/买重复闲置转出，诚心要的同学欢迎留言或私聊，非诚勿扰。'
      ];
      return parts.join('\n');
    },

    /* ---------------- 统计大屏数据 ---------------- */
    get dashboard() {
      // 优先用数仓 ADS 回流结果（链路：业务库→数仓→回流→大屏）；未加载时回退本地计算
      if (adsDashboard.value) return adsDashboard.value;
      const paidish = state.orders.filter((o) => o.status === 'paid' || o.status === 'done');
      const income = paidish.reduce((s, o) => s + (Number(o.price) || 0), 0);
      const byCategory = CATEGORIES.map((c) => ({
        key: c.key, label: c.label, color: c.g2,
        count: state.items.filter((i) => i.category === c.key).length,
        sold: state.items.filter((i) => i.category === c.key && i.tradeStatus === 'sold').length
      }));
      const byCampus = CAMPUSES.map((name) => ({
        label: name,
        count: state.items.filter((i) => i.campus === name).length
      }));
      /* 近 7 天成交趋势：以最后一笔订单活动日为锚点（演示数据是历史日期，
         按今天倒推会是一排 0）。取 createdAt / finishedAt 中最晚的一天，
         没有订单才退回今天，且不出现未来日期。 */
      const times = [];
      state.orders.forEach((o) => {
        if (o.createdAt) times.push(o.createdAt);
        if (o.finishedAt) times.push(o.finishedAt);
      });
      const anchor = times.length ? Math.max(...times) : Date.now();
      const anchorDay = new Date(Math.min(Number(anchor), Date.now()));
      const days = [];
      for (let i = 6; i >= 0; i--) {
        const d = new Date(anchorDay.getFullYear(), anchorDay.getMonth(), anchorDay.getDate() - i);
        const key = `${d.getMonth() + 1}/${d.getDate()}`;
        const start = new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
        const end = start + 86400000;
        days.push({
          label: key,
          orders: state.orders.filter((o) => o.createdAt >= start && o.createdAt < end).length,
          done: state.orders.filter((o) => (o.finishedAt || 0) >= start && (o.finishedAt || 0) < end).length
        });
      }
      /* 卖家排行：先一次遍历聚合，避免 用户数 × 订单数 的嵌套扫描
         （2000 用户 × 8700 订单会跑到千万级循环，后台切页要卡好几秒） */
      const sellerAgg = new Map();
      state.orders.forEach((o) => {
        if (o.status !== 'done') return;
        const k = String(o.sellerId);
        const cur = sellerAgg.get(k) || { sold: 0, income: 0 };
        cur.sold += 1;
        cur.income += Number(o.price) || 0;
        sellerAgg.set(k, cur);
      });
      const sellerRank = state.users
        .filter((u) => u.power < 90)
        .map((u) => ({ user: u, ...(sellerAgg.get(String(u.id)) || { sold: 0, income: 0 }) }))
        .filter((x) => x.sold > 0)
        .sort((a, b) => b.sold - a.sold || b.income - a.income);
      /* 复购率：ADS 快照没拉到时的本地口径——近 30 日下单买家里下单 >= 2 单的占比，
         与 ads_user_repurchase 同口径（窗口 30 日、每人按订单数判复购） */
      const cutoff = Date.now() - 30 * 86400000;
      const perBuyer = new Map();
      state.orders.forEach((o) => {
        if (!o.createdAt || o.createdAt < cutoff) return;
        const k = String(o.buyerId);
        perBuyer.set(k, (perBuyer.get(k) || 0) + 1);
      });
      const buyers30 = perBuyer.size;
      const repeat30 = [...perBuyer.values()].filter((c) => c >= 2).length;
      const repurchase = {
        window_days: 30,
        buyers: buyers30,
        repeat_buyers: repeat30,
        rate: buyers30 ? repeat30 / buyers30 : 0,
        stat_date: null,
        monthly: []
      };
      const doneCnt = state.orders.filter((o) => o.status === 'done').length;
      return {
        income,
        avgPrice: doneCnt ? income / doneCnt : 0,
        totalOrders: state.orders.length,
        doneOrders: doneCnt,
        userCount: state.users.length,
        goodsCount: state.items.length,
        // 后端 item 序列化出的审核字段叫 status（不是 auditStatus）
        onSale: state.items.filter((i) => i.status === 'on' && i.shelf !== 'off' &&
          i.tradeStatus === 'available').length,
        generatedAt: null,
        dataRange: null,
        byCategory, byCampus, days, sellerRank, repurchase
      };
    }
  });

  window.Store = Store;
  window.APP_CATEGORIES = CATEGORIES;
})();
