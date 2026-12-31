"""Shared allowlist for municipal feeds, historical rows and the database loader."""
import re

ALLOWED = ('招标公告', '采购公告')
OTHER = re.compile(
    r'情况说明|#ggzycsxm#|中标|成交公告|成交结果|候选人|结果公告|结果公示|流标|招标失败|废标|终止|中止|暂停|取消公告|作废|'
    r'澄清|更正|变更公告|公告变更|更改公告|修改公告|补充公告|补遗|延期公告|答疑|撤销|撤回|'
    r'资格预审|资审公告|未入围|最高限价公示|招标计划|采购计划|采购意向|预公告|预公示|'
    r'公示|合同公告|合同备案|合同签订|合同公开|采购需求公告|征求意见|单一来源|招标文件提前|'
    r'挂牌公告|出让公告|开标记录|竞价结果|定标公告|控制价公告'
)

def classify(stage, title):
    t = re.sub(r'\s+', '', title)
    if stage not in ALLOWED or not t or OTHER.search(t):
        return None
    if '采购公告' in t:
        return '采购公告'
    if '招标公告' in t:
        return '招标公告'
    if stage == '采购公告' or re.search(r'(?:磋商|谈判|询价|遴选|比选|征集|竞价|招募)公告', t):
        return None
    # Engineering tender columns often display only the project and lot name.
    return '招标公告'
