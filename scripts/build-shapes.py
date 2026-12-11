# Builds assets/shapes.json (country outlines for the picture games) from assets/map.json.
# [[alpha2, svg path, width, height], ...] — only the main land of each country, simplified.
import json,os,pycountry
here=os.path.dirname(os.path.abspath(__file__));M=json.load(open(os.path.join(here,'..','assets','map.json')))
PICK='SA EG LB SY JO IQ KW QA BH AE OM YE PS MA DZ TN LY SD SO MR TR IR FR DE IT ES PT GB IE NO SE FI DK NL BE CH AT PL GR UA RU CN JP KR IN PK AF ID MY TH VN PH BR AR CL MX US CA AU NZ ZA NG ET KE MG CU IS HR CZ HU RO BG RS NP BD LK KZ MN CO PE VE'.split()
def area(p):
    a=0
    for i in range(0,len(p)-2,2):
        x1,y1,x2,y2=p[i],p[i+1],p[(i+2)%len(p)],p[(i+3)%len(p)];a+=x1*y2-x2*y1
    return abs(a)/2
out=[]
for k,v in M.items():
    try:c=pycountry.countries.get(numeric=str(k).zfill(3))
    except Exception:c=None
    if not c or c.alpha_2 not in PICK:continue
    polys=[p for p in v['p'] if len(p)>=6];
    if not polys:continue
    big=max(polys,key=area);ba=area(big);bx=[min(big[0::2]),min(big[1::2]),max(big[0::2]),max(big[1::2])];span=max(bx[2]-bx[0],bx[3]-bx[1])
    near=lambda p:min(p[0::2])<bx[2]+span*.6 and max(p[0::2])>bx[0]-span*.6 and min(p[1::2])<bx[3]+span*.6 and max(p[1::2])>bx[1]-span*.6
    keep=[p for p in polys if area(p)>=ba*.04 and near(p)]   # main land and nearby big islands, not far territories
    xs=[x for p in keep for x in p[0::2]];ys=[y for p in keep for y in p[1::2]]
    x0,y0,w,h=min(xs),min(ys),max(xs)-min(xs),max(ys)-min(ys);s=200/max(w,h)
    d=''
    for p in keep:
        pts=list(zip(p[0::2],p[1::2]));step=max(1,len(pts)//160);pts=pts[::step]
        d+='M'+' '.join('%d %d'%(round((x-x0)*s),round((y0+h-y)*s)) for x,y in pts)+'Z'
    out.append([c.alpha_2,d,round(w*s),round(h*s)])
json.dump(out,open(os.path.join(here,'..','assets','shapes.json'),'w'),separators=(',',':'))
print(len(out),'countries',sorted(set(PICK)-set(x[0] for x in out)))
