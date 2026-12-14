const fs = require('node:fs')
const vm = require('node:vm')
const assert = require('node:assert/strict')
const path = require('node:path')
const read = file => fs.readFileSync(path.join(__dirname, '..', file), 'utf8')
const js = read('loon-ai-assistant.js')
const plugin = read('loon-ai-assistant.plugin')
const entries = [...plugin.matchAll(/^generic .*?argument=\{([^}]+)\}/gm)].map(m => m[1].split(','))
const defaults = {api_base:'https://example.org', model:'mock', api_key:'secret-123'}

function runtime() {
  const store = {}, logs = [], notifications = [], requests = [], changes = []
  let mode = 1, selected = 'A'
  const config = {
    getConfig: () => JSON.stringify({running_model:mode, all_policy_groups:['G']}),
    getSelectedPolicy: () => selected,
    getSubPolicies: (_, cb) => cb('["A","B"]'),
    setSelectPolicy: (_, name) => { changes.push(name); selected = name; return true },
    setRunningModel: n => { changes.push(n); mode = n; return true }
  }
  function run(args, opts = {}) {
    const results = []
    const send = method => (o, cb) => {
      requests.push({method,...o})
      if (opts.throw) throw new Error('network')
      const content = opts.content ?? 'pong'
      const data = opts.data ?? JSON.stringify({choices:[{message:{content}, finish_reason:opts.reason}]})
      cb(opts.error, {status:opts.status ?? 200}, data)
      if (opts.repeat) cb('late')
    }
    vm.runInNewContext(js, {
      setTimeout: cb => opts.timer && opts.timer(cb),
      $argument: args, $environment:{params:opts.params}, $config:config,
      $httpClient:{get:send('GET'), post:send('POST')},
      $persistentStore:{read:k=>store[k], write:(v,k)=>{
        if (opts.failWrite || opts.failKey === k) return false
        if (v === undefined) delete store[k]
        else store[k] = v
        return true
      }},
      $notification:{post:(...args)=>notifications.push(args)},
      console:{log:s=>logs.push(s)}, $done:r=>results.push(r)
    }, {timeout:1000})
    assert.equal(results.length, 1)
    return results[0]
  }
  function invoke(action, args={}, opts={}) {
    const key = action === 'chat' ? 'chat_action' : 'ops_action'
    const entry = entries.find(e=>e.includes(key)) || entries[0]
    const values = {...defaults, action, [key]:action, ...args}
    return run(Object.fromEntries(entry.map(k=>[k,values[k] ?? ''])),opts)
  }
  return {run,invoke,requests,logs,notifications,store,changes,config}
}
module.exports = {runtime, entries, defaults, read, plugin, js}
