const test = require('node:test')
const assert = require('node:assert/strict')
const {runtime,entries,defaults,read,plugin,js} = require('./runtime')
const expected = '{"model":"mock","messages":[{"role":"user","content":"Reply with exactly the word pong."}],"stream":false}'
const plan = JSON.stringify({reply:'ok',actions:[{type:'set_policy',group:'G',policy:'B'},{type:'set_running_model',model:2}]})
const chat = (r,content=plan) => r.invoke('chat',{message:'hello'},{content})

test('Test body identical for empty, nonempty, delimiter and long Message',()=>{
  const r=runtime()
  for (const message of ['', 'hello', '中文,{}"\n&action=apply', 'x'.repeat(7000)]) {
    assert.match(r.invoke('test',{message}).title,/成功/)
    assert.equal(r.requests.at(-1).body,expected)
  }
  console.log('Test body x4:',r.requests[0].body)
})
test('two object-argument entries with disjoint selectors and one local history entry',()=>{
  assert.equal(plugin.match(/^generic /gm).length,3)
  assert.equal(entries.length,2)
  const ops=entries.find(e=>e.includes('ops_action'))
  const chat=entries.find(e=>e.includes('chat_action'))
  assert(!ops.includes('message') && !ops.includes('chat_action'))
  assert(chat.includes('message') && !chat.includes('ops_action'))
  assert(!entries.flat().includes('action'))
  for(const key of entries.flat()) assert(plugin.includes('\n'+key+' = '))
})
test('ops never accesses Message, logs only safe diagnostics',()=>{
  const r=runtime()
  r.run({...defaults,ops_action:'test',get message(){throw Error('read Message')}})
  assert.equal(r.requests[0].body,expected)
  assert.match(r.logs.join(' '),/ops.*test/)
  assert(!r.logs.join('').includes(defaults.api_key))
})
test('ambiguous and unknown actions fail closed',()=>{
  const r=runtime()
  for(const a of [{ops_action:'bad'},{ops_action:'test',chat_action:'chat'},{}])
    r.run({...defaults,...a,message:'hello'})
  assert.equal(r.requests.length,0)
})
test('diagnose GET, selected node, explicit endpoint and timeouts',()=>{
  const r=runtime()
  const result=r.invoke('diagnose',{api_node:'SELECTED',api_base:'https://example.org/custom/chat/completions/'},
    {params:{node:'HK'},data:'{"data":[{"id":"mock"}]}'})
  assert.match(result.content,/列表中：是/)
  const req=r.requests[0]
  assert.equal(req.method,'GET'); assert.equal(req.url,'https://example.org/custom/models')
  assert.equal(req.node,'HK'); assert.equal(req.timeout,30000); assert.equal(req.body,undefined)
  r.invoke('test',{api_timeout:'15',api_node:'AUTO'})
  assert.equal(r.requests[1].timeout,15000); assert.equal(r.requests[1].node,undefined)
})
test('HTTP settings, custom auth, custom headers and no auth',()=>{
  const r=runtime()
  r.invoke('test',{api_auth:'api-key',api_headers:'{"X-Org":"team"}',api_alpn:'h2'})
  const a=r.requests[0]
  assert.equal(a.alpn,'h2'); assert.equal(a.headers['api-key'],defaults.api_key)
  assert.equal(a.headers.Authorization,undefined); assert.equal(a.headers['X-Org'],'team')
  assert.equal(a['auto-redirect'],false); assert.equal(a.insecure,false)
  r.invoke('test',{api_auth:'none'})
  assert.equal(r.requests[1].headers.Authorization,undefined)
  r.invoke('test')
  assert.equal(r.requests[2].headers.Authorization,'Bearer '+defaults.api_key)
  assert.equal(r.requests[2].alpn,'h1')
})
test('reject malformed URLs, header injection and conflicting auth',()=>{
  const r=runtime()
  for (const a of [{api_base:'https://a@b'}, {api_base:'https://x/?token=x'}, {api_base:'https://x:abc'},
    {api_headers:'bad'}, {api_headers:'{"Host":"other"}'}, {api_headers:'{"authorization":"other"}'},
    {api_key:'key\r\nX: 1'}, {api_auth:'bad name'}]) r.invoke('test',a)
  assert.equal(r.requests.length,0)
})
test('network failures, HTTP classifications, no retry or duplicate done',()=>{
  const r=runtime()
  for(const [opts,re] of [[{error:'timed out'},/超时/],[{throw:true},/失败/],[{status:302},/重定向/],
    [{status:401},/授权/],[{status:404},/路径/],[{status:429},/额度/],[{status:503},/上游/]]) {
    const n=r.requests.length
    assert.match(r.invoke('test',{}, {...opts,repeat:true}).content,re)
    assert.equal(r.requests.length,n+1)
  }
})
test('malformed JSON and truncated completions never create plans',()=>{
  const r=runtime()
  for(const opts of [{data:'html'},{data:'{}'},{content:'not json'},{content:plan,reason:'length'}]){
    r.invoke('chat',{message:'hello'},opts)
    assert(!r.store.loon_ai_assistant_pending_v1)
  }
})
test('secrets excluded from prompt, history, output, clipboard and logs',()=>{
  const r=runtime()
  const secret='secret-123 token=token987 header-secret'
  const args={message:secret,api_headers:'{"X-Auth":"header-secret"}'}
  const out=r.invoke('chat',args,{content:JSON.stringify({reply:secret,config_edits:[{section:'Rule',text:secret}]})})
  const err=r.invoke('test',args,{data:secret,status:403})
  const bad=r.invoke('chat',args,{data:secret})
  assert.doesNotMatch(JSON.stringify([r.requests.map(q=>q.body),r.logs,r.store,r.notifications,out,err,bad]),/secret-123|token987|header-secret/)
})
test('multi-turn history bounded and clearable',()=>{
  const r=runtime()
  for(let i=0;i<10;i++) chat(r,'{"reply":"hi"}')
  assert.equal(JSON.parse(r.requests[1].body).messages.length,4)
  assert.equal(JSON.parse(r.store.loon_ai_assistant_history_v1).length,16)
  r.invoke('clear_history'); assert(!r.store.loon_ai_assistant_history_v1)
})
test('explicit apply only, no replay, discard and expiry',()=>{
  const r=runtime(); chat(r); assert.deepEqual(r.changes,[])
  r.invoke('apply'); r.invoke('apply'); assert.deepEqual(r.changes,['B',2])
  chat(r); r.invoke('discard'); assert(!r.store.loon_ai_assistant_pending_v1)
  chat(r); const key='loon_ai_assistant_pending_v1'
  r.store[key]=JSON.stringify({...JSON.parse(r.store[key]),created_at:1})
  assert.match(r.invoke('apply').content,/过期|超过/)
})
test('untrusted action or stale plan cannot execute',()=>{
  const r=runtime(); chat(r); chat(r,'{"actions":[{"type":"eval"}]}')
  r.invoke('apply'); assert.deepEqual(r.changes,[])
})
test('rollback on false and exception',()=>{
  for(const throws of [false,true]){
    const r=runtime(); chat(r)
    r.config.setRunningModel=()=>{if(throws)throw Error('failed');return false}
    assert.match(r.invoke('apply').content,/回滚/)
    assert.deepEqual(r.changes,['B','A'])
  }
})
test('distribution mirrors match',()=>{
  assert.equal(read('Loon-AI-Assistant.lpx'),plugin)
  assert.equal(read('loon-ai-assistant.txt'),js)
})
test('sensitive summary, pasted config and provider errors do not leak',()=>{
  const r=runtime()
  r.config.getConfig=()=>JSON.stringify({all_buildin_nodes:[{password:'opaque'}],global_proxy:'secret-123'})
  const args={message:'[Proxy]\nName = http, host, 8080, alice, pass123\n[Rule]\nDOMAIN,a.com,DIRECT'}
  const out=r.invoke('chat',args,{content:'{"reply":"Bearer private-token"}'})
  const err=r.invoke('diagnose',{}, {error:'opaque',data:'opaque'})
  assert.doesNotMatch(JSON.stringify([out,err,r.requests.map(q=>q.body),r.store,r.logs]),/opaque|secret-123|pass123|private-token/)
})
test('invalid plans and mode coercion rejected, no injected config sections',()=>{
  for(const plan of [{actions:[{type:'set_running_model',model:null}]},
    {config_edits:[{section:'Rule',text:'[Script]\ngeneric script-path=a'}]}]){
    const r=runtime(); chat(r,JSON.stringify(plan))
    assert(!r.store.loon_ai_assistant_pending_v1); assert.equal(r.notifications.length,0)
  }
})
test('clipboard suggestions do not mutate configuration',()=>{
  const r=runtime()
  chat(r,JSON.stringify({config_edits:[{section:'Rule',text:'DOMAIN,a.com,DIRECT'}]}))
  assert.equal(r.notifications[0][3].clipboard,'[Rule]\nDOMAIN,a.com,DIRECT')
  assert.deepEqual(r.changes,[])
})
test('storage failure cannot falsely confirm deletion or allow replay',()=>{
  const r=runtime();chat(r)
  assert.match(r.invoke('discard',{}, {failWrite:true}).content,/失败/)
  r.invoke('apply',{}, {failWrite:true})
  assert.deepEqual(r.changes,[])
})
test('route without selected node and malformed diagnostic JSON',()=>{
  const r=runtime()
  r.invoke('test',{api_node:'SELECTED'});assert.equal(r.requests.length,0)
  assert.match(r.invoke('diagnose',{}, {data:'<html>'}).title,/失败/)
})
test('short header values do not corrupt model JSON fields',()=>{
  const r=runtime()
  r.invoke('chat',{api_headers:'{"X-Flag":"1"}',message:'hello'},
    {content:'{"reply":"ok","actions":[{"type":"set_running_model","model":1}]}'})
  assert.equal(JSON.parse(r.store.loon_ai_assistant_pending_v1).actions[0].model,1)
})
test('endpoint forms and request defaults, no authentication over plaintext',()=>{
  for (const [base,path] of [['https://example.org/','/v1'],['https://example.org/v1/','/v1'],
    ['https://example.org/v2/chat/completions','/v2']]){
    const r=runtime();r.invoke('test',{api_base:base})
    assert.equal(r.requests[0].url,'https://example.org'+path+'/chat/completions')
    assert.equal(r.requests[0].timeout,90000)
  }
  const r=runtime();r.invoke('test',{api_base:'http://example.org'})
  assert.equal(r.requests.length,0)
  r.invoke('test',{api_base:'http://example.org',api_key:''})
  assert.equal(r.requests.length,1)
})
test('disabled chat and missing target perform no operations',()=>{
  const r=runtime()
  r.invoke('chat',{chat_action:'off',message:'test'});assert.equal(r.requests.length,0)
  chat(r)
  r.config.getSubPolicies=(_,cb)=>cb('["A"]')
  r.invoke('apply')
  assert.deepEqual(r.changes,[])
})
test('all operations isolated at manifest boundary and script URL pinned',()=>{
  const generic=plugin.split('\n').filter(line=>line.startsWith('generic '))
  const urls=generic.map(line=>line.match(/script-path=([^,]+)/)[1])
  assert.equal(new Set(urls).size,1)
  assert.match(urls[0],/@[0-9a-f]{40}\/loon\/loon-ai-assistant\.js$/)
  assert(plugin.includes('v'+js.match(/var VERSION = "([^"]+)"/)[1]))
  for(const action of ['diagnose','test','apply','discard','clear_history']){
    const r=runtime()
    r.invoke(action,{message:'sentinel'})
    assert.match(r.logs[0],/messageBound=false/)
    assert(!JSON.stringify([r.logs,r.requests]).includes('sentinel'))
  }
})
test('async callbacks complete exactly once',()=>{
  const source = require('node:vm')
  let done=0, send
  source.runInNewContext(js,{$argument:{...defaults,ops_action:'test'},
    $httpClient:{post:(options,cb)=>{send=cb}},$done:()=>done++})
  assert.equal(done,0)
  send(null,{status:200},'{"choices":[{"message":{"content":"pong"}}]}')
  send('late')
  assert.equal(done,1)
})

test('inspect reports structure and group counts locally, with no credentials or names',()=>{
  assert.match(plugin,/^ops_action = select,.*"inspect"/m)
  const r=runtime()
  r.store.loon_ai_assistant_pending_v1='unchanged'
  r.config.getConfig=()=>JSON.stringify({running_model:1,all_policy_groups:['privateGroup'],
    rules:['privateRule'],dns:{server:'privateServer'},enabled:false,unknown:null,
    api_key:'privateToken','https://private.url':'privateData'})
  r.config.getSelectedPolicy=()=> 'privateB'
  r.config.getSubPolicies=(_,cb)=>cb('["privateA","privateB"]')
  const out=r.invoke('inspect',{api_headers:'bad',api_key:'',model:'',api_base:''})
  for(const part of ['分流模式','rules: array(1)','dns: object(1)','enabled: boolean','unknown: null','组 1：2 项，已选第 2 项'])
    assert(out.content.includes(part),part)
  assert.doesNotMatch(JSON.stringify([out,r.logs,r.notifications]),/private|secret-123/)
  assert.deepEqual([r.requests,r.changes],[[],[]])
  assert.equal(r.notifications.length,1)
  const [,,hint,attachment,delay]=r.notifications[0]
  assert.equal(delay,undefined)
  assert.doesNotMatch(out.content,/5 秒|主屏幕/)
  assert.match(hint,/复制.*报告/)
  assert.match(out.content,/点击.*通知/)
  assert.equal(attachment.clipboard,out.content.slice(out.content.indexOf('getConfig')))
  assert.doesNotMatch(hint,/getConfig|rules|已选/)
  assert.deepEqual(r.store,{loon_ai_assistant_pending_v1:'unchanged'})
})
test('inspect distinguishes API failure, empty object, and per-group failure',()=>{
  const r=runtime()
  for(const value of ['not JSON','null','[]','']){
    r.config.getConfig=()=>value
    assert.match(r.run({ops_action:'inspect'}).content,/读取失败/)
  }
  r.config.getConfig=()=> '{}'
  assert.match(r.run({ops_action:'inspect'}).content,/0 个字段/)
  r.config.getConfig=()=> '{"all_policy_groups":["A","B","C"]}'
  r.config.getSelectedPolicy=()=>{throw Error('sensitive')}
  r.config.getSubPolicies=(g,cb)=>{
    if(g==='A') throw Error('sensitive')
    cb(g==='B'?'bad':'[]')
    cb('["late"]')
  }
  const out=r.invoke('inspect')
  assert.match(out.content,/组 1：读取失败.*组 2：读取失败.*组 3：0 项/s)
  assert.doesNotMatch(out.content,/sensitive|late/)
})
test('inspect handles missing and late callbacks without double completion',()=>{
  const results=[], callbacks=[]
  let timer
  require('node:vm').runInNewContext(js,{$argument:{ops_action:'inspect'},
    $config:{getConfig:()=>'{"all_policy_groups":["G","H"]}',getSubPolicies:(_,cb)=>callbacks.push(cb)},
    setTimeout:cb=>{timer=cb},$done:r=>results.push(r)})
  assert.equal(results.length,0)
  callbacks[0]('["A"]')
  timer()
  callbacks[1]('["late"]')
  assert.equal(results.length,1)
  assert.match(results[0].content,/组 1：1 项.*超时/s)
})
test('inspect keeps the report visible if notification posting fails',()=>{
  for (const notify of [undefined,{post(){throw Error('denied')}}]){
    const results=[]
    require('node:vm').runInNewContext(js,{$argument:{ops_action:'inspect'},
      $config:{getConfig:()=>'{"rules":[]}'},$notification:notify,$done:r=>results.push(r)})
    assert.equal(results.length,1)
    assert.match(results[0].content,/通知不可用|通知调用失败/)
    assert.doesNotMatch(results[0].content,/主屏幕/)
    assert.match(results[0].content,/rules: array\(0\)/)
  }
})

function policyFixture() {
  const r=runtime()
  const names=Array.from({length:12},(_,i)=>'Node-'+(i+1))
  r.config.getConfig=()=>JSON.stringify({all_buildin_nodes:names,all_policy_groups:['Route'],
    policy_select:{Route:'Node-2',Other:'outside-only-marker',Old:'retired'},ssid:'wifi-secret',
    final:'Route',global_proxy:'Route',running_model:1,mitm_h2_enable:true})
  r.config.getSelectedPolicy=()=> 'Node-12'
  r.config.getSubPolicies=(_,cb)=>cb(JSON.stringify(names.slice(0,11)))
  return r
}
function summaryOf(req) {
  const text=JSON.parse(req.body).messages.at(-1).content
  return JSON.parse(text.split('\n')[1])
}
test('one group, eleven options, selected outside list, three mappings',()=>{
  const r=policyFixture()
  const report=r.invoke('inspect').content
  assert.match(report,/11 项，已选项不在列表中/)
  assert.match(report,/getSelectedPolicy.*内置节点/)
  assert.match(report,/policy_select.*第 2 项.*不一致/)
  assert.match(report,/仅映射.*2 项/)
  assert.match(report,/R…e/)
  assert.doesNotMatch(JSON.stringify(r.notifications),/Node-|wifi-secret|Route|retired|outside-only-marker/)
  assert.equal(r.requests.length,0)
  chat(r,'{"reply":"ok"}')
  const s=summaryOf(r.requests[0])
  assert.equal(s.sub_policies.Route.length,11)
  assert.equal(s.sub_policies.Route[10],'Node-11')
  assert.equal(s.policy_select.Route,'Node-2')
  assert.equal(s.selected_policies.Route,'Node-12')
  assert.doesNotMatch(r.requests[0].body,/wifi-secret|retired|outside-only-marker/)
})
test('near matches are diagnostic only and mixed option types are not serialized',()=>{
  const r=runtime()
  r.config.getSelectedPolicy=()=> ' A '
  r.config.getSubPolicies=(_,cb)=>cb(JSON.stringify(['A',{name:'hidden-object'},'https://host/hidden-link','B','token=hidden-key']))
  const out=r.invoke('inspect')
  assert.match(out.content,/空白.*第 1 项/)
  assert.match(out.content,/object/)
  chat(r)
  assert.deepEqual(summaryOf(r.requests[0]).sub_policies.G,['A','B'])
  assert.doesNotMatch(JSON.stringify([r.requests[0].body,out,r.notifications]),/hidden-object|hidden-link|hidden-key/)
  r.invoke('apply')
  assert.deepEqual(r.changes,[])
})
test('chat waits for group callbacks and sends only one request after timeout',()=>{
  const calls=[],requests=[],results=[]
  let timer
  require('node:vm').runInNewContext(js,{$argument:{...defaults,chat_action:'chat',message:'hello'},
    $config:{getConfig:()=>'{"all_policy_groups":["G","H"]}',getSubPolicies:(_,cb)=>calls.push(cb)},
    setTimeout:cb=>{timer=cb},$httpClient:{post:(o,cb)=>{requests.push(o);cb('offline')}},
    $done:r=>results.push(r)})
  assert.equal(requests.length,0)
  calls[0]('["A"]'); calls[0]('["duplicate"]'); timer(); calls[1]('["late"]')
  assert.equal(requests.length,1); assert.equal(results.length,1)
  const s=summaryOf(requests[0])
  assert.deepEqual(s.sub_policies.G,['A'])
  assert.equal(s.sub_policies.H,undefined)
  assert.equal(s.policy_issues.H,'timeout')
})
test('reject conflicting mapping, unknown target and changed selection after confirmation preview',()=>{
  const r=runtime()
  r.config.getConfig=()=>JSON.stringify({all_policy_groups:['G'],policy_select:{G:'B'},running_model:1})
  chat(r); assert(!r.store.loon_ai_assistant_pending_v1)
  r.config.getConfig=()=>JSON.stringify({all_policy_groups:['G'],running_model:1})
  chat(r,plan.replace('"B"','"Invalid"'));assert(!r.store.loon_ai_assistant_pending_v1)
  chat(r);assert(r.store.loon_ai_assistant_pending_v1)
  r.config.getSubPolicies=(_,cb)=>cb('["A","B","C"]')
  r.config.getSelectedPolicy=()=> 'C'
  r.invoke('apply'); assert.deepEqual(r.changes,[])
})
test('only an exact validated target can be applied, even if mapping changes',()=>{
  const r=runtime()
  chat(r);assert(r.store.loon_ai_assistant_pending_v1)
  r.config.getConfig=()=>JSON.stringify({all_policy_groups:['G'],policy_select:{G:'B'},running_model:1})
  r.invoke('apply');assert.deepEqual(r.changes,[])
})
test('selection stays exact when model supplies a padded name',()=>{
  const r=runtime()
  chat(r,plan.replace('"B"','" B "'))
  r.invoke('apply')
  assert.deepEqual(r.changes,[])
})
test('chat excludes private links, SSID aliases, raw proxy definitions and credential labels',()=>{
  const r=runtime()
  r.config.getConfig=()=>JSON.stringify({all_policy_groups:['G'],running_model:1,ssid:'home-wifi',policy_select:{G:'A'}})
  r.config.getSubPolicies=(_,cb)=>cb(JSON.stringify(['A','B','home-wifi','https://example.org/sub','Node = socks5, host, 99, user, secret','password=secret','secret-123']))
  chat(r)
  assert.deepEqual(summaryOf(r.requests[0]).sub_policies.G,['A','B'])
  assert.equal(r.changes.length,0)
  r.invoke('apply');assert.deepEqual(r.changes,['B',2])
})

test('11 object policies use the field matching both selection sources, with no object payloads',()=>{
  for(const key of ['name','policyName','node_name','tag']){
    const r=policyFixture()
    r.config.getSelectedPolicy=()=> 'Node-2'
    const options=Array.from({length:11},(_,i)=>({[key]:'Node-'+(i+1),server:'private-host',password:'private-password',type:'proxy'}))
    r.config.getSubPolicies=(_,cb)=>cb(JSON.stringify(options))
    const report=r.invoke('inspect')
    assert.match(report.content,/11 项，已选第 2 项/)
    assert(report.content.includes('名称字段：'+key))
    assert.doesNotMatch(report.content,/列表外|Node-/)
    chat(r,JSON.stringify({actions:[{type:'set_policy',group:'Route',policy:'Node-11'}]}))
    assert.equal(summaryOf(r.requests[0]).sub_policies.Route.length,11)
    assert.doesNotMatch(JSON.stringify([r.requests[0].body,r.notifications,r.logs,r.store]),/private-host|private-password/)
    assert.deepEqual(r.changes,[])
    r.invoke('apply'); assert.deepEqual(r.changes,['Node-11'])
  }
})
test('unknown or ambiguous policy fields are reported without guessing or exposing values',()=>{
  for(const opts of [[{server:'A',unusual:'private-value'},{server:'B'}],
    [{name:'A',tag:'A'},{name:'B',tag:'C'}],[{name:'other'},{name:'B'}]]){
    const r=runtime()
    r.config.getSubPolicies=(_,cb)=>cb(JSON.stringify(opts))
    const report=r.invoke('inspect')
    assert.match(report.content,/名称字段未确认/)
    assert.doesNotMatch(report.content,/已选项不在列表中|列表外|private-value/)
    assert(report.content.includes(Object.keys(opts[0])[0]+':string'))
    chat(r);assert.deepEqual(summaryOf(r.requests[0]).sub_policies.G,[])
    assert(!r.store.loon_ai_assistant_pending_v1)
  }
})
test('object target disappearing or duplicated before apply blocks mutation',()=>{
  for(const after of [[{name:'A'}],[{name:'A'},{name:'B'},{name:'B'}]]){
    const r=runtime()
    r.config.getSubPolicies=(_,cb)=>cb('[{"name":"A"},{"name":"B"}]')
    chat(r);assert(r.store.loon_ai_assistant_pending_v1)
    r.config.getSubPolicies=(_,cb)=>cb(JSON.stringify(after))
    r.invoke('apply'); assert.deepEqual(r.changes,[])
  }
})

test('chat popup copies the whole sanitized answer immediately without exposing text on lock screen',()=>{
  const r=runtime()
  const reply='第一行\n第二行 secret-123'
  const out=chat(r,JSON.stringify({reply,notes:['确认细节']}))
  assert.match(out.content,/第一行\n第二行/)
  assert.match(out.content,/点击.*通知/)
  assert.doesNotMatch(out.content,/本次没有生成|secret-123/)
  assert.equal(r.notifications.length,1)
  const [title,subtitle,hint,attachment,delay]=r.notifications[0]
  assert.equal(delay,undefined)
  assert.doesNotMatch([title,subtitle,hint].join(''),/第一行|secret-123/)
  assert.match(attachment.clipboard,/第一行\n第二行.*已隐藏[\s\S]*确认细节/)
  assert.doesNotMatch(attachment.clipboard,/点击.*通知|secret-123/)
})
test('config and complete reply have separate clipboard actions, confirmation stays manual',()=>{
  const r=runtime()
  const out=chat(r,JSON.stringify({...JSON.parse(plan),config_edits:[{section:'Rule',text:'DOMAIN,a.com,DIRECT'}]}))
  assert.equal(r.notifications.length,2)
  assert.equal(r.notifications[0][3].clipboard,'[Rule]\nDOMAIN,a.com,DIRECT')
  assert.match(r.notifications[1][3].clipboard,/ok[\s\S]*切换策略组[\s\S]*DOMAIN,a.com,DIRECT/)
  assert.match(out.content,/apply/)
  assert.equal(out.content.split('apply').length,2)
  assert.deepEqual(r.changes,[])
})
test('recent conversation opens locally, newest first, copying only latest reply',()=>{
  const r=runtime()
  assert.match(plugin,/argument="history".*tag=最近对话/)
  assert.match(r.run('history').content,/暂无/)
  chat(r,'{"reply":"first"}');chat(r,'{"reply":"second"}')
  const before=JSON.stringify(r.store)
  const out=r.run('history')
  assert(out.content.indexOf('second')>=0 && out.content.indexOf('second')<out.content.indexOf('first'))
  assert.doesNotMatch(out.content,/config_edits|"reply":/)
  assert.equal(r.notifications.at(-1)[3].clipboard,'second')
  assert.equal(JSON.stringify(r.store),before); assert.equal(r.requests.length,2)
  r.invoke('clear_history'); assert.match(r.run('history').content,/暂无/)
})
test('quick questions ignore Message and cannot stage edits or overwrite pending actions',()=>{
  for (const mode of ['节点清单','策略检查']){
    const r=runtime()
    chat(r)
    const before=r.store.loon_ai_assistant_pending_v1
    const out=r.run({...defaults,chat_action:mode,get message(){throw Error('read Message')}},{content:plan})
    assert.equal(r.requests.length,2)
    assert.match(JSON.parse(r.requests[1].body).messages.at(-1).content,/只读/)
    assert.equal(r.store.loon_ai_assistant_pending_v1,before)
    assert.doesNotMatch(out.content,/apply/)
    assert.deepEqual(r.changes,[])
  }
})
test('chat notification failure keeps popup and never resends a request',()=>{
  const results=[]
  let sends=0
  require('node:vm').runInNewContext(js,{$argument:{...defaults,chat_action:'chat',message:'hi'},
    $notification:{post(){throw Error('denied')}},
    $persistentStore:{read:()=>null,write:()=>true},
    $httpClient:{post:(_,cb)=>{sends++;cb(null,{status:200},JSON.stringify({choices:[{message:{content:'{"reply":"visible"}'}}]}))}},
    $done:r=>results.push(r)})
  assert.equal(results.length,1); assert.equal(sends,1)
  assert.match(results[0].content,/通知调用失败/); assert.match(results[0].content,/visible/)
})
test('history labels old actions as historical and retains a readable long-answer preview',()=>{
  const r=runtime()
  chat(r); r.invoke('discard')
  const past=r.run('history')
  assert.doesNotMatch(past.content,/待确认的可执行操作|apply/)
  assert.match(past.content,/切换策略组/)
  const long='长回复'.repeat(3000)
  chat(r,JSON.stringify({reply:long}))
  assert.equal(r.notifications.at(-1)[3].clipboard,long)
  assert.match(r.run('history').content,/长回复.*已截断/)
})
test('plain reply is copyable and cannot be mistaken for an executable plan',()=>{
  const r=runtime()
  const out=chat(r,'plain text')
  assert.equal(r.notifications[0][3].clipboard,'plain text')
  assert.match(out.content,/未创建/)
  assert(!r.store.loon_ai_assistant_pending_v1)
})
