from PIL import Image, ImageDraw, ImageFilter
import math
S=1024
def lerp(a,b,t): return tuple(int(a[i]+(b[i]-a[i])*t) for i in range(3))
# macOS squircle-ish body at 824px inside 1024 canvas (Apple grid)
body=Image.new("RGBA",(S,S),(0,0,0,0))
grad=Image.new("RGB",(S,S))
c1,c2,c3=(64,86,160),(108,72,140),(196,132,104)
px=grad.load()
for y in range(S):
    for x in range(S):
        t=(x*0.65+y*0.35)/S
        px[x,y]= lerp(c1,c2,t/0.5) if t<0.5 else lerp(c2,c3,(t-0.5)/0.5)
mask=Image.new("L",(S,S),0)
m=ImageDraw.Draw(mask); pad=100
m.rounded_rectangle([pad,pad,S-pad,S-pad],radius=185,fill=255)
# shadow
sh=Image.new("RGBA",(S,S),(0,0,0,0)); sd=ImageDraw.Draw(sh)
sd.rounded_rectangle([pad,pad+18,S-pad,S-pad+18],radius=185,fill=(0,0,0,110))
sh=sh.filter(ImageFilter.GaussianBlur(22))
icon=Image.new("RGBA",(S,S),(0,0,0,0)); icon.alpha_composite(sh)
g=grad.convert("RGBA"); g.putalpha(mask); icon.alpha_composite(g)
d=ImageDraw.Draw(icon)
# display (tablet on stand)
sx0,sy0,sx1,sy1=225,290,799,640
# stand
d.polygon([(470,640),(554,640),(600,770),(424,770)],fill=(30,30,40,235))
d.rounded_rectangle([380,758,644,786],radius=14,fill=(30,30,40,235))
# bezel
d.rounded_rectangle([sx0-18,sy0-18,sx1+18,sy1+18],radius=44,fill=(22,22,30,255))
d.rounded_rectangle([sx0,sy0,sx1,sy1],radius=28,fill=(12,15,20,255))
# sidebar dots
for i in range(5):
    cy=sy0+42+i*62
    col=(250,175,40) if i==0 else (120,128,140)
    d.rounded_rectangle([sx0+22,cy-16,sx0+58,cy+16],radius=9,fill=col)
# cards
card=(26,31,38,255)
d.rounded_rectangle([sx0+86,sy0+24,sx0+330,sy0+165],radius=18,fill=card)
d.rounded_rectangle([sx0+346,sy0+24,sx1-22,sy0+165],radius=18,fill=card)
d.rounded_rectangle([sx0+86,sy0+181,sx1-22,sy1-24],radius=18,fill=card)
# clock text bars
d.rounded_rectangle([sx0+108,sy0+52,sx0+250,sy0+92],radius=10,fill=(240,242,245,255))
d.rounded_rectangle([sx0+108,sy0+110,sx0+210,sy0+128],radius=8,fill=(120,128,140,255))
# ring gauge (CPU)
cx,cy,r=sx0+418,sy0+95,46
d.ellipse([cx-r,cy-r,cx+r,cy+r],outline=(55,62,72,255),width=14)
d.arc([cx-r,cy-r,cx+r,cy+r],start=-90,end=150,fill=(90,210,120,255),width=14)
cx2=cx+120
d.ellipse([cx2-r,cy-r,cx2+r,cy+r],outline=(55,62,72,255),width=14)
d.arc([cx2-r,cy-r,cx2+r,cy+r],start=-90,end=60,fill=(110,190,250,255),width=14)
# chart line
pts=[]
for i in range(30):
    x=sx0+110+i*(sx1-22-24-(sx0+110))/29
    y=sy1-70-40*math.sin(i/4.0)-20*math.sin(i/1.7)
    pts.append((x,y))
d.line(pts,fill=(124,156,255,255),width=9,joint="curve")
# glossy highlight
hl=Image.new("RGBA",(S,S),(0,0,0,0)); hd=ImageDraw.Draw(hl)
hd.rounded_rectangle([pad,pad,S-pad,S//2],radius=185,fill=(255,255,255,22))
hm=Image.new("L",(S,S),0); ImageDraw.Draw(hm).rounded_rectangle([pad,pad,S-pad,S-pad],radius=185,fill=255)
hl.putalpha(Image.composite(hl.getchannel("A"),Image.new("L",(S,S),0),hm))
icon.alpha_composite(hl)
icon.save("AppIcon-1024.png")
# menu bar template: small display outline 36x36 @2x -> draw at 72
T=72; t=Image.new("RGBA",(T,T),(0,0,0,0)); td=ImageDraw.Draw(t)
td.rounded_rectangle([6,10,66,50],radius=7,outline=(0,0,0,255),width=6)
td.rectangle([14,18,22,42],fill=(0,0,0,255))
td.polygon([(30,50),(42,50),(46,62),(26,62)],fill=(0,0,0,255))
td.rectangle([20,60,52,64],fill=(0,0,0,255))
t.save("MenuBarIconTemplate@2x.png"); t.resize((36,36),Image.LANCZOS).save("MenuBarIconTemplate.png")
