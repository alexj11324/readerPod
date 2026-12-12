"""Bounded title/summary concept matching for public catalog metadata only."""

import json
import re
import unicodedata
from functools import lru_cache
from pathlib import Path

VERSION = "editorial_v3"
# Explicit mentions only. Ambiguous short surnames, "US" and "Apple" are intentionally absent.
ENTITIES = {
    "place:china": ["China", "中国"],
    "place:united-states": ["United States", "U.S.", "美国"],
    "place:ukraine": ["Ukraine", "乌克兰"],
    "place:russia": ["Russia", "俄罗斯"],
    "place:india": ["India", "印度"],
    "place:japan": ["Japan", "日本"],
    "place:taiwan": ["Taiwan", "台湾"],
    "place:gaza": ["Gaza", "加沙"],
    "place:israel": ["Israel", "以色列"],
    "place:united-kingdom": ["United Kingdom", "英国"],
    "org:european-union": ["European Union", "欧盟"],
    "org:united-nations": ["United Nations", "联合国"],
    "org:federal-reserve": ["Federal Reserve", "美联储"],
    "org:world-bank": ["World Bank", "世界银行"],
    "org:openai": ["OpenAI"],
    "org:microsoft": ["Microsoft", "微软"],
    "org:google": ["Google", "谷歌"],
    "org:nvidia": ["Nvidia", "英伟达"],
    "org:anthropic": ["Anthropic"],
    "org:apple": ["Apple Inc.", "苹果公司"],
    "org:tsmc": ["TSMC", "台积电"],
    "product:chatgpt": ["ChatGPT"],
    "product:iphone": ["iPhone"],
    "product:postgresql": ["PostgreSQL", "Postgres"],
    "person:donald-trump": ["Donald Trump", "唐纳德·特朗普"],
    "person:paul-krugman": ["Paul Krugman", "保罗·克鲁格曼"],
    "person:elon-musk": ["Elon Musk", "埃隆·马斯克"],
    "event:covid-19-pandemic": ["COVID-19 pandemic", "新冠疫情"],
}


def _normalize(value: str) -> str:
    return " ".join(unicodedata.normalize("NFKC", value).casefold().split())


@lru_cache(maxsize=2)
def _compiled(entities: bool):
    rows = json.loads(Path(__file__).with_name("editorial_subtopics.json").read_text(encoding="utf-8"))
    concepts = [(row["id"], [row["en"], row["zh"], *row["aliases"]]) for row in rows]
    lookup = {}
    for key, terms in (ENTITIES.items() if entities else concepts):
        for term in terms:
            alias = _normalize(term)
            if alias:
                lookup.setdefault(alias, set()).add(key)
    # Discard collisions rather than guessing the intended sense.
    index = {alias: next(iter(ids)) for alias, ids in lookup.items() if len(ids) == 1}
    # Group boundary assertions, avoiding a separate lookbehind at each position per term.
    groups: dict[tuple[str, str], list[str]] = {}
    for alias in sorted(index, key=lambda x: (-len(x), x)):
        left = r"(?<![a-z0-9])" if alias[0].isascii() else ""
        right = r"(?![a-z0-9])" if alias[-1].isascii() else ""
        groups.setdefault((left, right), []).append(re.escape(alias))
    pattern = "|".join(left + "(?:" + "|".join(words) + ")" + right for (left, right), words in groups.items())
    return re.compile(pattern), index


def build_facets(title: str, summary: str) -> dict:
    fields = [_normalize((field or "")[:600]) for field in (title, summary)]
    result = {"version": VERSION}
    for label in ("subtopics", "entities"):
        pattern, index = _compiled(label == "entities")
        hits = (index[m.group()] for field in fields for m in pattern.finditer(field))
        result[label] = list(dict.fromkeys(hits))[:5]
    return result
