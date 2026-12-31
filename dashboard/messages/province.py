"""Public city and county lists, with procurement intent lines kept separate."""
import re,json,time,sys,urllib.request as ur
from lxml import html
from sync import save,ROOT
sys.path.insert(0,str(ROOT.parent))
from amounts import apply_prices
url='http://www.ccgp-jiangsu.gov.cn/'
def query(path,data=None):
    req=ur.Request(url+path,data=data,headers={'User-Agent':'Mozilla/5.0','Referer':url})
    with ur.urlopen(req,timeout=18) as r:return json.load(r)
def collect():
    rows=[]
    for kind in ['cgyx','cggg','zgys']:
        for area in ['3','4']:
            time.sleep(.6)
            z=query('jscms/js_lmapi/api/getArticeData/lists/'+kind+'_'+area)
            if not z.get('result'):
                print(kind,area,'未取得有效列表')
                continue
            for a in z['result']:
                if not re.fullmatch(r'[a-zA-Z0-9-]+',a['id']):continue
                city=(a['zoneName'] if area=='3' else a['pZoneName']).removesuffix('市')
                x=dict(city=city,district=a['zoneName'] if area=='4' else '',title=a['title'],owner=a.get('buyerName'),code=a.get('projNumber'),date=a['publishDate'][:10],url=url+'jiangsu/js_cggg/details.html?gglb='+a['ggCode']+'&ggid='+a['id'],source='江苏政府采购网',stage={'cgyx':'采购计划','cggg':'采购公告','zgys':'资格预审公告'}[kind],body=a.get('summary') or '')
                try:
                    time.sleep(.7)
                    d=query('pss/jsp/relevantCgggGetById.jsp',('ggid='+a['id']).encode())['data']
                    if d['id']!=a['id']:raise ValueError('id')
                    doc=html.fromstring(d['content'])
                    x['body']=' '.join(doc.text_content().split())[:2000]
                    if kind=='cgyx':
                        lines=[]
                        for tr in doc.xpath('//tr'):
                            t=[''.join(td.text_content().split()) for td in tr.xpath('./th|./td')]
                            if len(t)>=5 and t[0].isdigit() and t[1]:
                                amount=t[3].replace(',','')
                                lines.append([t[1],round(float(amount)*10000,2) if re.fullmatch(r'\d+(?:\.\d+)?',amount) else None,t[4]])
                        x['plans']=lines
                    else:apply_prices(x,doc)
                except Exception as e:print('detail',a['title'][:15],str(e)[:65])
                rows.append(x)
    if not any(x.get('plans') for x in rows):raise RuntimeError('无采购意向明细，保留旧批次')
    save('province.json',rows)
    print(len(rows),sum(len(x.get('plans',[])) for x in rows))
if __name__=='__main__':collect()
