# -*- coding: utf-8 -*-
"""核对東亜配色：接壤或隔窄海相望的邻国之间分不分得开，两种色差一起报，两条都要过：
   CIE76 ΔE ≥15（Lab 直线距离，原判据）；CIEDE2000 ΔE00 ≥10（CIE 现行推荐公式，ISO/CIE 11664-6）。
   CIE76 在高彩度区、尤其蓝区把差别算大：朝鲜和俄罗斯两种蓝 CIE76 19.2 过关，ΔE00 才 8.5。
   ΔE00 取 10：CIE76 15 的纯明度差在本配色明度区（L*≈50–85）合 ΔE00 11–15；ColorBrewer
   给地图相邻面用的定性色系 5 色以内最近一对 ΔE00 ≥12.2。10 比两者都宽，只拦明显过近的。
   de2000() 按 Sharma, Wu, Dalal (2005) 写，对过论文 34 组标准数据（误差 ≤5e-5）。"""
import math, json, os, sys

# 读 Chizu 自己的配色真源（CLAUDE.md 指定的 east-asia-colors.json，与本脚本同目录）
_here=os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(_here,"east-asia-colors.json"),encoding="utf-8") as _f:
    pal={k:v["hex"] for k,v in json.load(_f)["colors"].items()}

def lab(h):
    r,g,b=[int(h[i:i+2],16)/255 for i in (1,3,5)]
    f=lambda c: c/12.92 if c<=.04045 else ((c+.055)/1.055)**2.4
    r,g,b=f(r),f(g),f(b)
    X=(.4124*r+.3576*g+.1805*b)/.95047; Y=.2126*r+.7152*g+.0722*b; Z=(.0193*r+.1192*g+.9505*b)/1.08883
    t=lambda v: v**(1/3) if v>.008856 else 7.787*v+16/116
    X,Y,Z=t(X),t(Y),t(Z)
    return (116*Y-16, 500*(X-Y), 200*(Y-Z))
def dE(a,b): return math.dist(lab(a),lab(b))
def dE00(a,b):
    (L1,a1,b1),(L2,a2,b2)=lab(a),lab(b)
    C7=((math.hypot(a1,b1)+math.hypot(a2,b2))/2)**7; G=.5*(1-math.sqrt(C7/(C7+25**7)))
    C1,C2=math.hypot((1+G)*a1,b1),math.hypot((1+G)*a2,b2)
    h1,h2=[math.degrees(math.atan2(y,(1+G)*x))%360 if c else 0. for x,y,c in ((a1,b1,C1),(a2,b2,C2))]
    dh=0. if C1*C2==0 else (h2-h1+180)%360-180
    dH=2*math.sqrt(C1*C2)*math.sin(math.radians(dh/2))
    L,C=(L1+L2)/2,(C1+C2)/2
    H=h1+h2 if C1*C2==0 else (h1+h2)/2 if abs(h1-h2)<=180 else (h1+h2+360)/2 if h1+h2<360 else (h1+h2-360)/2
    T=1-.17*math.cos(math.radians(H-30))+.24*math.cos(math.radians(2*H))+.32*math.cos(math.radians(3*H+6))-.2*math.cos(math.radians(4*H-63))
    RT=-2*math.sqrt(C**7/(C**7+25**7))*math.sin(math.radians(60*math.exp(-((H-275)/25)**2)))
    l,c,hh=(L2-L1)/(1+.015*(L-50)**2/math.sqrt(20+(L-50)**2)),(C2-C1)/(1+.045*C),dH/(1+.015*C*T)
    return math.sqrt(l*l+c*c+hh*hh+RT*c*hh)

# 2026-12-09 按事实逐对核过：距离量自 transit 东亚地图 ea_units / jp.pmtiles（按实际管辖，南沙岛礁不计；
# 俄罗斯不在其中，日俄取国后—根室海峡）
# 陆上接壤 29 对
LAND=("CHN-RUS CHN-MNG CHN-PRK CHN-VNM CHN-LAO CHN-MMR CHN-IND CHN-NPL CHN-BTN MNG-RUS PRK-RUS PRK-KOR "
      "VNM-LAO VNM-KHM LAO-KHM LAO-THA LAO-MMR KHM-THA THA-MMR THA-MYS MYS-BRN MYS-IDN IDN-TLS IDN-PNG "
      "IND-NPL IND-BTN IND-BGD IND-MMR BGD-MMR")
# 隔窄海相望（最近处 ≤200 km）：柔佛海峡、金门—厦门 都不到 10、新加坡海峡 6、沙巴—海龟岛 6、根室海峡 16、保克海峡 17、
# 对马 47、桑义赫—萨兰加尼 68、巴士海峡 101、与那国 107、八度海峡 128、大尼科巴—龙多岛 154、黄海 169 km
SEA="MYS-SGP CHN-TWN IDN-SGP MYS-PHL JPN-RUS IND-LKA JPN-KOR IDN-PHL PHL-TWN JPN-TWN IND-MDV IDN-IND CHN-KOR"
# 不接壤、海上也 >200 km（中日 322、朝日 >400、文莱—印尼中隔沙捞越、斯—马 700、太平洋岛国 300–2100 km），
# 原表就有，地图上隔海对望，留作额外约束。没收的近邻：越泰、韩俄、孟尼（隔西里古里走廊 19 km）等不接壤
FAR="CHN-JPN PRK-JPN BRN-IDN LKA-MDV PLW-FSM PLW-PHL FSM-MHL MNP-PHL"
ADJ=[tuple(p.split("-")) for p in f"{LAND} {SEA} {FAR}".split()]
MIN76,MIN00=15,10
def too_close(a,b): return dE(a,b)<MIN76 or dE00(a,b)<MIN00

if __name__=="__main__":
    rows=sorted((dE00(pal[a],pal[b]),dE(pal[a],pal[b]),a,b) for a,b in ADJ)
    print("配色项 %d（含 RUS），接壤/相望对 %d，门槛 CIE76 ≥%d 且 CIEDE2000 ≥%d"%(len(pal),len(ADJ),MIN76,MIN00))
    print("  CIE76  ΔE00")
    for d00,d76,a,b in rows:
        print("  %5.1f  %5.1f  %s %s ↔ %s %s%s"%(d76,d00,a,pal[a],b,pal[b],"  !! 分不开" if too_close(pal[a],pal[b]) else ""))
    bad = sum(too_close(pal[a],pal[b]) for _,_,a,b in rows)
    print("分不开的:", bad)
    sys.exit(1 if bad else 0)
