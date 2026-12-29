"""
漫画源适配器集合
"""
from .base import MangaSource
from .madara import MadaraSource
from .manhwahub import ManhwaHubSource
from .mangadna import MangaDNASource
from .manga18 import Manga18Source
from .xtoon import XToonSource
from .webtoon_cms import WebtoonCmsSource
from .hentai20 import Hentai20Source
from .manhwara import ManhwaraSource
from .toontop import ToonTopSource
from .manhwa18net import Manhwa18NetSource


def get_all_sources() -> list[MangaSource]:
    """获取所有可用的漫画源"""
    return [
        MadaraSource("https://manhwaclub.net", "ManhwaClub", "📘"),
        MadaraSource("https://www.mangaread.org", "MangaRead", "📙"),
        ManhwaHubSource(),
        MangaDNASource(),
        XToonSource(),
        Manga18Source(),
        WebtoonCmsSource("https://manhwa18.cc", "Manhwa18CC", "📒", path_prefix="webtoon"),
        WebtoonCmsSource("https://manga18fx.com", "Manga18FX", "📓", path_prefix="manga"),
        Hentai20Source(),
        ManhwaraSource(),
        ToonTopSource(),
        Manhwa18NetSource(),
    ]
