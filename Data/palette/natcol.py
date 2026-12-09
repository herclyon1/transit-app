# -*- coding: utf-8 -*-
"""国家代表色**从外部权威来源取**，不再自己从国旗推。
   来源：Wikipedia「National colours」——各国自己指定的国家代表色（多数有法源或奥委会/体育协会依据）。
   取法：只读该国那一行的 **Primary colours** 两列（文字如中国「Red and yellow」，和它的色块），
        取第一个有彩的颜色词，再从色块里挑与该词最接近的那个 hex；第二色同样取法。
        Secondary colours 列多是体育队服色（日本的 blue 只是足球队用），不当国家代表色。
   —— 依据完全来自条目本身，我不做主观选择。
"""
import re, html, json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from check_palette import dE
s = open("natcol.html", encoding="utf-8", errors="replace").read()

PAT = {"CHN":r"China\b(?!\s*\()","JPN":r"Japan\b","KOR":r"Korea, South","PRK":r"Korea, North",
 "MNG":r"Mongolia\b","TWN":r"Taiwan\b","VNM":r"Vietnam\b","LAO":r"Laos\b","KHM":r"Cambodia\b",
 "THA":r"Thailand\b","MMR":r"(Myanmar|Burma)\b","MYS":r"Malaysia\b","SGP":r"Singapore\b",
 "BRN":r"Brunei\b","IDN":r"Indonesia\b","TLS":r"(East Timor|Timor-Leste)","PNG":r"Papua New Guinea",
 "PHL":r"Philippines\b","IND":r"India\b(?!n Ocean)","LKA":r"Sri Lanka","NPL":r"Nepal\b","BTN":r"Bhutan\b",
 "BGD":r"Bangladesh\b","PLW":r"Palau\b","FSM":r"Micronesia\b","MHL":r"Marshall Islands",
 "MNP":r"Northern Mariana","MDV":r"Maldives\b","RUS":r"Russia\b"}
WORD = {"red":"#D42B2B","crimson":"#C2143C","maroon":"#8C2331","scarlet":"#D02A20",
 "blue":"#1F4FA8","azure":"#2E7BD6","green":"#1F8A4C","yellow":"#E8C42A","gold":"#D9AC2A",
 "orange":"#E07A20","saffron":"#E68B2C","purple":"#7A3F9E","violet":"#7A3F9E","pink":"#D96E92",
 "black":"#2A2A2A","white":"#F2F2F2","silver":"#BFC4C9","verdigris":"#43B3AE","turquoise":"#40B5A8"}
ACHROM = {"white","black","silver"}

def text(cell): return re.sub(r'\s+',' ', html.unescape(re.sub(r'<[^>]+>',' ', '<td'+cell))).strip()

out={}
for r in re.split(r'<tr\b', s):
    # 列：国名 | 国旗 | Primary 文字 | Secondary 文字 | Primary 色块 | Secondary 色块 | 说明。
    # 色块读渲染后的 background-color：中国的红是模板 {{party color}}，源码里没有 hex
    td = re.split(r'<td\b', r)[1:]
    if len(td) < 5: continue
    name, words_txt = text(td[0]), text(td[2])
    hexes = re.findall(r'background-color:\s*(#[0-9A-Fa-f]{6})', td[4])
    for iso,pat in PAT.items():
        if iso in out or not re.match(r'\s*'+pat, name): continue   # 国名格开头就得是该国
        words = list(dict.fromkeys(re.findall(r'\b('+"|".join(WORD)+r')\b', words_txt.lower())))
        chroma = [w for w in words if w not in ACHROM] or words
        if not chroma: continue
        # 色块要跟颜色词对得上才用（差太远就用该词的标准色），免得硬挑成别的颜色
        def swatch(w):
            best = min(hexes, key=lambda h: dE(h,WORD[w]), default=None)
            return (best,"swatch") if best and dE(best,WORD[w]) < 40 else (WORD[w],"word")
        pick, src = swatch(chroma[0])
        # 第二色：万一相邻国靠深浅也分不开，就退到它自己声明的第二色；
        # 落在同一色块上的词不算（印度「Saffron orange」是一个颜色）
        second = next((w for w in chroma[1:] if swatch(w)[0] != pick), None)
        out[iso] = {"word":chroma[0], "hex":pick, "src":src, "word2":second,
                    "hex2":swatch(second)[0] if second else None, "line":(name+" "+words_txt)[:64]}
print("从条目拿到 %d / %d"%(len(out), len(PAT)))
for iso in PAT:
    v = out.get(iso)
    print("  %-5s %-8s %-9s %s"%(iso, v["hex"] if v else "—", v["word"] if v else "", (v["line"] if v else "（条目里没有这一国）")))
json.dump(out, open("natcol2.json","w"), ensure_ascii=False, indent=0)
