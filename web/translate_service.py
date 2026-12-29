"""在线阅读图片翻译：多模态代理、JSON 修复、磁盘 texts 缓存。

密钥只读 config，禁止写入日志；译文不写入 img_cache。
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import threading
import time
from typing import Any, Optional

import requests

from .image_cache import download_cover_to_cache

# 改 prompt / 框约束时 bump，使旧磁盘缓存自动失效
PROMPT_VER = "v8"
CACHE_DIR = os.path.join(os.path.expanduser("~"), ".manga_downloader", "translate_cache")
MAX_IMAGE_BYTES = 12 * 1024 * 1024

_LANG_NAMES = {
    "zh-Hans": "简体中文",
    "zh-CN": "简体中文",
    "zh": "简体中文",
    "zh-Hant": "繁體中文",
    "zh-TW": "繁體中文",
    "zh-HK": "繁體中文",
    "en": "English",
    "ja": "日本語",
    "jp": "日本語",
    "ko": "한국어",
    "kr": "한국어",
    "vi": "Tiếng Việt",
}

# 目标语言属于 CJK 时，用这些字符集判定「源语言残留」
_RE_CJK = re.compile(r"[一-鿿㐀-䶿豈-﫿]")
_RE_LATIN = re.compile(r"[A-Za-z]")
_RE_HANGUL = re.compile(r"[가-힯ᄀ-ᇿ]")
_RE_KANA = re.compile(r"[぀-ヿ]")
# 模型偶发给 text 加角色/类型前缀，叠字会原样画出来
_RE_META_PREFIX = re.compile(
    r"^\s*[(\[（【]?\s*(?:气泡|旁白|拟声|sfx|按钮|竖排|横排|标题|ui|标签|对话框|对白|text|bubble|narration)\s*[)\]）】]?\s*[:：\-\s]*",
    re.I,
)

_semaphore: Optional[threading.Semaphore] = None
_semaphore_n = 0
_sem_lock = threading.Lock()
_cache_index_lock = threading.Lock()


class TranslateError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.message = message
        self.status = status


def _cfg(state, key: str, default=None):
    try:
        return state.config.get(key, default)
    except Exception:
        return default


def lang_display_name(code: str) -> str:
    c = (code or "zh-Hans").strip()
    return _LANG_NAMES.get(c) or _LANG_NAMES.get(c.replace("_", "-")) or c


def build_prompt(target_lang: str, strict: bool = False) -> str:
    """strict=True：质量门禁触发的二次请求，更强硬要求目标语言与坐标。"""
    name = lang_display_name(target_lang)
    base = (
        f"你是漫画 OCR+翻译器。只处理图中**真实可见**的文字，翻译成{name}。\n"
        "硬性规则：\n"
        f"1. **禁止幻觉**：图中没有的字禁止编造；不要脑补剧情对白；"
        f"不要把角色脸、头发、衣服、竖线背景当成文字区。\n"
        f"2. **逐块完整识别**：每个对话气泡、旁白、拟声、招牌、**彩色 UI/状态窗**、"
        f"系统面板、大标题各出一项；有 N 块可见字 ≈ N 项；禁止漏块、禁止多块糊成一个大框。"
        f"只有确实无字才 {{\"texts\":[]}}。\n"
        f"3. **text 必须是{name}**：禁止残留源语言；拟声本地化；专有名词音译；"
        f"禁止 (气泡)/(旁白) 前缀。短专名（人名/技能名）保持短译，勿拆成夸张多行。\n"
        f"4. **意译**，符合{name}口语（专名以音译为准）。\n"
        "5. **坐标 = 原文字笔画的紧贴包围盒**（0–1000，原点左上）：\n"
        "   - x,y=文字区左上；width/height=刚好包住该段 glyph，**不要扩到大片空白**\n"
        "   - **框中心必须落在原文字笔画上**；译文会叠在此框上\n"
        "   - 彩色 UI 窗（如青/蓝状态框里的名字）→ 框必须在该窗**文字行**上，"
        "     不要偏到窗下方空白或角色身上\n"
        "   - 右侧气泡字 → 框在右侧；严禁把右气泡字画到左脸\n"
        "   - 单行短字（≤8 字/词）：height 取文字行高即可（约 40–120），**禁止** height≥250 的虚高框\n"
        "   - 对话气泡典型 width 100–420、height 60–280；全宽大标题才用 width 700–920\n"
        "   - 同块多行用 \\n；不同块必须分开\n"
        f"6. 换行按{name}词界；单行原文优先单行译文。\n"
        "7. size：UI/小字 small，正文 medium，全屏标题 large。\n"
        "8. **只输出纯 JSON**：\n"
        '{"texts":[{"x":360,"y":120,"width":280,"height":70,"text":"韩明悟","size":"small"}]}。'
    )
    if strict:
        return (
            f"【重试】上次：漏块、框偏到无字区/角色脸、UI 窗文字框跑到窗外、"
            f"或 text 含源语言/幻觉。请重新扫描每一块可见字，"
            f"text 严格{name}，框紧贴该块笔画。\n"
            + base
        )
    return base


def _wants_cjk_target(target_lang: str) -> bool:
    c = (target_lang or "").strip().lower().replace("_", "-")
    return c.startswith("zh") or c in ("ja", "jp", "ko", "kr")


def texts_geometry_bad(texts: list) -> bool:
    """短文 + 虚高/虚宽框（相对文本自然尺寸）→ 几何质量差，应 strict 重试。

    不做绝对 0–1000 硬顶；用 est_w / need_h 与框的比值检测。
    真·全宽大标题（宽≥500 且 y 靠上 且 字数够）不判坏。
    """
    if not isinstance(texts, list) or not texts:
        return False
    bad = 0
    checked = 0
    for item in texts:
        if not isinstance(item, dict):
            continue
        text = str(item.get("text") or "").strip()
        if not text:
            continue
        w = _num_coord(item.get("width"), 0.0)
        h = _num_coord(item.get("height"), 0.0)
        y = _num_coord(item.get("y"), 0.0)
        if w < 8 or h < 8:
            continue
        checked += 1
        glyphs = len(re.sub(r"\s+", "", text))
        est_w = _estimate_width(text)
        need_h = _content_height(text, w)
        lines_n = max(1, len(text.split("\n")))
        # 真大标题：宽且靠页顶且字较多
        true_title = w >= 500 and y <= 180 and glyphs >= 6
        if true_title:
            continue
        # 短专名 / 短句：框高远大于文本自然高，或框宽远大于估宽
        if lines_n == 1 and glyphs <= 6 and h > max(need_h * 3.5, need_h + 100):
            bad += 1
            continue
        if lines_n == 1 and glyphs <= 6 and w > max(est_w * 3.0, est_w + 140) and h > need_h * 2.0:
            bad += 1
            continue
        # 单项占页过大且字极少（半页框塞 2–3 字）
        area = (w / 1000.0) * (h / 1000.0)
        if lines_n == 1 and glyphs <= 4 and area >= 0.08:
            bad += 1
    if checked == 0:
        return False
    # 任一项严重虚高即触发（sanitize 会先收缩；若仍虚高再 strict）
    return bad >= 1


def texts_need_quality_retry(texts: list, target_lang: str, *, check_geometry: bool = True) -> bool:
    """空结果 / 源语言残留 /（可选）几何虚高框 → 应再调一次多模态。"""
    if not isinstance(texts, list) or not texts:
        # 空结果也重试一次：模型偶发漏识整页
        return True
    if check_geometry and texts_geometry_bad(texts):
        return True
    if not _wants_cjk_target(target_lang):
        return False
    cjk = 0
    foreign = 0
    for item in texts:
        if not isinstance(item, dict):
            continue
        s = str(item.get("text") or "")
        cjk += len(_RE_CJK.findall(s))
        foreign += len(_RE_LATIN.findall(s))
        foreign += len(_RE_HANGUL.findall(s))
        foreign += len(_RE_KANA.findall(s))
    total = cjk + foreign
    if total < 4:
        # 几乎无可判字符（全是标点/拟声短字），不强制重试
        return False
    # 源语言字母占主导，或 CJK 占比过低
    if foreign >= max(4, cjk) and foreign / total >= 0.35:
        return True
    if cjk > 0 and foreign / max(1, total) >= 0.55:
        return True
    return False



def filter_source_language_items(texts: list, target_lang: str) -> list:
    """CJK 目标：若整页仍以源语言为主，丢弃几乎纯拉丁/韩文/假名的项。

    保留含 CJK 的项与极短拟声（无字母）；整页全是源语言则返回空（不落盘）。
    """
    if not isinstance(texts, list) or not texts:
        return []
    if not _wants_cjk_target(target_lang):
        return texts
    if not texts_need_quality_retry(texts, target_lang):
        return texts
    kept = []
    for item in texts:
        if not isinstance(item, dict):
            continue
        s = str(item.get("text") or "")
        cjk = len(_RE_CJK.findall(s))
        foreign = len(_RE_LATIN.findall(s)) + len(_RE_HANGUL.findall(s)) + len(_RE_KANA.findall(s))
        if cjk > 0 and cjk >= foreign:
            kept.append(item)
            continue
        # 极短无字母拟声（哈/啊/嗯 等）保留
        if foreign == 0 and s.strip():
            kept.append(item)
            continue
        # 纯源语言丢掉
    return kept


def cache_key(url: str, lang: str, model: str) -> str:
    raw = f"{url}|{lang}|{model}|{PROMPT_VER}"
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def _cache_path(key: str) -> str:
    return os.path.join(CACHE_DIR, f"{key}.json")


def load_cache(key: str) -> Optional[dict]:
    path = _cache_path(key)
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("texts"), list):
            return data
    except Exception:
        return None
    return None


def save_cache(key: str, texts: list, meta: dict, cache_max: int = 500) -> None:
    os.makedirs(CACHE_DIR, exist_ok=True)
    payload = {"texts": texts, "meta": meta}
    path = _cache_path(key)
    try:
        with open(path, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False)
    except Exception:
        return
    _trim_cache(cache_max)


def _trim_cache(cache_max: int) -> None:
    cache_max = max(10, int(cache_max or 500))
    with _cache_index_lock:
        try:
            files = [os.path.join(CACHE_DIR, name) for name in os.listdir(CACHE_DIR) if name.endswith(".json")]
        except Exception:
            return
        if len(files) <= cache_max:
            return
        files.sort(key=lambda p: os.path.getmtime(p) if os.path.exists(p) else 0)
        for path in files[: max(0, len(files) - cache_max)]:
            try:
                os.remove(path)
            except Exception:
                pass


def clear_cache(all_entries: bool = True) -> int:
    if not all_entries:
        return 0
    n = 0
    try:
        os.makedirs(CACHE_DIR, exist_ok=True)
        for name in os.listdir(CACHE_DIR):
            if not name.endswith(".json"):
                continue
            try:
                os.remove(os.path.join(CACHE_DIR, name))
                n += 1
            except Exception:
                pass
    except Exception:
        pass
    return n


def _get_semaphore(n: int) -> threading.Semaphore:
    global _semaphore, _semaphore_n
    n = max(1, min(4, int(n or 2)))
    with _sem_lock:
        if _semaphore is None or _semaphore_n != n:
            _semaphore = threading.Semaphore(n)
            _semaphore_n = n
        return _semaphore


def validate_image_url(url: str) -> str:
    u = (url or "").strip()
    if not u.startswith("http://") and not u.startswith("https://"):
        raise TranslateError("图片 URL 必须是 http(s)", 400)
    return u


def get_image_bytes(state, url: str, source: str = "") -> tuple[bytes, str]:
    url = validate_image_url(url)
    now = time.time()
    with state.img_cache_lock:
        hit = state.img_cache.get(url)
        if hit:
            data, ct, ts = hit
            if now - ts < getattr(state, "img_cache_ttl", 7200):
                if data and len(data) >= 50:
                    return data, ct or "image/jpeg"

    # 章节页常比封面大，读超时放宽，避免译前拉图失败
    ok = download_cover_to_cache(state, url, timeout=(3.0, 30), preferred_source=(source or "").strip())
    if ok:
        with state.img_cache_lock:
            hit = state.img_cache.get(url)
            if hit and hit[0] and len(hit[0]) >= 50:
                return hit[0], hit[1] or "image/jpeg"
    raise TranslateError("无法获取图片（缓存未命中且下载失败）", 502)


def _sniff_mime(data: bytes, ct: str) -> str:
    c = (ct or "").split(";")[0].strip().lower()
    if c.startswith("image/") and "svg" not in c:
        return c
    if data[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    return "image/jpeg"


def to_data_url(data: bytes, ct: str) -> str:
    if len(data) > MAX_IMAGE_BYTES:
        raise TranslateError("图片过大，超过 12MB 限制", 400)
    mime = _sniff_mime(data, ct)
    b64 = base64.b64encode(data).decode("ascii")
    return f"data:{mime};base64,{b64}"


def _num_coord(v, default: float = 0.0) -> float:
    """兼容模型偶发数组坐标 [x] / [x1,x2]。"""
    if isinstance(v, (list, tuple)) and v:
        v = v[0]
    try:
        return float(v)
    except (TypeError, ValueError):
        return default


def _clamp_coord(v, default: float = 0.0) -> float:
    return max(0.0, min(1000.0, _num_coord(v, default)))


def _text_line_count(text: str) -> int:
    return max(1, len(str(text or "").split("\n")))


def _char_width_unit(text: str) -> float:
    """按字符种类估「单位宽」（归一化 0–1000 坐标系下的相对量，非绝对 px 顶）。"""
    s = str(text or "")
    if not s:
        return 12.0
    cjk = sum(1 for ch in s if ord(ch) > 0x2E80)
    return 12.5 if cjk >= max(1, len(s) // 2) else 7.5


def _estimate_width(text: str) -> float:
    """按最长行字符估文本自然宽（相对，无 280 一类绝对顶）。"""
    lines = [ln for ln in str(text or "").split("\n") if ln]
    if not lines:
        return 60.0
    longest = max(lines, key=len)
    unit = _char_width_unit(longest)
    return max(36.0, len(longest) * unit + 12.0)


def _estimate_wrapped_lines(text: str, width: float) -> int:
    """按框宽估算折行数。"""
    w = max(24.0, float(width or 0) or 160.0)
    total = 0
    for para in str(text or "").split("\n") or [""]:
        if not para:
            total += 1
            continue
        unit = _char_width_unit(para)
        per = max(1, int(w / unit))
        total += max(1, (len(para) + per - 1) // per)
    return max(1, total)


def _content_height(text: str, width: float) -> float:
    """文本在给定宽下需要的框高（相对 0–1000）。"""
    lines = _estimate_wrapped_lines(text, width)
    unit = _char_width_unit(text)
    # 行高约 1.15 字宽单位
    return max(unit * 1.2, lines * unit * 1.25 + 8.0)


def _clean_text(text: str) -> str:
    """去掉模型乱加的 (气泡)/(旁白) 等元标签，并折叠多余空白。"""
    s = str(text or "").strip()
    if not s:
        return ""
    lines = []
    for ln in s.split("\n"):
        t = ln.strip()
        for _ in range(2):
            nt = _RE_META_PREFIX.sub("", t).strip()
            if nt == t:
                break
            t = nt
        if t:
            lines.append(t)
    return "\n".join(lines).strip()


def sanitize_texts(texts: Any) -> list:
    """坐标钳位 + 细长条带 + 短字虚高框向中心收缩。

    - 细长误检条带：收宽/高
    - 短专名/短句 + 框远大于自然尺寸：向中心收缩（保留覆盖余量）
    - 真·全宽大标题（宽且靠上且字数够）不收缩
    - 仅「大面积 + 字数够」才抬 size=large，避免短名条被 boost
    """
    if not isinstance(texts, list):
        return []
    out = []
    for item in texts:
        if not isinstance(item, dict):
            continue
        text = _clean_text(item.get("text") or "")
        if not text:
            continue
        size = str(item.get("size") or "medium").lower()
        if size not in ("small", "medium", "large"):
            size = "medium"
        x = _clamp_coord(item.get("x"), 0.0)
        y = _clamp_coord(item.get("y"), 0.0)
        w = _clamp_coord(item.get("width"), 0.0)
        h = _clamp_coord(item.get("height"), 0.0)
        est_w = _estimate_width(text)
        glyphs = len(re.sub(r"\s+", "", text))
        lines_n = _text_line_count(text)

        aspect = w / max(h, 1.0)
        thin_h_bar = aspect > 3.5 and (h / 1000.0) < 0.08 and (w / 1000.0) > 0.35
        thin_v_bar = aspect < 0.28 and (w / 1000.0) < 0.08 and (h / 1000.0) > 0.25
        true_title = w >= 500 and y <= 180 and glyphs >= 6

        if thin_h_bar and w > est_w * 1.6:
            cx = x + w / 2.0
            w = min(w, max(est_w * 1.2, est_w + 10.0))
            x = max(0.0, cx - w / 2.0)
        elif w < 12:
            w = max(est_w * 0.5, 24.0)

        need_h = _content_height(text, w)
        # 过矮：只向下扩（保留 y）
        if h < need_h * 0.9:
            h = need_h
        # 竖细条过高
        elif thin_v_bar and h > need_h * 2.8:
            cy = y + h / 2.0
            h = max(need_h * 1.35, need_h + 12.0)
            y = max(0.0, cy - h / 2.0)
        # 仅「短单行专名/UI」+ 框严重虚高才收；多行对话气泡不碰
        elif (
            (not true_title)
            and lines_n == 1
            and glyphs <= 6
            and h > max(need_h * 3.5, need_h + 100)
        ):
            target_h = max(need_h * 1.7, need_h + 20.0)
            h = min(h, target_h)
            # y 不变 → 框贴上缘，适配 UI 名条在模型框顶部
        # 短单行 + 严重虚宽才收；正常气泡宽度保留
        if (
            (not true_title)
            and lines_n == 1
            and glyphs <= 6
            and w > max(est_w * 3.0, est_w + 140)
        ):
            cx = x + w / 2.0
            target_w = max(est_w * 1.45, est_w + 18.0)
            w = min(w, target_w)
            x = max(0.0, cx - w / 2.0)

        # 短专名默认 small，避免前端 large boost
        if glyphs <= 6 and lines_n <= 1 and size == "medium" and w < 420:
            size = "small"

        # 大标题/大旁白：面积大且字数够才抬 large
        area = (w / 1000.0) * (h / 1000.0)
        if size != "large" and glyphs >= 8 and (area >= 0.06 or (w >= 500 and h >= 90)):
            size = "large"

        if w < 8:
            w = 8.0
        if h < 8:
            h = 8.0
        if x + w > 1000:
            if x < 1000:
                w = max(8.0, 1000.0 - x)
            else:
                x = max(0.0, 1000.0 - w)
        if y + h > 1000:
            if y < 1000:
                h = max(8.0, 1000.0 - y)
            else:
                y = max(0.0, 1000.0 - h)
        x = max(0.0, min(1000.0, x))
        y = max(0.0, min(1000.0, y))

        out.append(
            {
                "x": round(x, 2),
                "y": round(y, 2),
                "width": round(w, 2),
                "height": round(h, 2),
                "text": text,
                "size": size,
            }
        )
    return out


def normalize_payload(data: Any) -> Optional[dict]:
    if data is None:
        return None
    if isinstance(data, list):
        return {"texts": sanitize_texts(data)}
    if isinstance(data, dict):
        if isinstance(data.get("texts"), list):
            return {"texts": sanitize_texts(data["texts"])}
    return None


def repair_and_parse(content: str) -> Optional[dict]:
    if not content or not isinstance(content, str):
        return None
    text = content.strip()
    text = re.sub(r"^```(?:json)?\s*", "", text, flags=re.I)
    text = re.sub(r"\s*```$", "", text)
    # 直接解析
    for candidate in (text,):
        try:
            raw = json.loads(candidate)
            norm = normalize_payload(raw)
            if norm is not None:
                return norm
        except Exception:
            pass
    # 截取首尾大括号
    start = text.find("{")
    end = text.rfind("}")
    if start >= 0 and end > start:
        chunk = text[start : end + 1]
        try:
            raw = json.loads(chunk)
            norm = normalize_payload(raw)
            if norm is not None:
                return norm
        except Exception:
            # 去尾逗号再试
            fixed = re.sub(r",\s*([}\]])", r"\1", chunk)
            try:
                raw = json.loads(fixed)
                norm = normalize_payload(raw)
                if norm is not None:
                    return norm
            except Exception:
                pass
    # 数组形态
    start = text.find("[")
    end = text.rfind("]")
    if start >= 0 and end > start:
        try:
            raw = json.loads(text[start : end + 1])
            norm = normalize_payload(raw)
            if norm is not None:
                return norm
        except Exception:
            pass
    return None


def _parse_extra_body(raw: str) -> dict:
    s = (raw or "").strip()
    if not s:
        return {}
    try:
        obj = json.loads(s)
        return obj if isinstance(obj, dict) else {}
    except Exception:
        return {}


def normalize_api_base(base: str) -> str:
    """OpenAI 兼容网关路径归一：裸域名自动补 /v1。

    用户常填 https://host 而实际接口在 /v1/chat/completions；
    不补时 POST /chat/completions 会落到网关 HTML，返回「非 JSON」。
    已含 /v1、/v1beta、/openai/v1 等后缀则原样保留。
    """
    b = (base or "").strip().rstrip("/")
    if not b:
        return b
    if re.search(r"/v\d+[a-z]*$", b, re.I):
        return b
    if re.search(r"/openai/v\d+[a-z]*$", b, re.I):
        return b
    return b + "/v1"


def _looks_like_html(text: str) -> bool:
    s = (text or "").lstrip()[:200].lower()
    return s.startswith("<!doctype") or s.startswith("<html") or "<head" in s[:80]


def call_multimodal(state, data_url: str, target_lang: str, strict: bool = False) -> list:
    base = normalize_api_base(_cfg(state, "translate_api_base", "") or "")
    model = (_cfg(state, "translate_model", "") or "").strip()
    key = _cfg(state, "translate_api_key", "") or ""
    if not base or not model or not key:
        raise TranslateError("请先在设置中配置翻译 API Base、模型与密钥", 400)

    timeout = int(_cfg(state, "translate_timeout_sec", 45) or 45)
    timeout = max(10, min(180, timeout))
    # 重试时略抬温，避免重复同一份源语言 OCR
    temperature = 0.25 if strict else 0.1
    body: dict[str, Any] = {
        "model": model,
        "temperature": temperature,
        # 多数兼容网关默认 stream；必须显式关闭，否则拿到 text/event-stream 无法 resp.json()
        "stream": False,
        "messages": [
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": build_prompt(target_lang, strict=strict)},
                    {"type": "image_url", "image_url": {"url": data_url}},
                ],
            }
        ],
    }
    extra = _parse_extra_body(_cfg(state, "translate_extra_body", "") or "")
    if extra:
        for k, v in extra.items():
            if k == "messages":
                continue
            body[k] = v
    # 即使用户 extra 误开 stream，也强制非流式，便于服务端一次性解析
    body["stream"] = False

    url = f"{base}/chat/completions"
    headers = {
        "Content-Type": "application/json",
        "Authorization": f"Bearer {key}",
        "Accept": "application/json",
    }
    try:
        # 注意：禁止 print headers / key
        resp = requests.post(url, headers=headers, json=body, timeout=timeout)
    except requests.Timeout:
        raise TranslateError("翻译上游超时", 504)
    except requests.RequestException as e:
        raise TranslateError(f"翻译上游请求失败: {e.__class__.__name__}", 502)

    if resp.status_code in (401, 403):
        raise TranslateError("翻译 API 鉴权失败，请检查密钥", 401)
    if resp.status_code == 429:
        raise TranslateError("翻译 API 限流 (429)，请稍后重试", 429)
    if resp.status_code >= 400:
        detail = ""
        try:
            err = resp.json()
            if isinstance(err, dict):
                e = err.get("error")
                if isinstance(e, dict):
                    detail = str(e.get("message") or "")[:160]
                elif isinstance(e, str):
                    detail = e[:160]
                else:
                    detail = str(err.get("message") or "")[:160]
        except Exception:
            # 也可能是 SSE 错误体
            detail = ""
        msg = f"翻译上游错误 HTTP {resp.status_code}"
        if detail:
            msg = f"{msg}: {detail}"
        raise TranslateError(msg, 502)

    raw_text = resp.text or ""
    if _looks_like_html(raw_text):
        raise TranslateError(
            "翻译上游返回了网页而非 API JSON。请确认 API Base 指向 OpenAI 兼容接口（通常以 /v1 结尾）",
            502,
        )

    ctype = (resp.headers.get("content-type") or "").lower()
    payload = None
    if "text/event-stream" in ctype or raw_text.lstrip().startswith("data:"):
        payload = _parse_sse_chat_completion(raw_text)
        if payload is None:
            raise TranslateError("翻译上游 SSE 流无法解析为完整回复", 502)
    else:
        try:
            payload = resp.json()
        except Exception:
            # 少数网关标 application/json 实际仍是 SSE
            if "data:" in raw_text[:80]:
                payload = _parse_sse_chat_completion(raw_text)
            if payload is None:
                raise TranslateError("翻译上游返回非 JSON", 502)

    if not isinstance(payload, dict):
        raise TranslateError("翻译上游 JSON 结构异常", 502)

    # 部分网关把错误包在 200 里
    if payload.get("error") and not payload.get("choices"):
        e = payload.get("error")
        if isinstance(e, dict):
            detail = str(e.get("message") or e)[:160]
        else:
            detail = str(e)[:160]
        raise TranslateError(f"翻译上游错误: {detail}", 502)

    try:
        content = payload["choices"][0]["message"]["content"]
    except Exception:
        raise TranslateError("翻译上游响应缺少 choices/content", 502)

    if isinstance(content, list):
        parts = []
        for p in content:
            if isinstance(p, dict) and p.get("type") == "text":
                parts.append(str(p.get("text") or ""))
            elif isinstance(p, str):
                parts.append(p)
        content = "\n".join(parts)

    parsed = repair_and_parse(str(content or ""))
    if parsed is None:
        raise TranslateError("无法解析模型返回的 JSON", 502)
    return parsed.get("texts") or []


def _parse_sse_chat_completion(raw: str) -> Optional[dict]:
    """把 OpenAI 风格 SSE（data: {...}\\n\\n）聚合成一份 chat.completion 形态。

    兼容：
    - delta.content 增量
    - delta.reasoning_content（忽略，不进译文）
    - 单条完整 message（非 delta）
    """
    if not raw:
        return None
    content_parts: list[str] = []
    role = "assistant"
    model = ""
    saw_any = False
    for line in raw.splitlines():
        line = line.strip()
        if not line or line.startswith(":"):
            continue
        if not line.startswith("data:"):
            continue
        data = line[5:].strip()
        if not data or data == "[DONE]":
            continue
        try:
            chunk = json.loads(data)
        except Exception:
            continue
        if not isinstance(chunk, dict):
            continue
        saw_any = True
        if chunk.get("model"):
            model = str(chunk.get("model") or model)
        # 错误事件
        if chunk.get("error") and not chunk.get("choices"):
            return chunk
        choices = chunk.get("choices")
        if not isinstance(choices, list) or not choices:
            continue
        ch0 = choices[0]
        if not isinstance(ch0, dict):
            continue
        # 非流式误标 SSE：直接带 message
        msg = ch0.get("message")
        if isinstance(msg, dict) and msg.get("content") is not None:
            c = msg.get("content")
            if isinstance(c, str):
                return {
                    "id": chunk.get("id"),
                    "object": "chat.completion",
                    "model": model or chunk.get("model"),
                    "choices": [{"index": 0, "message": {"role": msg.get("role") or "assistant", "content": c}}],
                }
        delta = ch0.get("delta")
        if isinstance(delta, dict):
            if delta.get("role"):
                role = str(delta.get("role") or role)
            piece = delta.get("content")
            if isinstance(piece, str) and piece:
                content_parts.append(piece)
            # 部分网关用 text 字段
            piece2 = delta.get("text")
            if isinstance(piece2, str) and piece2:
                content_parts.append(piece2)
    if not saw_any:
        return None
    content = "".join(content_parts)
    if not content.strip():
        # 只有 reasoning 没有 content
        return None
    return {
        "object": "chat.completion",
        "model": model,
        "choices": [{"index": 0, "message": {"role": role, "content": content}}],
    }


def require_configured(state, need_enabled: bool = False) -> None:
    if need_enabled and not _cfg(state, "translate_enabled", False):
        raise TranslateError("图片翻译未启用", 400)
    base = (_cfg(state, "translate_api_base", "") or "").strip()
    model = (_cfg(state, "translate_model", "") or "").strip()
    key = _cfg(state, "translate_api_key", "") or ""
    if not base or not model or not key:
        raise TranslateError("请先在设置中配置翻译 API Base、模型与密钥", 400)


def public_config(state) -> dict:
    key = _cfg(state, "translate_api_key", "") or ""
    return {
        "ok": True,
        "enabled": bool(_cfg(state, "translate_enabled", False)),
        "api_base": _cfg(state, "translate_api_base", "") or "",
        "model": _cfg(state, "translate_model", "") or "",
        "api_key_set": bool(str(key).strip()),
        "target_lang": _cfg(state, "translate_target_lang", "zh-Hans") or "zh-Hans",
        "concurrency": max(1, min(4, int(_cfg(state, "translate_concurrency", 2) or 2))),
        "mode": (_cfg(state, "translate_mode", "overlay") or "overlay"),
        "max_retries": max(0, min(5, int(_cfg(state, "translate_max_retries", 2) or 2))),
        "timeout_sec": max(10, min(180, int(_cfg(state, "translate_timeout_sec", 45) or 45))),
        "cache_max": max(10, int(_cfg(state, "translate_cache_max", 500) or 500)),
        "extra_body": _cfg(state, "translate_extra_body", "") or "",
    }


def translate_image(
    state,
    url: str,
    source: str = "",
    target_lang: str = "",
    force: bool = False,
) -> dict:
    url = validate_image_url(url)
    lang = (target_lang or _cfg(state, "translate_target_lang", "zh-Hans") or "zh-Hans").strip()
    model = (_cfg(state, "translate_model", "") or "").strip()
    # 单图/批量翻译需已启用；测连接口另走 require_configured(need_enabled=False)
    require_configured(state, need_enabled=True)

    key = cache_key(url, lang, model)
    if not force:
        cached = load_cache(key)
        if cached is not None:
            texts = sanitize_texts(cached.get("texts"))
            # 空缓存或明显源语言残留：视为无效，强制重新识别（几何靠 sanitize 收缩即可）
            if texts and not texts_need_quality_retry(texts, lang, check_geometry=False):
                return {
                    "ok": True,
                    "cached": True,
                    "texts": texts,
                    "empty": False,
                    "target_lang": lang,
                    "model": model,
                }
            # 丢弃坏缓存文件，避免下次继续命中
            try:
                path = _cache_path(key)
                if os.path.isfile(path):
                    os.remove(path)
            except Exception:
                pass

    conc = max(1, min(4, int(_cfg(state, "translate_concurrency", 2) or 2)))
    retries = max(0, min(5, int(_cfg(state, "translate_max_retries", 2) or 2)))
    sem = _get_semaphore(conc)

    last_err: Optional[Exception] = None
    with sem:
        data, ct = get_image_bytes(state, url, source=source)
        data_url = to_data_url(data, ct)
        attempts = retries + 1
        for i in range(attempts):
            try:
                texts = call_multimodal(state, data_url, lang, strict=False)
                texts = sanitize_texts(texts)
                # 空结果 / 大量源语言：同任务内最多再打 2 轮 strict
                for _q in range(2):
                    if not texts_need_quality_retry(texts, lang):
                        break
                    try:
                        texts2 = call_multimodal(state, data_url, lang, strict=True)
                        texts2 = sanitize_texts(texts2)
                        if not texts_need_quality_retry(texts2, lang):
                            texts = texts2
                            break
                        # 更优：CJK 字符数更多，或条目更多
                        def _cjk_score(ts):
                            n = 0
                            for it in ts or []:
                                n += len(_RE_CJK.findall(str(it.get("text") or "")))
                            return n
                        if _cjk_score(texts2) > _cjk_score(texts) or (
                            _cjk_score(texts2) == _cjk_score(texts) and len(texts2) > len(texts)
                        ):
                            texts = texts2
                        elif texts2 and not texts:
                            texts = texts2
                    except TranslateError as qe:
                        if qe.status in (400, 401, 403):
                            raise
                        break
                    except Exception:
                        break

                # 仍是源语言主导：丢掉纯外语项（可能剩空 → 不落盘）
                # 落盘门禁只看语言/空结果；几何虚高已在 retry 循环里尽量修正，sanitize 会收缩
                if texts_need_quality_retry(texts, lang, check_geometry=False):
                    texts = filter_source_language_items(texts, lang)
                quality_ok = bool(texts) and not texts_need_quality_retry(
                    texts, lang, check_geometry=False
                )
                if quality_ok:
                    save_cache(
                        key,
                        texts,
                        {
                            "url": url,
                            "lang": lang,
                            "model": model,
                            "prompt_ver": PROMPT_VER,
                            "ts": time.time(),
                            "quality_ok": True,
                        },
                        cache_max=int(_cfg(state, "translate_cache_max", 500) or 500),
                    )
                return {
                    "ok": True,
                    "cached": False,
                    "texts": texts,
                    "empty": len(texts) == 0,
                    "target_lang": lang,
                    "model": model,
                }
            except TranslateError as e:
                last_err = e
                # 鉴权失败不重试
                if e.status in (400, 401, 403):
                    raise
                if i < attempts - 1:
                    time.sleep(min(8, 1.5 * (2**i)))
                    continue
                raise
            except Exception as e:
                last_err = e
                if i < attempts - 1:
                    time.sleep(min(8, 1.5 * (2**i)))
                    continue
                raise TranslateError(f"翻译失败: {e.__class__.__name__}", 502)

    if last_err:
        if isinstance(last_err, TranslateError):
            raise last_err
        raise TranslateError(str(last_err), 502)
    raise TranslateError("翻译失败", 502)


def test_connection(state) -> dict:
    require_configured(state, need_enabled=False)
    base = normalize_api_base(_cfg(state, "translate_api_base", "") or "")
    key = _cfg(state, "translate_api_key", "") or ""
    model = (_cfg(state, "translate_model", "") or "").strip()
    # 轻量：GET {base}/models；必须是 JSON，HTML 200 视为路径错误
    headers = {"Authorization": f"Bearer {key}", "Accept": "application/json"}
    try:
        r = requests.get(f"{base}/models", headers=headers, timeout=15)
        if r.status_code in (401, 403):
            raise TranslateError("鉴权失败，请检查密钥", 401)
        if _looks_like_html(r.text or ""):
            raise TranslateError(
                "测连拿到网页而非 models JSON。请把 API Base 设为带 /v1 的地址（如 https://host/v1）",
                502,
            )
        if r.status_code >= 500:
            raise TranslateError(f"上游 HTTP {r.status_code}", 502)
        # 尝试解析 JSON（部分网关 404 也返回 JSON 错误体）
        try:
            payload = r.json()
        except Exception:
            if r.status_code < 400:
                raise TranslateError("测连返回非 JSON，请检查 API Base 是否含 /v1", 502)
            raise TranslateError(f"上游 HTTP {r.status_code}（非 JSON）", 502)
        if r.status_code >= 400:
            detail = ""
            if isinstance(payload, dict):
                e = payload.get("error")
                if isinstance(e, dict):
                    detail = str(e.get("message") or "")[:120]
            raise TranslateError(
                f"上游 HTTP {r.status_code}" + (f": {detail}" if detail else ""),
                502,
            )
        # 若 models 列表含当前 model，提示更准
        ids = []
        if isinstance(payload, dict) and isinstance(payload.get("data"), list):
            for item in payload["data"]:
                if isinstance(item, dict) and item.get("id"):
                    ids.append(str(item["id"]))
        if ids and model and model not in ids:
            sample = ", ".join(ids[:6])
            return {
                "ok": True,
                "message": f"连接成功，但 models 列表未找到「{model}」。可用示例: {sample}",
            }
        return {
            "ok": True,
            "message": f"连接成功（{base}/models，模型: {model}）",
        }
    except TranslateError:
        raise
    except requests.Timeout:
        raise TranslateError("连接超时", 504)
    except requests.RequestException:
        # 部分网关无 /models：退回提示，翻译时再验
        return {
            "ok": True,
            "message": f"已保存配置（/models 不可达，将在翻译时验证）。归一 Base: {base}，模型: {model}",
        }
