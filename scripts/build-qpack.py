# Builds assets/qpack.json from the question Excel (No, category, value 200/400/600, prompt, answer, promptEn, answerEn, …).
# Keeps every medium (400) question and adds easy (200) and hard (600) ones so each category is 70% medium, 20% easy, 10% hard.
# Usage: python3 scripts/build-qpack.py questions.xlsx
import openpyxl,re,random,json,collections,unicodedata
random.seed(7)
wb=openpyxl.load_workbook(__import__('sys').argv[1],read_only=True);ws=wb.active
rows=[r for r in list(ws.iter_rows(values_only=True))[1:]]
S=lambda x:re.sub(r'\s+',' ',re.sub('[\u200e\u200f\u202a-\u202e\u2066-\u2069]','',str(x if x is not None else ''))).strip()
POINT=re.compile(r'(هذا|هذه|هذي|هاذا|الصورة|بالصورة|الظاهر|الظاهرة|المعروض|this|these|pictured|shown|image|photo|logo below)',re.I)
items=[]
for r in rows:
    no,cat,val,q,a,qe,ae=r[0],S(r[1]),r[2],S(r[3]),S(r[4]),S(r[5]),S(r[6])
    if not q or not a or not cat: continue
    if r[8] and POINT.search(q): continue          # needs a picture we don't have
    if POINT.search(q) and re.search(r'(الشعار|العلم|الخريطة|الصورة|اللاعب|الشخص|الشخصية)',q): continue
    items.append(dict(no=no,cat=cat,d={200:1,400:2,600:3}.get(val,2),q=q,a=a,qe=qe,ae=ae))
print('usable',len(items),collections.Counter(i['d'] for i in items))
by=collections.defaultdict(list)
for i in items: by[i['cat']].append(i)
def norm(x): x=x.lower();x=re.sub('[أإآ]','ا',x);x=x.replace('ة','ه').replace('ى','ي');x=re.sub(r'[ً-ْ]','',x);return re.sub(r'[^\w]','',x)
STOP=set('ما من هو هي في أي التي الذي هل كم عن على إلى الى ماذا اسم كان كانت the of in what who which is was a an to'.split())
tok=lambda q:[w for w in re.findall(r'\w+',norm(q) and q.lower()) if w not in STOP and len(w)>2]
latin=lambda x:bool(re.search('[A-Za-z]',x)) and not re.search('[؀-ۿ]',x)
NUM=re.compile(r'^-?\d+([.,]\d+)?$')
def nums(a,ae):
    v=float(a.replace(',','.'));isint=v==int(v);v=int(v) if isint else v
    out=set()
    if isint and 1000<=v<=2100: spread=[1,2,3,4,5,6,8,10,12,15]
    elif isint: spread=[1,2,3,4,5] if v<20 else [max(1,round(v*f)) for f in (.05,.1,.15,.2,.25,.3)]
    else: spread=[round(v*f,2) for f in (.1,.2,.3,.5)]
    while len(out)<3:
        s=random.choice(spread)*random.choice([-1,1]);w=v+s
        if w!=v and (w>=0 or v<0) and not (isint and 1000<=v<=2026 and w>2026): out.add(w)
    o=[str(x) for x in out];return o,o
def opts(i):
    a=i['a']
    if NUM.match(a): return nums(a,i['ae'])
    m=re.match(r'^(\d+)\s+(.+)$',a)
    if m:
        o,_=nums(m.group(1),'');me=re.match(r'^(\d+)\s+(.+)$',i['ae'] or '')
        return [x+' '+m.group(2) for x in o],[x+' '+me.group(2) for x in o] if me else [x+' '+m.group(2) for x in o]
    if norm(a) in ('نعم','لا','صح','خطا','صحيح','خاطئ'):
        m={'نعم':'لا','لا':'نعم','صح':'خطأ','خطا':'صح','صحيح':'خاطئ','خاطئ':'صحيح'};x=m.get(norm(a),'لا')
        return [x],[{'لا':'No','نعم':'Yes','خطأ':'False','صح':'True','خاطئ':'False','صحيح':'True'}.get(x,x)]
    pool=[j for j in by[i['cat']] if norm(j['a'])!=norm(a) and not NUM.match(j['a']) and norm(j['a']) not in norm(a) and norm(a) not in norm(j['a'])]
    pool=[j for j in pool if latin(j['a'])==latin(a)] or pool
    wc=len(a.split());qt=set(tok(i['q']));q2=' '.join(i['q'].split()[:2]);last=a.split()[-1] if wc>1 else None
    def sc(j):
        jt=set(tok(j['q']));jac=len(qt&jt)/max(1,len(qt|jt))
        return -(3*(' '.join(j['q'].split()[:2])==q2)+2*(last is not None and j['a'].split()[-1]==last)+4*jac)+0.15*abs(len(j['a'].split())-wc)+0.02*abs(len(j['a'])-len(a))+random.random()*0.3
    pool.sort(key=sc)
    cand=pool[:6];random.shuffle(cand);seen=set();out=[]
    for j in cand:
        k=norm(j['a'])
        if k in seen: continue
        seen.add(k);out.append(j)
        if len(out)==3:break
    return [j['a'] for j in out],[j['ae'] or j['a'] for j in out]
# 70% medium / 20% easy / 10% hard in every category
chosen=[]
for cat,L in by.items():
    E=[i for i in L if i['d']==1];M=[i for i in L if i['d']==2];H=[i for i in L if i['d']==3]
    for x in (E,M,H):random.shuffle(x)
    nM=len(M);nE=min(len(E),round(nM*2/7));nH=min(len(H),round(nM/7))
    if nM==0: continue
    chosen+=M+E[:nE]+H[:nH]
print('chosen',len(chosen),collections.Counter(i['d'] for i in chosen),'cats',len(set(i['cat'] for i in chosen)))
out=[];bad=0
for i in chosen:
    w,we=opts(i)
    if len(w)<1: bad+=1;continue
    d={'q':i['q'],'a':[i['a']]+w,'t':30 if i['d']==3 else 20,'x2':i['d']==3,'lv':i['d'],'alt':[]}
    if i['qe']: d['en']={'q':i['qe'],'a':[i['ae'] or i['a']]+we}
    out.append({'id':'xr%d'%i['no'],'kind':'quiz','cat':i['cat'],'data':d})
print('rows',len(out),'skipped',bad)
js=json.dumps(out,ensure_ascii=False);print('MB',len(js.encode())/1e6)
json.dump(out,open('/tmp/qpack-rows.json','w'),ensure_ascii=False)
for r in random.sample(out,6):print(r['cat'],r['data']['lv'],r['data']['q'],r['data']['a'],r['data'].get('en',{}).get('a'))

pack=[[r['id'],r['cat'],r['data']['lv'],r['data']['q'],r['data']['a']]+([r['data']['en']['q'],r['data']['en']['a']] if r['data'].get('en') else []) for r in out]
js=json.dumps(pack,ensure_ascii=False,separators=(',',':'))
open(__import__('os').path.join(__import__('os').path.dirname(__file__),'..','assets','qpack.json'),'w').write(js);print('pack MB',len(js.encode())/1e6)
