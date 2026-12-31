"""Extract explicitly labelled fields. """
from collect import cache,html,json,re,unescape
from functools import lru_cache
from amounts import apply_prices,plain
from collect import ROOT
@lru_cache
def yancheng():
 return {str(x['id']):x.get('content','') for n in ('yc1','ycbuy') for x in json.loads((cache/f'{n}.html').read_text(encoding='utf8'))['content']}
def article(x):
 if x['city']=='盐城' and x['origin']=='市站采集':
  m=re.search(r'\bid=(\d+)',x['url'])
  return yancheng().get(m[1],'') if m else ''
 f=cache/('test'+x['id']+'.html')
 return f.read_text(encoding='utf8') if f.is_file() else ''
def enrich(x):
 t=article(x)
 if not t or len(t)<140:
  apply_prices(x)
  if not x.get('amountText'):x['amountNote']='原文待核实'
  return
 d=html.fromstring(t)
 for node in d.xpath('//script|//style|//noscript'):node.drop_tree()
 full=re.sub(r'\s+','',d.text_content())
 if len(full)<30:
  apply_prices(x)
  return
 if '资格预审文件的获取' in full and ('资格预审公告' in full or '资格预审申请文件的递交' in full):
  return '资格预审'
 key=re.sub(r'\s+|^\[.+?\]|^【.+?】','',x['title']).split('·')[0][:10]
 if plain(key) not in plain(full) and (not x.get('code') or x['code'] not in full):
  if not (x['city']=='盐城' and x['origin']=='市站采集') and not any(v in full for v in ['采购人名称','招标人名称','招标人：','采购人：']):
   apply_prices(x)
   return
 apply_prices(x,d)
 if 'lotAmountYuan' not in x:
  x['amountNote']='未明确预算' if '无明确预算' in full else '按费率报价' if '固定费率' in full else '未查到标段金额'
 if x['origin']=='官方补录':
  path=cache/('test'+x['id']+'.json')
  if path.exists():
   src=json.loads(path.read_text(encoding='utf8'))['url']
   if src!=x['url']:x['amountURL']=src
 x['detailRead']=True
 if '采购' in full:
  m=re.search(r'项目编号[:：]([A-Za-z0-9._-]{7,58})(?![A-Za-z0-9._-])',full)
  if m:
   value=re.sub(r'2\.$','',m[1]) if full[m.end():].startswith('项目名称') else m[1]
   if full[m.end():].startswith('、项目名称') and value.endswith('2'):value=value[:-1]
   if len(value)>=7:x.setdefault('code',value)
  m=re.search(r'采购人信息(?:单位)?(?:名称)?[:：]([\u4e00-\u9fff0-9()（）·]{4,64}?)(?=(?:单位)?地址[:：])',full)
  if m and not re.search('联系|电话|邮编|信息|代理机构|\\d{7,}',m[1]):x.setdefault('owner',m[1])
 for tr in d.xpath('//tr[not(.//tr)]'):
  cells=[re.sub(r'\s+|&&&[^&]{1,26}&&&','',c.text_content()) for c in tr.xpath('./td|./th')]
  for j,c in enumerate(cells):
   if not c or len(c)>175:continue
   pieces=re.split('[：:]',c,1)
   label=re.sub(r'[(（]盖章[)）]','',pieces[0])
   if len(label)>18:continue
   v=(pieces[1] if len(pieces)>1 and pieces[1] else cells[j+1] if j+1<len(cells) else '').strip('：:，,。').replace('成员方：','成员方 ')
   if not v or len(v)>150:continue
   if label in ['采购人名称','采购人','采购单位','建设单位','招标人名称','招标人','建设单位名称','项目业主','发包人名称']:
    if re.search('联系|地址|电话|代理机构|发改|@|\\d{9,}|[:：]|招标文件|招标人名称|盖章|身份证|/|建设单位名称|投标人|中标候选',v):continue
    if re.search('公司|集团|委员会|政府|管理局|办公室|建设局|交通运输局|中心|学校|大学|学院|医院|研究院|合作社|水利局|事务局|银行|设计院|服务站|联社|派出所|中学|小学|分局|公安局|街道办事处|供销社|开发局|分院|教育局|事务所|产业园|服务处|办事处|幼儿园',v):
     x.setdefault('owner',v)
   if label in ['项目编号','采购编号','标段编号','标段(包)编号','标段（包）编号'] and re.fullmatch(r'[A-Za-z0-9._-]{7,58}',v): x.setdefault('code',v)
 if not x.get('owner') and x['stage']=='招标公告':
  m=re.search(r'招标人(?:为|系|[:：])([\u4e00-\u9fff0-9()（）·]{4,46}?(?:有限公司|人民政府|管理委员会|办事处|建设局|水利局|建设中心|大学|中学|交通运输局))(?=[，,。；（(、])',full)
  if m and not re.search('项目|代理人|应当|委托|名称|投标人|代理机构',m[1]):x['owner']=m[1]

# Historical publisher references checked by announcement identity and date.
REVIEWED={
 '92597cf2d6b3f23315469e27':('426.400000','园区教育局采购公告','https://www.sipac.gov.cn/yqjyj/zbxxjzbgg/202612/e3b9c8fc8a374cd1843363e5d8814fb8.shtml'),
 '3396c979d7210be73f110729':('228.637135','苏州市政府采购','https://czju.suzhou.gov.cn/zfcg/html/project/f8d77b2ed6f040b88a2330ffdc5e9f5b.shtml'),
 'ca6f142e801184ed4575eb88':('99.800000','苏州市政府采购','https://czju.suzhou.gov.cn/zfcg/html/project/93ee74ad2c3d49a4b819cf4550f5e311.shtml'),
 '269d0628a9c0991d35d393ed':('109.155117','公告转载 · JSZC-320600-NTWL-C2026-0024','https://jiangsu.jianyu360.cn/jybx/20261126_261125107763442.html')
}
def history_prices(x):
 if x['id'] in REVIEWED:
  # 已核对星湾学校物业服务，校区建设投资是背景信息。
  x.pop('historyTotal',None)
  value,source,url=REVIEWED[x['id']]
  x.update(amountText='预算金额 '+value+'万元',amountVerified=source,amountURL=url,amountRechecked=True)
  apply_prices(x)
  return
 path=ROOT/'cache'/('hist'+x['id']+'.html')
 if x.get('amountText'):
  amt=re.search(r'([\d.]+)万元',x['amountText'])
  if amt:
   prefix='totalInvestment' if x.pop('historyTotal',False) else 'lotAmount'
   x[prefix+'Yuan']=float(amt[1])*10000
   x[prefix+'Kind']=x['amountText'].split()[0]
   x[prefix+'Evidence']=x['amountText']
   if '预算' in x[prefix+'Kind']:x['budgetYuan']=x[prefix+'Yuan']
  for k in ['lotAmountSource','totalInvestmentSource']:
   if k[:-6]+'Yuan' in x:x[k]='历史快照'
  return
 if path.exists():
  doc=html.fromstring(path.read_text(encoding='utf8'))
  for node in doc.xpath('//script|//style|//noscript'):node.drop_tree()
  body=plain(doc.text_content())
  key=plain(re.sub(r'^\\[.+?\\]|^【.+?】','',x['title']))[:15]
  if key and key in body:
   apply_prices(x,doc)
   if x.get('amountText'):
    x['amountURL']=json.loads(path.with_suffix('.json').read_text(encoding='utf8'))['url']
    x['amountRechecked']=True
