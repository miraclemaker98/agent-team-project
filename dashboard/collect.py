from pathlib import Path
import json, re, sys, time, urllib.request as req, urllib.parse as parse, concurrent.futures as cf
from datetime import datetime, timezone, timedelta
from html import unescape
from lxml import html
CITIES='南京 苏州 南通 无锡 常州 徐州 扬州 盐城 镇江 泰州 淮安 连云港 宿迁'.split()
links=['https://njggzy.nanjing.gov.cn/','https://www.szzyjy.com.cn/','https://ggzyjy.nantong.gov.cn/','https://ggzyjy.wuxi.gov.cn/','https://ggzy.changzhou.gov.cn/','https://ggzy.zwb.xz.gov.cn/','http://ggzyjyzx.yangzhou.gov.cn/','https://ycggzy.jszwfw.gov.cn/','https://ggzy.zhenjiang.gov.cn/','http://ggzy.taizhou.gov.cn/','https://ggzy.huaian.gov.cn/','https://ggzy.lyg.gov.cn/','http://ggzy.xzspj.suqian.gov.cn/']
ROOT=Path(__file__).resolve().parent
import os
cache=ROOT/'cache'/os.environ.get('TENDER_RUN','')
cache.mkdir(exist_ok=True,parents=True)
def get(url,key,payload=None,referer=None,retry=True):
 path=cache/(key+'.html')
 if path.exists():return path.read_text(encoding='utf8')
 try:
  hdr={'User-Agent':'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36','Referer':referer or url}
  if isinstance(payload,dict):
   hdr['Content-Type']='application/json;charset=UTF-8'
   payload=json.dumps(payload,ensure_ascii=False).encode()
  with req.urlopen(req.Request(url,headers=hdr,data=payload),timeout=14) as response:
   raw=response.read(3000000)
   try:txt=raw.decode('utf-8-sig')
   except UnicodeError: txt=raw.decode('gb18030','replace')
   path.write_text(txt,encoding='utf8')
   path.with_suffix('.json').write_text(json.dumps(dict(time=datetime.now(timezone(timedelta(hours=8))).isoformat(timespec="seconds"),url=response.geturl()),ensure_ascii=False),encoding='utf8')
   return txt
 except Exception as e:
  if (retry and os.environ.get('BOARD_PARTIAL')=='1' and
      isinstance(e,(OSError,TimeoutError)) and getattr(e,'code',None) in (None,502,503,504)):
   time.sleep(3)
   return get(url,key,payload,referer,False)
  print(key,str(e)[:150],flush=True)
  return ''
STAGES=['采购公告','招标公告']
targets={
 1:['/jyxx/003004/003004002/tradeInfo.html','/jyxx/003001/003001001/tradeInfo.html'],
 2:['/jyxx/003002/003002001/003002001004/tradeInfo.html','/jyxx/003001/003001001/tradeInfo.html'],
 4:['/jyzx/001004/tradeInfonew.html?category=001004','/jyzx/001001/tradeInfonew.html?category=001001'],
 5:['/jyxx/003004/003004002/list.html','/jyxx/003001/003001001/list.html'],
 6:['/jyxx/zfcg/cggg/index.html','/jyxx/fjsz/zbgg/index.html'],
 11:['/lygweb/jyxx/001004/001004001/tradeInfo.html','/lygweb/jyxx/001001/001001001/tradeInfo.html']}
codes={9:['001004002','001001001'],10:['001004001','001001001'],12:['001004002','001001001']}
def key(i,n):
 return 'buy'+str(i) if not n else ('s4_0' if i==4 else f'p{i}_1')
def dynamic(i,n):
  k=f'd{i}_buy' if not n else f'd{i}_1'
  body=None
  if i in codes:
   u='/inteligentsearch/rest/esinteligentsearch/getFullTextDataNew'
   body=dict(pn=0,rn=15,wd='',sdt='',edt='',fields='title',cnum='002' if i==12 else '001',sort='{"showdate":"0"}' if i==12 else '{"webdate":"0"}',ssort='title',cl=200,terminal='',condition=[dict(fieldName='categorynum',equal=codes[i][n],isLike=True,likeType=2)],highlights='title',noParticiple='1',isBusiness='1')
   if i==9: body.update(esdsid="1",wd=" ")
  elif i==6:
   tag=html.fromstring(get('',key(i,n))).xpath('//script[@querydata]')[0]
   args=json.loads(tag.get('querydata').replace("'",'"'))
   u=tag.get('url')+'?'+parse.urlencode(args,quote_via=parse.quote)

  body_ref=links[i]
  content=get(parse.urljoin(links[i],u),k,body,body_ref)
  if not content: raise RuntimeError(k+' 列表为空')
  time.sleep(.85)

njpages=['/njweb/zfcg/067001/067001001/moreinfozfcg.html','/njweb/fjsz/068001/068001002/moreinfo.html']
wx=['53061,36908,36910,36911,36912,36913,36914,36918,53065,53069,64594','53051']
zjcodes=['001002002','001001002']
def more(i,n):
 if i==4:
  d=html.fromstring(get('',key(i,n)))
  for a in d.xpath('//a[starts-with(@onclick,"tzjydetail")]'):
   val,guid=re.findall("'([^']+)'",a.get('onclick'))[:2]
   if val[:9]!=['001004002','001001001'][n]:continue
   date=a.xpath('ancestor::tr[1]/td[last()]')[0].text_content().strip().replace('-','')
   u='/jyzx/'+val[:6]+'/'+val[:9]+'/'+(val+'/' if n else '')+date+'/'+guid+'.html'
   txt=get(parse.urljoin(links[i],u),'cz'+guid)
   print(i,val,a.get('title') in txt,flush=True)
   time.sleep(.7)
  return
 else:
  body=None
  if i==0:u=njpages[n]
  elif i==3:
   u='/info_open/searchPublicResource'
   body=parse.urlencode(dict(chanId=wx[n],jyly='',pageIndex=1,pageSize=20)).encode()
  elif i==8:
   u='/inteligentsearch/rest/inteligentSearch/getFullTextData'
   body=dict(pn=0,rn=20,wd=None,sdt='',edt='',fields='title',cnum='001',sort='{"infodatepx":"0"}',ssort='title',cl=200,terminal='',condition=[dict(fieldName='categorynum',equal=zjcodes[n],isLike=True,likeType=2)],time=None,highlights='title',noParticiple='1',isBusiness='1')
  txt=get(parse.urljoin(links[i],u),(f'b{i}_1' if n else f'b{i}_buy'),body,links[i])
  print(i,n,len(txt),txt[:62],flush=True)
  time.sleep(.8)
def yc(n):
  tag=str(n)
  t=get(links[7]+'cums/home/notice/noticePage','yc1' if n else 'ycbuy',dict(size=15,current=1,classCode='transactionInfo-1' if n else 'transactionInfo-4',minTag=tag,type='transactionInfo',areaCode='',keyword=''),links[7])
  if t:print(n,len(json.loads(t)['content']),flush=True)
  time.sleep(.85)
def zj(n):
  f=cache/('b8_1.html' if n else 'b8_buy.html')
  if not f.exists():return
  for r in json.loads(f.read_text(encoding='utf8'))['result']['records']:
   guid=r['infoid'][0]
   if not re.fullmatch('[a-zA-Z0-9-]+',guid):continue
   u='services/ZNJSWebService/getDetailPath?infoID='+guid+'&response=application/json'
   t=get(links[8]+u,'zj'+guid)
   if t and not json.loads(t).get('return'):print('未解析',guid,flush=True)
   if not t:break
   time.sleep(.55)


def sz_bids():
 from hashlib import sha256
 for r in json.loads((ROOT/'suzhou.json').read_text(encoding='utf8')):
  u=parse.urlsplit(r['url'])
  if u.hostname!='www.szzyjy.com.cn' or u.scheme!='https':continue
  k=sha256((u.hostname.removeprefix('www.')+u.path).encode()).hexdigest()[:24]
  get(r['url'],'test'+k)
  time.sleep(1.1)

def read_city(i,stages=None):
 for n in (stages or ([0] if '--purchase' in sys.argv else [0,1])):
  if i in targets:
   if not get(parse.urljoin(links[i],targets[i][n]),key(i,n)):raise RuntimeError(CITIES[i]+STAGES[n])
   time.sleep(.8)
  if i==1 and n and (ROOT/'suzhou.json').exists():sz_bids()
  if i==1 and not n:
   get(links[i]+'jyxx/003034/003034001/tradeInfo.html','szother')
  if i in [0,3,4,8]:more(i,n)
  if i==8:zj(n)
  if i==7:yc(n)
  if i in [6,9,10,12]:dynamic(i,n)
 print(CITIES[i],'栏目请求结束',flush=True)
if __name__=='__main__':
 if '--suzhou' in sys.argv:sz_bids();sys.exit()
 with cf.ThreadPoolExecutor(5) as pool:list(pool.map(read_city,range(13)))
