# -*- coding: utf-8 -*-
"""
schema.py -- 产品库数据规范与库表定义

═══════════════════════════════════════════════════════════════════════
第 1 条：产品编码是唯一标识
═══════════════════════════════════════════════════════════════════════
产品清单由用户导入。**编码归一化后全局唯一**（跨批次、跨导入）。

为什么用「归一化编码」而不是原始编码做主键：
  实测同一批货在清单里存成文本 `1000000119`、在报关单里存成数字
  1000000119.0 —— 原始字面值不同，但**是同一件货**。归一化后一致。
  归一化规则与 APP 侧 `code_matcher.dart` 逐条对齐（见 libcore 说明）。

═══════════════════════════════════════════════════════════════════════
字段规范（写在代码里，而不是写在文档里 —— 文档会过时）
═══════════════════════════════════════════════════════════════════════
必填：
  code        产品编码。非空、长度 ≥4、必须含数字。

建议填（影响关联质量 —— 语义匹配要用）：
  name        品名。多模态描述与它做语义匹配，空了就少一路信号。
  spec        规格。同上。

选填：
  unit / brand / material / category / remark

系统字段（不由用户填）：
  photo_count / auto_count / manual_count / status / created_at / updated_at

═══════════════════════════════════════════════════════════════════════
照片分类字典（治理管道第①步的输出）
═══════════════════════════════════════════════════════════════════════
  packing_list  装箱单/唛头打印页 —— **高价值**：一张常含十几个编码
  label         物料标识卡 —— 可能有手写编码，OCR 常读不出，多模态能救
  product       产品外观特写 —— 无码，靠外观描述做语义匹配
  packaging     包装/木箱/托盘 —— 无码，弱信号
  scene         场景（车辆/集装箱外观/人物/空场）—— 无产品信息，跳过
  unknown       未分类（治理失败或降级模式下）—— 按有码处理
"""

# ── 产品字段规范 ────────────────────────────────────────────────────

PRODUCT_FIELDS = [
    # (字段名, 中文名, 是否必填, 说明)
    ('code', '产品编码', True, '唯一标识。非空、长度≥4、必须含数字'),
    ('name', '品名', False, '建议填 —— 语义匹配要用，空了少一路关联信号'),
    ('spec', '规格', False, '建议填 —— 同上'),
    ('unit', '单位', False, ''),
    ('brand', '品牌', False, ''),
    ('material', '材质', False, ''),
    ('category', '类别', False, ''),
    ('remark', '备注', False, ''),
]

REQUIRED_FIELDS = [f for f, _, req, _ in PRODUCT_FIELDS if req]

# ── 照片分类 ────────────────────────────────────────────────────────

PHOTO_KINDS = {
    'packing_list': '装箱单/唛头（参考文档，含多编码但不关联产品）',
    'label': '物料标识卡（可能有手写码）',
    'product': '产品外观（无码，语义匹配）',
    'packaging': '包装/木箱/托盘（无码，弱信号）',
    'scene': '场景（无产品信息，跳过）',
    'unknown': '未分类',
}

# 哪些分类值得跑 OCR（有码可能性高）。
# 注意：packing_list 跑 OCR 只是提取「参考文字」，不用于关联（见 NO_LINK_KINDS）。
OCR_WORTHY_KINDS = ('packing_list', 'label', 'unknown')

# 哪些分类直接跳过（不浪费算力）
SKIP_KINDS = ('scene',)

# 哪些分类永远不关联产品（第 1 条延伸：物料清单 / 车辆 / 车牌无需关联产品编码）
#   · packing_list 含很多编码，但它是「参考文档」——把整页关联到某个单一产品是错的
#   · scene（车辆 / 集装箱 / 车牌 / 空场）本身无产品信息
# 这两类只做内容提取（OCR 文字 / 大模型描述）用于展示，绝不写 links。
NO_LINK_KINDS = ('packing_list',)

# 照片用途分类（人工标注，用于筛选/统计，不影响治理）
PHOTO_USAGES = {
    '监装': '集装箱监装现场（装箱过程/封条/箱号/车辆）',
    '预检': '仓库货品预检（产品本体/标签/外包装）',
}

# ── 关联来源 ────────────────────────────────────────────────────────

LINK_SOURCES = {
    'auto_ocr': 'OCR 精确/纠偏命中编码',
    'auto_vision': '多模态读取编码',
    'auto_semantic': '多模态描述与品名语义匹配（弱信号，仅提示）',
    'manual': '人工关联',
}

# 自动关联的置信度门槛：≥ 此值才自动建关联，否则留给人工
AUTO_LINK_THRESHOLD = 0.70

# 「建议关联」候选的最低置信度（老板 10-02 要求）。
# 语义候选（SCORE_SEMANTIC=0.60）天生低于它 —— 它靠描述与品名的词面重合，
# 实测在真实库里给出的基本是噪声（products 的 spec/brand/unit 几乎全空，
# 匹配出来的是"看起来像"而非"就是它"）。所以：
#   · 语义候选整个不进建议列表（明确要求去掉）
#   · 编码类候选低于此分的也不进 —— 宁可让老板手输，也不给一堆错的让他挑
CAND_MIN_SCORE = 0.70

# 各来源的基础分（再乘 token/模型置信度）
SCORE_OCR_EXACT = 0.98
SCORE_OCR_PREFIX = 0.86
SCORE_OCR_EDIT1 = 0.88
SCORE_OCR_EDIT2 = 0.72
SCORE_VISION_CODE = 0.90
SCORE_SEMANTIC = 0.60   # 低于 AUTO_LINK_THRESHOLD → 只提示，不自动关联

# ── DDL ─────────────────────────────────────────────────────────────

SCHEMA = """
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

-- 产品主表（编码归一化后唯一）
CREATE TABLE IF NOT EXISTS products (
    code_norm       TEXT PRIMARY KEY,
    code            TEXT NOT NULL,
    name            TEXT,
    spec            TEXT,
    unit            TEXT,
    brand           TEXT,
    material        TEXT,
    category        TEXT,
    remark          TEXT,
    -- 统计（由 links 重算，不手工维护）
    photo_count     INTEGER DEFAULT 0,
    auto_count      INTEGER DEFAULT 0,
    manual_count    INTEGER DEFAULT 0,
    status          TEXT DEFAULT 'active',
    -- 审核状态：confirmed=人工确认进入标准库。
    -- 清单导入（权威初始数据）默认 confirmed；照片识别的新编码须经人工确认才 confirmed。
    review_state    TEXT DEFAULT 'confirmed',
    source_batch    TEXT,
    created_at      TEXT NOT NULL,
    updated_at      TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_products_name ON products(name);

-- 导入批次：清单导入 / 照片上传 共用
CREATE TABLE IF NOT EXISTS batches (
    id          TEXT PRIMARY KEY,
    kind        TEXT NOT NULL,          -- checklist / photos
    name        TEXT,
    container_no TEXT,                  -- 柜号（批次号），照片与清单共用同一柜号关联
    note        TEXT,
    item_count  INTEGER DEFAULT 0,
    created_at  TEXT NOT NULL
);

-- 采集图片库
CREATE TABLE IF NOT EXISTS photos (
    id            TEXT PRIMARY KEY,
    file          TEXT NOT NULL UNIQUE,
    path          TEXT NOT NULL,
    batch_id      TEXT,
    taken_at      TEXT,
    time_src      TEXT,
    bytes         INTEGER,
    md5           TEXT,
    width         INTEGER,
    height        INTEGER,
    is_dup        INTEGER DEFAULT 0,
    dup_of        TEXT,
    group_idx     INTEGER,
    -- 治理结果
    govern_state  TEXT DEFAULT 'pending',  -- pending/running/done/failed/skipped
    govern_error  TEXT,
    photo_kind    TEXT,
    kind_conf     REAL,
    vision_desc   TEXT,
    vision_codes  TEXT,                    -- JSON array
    vision_meta   TEXT,                    -- JSON object: 标签提取的结构化产品信息 {name,spec,brand,material,unit,category}
    vision_model  TEXT,
    govern_at     TEXT,
    created_at    TEXT NOT NULL,
    -- 人工标注时点了「跳过」的照片（不适用的场景照/重复的/认不出的）。
    -- 跳过是人工决策，必须持久：否则每次刷新它都会回到待认领队列里。
    manual_skip   INTEGER DEFAULT 0,
    skip_at       TEXT,
    skip_by       TEXT,
    -- 照片用途分类：监装 / 预检 / NULL（未分类）。
    -- 监装=集装箱监装现场拍的（装箱过程/封条/箱号），预检=仓库货品预检拍的（产品/标签）。
    -- 用于筛选和统计，不影响治理逻辑。
    photo_usage   TEXT,
    -- 箱号：标准采集格式 {柜号}/预检/{箱号}/照片.jpg 中自动提取的箱号
    carton_no     TEXT
);

CREATE INDEX IF NOT EXISTS idx_photos_state ON photos(govern_state);
CREATE INDEX IF NOT EXISTS idx_photos_kind ON photos(photo_kind);
CREATE INDEX IF NOT EXISTS idx_photos_batch ON photos(batch_id);

-- OCR token（原始识别结果，与关联结论分离）
CREATE TABLE IF NOT EXISTS ocr_tokens (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    photo_id   TEXT NOT NULL,
    raw_text   TEXT NOT NULL,
    confidence REAL,
    created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_tokens_photo ON ocr_tokens(photo_id);

-- 产品 ↔ 照片 关联
CREATE TABLE IF NOT EXISTS links (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    code_norm   TEXT NOT NULL,
    photo_id    TEXT NOT NULL,
    source      TEXT NOT NULL,        -- auto_ocr/auto_vision/auto_semantic/manual
    confidence  REAL,
    evidence    TEXT,
    created_at  TEXT NOT NULL,
    created_by  TEXT,
    UNIQUE(code_norm, photo_id)
);

CREATE INDEX IF NOT EXISTS idx_links_code ON links(code_norm);
CREATE INDEX IF NOT EXISTS idx_links_photo ON links(photo_id);
CREATE INDEX IF NOT EXISTS idx_links_source ON links(source);

-- 导入/治理的运行日志（便于回溯"这批是怎么算出来的"）
CREATE TABLE IF NOT EXISTS runs (
    id          TEXT PRIMARY KEY,
    kind        TEXT NOT NULL,        -- import_checklist / import_photos / govern / link
    started_at  TEXT NOT NULL,
    ended_at    TEXT,
    total       INTEGER DEFAULT 0,
    done        INTEGER DEFAULT 0,
    ok          INTEGER DEFAULT 0,
    failed      INTEGER DEFAULT 0,
    message     TEXT
);

-- 「发现新产品」中被人工忽略的候选编码（不再重复出现在发现列表里）
CREATE TABLE IF NOT EXISTS discover_ignore (
    code_norm   TEXT PRIMARY KEY,
    created_at  TEXT NOT NULL
);

-- 产品 ↔ 清单批次 多对多关联：同一个产品编码可能出现在多个柜号的清单里。
-- products.source_batch 只记录首次导入来源，详细的"在哪些柜号出现过"存在这里。
CREATE TABLE IF NOT EXISTS product_batch (
    code_norm   TEXT NOT NULL,
    batch_id    TEXT NOT NULL,
    created_at  TEXT NOT NULL,
    PRIMARY KEY (code_norm, batch_id)
);
CREATE INDEX IF NOT EXISTS idx_pb_batch ON product_batch(batch_id);
CREATE INDEX IF NOT EXISTS idx_pb_code ON product_batch(code_norm);

-- 标准图：照片经人工裁剪/编辑后形成的标准格式资产（场景 4 的"标准格式"载体）
-- 导出标准库时：该照片有标准图 → 用标准图；没有 → 回退原图。CSV 记录图源可追溯。
CREATE TABLE IF NOT EXISTS standard_images (
    id            TEXT PRIMARY KEY,
    code_norm     TEXT NOT NULL,
    src_photo_id  TEXT NOT NULL,
    kind          TEXT NOT NULL,      -- 类别（决定导出文件名的类别标识）
    file          TEXT NOT NULL,      -- 绝对路径（productlib/data/standard/）
    width         INTEGER,
    height        INTEGER,
    created_at    TEXT NOT NULL,
    created_by    TEXT
);

CREATE INDEX IF NOT EXISTS idx_std_code ON standard_images(code_norm);
CREATE INDEX IF NOT EXISTS idx_std_photo ON standard_images(src_photo_id);
"""
