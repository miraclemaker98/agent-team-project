"""Read announcement amounts. Never strip paragraph boundaries before reading prices."""
import re
import unicodedata
from decimal import Decimal
from lxml import html as lh

UNITS={'元':1,'万元':10000,'亿元':100000000}
LABELS=r'预算\(总价\)|预算总金额|项目服务费|预算金额|采购预算(?:金额)?|项目预算(?:金额)?|检测费预算|(?:工程|标段监理|监理|设计|标段)?合同估算价|标段估算价|招标估算价|勘察设计费|设计费估算价|最高投标限价|最高限价|招标控制价|项目估算总投资|项目总投资|计划总投资|工程总投资|总投资额?|立项投资额|项目投资额|投资总额|投资额约'
UNIT=r'亿元|万元|元'
NUM=r'(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?'
PAT=re.compile(r'(?P<label>'+LABELS+r')(?:及最高限价|\(最高限价\)|\(如有\)|\(人民币\))?(?:\((?P<head>'+UNIT+r')\))?')
DIGIT=re.compile(r'(?P<sign>¥:?)?(?P<num>'+NUM+r')(?P<unit>'+UNIT+r')?(?![\d,]?\d|[./]\d|[/／%‰]|每|起/)')
PREFIX=re.compile(r'^(?:为|约为|约|:|人民币|暂定|暂估|限价|不超过|含税|本标段为[一二三四五六七八九十\d]+标段,|[一二三四五六七八九十\d]+标段[^:，。；]{1,8}:)*')
UPPER=re.compile(r'^(?:\(大写\):?)?[零壹贰叁肆伍陆柒捌玖拾佰仟万亿圆元角分整正]+(?:人民币)?(?:\(小写\):?)?\(?')
def plain(s):
 return re.sub(r'\s+|&&&[^&]{1,26}&&&|\u200b','',unicodedata.normalize('NFKC',s))
def blocks(doc):
 # A following section number (e.g. 2.7) must never become part of a price.
 raw=lh.tostring(doc,encoding='unicode',method='html')
 raw=re.sub(r'(?i)<(?:br\b[^>]*|/(?:p|td|th|tr|li|div|h[1-6])\s*)>',r' \n ',raw)
 return [plain(t) for t in lh.fromstring(raw).text_content().split('\n') if t.strip()]
def kind(label):
 if '预算' in label:return '预算金额'
 if '投资' in label:return label.removesuffix('约')
 if label in ('勘察设计费','设计费估算价'):return '设计费估算价'
 return label
def parse_price(label,head,body):
 tail=PREFIX.sub('',body,1)
 if '合同估算价' in label:
  tail=re.sub(r'^(?:投资额|[一二三四五六七八九十]+标段(?=\d)|\([一二三四五六七八九十]+标段[^)]*\):?)','',tail)

 upper=UPPER.match(tail)
 if upper:tail=tail[upper.end():]
 m=DIGIT.match(tail)
 if not m:return
 if upper and not (m['sign'] or m['unit']):return
 unit=m['unit'] or ('元' if m['sign'] else head)
 if not unit:return
 after=tail[m.end():]
 if re.match(r'^(?:/|每|%|‰|万/|元/|万起|至\d|[-~—]\d|[.]\d|[A-Za-z])',after):return
 if not m['unit'] and not m['sign'] and after and after[0] not in '。，,;(、)）：:！!':return
 yuan=Decimal(m['num'].replace(',',''))*UNITS[unit]
 if not (0<yuan<10**12):return
 return (kind(label),yuan,unit,m['num'],m.end()+len(body)-len(tail))
def table_prices(doc):
 for table in doc.xpath('//table'):
  rows=[]
  for tr in table.xpath('./tr|./thead/tr|./tbody/tr|./tfoot/tr|./thead[td or th]|./tbody[td or th]'):
   cells=[plain(c.text_content()) for c in tr.xpath('./td|./th')]
   rows.append(cells)
  for j,row in enumerate(rows):
   for col,cell in enumerate(row):
    if len(cell)>30:continue
    m=PAT.fullmatch(cell.rstrip(':'))
    if not m:continue
    # Vertical key-value pairs, or a value in the same column below its heading.
    if col+1<len(row):
     v=row[col+1]
     p=parse_price(m['label'],m['head'],v)
     if p and len(v)<35:yield p,cell+' '+v,'表格'
    found=[]
    for nxt in rows[j+1:]:
     if len(nxt)!=len(row):break
     v=nxt[col]
     if '预算' in m['label'] and re.fullmatch(NUM+'万',v):v+='元'
     p=parse_price(m['label'],m['head'],v)
     if not p or len(v)>35:break
     found.append((p,cell+' '+v,'表格'))
    if len(found)==1:yield found[0]
def candidates(doc):
 lines=blocks(doc)
 for i,text in enumerate(lines):
  # Join only an empty budget heading to its value, never a numeric line to a section.
  if re.search(r'(?:预算金额|采购预算)[:：]?$',text) and i+1<len(lines):
   text+=lines[i+1]
   if '大写' in lines[i+1] and i+2<len(lines) and '小写' in lines[i+2]:
    text+=lines[i+2]
  elif '预算' in text and text.endswith(('元整','角整','分整')) and i+1<len(lines) and lines[i+1].startswith('(¥'):
   text+=lines[i+1]
  for m in PAT.finditer(text):
   if re.search(r'业绩|承担过|单项|曾承担|已完成|类似工程|不低于|投标人承担|合同总投资|投标保证金|履约保证金',text[max(0,m.start()-42):m.start()]):continue
   body=text[m.end():m.end()+115]
   p=parse_price(m['label'],m['head'],body)
   if p:
    proof=m[0]+body[:p[4]]
    if '(' in proof and proof.count('(')>proof.count(')') and body[p[4]:].startswith(')'):proof+=')'
    yield p,proof,'正文'
 yield from table_prices(doc)
def rank(label):
 if label=='预算金额':return 0
 if '投资' in label:return 4
 if '限价' in label or '控制价' in label:return 2
 if label=='招标估算价':return 3
 return 1
def apply_prices(x,doc=None):
 entries=list(candidates(doc)) if doc is not None else []
 old=plain(x.get('amountText',''))
 m=PAT.search(old)
 if m:
  p=parse_price(m['label'],m['head'],old[m.end():])
  if p:entries.append((p,old,x.get('amountVerified','公告列表或补录')))
 if not entries:return
 entries.sort(key=lambda e:rank(e[0][0]))
 for total,prefix in [(False,'lotAmount'),(True,'totalInvestment')]:
  options=[e for e in entries if ('投资' in e[0][0])==total]
  if not options:continue
  (label,yuan,unit,num,_),proof,src=options[0]
  x[prefix+'Yuan']=float(yuan)
  x[prefix+'Kind']=label
  x[prefix+'Evidence']=proof
  x[prefix+'Source']=src
  if label=='预算金额':x['budgetYuan']=float(yuan)
  if not total or 'lotAmountYuan' not in x:
   x['amountText']=label+' '+num+unit
