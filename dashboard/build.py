"""Parse municipal listings and normalize their identifiers and regions."""
from collect import CITIES, STAGES, links, ROOT, cache, targets, njpages, codes, key, wx, zjcodes
from datetime import date
from urllib.parse import urljoin,urlsplit
from lxml import html
from enrich import enrich,history_prices
import json, re, hashlib, collections, sys
import os
OUT=cache if os.getenv('TENDER_STAGE') else ROOT/'data'
OUT.mkdir(exist_ok=True)
def read(key):
 return (cache/(key+'.html')).read_text(encoding='utf8')
def obj(key):
 return json.loads(read(key))
def doc(key):
 return html.fromstring(read(key))
def compact(s):
 return ' '.join((s or '').split())
def meta(key):
 return json.loads((cache/(key+'.json')).read_text(encoding='utf8'))
def part(i,n):
 if i==1 and n and (ROOT/'suzhou.json').exists():
  for r in json.loads((ROOT/'suzhou.json').read_text(encoding='utf8')):
   k='test'+normalize(r)['id']
   if (cache/(k+'.html')).is_file() and r['title'][:12] in read(k):
    yield k,r['title'],r['date'],r['url'],{'district':r['district'],'listingSource':'历史链接经市站原文复核'}
 if i==0:
  k='b0_1' if n else 'b0_buy'
  for li in doc(k).xpath('//li[@onclick]'):
   dest=re.search(r"window.open\('([^']+)'",li.get('onclick'))
   vals=[compact(v.text_content()) for v in li.xpath('.//p')]
   if not dest or not vals:continue
   if len(vals)!=5:continue
   x={'code':vals[0]}
   if re.fullmatch('[0-9.,]+',vals[3]):
    x['amountText']=('合同估算价 ' if n else '采购预算 ')+vals[3]+' 万元'
   yield k,(' · '.join(vals[1:3]) if n else vals[1]),vals[-1],dest.group(1),x
 elif i in (1,2,5,11):
  for k in ([key(i,n),'szother'] if i==1 and not n else [key(i,n)]):
   for a in doc(k).xpath('//a[@href]'):
    dest=a.get('href')
    if not re.search(r'/(?:20\d\d/\d\d/\d\d|20\d{6})/',dest):continue
    parent=a.xpath('ancestor::*[self::li or self::tr][1]')
    if not parent:continue
    row=parent[0]
    vals=[compact(v.text_content()) for v in row.xpath('./td')]
    dt=re.search(r'20\d\d-\d\d-\d\d',vals[-1] if vals else row.text_content())
    if not dt: continue
    x={}
    if i in [1,2] and len(vals)>2:x['district']=vals[-2]
    if i==11 and len(vals)>2 and vals[-2].isdigit():x['areaCode']=vals[-2]
    if not n and not dest.startswith('/'.join(targets[i][n].split('/')[:-1])+'/' if k!='szother' else '/jyxx/003034/003034001/'):continue
    yield k,a.get('title') or a.text_content(),dt.group(),dest,x
 elif i==3:
  k='b3_1' if n else 'b3_buy'
  for r in obj(k)['data']['data']:
   if str(r['chanid']) not in wx[n].split(','):continue
   x={'district':r.get('jyly')}
   match=re.match(r'\[([A-Z0-9-]+)\]',r['title'])
   if match:x['code']=match.group(1)
   yield k,r['title'],r['writeTime'][:10],r['url'].replace('http://ggzyjy.wuxi.gov.cn','https://ggzyjy.wuxi.gov.cn'),x
 elif i==4:
  for a in doc(key(i,n)).xpath('//a[starts-with(@onclick,"tzjydetail")]'):
   val,guid=re.findall("'([^']+)'",a.get('onclick'))[:2]
   if val[:9]!=['001004002','001001001'][n]:continue
   k='cz'+guid
   if not (cache/(k+'.html')).exists() or a.get('title') not in read(k):continue
   dt=compact(a.xpath('ancestor::tr[1]/td[last()]')[0].text_content())
   yield k,a.get('title'),dt,meta(k)['url'],{}
 elif i==6:
  k='d6_1' if n else 'd6_buy'
  for li in html.fromstring(obj(k)['data']['html']).xpath('//li[./a[@href]]'):
   a=li.xpath('./a')[0]
   yield k, re.sub(r'\s*20\d\d\.\d{1,2}\.\d{1,2}\s*$','',a.text_content()),li.xpath('string(./span)').strip(),a.get('href'),{}
 elif i==7:
  k='yc1' if n else 'ycbuy'
  for r in obj(k)['content']:
   if str(r['minTag'])!=str(n):continue
   yield k,r['title'],r['publishTime'][:10],r.get('linkUrl') or '/detail?id='+str(r['id'])+'&type=1',dict(areaCode=r.get('areaCode'),category=r['typeName'])
 elif i==8:
  k='b8_1' if n else 'b8_buy'
  for r in obj(k)['result']['records']:
   if not r['categorynum'].startswith(zjcodes[n]):continue
   pref='zj'+r['infoid'][0]
   if not (cache/(pref+'.html')).exists():continue
   path=obj(pref).get('return')
   if path:yield k,r['title'],r['webdate'][:10],path,dict(district=r.get('zhuanzai'),category=r['categoryname2'])
 elif i in codes:
  k=f'd{i}_1' if n else f'd{i}_buy'
  for r in obj(k)['result']['records']:
   if r['categorynum']!=codes[i][n]:continue
   yield k,r['title'],r['webdate'][:10],r['linkurl'],dict(district=r.get('xiaquname'),category=r.get('categoryname'))

review=collections.Counter()
from notice_scope import classify
areas=json.loads((ROOT/'areas.json').read_text(encoding='utf8'))
def normalize(r):
 r={k:compact(v) if isinstance(v,str) else v for k,v in r.items() if v}
 r['title']=re.sub(r'^(\[新\]|【机管】)\s*','',r['title'])
 url=urlsplit(r['url'])
 if url.scheme not in ('https','http') or not url.hostname or url.username or not (url.hostname.endswith('.gov.cn') or url.hostname in ('www.szzyjy.com.cn','szzyjy.com.cn')):raise ValueError(r['url'])
 if not (r['title'] and r['city'] in CITIES and r['stage'] in STAGES and date.fromisoformat(r['date'])<=date.today()): raise ValueError(r)
 category=classify(r['stage'],r['title'])
 if not category:
  review['非目标公告或类别不明确']+=1
  return
 r['stage']=r['category']=category
 key=url.hostname.removeprefix('www.')+url.path+('?'+url.query if url.query else '')
 r['id']=hashlib.sha256(key.encode()).hexdigest()[:24]
 r['energy']=[tag for tag,pattern in [('光伏','光伏|光储|太阳能|渔光互补'),('风电','风电|风力发电|驭风'),('储能','储能|储电|光储|抽水蓄能'),('充换电','充电|充换电|换电|超充|光储充'),('综合能源','新能源|综合能源|微电网|零碳|低碳园区|源网荷储|绿电|氢能')] if re.search(pattern,r['title'])]
 if '新能源大道' in r['title'] and r['energy']==['综合能源']:r['energy']=[]
 if re.search(r'[?§�°]',r.get('district','')):r.pop('district')
 if r.get('district') in ('市辖区',r['city']+'市',r['city']+'市区',r['city']+'市中心'):
  r['originalRegion']=r.pop('district')
 if not r.get('district'):
  hits=[x for x in areas.get(r['city'],[]) if x in r['title']]
  if len(hits)==1:r.update(district=hits[0],districtSource='标题匹配')
 return r
