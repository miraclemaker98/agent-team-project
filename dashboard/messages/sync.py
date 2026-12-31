"""Read-only synchronization from the same ADS view used by data-overview.html."""
from pathlib import Path
import urllib.request as ur, gzip, re, sys, time, json, os
from concurrent.futures import ThreadPoolExecutor
from collections import Counter
ROOT=Path(__file__).resolve().parent
def save(name,rows):
    p=ROOT/name
    tmp=p.with_suffix('.partial')
    tmp.write_text(json.dumps(rows,ensure_ascii=False,separators=(',',':')),encoding='utf8')
    tmp.replace(p)
def sync():
    url=os.environ.get('SUPABASE_URL','').rstrip('/')
    key=os.environ.get('SUPABASE_PUBLISHABLE_KEY','')
    if not re.fullmatch(r'https://[a-z0-9-]+\.supabase\.co',url):
        raise ValueError('请配置项目对应的 SUPABASE_URL')
    if not re.fullmatch(r'sb_publishable_[\w-]+',key):
        raise ValueError('请配置公开的 SUPABASE_PUBLISHABLE_KEY')
    select='notice_id,city_name,district_name,title,project_code,stage,is_latest_stage,section_amount_yuan,section_amount_type,project_total_yuan,amount_raw_text,is_amount_anomaly,tenderer_name_raw,energy_tags,publish_date,deadline_at,source_platform,source_url,last_sync_at'
    def get(i):
        req=ur.Request(url+'/rest/v1/v_dashboard_notices?select='+select+'&order=notice_id.asc', headers={'apikey':key,'Authorization':'Bearer '+key,'Accept-Profile':'ads','Prefer':'count=exact','Range':f'{i}-{i+999}','Accept-Encoding':'gzip'})
        for j in range(3):
            try:
                with ur.urlopen(req,timeout=45) as r:
                    buf=r.read()
                    if r.headers.get('Content-Encoding')=='gzip': buf=gzip.decompress(buf)
                    records=json.loads(buf)
                    print(i,len(records),flush=True)
                    return records,int(r.headers['Content-Range'].split('/')[1])
            except Exception:
                if j==2: raise
                time.sleep(1+j)
    a,n=get(0)
    with ThreadPoolExecutor(3) as pool:
        for part,total in pool.map(get,range(len(a),n,1000)):
            assert total==n
            a.extend(part)
    assert n==len(a)==len({r['notice_id'] for r in a}) and n>0
    print(Counter(x['stage'] for x in a),Counter(x['source_platform'] for x in a))
    save('ads.json',a)
if __name__=='__main__':sync()
