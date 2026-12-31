"""Build an independent portable four-category bulletin board."""
from sync import ROOT,save
import os,re,json,collections,hashlib,sys
from datetime import datetime,timezone,timedelta
from urllib.parse import urlsplit
def read(p):return json.loads(p.read_text(encoding='utf-8-sig'))
offline='--snapshot' in sys.argv
batch='snapshot' if offline else read(ROOT/'batch.json')
os.environ['TENDER_RUN']=batch
import cities as city
from lxml import html
from enrich import history_prices
from collect import CITIES
cn=timezone(timedelta(hours=8))
now=datetime.now(cn)
def deadline(text,stage,pub):
    if stage=='采购计划':return ''
    t=re.sub(r'\s+','',text)
    pat=r'(20\d\d)[年./-](\d{1,2})[月./-](\d{1,2})日?(\d{1,2})[:：时](\d{2})'
    for m in re.finditer(pat,t):
        pre=t[max(0,m.start()-52):m.start()]
        post=t[m.end():m.end()+30]
        if not (re.search(r'(?:投标截止|递交截止|提交截止|响应截止|递交.{0,6}的截止|投标文件.{0,5}截止|申请文件.{0,5}截止|响应文件.{0,5}截止|提交.{0,7}文件截止).{0,16}$',pre) or (re.search('并于.{0,8}$',pre) and re.search(r'前(?:提交|递交|上传).{0,6}文件',post))):continue
        if re.search('获取.{0,6}截止|下载截止|报名截止|提问截止',pre[-18:]):continue
        try:dt=datetime(*map(int,m.groups()))
        except ValueError:continue
        if 0<=(dt.date()-datetime.fromisoformat(pub).date()).days<366:return dt.strftime('%Y-%m-%d %H:%M')
    return ''
rows=[];urls={};ids={};names={}
def add(x,source,body='',latest=True):
    title=' '.join(x['title'].split())
    u=x['url'];dt=x['date'];c=x['city'];stage=x['stage']
    if c not in CITIES or not dt or dt>now.date().isoformat() or not title:return
    loc=urlsplit(u)
    if not loc.hostname or loc.username or loc.scheme not in ['https','http'] or not (loc.hostname.endswith('.gov.cn') or loc.hostname in ('www.szzyjy.com.cn','szzyjy.com.cn')):return
    key=loc.hostname.removeprefix('www.')+loc.path+('?'+loc.query if loc.query else '')
    st=city.classify(stage,title)
    if not st:return
    if st=='采购计划' and not re.search('采购意向|采购计划',title):return
    stage=st
    plans=x.get('plans',[])
    energy=[k for k,p in [('光伏','光伏|光储|太阳能|渔光互补'),('储能','储能|光储|抽水蓄能'),('风电','风电|风力发电|驭风'),('充换电','充电|换电|超充|充换电'),('综合能源','新能源(?!大道)|绿电|微电网|氢能|零碳|综合能源|源网荷储')] if re.search(p,title+' '.join(y[0] for y in plans))]
    due=deadline(body,stage,dt)
    if not due and x.get('deadline_at') and stage!='采购计划':
        try:due=datetime.fromisoformat(x['deadline_at']).astimezone(cn).strftime('%Y-%m-%d %H:%M')
        except ValueError:pass
    code=x.get('code') or ''
    district=x.get('district') or ''
    if district in [c+'市',c+'市区','市级','市辖区','市本级'] or re.search(r'[\?�]',district):district=''
    owner=x.get('owner') or ''
    lot=x.get('lotAmountYuan');total=x.get('totalInvestmentYuan')
    r=dict(id=hashlib.sha256(key.encode()).hexdigest()[:20],city=c,district=district,title=title,type=stage,date=dt,url=u,source=source,code=code,owner=owner,lot=lot,kind=x.get('lotAmountKind') or '',total=total,budget=x.get('budgetYuan'),due=due,energy=energy,plans=plans,intent=stage=='采购计划' and '采购意向' in title,proof=x.get('lotAmountEvidence'),proof2=x.get('totalInvestmentEvidence'),latest=latest)
    if stage=='采购计划':
        for field in ('lot','total','budget','proof','proof2','kind'):r[field]=None
    norm=re.sub(r'\s+','',title).replace('（','(').replace('）',')')
    nk=(c,dt,norm)
    uid=re.search(r'([\da-f-]{32,36})\.html?$',loc.path,re.I)
    alt=uid[1] if uid else key
    old=urls.get(key) or ids.get(alt)
    if not old and nk in names:
        prev=names[nk]
        if (not code or not prev['code'] or code==prev['code']) and (not lot or not prev['lot'] or prev['lot']==lot) and (not owner or not prev['owner'] or owner==prev['owner']):old=prev
    if old:
        if old['type']==stage:
            for k in ['owner','due','code','district']:
                if not old[k]:old[k]=r[k]
            for k,keys in [('lot',['lot','kind','proof','budget']),('total',['total','proof2'])]:
                if not old[k] and r[k]:
                    for j in keys:old[j]=r[j]
            if u!=old['url'] and 'other' not in old:old['other']=u
        urls[key]=ids[alt]=old
        return
    urls[key]=ids[alt]=names[nk]=r
    rows.append(r)
files=[] if offline else [ROOT/'cities.json', ROOT/'province.json']
supplement=ROOT.parent/'data/notices.json'
if not offline and supplement.is_file():
    files.append(supplement)
for p in files:
    for x in read(p):
        body=x.get('body','')
        if x.get('id') and not body:
            path=ROOT.parent/'cache'/(batch if p.name=='cities.json' else '')/('test'+x['id']+'.html')
            if path.exists():body=path.read_text('utf8')
        if body and '<' in body:
            d=html.fromstring(body)
            for node in d.xpath('//style|//script'):node.drop_tree()
            body=d.text_content()
        add(x,x['source'],body)
if offline:
    from snapshot import read_snapshot
    ads=read_snapshot(ROOT.parents[1]/'Background-information')
else:
    ads=read(ROOT/'ads.json') if '--ads' in sys.argv else []
for a in ads:
    t=a['title'];st=a['stage'];u=a['source_url']
    if not u or not t or not urlsplit(u).hostname:continue
    if st not in ['招标公告','采购公告','资格预审公告','采购计划','其他']:continue
    if 'd6e01c01-ccb4-4520-bda9-20b6b114b179' in u:st='资格预审公告'
    elif st not in ['资格预审公告','采购计划'] and not re.search('招标公告|采购公告|资格预审公告|资审公告|采购意向|采购计划|资格后审公告',t):continue
    if st=='其他':st='招标公告'
    if re.search('公示|预审结果|采购包[0-9]+$|候选|补充通知',t):continue
    x=dict(city=a['city_name'],district=a['district_name'],title=t,code=a['project_code'],stage=st,url=u,date=a['publish_date'],deadline_at=a['deadline_at'],owner=a['tenderer_name_raw'],id=hashlib.sha256((urlsplit(u).hostname.removeprefix('www.')+urlsplit(u).path).encode()).hexdigest()[:24])
    if not a['is_amount_anomaly']:
        raw=a['amount_raw_text'] or ''
        if a['project_total_yuan']:
            x.update(totalInvestmentYuan=a['project_total_yuan'],totalInvestmentEvidence=raw)
        if a['section_amount_type'] in ('预算','估算','最高限价') and a['section_amount_yuan'] and not re.search('总投资|投资总额|项目投资额',raw):
            x.update(lotAmountYuan=a['section_amount_yuan'],lotAmountKind=a['section_amount_type'],lotAmountEvidence=raw)
            if a['section_amount_type']=='预算':x['budgetYuan']=x['lotAmountYuan']
        if not x.get('lotAmountYuan'):history_prices(x)
    source='江苏省公共资源交易历史快照' if offline else 'Supabase · '+('省市历史快照' if 'snapshot' in a['source_platform'] else '江苏招采情报')
    add(x,source,latest=a['is_latest_stage'])
if '--merge' in sys.argv and not offline and (ROOT/'feed.json').is_file():
    previous=read(ROOT/'feed.json')
    before=len(rows)
    for r in previous:
        key=r['id']
        src=urlsplit(r['url'])
        if src.scheme not in ('https','http') or not src.hostname:
            raise ValueError('历史消息链接异常')
        normalized=src.hostname.removeprefix('www.')+src.path+('?'+src.query if src.query else '')
        uid=re.search(r'([\da-f-]{32,36})\.html?$',src.path,re.I)
        old=urls.get(normalized) or ids.get(uid[1] if uid else normalized)
        if not old:
            title=re.sub(r'\s+','',r['title']).replace('（','(').replace('）',')')
            candidate=names.get((r['city'],r['date'],title))
            if candidate and all(not r.get(k) or not candidate.get(k) or r[k]==candidate[k] for k in ('code','lot','owner')):
                old=candidate
        if old:
            old['id']=key
            if old['type']==r['type']:
                for field in ('owner','code','district','other'):
                    if not old.get(field) and r.get(field):old[field]=r[field]
                for field,fields in [('total',['total','proof2']),('lot',['lot','proof','budget','kind'])]:
                    if not old[field] and r[field]:
                        for f in fields:old[f]=r[f]
                if not old['due'] and r['due']:old['due']=r['due']
        else:
            rows.append(r)
    print('本轮命中',before,'历史合并后',len(rows),'净增加',len(rows)-len(previous))
for r in rows:
    if re.search(r'万元[）)][：:约人民币]*[\d,.]+元',r['proof'] or ''):
        r.update(lot=None,kind='单位冲突待核',budget=None,conflict=True)
    if r['lot'] and r['lot']<1000 and r['kind']=='最高限价':
        r.update(lot=None,kind='限价口径待核',conflict=True)
rows.sort(key=lambda x:(x['date'],bool(x['due']),x['lot'] or 0),reverse=True)
for st in ('招标公告','采购公告','资格预审公告','采购计划'):
    a=[x for x in rows if x['type']==st]
    print(st,len(a),{k:sum(bool(x[k]) for x in a) for k in ('due','total','lot','intent','energy','owner')})
assert len(set(x['id'] for x in rows))==len(rows)
assert all(not re.search('预审结果|未入围|招标计划|中标|成交公告|废标|终止公告|结果公告',x['title']) for x in rows)
assert len(set(x['city'] for x in rows))==13
save('snapshot-feed.json' if offline else 'feed.json',rows)
print('日期',rows[-1]['date'],rows[0]['date'],len(rows))
tpl=ROOT/'board.html'
data=json.dumps(rows,ensure_ascii=False,separators=(',',':')).replace('<',r'\u003c')
template=tpl.read_text('utf8')
assert template.count('__ROWS__')==1
if offline:
    template=template.replace('江苏 13 市公共资源交易平台、江苏政府采购网及 Supabase 历史视图','仓库内江苏省公共资源交易历史快照').replace('汇集市站、省政府采购网、官方补录和 Supabase 历史视图','读取仓库内的历史快照').replace('<option>Supabase</option><option>江苏政府采购网</option><option>市站与补录</option>','<option>江苏省公共资源交易历史快照</option>').replace('数据生成于','离线历史快照 · 看板生成于')
elif '--ads' not in sys.argv and not any(r['source'].startswith('Supabase') for r in rows):
    template=template.replace('及 Supabase 历史视图','').replace('、官方补录和 Supabase 历史视图','及可选补录').replace('<option>Supabase</option>','')
output=ROOT.parent/('snapshot.html' if offline else 'index.html')
output.write_text(template.replace('__BUILT__',now.strftime('%Y-%m-%d %H:%M')).replace('__ROWS__',data),encoding='utf8')
print(output)
