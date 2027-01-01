"""Read 13 municipal listing samples. Keep prior two-stage releases untouched."""
import os,sys,re,json,time,hashlib
from pathlib import Path
from datetime import datetime
from urllib.parse import urljoin,urlsplit
from concurrent.futures import ThreadPoolExecutor
from sync import save
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
os.environ.setdefault('TENDER_RUN','messages_'+datetime.now().strftime('%Y%m%d_%H%M%S'))
os.environ['TENDER_STAGE']='1'
import collect as c,build as b
from notice_scope import classify as old
from enrich import enrich,article
from amounts import apply_prices
def classify(stage,title):
    t=re.sub(r'\s+','',title)
    if re.search(r'结果|中标|更正|流标|失败公告|成交|废标|变更|终止|暂停|中止|澄清|补遗|答疑|延期|撤销|撤回|作废|更改公告|修改公告|未入围|候选|取消公告|补充公告|招标计划|#ggzycsxm#|合同公告|预公示|意见征集|预公告|提前公示|单一来源|竞租|招租|转让公告|交易公告|拍卖公告|挂牌|出让公告|定标|开标|预审文件下载|招标文件公示|采购需求公示|公告变动',t):return
    if re.search('采购计划(?:公告|公示|公开|$)|采购意向(?:公告|公示|公开|$)',t) or stage=='采购计划':return '采购计划'
    if re.search('资格预审公告|资审公告|招标公告[（(]资格预审',t) or stage=='资格预审公告':return '资格预审公告'
    if '资格预审' in t:return
    if '采购公告' in t:return '采购公告'
    if '招标公告' in t:return '招标公告'
    return old(stage,title)
def listing(i,n):
    if i==0 and not n:
        for li in b.doc('b0_buy').xpath('//li[@onclick]'):
            vals=[b.compact(v.text_content()) for v in li.xpath('.//p')]
            dest=re.search(r"window.open\('([^']+)'",li.get('onclick'))
            if dest and len(vals)>=4:yield 'b0_buy',vals[1],vals[-1],dest[1],{'code':vals[0]}
    else:yield from b.part(i,n)
def municipal(i):
    if '--cached' not in sys.argv:
        for stages in ([[0],[1]] if os.environ.get('BOARD_PARTIAL')=='1' else [None]):
            try:c.read_city(i,stages)
            except Exception as e:print(c.CITIES[i],e)
    rows=[]
    for n,stage in enumerate(c.STAGES):
        try:
            for k,title,dt,path,extra in listing(i,n):
                if not title or not classify(stage,title):continue
                u=urljoin(c.links[i],path)
                if urlsplit(u).hostname!=urlsplit(c.links[i]).hostname:continue
                x=b.normalize(dict(city=c.CITIES[i],stage=stage,title=b.compact(title),date=dt,url=u,origin='市站采集',source=c.CITIES[i]+'市公共资源交易平台',observedAt=b.meta(k)['time'],**extra))
                if not x:continue
                f='test'+x['id']
                for folder in (c.cache,c.ROOT/'cache'):
                    if (folder/(f+'.html')).exists():
                        if folder!=c.cache and i!=7:
                            (c.cache/(f+'.html')).write_bytes((folder/(f+'.html')).read_bytes())
                        break
                if i!=7 and not (c.cache/(f+'.html')).exists():
                    c.get(u,f)
                    time.sleep(1)
                reason=enrich(x)
                if reason=='资格预审':
                    x['stage']='资格预审公告'
                    apply_prices(x,c.html.fromstring(article(x)))
                elif reason:continue
                x['body']=article(x) if i==7 else ''
                rows.append(x)
        except Exception as e:print('栏目异常',c.CITIES[i],stage,str(e)[:120],flush=True)
    print(c.CITIES[i],len(rows),flush=True)
    return rows
if __name__=='__main__':
    b.classify=classify
    with ThreadPoolExecutor(5) as pool:rows=sum(pool.map(municipal,range(13)),[])
    if len({x['city'] for x in rows})!=13 and os.environ.get('BOARD_PARTIAL')!='1':raise RuntimeError('市站数据不完整，保留上一版')
    save('cities.json',rows)
    save('batch.json',c.cache.name)
