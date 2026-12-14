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
  r.config.setSelectPolicy('Route','Node-12')
  r.changes.length=0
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
  const getConfig=r.config.getConfig
  r.config.getConfig=()=>JSON.stringify({...JSON.parse(getConfig()),ssid:'home-wifi',policy_select:{G:r.config.getSelectedPolicy('G')}})
  r.config.getSubPolicies=(_,cb)=>cb(JSON.stringify(['A','B','home-wifi','https://example.org/sub','Node = socks5, host, 99, user, secret','password=secret','secret-123']))
  chat(r)
  assert.deepEqual(summaryOf(r.requests[0]).sub_policies.G,['A','B'])
  assert.equal(r.changes.length,0)
  r.invoke('apply');assert.deepEqual(r.changes,['B',2])
})

test('11 object policies use the field matching both selection sources, with no object payloads',()=>{
  for(const key of ['name','policyName','node_name','tag']){
    const r=policyFixture()
    r.config.setSelectPolicy('Route','Node-2')
    r.changes.length=0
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
    assert.match(r.invoke('apply').content,/核验通过/); assert.deepEqual(r.changes,['Node-11'])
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

const source='[Rule]\nDOMAIN,one.example,DIRECT\nDOMAIN,two.example,G\nFINAL,DIRECT'
function preview(r,edits,original=source,extra={}) {
  return r.invoke('chat',{chat_action:'规则生成',config_source:original,message:'按要求调整'},
    {content:JSON.stringify({reply:'建议如下',config_edits:edits,...extra})})
}
const rule=(text,operation='append',before='')=>({section:'Rule',text,operation,before})
test('local config analysis needs no credentials, detects duplicates, conflicts and format errors',()=>{
  const r=runtime()
  const out=r.invoke('chat',{chat_action:'配置分析',api_headers:'bad',api_key:'',model:'',
    config_source:source+'\nDOMAIN, ONE.EXAMPLE, DIRECT\nDOMAIN,one.example,G\nDOMAIN,wrong\n[Host]\na.com = 127.0.0.1'})
  assert.match(out.content,/重复.*2/)
  assert.match(out.content,/冲突.*2/)
  assert.match(out.content,/7.*格式/)
  assert.match(out.content,/Host/)
  assert.deepEqual([r.requests,r.store,r.changes],[[],{},[]])
  assert.match(r.notifications[0][3].clipboard,/冲突/)
})
test('diff is derived from exact original lines, copied result preserves order and FINAL',()=>{
  const r=runtime()
  const out=preview(r,[rule('DOMAIN,one.example,G','replace','DOMAIN,one.example,DIRECT'),
    rule('','delete','DOMAIN,two.example,G'),rule('DOMAIN-SUFFIX,three.example,G')],source.replace(/\n/g,'\r\n'))
  assert.match(out.content,/- DOMAIN,one.example,DIRECT\n\+ DOMAIN,one.example,G/)
  assert.match(out.content,/- DOMAIN,two.example,G/)
  assert.match(out.content,/\+ DOMAIN-SUFFIX,three.example,G/)
  assert.equal(r.notifications[0][3].clipboard,'[Rule]\nDOMAIN,one.example,G\nDOMAIN-SUFFIX,three.example,G\nFINAL,DIRECT')
  assert.match(r.requests[0].body,/one.example/)
  assert.deepEqual([r.changes,r.store],[[],{}])
})
test('only unique exact original lines can be replaced or deleted',()=>{
  for(const [before,original] of [['DOMAIN,unknown.example,G',source],['DOMAIN,two.example,G',source+'\nDOMAIN,two.example,G'],
    ['DOMAIN,two.example,G',''],['DOMAIN, TWO.EXAMPLE,G',source]]){
    const r=runtime()
    const out=preview(r,[rule('','delete',before)],original)
    assert.match(out.content,/原文|原始/)
    assert.equal(r.notifications.length,0)
    assert.deepEqual(r.store,{})
  }
})
test('unsafe or conflicting generated changes fail closed without partial copy or actions',()=>{
  for(const edit of [rule('DOMAIN,one.example,G'),rule('DOMAIN,one.example,DIRECT'),rule('DOMAIN,bad'),
    rule('IP-CIDR,999.0.0.1/44,G'),rule('FINAL,G'),rule('[Script]\nfoo'),rule('DOMAIN,example.org,G','replace','FINAL,DIRECT'),
    {section:'Script',text:'alert(1)'}]){
    const r=runtime()
    const out=preview(r,[rule('DOMAIN,other.example,G'),edit])
    assert.match(out.content,/未生成/)
    assert.deepEqual([r.changes,r.notifications,r.store],[[],[],{}])
  }
})
test('generation ignores execution requests, preserves pending plan and excludes private source',()=>{
  const r=runtime()
  r.store.loon_ai_assistant_pending_v1='unchanged'
  const raw='[Proxy]\nname = secret-host\n[Remote Proxy]\nsub = https://host/private-path\n[General]\napi-key = secret-key\n'+source
  const out=preview(r,[rule('DOMAIN,safe.example,G')],raw,{actions:[{type:'set_running_model',model:0}]})
  assert.equal(r.requests.length,1)
  assert.doesNotMatch(JSON.stringify([r.requests[0].body,r.logs,out,r.notifications]),/secret-host|private-path|secret-key|apply/)
  assert.deepEqual(r.store,{loon_ai_assistant_pending_v1:'unchanged'})
  assert.deepEqual(r.changes,[])
})
test('generation without source labels new fragment and never claims an existing baseline',()=>{
  const r=runtime()
  const out=preview(r,[rule('DOMAIN,new.example,G')],'')
  assert.match(out.content,/未提供原文/)
  assert.equal(r.notifications[0][3].clipboard,'[Rule]\nDOMAIN,new.example,G')
})
test('ordinary chat, test and shortcuts never read the separate config source',()=>{
  const r=runtime()
  for (const action of [{ops_action:'test'},{chat_action:'chat'},{chat_action:'节点清单'}])
    r.run({...defaults,...action,message:'hello',get config_source(){throw Error('unexpected read')}},{content:'{"reply":"hi"}'})
  assert.equal(r.requests.length,3)
})
test('manual preview supports all seven sections and groups defined by user',()=>{
  const r=runtime()
  const edits=[
    ['Proxy Group','Travel = select,G,DIRECT'], ['Rule','DOMAIN-SUFFIX,example.com,Travel'],
    ['Host','a.example = 127.0.0.1'],['General','dns-server = 1.1.1.1'],
    ['Remote Proxy','Demo = https://example.com/sub'],['Remote Filter','HK = NameRegex, FilterKey = "HK"'],
    ['Rewrite','request if $'+'{url} ~= /example/ then reject_dict(200)']
  ].map(([section,text])=>({section,text}))
  preview(r,edits,'')
  for(const edit of edits) assert(r.notifications[0][3].clipboard.includes('['+edit.section+']\n'+edit.text))
})
test('reject unknown policy and rule types, script loaders, and untrusted raw lines',()=>{
  for(const edit of [rule('DOMAIN,foo.example,Unknown'),rule('TYPO,example.org,DIRECT'),
    {section:'General',text:'resource-parser = https://example.com/parser.js'},
    {section:'Rewrite',text:'request if url then script("x.js")'}]){
    const r=runtime()
    preview(r,[edit],source)
    assert.equal(r.notifications.length,0)
  }
  const r=runtime()
  preview(r,[rule('DOMAIN,safe.example,DIRECT')],'https://host/opaque-private-path')
  assert.doesNotMatch(JSON.stringify(r.requests),/opaque-private-path/)
})
test('non-rule replacement yields copyable segment only and preserves whitespace',()=>{
  const r=runtime()
  preview(r,[{section:'Host',operation:'replace',before:'a.example = 10.0.0.1',text:'a.example = 10.0.0.2'}],
    '[General]\nipv6 = true\n[Host]\na.example = 10.0.0.1\n  b.example = 10.0.0.3')
  assert.equal(r.notifications[0][3].clipboard,'[Host]\na.example = 10.0.0.2\n  b.example = 10.0.0.3')
})
test('recent chat still displays previously generated config snippets',()=>{
  const r=runtime()
  chat(r,JSON.stringify({config_edits:[rule('DOMAIN,test.example,DIRECT')]}))
  assert.match(r.run('history').content,/DOMAIN,test.example,DIRECT/)
})
test('lowercase rule section and local comments remain intact without sending comments to AI',()=>{
  const r=runtime()
  preview(r,[rule('DOMAIN,new.example,G')],'[rule]\n# my-local-note\nFINAL,DIRECT')
  assert.doesNotMatch(r.requests[0].body,/my-local-note/)
  assert.equal(r.notifications[0][3].clipboard,'[Rule]\n# my-local-note\nDOMAIN,new.example,G\nFINAL,DIRECT')
})
test('local policy check identifies unknown targets and respects pasted groups',()=>{
  const r=runtime()
  const out=r.invoke('chat',{chat_action:'配置分析',config_source:'[Proxy Group]\nTravel = select,DIRECT,G\n[Rule]\nDOMAIN,a.example,Travel\nDOMAIN,b.example,G\nDOMAIN,c.example,Missing'})
  assert.match(out.content,/第 6 行.*未核实/)
  assert.doesNotMatch(out.content,/第 [45] 行.*未核实/)
  assert.equal(r.requests.length,0)
})

const undoKey='loon_ai_assistant_undo_v1'
const modePlan=model=>JSON.stringify({reply:'mode',actions:[{type:'set_running_model',model}]})
const nodePlan=policy=>JSON.stringify({reply:'node',actions:[{type:'set_policy',group:'G',policy}]})
test('verified changes show before/after and undo once in reverse, without HTTP',()=>{
  assert.match(plugin,/^ops_action = .*"undo"/m)
  const r=runtime();chat(r)
  const out=r.invoke('apply')
  assert.match(out.content,/核验通过/)
  assert.match(out.content,/A.*→.*B/)
  assert.match(out.content,/分流模式.*→.*全局代理/)
  assert.doesNotMatch(r.store[undoKey],/secret-123|hello/)
  assert.deepEqual(r.changes,['B',2])
  const undo=r.invoke('undo',{api_headers:'bad',model:'',api_key:''})
  assert.match(undo.content,/已撤销.*核验通过/)
  assert.deepEqual(r.changes,['B',2,1,'A'])
  assert.equal(r.config.getSelectedPolicy('G'),'A')
  assert.equal(JSON.parse(r.config.getConfig()).running_model,1)
  assert.match(r.invoke('undo').content,/没有可撤销/)
  assert.equal(r.requests.length,1)
})
test('true from setter with stale state is not success and reverts earlier changes',()=>{
  const r=runtime();chat(r)
  r.config.setRunningModel=()=>true
  const out=r.invoke('apply')
  assert.match(out.content,/核验失败/)
  assert.match(out.content,/回滚/)
  assert.deepEqual(r.changes,['B','A'])
  assert(!r.store[undoKey])
})
test('refuse mode drift before apply and before undo, no partial writes',()=>{
  const r=runtime();chat(r);r.config.setRunningModel(0)
  r.invoke('apply');assert.deepEqual(r.changes,[0])
  chat(r);r.invoke('apply');r.config.setRunningModel(1)
  assert.match(r.invoke('undo').content,/未执行/)
  assert.deepEqual(r.changes,[0,'B',2,1])
})
test('undo refuses a missing original option, a manual selection or an expired record',()=>{
  for(const change of ['missing','changed','expired']){
    const r=runtime();chat(r);r.invoke('apply')
    if(change==='missing') r.config.getSubPolicies=(_,cb)=>cb('["B"]')
    if(change==='changed') r.config.getSelectedPolicy=()=> 'A'
    if(change==='expired') r.store[undoKey]=JSON.stringify({...JSON.parse(r.store[undoKey]),created_at:1})
    assert.match(r.invoke('undo').content,/未执行|过期/)
    assert.deepEqual(r.changes,['B',2])
  }
})
test('only latest actual change can be undone and no-op does not erase it',()=>{
  const r=runtime()
  chat(r,nodePlan('B'));r.invoke('apply')
  chat(r,modePlan(2));r.invoke('apply')
  chat(r,modePlan(2));assert.match(r.invoke('apply').content,/无需修改/)
  r.invoke('undo');r.invoke('undo')
  assert.deepEqual(r.changes,['B',2,1])
})
test('failed undo restores pre-undo state and reports rollback verification failures',()=>{
  const r=runtime();chat(r);r.invoke('apply')
  r.config.setSelectPolicy=()=>false
  const out=r.invoke('undo')
  assert.match(out.content,/回滚/)
  assert.deepEqual(r.changes,['B',2,1,2])
  assert.equal(r.config.getSelectedPolicy('G'),'B')
  const q=runtime();chat(q)
  const real=q.config.setSelectPolicy
  q.config.setSelectPolicy=(group,name)=>name==='A'?true:real(group,name)
  q.config.setRunningModel=()=>false
  assert.match(q.invoke('apply').content,/回滚.*未能|回滚.*未通过/)
})
test('undo avoids double execution on repeated callbacks, preserves an independent pending plan',()=>{
  const r=runtime();chat(r,nodePlan('B'));r.invoke('apply')
  chat(r,modePlan(0))
  const pending=r.store.loon_ai_assistant_pending_v1
  r.config.getSubPolicies=(_,cb)=>{cb('["A","B"]');cb('["A","B"]')}
  r.invoke('undo')
  assert.deepEqual(r.changes,['B','A'])
  assert.equal(r.store.loon_ai_assistant_pending_v1,pending)
})
test('undo supports object options when live selection matches, requires original only once',()=>{
  const r=runtime()
  r.config.getSubPolicies=(_,cb)=>cb('[{"name":"A"},{"name":"B"}]')
  chat(r,nodePlan('B')); assert.match(r.invoke('apply').content,/核验通过/)
  assert.match(r.invoke('undo').content,/已撤销/)
  assert.deepEqual(r.changes,['B','A'])
})
test('never overwrite third-party values during rollback and invalidate obsolete undo',()=>{
  const r=runtime()
  chat(r,modePlan(0));r.invoke('apply')
  chat(r,nodePlan('B'))
  r.config.setSelectPolicy=(_,target)=>{
    r.changes.push(target)
    r.config.getSelectedPolicy=()=> 'C'
    return true
  }
  assert.match(r.invoke('apply').content,/回滚核验未通过/)
  assert.deepEqual(r.changes,[0,'B'])
  assert(!r.store[undoKey])
})
test('undo record write error is reported and never presented as undoable',()=>{
  const r=runtime()
  chat(r,nodePlan('B'))
  const out=r.invoke('apply',{}, {failKey:undoKey})
  assert.match(out.content,/撤销记录保存失败/)
  assert.deepEqual(r.changes,['B'])
  assert(!r.store[undoKey])
})
test('a failed setter that changed state is also rolled back and verified',()=>{
  const r=runtime()
  chat(r,nodePlan('B'))
  const set=r.config.setSelectPolicy
  r.config.setSelectPolicy=(group,name)=>{set(group,name);return false}
  assert.match(r.invoke('apply').content,/回滚核验通过/)
  assert.deepEqual(r.changes,['B','A'])
})
