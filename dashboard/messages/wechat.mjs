// Personal ClawBot only. No agent, no inbound command execution.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { pathToFileURL } from 'node:url';

async function run() {
  const state = process.env.OPENCLAW_STATE_DIR || process.env.CLAWDBOT_STATE_DIR || path.join(os.homedir(), '.openclaw');
  const root = path.join(state, 'openclaw-weixin');
  const read = p => JSON.parse(fs.readFileSync(p, 'utf8'));
  const accounts = read(path.join(root, 'accounts.json'));
  if (accounts.length !== 1) throw Error('account');
  const account = accounts[0];
  const auth = read(path.join(root, 'accounts', account + '.json'));
  if (!auth.userId || !auth.token || new URL(auth.baseUrl || 'https://ilinkai.weixin.qq.com').origin !== 'https://ilinkai.weixin.qq.com') throw Error('login');
  const projects = path.join(state, 'npm', 'projects');
  const dirs = fs.readdirSync(projects).filter(n=>n.startsWith('tencent-weixin-openclaw-weixin-'));
  if (dirs.length !== 1) throw Error('plugin');
  const load = name => import(pathToFileURL(path.join(projects, dirs[0], 'node_modules/@tencent-weixin/openclaw-weixin/dist/src', name)).href);
  const {getUpdates} = await load('api/api.js');
  const {sendMessageWeixin} = await load('messaging/send.js');
  const {restoreContextTokens, setContextToken, getContextToken} = await load('messaging/inbound.js');
  restoreContextTokens(account);
  const opts = {token:auth.token,baseUrl:'https://ilinkai.weixin.qq.com',accountId:account};
  const binding = process.argv.includes('--bind');
  const request = binding ? null : JSON.parse(fs.readFileSync(0,'utf8'));
  if (!binding && (request.account!==account || request.target!==auth.userId)) throw Error('recipient');
  const cursor = path.join(root,account+'.board-cursor');
  let buf = fs.existsSync(cursor) ? fs.readFileSync(cursor,'utf8') : '';
  const deadline = Date.now() + (binding ? 300000 : 5000);
  let received = false;
  console.log('READY');
  do {
    const update = await getUpdates({...opts,timeoutMs:binding?30000:4500,get_updates_buf:buf});
    if (update.ret || update.errcode) throw Error('poll');
    for (const msg of update.msgs || []) {
      if (msg.from_user_id === auth.userId && msg.context_token) {
        setContextToken(account,auth.userId,msg.context_token);
        received = true;
      }
    }
    if (update.get_updates_buf) fs.writeFileSync(cursor,buf=update.get_updates_buf);
    if (!binding || received) break;
  } while(Date.now()<deadline);
  const contextToken = getContextToken(account,auth.userId);
  if (!contextToken || (binding && !received)) throw Error('no context');
  await sendMessageWeixin({to:auth.userId, text:binding?'江苏招采看板｜微信推送测试。今后有新增公告时将发送摘要。':request.text,opts:{...opts,contextToken}});
  console.log('SENT');
}
run().catch(err=>{
  console.error('WeChat:',err.code || err.message.match(/sendMessage ret=-?\d+|^no context$|^login$|^recipient$|^plugin$|^poll$/)?.[0] || err.name);
  process.exitCode=1;
});
