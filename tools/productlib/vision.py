# -*- coding: utf-8 -*-
"""
vision.py -- 多模态大模型 provider（第 2 条的「或多模态大模型」）

═══════════════════════════════════════════════════════════════════════
为什么需要它：OCR 的能力边界是实测出来的，不是猜的
═══════════════════════════════════════════════════════════════════════
PP-OCRv6 桌面预演（doc/PP-OCRv6_真实数据基线报告.md，249 张真实照片）：
  · 86.0% 的照片识别出文字，但**只有 4.2% 命中清单编码**
  · 未命中的绝大多数是车辆铭牌（粤B·MM377）、集装箱号（PCIU9352234）、
    公司名（SINOBOOM）—— OCR 工作正常，就是**与产品无关**
  · 物料标识卡上的编码常是**手写**且涂改，PP-OCRv6 是印刷体模型，认不出

多模态模型能补三件 OCR 做不到的事：
  ① **分类**：先判断这张是什么，只对有价值的照片跑 OCR
     → 省算力，且避免把车牌号当编码去匹配
  ② **手写编码**：标识卡上手写的料号，模型能读；OCR 不能
  ③ **语义描述**：产品外观照没有编码，但模型能描述
     "银色金属折弯件，长方体，两端有孔" → 与清单品名做语义匹配，
     让**无码照片第一次获得关联信号**

═══════════════════════════════════════════════════════════════════════
可插拔 + 降级（这条是硬要求）
═══════════════════════════════════════════════════════════════════════
**没配 API key 时，本模块全部返回 None，管道照常跑完。**
降级后分类退化为启发式（见 pipeline.classify_fallback），
只是无码照片拿不到描述、手写码读不出来 —— 功能变弱，不是不能用。

这与项目一贯的降级哲学一致：PP-OCRv6 模型缺失时静默回退 ML Kit，
全流程照常。

═══════════════════════════════════════════════════════════════════════
配置
═══════════════════════════════════════════════════════════════════════
环境变量（也可在 Web 界面「设置」里填，存到 productlib/data/vision.json）：
  VISION_API_BASE   例如 https://api.deepseek.com/v1
  VISION_API_KEY
  VISION_MODEL      例如 deepseek-vl / gpt-4o / qwen-vl-max

接口走 **OpenAI 兼容的 chat/completions + image_url**，
所以 DeepSeek / 通义 / OpenAI / 本地 vLLM / Ollama(兼容层) 都能接。

⚠️ 未实测声明：本机没有可用的视觉模型 API key，本模块的**调用路径未经
真实 API 验证**。已验证的是：未配置时的降级行为、JSON 解析的容错、
图片编码与缩放。配了 key 之后请先用小批量试跑。
"""
import base64
import json
import os
import re

# 🔴 2026-10-06：这里原是「从 __file__ 上溯三级 + 'productlib/data/vision.json'」
#    的硬编码拼接。打包成 exe 后该路径不存在 → **读不到 api_key** →
#    vision.enabled() 恒为 False → 视觉识别整条链路静默降级，
#    表现就是「图片编码读不出来」（用户完全看不出是配置丢了）。
#    现在走 paths.data_dir()，与数据库/标准图同源。
from tools.productlib import paths  # noqa: E402

def config_path():
    """配置文件路径（**每次现算**）。

    ⚠️ 不能做成模块级常量：那是 import 期定死的，PL_HOME / --data 改数据目录
    之后它仍指向旧位置 → 读不到 Key（视觉整条链路静默降级，表现为
    「编码读不出来」）或写进错误的目录。
    """
    return os.path.join(paths.data_dir(), 'vision.json')

# 送进模型的图片长边上限。
# 依据：视觉模型通常把图缩到 512~1024 处理，传原图（3072×4096）不会更准，
# 只会更慢更贵。1024 足够看清标识卡上的字。
VISION_LONG_EDGE = 1024


def load_config():
    cfg = {
        'api_base': os.environ.get('VISION_API_BASE', ''),
        'api_key': os.environ.get('VISION_API_KEY', ''),
        'model': os.environ.get('VISION_MODEL', ''),
    }
    cp = config_path()
    if os.path.exists(cp):
        try:
            with open(cp, 'r', encoding='utf-8') as f:
                cfg.update(json.load(f))
        except Exception:
            pass
    return cfg


def save_config(api_base, api_key, model):
    cp = config_path()
    os.makedirs(os.path.dirname(cp), exist_ok=True)
    with open(cp, 'w', encoding='utf-8') as f:
        json.dump({'api_base': api_base, 'api_key': api_key, 'model': model},
                  f, ensure_ascii=False, indent=2)
    return True


def enabled():
    c = load_config()
    return bool(c.get('api_key') and c.get('model'))


class VisionUnavailable(Exception):
    pass


# ═══════════════════════════════════════════════════════════════════
# 底层调用
# ═══════════════════════════════════════════════════════════════════

def _encode_image(path):
    """读图 → 缩到长边 VISION_LONG_EDGE → JPEG base64。

    缩图用 Pillow；原图可能几十 MB，直接 base64 会撑爆请求体。
    """
    from PIL import Image
    with Image.open(path) as im:
        im = im.convert('RGB')
        w, h = im.size
        if max(w, h) > VISION_LONG_EDGE:
            r = VISION_LONG_EDGE / float(max(w, h))
            im = im.resize((max(1, int(w * r)), max(1, int(h * r))), Image.LANCZOS)
        import io
        buf = io.BytesIO()
        im.save(buf, format='JPEG', quality=82)
    return base64.b64encode(buf.getvalue()).decode('ascii')


def _call(prompt, image_path, max_tokens=400, timeout=60):
    cfg = load_config()
    if not cfg.get('api_key') or not cfg.get('model'):
        raise VisionUnavailable('未配置多模态模型')
    try:
        import httpx
    except ImportError:
        raise VisionUnavailable('缺少 httpx')

    base = (cfg.get('api_base') or 'https://api.openai.com/v1').rstrip('/')
    url = base + '/chat/completions'
    payload = {
        'model': cfg['model'],
        'messages': [{
            'role': 'user',
            'content': [
                {'type': 'image_url',
                 'image_url': {'url': 'data:image/jpeg;base64,' + _encode_image(image_path)}},
                {'type': 'text', 'text': prompt},
            ],
        }],
        'max_tokens': max_tokens,
        'temperature': 0,
        # Qwen3 系列（SiliconFlow）：思考模式默认开，实测同一张图 32s → 2.5s。
        # 输出只是一段 JSON，思考纯属烧时间。OpenAI 等不认这个参数的 provider
        # 会 400 → 下面按报错去掉重试，保持 provider 可插拔。
        'enable_thinking': False,
    }
    headers = {'Authorization': 'Bearer ' + cfg['api_key'],
               'Content-Type': 'application/json'}
    r = httpx.post(url, json=payload, headers=headers, timeout=timeout)
    if r.status_code == 400 and 'enable_thinking' in r.text:
        payload.pop('enable_thinking')
        r = httpx.post(url, json=payload, headers=headers, timeout=timeout)
    if r.status_code >= 400:
        raise VisionUnavailable('HTTP %d: %s' % (r.status_code, r.text[:200]))
    data = r.json()
    try:
        return data['choices'][0]['message']['content']
    except (KeyError, IndexError):
        raise VisionUnavailable('响应格式异常: %s' % str(data)[:200])


def _parse_json(text):
    """从模型输出里抠出 JSON。

    模型经常在 JSON 外面包 ```json 或加解释文字。
    这里做三次尝试：直接解析 → 去代码块 → 截取首个 { 到末个 }。
    全部失败返回 None（调用方降级，不抛异常打断管道）。
    """
    if not text:
        return None
    s = text.strip()
    for cand in (s,
                 s.replace('```json', '').replace('```', '').strip(),
                 s[s.find('{'):s.rfind('}') + 1] if '{' in s and '}' in s else ''):
        if not cand:
            continue
        try:
            return json.loads(cand)
        except Exception:
            continue
    return None


# ═══════════════════════════════════════════════════════════════════
# 能力一：分类（治理管道第一步）
# ═══════════════════════════════════════════════════════════════════

CLASSIFY_PROMPT = """判断这张仓库/货物照片属于哪一类，并判断拍摄用途和监装细分，只输出 JSON，不要解释。

类别只能是以下之一：
- packing_list：装箱单、唛头、报关清单等**打印的文字表格页**（一张纸上密密麻麻的编码/数字表格）
- label：贴在产品或包装上的**物料标识卡 / 标签牌**（可能手写，通常只有一个料号）
- product：**产品本体**的特写（能看清是什么东西）
- packaging：外包装、木箱、托盘、缠绕膜等（看不清内部产品）
- scene：场景照 —— 车辆、集装箱外观、人物、空场地、道路、车牌/车头特写等，**画面里没有具体产品**

用途（这张照片是在什么环节拍的）：
- 监装：集装箱监装现场 —— 装箱过程、封条、箱号、车辆/卡车、叉车、装货作业、人物操作、仓库大门/月台等
- 预检：仓库货品预检 —— 产品本体、标签/标识卡、外包装、物料清单、产品细节特写等
- 不确定：画面信息不足以判断环节

监装细分（**只有用途=监装时才有**，用途=预检或不确定时 sup_tag 必须为 null）：
- empty_container：空柜 —— 集装箱**内部空着**，能看到内壁/地板/顶部，没有货
- container_side：柜侧 —— 集装箱**外侧壁面**，通常能看到侧壁上的公司名/箱号字样
- container_seal：封条 —— 封条/铅封的**特写**，能看清封条号数字
- container_lock：锁门 —— 锁杆/锁扣/锁具的**特写**，金属锁具
- truck_head：卡车头 / 车牌 —— 车头正面或车牌特写
- loading_process：装柜过程 —— 柜内**已经有货或正在装货**，能看到货物/工人/叉车
- other：其他监装照 —— 确实是监装现场，但不属于以上任何一种

输出格式：
{"kind":"上面的类别之一","confidence":0到1之间的小数,"reason":"一句话说明","usage":"监装/预检/不确定","sup_tag":"监装细分之一或null","sup_tag_confidence":0到1之间的小数,"sup_tag_reason":"一句话说明依据"}

注意：
- 画面主体是集装箱/卡车/人/车牌，即使角落有个小产品，也算 scene，用途通常是监装
- **车牌、车头、行驶证、驾照这类"带字母数字的金属/纸质牌"不是产品，整张以它们为主体的照片归 scene**
- 打印的整页文字表格 = packing_list，不是 label
- 单张卡片上写着一个料号 = label
- 物料清单（packing_list）虽然是产品编码的载体，但它是不该关联产品的"参考文档"，与 label 区分开
- 用途判断依据：画面中是否有集装箱/车辆/装货作业（监装）vs 是否有产品/标签/包装特写（预检）

细分易混对照（**这几组最容易判错，逐条照此判**）：
- 空柜 vs 装柜过程：看柜内**有没有货**。空的就是 empty_container，有货/在装就是 loading_process
- 空柜 vs 柜侧：看镜头**朝里还是朝外**。拍到内壁/地板是空柜，拍到外壁字样是柜侧
- 封条 vs 锁门：封条是**纸质/塑料封条带 + 一串号码**，锁门是**金属锁杆/凸轮锁扣**。有号码字样的是封条
- 卡车头 vs 柜侧：拍的是**车**（车头、车牌、驾驶室）就是 truck_head；拍的是**集装箱箱体**才是 container_side
- 判不准就归 other 并把 sup_tag_confidence 给低分。**宁可给 other 让人改，也不要高置信度猜错** —— 猜错的图会被直接印进正式报告"""


def classify(image_path):
    """返回 (kind, conf, reason, usage, sup_tag, sup_tag_conf, sup_tag_reason) 或 None。

    返回的 kind 会被校验在 schema.PHOTO_KINDS 里 ——
    模型偶尔会自造类别（如 "document"），那种一律按 unknown 处理，
    让它走"有码"路径，宁可多跑一次 OCR 也别漏掉编码。
    usage 为 '监装' / '预检' / None（模型返回不确定或缺失时为 None）。

    sup_tag 是监装细分**建议**（schema.SUPERVISION_TAGS 的键）。
    三条口径：
    ① 用途不是「监装」→ 一律 None（预检照没有报告版位可言）。
    ② 自造值一律丢弃（与 kind 同理），丢弃后 conf 也置 0 —— 不能出现
       「标签是编的但置信度 0.9」这种骗人的组合。
    ③ 标签/置信度/理由**三件套同生共死**：没有可信的标签就三个都别给。
       「算过了但不知道多准」必须能和「没算过」区分开。
    """
    from . import schema
    try:
        raw = _call(CLASSIFY_PROMPT, image_path, max_tokens=400)
    except VisionUnavailable:
        return None
    except Exception:
        return None
    d = _parse_json(raw)
    if not isinstance(d, dict):
        return None
    kind = str(d.get('kind') or '').strip().lower()
    if kind not in schema.PHOTO_KINDS:
        kind = 'unknown'
    try:
        conf = float(d.get('confidence') or 0.0)
    except (TypeError, ValueError):
        conf = 0.0
    usage_raw = str(d.get('usage') or '').strip()
    usage = usage_raw if usage_raw in ('监装', '预检') else None

    sup_raw = str(d.get('sup_tag') or '').strip()
    sup_reason = str(d.get('sup_tag_reason') or '')[:200]
    sup_tag = sup_raw if usage == '监装' and sup_raw in schema.SUPERVISION_TAGS else None
    try:
        sup_conf = float(d.get('sup_tag_confidence') or 0.0)
    except (TypeError, ValueError):
        sup_conf = 0.0
    sup_conf = max(0.0, min(1.0, sup_conf))
    if not sup_tag:
        # 用途不对/值编造/没给 → 三件套一起清空，别留半截数据
        sup_tag, sup_conf, sup_reason = None, 0.0, ''
    return (kind, max(0.0, min(1.0, conf)), str(d.get('reason') or '')[:200],
            usage, sup_tag, sup_conf, sup_reason)


# ═══════════════════════════════════════════════════════════════════
# 能力二：描述 + 读码（对无码/手写照片）
# ═══════════════════════════════════════════════════════════════════

DESCRIBE_PROMPT_CODES = """看这张仓库货品照片，只输出 JSON，不要解释。

这张照片属于「装箱单 / 物料标识卡 / 标签」类，画面里**应该**有产品编码。

任务：
1. 如果画面里有**产品编码 / 料号 / 物料编号**（可能是打印体，也可能是**手写在标识卡上**），
   把它们原样读出来放进 codes 数组。**只抄写你确实在图里看到的字符，绝不猜测、绝不补全**。
2. 用中文描述画面里的产品本体：是什么东西、材质、颜色、大致形状。
3. 从标签/标识卡上尽可能提取结构化产品信息，放进 meta 对象：
   - name：产品名称（如"不锈钢弯头""碳钢法兰"）
   - spec：规格/型号/尺寸（如"DN50 PN16""φ108×4"）
   - brand：品牌/厂家
   - material：材质（如"304不锈钢""Q235"）
   - unit：单位（如"个""件""套""米"）
   - category：类别/大类（如"管件""阀门""紧固件"）
   只填你确实在图里看到的字段，看不到的字段不要写（留空或省略）。
   不要把编码、数量、批号、生产日期填进这些字段。

输出格式：
{"codes":["编码1","编码2"],"desc":"中文描述","has_product":true或false,"meta":{"name":"...","spec":"..."}}

注意：
- 编码通常是 10~15 位，数字开头，可能带末尾 1~3 个字母，如 103006010017BM、1000000119
- **不要把**集装箱号（如 PCIU9352234）、车牌号、电话号码、数量当成产品编码
- 手写编码也要尝试读，认不全就不写这一条
- 如果这张图根本没有编码（纯外观/纯文字描述），codes 留空数组
- meta 里每个字段都必须来自图中文字，不要根据 desc 推断"""

DESCRIBE_PROMPT_DESC = """看这张仓库货品照片，只输出 JSON，不要解释。

这张照片属于「产品本体 / 外包装」类，**画面里通常没有物料编码标签**，
所以这一张不要求你读编码（读了也大概率是你猜的，不要写）。

任务：用中文描述画面里的产品本体：是什么东西、材质、颜色、大致形状、有无明显标识。
如果画面里没有具体产品（只有车辆、集装箱、空场地、人物），desc 写 "无产品"。

输出格式：
{"desc":"中文描述","has_product":true或false}"""


# 编码形态过滤：本库编码均非 0 开头、数字前缀 8~15 位、末尾 0~3 字母。
# 模型偶尔会把集装箱号、车牌、数量、甚至一句话塞进来 —— 这些不该参与匹配。
_CODE_RE = re.compile(r'^[1-9]\d{7,14}[A-Za-z]{0,3}$')
_PREFIX_RE = re.compile(r'^(编码|物料|料号|编号|物品编码|ITEM|NO\.?|PART|PARTS)[:：\-]?\s*',
                        re.IGNORECASE)


def _clean_codes(raw_list):
    """把模型返回的 codes 收一道口子：去前缀、去空格、按形态过滤。"""
    out = []
    for c in (raw_list or []):
        c = str(c).strip().upper()
        c = _PREFIX_RE.sub('', c)
        c = c.replace(' ', '').replace('　', '').replace('，', '').replace(',', '')
        if not c:
            continue
        if _CODE_RE.match(c):
            out.append(c)
    # 去重保序
    seen = set()
    return [x for x in out if not (x in seen or seen.add(x))]


def describe(image_path, expect_codes=True):
    """返回 (codes, desc, has_product, meta) 或 None。

    [expect_codes]=True：读码 + 描述 + 标签结构化提取（用于装箱单/标识卡/未知类）。
    [expect_codes]=False：只出描述，不读码（用于产品/外包装本体照——
        这类照上没有标签，模型会"脑补"编码，所以干脆不请求）。
    meta 是 dict，可能含 name/spec/brand/material/unit/category，只在
    expect_codes=True 且模型返回了 meta 时非空。
    """
    prompt = DESCRIBE_PROMPT_CODES if expect_codes else DESCRIBE_PROMPT_DESC
    try:
        raw = _call(prompt, image_path, max_tokens=400 if expect_codes else 200)
    except VisionUnavailable:
        return None
    except Exception:
        return None
    d = _parse_json(raw)
    if not isinstance(d, dict):
        return None
    if expect_codes:
        codes = _clean_codes(d.get('codes'))
    else:
        codes = []
    desc = str(d.get('desc') or '')[:500]
    has = bool(d.get('has_product'))
    meta = {}
    if expect_codes and isinstance(d.get('meta'), dict):
        for k in ('name', 'spec', 'brand', 'material', 'unit', 'category'):
            v = d['meta'].get(k)
            if v and str(v).strip():
                meta[k] = str(v).strip()[:100]
    return codes, desc, has, meta
