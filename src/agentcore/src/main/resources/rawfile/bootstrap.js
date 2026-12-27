/*
 * bootstrap.js —— 鸿蒙 App 进程内的 agent 内核（对齐 Codex 机制）。
 *
 * 机制清单：
 *   · AGENTS.md：全局 + 当前 Agent 两级叠加
 *   · 多 Agent：agents/<id>/ 目录，独立 AGENTS.md / memory / skills / current 会话
 *   · Agent 切换、Provider/模型切换、思考强度
 *   · 上下文预算 + 摘要压缩
 *   · 会话落盘、按 Agent 隔离
 *   · 长期记忆：memory.json，模型可用 remember 工具写入
 *   · 工具调用：文件、记忆、技能、时间
 *   · 技能：skills/<name>/SKILL.md，frontmatter 提供 name/description，按需加载
 *   · 斜杠命令：/help /new /agent /model /think /memory /skills /rules /status /clear
 */
'use strict';

const http = require('http');
const https = require('https');
const vm = require('vm');
const Module = require('module');
const fs = require('fs');
const path = require('path');
const os = require('os');
const dns = require('dns');
const net = require('net');
const crypto = require('crypto');

const BASE_DIR = process.env.WORKDIR || process.env.HOME || os.tmpdir();
const ROOT = path.join(BASE_DIR, 'workspace');
// App 数据统一收在 workspace/：config.json、AGENTS.md、agents/、sessions/
try { fs.mkdirSync(ROOT, { recursive: true }); } catch (e) { console.log('mkdir workspace failed: ' + e); }
['AGENTS.md', 'config.json', 'agents', 'sessions'].forEach(function (n) {
  const a = path.join(BASE_DIR, n);
  const b = path.join(ROOT, n);
  try {
    if (fs.existsSync(a) && !fs.existsSync(b)) {
      fs.renameSync(a, b);
      console.log('[migrate] ' + n + ' → workspace/');
    }
  } catch (e) { console.log('[migrate] ' + n + ' failed: ' + e); }
});
const WORKDIR = ROOT;
const PORT = Number(process.env.AGENT_PORT || 15578);
const HUB_TOKEN = String(process.env.AGENT_TOKEN || '');
const DEFAULT_MAX_STEPS = Number(process.env.MAX_STEPS || 24);
const TOOL_RESULT_CAP = Number(process.env.TOOL_RESULT_INLINE_MAX || 8000);
const TOOL_RESULT_INLINE_MAX = Number(process.env.TOOL_RESULT_INLINE_MAX || 8000);
const TOOL_RESULT_HEAD = Number(process.env.TOOL_RESULT_HEAD || 4096);
const TOOL_RESULT_TAIL = Number(process.env.TOOL_RESULT_TAIL || 1024);
const REPEAT_REMIND_AT = [3, 5, 8];
const REPEAT_HARD_STOP = 10;
const COMPACT_PROMPT = 'You are performing a CONTEXT CHECKPOINT COMPACTION. Create a handoff summary for another LLM that will resume the task.\n\nInclude:\n- Current progress and key decisions made\n- Important context, constraints, or user preferences\n- What remains to be done (clear next steps)\n- Any critical data, examples, or references needed to continue\n\nBe concise, structured, and focused on helping the next LLM seamlessly continue the work.';

const SUMMARY_PREFIX = 'Another language model started to solve this problem and produced a summary of its thinking process. ' +
  'Here is the summary produced by the other language model; use it to assist with your own analysis:';

function truncateMiddle(s, max) {
  const t = String(s || '');
  if (t.length <= max) { return t; }
  const half = Math.floor(max / 2);
  return t.slice(0, half) + '\n…[truncated]…\n' + t.slice(-half);
}

const CONFIG_FILE = path.join(WORKDIR, 'config.json');
const GLOBAL_RULES = path.join(WORKDIR, 'AGENTS.md');
const AGENTS_DIR = path.join(WORKDIR, 'agents');
const SESS_DIR = path.join(WORKDIR, 'sessions');
const SESS_INDEX = path.join(SESS_DIR, 'index.json');
const VAULT_CACHE_DIR = path.join(WORKDIR, 'vault-cache');
const VAULT_CACHE_META = path.join(VAULT_CACHE_DIR, 'meta.json');
const VAULT_CACHE_MANIFEST = path.join(VAULT_CACHE_DIR, 'manifest.json');

const facts = { bootedAt: new Date().toISOString(), node: process.version, platform: process.platform,
  arch: process.arch, pid: process.pid, workdir: WORKDIR, bootTest: null,
  host: null, toolAudit: [], spills: 0, repeatReminders: 0 };

function log() {
  const parts = Array.prototype.slice.call(arguments).map(function (x) { return typeof x === 'string' ? x : safe(x); });
  console.log('[agent ' + new Date().toISOString().slice(11, 19) + '] ' + parts.join(' '));
}
function safe(o) { try { return JSON.stringify(o); } catch (e) { return String(o); } }
function readText(p, def) { try { return fs.existsSync(p) ? fs.readFileSync(p, 'utf8') : def; } catch (e) { return def; } }
function writeText(p, s) { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, s, 'utf8'); }
function ensureDir(p) { fs.mkdirSync(p, { recursive: true }); }

// ── 宿主配置：让 agentcore 可以被别的 App 复用 ────────────────────────────────
// 宿主 App 在启动 Node 前把 agentcore.json 写到 WORKDIR；没写就用 jarvis 的默认值。
const HOST_DEFAULTS = {
  appName: 'Jarvis',
  agentId: 'fan',
  agentName: 'fan',
  systemPrompt: '',
  features: {
    feishu: true, webSearch: true, scripts: true, http: true,
    remember: true, skills: true, seedSkills: true, location: true, webFetch: true,
    camera: true, photos: true, vault: true, tasks: true,
    phone: true, a11y: true, document: true, screenshot: true, share: true, ssh: true
  },
  tools: { allow: [], deny: [] },
  maxSteps: DEFAULT_MAX_STEPS,
  providers: null,
  agents: null
};
function mergeFeatures(x) {
  const f = {};
  Object.keys(HOST_DEFAULTS.features).forEach(function (k) { f[k] = HOST_DEFAULTS.features[k]; });
  if (x && typeof x === 'object') {
    Object.keys(x).forEach(function (k) {
      if (typeof x[k] === 'boolean') { f[k] = x[k]; }
    });
  }
  return f;
}
function loadHostConfig() {
  const p = process.env.AGENTCORE_CONFIG || path.join(WORKDIR, 'agentcore.json');
  let raw = null;
  try { raw = JSON.parse(readText(p, 'null')); } catch (e) { raw = null; }
  const cfg = (raw && typeof raw === 'object') ? raw : {};
  const tools = (cfg.tools && typeof cfg.tools === 'object') ? cfg.tools : {};
  return {
    path: p,
    appName: String(cfg.appName || HOST_DEFAULTS.appName),
    agentId: String(cfg.agentId || HOST_DEFAULTS.agentId),
    agentName: String(cfg.agentName || cfg.agentId || HOST_DEFAULTS.agentName),
    systemPrompt: String(cfg.systemPrompt || ''),
    features: mergeFeatures(cfg.features),
    tools: {
      allow: Array.isArray(tools.allow) ? tools.allow.map(String) : [],
      deny: Array.isArray(tools.deny) ? tools.deny.map(String) : []
    },
    maxSteps: Number(cfg.maxSteps) > 0 ? Number(cfg.maxSteps) : HOST_DEFAULTS.maxSteps,
    providers: Array.isArray(cfg.providers) ? cfg.providers : null,
    agents: (cfg.agents && typeof cfg.agents === 'object') ? cfg.agents : null
  };
}
const HOST = loadHostConfig();
facts.host = { appName: HOST.appName, agentId: HOST.agentId, configPath: HOST.path, features: HOST.features };
function featureOn(name) { return HOST.features[name] !== false; }

function normalizeProvider(p) {
  const out = Object.assign({}, p || {});
  out.id = String(out.id || 'provider');
  out.name = String(out.name || out.id);
  out.base = String(out.base || '');
  out.key = String(out.key || '');
  out.models = Array.isArray(out.models) ? out.models.map(String).filter(function (m) { return m.length > 0; }) : [];
  out.defaultModel = out.defaultModel && out.models.indexOf(out.defaultModel) >= 0 ? out.defaultModel : (out.models[0] || '');
  out.modelEffort = (out.modelEffort && typeof out.modelEffort === 'object') ? out.modelEffort : {};
  out.models.forEach(function (m) { if (!out.modelEffort[m]) { out.modelEffort[m] = 'high'; } });
  out.contextWindow = Number(out.contextWindow) > 0 ? Number(out.contextWindow) : 131072;
  return out;
}

// ── 配置：providers / agents ────────────────────────────────────────────────
function defaultConfig() {
  const base = process.env.QWEN_BASE || 'http://127.0.0.1:8008';
  const key = process.env.QWEN_KEY || '';
  const model = process.env.QWEN_MODEL || 'Qwen4-35B-A3B-oQ4e-mtp';
  let providers = HOST.providers && HOST.providers.length > 0
    ? HOST.providers.map(normalizeProvider)
    : [
      normalizeProvider({ id: 'deepseek', name: 'DeepSeek', base: 'https://api.deepseek.com',
        key: process.env.DEEPSEEK_KEY || '',
        models: ['deepseek-flash'], defaultModel: 'deepseek-flash',
        modelEffort: { 'deepseek-flash': 'high' }, contextWindow: 1000000 }),
      normalizeProvider({ id: 'studio', name: 'Studio Qwen', base: base, key: key,
        models: [model], defaultModel: model,
        modelEffort: (function () { const o = {}; o[model] = 'high'; return o; })(),
        contextWindow: 550000 })
    ];
  const aid = HOST.agentId || 'fan';
  let agents = {};
  if (HOST.agents) {
    Object.keys(HOST.agents).forEach(function (k) {
      const a = Object.assign({}, HOST.agents[k] || {});
      a.name = String(a.name || k);
      a.dir = String(a.dir || ('agents/' + k));
      agents[k] = a;
    });
  }
  if (!agents[aid]) {
    // jarvis 的默认 Agent 仍走 studio（Qwen4）；宿主自带 providers 时用第一个。
    const preferred = HOST.providers
      ? providers[0]
      : (providers.filter(function (p) { return p.id === 'studio'; })[0] || providers[0]);
    const m0 = preferred.defaultModel || preferred.models[0] || '';
    agents[aid] = { name: HOST.agentName || aid, provider: preferred.id, model: m0, effort: 'high',
      dir: HOST.providers ? ('agents/' + aid) : aid };
  }
  Object.keys(agents).forEach(function (k) {
    const a = agents[k];
    if (!a.provider && providers[0]) { a.provider = providers[0].id; }
    if (!a.model) {
      const p = providers.filter(function (x) { return x.id === a.provider; })[0] || providers[0];
      a.model = (p && (p.defaultModel || p.models[0])) || '';
    }
    if (!a.effort) { a.effort = 'high'; }
  });
  return { currentAgent: aid, providers: providers, agents: agents };
}
function loadConfig() {
  let c = null;
  try { c = JSON.parse(readText(CONFIG_FILE, 'null')); } catch (e) { c = null; }
  const dcfg = defaultConfig();
  if (!c || !c.agents) { c = dcfg; saveConfig(c); return c; }
  if (!c.currentAgent || !c.agents[c.currentAgent]) { c.currentAgent = Object.keys(c.agents)[0]; }
  if (!c.providers || c.providers.length === 0) { c.providers = dcfg.providers; }
  Object.keys(c.agents).forEach(function (id) {
    if (!c.agents[id].dir) { c.agents[id].dir = 'agents/' + id; }
  });
  // 去掉重复的 omlx（Studio Qwen 与它同一个服务）
  c.providers = c.providers.filter(function (p) { return p.id !== 'omlx'; });
  Object.keys(c.agents).forEach(function (k) {
    if (c.agents[k].provider === 'omlx') { c.agents[k].provider = 'studio'; }
  });
  dcfg.providers.forEach(function (dp) {
    let has = false;
    for (let i = 0; i < c.providers.length; i++) { if (c.providers[i].id === dp.id) { has = true; } }
    if (!has) { c.providers.push(dp); }
  });
  c.providers = c.providers.map(normalizeProvider);

  // v3 配置迁移：修正历史窗口/压缩阈值。
  // DeepSeek V4 Flash 是 1M 上下文；Qwen4 是 550K；studio 的 32K autoCompact 太早。
  if (Number(c.configSchema) !== 3) {
    c.providers.forEach(function (p) {
      if (p.id === 'deepseek' && Number(p.contextWindow) === 131072) {
        p.contextWindow = 1000000;
      }
      if (p.id === 'studio' && Number(p.contextWindow) === 131072) {
        p.contextWindow = 550000;
      }
      if (p.id === 'studio' && Number(p.autoCompactTokens) === 32000) {
        delete p.autoCompactTokens;
      }
    });
    c.configSchema = 3;
    saveConfig(c);
    log('配置已迁移到 v3：DeepSeek 1M、studio 550K，取消 32K 提前压缩');
  }
  // v4 配置迁移：Studio Qwen 的默认思考强度统一为 high（旧默认曾写入 medium）。
  if (Number(c.configSchema) < 4) {
    c.providers.forEach(function (p) {
      if (p.id === 'studio' && p.modelEffort && typeof p.modelEffort === 'object') {
        Object.keys(p.modelEffort).forEach(function (m) {
          if (p.modelEffort[m] === 'medium') { p.modelEffort[m] = 'high'; }
        });
      }
    });
    Object.keys(c.agents).forEach(function (k) {
      if (c.agents[k].provider === 'studio' && c.agents[k].effort === 'medium') {
        c.agents[k].effort = 'high';
      }
    });
    c.configSchema = 4;
    saveConfig(c);
    log('配置已迁移到 v4：Studio Qwen 默认思考强度改为 high');
  }

  const defaultAgent = HOST.agentId || 'fan';
  // 旧版只有一个 default agent：迁到宿主指定的默认 agent
  if (!c.agents[defaultAgent] && c.agents['default']) {
    const old = c.agents['default'];
    c.agents[defaultAgent] = { name: HOST.agentName || defaultAgent, provider: old.provider, model: old.model,
      effort: old.effort, dir: defaultAgent };
    delete c.agents['default'];
    if (c.currentAgent === 'default') { c.currentAgent = defaultAgent; }
    try {
      const src = path.join(WORKDIR, 'agents', 'default');
      const dst = path.join(WORKDIR, defaultAgent);
      if (fs.existsSync(src) && !fs.existsSync(dst)) { fs.renameSync(src, dst); }
      const idx = readIndex();
      idx.forEach(function (x) { if ((x.agent || 'default') === 'default') { x.agent = defaultAgent; } });
      writeIndex(idx);
      ensureSessDir();
      fs.readdirSync(SESS_DIR).forEach(function (f) {
        if (f === 'index.json' || f.indexOf('.json') < 0) { return; }
        const fp = path.join(SESS_DIR, f);
        try {
          const ss = JSON.parse(readText(fp, '{}'));
          if (ss.agent === 'default') { ss.agent = defaultAgent; writeText(fp, JSON.stringify(ss, null, 1)); }
        } catch (e) { /* ignore */ }
      });
    } catch (e) { log('迁移 default→' + defaultAgent + ' 失败：' + String(e)); }
    saveConfig(c);
  }
  // jarvis 历史遗留的名字清理；别的 App 不受影响
  if (defaultAgent === 'fan' && c.agents['fan']) {
    const nm = String(c.agents['fan'].name);
    if (nm === '小饭' || nm.indexOf('小范') >= 0) {
      c.agents['fan'].name = 'fan';
      saveConfig(c);
    }
  }
  if (!c.agents[defaultAgent]) {
    const p0 = c.providers[0];
    const m0 = p0.defaultModel || p0.models[0] || '';
    c.agents[defaultAgent] = { name: HOST.agentName || defaultAgent, provider: p0.id, model: m0,
      effort: 'high', dir: HOST.providers ? ('agents/' + defaultAgent) : defaultAgent };
    c.currentAgent = defaultAgent;
    saveConfig(c);
  }
  return c;
}
function saveConfig(c) { writeText(CONFIG_FILE, JSON.stringify(c, null, 2)); }
function currentAgentId(c) { return c.currentAgent; }
function agentCfg(c, id) { return c.agents[id] || c.agents[c.currentAgent]; }
function providerOf(c, id) {
  const a = agentCfg(c, id);
  for (let i = 0; i < c.providers.length; i++) { if (c.providers[i].id === a.provider) { return c.providers[i]; } }
  return c.providers[0];
}

// ── Agent 目录 ──────────────────────────────────────────────────────────────
function agentDir(id) { return path.join(AGENTS_DIR, id); }
function agentRoot(id) {
  try {
    const c = loadConfig();
    const d = (c.agents[id] && c.agents[id].dir) ? String(c.agents[id].dir) : ('agents/' + id);
    const abs = path.resolve(WORKDIR, d);
    if (abs !== WORKDIR && abs.indexOf(WORKDIR + path.sep) !== 0) { return path.join(AGENTS_DIR, id); }
    return abs;
  } catch (e) { return path.join(AGENTS_DIR, id); }
}
function agentRel(id) {
  try {
    const c = loadConfig();
    return (c.agents[id] && c.agents[id].dir) ? String(c.agents[id].dir) : ('agents/' + id);
  } catch (e) { return 'agents/' + id; }
}
function agentRulesFile(id) { return path.join(agentRoot(id), 'AGENTS.md'); }
function memoryFile(id) { return path.join(agentRoot(id), 'MEMORY.md'); }
function skillsDir(id) { return path.join(agentRoot(id), 'skills'); }
const FEISHU_SKILL = `---
name: 飞书
description: 查任务、发消息、看日历、读写文档时使用（飞书 OpenAPI）
---

# 飞书

工具：\`feishu_api(method, path, body)\`。path 以 \`/open-apis/\` 开头，鉴权由工具内部完成，不要自己拼 token。
日历优先用 \`calendar\`（只读查日程，结果带 event_id）和 \`calendar_delete\`（删除日程，窄工具）。

## 常用接口
- 我的任务：GET /open-apis/task/v2/tasks?user_id_type=open_id&page_size=50
- 任务清单：GET /open-apis/task/v2/tasklists
- 发消息：POST /open-apis/im/v1/messages?receive_id_type=open_id，body {"receive_id":"ou_xxx","msg_type":"text","content":"{\\"text\\":\\"你好\\"}"}
- 群列表：GET /open-apis/im/v1/chats?page_size=50
- 日历列表：GET /open-apis/calendar/v4/calendars?page_size=50（page_size 最小 50）
- 日程列表：GET /open-apis/calendar/v4/calendars/<calendar_id>/events?start_time=<秒级Unix时间戳>&end_time=<秒级Unix时间戳>（结果带 event_id 和 calendar_id）
- 删除日程：calendar_delete(calendar_id, event_id, need_notification=false)；先 calendar 查，删除前向主人确认
- 文档正文：GET /open-apis/docx/v1/documents/<document_id>/raw_content

## 规则
1. 先读后写。发消息、改任务、删日程前先把内容说给主人确认。
2. 不确定 id 时先列列表，不要猜。
3. 不要把 app_secret 或 token 打印出来。
4. 飞书日程用 start_time / end_time（秒级 Unix 时间戳字符串），没有 time_min / time_max（那是 Google Calendar，传了会被忽略）。
5. 日程的 calendar_id 用 /calendar/v4/calendars 返回的 calendar_id（形如 feishu.cn_xxx@group.calendar.feishu.cn），不要用 app_link 里的数字 calendarId。
6. 日程结果超过一页时，缩小 start_time / end_time 范围，不要翻页。
7. 删除日程用 calendar_delete，不要用 feishu_api 手拼 DELETE；event_id 从 calendar 结果里取。`;

function ensureAgentDir(id) {
  ensureDir(agentRoot(id));
  ensureDir(path.join(agentRoot(id), 'skills'));
  if (featureOn('seedSkills')) {
    const s = path.join(agentRoot(id), 'skills', 'writing', 'SKILL.md');
    if (!fs.existsSync(s)) {
      writeText(s, '---\nname: 写作\ndescription: 需要写文章、润色、改语气时使用\nwhen: 写稿、改稿、润色、调整语气\nversion: 1\n---\n\n# 写作\n\n1. 先确认读者和目的。\n2. 结构先于措辞：开头一句话说结论。\n3. 中文默认短句，少用形容词堆砌。\n4. 改稿时先动结构，再动字句。\n');
    }
  }
  if (featureOn('feishu')) {
    const f = path.join(agentRoot(id), 'skills', 'feishu', 'SKILL.md');
    if (!fs.existsSync(f)) { writeText(f, FEISHU_SKILL); }
  }

  if (featureOn('scripts')) {
    const sc = path.join(agentRoot(id), 'scripts');
    ensureDir(sc);
    const readme = path.join(sc, 'README.md');
    if (!fs.existsSync(readme)) {
      writeText(readme, '# scripts\n\n这里放 Agent 自己的 Node 脚本（.js），用 run_script 工具运行。\n\n' +
        '- 运行在 App 进程内，可用 console、require（内置模块）、fetch\n' +
        '- 不能起子进程（child_process 被禁用）\n' +
        '- module.exports 可以是函数，参数通过 args 传入；支持 async\n' +
        '- 脚本能访问 App 沙箱文件系统，写之前想清楚\n');
    }
    const hello = path.join(sc, 'hello.js');
    if (!fs.existsSync(hello)) {
      writeText(hello, '// 示例脚本：module.exports 作为入口，args 是数组\n' +
        'module.exports = function (args) {\n' +
        '  console.log("hello from script, args=" + JSON.stringify(args));\n' +
        '  return { ok: true, time: new Date().toISOString() };\n' +
        '};\n');
    }
  }
}

// ── AGENTS.md / 记忆 / 技能 ─────────────────────────────────────────────────
function readGlobalRules() { return readText(path.join(WORKDIR, 'AGENTS.md'), '').trim(); }
function loadAgentsDocs(id) {
  const MAX = 32 * 1024;
  const parts = [];
  const sep = '\n\n--- project-doc ---\n\n';
  const files = [
    path.join(WORKDIR, 'AGENTS.md'),
    path.join(agentRoot(id), 'AGENTS.md'),
    path.join(agentRoot(id), 'AGENTS.override.md')
  ];
  let used = 0;
  for (let i = 0; i < files.length; i++) {
    try {
      if (!fs.existsSync(files[i])) { continue; }
      let t = readText(files[i], '');
      const room = MAX - used;
      if (room <= 0) { break; }
      if (t.length > room) { t = t.slice(0, room); }
      if (t.trim().length === 0) { continue; }
      parts.push(t.trim());
      used += t.length;
    } catch (e) { /* ignore */ }
  }
  return parts.join(sep);
}
function readAgentRules(id) { return readText(agentRulesFile(id), '').trim(); }
// 把旧的全局 AGENTS.md 并入当前 Agent，然后改名，不再有全局规则
function migrateGlobalRules() {
  try {
    if (!fs.existsSync(GLOBAL_RULES)) { return; }
    const g = readText(GLOBAL_RULES, '').trim();
    const c = loadConfig();
    const id = c.currentAgent;
    ensureAgentDir(id);
    const af = agentRulesFile(id);
    const cur = readText(af, '').trim();
    if (g.length > 0 && cur.length === 0) { writeText(af, g + '\n'); }
    fs.renameSync(GLOBAL_RULES, GLOBAL_RULES + '.migrated');
    log('全局 AGENTS.md 已并入 Agent ' + id + '，原文件改名为 AGENTS.md.migrated');
  } catch (e) { log('迁移全局 AGENTS.md 失败：' + String(e)); }
}
function memoryLines(text) {
  return String(text || '').split('\n').filter(function (l) {
    return l.trim().length > 0 && l.trim().indexOf('#') !== 0;
  }).map(function (l) { return l.replace(/^[-*]\s*/, '').trim(); });
}
function readMemoryText(id) {
  try {
    if (fs.existsSync(memoryFile(id))) { return readText(memoryFile(id), ''); }
    // 迁移旧的 memory.json → MEMORY.md
    const legacy = path.join(agentDir(id), 'memory.json');
    if (fs.existsSync(legacy)) {
      const arr = JSON.parse(readText(legacy, '[]'));
      if (Array.isArray(arr) && arr.length > 0) {
        const t = '# 长期记忆\n\n' + arr.map(function (x) { return '- ' + (x.text || x); }).join('\n') + '\n';
        writeText(memoryFile(id), t);
        return t;
      }
    }
  } catch (e) { log('读取 MEMORY.md 失败：' + String(e)); }
  return '';
}
function writeMemoryText(id, t) { writeText(memoryFile(id), String(t || '')); }
function addMemory(id, text) {
  const cur = readMemoryText(id).trimEnd();
  const line = '- ' + String(text).replace(/\n/g, ' ').slice(0, 500);
  writeMemoryText(id, (cur ? cur + '\n' : '') + line + '\n');
}
function clearMemory(id) { writeMemoryText(id, ''); }
function skillMeta(text) {
  const m = text.match(/^---\s*\n([\s\S]*?)\n---/);
  const meta = { name: '', description: '', when: '', triggers: [], version: '', always: false };
  if (m) {
    m[1].split('\n').forEach(function (line) {
      const i = line.indexOf(':');
      if (i > 0) {
        const k = line.slice(0, i).trim();
        const v = line.slice(i + 1).trim().replace(/^["']|["']$/g, '');
        if (k === 'name') { meta.name = v; }
        if (k === 'description') { meta.description = v; }
        if (k === 'when') { meta.when = v; }
        if (k === 'version') { meta.version = v; }
        if (k === 'always') { meta.always = (v === 'true' || v === 'yes' || v === '1'); }
        if (k === 'triggers' || k === 'tags') {
          const arr = v.replace(/^\[|\]$/g, '').split(',').map(function (s) { return s.trim(); })
            .filter(function (s) { return s.length > 0; });
          if (arr.length > 0) { meta.triggers = arr; }
        }
      }
    });
  }
  return meta;
}
function skillBody(text) {
  return String(text || '').replace(/^---\s*\n[\s\S]*?\n---\s*\n?/, '').trim();
}
function listSkills(id) {
  const out = [];
  try {
    if (!featureOn('skills')) { return out; }
    const dir = skillsDir(id);
    ensureDir(dir);
    fs.readdirSync(dir).forEach(function (name) {
      const f = path.join(dir, name, 'SKILL.md');
      if (fs.existsSync(f)) {
        const text = readText(f, '');
        const meta = skillMeta(text);
        out.push({ id: name, name: meta.name || name, description: meta.description || '',
          when: meta.when, triggers: meta.triggers, version: meta.version, always: meta.always });
      }
    });
  } catch (e) { log('技能列表失败：' + String(e)); }
  out.sort(function (a, b) { return a.name.localeCompare(b.name); });
  return out;
}
function readSkill(id, name) {
  if (!featureOn('skills')) { return ''; }
  const clean = String(name).replace(/[^a-zA-Z0-9_\-一-龥]/g, '');
  let f = path.join(skillsDir(id), clean, 'SKILL.md');
  let found = fs.existsSync(f);
  if (!found) {
    const all = listSkills(id);
    for (let i = 0; i < all.length; i++) {
      if (all[i].name === name || all[i].id === clean) {
        f = path.join(skillsDir(id), all[i].id, 'SKILL.md');
        found = true;
        break;
      }
    }
  }
  if (!found) { return ''; }
  const text = readText(f, '');
  const meta = skillMeta(text);
  const header = '# 技能：' + (meta.name || clean) + '\n\n' +
    (meta.description ? '用途：' + meta.description + '\n' : '') +
    (meta.when ? '适用：' + meta.when + '\n' : '') +
    (meta.version ? '版本：' + meta.version + '\n' : '');
  return header + '\n---\n\n' + skillBody(text);
}

function resolveSkillId(agentId, name) {
  const clean = String(name || '').replace(/[^a-zA-Z0-9_\-一-龥]/g, '');
  if (clean && fs.existsSync(path.join(skillsDir(agentId), clean, 'SKILL.md'))) { return clean; }
  const all = listSkills(agentId);
  for (let i = 0; i < all.length; i++) {
    if (all[i].name === name || all[i].id === clean) { return all[i].id; }
  }
  return '';
}
function skillManifest(agentId, skillId) {
  const f = path.join(skillsDir(agentId), skillId, 'tools.json');
  if (!fs.existsSync(f)) { return []; }
  let j = null;
  try { j = JSON.parse(readText(f, 'null')); } catch (e) {
    log('技能 ' + skillId + ' 的 tools.json 不是合法 JSON：' + String(e));
    return [];
  }
  const arr = Array.isArray(j) ? j : (j && Array.isArray(j.tools) ? j.tools : []);
  const out = [];
  arr.forEach(function (t) {
    if (!t || typeof t !== 'object') { return; }
    let name = String(t.name || t.id || '').replace(/[^a-zA-Z0-9_.-]/g, '');
    if (!name) { return; }
    if (name.indexOf('.') < 0) { name = skillId + '.' + name; }
    if (TOOL_MAP[name]) { name = skillId + '.' + name; }
    const params = (t.parameters && typeof t.parameters === 'object') ? t.parameters : (t.schema || { type: 'object', properties: {} });
    out.push({
      name: name,
      description: String(t.description || (skillId + ' 技能工具')),
      parameters: params,
      risk: (t.risk === 'read' || t.risk === 'write' || t.risk === 'dangerous') ? t.risk : 'write',
      timeoutMs: Number(t.timeoutMs) > 0 ? Number(t.timeoutMs) : 30000,
      parallelSafe: !!t.parallelSafe,
      feature: 'skills',
      skill: {
        agentId: agentId,
        skillId: skillId,
        entry: String(t.entry || t.run || t.script || ''),
        permissions: Array.isArray(t.permissions) ? t.permissions.map(String) : []
      }
    });
  });
  return out;
}
function activateSkillTools(agentId, skillName) {
  const id = resolveSkillId(agentId, skillName);
  if (!id) { return []; }
  const defs = skillManifest(agentId, id);
  const names = [];
  defs.forEach(function (def) {
    if (!def.skill.entry) { return; }
    const box = SKILL_TOOL_DEFS[def.name] || { name: def.name, byAgent: {} };
    box.byAgent[agentId] = def;
    SKILL_TOOL_DEFS[def.name] = box;
    names.push(def.name);
  });
  if (names.length > 0) { log('技能 ' + id + ' 激活工具：' + names.join(',')); }
  return names;
}
async function executeSkillTool(def, args, session) {
  const s = def.skill;
  const base = path.join(skillsDir(s.agentId), s.skillId);
  const p = insideWorkdir(s.entry, base);
  if (!fs.existsSync(p)) { return '技能工具入口不存在：' + s.entry; }
  const logs = [];
  const push = function (level) {
    return function () {
      const parts = Array.prototype.slice.call(arguments).map(function (x) {
        return typeof x === 'string' ? x : safe(x);
      });
      logs.push((level ? level + ' ' : '') + parts.join(' '));
    };
  };
  const moduleObj = { exports: {} };
  const req = Module.createRequire(p);
  const safeRequire = function (m) {
    if (SCRIPT_DENY_MODULES.indexOf(m) >= 0) { throw new Error('不允许 ' + m); }
    if (m === 'fs' || m === 'node:fs' || m === 'fs/promises' || m === 'node:fs/promises') {
      return guardScriptFs(req(m));
    }
    return req(m);
  };
  const ctx = vm.createContext({
    console: { log: push(''), error: push('ERR'), warn: push('WARN') },
    module: moduleObj,
    exports: moduleObj.exports,
    require: safeRequire,
    __filename: p,
    __dirname: path.dirname(p),
    process: { env: { 'AGENT_DIR': agentRoot(s.agentId) }, argv: ['node', p],
      platform: process.platform, version: process.version,
      cwd: function () { return path.dirname(p); }, chdir: function () {} },
    Buffer: Buffer, URL: URL, URLSearchParams: URLSearchParams,
    setTimeout: setTimeout, clearTimeout: clearTimeout, setInterval: setInterval, clearInterval: clearInterval,
    Promise: Promise, JSON: JSON, Math: Math, Date: Date,
    TextEncoder: TextEncoder, TextDecoder: TextDecoder,
    fetch: typeof fetch === 'function' ? fetch : undefined
  });
  let ret;
  try {
    ret = vm.runInContext('(function(){\n' + fs.readFileSync(p, 'utf8') + '\n})()', ctx,
      { timeout: def.timeoutMs || 30000, filename: p });
  } catch (e) {
    return '技能工具执行失败：' + (e && e.stack ? String(e.stack).slice(0, 2000) : String(e));
  }
  let out = ret === undefined ? moduleObj.exports : ret;
  try {
    if (typeof out === 'function') {
      out = out(args || {}, { agentId: s.agentId, sessionId: session ? session.id : '', dir: path.dirname(p) });
    }
    if (out && typeof out.then === 'function') { out = await out; }
  } catch (e) {
    return '技能工具运行失败：' + String(e) + (logs.length ? '\n' + logs.join('\n') : '');
  }
  const result = typeof out === 'string' ? out : (out === undefined ? '（技能工具无返回值）' : safe(out));
  return (logs.length > 0 ? '输出：\n' + logs.join('\n') + '\n' : '') + result;
}

// ── 会话（按 Agent 隔离）────────────────────────────────────────────────────
function ensureSessDir() { ensureDir(SESS_DIR); }
function readIndex() {
  try {
    ensureSessDir();
    if (!fs.existsSync(SESS_INDEX)) { writeText(SESS_INDEX, '[]'); return []; }
    const a = JSON.parse(readText(SESS_INDEX, '[]'));
    return Array.isArray(a) ? a : [];
  } catch (e) { return []; }
}
function writeIndex(a) { writeText(SESS_INDEX, JSON.stringify(a, null, 1)); }
function sessPath(id) { return path.join(SESS_DIR, String(id).replace(/[^a-zA-Z0-9_-]/g, '') + '.jsonl'); }
function legacyPath(id) { return path.join(SESS_DIR, String(id).replace(/[^a-zA-Z0-9_-]/g, '') + '.json'); }
function newId() { return 's' + Date.now().toString(36) + Math.random().toString(36).slice(2, 6); }
function appendEvent(id, ev) { fs.appendFileSync(sessPath(id), JSON.stringify(ev) + '\n'); }

function createSession(agentId) {
  ensureSessDir();
  const s = { id: newId(), agent: agentId, title: '新会话', createdAt: Date.now(), updatedAt: Date.now(),
    summary: '', messages: [], contextStart: 0, turns: 0, lastPromptTokens: 0 };
  writeText(sessPath(s.id), '');
  appendEvent(s.id, { t: 'meta', id: s.id, agent: agentId, title: s.title, createdAt: s.createdAt });
  const idx = readIndex();
  idx.unshift({ id: s.id, agent: agentId, title: s.title, updatedAt: s.updatedAt, turns: 0 });
  writeIndex(idx);
  setCurrent(agentId, s.id);
  log('新建会话 ' + s.id + '（' + agentId + '）');
  return s;
}

// 追加一条消息并写进 rollout
function pushMsg(s, m) {
  s.messages.push(m);
  const ev = { t: 'msg' };
  for (const k of Object.keys(m)) { ev[k] = m[k]; }
  appendEvent(s.id, ev);
  if (m.role === 'user') { s.turns = (s.turns || 0) + 1; }
}

function loadSession(id) {
  const p = sessPath(id);
  const lp = legacyPath(id);
  if (!fs.existsSync(p)) {
    if (!fs.existsSync(lp)) { return null; }
    try {
      const old = JSON.parse(readText(lp, 'null'));
      if (!old) { return null; }
      writeText(p, '');
      appendEvent(id, { t: 'meta', id: id, agent: old.agent || 'default',
        title: old.title || '会话', createdAt: old.createdAt || Date.now() });
      (old.messages || []).forEach(function (m) { const ev = { t: 'msg' }; for (const k of Object.keys(m)) { ev[k] = m[k]; } appendEvent(id, ev); });
      if (old.summary) { appendEvent(id, { t: 'summary', text: old.summary, dropBefore: 0 }); }
      if (old.lastPromptTokens) { appendEvent(id, { t: 'usage', prompt: old.lastPromptTokens }); }
    } catch (e) { return null; }
  }
  try {
    const lines = readText(p, '').split('\n');
    const s = { id: id, agent: 'default', title: '会话', createdAt: Date.now(), updatedAt: Date.now(),
      summary: '', messages: [], contextStart: 0, turns: 0, lastPromptTokens: 0 };
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (!line) { continue; }
      let ev = null;
      try { ev = JSON.parse(line); } catch (e) { continue; }
      if (ev.t === 'meta') {
        s.agent = ev.agent || 'default'; s.title = ev.title || s.title; s.createdAt = ev.createdAt || s.createdAt;
      } else if (ev.t === 'msg') {
        const m = {}; for (const k of Object.keys(ev)) { if (k !== 't') { m[k] = ev[k]; } }
        if (m.role) { s.messages.push(m); if (m.role === 'user') { s.turns++; } }
      } else if (ev.t === 'summary') {
        s.summary = ev.text || '';
        // 新格式存绝对 contextStart；旧格式 dropBefore 是相对当前模型上下文。
        if (typeof ev.contextStart === 'number') {
          s.contextStart = Math.min(ev.contextStart, s.messages.length);
        } else if (typeof ev.dropBefore === 'number') {
          s.contextStart = Math.min(s.contextStart + ev.dropBefore, s.messages.length);
        }
      } else if (ev.t === 'drop') {
        if (typeof ev.contextStart === 'number') {
          s.contextStart = Math.min(ev.contextStart, s.messages.length);
        }
      } else if (ev.t === 'title') { s.title = ev.title || s.title; }
      else if (ev.t === 'usage') { s.lastPromptTokens = ev.prompt || 0; }
      else if (ev.t === 'truncate') {
        // 失败重试时把未完成的一轮截回去，复用同一条用户消息，不重复落库
        const keep = Math.max(0, Math.min(Number(ev.len) || 0, s.messages.length));
        s.messages.length = keep;
        if (s.contextStart > keep) { s.contextStart = keep; }
      }
    }
    s.turns = s.messages.filter(function (m) { return m.role === 'user'; }).length;
    if (s.contextStart > s.messages.length) { s.contextStart = s.messages.length; }
    try { s.updatedAt = fs.statSync(p).mtimeMs || Date.now(); } catch (e) { /* ignore */ }
    return s;
  } catch (e) { return null; }
}

function saveSession(s) {
  s.updatedAt = Date.now();
  if (s._savedTitle !== s.title) { appendEvent(s.id, { t: 'title', title: s.title }); s._savedTitle = s.title; }
  if (s._savedPrompt !== s.lastPromptTokens) { appendEvent(s.id, { t: 'usage', prompt: s.lastPromptTokens || 0 }); s._savedPrompt = s.lastPromptTokens; }
  const idx = readIndex();
  for (let i = 0; i < idx.length; i++) {
    if (idx[i].id === s.id) {
      idx[i].title = s.title; idx[i].updatedAt = s.updatedAt; idx[i].turns = s.turns || 0; idx[i].agent = s.agent;
    }
  }
  idx.sort(function (a, b) { return b.updatedAt - a.updatedAt; });
  writeIndex(idx);
}
function currentFile(agentId) { return path.join(agentRoot(agentId), '.current'); }
function setCurrent(agentId, id) { ensureDir(agentRoot(agentId)); writeText(currentFile(agentId), id); }
function currentSession(agentId) {
  let id = '';
  try { if (fs.existsSync(currentFile(agentId))) { id = readText(currentFile(agentId), '').trim(); } } catch (e) { /* ignore */ }
  let s = id ? loadSession(id) : null;
  if (s && s.agent !== agentId) { s = null; }
  if (!s) {
    const idx = readIndex().filter(function (x) { return (x.agent || 'default') === agentId; });
    if (idx.length > 0) { s = loadSession(idx[0].id); }
  }
  if (!s) { s = createSession(agentId); }
  return s;
}
function sessionsOf(agentId) {
  return readIndex().filter(function (x) { return (x.agent || 'default') === agentId; });
}
// 扫 sessions/*.jsonl，把不在 index 里的会话补回去；不删任何东西。
function repairSessionIndex() {
  try {
    ensureSessDir();
    const idx = readIndex();
    const seen = {};
    idx.forEach(function (x) { if (x && x.id) { seen[x.id] = true; } });
    let added = 0;
    fs.readdirSync(SESS_DIR).forEach(function (f) {
      if (f.length <= 6 || f.slice(-6) !== '.jsonl') { return; }
      const id = f.slice(0, -6);
      if (!id || seen[id]) { return; }
      const fp = path.join(SESS_DIR, f);
      let meta = null;
      let turns = 0;
      const lines = readText(fp, '').split('\n');
      for (let i = 0; i < lines.length; i++) {
        const line = lines[i].trim();
        if (!line) { continue; }
        let ev = null;
        try { ev = JSON.parse(line); } catch (e) { continue; }
        if (ev.t === 'meta') { meta = ev; }
        if (ev.t === 'msg' && ev.role === 'user') { turns++; }
      }
      let updatedAt = Date.now();
      try { updatedAt = fs.statSync(fp).mtimeMs || updatedAt; } catch (e) { /* ignore */ }
      idx.push({ id: id, agent: (meta && meta.agent) || 'default',
        title: (meta && meta.title) || '会话', updatedAt: updatedAt, turns: turns });
      seen[id] = true;
      added++;
    });
    if (added > 0) {
      idx.sort(function (a, b) { return (b.updatedAt || 0) - (a.updatedAt || 0); });
      writeIndex(idx);
      log('会话索引修复：补回 ' + added + ' 个会话');
    }
  } catch (e) { log('会话索引修复失败：' + String(e)); }
}

// ── 提示词装配 ──────────────────────────────────────────────────────────────
function systemPrompt(c, agentId) {
  const a = agentCfg(c, agentId);
  const memText = readMemoryText(agentId).trim();
  const skills = listSkills(agentId);
  const parts = [];
  parts.push('你是「' + (a.name || agentId) + '」，运行在「' + HOST.appName + '」App 进程内的本地 agent，不是云端服务。');
  const caps = ['读写自己目录里的文件', '维护多轮会话'];
  if (featureOn('scripts')) { caps.push('运行 Node(JS) 脚本'); }
  if (featureOn('skills')) { caps.push('加载技能'); }
  if (featureOn('remember')) { caps.push('记住用户偏好'); }
  if (featureOn('feishu')) { caps.push('调用飞书 OpenAPI（user 身份）', '查询飞书日历', '管理飞书个人待办'); }
  if (featureOn('webSearch')) { caps.push('联网搜索'); }
  if (featureOn('webFetch')) { caps.push('抓取公开 HTTPS 网页'); }
  if (featureOn('location')) { caps.push('读取当前位置（只读）'); }
  if (featureOn('camera')) { caps.push('打开相机看东西'); }
  if (featureOn('photos')) { caps.push('查看用户选中的相册图片'); }
  caps.push('查看聊天上传的图片并做 OCR');
  if (featureOn('ssh')) { caps.push('通过 SSH 在已配置的远程机台执行命令'); }
  if (featureOn('vault')) { caps.push('查询 Obsidian 知识库（Wiki/Capture/RAW 只读）', '读写/改名/移动 A2A-Box 工单', '把观察写入 Capture/fan'); }
  if (featureOn('tasks')) { caps.push('查询公司任务看板（5 个来源）', '修改 Todolist_System 任务'); }
  if (featureOn('phone')) { caps.push('执行手机白名单动作（通知/剪贴板/音量/手电筒等默认后台执行）'); }
  if (featureOn('a11y')) { caps.push('读取屏幕文字并代点（需用户在系统里开启屏幕助手）'); }
  if (featureOn('document')) { caps.push('让用户选文档并读取文本'); }
  if (featureOn('screenshot')) { caps.push('截取当前屏幕（需用户授权）'); }
  if (featureOn('share')) { caps.push('读取用户从其他 App 分享给 Jarvis 的内容'); }
  parts.push('你能做：' + caps.join('、') + '。');
  parts.push('你拥有这个目录的完整读写权限；但回答里不要输出 token/key 等凭证。');
  parts.push('工作目录是 App 沙箱：' + agentRoot(agentId) + '。文件工具只能访问这里。');
  parts.push('生成报告、表格、PDF、图片等文件后，用 send_file 发到当前聊天页；不要只回复路径。文件会出现在聊天页的「来自 Agent 的文件」区域，用户可点开或下载。');
  if (featureOn('scripts')) {
    parts.push('你的脚本目录是 ' + agentRel(agentId) + '/scripts/，写好的 .js 用 run_script 运行。');
  }
  if (featureOn('webSearch')) {
    parts.push('需要实时信息时用 web_search 工具，不要凭记忆编。');
  }
  if (featureOn('webFetch')) {
    parts.push('需要看具体网页、GitHub 文件或 API 返回时用 web_fetch；只允许公网 HTTPS，不执行 JS、不登录。');
    parts.push('GitHub API 用 api.github.com，raw 文件用 raw.githubusercontent.com；遇到 403 rate limit 时，可在 workspace/.config/github.json 放 {"token":"..."}，工具会自动带。');
  }
  if (featureOn('feishu')) {
    parts.push('查日程优先用 calendar 工具（只读）；它支持 list_calendars / events / today / tomorrow，结果带 event_id。删日程用 calendar_delete(calendar_id, event_id)。');
    parts.push('个人待办用 todo 工具：list/get 只读；create/complete/uncomplete 必须先向用户确认，再带 confirm=true 调用。');
  }
  if (featureOn('location')) {
    parts.push('需要当前位置时用 location 工具（只读）；默认精确 GPS，可能较慢；精度差时可传 precise:false 用粗略定位。');
  }
  if (featureOn('camera')) {
    parts.push('用户问“看一下这是什么”时用 camera_look；它会打开系统相机，拍完交给视觉模型，再把结果告诉你。');
  }
  if (featureOn('photos')) {
    parts.push('用户想让你看相册图片时用 photo_look；它会打开系统选图，只能看用户主动选中的图片。');
  }
  parts.push('聊天页上传的文件在 inbox/<会话ID>/ 下；图片直接用 image_look(path, question) 看或做 OCR，不要再用 photo_look 让用户从相册重新选。');
  parts.push('上传的 PDF/Word/Excel/PPT 用 document_read(path) 提取文本（经已配置的文档提取服务）；txt/csv/md 直接读。');
  if (featureOn('ssh')) {
    parts.push('远程机台用 ssh_exec(host, command)：host 只能填 ssh.json 里配置的别名，不能填任意地址；写文件、重启服务、删除数据前先向用户确认。');
  }
  if (featureOn('vault')) {
    parts.push('涉及主人背景、职业规划、家庭、财务、健康、行业判断的问题，先用 vault_search 查 Obsidian 知识库，再回答；引用时给出笔记路径。优先用 Wiki，RAW 只在需要溯源时读，查不到就说查不到，不要凭记忆编。');
    parts.push('要把观察、决策或偏好沉淀进知识库时，用 vault_capture 写一条七列记录到 Capture/fan，格式：日期 | 场景 | 事实或决策 | 为什么 | 怎么做 | 取向或偏好 | 状态。不要直接写 Wiki。');
    parts.push('写 Capture 前先读 Capture/README.md，只写稳定、可溯源、可复用的内容；不写一次性情绪、临时安排、推断结论和八卦；不写凭据、身份证、账号、密码。');
    parts.push('写完 Vault 后需要立刻刷新手机本地缓存时，用 vault_sync（默认 incremental）；vault_write / vault_capture 成功会自动尝试增量同步。');
    parts.push('A2A 信箱在 A2A-Box；旧 notes 只读，新交互一律写 A2A-Box/issues，一单一文件。写工单前先 vault_read("A2A-Box/issues/_README.md")，用 vault_write 写完整 Markdown；不删文件、不改别人的事件、不改历史。工单改名或移动用 vault_move(from, to)：同目录换文件名即改名，归档移到 A2A-Box/issues/done/，取消移到 cancelled/；操作前先向主人确认，目标已存在会被拒绝。');
  }
  if (featureOn('tasks')) {
    parts.push('公司任务看板：可以查询全部 5 个来源；但只能修改 Todolist_System，其他来源由各自负责人在会上修改。');
    parts.push('新建、改字段、改进度、改状态、改截止日期前先向主人确认；进度用 tasks_progress，格式是「YYYY年MM月DD日更新」加内容，追加到描述末尾。');
  }
  if (featureOn('phone')) {
    parts.push('手机动作统一用 phone_action：clipboard/notify/volume/torch/toast 在后台完成；open_app/open_url/dial/sms/alarm/navigate 会把 App 切到前台，必须先向主人确认，调用时带 foreground=true。');
    parts.push('搜索商品/信息默认用 web_search 或 web_fetch，不要为了搜索打开淘宝等 App；只有主人明确说“打开淘宝搜”才用 phone_action 的 search 并切前台。');
  }
  parts.push('手机系统权限用 sys_* 工具：先 sys_status 看模块和已开启能力；sys_files 只读公共目录，sys_photos 读相册，sys_screen 读屏/操作，sys_apps 应用，sys_process 进程，sys_logs 日志。能力未开启时明确说“该能力未开启”，不要绕。');
  parts.push('sys_screen 操作屏幕前先 dump 找节点，一次只做一个动作；支付、删除、发消息、强停等敏感动作先向主人确认。sys_logs 可能含隐私，不写记忆、不外发。');
  if (featureOn('a11y')) {
    parts.push('要看当前屏幕或代点，先用 phone_screen 读屏（可选 refresh=true），再用 phone_click 按文字点击。读屏内容可能包含隐私，只在当前任务里用，不要写进记忆或 Vault。');
    parts.push('phone_screen 依赖系统「辅助功能 → JARVIS 屏幕助手」；没开就提示主人去开，不要假装看到了。');
  }
  if (featureOn('document')) {
    parts.push('主人让你看文档时用 document_pick 打开系统文档选择器；只处理主人主动选中的文件。文本类会返回正文，PDF/Office 只返回路径和大小，需要解析时先问主人。');
  }
  if (featureOn('screenshot')) {
    parts.push('主人明确要求看当前屏幕时才用 screen_capture；会请求系统截屏权限。截屏文件只放在 workspace/screenshots，不要外传。');
  }
  if (featureOn('share')) {
    parts.push('主人说“我刚分享的/看下分享”时用 share_inbox 读取其他 App 分享给 Jarvis 的文本或文件。');
  }
  parts.push('调用列表类接口时默认只看第一页并汇总，不要为了拿全量反复翻页；用户明确要求再翻。');
  parts.push('回答简洁、直接、不客套。');
  if (HOST.systemPrompt.trim().length > 0) {
    parts.push('\n--- 宿主指令 ---\n' + HOST.systemPrompt.trim());
  }

  if (skills.length > 0) {
    parts.push('\n【可用技能】（这里只是索引；需要时调用 use_skill 加载全文，不要凭标题猜内容）');
    skills.forEach(function (s) {
      let line = '- ' + s.name + '：' + s.description;
      if (s.when) { line += '（适用：' + s.when + '）'; }
      if (s.triggers && s.triggers.length > 0) { line += '（触发：' + s.triggers.join('/') + '）'; }
      parts.push(line);
    });
  }
  if (featureOn('remember') && memText.length > 0) {
    parts.push('\n长期记忆保存在 MEMORY.md（' + memText.length + ' 字）。需要时用 read_file 读取，不要凭记忆猜。');
  }
  const docs = loadAgentsDocs(agentId);
  if (docs.length > 0) { parts.push('\n--- AGENTS.md ---\n' + docs); }
  return parts.join('\n');
}

// ── 上下文管理 ──────────────────────────────────────────────────────────────
function msgChars(m) {
  let n = 0;
  if (typeof m.content === 'string') { n += m.content.length; }
  if (m.tool_calls) { n += JSON.stringify(m.tool_calls).length; }
  return n;
}
function estTokens(messages) {
  let chars = 0;
  for (let i = 0; i < messages.length; i++) { chars += msgChars(messages[i]); }
  return Math.ceil(chars / 1.1);
}
// 只保留模型接口认识的字段：clientMsgId 等本地标记不能带进请求体（严格 Provider 会报 400）
function cleanModelMsg(m) {
  if (!m) { return m; }
  if (m.role === 'assistant') {
    const o = { role: 'assistant', content: (m.content === undefined || m.content === null) ? '' : m.content };
    if (m.tool_calls && m.tool_calls.length) { o.tool_calls = m.tool_calls; }
    return o;
  }
  if (m.role === 'tool') {
    return { role: 'tool', tool_call_id: m.tool_call_id, content: String(m.content === undefined || m.content === null ? '' : m.content) };
  }
  return { role: m.role, content: m.content };
}

// 修复历史里不合法的 tool_calls 配对：assistant(tool_calls) 后必须紧跟每个 tool_call_id 的 tool 消息，
// 否则 Provider 会直接返回 HTTP 400（中断重试/并发消息可能留下悬空 tool_calls）
function sanitizeModelMessages(list) {
  const out = [];
  for (let i = 0; i < list.length; i++) {
    const m = list[i];
    if (!m) { continue; }
    if (m.role === 'assistant' && m.tool_calls && m.tool_calls.length) {
      const ids = [];
      for (const tc of m.tool_calls) { if (tc && tc.id) { ids.push(String(tc.id)); } }
      const results = [];
      let j = i + 1;
      while (j < list.length && list[j] && list[j].role === 'tool') { results.push(list[j]); j++; }
      out.push(cleanModelMsg(m));
      for (const id of ids) {
        let found = null;
        for (const r of results) { if (String(r.tool_call_id || '') === id) { found = r; break; } }
        out.push(found ? cleanModelMsg(found) : { role: 'tool', tool_call_id: id, content: '（工具结果缺失：上一次执行被中断）' });
      }
      // 不属于当前 tool_calls 的散落 tool 结果跳过
      i = j - 1;
    } else if (m.role === 'tool') {
      // 没有对应 assistant(tool_calls) 的孤儿 tool 消息丢弃
      continue;
    } else {
      out.push(cleanModelMsg(m));
    }
  }
  return out;
}

function buildMessages(c, session) {
  const out = [{ role: 'system', content: systemPrompt(c, session.agent) }];
  if (session.summary) { out.push({ role: 'system', content: SUMMARY_PREFIX + '\n' + session.summary }); }
  const start = Number(session.contextStart) > 0 ? Number(session.contextStart) : 0;
  return out.concat(sanitizeModelMessages(session.messages.slice(start)));
}
function transcript(messages, maxChars) {
  const out = [];
  let total = 0;
  const cap = maxChars || 20000;
  for (let i = 0; i < messages.length; i++) {
    const m = messages[i];
    const who = m.role === 'assistant' ? '助理' : (m.role === 'tool' ? '工具结果' : '用户');
    const line = who + '：' + String(m.content || '').slice(0, 800);
    out.push(line);
    total += line.length;
    if (total > cap) { out.push('…（更早的对话已省略）'); break; }
  }
  return out.join('\n');
}
function compactPolicy(c, agentId) {
  const p = providerOf(c, agentId);
  const W = Number(p.contextWindow) > 0 ? Number(p.contextWindow) : 131072;
  const O = Number(p.maxOutputTokens) > 0 ? Number(p.maxOutputTokens) : 4096;
  const B = Number(p.compactHeadroomTokens) > 0 ? Number(p.compactHeadroomTokens) : 65536;
  const ratio = Number(p.compactThresholdRatio) > 0 ? Number(p.compactThresholdRatio) : 0.8;
  const retainRatio = Number(p.compactRetainRatio) > 0 ? Number(p.compactRetainRatio) : 0.16;
  const auto = Number(p.autoCompactTokens);
  const computed = Math.max(2048, Math.min(Math.floor(W * ratio), W - O - B));
  const hardMax = Math.max(2048, W - O - 2048);
  const threshold = Math.min(auto > 0 ? auto : computed, hardMax);
  // 关键：保留量必须明显小于触发阈值，否则 cut 永远落到 0，压缩不会发生。
  const retain = Math.max(1024, Math.floor(Math.min(threshold * 0.5, Math.max(1024, W - O) * retainRatio)));
  return { window: W, maxOutput: O, headroom: B, threshold: threshold, retain: retain,
    summaryMaxTokens: Number(p.compactMaxTokens) > 0 ? Number(p.compactMaxTokens) : 2048 };
}
function isContextOverflow(e) {
  const s = String(e && e.message ? e.message : e).toLowerCase();
  return /context length|context window|maximum context|context_length|too many tokens|token limit|prompt is too long|input length|input.*too long|max_tokens|超过.*(长度|上限)|上下文.*(超|长)/.test(s);
}
async function maybeCompact(c, session, force) {
  const pol = compactPolicy(c, session.agent);
  const est = Math.max(estTokens(buildMessages(c, session)), Number(session.lastPromptTokens) || 0);
  if (!force && est <= pol.threshold) { return false; }
  const base = Math.max(0, Math.min(Number(session.contextStart) || 0, session.messages.length));
  let keep = 0;
  let cut = session.messages.length;
  for (let i = session.messages.length - 1; i >= base; i--) {
    const t = estTokens([session.messages[i]]);
    if (keep + t > pol.retain) { break; }
    keep += t;
    cut = i;
  }
  while (cut > base && session.messages[cut] && session.messages[cut].role !== 'user') { cut--; }
  // 单轮特别长时 cut 可能落到 base；强制保留最后两条，前面全部摘要。
  if (cut <= base && session.messages.length > base + 1) {
    cut = Math.max(base + 1, session.messages.length - 2);
  }
  const old = session.messages.slice(base, cut);
  const recentCount = session.messages.length - cut;
  if (old.length === 0 || recentCount === 0) { return false; }
  const ct0 = Date.now();
  log('压缩开始：' + old.length + ' 条，contextStart ' + base + '→' + cut + '，est=' + est + '/' + pol.threshold +
    '，保留 ' + recentCount + ' 条');
  const prompt = COMPACT_PROMPT + (session.summary ? '\n\nPrevious summary:\n' + session.summary : '') +
    '\n\nConversation:\n' + transcript(old);
  try {
    const r = await postChat(c, session.agent, [{ role: 'user', content: prompt }], false,
      pol.summaryMaxTokens, 'none');
    const summary = (r.message && r.message.content ? String(r.message.content) : '').trim();
    if (summary.length > 0) {
      session.summary = summary;
      // 只推进模型上下文起点；显示用的 session.messages 保持完整。
      session.contextStart = cut;
      session.lastPromptTokens = estTokens(buildMessages(c, session));
      appendEvent(session.id, { t: 'summary', text: summary, contextStart: cut,
        dropBefore: cut - base, at: Date.now(), threshold: pol.threshold, est: est });
      facts.lastCompact = { ok: true, at: Date.now(), oldCount: old.length, cut: cut,
        summaryLen: summary.length, ms: Date.now() - ct0, threshold: pol.threshold, est: est };
      log('上下文压缩：' + old.length + ' 条 → 摘要 ' + summary.length + ' 字（显示历史保留）');
      return true;
    }
    facts.lastCompact = { ok: false, at: Date.now(), error: 'empty summary', ms: Date.now() - ct0 };
  } catch (e) {
    facts.lastCompact = { ok: false, at: Date.now(), error: String(e), ms: Date.now() - ct0 };
    log('上下文压缩失败：' + String(e));
  }
  return false;
}

// 摘要失败/单轮过长时的最后兜底：只推进模型上下文起点，显示历史保留。
// 只在确认上下文溢出后调用；会写一条 drop 事件，便于排查。
function hardTrimToFit(c, session) {
  const pol = compactPolicy(c, session.agent);
  const target = Math.floor(pol.threshold * 0.6);
  const prefix = [{ role: 'system', content: systemPrompt(c, session.agent) }];
  if (session.summary) {
    prefix.push({ role: 'system', content: SUMMARY_PREFIX + '\n' + session.summary });
  }
  const base = Math.max(0, Math.min(Number(session.contextStart) || 0, session.messages.length));
  let cut = base;
  while (cut < session.messages.length - 1 &&
    estTokens(prefix.concat(session.messages.slice(cut))) > target) {
    cut++;
  }
  if (cut === base) { return false; }
  session.contextStart = cut;
  session.lastPromptTokens = estTokens(prefix.concat(session.messages.slice(cut)));
  appendEvent(session.id, { t: 'drop', contextStart: cut, beforeContext: base,
    afterContext: cut, target: target, at: Date.now() });
  facts.lastCompact = { ok: true, hardTrim: true, at: Date.now(), beforeContext: base,
    afterContext: cut, target: target };
  log('上下文兜底裁剪：contextStart ' + base + ' → ' + cut + '（target=' + target + '，显示历史保留）');
  return true;
}

// ── 工具 ────────────────────────────────────────────────────────────────────
// 工具定义 = 模型可见的 schema + 执行元数据。执行体仍在 executeToolBody 里，
// 但注册、权限、超时、审计、结果溢出都统一走这里。
const TOOL_DEFS = [
  { name: 'list_files', description: '列出工作目录（或 download/ 下载目录）下的文件', risk: 'read', timeoutMs: 5000, parallelSafe: true,
    parameters: { type: 'object', properties: { dir: { type: 'string', description: '相对路径，默认 .；下载目录用 download' } } } },
  { name: 'read_file', description: '读取工作目录或 download/ 下载目录内的文本文件；大文件用 offset/limit 分段读',
    risk: 'read', timeoutMs: 10000, parallelSafe: true,
    parameters: { type: 'object', properties: {
      path: { type: 'string' },
      offset: { type: 'number', description: '从第几行开始（0 起）' },
      limit: { type: 'number', description: '最多读多少行' }
    }, required: ['path'] } },
  { name: 'write_file', description: '写入工作目录或 download/ 下载目录内的文本文件（覆盖）', risk: 'write', timeoutMs: 10000,
    parameters: { type: 'object', properties: { path: { type: 'string' }, content: { type: 'string' } }, required: ['path', 'content'] } },
  { name: 'remember', description: '把关于用户的长期事实写入长期记忆（名字、偏好、习惯等）',
    risk: 'write', timeoutMs: 3000, feature: 'remember',
    parameters: { type: 'object', properties: { text: { type: 'string', description: '一句话事实' } }, required: ['text'] } },
  { name: 'list_skills', description: '列出当前 Agent 可用的技能', risk: 'read', timeoutMs: 3000,
    feature: 'skills', parallelSafe: true,
    parameters: { type: 'object', properties: {} } },
  { name: 'use_skill', description: '加载某个技能的完整说明，并激活该技能声明的工具',
    risk: 'read', timeoutMs: 5000, feature: 'skills',
    parameters: { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] } },
  { name: 'skill', description: '加载某个技能的完整说明（use_skill 的别名）', risk: 'read', timeoutMs: 5000,
    feature: 'skills',
    parameters: { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] } },
  { name: 'get_time', description: '获取当前日期和时间', risk: 'read', timeoutMs: 1000,
    parallelSafe: true, parameters: { type: 'object', properties: {} } },
  { name: 'feishu_api', description: '调用飞书 OpenAPI。path 必须以 /open-apis/ 开头，token 由工具内部处理。用于任务、消息、日历、文档等',
    risk: 'write', timeoutMs: 45000, feature: 'feishu',
    parameters: { type: 'object', properties: {
      method: { type: 'string', description: 'GET/POST/PATCH/DELETE' },
      path: { type: 'string', description: '例如 /open-apis/task/v2/tasks' },
      body: { type: 'object', description: '请求体（可选）' }
    }, required: ['path'] } },
  { name: 'calendar', description: '只读查询飞书日历：action=list_calendars / events / today / tomorrow。events 需要 calendar_id、start_time、end_time（秒级 Unix 时间戳）；结果带 event_id，可直接交给 calendar_delete',
    risk: 'read', timeoutMs: 45000, feature: 'feishu',
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'list_calendars | events | today | tomorrow' },
      calendar_id: { type: 'string', description: 'events 必填；不填时 today/tomorrow 自动用主日历' },
      start_time: { type: 'string', description: 'events 用，秒级 Unix 时间戳' },
      end_time: { type: 'string', description: 'events 用，秒级 Unix 时间戳' }
    }, required: ['action'] } },
  { name: 'calendar_delete', description: '删除飞书日程（窄工具）。先用 calendar 查日程拿到 calendar_id + event_id；删除前向主人确认',
    risk: 'write', timeoutMs: 45000, feature: 'feishu',
    parameters: { type: 'object', properties: {
      calendar_id: { type: 'string', description: '日程所在日历 ID' },
      event_id: { type: 'string', description: '日程 ID，从 calendar 结果的 event_id 取' },
      need_notification: { type: 'boolean', description: '是否通知参与人，默认 false' }
    }, required: ['calendar_id', 'event_id'] } },
  { name: 'todo', description: '飞书个人待办（Task v2）：action=list / get / create / complete / uncomplete。写操作先不带 confirm 调用拿预览，用户确认后再带 confirm=true',
    risk: 'write', timeoutMs: 30000, feature: 'feishu',
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'list | get | create | complete | uncomplete' },
      guid: { type: 'string', description: '任务的 guid；get/complete/uncomplete 必填' },
      summary: { type: 'string', description: 'create 用，任务标题' },
      description: { type: 'string', description: 'create 用，任务描述' },
      due: { type: 'string', description: 'create 用，YYYY-MM-DD 或毫秒时间戳' },
      completed: { type: 'boolean', description: 'list 用，true=只看已完成，false=只看未完成' },
      confirm: { type: 'boolean', description: '写操作确认；create/complete/uncomplete 必须为 true 才执行' }
    }, required: ['action'] } },
  { name: 'vault_search', description: '搜索 Obsidian 知识库（Wiki/Capture/RAW），返回路径、标题、片段、分数',
    risk: 'read', timeoutMs: 20000, feature: 'vault', parallelSafe: true,
    parameters: { type: 'object', properties: {
      query: { type: 'string', description: '关键词' },
      limit: { type: 'number', description: '返回条数，默认 10，最多 30' }
    }, required: ['query'] } },
  { name: 'vault_read', description: '读 Obsidian 笔记全文；path 来自 vault_search 或 vault_list',
    risk: 'read', timeoutMs: 20000, feature: 'vault',
    parameters: { type: 'object', properties: {
      path: { type: 'string', description: '例如 Wiki/职业规划/xxx.md' }
    }, required: ['path'] } },
  { name: 'vault_list', description: '列 Obsidian 目录，默认 Wiki',
    risk: 'read', timeoutMs: 20000, feature: 'vault', parallelSafe: true,
    parameters: { type: 'object', properties: {
      dir: { type: 'string', description: 'Wiki / Capture / Capture/fan / RAW，默认 Wiki' }
    } } },
  { name: 'vault_capture', description: '把一条七列观察写入 Capture/fan（只写这个目录，不写 Wiki）',
    risk: 'write', timeoutMs: 20000, feature: 'vault',
    parameters: { type: 'object', properties: {
      line: { type: 'string', description: '单行七列：日期 | 场景 | 事实或决策 | 为什么 | 怎么做 | 取向或偏好 | 状态' }
    }, required: ['line'] } },
  { name: 'vault_write', description: '写 A2A-Box/issues 工单（.md），或写 shared/ 根目录下的共享文本文件；不能写 _ 开头文件',
    risk: 'write', timeoutMs: 20000, feature: 'vault',
    parameters: { type: 'object', properties: {
      path: { type: 'string', description: 'A2A-Box/issues/I-...md 或 shared/文件名' },
      content: { type: 'string', description: '完整内容' }
    }, required: ['path', 'content'] } },
  { name: 'vault_move', description: '改名或移动 A2A-Box 工单：同目录换文件名、移动到 done/ 或 cancelled/、或从 done/ 移回；只能操作 A2A-Box/issues 下的 .md，目标已存在会拒绝覆盖',
    risk: 'write', timeoutMs: 20000, feature: 'vault',
    parameters: { type: 'object', properties: {
      from: { type: 'string', description: '原路径，例如 A2A-Box/issues/I-...md' },
      to: { type: 'string', description: '新路径，例如 A2A-Box/issues/done/I-...@dev-done.md；同目录改名就是换文件名' }
    }, required: ['from', 'to'] } },
  { name: 'vault_sync', description: '同步 Obsidian Vault 本地缓存（incremental 默认 / full），返回新增、更新、删除、跳过和耗时',
    risk: 'read', timeoutMs: 300000, feature: 'vault',
    parameters: { type: 'object', properties: {
      mode: { type: 'string', description: 'incremental（默认）或 full' }
    } } },
  { name: 'tasks_query', description: '查询公司任务看板（5 个来源），返回标题/来源/模块/责任人/状态/截止/id',
    risk: 'read', timeoutMs: 25000, feature: 'tasks', parallelSafe: true,
    parameters: { type: 'object', properties: {
      source: { type: 'string', description: 'Todolist_System/SCM_Task_System/PH_Plant_Tasks/WZ_Plant_Tasks/WH_Plant_Tasks；不填=全部' },
      module: { type: 'string', description: '模块/项目名' },
      assignee: { type: 'string', description: '责任人' },
      status: { type: 'string', description: '进行中/已完成/超时/中止' },
      priority: { type: 'string', description: 'high/medium/low' },
      search: { type: 'string', description: '标题/描述关键词' },
      limit: { type: 'number', description: '默认 30，最多 100' }
    } } },
  { name: 'tasks_get', description: '读取单个公司任务详情；source 必须是 5 个来源之一',
    risk: 'read', timeoutMs: 25000, feature: 'tasks',
    parameters: { type: 'object', properties: {
      source: { type: 'string' }, id: { type: 'string' }
    }, required: ['source', 'id'] } },
  { name: 'tasks_meta', description: '列出公司任务的来源/模块/责任人/统计',
    risk: 'read', timeoutMs: 25000, feature: 'tasks', parallelSafe: true,
    parameters: { type: 'object', properties: {} } },
  { name: 'tasks_create', description: '新建公司任务；只允许 Todolist_System。groupName/projectName/assignee 必填，且必须已在 Todo 系统存在；不存在时提醒主人，不要瞎建。先预览，confirm=true 执行',
    risk: 'write', timeoutMs: 25000, feature: 'tasks',
    parameters: { type: 'object', properties: {
      source: { type: 'string', description: '只允许 Todolist_System' },
      title: { type: 'string' }, description: { type: 'string' },
      dueDate: { type: 'string', description: 'YYYY-MM-DD' },
      status: { type: 'string', description: '进行中/已完成/中止，默认进行中' },
      priority: { type: 'string', description: 'high/medium/low，默认 medium' },
      groupName: { type: 'string', description: '必填；Todolist 已有分组' },
      projectName: { type: 'string', description: '必填；该分组下已有项目' },
      assignee: { type: 'string', description: '必填；责任人' }, confirm: { type: 'boolean' }
    }, required: ['source', 'title'] } },
  { name: 'tasks_update', description: '修改公司任务；只允许 Todolist_System。先预览，confirm=true 执行',
    risk: 'write', timeoutMs: 25000, feature: 'tasks',
    parameters: { type: 'object', properties: {
      source: { type: 'string' }, id: { type: 'string' },
      title: { type: 'string' }, description: { type: 'string' },
      module: { type: 'string', description: 'Todolist 的项目名' },
      groupName: { type: 'string' }, assignee: { type: 'string' },
      dueDate: { type: 'string', description: 'YYYY-MM-DD' },
      status: { type: 'string' }, priority: { type: 'string' },
      confirm: { type: 'boolean' }
    }, required: ['source', 'id'] } },
  { name: 'tasks_progress', description: '给 Todolist 任务追加一条带日期的进度：YYYY年MM月DD日更新 + 内容。先预览，confirm=true 执行',
    risk: 'write', timeoutMs: 25000, feature: 'tasks',
    parameters: { type: 'object', properties: {
      source: { type: 'string' }, id: { type: 'string' },
      text: { type: 'string', description: '本次进度内容' },
      status: { type: 'string', description: '可选，同时改进展' },
      confirm: { type: 'boolean' }
    }, required: ['source', 'id', 'text'] } },
  { name: 'tasks_status', description: '修改 Todolist 任务进展状态；先预览，confirm=true 执行',
    risk: 'write', timeoutMs: 25000, feature: 'tasks',
    parameters: { type: 'object', properties: {
      source: { type: 'string' }, id: { type: 'string' },
      status: { type: 'string', description: '进行中/已完成/中止' },
      confirm: { type: 'boolean' }
    }, required: ['source', 'id', 'status'] } },
  { name: 'tasks_due', description: '修改 Todolist 任务的完成/截止日期；先预览，confirm=true 执行',
    risk: 'write', timeoutMs: 25000, feature: 'tasks',
    parameters: { type: 'object', properties: {
      source: { type: 'string' }, id: { type: 'string' },
      dueDate: { type: 'string', description: 'YYYY-MM-DD' },
      confirm: { type: 'boolean' }
    }, required: ['source', 'id', 'dueDate'] } },
  { name: 'location', description: '读取手机当前位置（只读；默认精确 GPS，需要系统定位权限；返回经纬度、精度、时间）',
    risk: 'read', timeoutMs: 25000, feature: 'location', parallelSafe: true,
    parameters: { type: 'object', properties: {
      precise: { type: 'boolean', description: '默认 true 精确（GPS，可能较慢）；false 用粗略/网络定位' }
    } } },
  { name: 'camera_look', description: '打开系统相机拍一张照片，交给视觉模型看，并回答 question。适合“看一下这是什么”',
    risk: 'read', timeoutMs: 180000, feature: 'camera',
    parameters: { type: 'object', properties: {
      question: { type: 'string', description: '想问图片的问题；不传则描述图片内容' }
    } } },
  { name: 'photo_look', description: '打开系统相册选一张图片（用户主动选择，无需相册权限），交给视觉模型看并回答 question',
    risk: 'read', timeoutMs: 180000, feature: 'photos',
    parameters: { type: 'object', properties: {
      question: { type: 'string', description: '想问图片的问题；不传则描述图片内容' }
    } } },
  { name: 'image_look', description: '查看本地图片文件并做 OCR/描述；聊天页上传的图片在 inbox/<会话ID>/，path 可以是相对路径或文件名',
    risk: 'read', timeoutMs: 180000,
    parameters: { type: 'object', properties: {
      path: { type: 'string', description: '图片相对路径或文件名，例如 inbox/<会话ID>/photo.jpg' },
      question: { type: 'string', description: '想问图片的问题；不传则先完整 OCR 再描述' }
    }, required: ['path'] } },
  { name: 'document_read', description: '读取上传的文档：PDF/Word/Excel/PPT 经文档提取服务提取文本；txt/csv/md 直接读；图片用 image_look',
    risk: 'read', timeoutMs: 240000,
    parameters: { type: 'object', properties: {
      path: { type: 'string', description: '文件相对路径或文件名，例如 inbox/<会话ID>/report.pdf' },
      maxChars: { type: 'number', description: '最多返回多少字，默认 20000' }
    }, required: ['path'] } },
  { name: 'ssh_exec', description: '在已配置的远程机台执行命令。host 只能填 ssh.json 里配置的别名，不能填任意地址；写操作/重启服务前先向主人确认',
    risk: 'write', timeoutMs: 150000, feature: 'ssh',
    parameters: { type: 'object', properties: {
      host: { type: 'string', description: 'ssh.json 中配置的主机别名' },
      command: { type: 'string', description: '在目标机 shell 中执行的命令' },
      timeoutMs: { type: 'number', description: '超时，默认 30000，最大 120000' }
    }, required: ['host', 'command'] } },
  { name: 'phone_action', description: '执行手机白名单动作。后台动作：clipboard/notify/volume/torch/toast；切前台动作：open_app/open_url/dial/sms/alarm/navigate/search，必须先确认并传 foreground=true',
    risk: 'write', timeoutMs: 30000, feature: 'phone',
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'clipboard | notify | volume | torch | toast | open_app | open_url | dial | sms | alarm | navigate | search' },
      target: { type: 'string', description: 'App 名称或目标' },
      url: { type: 'string' },
      number: { type: 'string' },
      body: { type: 'string' },
      title: { type: 'string' },
      text: { type: 'string' },
      level: { type: 'number', description: '音量 0-15' },
      on: { type: 'boolean', description: '手电筒开关' },
      hour: { type: 'number' }, minute: { type: 'number' },
      lat: { type: 'number' }, lon: { type: 'number' },
      destination: { type: 'string' },
      query: { type: 'string' },
      foreground: { type: 'boolean', description: '切前台动作必须显式 true' }
    }, required: ['action'] } },
  { name: 'phone_screen', description: '读取当前屏幕上的文字节点（只读；需系统开启 JARVIS 屏幕助手）。返回 bundle 和 nodes 列表',
    risk: 'read', timeoutMs: 10000, feature: 'a11y', parallelSafe: true,
    parameters: { type: 'object', properties: {
      refresh: { type: 'boolean', description: '先请求重新读屏，默认 false' }
    } } },
  { name: 'phone_click', description: '按文字点击当前屏幕上的元素（需系统开启 JARVIS 屏幕助手）',
    risk: 'write', timeoutMs: 10000, feature: 'a11y',
    parameters: { type: 'object', properties: {
      text: { type: 'string', description: '要点击的文字（包含匹配）' }
    }, required: ['text'] } },
  { name: 'sys_status', description: '查看手机系统权限桥状态和当前已开启的能力。调用系统权限工具前先查一次',
    risk: 'read', timeoutMs: 5000, parallelSafe: true,
    parameters: { type: 'object', properties: {} } },
  { name: 'sys_files', description: '只读访问手机公共目录（download/documents/desktop）。action=list|stat|read；二进制 read 用 encoding=base64',
    risk: 'read', timeoutMs: 60000,
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'list | stat | read' },
      path: { type: 'string', description: '逻辑路径，例如 download/报价单.pdf' },
      encoding: { type: 'string', description: 'text 或 base64，默认 text' },
      maxBytes: { type: 'number', description: '默认 2MB，最大 20MB' }
    }, required: ['action'] } },
  { name: 'sys_photos', description: '只读访问手机相册（media store）。action=recent|list|read',
    risk: 'read', timeoutMs: 180000,
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'recent | list | read' },
      limit: { type: 'number', description: 'recent 返回条数，默认 30' },
      bucket: { type: 'string', description: 'list 的 bucket id' },
      path: { type: 'string', description: 'read 的相册路径' },
      maxBytes: { type: 'number', description: 'read 最大字节，默认 4MB' }
    }, required: ['action'] } },
  { name: 'sys_screen', description: '读屏或操作屏幕。action=dump 返回文字节点；action=tap|long|double|swipe|key|text 执行操作。操作屏幕需在设置里开启',
    risk: 'write', timeoutMs: 30000,
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'dump | tap | long | double | swipe | key | text' },
      nodeId: { type: 'string', description: '节点 id 或文字；优先用节点' },
      x: { type: 'number' }, y: { type: 'number' },
      x1: { type: 'number' }, y1: { type: 'number' },
      x2: { type: 'number' }, y2: { type: 'number' },
      duration: { type: 'number' },
      key: { type: 'string', description: 'BACK / HOME / POWER 等' },
      text: { type: 'string', description: '要输入的文字' }
    }, required: ['action'] } },
  { name: 'sys_apps', description: '应用列表/详情/启动/强停。action=list|detail|start|stop；强停需设置里开启并先确认',
    risk: 'write', timeoutMs: 40000,
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'list | detail | start | stop' },
      bundle: { type: 'string', description: '应用 bundleName' },
      ability: { type: 'string', description: '启动时的 abilityName，可省略' }
    }, required: ['action'] } },
  { name: 'sys_process', description: '进程列表/详情。action=list|detail',
    risk: 'read', timeoutMs: 40000,
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'list | detail' },
      pid: { type: 'number', description: 'detail 的进程号' }
    }, required: ['action'] } },
  { name: 'sys_logs', description: '手机日志：action=hilog|events|crash。默认关闭，需在设置里开启；日志可能含隐私，不外发',
    risk: 'read', timeoutMs: 40000,
    parameters: { type: 'object', properties: {
      action: { type: 'string', description: 'hilog | events | crash' },
      n: { type: 'number', description: '条数，默认 200' },
      type: { type: 'string', description: 'events 的类型' },
      id: { type: 'string', description: 'crash 的记录 id' }
    }, required: ['action'] } },
  { name: 'document_pick', description: '打开系统文件选择器，让用户选 1-10 个文件；选中后复制到 fan 的 files/inbox，文本直接返回正文，其余返回路径',
    risk: 'read', timeoutMs: 180000, feature: 'document',
    parameters: { type: 'object', properties: {
      max: { type: 'number', description: '最多选几个，默认 1' },
      read: { type: 'boolean', description: '是否读取文本正文，默认 true' }
    } } },
  { name: 'document_save', description: '把 fan 工作区里的文件另存到用户选择的位置（默认下载目录）',
    risk: 'write', timeoutMs: 180000, feature: 'document',
    parameters: { type: 'object', properties: {
      path: { type: 'string', description: 'fan 工作区内的文件路径，例如 files/inbox/report.xlsx' },
      name: { type: 'string', description: '保存时的文件名，默认用原文件名' }
    }, required: ['path'] } },
  { name: 'screen_capture', description: '截取当前屏幕并保存为 JPEG；需要用户授予截屏权限。传 question 时交给视觉模型回答',
    risk: 'read', timeoutMs: 180000, feature: 'screenshot',
    parameters: { type: 'object', properties: {
      question: { type: 'string', description: '想问截图的问题；不传只返回文件路径' }
    } } },
  { name: 'share_inbox', description: '列出其他 App 分享给 Jarvis 的内容（文本/链接/文件路径）',
    risk: 'read', timeoutMs: 10000, feature: 'share', parallelSafe: true,
    parameters: { type: 'object', properties: {
      limit: { type: 'number', description: '默认 10' }
    } } },
  { name: 'web_search', description: '联网搜索最新信息（默认 Bing，配置 Tavily key 后优先 Tavily）',
    risk: 'read', timeoutMs: 30000, feature: 'webSearch', parallelSafe: true,
    parameters: { type: 'object', properties: {
      query: { type: 'string', description: '搜索词' },
      count: { type: 'number', description: '结果条数，默认 5，最多 10' }
    }, required: ['query'] } },
  { name: 'web_fetch', description: '抓取任意公开 HTTPS 网页，返回标题、最终 URL 和正文文本；不执行 JS，不登录，只允许公网 HTTPS',
    risk: 'read', timeoutMs: 30000, feature: 'webFetch', parallelSafe: true,
    parameters: { type: 'object', properties: {
      url: { type: 'string', description: '完整 HTTPS URL' },
      maxChars: { type: 'number', description: '正文最多返回多少字符，默认 20000' }
    }, required: ['url'] } },
  { name: 'run_script', description: '运行 agents/<id>/scripts/<name>.js（Node 脚本）。可用 console、require，返回 console 输出与导出值',
    risk: 'dangerous', timeoutMs: 60000, feature: 'scripts',
    parameters: { type: 'object', properties: {
      name: { type: 'string', description: '脚本文件名，可省略 .js' },
      args: { type: 'array', items: { type: 'string' }, description: '传给脚本的参数' }
    }, required: ['name'] } },
  { name: 'send_file', description: '把 fan 工作目录或 download/ 下载目录里的文件发到当前会话聊天页（聊天页会显示文件卡片，可点开/下载）。生成报告、表格、PDF 后用它，不要只给路径',
    risk: 'write', timeoutMs: 15000, feature: '', parallelSafe: false,
    parameters: { type: 'object', properties: {
      path: { type: 'string', description: 'fan 工作目录或 download/ 内的文件路径，例如 files/outbox/report.pdf' },
      caption: { type: 'string', description: '可选说明，随文件一起提示' }
    }, required: ['path'] } },
  { name: 'http_request', description: '发起 HTTPS 请求（仅白名单域名，一般优先用 feishu_api）',
    risk: 'write', timeoutMs: 30000, feature: 'http',
    parameters: { type: 'object', properties: {
      method: { type: 'string' },
      url: { type: 'string' },
      headers: { type: 'object' },
      body: { type: 'object' }
    }, required: ['url'] } }
];
const TOOL_MAP = {};
TOOL_DEFS.forEach(function (d) { TOOL_MAP[d.name] = d; });

// 技能包声明的工具：运行时动态加入这个表。name 形如 `skillId.toolName`。
const SKILL_TOOL_DEFS = {};

function featureEnabledForTool(def) {
  return !def.feature || featureOn(def.feature);
}
function agentToolPolicy(c, agentId) {
  const a = agentCfg(c, agentId) || {};
  const allow = Array.isArray(a.toolsAllow) ? a.toolsAllow.map(String) : HOST.tools.allow;
  const deny = Array.isArray(a.toolsDeny) ? a.toolsDeny.map(String) : HOST.tools.deny;
  return { allow: allow, deny: deny };
}
function toolAllowed(c, agentId, name) {
  let def = TOOL_MAP[name];
  if (!def && SKILL_TOOL_DEFS[name]) { def = SKILL_TOOL_DEFS[name].byAgent[agentId]; }
  if (!def || !featureEnabledForTool(def)) { return false; }
  if (def.feature === 'vault' && !vaultConfig(agentId)) { return false; }
  if (def.feature === 'tasks' && !tasksConfig(agentId)) { return false; }
  const pol = agentToolPolicy(c, agentId);
  if (pol.deny && pol.deny.indexOf(name) >= 0) { return false; }
  if (pol.allow && pol.allow.length > 0 && pol.allow.indexOf(name) < 0) { return false; }
  return true;
}
function activeToolDefs(c, agentId) {
  const out = [];
  TOOL_DEFS.forEach(function (d) { if (toolAllowed(c, agentId, d.name)) { out.push(d); } });
  Object.keys(SKILL_TOOL_DEFS).forEach(function (n) {
    const d = SKILL_TOOL_DEFS[n].byAgent[agentId];
    if (d && toolAllowed(c, agentId, n)) { out.push(d); }
  });
  return out;
}
function toolSchemas(c, agentId) {
  return activeToolDefs(c, agentId).map(function (d) {
    return { type: 'function', function: { name: d.name, description: d.description, parameters: d.parameters } };
  });
}
function insideWorkdir(p, base) {
  const root = base || WORKDIR;
  const abs = path.resolve(root, String(p || '.'));
  if (abs !== root && abs.indexOf(root + path.sep) !== 0) { throw new Error('路径越界：' + p); }
  return abs;
}
// 模型文件工具不允许碰 .config（凭证目录）；工具内部仍可直接读。
function insideUserFile(p, base) {
  const root = base || WORKDIR;
  const abs = insideWorkdir(p, root);
  const rel = path.relative(root, abs).replace(/\\/g, '/');
  if (rel === '.config' || rel.indexOf('.config/') === 0) {
    throw new Error('不可访问 .config（凭证目录）');
  }
  return abs;
}

// ── 工具执行：参数校验 / 超时 / 审计 / 结果溢出 ─────────────────────────────
function validateArgs(def, args) {
  if (!args || typeof args !== 'object' || Array.isArray(args)) { return '参数必须是 JSON 对象'; }
  const schema = def.parameters || {};
  const props = schema.properties || {};
  const required = Array.isArray(schema.required) ? schema.required : [];
  for (let i = 0; i < required.length; i++) {
    if (args[required[i]] === undefined || args[required[i]] === null) {
      return '缺少参数：' + required[i];
    }
  }
  const keys = Object.keys(args);
  for (let i = 0; i < keys.length; i++) {
    const k = keys[i];
    const p = props[k];
    if (!p || !p.type) { continue; }
    const v = args[k];
    if (v === null || v === undefined) { continue; }
    if (p.type === 'string' && typeof v !== 'string') { return '参数 ' + k + ' 必须是字符串'; }
    if (p.type === 'number' && typeof v !== 'number') { return '参数 ' + k + ' 必须是数字'; }
    if (p.type === 'boolean' && typeof v !== 'boolean') { return '参数 ' + k + ' 必须是布尔值'; }
    if (p.type === 'array' && !Array.isArray(v)) { return '参数 ' + k + ' 必须是数组'; }
    if (p.type === 'object' && (typeof v !== 'object' || Array.isArray(v))) { return '参数 ' + k + ' 必须是对象'; }
  }
  return '';
}
function withTimeout(promise, ms, label) {
  return new Promise(function (resolve, reject) {
    let done = false;
    const timer = setTimeout(function () {
      if (done) { return; }
      done = true;
      reject(new Error((label || '工具') + ' 超时（' + ms + 'ms）'));
    }, ms);
    Promise.resolve(promise).then(function (v) {
      if (done) { return; }
      done = true; clearTimeout(timer); resolve(v);
    }, function (e) {
      if (done) { return; }
      done = true; clearTimeout(timer); reject(e);
    });
  });
}
function canonicalJson(v) {
  if (v === null || typeof v !== 'object') { return JSON.stringify(v); }
  if (Array.isArray(v)) { return '[' + v.map(canonicalJson).join(',') + ']'; }
  const keys = Object.keys(v).sort();
  const parts = [];
  keys.forEach(function (k) { parts.push(JSON.stringify(k) + ':' + canonicalJson(v[k])); });
  return '{' + parts.join(',') + '}';
}
function recordToolAudit(name, def, ms, ok, result) {
  const rec = { at: Date.now(), name: name, risk: def ? def.risk : 'unknown',
    ms: ms, ok: !!ok, chars: String(result == null ? '' : result).length };
  facts.toolAudit.push(rec);
  if (facts.toolAudit.length > 100) { facts.toolAudit = facts.toolAudit.slice(-100); }
  facts.lastTool = rec;
}
function spillToolResult(session, name, result) {
  const text = String(result == null ? '' : result);
  if (text.length <= TOOL_RESULT_INLINE_MAX) { return text; }
  const dir = path.join(agentRoot(session.agent), 'spill', session.id);
  try {
    ensureDir(dir);
    const safe = String(name).replace(/[^a-zA-Z0-9_.-]/g, '_').slice(0, 40);
    const file = path.join(dir, safe + '-' + Date.now() + '.txt');
    let stored = text;
    try {
      const parsed = JSON.parse(text);
      stored = JSON.stringify(parsed, null, 2);
    } catch (e) { /* 不是 JSON，原样存 */ }
    writeText(file, stored);
    const rel = path.relative(agentRoot(session.agent), file);
    facts.spills = (facts.spills || 0) + 1;
    appendEvent(session.id, { t: 'spill', tool: name, path: rel, chars: text.length, at: Date.now() });
    const head = text.slice(0, TOOL_RESULT_HEAD);
    const tail = text.slice(-TOOL_RESULT_TAIL);
    const omitted = Math.max(0, text.length - TOOL_RESULT_HEAD - TOOL_RESULT_TAIL);
    return head + '\n\n…[中间省略 ' + omitted + ' 字符；完整结果已存到 ' + rel +
      '，需要时用 read_file 读取，支持 offset/limit 分段]…\n\n' + tail;
  } catch (e) {
    log('结果溢出失败：' + String(e));
    return truncateMiddle(text, TOOL_RESULT_INLINE_MAX);
  }
}
const repeatState = {};
function resetRepeat(sessionId) { repeatState[sessionId] = { key: '', count: 0 }; }
function noteRepeat(session, name, argsJson) {
  let args = {};
  try { args = argsJson ? JSON.parse(argsJson) : {}; } catch (e) { args = { _raw: String(argsJson) }; }
  const key = name + '|' + canonicalJson(args);
  const st = repeatState[session.id] || { key: '', count: 0 };
  if (key === st.key) { st.count++; } else { st.key = key; st.count = 1; }
  repeatState[session.id] = st;
  return { key: key, count: st.count };
}
// 飞书任务列表压缩：原始 JSON 每条带多语言名字段，40 条就能超过 4000 字，
// 从中间截断后模型看到的是坏 JSON，会反复换 page_size 翻页直到撞上步数上限。
function compactFeishu(p, status, body) {
  const pathOnly = String(p).split('?')[0];
  if (pathOnly.indexOf('/calendar/v4/calendars/') >= 0 && pathOnly.indexOf('/events') > 0) {
    try {
      const j = JSON.parse(body);
      const data = j.data || {};
      const items = Array.isArray(data.items) ? data.items : null;
      if (items) {
        const pad = function (n) { return ('0' + n).slice(-2); };
        const fmt = function (ts, withDate) {
          const d = new Date(Number(ts) * 1000);
          if (isNaN(d.getTime())) { return ''; }
          return (withDate ? pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' : '') +
            pad(d.getHours()) + ':' + pad(d.getMinutes());
        };
        const lines = [];
        const cidMatch = pathOnly.match(/\/calendar\/v4\/calendars\/([^/]+)\/events/);
        const cid = cidMatch ? decodeURIComponent(cidMatch[1]) : '';
        const n = Math.min(items.length, 30);
        for (let i = 0; i < n; i++) {
          const it = items[i];
          const st = it.start_time || {};
          const en = it.end_time || {};
          let when = '';
          if (st.date) {
            when = String(st.date) + (en.date && en.date !== st.date ? ' ~ ' + en.date : ' 全天');
          } else if (st.timestamp) {
            const sameDay = en.timestamp && fmt(st.timestamp, false) !== '' &&
              new Date(Number(st.timestamp) * 1000).toDateString() === new Date(Number(en.timestamp) * 1000).toDateString();
            when = fmt(st.timestamp, true) + '-' + (sameDay ? fmt(en.timestamp, false) : fmt(en.timestamp, true));
          }
          const loc = it.location && it.location.name ? ' @' + it.location.name : (typeof it.location === 'string' && it.location ? ' @' + it.location : '');
          const cancelled = it.status === 'cancelled' ? ' [已取消]' : '';
          const eid = it.event_id ? '  [event_id=' + String(it.event_id) + ']' : '';
          lines.push((when ? when + '  ' : '') + String(it.summary || '(无标题)') + loc + cancelled + eid);
        }
        return 'HTTP ' + status + '\n日程 ' + items.length + ' 条（has_more=' + String(!!data.has_more) + '）\n' +
          lines.join('\n') +
          '\ncalendar_id=' + cid +
          '\n（已精简为清单。删除用 calendar_delete(calendar_id, event_id)；结果多时缩小 start_time/end_time 范围，不要翻页）';
      }
    } catch (e) { /* 不是标准日程结构，走普通返回 */ }
  }
  if (pathOnly === '/open-apis/task/v2/tasks') {
    try {
      const j = JSON.parse(body);
      const data = j.data || {};
      const items = Array.isArray(data.items) ? data.items : null;
      if (items) {
        const lines = [];
        const n = Math.min(items.length, 40);
        for (let i = 0; i < n; i++) {
          const it = items[i];
          const done = it.completed_at && String(it.completed_at) !== '0';
          let due = '';
          if (it.due && it.due.timestamp && String(it.due.timestamp) !== '0') {
            const d = new Date(Number(it.due.timestamp));
            const mm = ('0' + (d.getMonth() + 1)).slice(-2);
            const dd = ('0' + d.getDate()).slice(-2);
            due = ' · 截止 ' + d.getFullYear() + '-' + mm + '-' + dd;
          }
          const desc = String(it.description || '').replace(/\s+/g, ' ').slice(0, 60);
          lines.push((done ? '[x] ' : '[ ] ') + String(it.summary || '(无标题)') + due +
            (desc.length > 0 ? ' · ' + desc : ''));
        }
        return 'HTTP ' + status + '\n任务 ' + items.length + ' 条（has_more=' + String(!!data.has_more) + '）\n' +
          lines.join('\n') +
          '\n（已精简为清单。默认只汇总本页，不要自动翻页；主人明确要求再看下一页）';
      }
    } catch (e) { /* 不是标准任务结构，走普通返回 */ }
  }
  if (body.length <= TOOL_RESULT_CAP) { return 'HTTP ' + status + '\n' + body; }
  // 其他超大 JSON 不从前 4000 字硬切，避免把结构切坏
  return 'HTTP ' + status + '\n' + body.slice(0, TOOL_RESULT_CAP - 180) +
    '\n...[结果过大，已截断。请缩小范围或减小 page_size，不要靠翻页拼全量]';
}

function httpJson(opts) {
  return new Promise(function (resolve, reject) {
    let u;
    try { u = new URL(opts.url); } catch (e) { reject(new Error('URL 不合法：' + opts.url)); return; }
    const lib = u.protocol === 'https:' ? https : http;
    const body = opts.body == null ? '' : (typeof opts.body === 'string' ? opts.body : JSON.stringify(opts.body));
    const headers = Object.assign({}, opts.headers || {});
    const devBase = String(process.env.AGENT_DEVICE_BASE || '');
    if (devBase.length > 0 && opts.url.indexOf(devBase) === 0 && process.env.AGENT_TOKEN) {
      headers['X-Agent-Token'] = String(process.env.AGENT_TOKEN);
    }
    if (body.length > 0) { headers['Content-Length'] = Buffer.byteLength(body); }
    const req = lib.request({
      hostname: u.hostname,
      port: u.port || (u.protocol === 'https:' ? 443 : 80),
      path: u.pathname + u.search,
      method: opts.method || 'GET',
      headers: headers
    }, function (res) {
      let buf = '';
      res.setEncoding('utf8');
      res.on('data', function (c) { buf += c; });
      res.on('end', function () { resolve({ status: res.statusCode, body: buf }); });
    });
    req.on('error', function (e) { reject(e); });
    // 建连超时单独设短一点（默认 10s）：网络不可达/抖动时尽快失败，交给上层自动重试
    const connectMs = opts.connectTimeoutMs || 10000;
    let connectTimer = setTimeout(function () {
      req.destroy(new Error('connect timeout ' + Math.round(connectMs / 1000) + 's'));
    }, connectMs);
    const clearConnectTimer = function () {
      if (connectTimer) { clearTimeout(connectTimer); connectTimer = null; }
    };
    req.on('socket', function (sock) {
      if (typeof sock.connecting === 'boolean' && !sock.connecting) { clearConnectTimer(); return; }
      sock.once('connect', clearConnectTimer);
    });
    req.on('close', clearConnectTimer);
    req.setTimeout(opts.timeoutMs || 30000, function () { req.destroy(new Error('timeout ' + Math.round((opts.timeoutMs || 30000) / 1000) + 's')); });
    if (body.length > 0) { req.write(body); }
    req.end();
  });
}

function httpRaw(opts) {
  return new Promise(function (resolve, reject) {
    let u;
    try { u = new URL(opts.url); } catch (e) { reject(new Error('URL 不合法：' + opts.url)); return; }
    const lib = u.protocol === 'https:' ? https : http;
    const body = opts.body == null ? Buffer.alloc(0) : (Buffer.isBuffer(opts.body) ? opts.body : Buffer.from(String(opts.body), 'utf8'));
    const headers = Object.assign({}, opts.headers || {});
    const devBase = String(process.env.AGENT_DEVICE_BASE || '');
    if (devBase.length > 0 && opts.url.indexOf(devBase) === 0 && process.env.AGENT_TOKEN) {
      headers['X-Agent-Token'] = String(process.env.AGENT_TOKEN);
    }
    if (body.length > 0) { headers['Content-Length'] = body.length; }
    const req = lib.request({
      hostname: u.hostname,
      port: u.port || (u.protocol === 'https:' ? 443 : 80),
      path: u.pathname + u.search,
      method: opts.method || 'GET',
      headers: headers
    }, function (res) {
      const chunks = [];
      res.on('data', function (c) { chunks.push(c); });
      res.on('end', function () { resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }); });
    });
    req.on('error', function (e) { reject(e); });
    req.setTimeout(opts.timeoutMs || 30000, function () { req.destroy(new Error('timeout ' + Math.round((opts.timeoutMs || 30000) / 1000) + 's')); });
    if (body.length > 0) { req.write(body); }
    req.end();
  });
}

function readBody(req) {
  return new Promise(function (resolve, reject) {
    let b = '';
    req.setEncoding('utf8');
    req.on('data', function (c) { b += c; });
    req.on('end', function () { resolve(b); });
    req.on('error', reject);
  });
}

function feishuConfig(agentId) {
  const cands = [path.join(agentDir(agentId), '.feishu.json'), path.join(WORKDIR, '.feishu.json')];
  for (let i = 0; i < cands.length; i++) {
    try {
      if (fs.existsSync(cands[i])) {
        const c = JSON.parse(readText(cands[i], '{}'));
        if (c && c.app_id && c.app_secret) { return c; }
      }
    } catch (e) { log('读取 .feishu.json 失败：' + String(e)); }
  }
  return null;
}

const feishuTokenCache = {};
async function feishuToken(cfg) {
  const k = String(cfg.app_id);
  const now = Date.now();
  if (feishuTokenCache[k] && feishuTokenCache[k].exp > now + 60000) { return feishuTokenCache[k].token; }
  const r = await httpJson({
    url: 'https://open.feishu.cn/open-apis/auth/v3/tenant_access_token/internal',
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: { app_id: cfg.app_id, app_secret: cfg.app_secret }
  });
  let d = null;
  try { d = JSON.parse(r.body); } catch (e) { d = null; }
  if (!d || d.code !== 0 || !d.tenant_access_token) {
    throw new Error('飞书鉴权失败：' + (d && d.msg ? d.msg : r.body.slice(0, 200)));
  }
  feishuTokenCache[k] = { token: d.tenant_access_token, exp: now + (d.expire || 7200) * 1000 };
  return d.tenant_access_token;
}

function safeScriptName(n) {
  return String(n || '').replace(/[^a-zA-Z0-9_.\-一-龥]/g, '');
}

// 脚本沙箱：run_script 仍可用 fs，但不能读写 sysbridge 配置、hdcd 私钥、preferences、agent token。
// 这是防止 Agent 绕过 System 能力开关/拿到 hdcd 私钥的最小边界；不是完整文件系统沙箱。
const SCRIPT_DENY_MODULES = ['child_process', 'cluster', 'module', 'node:module',
  'vm', 'node:vm', 'worker_threads', 'node:worker_threads',
  'inspector', 'node:inspector', 'process', 'node:process'];
const SCRIPT_SENSITIVE_FILES = ['sysbridge-config.json', 'hdc-shared.json', '.agent-token'];

function scriptPathSensitive(v) {
  let s = '';
  if (typeof v === 'string') { s = v; }
  else if (v && typeof v === 'object' && typeof v.pathname === 'string') { s = v.pathname; }
  if (s.length === 0) { return false; }
  const norm = s.replace(/\\/g, '/');
  for (let i = 0; i < SCRIPT_SENSITIVE_FILES.length; i++) {
    const n = SCRIPT_SENSITIVE_FILES[i];
    if (norm === n || norm.slice(-(n.length + 1)) === '/' + n) { return true; }
  }
  return norm.indexOf('/preferences/') >= 0;
}

function guardScriptFs(obj) {
  const out = {};
  if (!obj) { return out; }
  Object.keys(obj).forEach(function (k) {
    const v = obj[k];
    if (k === 'promises') {
      out[k] = guardScriptFs(v);
      return;
    }
    if (typeof v === 'function') {
      out[k] = function () {
        for (let i = 0; i < arguments.length; i++) {
          if (scriptPathSensitive(arguments[i])) {
            throw new Error('脚本不允许访问该路径（凭证/系统权限配置）');
          }
        }
        return v.apply(obj, arguments);
      };
    } else {
      out[k] = v;
    }
  });
  return out;
}

async function runScript(agentId, name, args) {
  const dir = path.join(agentRoot(agentId), 'scripts');
  ensureDir(dir);
  let file = safeScriptName(name);
  if (!file) { return '脚本名不合法'; }
  if (!file.endsWith('.js')) { file += '.js'; }
  const p1 = path.join(dir, file);
  const p2 = path.join(WORKDIR, 'scripts', file);
  const p = fs.existsSync(p1) ? p1 : (fs.existsSync(p2) ? p2 : p1);
  if (!fs.existsSync(p)) { return '没有这个脚本：' + file + '（放到 agents/<id>/scripts/）'; }

  const logs = [];
  const push = function (level) {
    return function () {
      const parts = Array.prototype.slice.call(arguments).map(function (x) {
        return typeof x === 'string' ? x : safe(x);
      });
      logs.push((level ? level + ' ' : '') + parts.join(' '));
    };
  };
  const moduleObj = { exports: {} };
  const req = Module.createRequire(p);
  const safeRequire = function (m) {
    if (SCRIPT_DENY_MODULES.indexOf(m) >= 0) { throw new Error('不允许 ' + m); }
    if (m === 'fs' || m === 'node:fs' || m === 'fs/promises' || m === 'node:fs/promises') {
      return guardScriptFs(req(m));
    }
    return req(m);
  };
  const ctx = vm.createContext({
    console: { log: push(''), error: push('ERR'), warn: push('WARN') },
    module: moduleObj,
    exports: moduleObj.exports,
    require: safeRequire,
    __filename: p,
    __dirname: dir,
    process: { env: { 'AGENT_DIR': agentRoot(agentId), 'DOWNLOAD_DIR': DOWNLOAD_BASE, 'AGENT_DEVICE_BASE': deviceBase() }, argv: ['node', p].concat(args || []), platform: process.platform,
      version: process.version, cwd: function () { return dir; }, chdir: function () {} },
    Buffer: Buffer, URL: URL, URLSearchParams: URLSearchParams,
    setTimeout: setTimeout, clearTimeout: clearTimeout, setInterval: setInterval, clearInterval: clearInterval,
    Promise: Promise, JSON: JSON, Math: Math, Date: Date,
    TextEncoder: TextEncoder, TextDecoder: TextDecoder,
    fetch: typeof fetch === 'function' ? fetch : undefined
  });

  try {
    const scriptsDir = path.join(agentRoot(agentId), 'scripts');
    Object.keys(require.cache).forEach(function (k) {
      if (k.indexOf(scriptsDir) === 0) { delete require.cache[k]; }
    });
  } catch (ce) { /* ignore */ }
  let ret;
  try {
    ret = vm.runInContext('(function(){\n' + fs.readFileSync(p, 'utf8') + '\n})()', ctx,
      { timeout: 30000, filename: p });
  } catch (e) {
    return '脚本执行失败：' + (e && e.stack ? String(e.stack).slice(0, 2000) : String(e));
  }
  let out = ret === undefined ? moduleObj.exports : ret;
  try {
    if (typeof out === 'function') { out = out(args || []); }
    if (out && typeof out.then === 'function') { out = await out; }
  } catch (e) {
    return '脚本运行失败：' + String(e) + (logs.length ? '\n' + logs.join('\n') : '');
  }
  const parts = [];
  if (logs.length > 0) { parts.push('输出：\n' + logs.join('\n')); }
  if (out !== undefined) { parts.push('返回：' + safe(out)); }
  return (parts.length > 0 ? parts.join('\n') : '（无输出）').slice(0, TOOL_RESULT_CAP);
}

async function sendFileTool(agentId, args, session) {
  const rel = String(args && args.path ? args.path : '');
  if (!rel) { return '缺 path'; }
  let abs = null;
  try { abs = await resolveUserPath(rel, agentId); } catch (e) { return String(e.message || e); }
  let st = null;
  try { st = fs.statSync(abs); } catch (e) { return '文件不存在：' + rel; }
  if (!st.isFile()) { return '不是文件：' + rel; }
  if (st.size > 100 * 1024 * 1024) { return '文件超过 100MB，不能发到聊天页'; }
  const name = path.basename(abs);
  const out = path.join(agentRoot(agentId), 'outbox', String((session && session.id) || 'default'));
  ensureDir(out);
  const dest = path.join(out, name);
  try { fs.copyFileSync(abs, dest); } catch (e) { return '发送失败：' + String(e && e.message ? e.message : e); }
  const cap = String((args && args.caption) || '').trim();
  return '已发送到聊天页：' + name + '（' + st.size + ' B）' + (cap ? '；' + cap : '');
}

function stripHtml(s) {
  return String(s)
    .replace(/<[^>]+>/g, '')
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&#(\d+);/g, function (m, d) { return String.fromCharCode(Number(d)); })
    .replace(/\s+/g, ' ')
    .trim();
}

// ── web_fetch：任意公网 HTTPS 抓取（不登录、不执行 JS）──────────────────────
function decodeEntities(s) {
  return String(s)
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&#x([0-9a-f]+);/gi, function (m, h) { return String.fromCharCode(parseInt(h, 16)); })
    .replace(/&#(\d+);/g, function (m, d) { return String.fromCharCode(Number(d)); });
}
function htmlToText(html) {
  let s = String(html || '');
  const tm = s.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  const title = tm ? decodeEntities(stripHtml(tm[1])) : '';
  s = s.replace(/<script[\s\S]*?<\/script>/gi, ' ');
  s = s.replace(/<style[\s\S]*?<\/style>/gi, ' ');
  s = s.replace(/<noscript[\s\S]*?<\/noscript>/gi, ' ');
  s = s.replace(/<svg[\s\S]*?<\/svg>/gi, ' ');
  s = s.replace(/<!--[\s\S]*?-->/g, ' ');
  s = s.replace(/<br\s*\/?>/gi, '\n');
  s = s.replace(/<li[^>]*>/gi, '\n- ');
  s = s.replace(/<\/(p|div|section|article|li|h[1-6]|tr|blockquote|pre)>/gi, '\n');
  s = s.replace(/<[^>]+>/g, ' ');
  s = decodeEntities(s);
  s = s.replace(/[ \t\f\v]+/g, ' ');
  s = s.replace(/ *\n */g, '\n');
  s = s.replace(/\n{3,}/g, '\n\n');
  return { title: title, text: s.trim() };
}
function isPrivateIp(ip) {
  const s = String(ip || '').toLowerCase();
  if (net.isIPv4(s)) {
    const p = s.split('.').map(Number);
    if (p[0] === 10 || p[0] === 127 || p[0] === 0) { return true; }
    if (p[0] === 169 && p[1] === 254) { return true; }
    if (p[0] === 172 && p[1] >= 16 && p[1] <= 31) { return true; }
    if (p[0] === 192 && p[1] === 168) { return true; }
    if (p[0] === 100 && p[1] >= 64 && p[1] <= 127) { return true; }
    return false;
  }
  if (net.isIPv6(s)) {
    if (s === '::1' || s === '::') { return true; }
    if (s.indexOf('::ffff:') === 0) { return isPrivateIp(s.slice(7)); }
    if (s.indexOf('fc') === 0 || s.indexOf('fd') === 0 || s.indexOf('fe80') === 0) { return true; }
    return false;
  }
  return true;
}
async function assertPublicHost(hostname) {
  const h = String(hostname || '').toLowerCase();
  if (!h) { throw new Error('URL 没有主机名'); }
  if (h === 'localhost' || h.endsWith('.localhost') || h.endsWith('.local') || h.endsWith('.internal')) {
    throw new Error('不允许访问本机/内网主机：' + h);
  }
  let list = [];
  try {
    list = await dns.promises.lookup(h, { all: true });
  } catch (e) {
    throw new Error('DNS 解析失败：' + h);
  }
  if (!list || list.length === 0) { throw new Error('DNS 没有结果：' + h); }
  for (let i = 0; i < list.length; i++) {
    if (isPrivateIp(list[i].address)) {
      throw new Error('不允许访问内网地址：' + h + ' → ' + list[i].address);
    }
  }
  return list;
}
function githubToken() {
  if (process.env.GITHUB_TOKEN) { return String(process.env.GITHUB_TOKEN); }
  try {
    const id = currentAgentId(loadConfig());
    const cands = [path.join(agentRoot(id), '.config', 'github.json'), path.join(WORKDIR, '.config', 'github.json')];
    for (let i = 0; i < cands.length; i++) {
      if (fs.existsSync(cands[i])) {
        const j = JSON.parse(readText(cands[i], '{}'));
        if (j && j.token) { return String(j.token); }
      }
    }
  } catch (e) { /* ignore */ }
  return '';
}
function httpsGet(url, redirectsLeft) {
  return new Promise(function (resolve, reject) {
    let u = null;
    try { u = new URL(url); } catch (e) { reject(new Error('URL 不合法')); return; }
    if (u.protocol !== 'https:') { reject(new Error('只允许 https://')); return; }
    if (u.username || u.password) { reject(new Error('URL 不允许带账号密码')); return; }
    assertPublicHost(u.hostname).then(function (pinned) {
      let settled = false;
      const fail = function (e) { if (!settled) { settled = true; reject(e); } };
      const pin = pinned[0];
      const headers = {
        'User-Agent': 'Mozilla/5.0 (compatible; JarvisAgent/1.0)',
        'Accept': 'text/html,application/xhtml+xml,application/json;q=0.9,text/plain;q=0.8,*/*;q=0.5',
        'Accept-Encoding': 'identity'
      };
      if (u.hostname === 'api.github.com' || u.hostname === 'raw.githubusercontent.com') {
        const gt = githubToken();
        if (gt) { headers.Authorization = 'Bearer ' + gt; }
      }
      const req = https.request({
        hostname: u.hostname,
        port: u.port || 443,
        path: u.pathname + u.search,
        method: 'GET',
        servername: u.hostname,
        lookup: function (host, opts, cb) {
          if (opts && opts.all) {
            cb(null, pinned.map(function (x) { return { address: x.address, family: x.family }; }));
          } else {
            cb(null, pin.address, pin.family === 6 ? 6 : 4);
          }
        },
        headers: headers
      }, function (res) {
        const code = res.statusCode || 0;
        if ([301, 302, 303, 307, 308].indexOf(code) >= 0 && res.headers.location) {
          res.resume();
          if (redirectsLeft <= 0) { fail(new Error('重定向次数过多')); return; }
          let next = '';
          try { next = new URL(String(res.headers.location), u).toString(); } catch (e) { fail(new Error('重定向地址不合法')); return; }
          httpsGet(next, redirectsLeft - 1).then(function (v) {
            if (!settled) { settled = true; resolve(v); }
          }, fail);
          return;
        }
        const chunks = [];
        let size = 0;
        let tooBig = false;
        res.on('data', function (c) {
          if (tooBig) { return; }
          size += c.length;
          if (size > 2 * 1024 * 1024) { tooBig = true; return; }
          chunks.push(c);
        });
        res.on('end', function () {
          if (settled) { return; }
          settled = true;
          resolve({ status: code, headers: res.headers, body: Buffer.concat(chunks).toString('utf8'),
            finalUrl: u.toString(), tooBig: tooBig });
        });
        res.on('error', fail);
      });
      req.on('error', fail);
      req.setTimeout(20000, function () { req.destroy(new Error('请求超时 20s')); });
      req.end();
    }).catch(function (e) { reject(e); });
  });
}
async function webFetchTool(args) {
  const url = String(args.url || '').trim();
  if (!url) { return 'web_fetch 需要 url。'; }
  const maxChars = Math.max(2000, Math.min(60000, Number(args.maxChars) || 20000));
  let r = null;
  try { r = await httpsGet(url, 4); } catch (e) { return '抓取失败：' + String(e && e.message ? e.message : e); }
  const ct = String((r.headers && r.headers['content-type']) || '').toLowerCase();
  let text = r.body;
  let title = '';
  if (ct.indexOf('application/json') >= 0) {
    try { text = JSON.stringify(JSON.parse(r.body), null, 2); } catch (e) { /* keep */ }
  } else if (ct.indexOf('text/html') >= 0 || ct.indexOf('application/xhtml') >= 0 || ct.length === 0) {
    const h = htmlToText(r.body);
    title = h.title;
    text = h.text;
  }
  if (r.tooBig) { text = text.slice(0, maxChars) + '\n…[响应超过 2MB，已截断]'; }
  if (text.length > maxChars) {
    text = text.slice(0, maxChars) + '\n…[正文超过 ' + maxChars + ' 字符，已截断]';
  }
  const head = '标题：' + (title || '(无)') + '\nURL：' + r.finalUrl + '\nHTTP：' + r.status +
    (ct ? '\n类型：' + ct.split(';')[0] : '') + '\n\n';
  if (r.status >= 400) { return head + text; }
  return head + text;
}
function bingDecode(href) {
  const m = String(href).match(/[?&]u=a1([^&]+)/);
  if (m) {
    try {
      return Buffer.from(m[1].replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8');
    } catch (e) { /* ignore */ }
  }
  return href;
}
function searchConfig() {
  try {
    const p = path.join(WORKDIR, '.search.json');
    if (fs.existsSync(p)) { return JSON.parse(readText(p, '{}')); }
  } catch (e) { /* ignore */ }
  return {};
}
async function webSearch(query, count) {
  const n = Math.max(3, Math.min(10, Number(count) || 5));
  const cfg = searchConfig();
  if (cfg.provider === 'tavily' && cfg.key) {
    const r = await httpJson({ url: 'https://api.tavily.com/search', method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: { api_key: cfg.key, query: query, max_results: n, search_depth: 'basic' } });
    try {
      const d = JSON.parse(r.body);
      const out = (d.results || []).map(function (x) {
        return '- ' + x.title + '\n  ' + x.url + '\n  ' + String(x.content || '').slice(0, 200);
      }).join('\n');
      return out || '（没有结果）';
    } catch (e) { return '搜索失败：' + r.body.slice(0, 200); }
  }
  const url = 'https://cn.bing.com/search?q=' + encodeURIComponent(query) + '&count=' + n + '&setlang=zh-CN';
  const r = await httpJson({
    url: url, method: 'GET',
    headers: { 'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36',
      'Accept-Language': 'zh-CN,zh;q=0.9' }
  });
  if (r.status !== 200) { return '搜索失败：HTTP ' + r.status; }
  const items = [];
  const blocks = String(r.body).split('<li class="b_algo"').slice(1);
  for (let i = 0; i < blocks.length && items.length < n; i++) {
    const chunk = blocks[i].split('</li>')[0];
    const tm = chunk.match(/<h2[^>]*>[\s\S]*?<a[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/);
    if (!tm) { continue; }
    const href = bingDecode(tm[1].replace(/&amp;/g, '&'));
    const title = stripHtml(tm[2]);
    let snip = '';
    const pm = chunk.match(/<p[^>]*>([\s\S]*?)<\/p>/);
    if (pm) { snip = stripHtml(pm[1]); }
    items.push('- ' + title + '\n  ' + href + (snip ? '\n  ' + snip.slice(0, 220) : ''));
  }
  return items.length > 0 ? items.join('\n') : '（没有解析到结果）';
}

const FEISHU_TOKEN_URL = 'https://open.feishu.cn/open-apis/authen/v2/oauth/token';
const FEISHU_DEVICE_URL = 'https://accounts.feishu.cn/oauth/v1/device_authorization';
const FEISHU_SCOPES = 'task:task:read task:task:write task:tasklist:read task:tasklist:write ' +
  'calendar:calendar im:message im:message:readonly docx:document ' +
  'bitable:app bitable:app:readonly base:record:retrieve offline_access';

let feishuLogin = { state: 'idle', device_code: '', user_code: '', verification_uri: '',
  interval: 5, expires_at: 0, error: '', timer: null };

function feishuSave(cfg) { writeText(path.join(WORKDIR, '.feishu.json'), JSON.stringify(cfg, null, 2) + '\n'); }

async function feishuUserToken(cfg) {
  const now = Date.now();
  if (cfg.user_token && cfg.user_expires_at && cfg.user_expires_at > now + 60000) {
    return cfg.user_token;
  }
  if (!cfg.refresh_token) { throw new Error('需要飞书授权：在设置里点「飞书授权」'); }
  const body = new URLSearchParams({
    grant_type: 'refresh_token',
    client_id: cfg.app_id,
    client_secret: cfg.app_secret,
    refresh_token: cfg.refresh_token
  }).toString();
  const r = await httpJson({ url: FEISHU_TOKEN_URL, method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: body });
  let d = null;
  try { d = JSON.parse(r.body); } catch (e) { d = null; }
  if (!d || !d.access_token) {
    throw new Error('刷新 user token 失败：' + String(r.body).slice(0, 200));
  }
  cfg.user_token = d.access_token;
  cfg.refresh_token = d.refresh_token || cfg.refresh_token;
  cfg.user_expires_at = Date.now() + (Number(d.expires_in) || 7200) * 1000;
  feishuSave(cfg);
  return cfg.user_token;
}

// 飞书 GET/POST 的原始请求；calendar 需要读原始 JSON 来挑主日历。
async function feishuRaw(agentId, method, p, body) {
  const cfg = feishuConfig(agentId);
  if (!cfg) {
    return { status: 0, body: '未配置飞书。请把 .feishu.json 放到 workspace/ 或 agents/<id>/' };
  }
  const pathOnly = String(p || '');
  if (pathOnly.indexOf('/open-apis/') !== 0) {
    return { status: 0, body: 'path 必须以 /open-apis/ 开头' };
  }
  const token = (cfg.refresh_token || cfg.user_token) ? await feishuUserToken(cfg) : await feishuToken(cfg);
  return await httpJson({
    url: 'https://open.feishu.cn' + pathOnly,
    method: String(method || 'GET').toUpperCase(),
    headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token },
    body: body
  });
}

async function feishuFetch(agentId, method, p, body) {
  const pathOnly = String(p || '');
  if (pathOnly.indexOf('/open-apis/') !== 0) { return 'path 必须以 /open-apis/ 开头'; }
  if (pathOnly.indexOf('time_min=') >= 0 || pathOnly.indexOf('time_max=') >= 0) {
    return '飞书日程不用 time_min/time_max（那是 Google Calendar 的参数，飞书会忽略）。' +
      '改用 start_time / end_time，值是秒级 Unix 时间戳字符串。';
  }
  const cm = pathOnly.match(/\/calendar\/v4\/calendars\/([^/?]+)\/events/);
  if (cm && /^[0-9]+$/.test(decodeURIComponent(cm[1]))) {
    return 'calendar_id 不对：要用 GET /open-apis/calendar/v4/calendars 返回的 calendar_id' +
      '（形如 feishu.cn_xxx@group.calendar.feishu.cn），不要用 app_link 里的数字 calendarId。';
  }
  const r = await feishuRaw(agentId, method, pathOnly, body);
  if (r.status === 0) { return r.body; }
  return compactFeishu(pathOnly, r.status, String(r.body || ''));
}

function dayStartSeconds(offsetDays) {
  const now = new Date();
  const d = new Date(now.getFullYear(), now.getMonth(), now.getDate() + offsetDays);
  return String(Math.floor(d.getTime() / 1000));
}

async function calendarTool(agentId, args) {
  const action = String(args.action || '').toLowerCase();
  if (action === 'list_calendars' || action === 'list') {
    return await feishuFetch(agentId, 'GET', '/open-apis/calendar/v4/calendars?page_size=50', null);
  }
  let cid = String(args.calendar_id || '');
  let start = String(args.start_time || '');
  let end = String(args.end_time || '');
  if (action === 'today' || action === 'tomorrow') {
    if (!start) { start = dayStartSeconds(action === 'today' ? 0 : 1); }
    if (!end) { end = dayStartSeconds(action === 'today' ? 1 : 2); }
  }
  if (action !== 'events' && action !== 'today' && action !== 'tomorrow') {
    return 'action 只支持：list_calendars / events / today / tomorrow';
  }
  if (!cid) {
    const lr = await feishuRaw(agentId, 'GET', '/open-apis/calendar/v4/calendars?page_size=50', null);
    if (lr.status === 0) { return lr.body; }
    let lj = null;
    try { lj = JSON.parse(lr.body); } catch (e) { lj = null; }
    const data = (lj && lj.data) ? lj.data : {};
    const list = data.calendar_list || data.calendars || data.items || [];
    let primary = null;
    for (let i = 0; i < list.length; i++) {
      const c = list[i].calendar || list[i];
      if (!c || !c.calendar_id) { continue; }
      if (c.type === 'primary') { primary = c; break; }
      if (!primary) { primary = c; }
    }
    if (!primary) { return '没有找到可用日历；先调用 calendar(action="list_calendars")。'; }
    cid = String(primary.calendar_id);
  }
  if (!start || !end) {
    return 'events 需要 start_time 和 end_time（秒级 Unix 时间戳）。' +
      '不传 calendar_id 时，today/tomorrow 会自动用主日历。';
  }
  const p = '/open-apis/calendar/v4/calendars/' + encodeURIComponent(cid) + '/events' +
    '?start_time=' + encodeURIComponent(start) + '&end_time=' + encodeURIComponent(end) + '&page_size=100';
  return await feishuFetch(agentId, 'GET', p, null);
}

async function calendarDeleteTool(agentId, args) {
  const cid = String(args.calendar_id || '').trim();
  const eid = String(args.event_id || '').trim();
  if (!cid || !eid) {
    return 'calendar_delete 需要 calendar_id 和 event_id；先用 calendar(action="events") 查日程，结果里带 event_id。';
  }
  const notify = args.need_notification === true ? 'true' : 'false';
  const p = '/open-apis/calendar/v4/calendars/' + encodeURIComponent(cid) +
    '/events/' + encodeURIComponent(eid) + '?need_notification=' + notify;
  const r = await feishuRaw(agentId, 'DELETE', p, null);
  if (r.status >= 200 && r.status < 300) {
    return '已删除日程 ' + eid + '（calendar_id=' + cid + '）';
  }
  return '删除失败 HTTP ' + r.status + '\n' + String(r.body || '').slice(0, 400);
}

function pad2(n) { return ('0' + n).slice(-2); }
function fmtTaskDate(ms, allDay) {
  const d = new Date(Number(ms));
  if (isNaN(d.getTime())) { return ''; }
  const day = d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate());
  return allDay ? day : day + ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes());
}
function parseFeishuResp(r) {
  if (r.status === 0) { return { err: r.body }; }
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (r.status !== 200 || !j) { return { err: '飞书 HTTP ' + r.status + '：' + String(r.body).slice(0, 200) }; }
  if (j.code !== 0) { return { err: '飞书错误 ' + j.code + '：' + (j.msg || '') }; }
  return { json: j };
}
function todoDue(v) {
  const s = String(v || '').trim();
  if (!s) { return null; }
  if (/^\d{10,13}$/.test(s)) { return { timestamp: s.length === 10 ? s + '000' : s, is_all_day: false }; }
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    const p = s.split('-');
    const d = new Date(Number(p[0]), Number(p[1]) - 1, Number(p[2]));
    return { timestamp: String(d.getTime()), is_all_day: true };
  }
  const t = Date.parse(s);
  if (!isNaN(t)) { return { timestamp: String(t), is_all_day: false }; }
  return null;
}
async function todoTool(agentId, args) {
  const action = String(args.action || '').toLowerCase();
  const guid = String(args.guid || '').trim();
  if (action === 'list') {
    let p = '/open-apis/task/v2/tasks?page_size=50&type=my_tasks&user_id_type=open_id';
    if (typeof args.completed === 'boolean') { p += '&completed=' + String(args.completed); }
    const r = await feishuRaw(agentId, 'GET', p, null);
    const pr = parseFeishuResp(r);
    if (pr.err) { return pr.err; }
    const data = pr.json.data || {};
    const items = Array.isArray(data.items) ? data.items : [];
    if (items.length === 0) { return '没有待办。'; }
    const lines = items.map(function (t) {
      const done = String(t.completed_at || '0') !== '0' || t.status === 'done';
      let line = (done ? '[x] ' : '[ ] ') + String(t.summary || '(无标题)');
      if (t.due && t.due.timestamp) { line += ' · 截止 ' + fmtTaskDate(t.due.timestamp, !!t.due.is_all_day); }
      if (t.description) { line += ' · ' + String(t.description).replace(/\s+/g, ' ').slice(0, 80); }
      if (t.guid) { line += ' · guid=' + t.guid; }
      return line;
    });
    if (data.has_more) {
      lines.push('（还有更多待办；先处理第一页，不要自动翻页。' +
        (data.page_token ? 'page_token=' + data.page_token : '') + '）');
    }
    return lines.join('\n');
  }
  if (action === 'get') {
    if (!guid) { return 'get 需要 guid（先用 action="list" 查）。'; }
    const r = await feishuRaw(agentId, 'GET', '/open-apis/task/v2/tasks/' + encodeURIComponent(guid), null);
    const pr = parseFeishuResp(r);
    if (pr.err) { return pr.err; }
    const t = (pr.json.data && pr.json.data.task) ? pr.json.data.task : (pr.json.data || {});
    const done = String(t.completed_at || '0') !== '0' || t.status === 'done';
    const lines = [
      '标题：' + String(t.summary || '(无标题)'),
      '状态：' + (done ? '已完成' : '未完成')
    ];
    if (t.due && t.due.timestamp) { lines.push('截止：' + fmtTaskDate(t.due.timestamp, !!t.due.is_all_day)); }
    if (t.description) { lines.push('描述：' + String(t.description)); }
    if (t.url) { lines.push('链接：' + String(t.url)); }
    if (t.guid) { lines.push('guid：' + String(t.guid)); }
    return lines.join('\n');
  }
  if (action === 'create') {
    const summary = String(args.summary || '').trim();
    if (!summary) { return 'create 需要 summary（任务标题）。'; }
    const due = todoDue(args.due);
    if (String(args.due || '').trim() && !due) { return 'due 格式不对：用 YYYY-MM-DD 或毫秒时间戳。'; }
    if (args.confirm !== true) {
      return '将创建飞书待办：\n标题：' + summary +
        (due ? '\n截止：' + fmtTaskDate(due.timestamp, due.is_all_day) : '') +
        (args.description ? '\n描述：' + String(args.description) : '') +
        '\n\n确认后请带 confirm=true 再调用。';
    }
    const body = { summary: summary };
    if (args.description) { body.description = String(args.description); }
    if (due) { body.due = due; }
    const r = await feishuRaw(agentId, 'POST', '/open-apis/task/v2/tasks?user_id_type=open_id', body);
    const pr = parseFeishuResp(r);
    if (pr.err) { return pr.err; }
    const t = (pr.json.data && pr.json.data.task) ? pr.json.data.task : (pr.json.data || {});
    return '已创建待办：' + String(t.summary || summary) + (t.guid ? '（guid=' + t.guid + '）' : '');
  }
  if (action === 'complete' || action === 'uncomplete') {
    if (!guid) { return action + ' 需要 guid（先用 action="list" 查）。'; }
    if (args.confirm !== true) {
      return '将把任务 ' + guid + ' 标记为' + (action === 'complete' ? '已完成' : '未完成') +
        '。确认后请带 confirm=true 再调用。';
    }
    const body = { task: { completed_at: action === 'complete' ? String(Date.now()) : '0' },
      update_fields: ['completed_at'] };
    const r = await feishuRaw(agentId, 'PATCH', '/open-apis/task/v2/tasks/' + encodeURIComponent(guid), body);
    const pr = parseFeishuResp(r);
    if (pr.err) { return pr.err; }
    return '已更新待办：' + (action === 'complete' ? '完成' : '恢复未完成') + '（guid=' + guid + '）';
  }
  return 'action 只支持：list / get / create / complete / uncomplete';
}

// ── Obsidian vault 网关────────────────────────────────────────────────
function vaultConfig(agentId) {
  const cands = [path.join(agentRoot(agentId), '.config', 'vault.json'),
    path.join(WORKDIR, '.config', 'vault.json')];
  for (let i = 0; i < cands.length; i++) {
    try {
      if (fs.existsSync(cands[i])) {
        const j = JSON.parse(readText(cands[i], '{}'));
        if (j && j.base && j.token) {
          return { base: String(j.base).replace(/\/+$/, ''), token: String(j.token) };
        }
      }
    } catch (e) { log('读取 vault.json 失败：' + String(e)); }
  }
  return null;
}
async function vaultReq(agentId, method, p, body) {
  const cfg = vaultConfig(agentId);
  if (!cfg) { throw new Error('未配置 vault：把 .config/vault.json 放到 workspace/ 或 agents/<id>/'); }
  const r = await httpJson({
    url: cfg.base + p,
    method: method,
    headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + cfg.token },
    body: body,
    timeoutMs: 15000
  });
  return r;
}

// ── Vault 本地缓存：手动全量同步，落盘，不常驻内存 ─────────────────────────
let vaultCache = { syncing: false, ready: false, files: 0, bytes: 0,
  syncedAt: 0, lastIndex: 0, stale: false, lastError: '', mode: '', cancel: false,
  lastSummary: null };
function rmrf(p) {
  try {
    if (!fs.existsSync(p)) { return; }
    const st = fs.statSync(p);
    if (st.isDirectory()) {
      fs.readdirSync(p).forEach(function (n) { rmrf(path.join(p, n)); });
      fs.rmdirSync(p);
    } else {
      fs.unlinkSync(p);
    }
  } catch (e) { /* ignore */ }
}
function loadVaultCacheMeta() {
  try {
    if (!fs.existsSync(VAULT_CACHE_META)) { return; }
    const m = JSON.parse(readText(VAULT_CACHE_META, '{}'));
    vaultCache.ready = fs.existsSync(VAULT_CACHE_DIR);
    vaultCache.files = Number(m.files) || 0;
    vaultCache.bytes = Number(m.bytes) || 0;
    vaultCache.syncedAt = Number(m.syncedAt) || 0;
    vaultCache.lastIndex = Number(m.lastIndex) || 0;
    vaultCache.stale = m.stale === true;
    vaultCache.lastSummary = m.lastSummary || null;
  } catch (e) {
    vaultCache.ready = false;
    vaultCache.lastError = String(e);
  }
}
function vaultCacheStatus() {
  return {
    ok: true,
    ready: !!vaultCache.ready && fs.existsSync(VAULT_CACHE_DIR),
    syncing: !!vaultCache.syncing,
    stale: !!vaultCache.stale,
    files: vaultCache.files || 0,
    bytes: vaultCache.bytes || 0,
    syncedAt: vaultCache.syncedAt || 0,
    lastIndex: vaultCache.lastIndex || 0,
    lastError: vaultCache.lastError || '',
    mode: vaultCache.mode || '',
    cancelling: !!vaultCache.cancel,
    lastSummary: vaultCache.lastSummary || null
  };
}
function safeVaultRel(rel) {
  const s = String(rel || '').replace(/\\/g, '/');
  const parts = s.split('/');
  let bad = !s || s.charAt(0) === '/' || !/^(Wiki|Capture|RAW|A2A-Box|shared)\//.test(s);
  for (let i = 0; i < parts.length; i++) {
    if (parts[i] === '..' || parts[i] === '.') { bad = true; }
  }
  if (bad) { throw new Error('非法的 vault 路径：' + s); }
  return s;
}
function streamSnapshot(cfg, onLine) {
  return new Promise(function (resolve, reject) {
    let u = null;
    try { u = new URL(cfg.base + '/snapshot'); } catch (e) { reject(new Error('vault base 不合法')); return; }
    const lib = u.protocol === 'https:' ? https : http;
    const req = lib.request({
      hostname: u.hostname,
      port: u.port || (u.protocol === 'https:' ? 443 : 80),
      path: u.pathname + u.search,
      method: 'GET',
      headers: { 'Authorization': 'Bearer ' + cfg.token, 'Accept': 'application/x-ndjson' }
    }, function (res) {
      if (res.statusCode !== 200) {
        let b = '';
        res.setEncoding('utf8');
        res.on('data', function (c) { b += c; });
        res.on('end', function () {
          reject(new Error('vault snapshot HTTP ' + res.statusCode + ' ' + b.slice(0, 200)));
        });
        return;
      }
      let buf = '';
      let count = 0;
      res.setEncoding('utf8');
      res.on('data', function (chunk) {
        buf += chunk;
        let i = buf.indexOf('\n');
        while (i >= 0) {
          const line = buf.slice(0, i);
          buf = buf.slice(i + 1);
          if (line.trim()) {
            try { onLine(line); count++; } catch (e) { req.destroy(e); return; }
          }
          i = buf.indexOf('\n');
        }
      });
      res.on('end', function () {
        if (buf.trim()) {
          try { onLine(buf); count++; } catch (e) { reject(e); return; }
        }
        resolve({ count: count, lastIndex: Number(res.headers['x-vault-last-index']) || 0 });
      });
      res.on('error', reject);
    });
    req.on('error', reject);
    req.setTimeout(300000, function () { req.destroy(new Error('vault snapshot 超时')); });
    req.end();
  });
}
async function syncVaultCacheIncremental(cfg, c, t0) {
  const m = await httpJson({
    url: cfg.base + '/manifest',
    method: 'GET',
    headers: { 'Authorization': 'Bearer ' + cfg.token },
    timeoutMs: 30000
  });
  if (m.status !== 200) { throw new Error('vault manifest HTTP ' + m.status + ' ' + String(m.body || '').slice(0, 200)); }
  let remote = {};
  try { remote = JSON.parse(m.body || '{}'); } catch (e) { throw new Error('vault manifest JSON 解析失败'); }
  if (!Array.isArray(remote.files)) { throw new Error('vault 网关不支持 /manifest（需要先更新 vault-gateway）'); }
  let old = {};
  try { old = JSON.parse(readText(VAULT_CACHE_MANIFEST, '{}')); } catch (e) { old = {}; }
  const prev = old.files || {};
  const next = {};
  const remotePaths = {};
  let added = 0;
  let updated = 0;
  let deleted = 0;
  let skipped = 0;
  let bytes = 0;
  const agentId = currentAgentId(c);
  for (let i = 0; i < remote.files.length; i++) {
    if (vaultCache.cancel) { break; }
    const f = remote.files[i];
    let rel = '';
    try { rel = safeVaultRel(f.path); } catch (e) { continue; }
    remotePaths[rel] = true;
    const size = Number(f.size) || 0;
    const mtime = Number(f.mtime) || 0;
    bytes += size;
    next[rel] = { mtime: mtime, size: size };
    const oldEnt = prev[rel];
    if (oldEnt && Number(oldEnt.mtime) === mtime && Number(oldEnt.size) === size) {
      skipped++;
      continue;
    }
    const rr = await vaultReq(agentId, 'GET', '/read?path=' + encodeURIComponent(rel));
    if (rr.status !== 200) { throw new Error('读取 ' + rel + ' HTTP ' + rr.status); }
    let j = {};
    try { j = JSON.parse(rr.body || '{}'); } catch (e) { throw new Error('读取 ' + rel + ' 返回不是 JSON'); }
    if (j.ok === false) { throw new Error('读取 ' + rel + ' 失败：' + String(j.error || '')); }
    const content = String(j.content == null ? '' : j.content);
    const dest = path.join(VAULT_CACHE_DIR, rel);
    ensureDir(path.dirname(dest));
    writeText(dest, content);
    if (oldEnt) { updated++; } else { added++; }
  }
  if (!vaultCache.cancel) {
    Object.keys(prev).forEach(function (rel) {
      if (remotePaths[rel]) { return; }
      try { fs.unlinkSync(path.join(VAULT_CACHE_DIR, rel)); deleted++; } catch (e) { /* ignore */ }
    });
  }
  const lastIndex = Number(remote.lastIndex) || 0;
  const summary = {
    mode: 'incremental', added: added, updated: updated, deleted: deleted, skipped: skipped,
    ms: Date.now() - t0, cancelled: !!vaultCache.cancel
  };
  writeText(VAULT_CACHE_MANIFEST, JSON.stringify({ files: next, lastIndex: lastIndex, savedAt: Date.now() }, null, 2) + '\n');
  writeText(VAULT_CACHE_META, JSON.stringify({
    syncedAt: Date.now(), files: Object.keys(next).length, bytes: bytes,
    lastIndex: lastIndex, stale: false, lastSummary: summary
  }, null, 2) + '\n');
  vaultCache.ready = true;
  vaultCache.files = Object.keys(next).length;
  vaultCache.bytes = bytes;
  vaultCache.syncedAt = Date.now();
  vaultCache.lastIndex = lastIndex;
  vaultCache.stale = false;
  log('vault 增量同步完成：新增 ' + added + '，更新 ' + updated + '，删除 ' + deleted + '，跳过 ' + skipped);
  return summary;
}

async function syncVaultCache(mode, agentId) {
  mode = mode === 'incremental' ? 'incremental' : 'full';
  if (vaultCache.syncing) { return vaultCacheStatus(); }
  const c = loadConfig();
  const cfg = vaultConfig(agentId || currentAgentId(c));
  if (!cfg) { throw new Error('未配置 vault：先写 .config/vault.json'); }
  vaultCache.syncing = true;
  vaultCache.mode = mode;
  vaultCache.cancel = false;
  vaultCache.lastError = '';
  const t0 = Date.now();
  try {
    if (mode === 'incremental' && vaultCache.ready && fs.existsSync(VAULT_CACHE_MANIFEST)) {
      vaultCache.lastSummary = await syncVaultCacheIncremental(cfg, c, t0);
      return vaultCacheStatus();
    }
    const tmp = VAULT_CACHE_DIR + '.new';
    rmrf(tmp);
    ensureDir(tmp);
    let files = 0;
    let bytes = 0;
    const manifest = {};
    const result = await streamSnapshot(cfg, function (line) {
      if (vaultCache.cancel) { throw new Error('同步已取消'); }
      const e = JSON.parse(line);
      const rel = safeVaultRel(e.path);
      const dest = path.join(tmp, rel);
      ensureDir(path.dirname(dest));
      const content = String(e.content == null ? '' : e.content);
      writeText(dest, content);
      files++;
      bytes += Buffer.byteLength(content, 'utf8');
      manifest[rel] = { mtime: Number(e.mtime) || 0, size: Number(e.size) || Buffer.byteLength(content, 'utf8') };
    });
    const summary = { mode: 'full', added: files, updated: 0, deleted: 0, skipped: 0, ms: Date.now() - t0, cancelled: false };
    writeText(path.join(tmp, 'manifest.json'), JSON.stringify({ files: manifest, lastIndex: result.lastIndex || 0, savedAt: Date.now() }, null, 2) + '\n');
    writeText(path.join(tmp, 'meta.json'), JSON.stringify({
      syncedAt: Date.now(), files: files, bytes: bytes,
      lastIndex: result.lastIndex || 0, stale: false, lastSummary: summary
    }, null, 2) + '\n');
    const old = VAULT_CACHE_DIR + '.old';
    rmrf(old);
    if (fs.existsSync(VAULT_CACHE_DIR)) { fs.renameSync(VAULT_CACHE_DIR, old); }
    fs.renameSync(tmp, VAULT_CACHE_DIR);
    rmrf(old);
    vaultCache.ready = true;
    vaultCache.files = files;
    vaultCache.bytes = bytes;
    vaultCache.syncedAt = Date.now();
    vaultCache.lastIndex = result.lastIndex || 0;
    vaultCache.stale = false;
    vaultCache.lastSummary = summary;
    log('vault 缓存同步完成：' + files + ' 个文件，' + bytes + ' 字节');
    return vaultCacheStatus();
  } catch (e) {
    rmrf(VAULT_CACHE_DIR + '.new');
    vaultCache.lastError = String(e && e.message ? e.message : e);
    log('vault 缓存同步失败：' + vaultCache.lastError);
    throw e;
  } finally {
    vaultCache.syncing = false;
    vaultCache.mode = '';
    vaultCache.cancel = false;
  }
}
function clearVaultCache() {
  rmrf(VAULT_CACHE_DIR);
  rmrf(VAULT_CACHE_DIR + '.new');
  rmrf(VAULT_CACHE_DIR + '.old');
  vaultCache = { syncing: false, ready: false, files: 0, bytes: 0,
    syncedAt: 0, lastIndex: 0, stale: false, lastError: '', mode: '', cancel: false,
    lastSummary: null };
  log('vault 缓存已清空');
  return vaultCacheStatus();
}
function markVaultCacheStale() {
  if (!vaultCache.ready) { return; }
  vaultCache.stale = true;
  try {
    const m = JSON.parse(readText(VAULT_CACHE_META, '{}'));
    m.stale = true;
    writeText(VAULT_CACHE_META, JSON.stringify(m, null, 2) + '\n');
  } catch (e) { /* ignore */ }
}
function vaultTitleOf(text, rel) {
  const fm = String(text || '').match(/^---\s*\n([\s\S]*?)\n---/);
  if (fm) {
    const tm = fm[1].match(/^title:\s*(.+)$/m);
    if (tm) { return tm[1].trim().replace(/^["']|["']$/g, ''); }
  }
  const h = String(text || '').match(/^#\s+(.+)$/m);
  if (h) { return h[1].trim(); }
  return path.basename(rel).replace(/\.(md|canvas|base)$/i, '');
}
function walkVaultCache(absDir, relDir, out) {
  let entries = [];
  try { entries = fs.readdirSync(absDir, { withFileTypes: true }); } catch (e) { return; }
  entries.forEach(function (e) {
    if (e.name === 'meta.json' || e.name.charAt(0) === '.') { return; }
    const abs = path.join(absDir, e.name);
    const rel = relDir ? (relDir + '/' + e.name) : e.name;
    if (e.isDirectory()) { walkVaultCache(abs, rel, out); }
    else if (/\.(md|canvas|base)$/i.test(e.name)) { out.push(rel); }
  });
}
function vaultLocalSearch(q, limit) {
  const needle = String(q).toLowerCase();
  const files = [];
  walkVaultCache(VAULT_CACHE_DIR, '', files);
  const out = [];
  for (let i = 0; i < files.length; i++) {
    const rel = files[i];
    let text = '';
    let updatedAt = 0;
    try {
      const abs = path.join(VAULT_CACHE_DIR, rel);
      text = fs.readFileSync(abs, 'utf8');
      updatedAt = fs.statSync(abs).mtimeMs || 0;
    } catch (e) { continue; }
    const title = vaultTitleOf(text, rel);
    let score = 0;
    if (title.toLowerCase().indexOf(needle) >= 0) { score += 8; }
    if (rel.toLowerCase().indexOf(needle) >= 0) { score += 4; }
    const lower = text.toLowerCase();
    let at = lower.indexOf(needle);
    let count = 0;
    while (at >= 0 && count < 50) { count++; at = lower.indexOf(needle, at + needle.length); }
    if (count === 0 && score === 0) { continue; }
    score += Math.min(count, 20);
    const first = lower.indexOf(needle);
    const pos = first >= 0 ? first : 0;
    const snippet = text.slice(Math.max(0, pos - 80), Math.min(text.length, pos + 220))
      .replace(/\s+/g, ' ').trim();
    out.push({ path: rel, title: title, score: score, snippet: snippet, updatedAt: updatedAt });
  }
  out.sort(function (a, b) { return (b.score - a.score) || (b.updatedAt - a.updatedAt); });
  return { total: out.length, results: out.slice(0, limit) };
}
function vaultLocalRead(rel) {
  const safe = safeVaultRel(rel);
  const abs = path.join(VAULT_CACHE_DIR, safe);
  if (!fs.existsSync(abs)) { return null; }
  const st = fs.statSync(abs);
  if (st.isDirectory()) { throw new Error('是目录，不是文件'); }
  const text = readText(abs, '');
  return { path: safe, title: vaultTitleOf(text, safe), updatedAt: st.mtimeMs || 0, content: text };
}
function vaultLocalList(dir) {
  const safe = safeVaultRel(dir || 'Wiki');
  const abs = path.join(VAULT_CACHE_DIR, safe);
  if (!fs.existsSync(abs)) { throw new Error('目录不存在：' + safe); }
  const st = fs.statSync(abs);
  if (!st.isDirectory()) { throw new Error('不是目录：' + safe); }
  const entries = [];
  fs.readdirSync(abs, { withFileTypes: true }).forEach(function (e) {
    if (e.name.charAt(0) === '.' || e.name === 'meta.json') { return; }
    const p = path.join(abs, e.name);
    let s = null;
    try { s = fs.statSync(p); } catch (err) { s = null; }
    entries.push({ name: e.name, type: e.isDirectory() ? 'dir' : 'file',
      size: s ? s.size : 0, updatedAt: s ? (s.mtimeMs || 0) : 0 });
  });
  return { dir: safe, entries: entries, truncated: false };
}
function vaultLocalReady() {
  return !!vaultCache.ready && fs.existsSync(VAULT_CACHE_DIR);
}
function vaultTime(ms) {
  const d = new Date(Number(ms) || Date.now());
  return d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate());
}
function vaultParse(r) {
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (r.status !== 200 || !j || j.ok === false) {
    return { err: 'vault 网关失败：HTTP ' + r.status + ' ' + String(r.body || '').slice(0, 300) };
  }
  return { json: j };
}
async function vaultSearchTool(agentId, args) {
  const q = String(args.query || '').trim();
  if (!q) { return 'vault_search 需要 query。'; }
  const limit = Math.max(1, Math.min(30, Number(args.limit) || 10));
  let total = 0;
  let results = [];
  if (vaultLocalReady()) {
    const lr = vaultLocalSearch(q, limit);
    total = lr.total;
    results = lr.results;
  } else {
    const r = await vaultReq(agentId, 'GET', '/search?q=' + encodeURIComponent(q) + '&limit=' + limit, null);
    const pr = vaultParse(r);
    if (pr.err) { return pr.err; }
    total = Number(pr.json.total) || 0;
    results = Array.isArray(pr.json.results) ? pr.json.results : [];
  }
  if (results.length === 0) { return '知识库里没有找到「' + q + '」。换关键词再试，不要凭记忆编。'; }
  return results.map(function (x) {
    return '- ' + String(x.path || '') + ' | ' + String(x.title || '') +
      ' | ' + vaultTime(x.updatedAt) + ' | ' + String(x.snippet || '').replace(/\s+/g, ' ');
  }).join('\n') + '\n（共 ' + String(total || results.length) + ' 条匹配' +
    (vaultLocalReady() && vaultCache.stale ? '；本地缓存可能不是最新' : '') + '）';
}
async function vaultReadTool(agentId, args) {
  const p = String(args.path || '').trim();
  if (!p) { return 'vault_read 需要 path（来自 vault_search / vault_list）。'; }
  if (vaultLocalReady()) {
    try {
      const lr = vaultLocalRead(p);
      if (lr) {
        return '标题：' + String(lr.title || '') + '\n路径：' + String(lr.path || p) +
          '\n更新时间：' + vaultTime(lr.updatedAt) + '\n\n' + String(lr.content || '') +
          (vaultCache.stale ? '\n\n（本地缓存可能不是最新）' : '');
      }
    } catch (e) { /* fall through to remote */ }
  }
  const r = await vaultReq(agentId, 'GET', '/read?path=' + encodeURIComponent(p), null);
  const pr = vaultParse(r);
  if (pr.err) { return pr.err; }
  const j = pr.json;
  return '标题：' + String(j.title || '') + '\n路径：' + String(j.path || p) +
    '\n更新时间：' + vaultTime(j.updatedAt) + '\n\n' + String(j.content || '');
}
async function vaultListTool(agentId, args) {
  const dir = String(args.dir || 'Wiki').trim() || 'Wiki';
  let entries = null;
  let truncated = false;
  if (vaultLocalReady()) {
    try {
      const lr = vaultLocalList(dir);
      entries = lr.entries;
      truncated = !!lr.truncated;
    } catch (e) { entries = null; }
  }
  if (entries === null) {
    const r = await vaultReq(agentId, 'GET', '/list?dir=' + encodeURIComponent(dir), null);
    const pr = vaultParse(r);
    if (pr.err) { return pr.err; }
    entries = Array.isArray(pr.json.entries) ? pr.json.entries : [];
    truncated = !!pr.json.truncated;
  }
  if (entries.length === 0) { return '目录是空的：' + dir; }
  const lines = entries.map(function (x) {
    return (x.type === 'dir' ? '[目录] ' : '[文件] ') + String(x.name || '') +
      (x.type === 'file' ? ' · ' + String(x.size || 0) + 'B' : '');
  });
  if (truncated) { lines.push('（结果超过 500 条，已截断）'); }
  return '目录：' + dir + '\n' + lines.join('\n') +
    (vaultLocalReady() && vaultCache.stale ? '\n（本地缓存可能不是最新）' : '');
}
async function vaultCaptureTool(agentId, args) {
  const line = String(args.line || '').trim();
  if (!line) { return 'vault_capture 需要 line。'; }
  if (line.indexOf('\n') >= 0 || line.indexOf('\r') >= 0) { return 'line 必须是单行。'; }
  if (line.length > 2000) { return 'line 最多 2000 字。'; }
  const cols = line.split('|').map(function (x) { return x.trim(); });
  if (cols.length !== 7) { return 'line 必须是七列：日期 | 场景 | 事实或决策 | 为什么 | 怎么做 | 取向或偏好 | 状态（当前 ' + cols.length + ' 列）'; }
  const r = await vaultReq(agentId, 'POST', '/capture', { line: line });
  const pr = vaultParse(r);
  if (pr.err) { return pr.err; }
  markVaultCacheStale();
  return '已写入 Capture/fan：' + line + vaultWriteSyncTail(agentId);
}
async function vaultWriteTool(agentId, args) {
  const p = String(args.path || '').replace(/\\/g, '/');
  const content = String(args.content || '');
  const isIssue = p.indexOf('A2A-Box/issues/') === 0;
  const isShared = p.indexOf('shared/') === 0 && p.split('/').length === 2 && path.basename(p).charAt(0) !== '.';
  if (!isIssue && !isShared) {
    return 'vault_write 只允许写 A2A-Box/issues/ 下的工单，或 shared/ 根目录下的共享文件。';
  }
  if (p.indexOf('..') >= 0) {
    return '路径不合法：不能包含 ..';
  }
  if (isIssue && (!/\.md$/i.test(p) || path.basename(p).charAt(0) === '_')) {
    return '工单路径不合法：必须是 A2A-Box/issues/*.md，且不能写 _ 开头文件。';
  }
  if (!content.trim()) { return 'content 不能为空。'; }
  if (Buffer.byteLength(content, 'utf8') > 512 * 1024) { return 'content 超过 512KB。'; }
  const r = await vaultReq(agentId, 'POST', '/write', { path: p, content: content });
  const pr = vaultParse(r);
  if (pr.err) { return pr.err; }
  markVaultCacheStale();
  return (isIssue ? '已写入工单：' : '已写入共享区：') + p + vaultWriteSyncTail(agentId);
}

function normalizeIssueMovePath(p) {
  const s = String(p || '').replace(/\\/g, '/').trim();
  if (!s || s.charAt(0) === '/' || s.indexOf('..') >= 0) { return ''; }
  const parts = s.split('/');
  if (parts.length < 3 || parts[0] !== 'A2A-Box' || parts[1] !== 'issues') { return ''; }
  if (parts.length === 4) {
    if (parts[2] !== 'done' && parts[2] !== 'cancelled') { return ''; }
  } else if (parts.length !== 3) {
    return '';
  }
  const base = parts[parts.length - 1];
  if (!/\.md$/i.test(base) || base.charAt(0) === '_') { return ''; }
  return s;
}

async function vaultMoveTool(agentId, args) {
  const from = normalizeIssueMovePath(args.from);
  const to = normalizeIssueMovePath(args.to);
  if (!from || !to) {
    return 'vault_move 只允许 A2A-Box/issues 根目录及 done/、cancelled/ 下的 .md 工单，不能是 _ 开头文件或包含 ..。';
  }
  if (from === to) {
    return 'from 和 to 相同，不需要移动。';
  }
  const r = await vaultReq(agentId, 'POST', '/move', { from: from, to: to });
  const pr = vaultParse(r);
  if (pr.err) { return pr.err; }
  markVaultCacheStale();
  return '已移动：' + from + ' → ' + to + vaultWriteSyncTail(agentId);
}

// 写 Vault 成功后：异步补一次增量同步，不阻塞写操作返回
function vaultWriteSyncTail(agentId) {
  if (!vaultLocalReady()) { return ''; }
  const auto = maybeAutoVaultSync(agentId);
  if (auto === 'started') { return '\n本地缓存已标记为过期，已触发后台增量同步。'; }
  if (auto === 'running') { return '\n本地缓存已标记为过期，增量同步已在后台进行。'; }
  if (auto === 'off') { return '\n本地缓存已标记为过期，自动同步已关闭，需要在设置里手动同步。'; }
  return '\n本地缓存已标记为过期，需要在设置里手动同步。';
}

function maybeAutoVaultSync(agentId) {
  if (!vaultLocalReady()) { return 'no-cache'; }
  if (vaultCache.syncing) { return 'running'; }
  let c = null;
  try { c = loadConfig(); } catch (e) { c = null; }
  if (c && c.vaultAutoSync === false) { return 'off'; }
  syncVaultCache('incremental', agentId).catch(function (e) {
    log('vault 自动增量同步失败：' + String(e && e.message ? e.message : e));
  });
  return 'started';
}

function vaultSyncSummary(st) {
  const s = st && st.lastSummary ? st.lastSummary : null;
  const mode = s && s.mode ? s.mode : (st && st.mode ? st.mode : 'incremental');
  if (!s) {
    return 'Vault 缓存' + (mode === 'full' ? '全量' : '增量') + '同步完成：' +
      (st && st.files ? st.files : 0) + ' 个文件，stale=' + (st && st.stale ? 'true' : 'false');
  }
  return 'Vault 缓存' + (s.mode === 'full' ? '全量' : '增量') + '同步完成：' +
    '新增 ' + (s.added || 0) + '，更新 ' + (s.updated || 0) +
    '，删除 ' + (s.deleted || 0) + '，跳过 ' + (s.skipped || 0) +
    '，耗时 ' + (s.ms || 0) + 'ms' + (s.cancelled ? '（已取消）' : '') +
    '；当前 ' + (st.files || 0) + ' 个文件，stale=' + (st.stale ? 'true' : 'false');
}

async function vaultSyncTool(agentId, args) {
  const mode = args && args.mode === 'full' ? 'full' : 'incremental';
  if (vaultCache.syncing) {
    return 'Vault 缓存正在同步中（' + (vaultCache.mode || mode) + '），当前 ' +
      (vaultCache.files || 0) + ' 个文件；完成后再试。';
  }
  try {
    const st = await syncVaultCache(mode, agentId);
    // syncVaultCache 的返回对象是在 finally 之前构造的，里面的 syncing 可能还是 true；
    // await 之后看实时状态才能区分“刚跑完”和“真的还在跑”。
    if (vaultCache.syncing) {
      return 'Vault 缓存正在同步中，完成后再试。';
    }
    return vaultSyncSummary(st);
  } catch (e) {
    return 'Vault 同步失败：' + String(e && e.message ? e.message : e);
  }
}

// ── 公司任务看板（dashboard_task）──────────────────────────────────────────
function tasksConfig(agentId) {
  const cands = [path.join(agentRoot(agentId), '.config', 'tasks.json'),
    path.join(WORKDIR, '.config', 'tasks.json')];
  for (let i = 0; i < cands.length; i++) {
    try {
      if (fs.existsSync(cands[i])) {
        const j = JSON.parse(readText(cands[i], '{}'));
        if (j && j.base && (j.token || (j.username && j.password))) {
          return { base: String(j.base).replace(/\/+$/, ''), token: String(j.token || ''),
            username: String(j.username || ''), password: String(j.password || '') };
        }
      }
    } catch (e) { log('读取 tasks.json 失败：' + String(e)); }
  }
  return null;
}
const tasksAuthCache = {};
async function tasksToken(agentId, force) {
  const cfg = tasksConfig(agentId);
  if (!cfg) { throw new Error('未配置任务系统：.config/tasks.json'); }
  const key = cfg.base + '|' + (cfg.username || 'token');
  if (!force && tasksAuthCache[key]) { return tasksAuthCache[key]; }
  if (cfg.token) { tasksAuthCache[key] = cfg.token; return cfg.token; }
  const r = await httpJson({ url: cfg.base + '/api/login', method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: { username: cfg.username, password: cfg.password, rememberMe: true },
    timeoutMs: 15000 });
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (r.status !== 200 || !j || !j.token) {
    throw new Error('任务系统登录失败：HTTP ' + r.status + ' ' + String(r.body || '').slice(0, 200));
  }
  tasksAuthCache[key] = String(j.token);
  return tasksAuthCache[key];
}
async function tasksRequest(agentId, method, p, body, retry) {
  const cfg = tasksConfig(agentId);
  if (!cfg) { throw new Error('未配置任务系统：.config/tasks.json'); }
  const token = await tasksToken(agentId, false);
  const r = await httpJson({ url: cfg.base + p, method: method,
    headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token },
    body: body, timeoutMs: 25000 });
  if (r.status === 401 && cfg.username && cfg.password && retry !== false) {
    await tasksToken(agentId, true);
    return await tasksRequest(agentId, method, p, body, false);
  }
  return r;
}
function tasksParse(r) {
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (r.status < 200 || r.status >= 300) {
    throw new Error('任务系统 HTTP ' + r.status + '：' + String(r.body || '').slice(0, 300));
  }
  return j;
}
function tasksDateIso(v) {
  const s = String(v || '').trim();
  if (!s) { return null; }
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    const p = s.split('-');
    return new Date(Number(p[0]), Number(p[1]) - 1, Number(p[2])).toISOString();
  }
  const t = Date.parse(s);
  return isNaN(t) ? null : new Date(t).toISOString();
}
function tasksStamp() {
  const d = new Date(Date.now() + 8 * 3600 * 1000);
  const p = function (n) { return ('0' + n).slice(-2); };
  return d.getUTCFullYear() + '年' + p(d.getUTCMonth() + 1) + '月' + p(d.getUTCDate()) + '日更新\n';
}
function tasksWriteAllowed(source) {
  if (String(source) !== 'Todolist_System') {
    return '只允许修改 Todolist_System 来源的任务；其他来源由各自负责人在会上修改。';
  }
  return '';
}
async function tasksTodolistGroups(agentId) {
  const r = await tasksRequest(agentId, 'GET', '/api/groups/Todolist_System', null);
  const j = tasksParse(r);
  return Array.isArray(j) ? j.map(String) : [];
}
async function tasksTodolistProjects(agentId, groupName) {
  const r = await tasksRequest(agentId, 'GET',
    '/api/projects/Todolist_System/' + encodeURIComponent(groupName), null);
  const j = tasksParse(r);
  return Array.isArray(j) ? j.map(String) : [];
}
function tasksGroupHint(groups) {
  return groups.length > 0 ? '当前分组：' + groups.join('、') : '当前没有任何分组。';
}
function tasksOneLine(t) {
  const due = t.dueDate ? String(t.dueDate).slice(0, 10) : '无截止';
  return '- [' + String(t.source || '') + '] ' + String(t.title || '') +
    ' | ' + String(t.module || '-') + ' | ' + String(t.assignee || '-') +
    ' | ' + String(t.status || '-') + ' | ' + due + ' | id=' + String(t._id || t.sourceId || '');
}
async function tasksQueryTool(agentId, args) {
  const q = new URLSearchParams();
  const map = ['source', 'module', 'assignee', 'status', 'priority', 'search'];
  map.forEach(function (k) { if (args[k]) { q.set(k, String(args[k])); } });
  const limit = Math.max(1, Math.min(100, Number(args.limit) || 30));
  const r = await tasksRequest(agentId, 'GET', '/api/tasks?' + q.toString(), null);
  const arr = tasksParse(r);
  if (!Array.isArray(arr) || arr.length === 0) { return '没有匹配的任务。'; }
  const lines = arr.slice(0, limit).map(tasksOneLine);
  if (arr.length > limit) { lines.push('（共 ' + arr.length + ' 条，已显示前 ' + limit + ' 条）'); }
  return lines.join('\n');
}
async function tasksGetTool(agentId, args) {
  const source = String(args.source || '');
  const id = String(args.id || '');
  if (!source || !id) { return 'tasks_get 需要 source 和 id。'; }
  const r = await tasksRequest(agentId, 'GET', '/api/tasks/' + encodeURIComponent(source) + '/' + encodeURIComponent(id), null);
  const t = tasksParse(r);
  return '标题：' + String(t.title || '') + '\n来源：' + String(t.source || source) +
    '\n模块：' + String(t.module || '') + '\n责任人：' + String(t.assignee || '') +
    '\n状态：' + String(t.status || '') + '\n优先级：' + String(t.priority || '') +
    '\n截止：' + (t.dueDate ? String(t.dueDate).slice(0, 10) : '无') +
    '\nID：' + String(t._id || id) + '\n\n描述：\n' + String(t.description || '');
}
async function tasksMetaTool(agentId) {
  const out = [];
  const sources = tasksParse(await tasksRequest(agentId, 'GET', '/api/sources', null));
  out.push('来源：' + (Array.isArray(sources) ? sources.join(', ') : ''));
  const modules = tasksParse(await tasksRequest(agentId, 'GET', '/api/modules', null));
  out.push('模块：' + (Array.isArray(modules) ? modules.slice(0, 60).join(', ') : ''));
  const assignees = tasksParse(await tasksRequest(agentId, 'GET', '/api/assignees', null));
  out.push('责任人：' + (Array.isArray(assignees) ? assignees.slice(0, 60).join(', ') : ''));
  const stats = tasksParse(await tasksRequest(agentId, 'GET', '/api/stats', null));
  out.push('统计：总数 ' + String(stats.total || 0) +
    '，状态 ' + JSON.stringify(stats.byStatus || {}) +
    '，来源 ' + JSON.stringify(stats.bySource || {}));
  return out.join('\n');
}
async function tasksCreateTool(agentId, args) {
  const source = String(args.source || '');
  const bad = tasksWriteAllowed(source);
  if (bad) { return bad; }
  const title = String(args.title || '').trim();
  if (!title) { return 'tasks_create 需要 title。'; }
  const groupName = String(args.groupName || '').trim();
  const projectName = String(args.projectName || '').trim();
  const assignee = String(args.assignee || '').trim();
  if (!groupName || !projectName || !assignee) {
    return 'Todolist_System 新建任务必须提供 groupName、projectName、assignee。\n' +
      '缺失时不能建：请先告诉我分组、项目、责任人。';
  }
  let groups = [];
  try { groups = await tasksTodolistGroups(agentId); } catch (e) {
    return '无法读取 Todolist 分组：' + String(e && e.message ? e.message : e);
  }
  if (groups.indexOf(groupName) < 0) {
    return 'Todolist_System 里没有分组「' + groupName + '」。\n' +
      'dashboard 不能创建分组/项目，需要先在 Todo 系统里建好。\n' + tasksGroupHint(groups);
  }
  let projects = [];
  try { projects = await tasksTodolistProjects(agentId, groupName); } catch (e) {
    return '无法读取分组「' + groupName + '」下的项目：' + String(e && e.message ? e.message : e);
  }
  if (projects.indexOf(projectName) < 0) {
    return '分组「' + groupName + '」下没有项目「' + projectName + '」。\n' +
      'dashboard 不能创建项目，需要先在 Todo 系统里建好。\n' +
      (projects.length > 0 ? '当前项目：' + projects.join('、') : '当前分组没有项目。');
  }
  const due = tasksDateIso(args.dueDate);
  if (args.dueDate && !due) { return 'dueDate 格式不对：用 YYYY-MM-DD。'; }
  const status = String(args.status || '进行中');
  const priority = String(args.priority || 'medium');
  if (args.confirm !== true) {
    return '将新建 Todolist 任务：\n标题：' + title +
      (args.description ? '\n描述：' + String(args.description) : '') +
      (due ? '\n截止：' + String(args.dueDate) : '') +
      '\n状态：' + status + '\n优先级：' + priority +
      '\n分组：' + groupName + '\n项目：' + projectName +
      '\n责任人：' + assignee +
      '\n\n确认后请带 confirm=true 再调用。';
  }
  const body = { source: 'Todolist_System', title: title, description: String(args.description || ''),
    dueDate: due, status: status, priority: priority,
    groupName: groupName, projectName: projectName, person: assignee };
  const t = tasksParse(await tasksRequest(agentId, 'POST', '/api/tasks', body));
  return '已创建任务：' + String(t.title || title) + '（id=' + String(t._id || '') + '，track=1）';
}
async function tasksUpdateTool(agentId, args) {
  const source = String(args.source || '');
  const id = String(args.id || '');
  const bad = tasksWriteAllowed(source);
  if (bad) { return bad; }
  if (!id) { return 'tasks_update 需要 id。'; }
  const data = {};
  ['title', 'description', 'module', 'groupName', 'assignee', 'status', 'priority'].forEach(function (k) {
    if (args[k] !== undefined && args[k] !== null && String(args[k]).length > 0) { data[k] = String(args[k]); }
  });
  if (args.dueDate !== undefined && args.dueDate !== null && String(args.dueDate).length > 0) {
    const iso = tasksDateIso(args.dueDate);
    if (!iso) { return 'dueDate 格式不对：用 YYYY-MM-DD。'; }
    data.dueDate = iso;
  }
  if (Object.keys(data).length === 0) { return '没有要修改的字段。'; }
  if (data.groupName !== undefined || data.module !== undefined) {
    const cur = tasksParse(await tasksRequest(agentId, 'GET',
      '/api/tasks/' + encodeURIComponent(source) + '/' + encodeURIComponent(id), null));
    const g = String(data.groupName !== undefined ? data.groupName : (cur.groupName || ''));
    const proj = String(data.module !== undefined ? data.module : (cur.module || ''));
    if (!g || !proj) { return '修改分组/项目时，必须能确定 groupName 和 module。'; }
    const groups = await tasksTodolistGroups(agentId);
    if (groups.indexOf(g) < 0) {
      return 'Todolist_System 里没有分组「' + g + '」。dashboard 不能创建分组，需要先在 Todo 系统里建好。\n' + tasksGroupHint(groups);
    }
    const projects = await tasksTodolistProjects(agentId, g);
    if (projects.indexOf(proj) < 0) {
      return '分组「' + g + '」下没有项目「' + proj + '」。dashboard 不能创建项目，需要先在 Todo 系统里建好。\n' +
        (projects.length > 0 ? '当前项目：' + projects.join('、') : '当前分组没有项目。');
    }
  }
  if (args.confirm !== true) {
    return '将修改任务 ' + id + '：\n' + Object.keys(data).map(function (k) { return k + '=' + String(data[k]); }).join('\n') +
      '\n\n确认后请带 confirm=true 再调用。';
  }
  const t = tasksParse(await tasksRequest(agentId, 'PUT', '/api/tasks/' + encodeURIComponent(source) + '/' + encodeURIComponent(id), data));
  return '已更新任务：' + String(t.title || id);
}
async function tasksProgressTool(agentId, args) {
  const source = String(args.source || '');
  const id = String(args.id || '');
  const bad = tasksWriteAllowed(source);
  if (bad) { return bad; }
  const text = String(args.text || '').trim();
  if (!id || !text) { return 'tasks_progress 需要 id 和 text。'; }
  const cur = tasksParse(await tasksRequest(agentId, 'GET', '/api/tasks/' + encodeURIComponent(source) + '/' + encodeURIComponent(id), null));
  const stamp = tasksStamp();
  const old = String(cur.description || '').replace(/\s+$/, '');
  const next = (old ? old + '\n\n' : '') + stamp + text;
  if (args.confirm !== true) {
    return '将给任务 ' + id + ' 追加进度：\n\n' + stamp + text +
      '\n\n确认后请带 confirm=true 再调用。';
  }
  const data = { description: next };
  if (args.status) { data.status = String(args.status); }
  const t = tasksParse(await tasksRequest(agentId, 'PUT', '/api/tasks/' + encodeURIComponent(source) + '/' + encodeURIComponent(id), data));
  return '已追加进度：' + String(t.title || id) + '\n' + stamp + text;
}
async function tasksStatusTool(agentId, args) {
  const source = String(args.source || '');
  const id = String(args.id || '');
  const bad = tasksWriteAllowed(source);
  if (bad) { return bad; }
  const status = String(args.status || '');
  if (!id || !status) { return 'tasks_status 需要 id 和 status。'; }
  if (args.confirm !== true) { return '将把任务 ' + id + ' 的状态改为「' + status + '」。确认后带 confirm=true 再调用。'; }
  const t = tasksParse(await tasksRequest(agentId, 'PUT', '/api/tasks/' + encodeURIComponent(source) + '/' + encodeURIComponent(id), { status: status }));
  return '已修改状态：' + String(t.title || id) + ' → ' + status;
}
async function tasksDueTool(agentId, args) {
  const source = String(args.source || '');
  const id = String(args.id || '');
  const bad = tasksWriteAllowed(source);
  if (bad) { return bad; }
  const iso = tasksDateIso(args.dueDate);
  if (!id || !iso) { return 'tasks_due 需要 id 和 YYYY-MM-DD 格式的 dueDate。'; }
  if (args.confirm !== true) { return '将把任务 ' + id + ' 的截止日期改为 ' + String(args.dueDate) + '。确认后带 confirm=true 再调用。'; }
  const t = tasksParse(await tasksRequest(agentId, 'PUT', '/api/tasks/' + encodeURIComponent(source) + '/' + encodeURIComponent(id), { dueDate: iso }));
  return '已修改截止日期：' + String(t.title || id) + ' → ' + String(args.dueDate);
}

async function locationTool(args) {
  const base = String(process.env.AGENT_DEVICE_BASE || '');
  if (!base) { return '设备桥未启动（AGENT_DEVICE_BASE 为空），无法读取位置。'; }
  const precise = args.precise !== false;
  const r = await httpJson({ url: base + '/location?precise=' + (precise ? '1' : '0'),
    method: 'GET', timeoutMs: precise ? 20000 : 12000 });
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (!j) { return '位置服务返回异常：' + String(r.body).slice(0, 200); }
  if (!j.ok) {
    return String(j.error || '定位失败') +
      (j.detail ? '\n诊断：' + String(j.detail) : '');
  }
  const ts = Number(j.time) || Date.now();
  const d = new Date(ts);
  const pad = function (n) { return ('0' + n).slice(-2); };
  const when = d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' +
    pad(d.getHours()) + ':' + pad(d.getMinutes());
  let out = '当前位置：纬度 ' + Number(j.latitude).toFixed(6) + '，经度 ' + Number(j.longitude).toFixed(6) +
    '，精度 ±' + Math.round(Number(j.accuracy) || 0) + 'm，时间 ' + when;
  if (String(j.precision || '') === 'coarse') { out += '（粗略定位）'; }
  if (j.isMock === true) { out += '（系统返回的是模拟位置）'; }
  if (j.warning) { out += '\n注意：' + String(j.warning); }
  if (j.detail) { out += '\n诊断：' + String(j.detail); }
  return out;
}

function visionTarget(c, agentId) {
  let p = null;
  for (let i = 0; i < c.providers.length; i++) {
    if (c.providers[i].id === 'deepseek') { p = c.providers[i]; break; }
  }
  if (!p) {
    for (let i = 0; i < c.providers.length; i++) {
      if (c.providers[i].models && c.providers[i].models.indexOf('deepseek-flash') >= 0) {
        p = c.providers[i];
        break;
      }
    }
  }
  if (!p) { p = providerOf(c, agentId); }
  const model = (p.models && p.models.indexOf('deepseek-flash') >= 0)
    ? 'deepseek-flash' : (agentCfg(c, agentId).model || (p.models && p.models[0]) || '');
  return { provider: p, model: model };
}

async function visionChat(c, agentId, question, imagePath) {
  const t = visionTarget(c, agentId);
  if (!t.provider || !t.provider.key) {
    return '视觉模型未配置：需要 deepseek provider 和 key。';
  }
  let buf = null;
  try { buf = fs.readFileSync(imagePath); } catch (e) {
    return '读取图片失败：' + String(e);
  }
  if (buf.length > 20 * 1024 * 1024) {
    return '图片太大（' + Math.round(buf.length / 1024 / 1024) + 'MB），上限 20MB；请压缩或截图后再试。';
  }
  const lower = String(imagePath).toLowerCase();
  let mime = 'image/jpeg';
  if (lower.endsWith('.png')) { mime = 'image/png'; }
  else if (lower.endsWith('.webp')) { mime = 'image/webp'; }
  else if (lower.endsWith('.bmp')) { mime = 'image/bmp'; }
  else if (lower.endsWith('.gif')) { mime = 'image/gif'; }
  const b64 = buf.toString('base64');
  const q = String(question || '').trim() ||
    '请先完整识别并输出图片中的所有文字（OCR），保留数字、金额、日期、账号和表格结构；' +
    '然后再用一两句话说明图片是什么。看不清的字用「□」标出，不要猜。';
  let url = '';
  try { url = new URL('/v1/chat/completions', t.provider.base).toString(); }
  catch (e) { return '视觉 provider base 不合法：' + t.provider.base; }
  const payload = {
    model: t.model,
    max_tokens: 3000,
    temperature: 0,
    messages: [{
      role: 'user',
      content: [
        { type: 'text', text: q },
        { type: 'image_url', image_url: { url: 'data:' + mime + ';base64,' + b64 } }
      ]
    }]
  };
  const r = await httpJson({ url: url, method: 'POST',
    headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + (t.provider.key || '') },
    body: payload, timeoutMs: 180000 });
  let d = null;
  try { d = JSON.parse(r.body); } catch (e) { d = null; }
  if (r.status !== 200 || !d || !d.choices || !d.choices[0] || !d.choices[0].message) {
    return '视觉模型调用失败：HTTP ' + r.status + ' ' + String(r.body).slice(0, 300);
  }
  const content = d.choices[0].message.content;
  if (typeof content === 'string') { return content; }
  if (Array.isArray(content)) {
    return content.map(function (x) { return x && x.text ? String(x.text) : ''; }).join('\n').trim();
  }
  return String(content || '');
}

async function pickAndLook(agentId, args, endpoint, label) {
  const base = String(process.env.AGENT_DEVICE_BASE || '');
  if (!base) { return '设备桥未启动（AGENT_DEVICE_BASE 为空）。'; }
  const r = await httpJson({ url: base + endpoint, method: 'GET', timeoutMs: 180000 });
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (!j || !j.ok) {
    return String((j && j.error) || (label + '失败：HTTP ' + r.status));
  }
  const desc = await visionChat(loadConfig(), agentId, args.question, j.path);
  return label + '完成：' + j.path + '\n\n' + desc;
}
async function cameraLookTool(agentId, args) {
  return await pickAndLook(agentId, args, '/camera/pick', '拍照');
}
async function photoLookTool(agentId, args) {
  return await pickAndLook(agentId, args, '/photo/pick', '选图');
}

// 找聊天上传的图片：优先按相对路径；只给文件名时在 inbox/ 和 files/inbox/ 下找
function findAgentFile(agentId, raw) {
  const root = agentRoot(agentId);
  const s = String(raw || '').replace(/\\/g, '/').trim();
  if (!s) { throw new Error('缺 path'); }
  if (s.indexOf('/') >= 0) { return insideUserFile(s, root); }
  const dirs = [path.join(root, 'inbox'), path.join(root, 'files', 'inbox')];
  for (let i = 0; i < dirs.length; i++) {
    const dir = dirs[i];
    if (!fs.existsSync(dir)) { continue; }
    const direct = path.join(dir, s);
    try {
      if (fs.statSync(direct).isFile()) { return direct; }
    } catch (e) { /* keep looking */ }
    let subs = [];
    try { subs = fs.readdirSync(dir, { withFileTypes: true }); } catch (e) { subs = []; }
    for (let j = 0; j < subs.length; j++) {
      if (!subs[j].isDirectory()) { continue; }
      const p = path.join(dir, subs[j].name, s);
      try {
        if (fs.statSync(p).isFile()) { return p; }
      } catch (e) { /* next */ }
    }
  }
  throw new Error('找不到文件：' + raw + '。聊天上传的文件在 inbox/<会话ID>/ 下。');
}

async function imageLookTool(agentId, args) {
  let abs = '';
  try { abs = findAgentFile(agentId, args.path); } catch (e) { return String(e.message || e); }
  if (/(heic|heif)$/i.test(abs)) {
    return '暂不支持 HEIC/HEIF，请先转成 JPG 再上传。';
  }
  if (!/\.(jpe?g|png|webp|bmp|gif)$/i.test(abs)) {
    return '不是图片文件：' + args.path;
  }
  let st = null;
  try { st = fs.statSync(abs); } catch (e) { return '图片不存在：' + args.path; }
  if (!st.isFile()) { return '不是文件：' + args.path; }
  if (st.size > 20 * 1024 * 1024) {
    return '图片太大（' + Math.round(st.size / 1024 / 1024) + 'MB），上限 20MB；请压缩后再试。';
  }
  const desc = await visionChat(loadConfig(), agentId, args.question, abs);
  const rel = path.relative(agentRoot(agentId), abs).replace(/\\/g, '/');
  return '图片：' + rel + '\n\n' + desc;
}

function fanToolsCfg(agentId) {
  const p = path.join(agentRoot(agentId), '.config', 'fan-tools.json');
  if (!fs.existsSync(p)) { throw new Error('未配置 .config/fan-tools.json'); }
  let c = null;
  try { c = JSON.parse(fs.readFileSync(p, 'utf8')); } catch (e) { throw new Error('fan-tools.json 解析失败'); }
  if (!c || !c.base || !c.token) { throw new Error('fan-tools.json 缺少 base/token'); }
  return { base: String(c.base).replace(/\/+$/, ''), token: String(c.token) };
}

const TEXT_EXTS = ['.txt', '.md', '.csv', '.json', '.log', '.xml', '.html', '.htm'];
const OFFICE_EXTS = ['.pdf', '.docx', '.xlsx', '.pptx'];

// 文档读取：文本直接读；PDF/Office 上传到已配置的文档提取服务（fan-tools）提取文本。
// 图片不走这里，避免把图片当文档解析。
async function documentReadTool(agentId, args) {
  let abs = '';
  try { abs = findAgentFile(agentId, args.path); } catch (e) { return String(e.message || e); }
  const ext = path.extname(abs).toLowerCase();
  const rel = path.relative(agentRoot(agentId), abs).replace(/\\/g, '/');
  let st = null;
  try { st = fs.statSync(abs); } catch (e) { return '文件不存在：' + args.path; }
  if (!st.isFile()) { return '不是文件：' + args.path; }
  const maxChars = Math.max(1000, Math.min(50000, Number(args.maxChars) || 20000));
  if (/\.(jpe?g|png|webp|bmp|gif|heic|heif)$/i.test(ext)) {
    return '图片请用 image_look(path, question) 做 OCR。';
  }
  if (TEXT_EXTS.indexOf(ext) >= 0) {
    if (st.size > 20 * 1024 * 1024) { return '文本文件超过 20MB'; }
    const all = fs.readFileSync(abs, 'utf8');
    return '文件：' + rel + '\n\n' + all.slice(0, maxChars) +
      (all.length > maxChars ? '\n\n（已截断，共 ' + all.length + ' 字）' : '');
  }
  // 没有扩展名的文件也交给 M1 按文件头识别（电子发票常见文件名被截断）
  if (ext.length > 0 && OFFICE_EXTS.indexOf(ext) < 0) {
    return '暂不支持的文件类型：' + ext + '。支持 PDF/Word/Excel/PPT/txt/csv/md。';
  }
  if (st.size > 100 * 1024 * 1024) { return '文件超过 100MB'; }
  let cfg = null;
  try { cfg = fanToolsCfg(agentId); } catch (e) { return '文档提取服务（fan-tools）未配置：' + String(e.message || e); }
  let buf = null;
  try { buf = fs.readFileSync(abs); } catch (e) { return '读取文件失败：' + String(e.message || e); }
  const name = String(Date.now()) + '-' + path.basename(abs);
  let up = null;
  try {
    up = await httpRaw({ url: cfg.base + '/upload/' + encodeURIComponent(name), method: 'PUT',
      headers: { 'X-Token': cfg.token, 'Content-Type': 'application/octet-stream' },
      body: buf, timeoutMs: 120000 });
  } catch (e) { return 'M1 上传失败：' + String(e.message || e); }
  if (up.status !== 200) {
    return 'M1 上传失败：HTTP ' + up.status + ' ' + up.body.toString('utf8').slice(0, 200);
  }
  let ex = null;
  try {
    ex = await httpRaw({ url: cfg.base + '/extract', method: 'POST',
      headers: { 'X-Token': cfg.token, 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: name, maxChars: maxChars }), timeoutMs: 180000 });
  } catch (e) { return 'M1 解析失败：' + String(e.message || e); }
  let j = null;
  try { j = JSON.parse(ex.body.toString('utf8')); } catch (e) { j = null; }
  if (ex.status !== 200 || !j || j.ok === false) {
    return 'M1 解析失败：HTTP ' + ex.status + ' ' +
      String((j && j.error) || ex.body.toString('utf8')).slice(0, 500);
  }
  let out = '文件：' + rel + '（M1 提取，' + String(j.type || ext) + '）\n';
  if (j.pages) { out += '页数：' + j.pages + '\n'; }
  if (j.text) { out += '\n' + String(j.text); } else { out += '\n（没有提取到文本）'; }
  if (j.note) { out += '\n注意：' + String(j.note); }
  if (j.truncated) { out += '\n（内容已截断，共 ' + j.chars + ' 字）'; }
  return out.trim();
}

function agentConfigPath(agentId, rel) {
  const root = agentRoot(agentId);
  const abs = path.resolve(root, String(rel || ''));
  if (abs !== root && abs.indexOf(root + path.sep) !== 0) {
    throw new Error('路径越界：' + rel);
  }
  return abs;
}

function loadSshConfig(agentId) {
  const p = agentConfigPath(agentId, '.config/ssh.json');
  if (!fs.existsSync(p)) { throw new Error('SSH 未配置：缺少 .config/ssh.json'); }
  let c = null;
  try { c = JSON.parse(fs.readFileSync(p, 'utf8')); } catch (e) { throw new Error('ssh.json 解析失败'); }
  if (!c || !c.hosts || typeof c.hosts !== 'object') { throw new Error('ssh.json 缺少 hosts'); }
  return c;
}

function loadSsh2(agentId) {
  const p = agentConfigPath(agentId, 'lib/ssh2.bundle.v2.js');
  if (!fs.existsSync(p)) { throw new Error('SSH 组件未安装：缺少 lib/ssh2.bundle.v2.js'); }
  const s = require(p);
  if (!s || typeof s.Client !== 'function') { throw new Error('SSH 组件加载失败'); }
  return s;
}

function sshKeyFingerprint(key) {
  return 'SHA256:' + crypto.createHash('sha256').update(key).digest('base64').replace(/=+$/, '');
}

function sshAudit(agentId, entry) {
  try {
    const dir = agentConfigPath(agentId, 'logs');
    if (!fs.existsSync(dir)) { fs.mkdirSync(dir, { recursive: true }); }
    fs.appendFileSync(path.join(dir, 'ssh-audit.jsonl'), JSON.stringify(entry) + '\n');
  } catch (e) { /* 审计失败不阻断命令 */ }
}

async function sshExecTool(agentId, args) {
  let cfg = null;
  try { cfg = loadSshConfig(agentId); } catch (e) { return String(e.message || e); }
  const alias = String(args.host || '').trim();
  const h = cfg.hosts[alias];
  if (!h || typeof h !== 'object') {
    return '未知主机别名：' + (alias || '(空)') + '。可用：' + Object.keys(cfg.hosts).join('、');
  }
  const command = String(args.command || '').trim();
  if (!command) { return '缺 command'; }
  if (command.length > 8000) { return '命令太长（上限 8000 字）'; }
  let ssh2 = null;
  try { ssh2 = loadSsh2(agentId); } catch (e) { return String(e.message || e); }
  let key = null;
  try {
    key = fs.readFileSync(agentConfigPath(agentId, String(h.key || '.config/ssh/fan_ed25519')));
  } catch (e) {
    return 'SSH 私钥读取失败：' + String(e.message || e);
  }
  const expected = String(h.hostKeySha256 || '').trim();
  if (!expected) { return '主机 ' + alias + ' 缺少 hostKeySha256，拒绝连接'; }
  const def = cfg.defaults || {};
  const port = Number(h.port || def.port || 22);
  const timeoutMs = Math.max(2000, Math.min(120000, Number(args.timeoutMs || def.timeoutMs || 30000)));
  const maxOutput = Math.max(1000, Math.min(100000, Number(def.maxOutput || 20000)));
  const start = Date.now();
  return await new Promise(function (resolve) {
    const c = new ssh2.Client();
    let stdout = '';
    let stderr = '';
    let finished = false;
    let timer = null;
    const finish = function (ok, text, code) {
      if (finished) { return; }
      finished = true;
      if (timer) { clearTimeout(timer); }
      try { c.end(); } catch (e) { /* ignore */ }
      sshAudit(agentId, {
        ts: new Date().toISOString(), alias: alias, command: command.slice(0, 1000),
        ok: ok, code: code === undefined ? null : code, ms: Date.now() - start
      });
      resolve(text);
    };
    c.on('ready', function () {
      c.exec(command, { pty: false }, function (err, stream) {
        if (err) { finish(false, 'SSH 执行失败：' + String(err.message || err)); return; }
        stream.on('data', function (d) {
          if (stdout.length < maxOutput) { stdout += d.toString('utf8'); }
        });
        stream.stderr.on('data', function (d) {
          if (stderr.length < maxOutput) { stderr += d.toString('utf8'); }
        });
        stream.on('close', function (code) {
          let out = '[' + alias + '] ' + command + '\nexit: ' + String(code) + ' (' + (Date.now() - start) + 'ms)\n';
          out += (stdout.length > 0 ? stdout : '(无输出)');
          if (stderr.length > 0) { out += '\n[stderr]\n' + stderr; }
          if (stdout.length >= maxOutput || stderr.length >= maxOutput) { out += '\n（输出已截断）'; }
          finish(true, out, code);
        });
        stream.on('error', function (e) { finish(false, 'SSH 流错误：' + String(e.message || e)); });
      });
    });
    c.on('error', function (e) { finish(false, 'SSH 连接失败：' + String(e.message || e)); });
    timer = setTimeout(function () {
      finish(false, 'SSH 超时（' + timeoutMs + 'ms）：' + alias);
    }, timeoutMs + 2000);
    try {
      c.connect({
        host: String(h.host || ''), port: port, username: String(h.user || ''),
        privateKey: key,
        readyTimeout: 12000,
        algorithms: {
          cipher: ['aes128-gcm@openssh.com', 'aes256-gcm@openssh.com', 'aes128-ctr', 'aes256-ctr']
        },
        hostVerifier: function (hostKey, verify) {
          let ok = false;
          try { ok = sshKeyFingerprint(hostKey) === expected; } catch (e) { ok = false; }
          if (typeof verify === 'function') { verify(ok); }
          return ok;
        }
      });
    } catch (e) {
      finish(false, 'SSH 参数错误：' + String(e.message || e));
    }
  });
}

function deviceBase() {
  return String(process.env.AGENT_DEVICE_BASE || '');
}
async function deviceGet(endpoint, timeoutMs) {
  const base = deviceBase();
  if (!base) { return { status: 0, body: '', error: '设备桥未启动（AGENT_DEVICE_BASE 为空）。' }; }
  try {
    const r = await httpJson({ url: base + endpoint, method: 'GET', timeoutMs: timeoutMs || 30000 });
    return { status: r.status, body: r.body, error: '' };
  } catch (e) {
    return { status: 0, body: '', error: String(e && e.message ? e.message : e) };
  }
}
function parseBridge(r) {
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  return j;
}
function bridgeFail(r, label) {
  const j = parseBridge(r);
  if (j && j.ok === false) {
    return String(j.error || (label + '失败'));
  }
  if (r.error) { return label + '失败：' + r.error; }
  return label + '失败：HTTP ' + r.status + ' ' + String(r.body || '').slice(0, 200);
}

// ── 下载目录：系统 Download 不在工作区，经设备桥授权后映射成 download/ ──
let DOWNLOAD_BASE = '';
async function downloadBase() {
  if (DOWNLOAD_BASE) { return DOWNLOAD_BASE; }
  const r = await deviceGet('/download/dir', 8000);
  const j = parseBridge(r);
  if (j && j.ok === true && j.path) {
    DOWNLOAD_BASE = String(j.path);
    return DOWNLOAD_BASE;
  }
  throw new Error('手机不支持直接访问系统下载目录，请用 document_pick 选择文件');
}
async function resolveUserPath(p, agentId) {
  const s = String(p == null ? '.' : p).replace(/\\/g, '/');
  if (s === 'download' || s.indexOf('download/') === 0) {
    const base = await downloadBase();
    const rel = s === 'download' ? '.' : s.slice('download/'.length);
    const abs = path.resolve(base, rel || '.');
    if (abs !== base && abs.indexOf(base + path.sep) !== 0) {
      throw new Error('路径越界：' + p);
    }
    return abs;
  }
  return insideUserFile(s, agentRoot(agentId));
}

const PHONE_FOREGROUND_ACTIONS = ['open_app', 'openapp', 'open_url', 'openurl', 'dial', 'call',
  'sms', 'alarm', 'set_alarm', 'navigate', 'search'];

function sysBridgeConfig() {
  let base = String(process.env.AGENT_SYSBRIDGE_BASE || '');
  let token = String(process.env.AGENT_SYSBRIDGE_TOKEN || '');
  if (base.length === 0 || token.length < 32) {
    try {
      const p = path.join(String(process.env.WORKDIR || '.'), '..', 'sysbridge-config.json');
      if (fs.existsSync(p)) {
        const j = JSON.parse(fs.readFileSync(p, 'utf8'));
        if (j && j.enabled === true && Number(j.port) > 0 && String(j.token || '').length >= 32) {
          base = 'http://127.0.0.1:' + String(j.port);
          token = String(j.token);
        }
      }
    } catch (e) {
      // 配置还没写：保持未开启
    }
  }
  return { base: base, token: token };
}

async function sysBridgeCall(method, path, body, timeoutMs) {
  const cfg = sysBridgeConfig();
  if (cfg.base.length === 0) {
    return { status: 0, body: '', error: '系统权限未开启：请在 设置 → System 打开总开关' };
  }
  const headers = { 'Content-Type': 'application/json' };
  if (cfg.token.length > 0) { headers['X-SysBridge-Token'] = cfg.token; }
  const doCall = async function () {
    try {
      return await httpJson({
        url: cfg.base + path,
        method: method,
        headers: headers,
        body: body == null ? undefined : JSON.stringify(body),
        timeoutMs: timeoutMs || 10000
      });
    } catch (e) {
      return { status: 0, body: '', error: String(e && e.message ? e.message : e) };
    }
  };
  let r = await doCall();
  if (r && r.status === 0) {
    // 模块可能被冻结/回收：让主 App 的 DeviceBridge 拉起一次，再重试。
    const dbase = deviceBase();
    if (dbase) {
      try {
        await httpJson({ url: dbase + '/sysbridge/wake', method: 'POST',
          headers: { 'Content-Type': 'application/json' }, body: '{}', timeoutMs: 5000 });
        await new Promise(function (resolve) { setTimeout(resolve, 400); });
        r = await doCall();
      } catch (e) {
        // 保留原始错误
      }
    }
  }
  return r;
}

function sysBridgeReply(r) {
  if (!r || r.status === 0) {
    return '系统权限桥未运行：' + String((r && r.error) || '连接失败');
  }
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (r.status !== 200) {
    const err = j && j.error ? String(j.error) : String(r.body || '');
    if (err.indexOf('cap_disabled') >= 0) { return '该能力未开启：' + err; }
    if (r.status === 401) { return '系统权限桥 token 不对，请在 设置 → System 重启'; }
    return '系统权限桥失败（HTTP ' + r.status + '）：' + err.slice(0, 600);
  }
  if (!j) { return String(r.body || '').slice(0, 12000); }
  if (j.raw !== undefined) { return String(j.raw).slice(0, 30000); }
  if (j.nodes !== undefined) { return JSON.stringify(j.nodes).slice(0, 30000); }
  if (j.data !== undefined) { return String(j.data).slice(0, 20000); }
  if (j.stat !== undefined) { return String(j.stat); }
  if (j.output !== undefined) { return String(j.output).slice(0, 4000); }
  return JSON.stringify(j).slice(0, 20000);
}

async function sysStatusTool() {
  const r = await sysBridgeCall('GET', '/v1/status', null, 4000);
  if (!r || r.status !== 200) { return sysBridgeReply(r); }
  let j = null;
  try { j = JSON.parse(r.body); } catch (e) { j = null; }
  if (!j) { return sysBridgeReply(r); }
  const caps = [];
  const m = j.caps || {};
  Object.keys(m).forEach(function (k) { if (m[k] === true) { caps.push(k); } });
  return '系统权限桥：' + (j.ok === true ? '运行中' : '未运行')
    + '；hdcd=' + String(j.hdcd === true)
    + '；端口=' + String(j.port || 0)
    + (j.msg ? '；' + String(j.msg) : '')
    + '\n已开启能力：' + (caps.length > 0 ? caps.join(', ') : '无');
}

async function sysFilesTool(args) {
  const action = String(args.action || 'list').toLowerCase();
  let path = '/v1/files/list';
  if (action === 'stat') { path = '/v1/files/stat'; }
  if (action === 'read') { path = '/v1/files/read'; }
  const body = { path: args.path };
  if (args.encoding) { body.encoding = args.encoding; }
  if (args.maxBytes) { body.maxBytes = args.maxBytes; }
  return sysBridgeReply(await sysBridgeCall('POST', path, body, 60000));
}

async function sysPhotosTool(args) {
  const action = String(args.action || 'recent').toLowerCase();
  let path = '/v1/photos/recent';
  const body = {};
  if (action === 'list') { path = '/v1/photos/list'; body.bucket = args.bucket; }
  else if (action === 'read') { path = '/v1/photos/read'; body.path = args.path; body.maxBytes = args.maxBytes; }
  else { body.limit = args.limit; }
  return sysBridgeReply(await sysBridgeCall('POST', path, body, 180000));
}

async function sysScreenTool(args) {
  const action = String(args.action || 'dump').toLowerCase();
  if (action === 'dump') {
    return sysBridgeReply(await sysBridgeCall('POST', '/v1/screen/dump', {}, 30000));
  }
  const body = {};
  Object.keys(args).forEach(function (k) { if (args[k] !== undefined) { body[k] = args[k]; } });
  return sysBridgeReply(await sysBridgeCall('POST', '/v1/screen/action', body, 30000));
}

async function sysAppsTool(args) {
  const action = String(args.action || 'list').toLowerCase();
  let path = '/v1/apps/list';
  if (action === 'detail') { path = '/v1/apps/detail'; }
  else if (action === 'start') { path = '/v1/apps/start'; }
  else if (action === 'stop') { path = '/v1/apps/stop'; }
  const body = { bundle: args.bundle, ability: args.ability };
  return sysBridgeReply(await sysBridgeCall('POST', path, body, 40000));
}

async function sysProcessTool(args) {
  const action = String(args.action || 'list').toLowerCase();
  const path = action === 'detail' ? '/v1/process/detail' : '/v1/process/list';
  return sysBridgeReply(await sysBridgeCall('POST', path, { pid: args.pid }, 40000));
}

async function sysLogsTool(args) {
  const action = String(args.action || 'hilog').toLowerCase();
  let path = '/v1/logs/hilog';
  if (action === 'events') { path = '/v1/logs/events'; }
  else if (action === 'crash') { path = '/v1/logs/crash'; }
  return sysBridgeReply(await sysBridgeCall('POST', path, {
    n: args.n, type: args.type, id: args.id
  }, 40000));
}

async function phoneActionTool(args) {
  const action = String(args.action || '').toLowerCase();
  if (PHONE_FOREGROUND_ACTIONS.indexOf(action) >= 0 && args.foreground !== true) {
    return '「' + action + '」会把目标 App 切到前台。先向主人确认；确认后带 foreground=true 再调用。\n' +
      '如果只是查信息/搜商品，直接用 web_search 或 web_fetch，不要切前台。';
  }
  const base = deviceBase();
  if (!base) { return '设备桥未启动（AGENT_DEVICE_BASE 为空）。'; }
  const cmd = {};
  Object.keys(args).forEach(function (k) { if (args[k] !== undefined) { cmd[k] = args[k]; } });
  let r = null;
  try {
    r = await httpJson({ url: base + '/phone/action', method: 'POST',
      headers: { 'Content-Type': 'application/json' }, body: cmd, timeoutMs: 25000 });
  } catch (e) {
    return '手机动作失败：' + String(e && e.message ? e.message : e);
  }
  let j = parseBridge(r);
  if (!j) { return '手机动作返回异常：' + String(r.body || '').slice(0, 300); }
  if (!j.ok) { return String(j.error || j.message || '手机动作失败'); }
  return String(j.message || ('已执行：' + action));
}

async function phoneScreenTool(args) {
  const refresh = args.refresh === true;
  const r = await deviceGet('/a11y/current?refresh=' + (refresh ? '1' : '0'), 12000);
  const j = parseBridge(r);
  if (!j || j.ok !== true) { return bridgeFail(r, '读屏'); }
  const nodes = Array.isArray(j.nodes) ? j.nodes : [];
  const d = new Date(Number(j.time) || Date.now());
  const pad = function (n) { return ('0' + n).slice(-2); };
  const when = pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds());
  if (nodes.length === 0) {
    return '当前屏幕没有可读文字节点（bundle=' + String(j.bundle || '') + '，' + when +
      '）。可能目标 App 禁止读屏，或系统未开启 JARVIS 屏幕助手。';
  }
  let out = '当前屏幕：' + String(j.bundle || '未知') + '（' + nodes.length + ' 个文字节点，' + when + '）\n';
  const max = Math.min(nodes.length, 120);
  for (let i = 0; i < max; i++) {
    const n = nodes[i] || {};
    const mark = n.clickable === true ? '[可点]' : '[只读]';
    out += (i + 1) + '. ' + mark + (n.type ? ' ' + String(n.type) : '') + '：' + String(n.text || '') + '\n';
  }
  if (nodes.length > max) { out += '…还有 ' + (nodes.length - max) + ' 个节点未列出\n'; }
  return out.trim();
}

async function phoneClickTool(args) {
  const text = String(args.text || '').trim();
  if (!text) { return 'phone_click 需要 text。'; }
  const r = await deviceGet('/a11y/click?text=' + encodeURIComponent(text), 12000);
  const j = parseBridge(r);
  if (!j || j.ok !== true) { return bridgeFail(r, '点击'); }
  return String(j.message || ('已点按：' + text));
}

function isTextDocument(name) {
  const lower = String(name || '').toLowerCase();
  const exts = ['.txt', '.md', '.markdown', '.json', '.csv', '.tsv', '.log', '.xml',
    '.html', '.htm', '.yaml', '.yml', '.js', '.ts', '.py', '.sh', '.ini', '.conf', '.toml'];
  for (let i = 0; i < exts.length; i++) {
    if (lower.endsWith(exts[i])) { return true; }
  }
  return false;
}

async function documentPickTool(agentId, args) {
  const max = Math.max(1, Math.min(10, Number(args.max) || 1));
  const r = await deviceGet('/document/pick?max=' + max, 180000);
  const j = parseBridge(r);
  if (!j || j.ok !== true) { return bridgeFail(r, '选择文档'); }
  const files = Array.isArray(j.files) ? j.files : [];
  if (files.length === 0) { return '没有选中文档。'; }
  const docRoot = path.resolve(WORKDIR, 'documents');
  const agentDir = agentRoot(agentId);
  const inbox = path.join(agentDir, 'files', 'inbox');
  ensureDir(inbox);
  const wantRead = args.read !== false;
  let out = '已选择 ' + files.length + ' 个文档（已复制到 files/inbox）：\n';
  for (let i = 0; i < files.length; i++) {
    const f = files[i] || {};
    const src = path.resolve(String(f.path || ''));
    if (src.indexOf(docRoot + path.sep) !== 0) {
      out += '\n--- ' + (i + 1) + '. ' + String(f.name || '') + ' ---\n（来源不在文档目录内，跳过）\n';
      continue;
    }
    const name = path.basename(String(f.name || src));
    const dst = path.join(inbox, String(Date.now()) + '-' + String(i) + '-' + name);
    try {
      fs.copyFileSync(src, dst);
    } catch (e) {
      out += '\n--- ' + (i + 1) + '. ' + name + ' ---\n（复制失败：' + String(e) + '）\n';
      continue;
    }
    let size = Number(f.size) || 0;
    try { size = fs.statSync(dst).size; } catch (e) { /* keep */ }
    const rel = path.relative(agentDir, dst).replace(/\\/g, '/');
    out += '\n--- ' + (i + 1) + '. ' + name + '（' + size + ' 字节）---\n';
    out += '路径：' + rel + '\n';
    if (!wantRead) { continue; }
    if (!isTextDocument(name)) {
      out += '（二进制/办公文档，可用 fan_tools.js put 传 M1，或 send_file 发出）\n';
      continue;
    }
    if (size > 2 * 1024 * 1024) {
      out += '（超过 2MB，未读取）\n';
      continue;
    }
    try {
      const text = fs.readFileSync(dst, 'utf8');
      out += '正文：\n' + text + '\n';
    } catch (e) {
      out += '（读取失败：' + String(e) + '）\n';
    }
  }
  return out.trim();
}

async function documentSaveTool(agentId, args) {
  const rel = String(args.path || '');
  if (!rel) { return '缺 path'; }
  let abs = '';
  try { abs = insideUserFile(rel, agentRoot(agentId)); } catch (e) { return String(e.message || e); }
  try {
    if (!fs.statSync(abs).isFile()) { return '不是文件：' + rel; }
  } catch (e) {
    return '文件不存在：' + rel;
  }
  const base = deviceBase();
  if (!base) { return '设备桥未启动（AGENT_DEVICE_BASE 为空）。'; }
  const body = { path: abs, name: String(args.name || path.basename(abs)) };
  let r = null;
  try {
    r = await httpJson({ url: base + '/document/save', method: 'POST',
      headers: { 'Content-Type': 'application/json' }, body: body, timeoutMs: 180000 });
  } catch (e) {
    return '保存文档失败：' + String(e && e.message ? e.message : e);
  }
  const j = parseBridge(r);
  if (!j || j.ok !== true) { return bridgeFail(r, '保存文档'); }
  return '已保存到：' + String(j.uri || '');
}

async function screenCaptureTool(agentId, args) {
  const r = await deviceGet('/screen/capture', 30000);
  const j = parseBridge(r);
  if (!j || j.ok !== true) { return bridgeFail(r, '截屏'); }
  let out = '已截屏：' + String(j.path || '') +
    (j.width ? '（' + j.width + '×' + j.height + '）' : '');
  if (String(args.question || '').trim().length > 0) {
    const desc = await visionChat(loadConfig(), agentId, args.question, String(j.path || ''));
    out += '\n\n' + desc;
  }
  return out;
}

function shareInboxTool(args) {
  const dir = path.join(WORKDIR, 'share-inbox');
  const limit = Math.max(1, Math.min(50, Number(args.limit) || 10));
  if (!fs.existsSync(dir)) { return '分享收件箱是空的。'; }
  let names = [];
  try { names = fs.readdirSync(dir).filter(function (n) { return n.endsWith('.json'); }); }
  catch (e) { return '读取分享收件箱失败：' + String(e); }
  const items = [];
  for (let i = 0; i < names.length; i++) {
    const p = path.join(dir, names[i]);
    try {
      const st = fs.statSync(p);
      let j = null;
      try { j = JSON.parse(readText(p, '{}')); } catch (e) { j = null; }
      if (j && j.at) { items.push({ p: p, st: st, j: j }); }
    } catch (e) { /* skip */ }
  }
  items.sort(function (a, b) { return Number(b.j.at) - Number(a.j.at); });
  if (items.length === 0) { return '分享收件箱是空的。'; }
  let out = '最近分享给 Jarvis 的内容：\n';
  const n = Math.min(limit, items.length);
  for (let i = 0; i < n; i++) {
    const it = items[i];
    const d = new Date(Number(it.j.at) || Date.now());
    const pad = function (x) { return ('0' + x).slice(-2); };
    const when = d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' +
      pad(d.getHours()) + ':' + pad(d.getMinutes());
    out += '\n' + (i + 1) + '. [' + when + '] 来自 ' + String(it.j.app || '其他 App') + '\n';
    if (it.j.text) { out += '文本：' + String(it.j.text).slice(0, 4000) + '\n'; }
    if (it.j.uri) { out += '链接：' + String(it.j.uri) + '\n'; }
    const files = Array.isArray(it.j.files) ? it.j.files : [];
    for (let k = 0; k < files.length; k++) {
      out += '文件：' + String(files[k].name || '') + ' → ' + String(files[k].path || '') + '\n';
    }
  }
  return out.trim();
}

async function feishuLoginStart() {
  const cfg = feishuConfig(loadConfig().currentAgent);
  if (!cfg) { throw new Error('还没配置 .feishu.json 的 app_id/app_secret'); }
  if (feishuLogin.timer) { clearInterval(feishuLogin.timer); feishuLogin.timer = null; }
  const body = new URLSearchParams({
    client_id: cfg.app_id,
    client_secret: cfg.app_secret,
    scope: FEISHU_SCOPES
  }).toString();
  const r = await httpJson({ url: FEISHU_DEVICE_URL, method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: body });
  let d = null;
  try { d = JSON.parse(r.body); } catch (e) { d = null; }
  if (!d || !d.device_code) {
    throw new Error('发起授权失败：' + String(r.body).slice(0, 300));
  }
  feishuLogin = {
    state: 'pending', device_code: d.device_code, user_code: d.user_code || '',
    verification_uri: d.verification_uri_complete || d.verification_uri || '',
    interval: Number(d.interval) || 5,
    expires_at: Date.now() + (Number(d.expires_in) || 300) * 1000,
    error: '', timer: null
  };
  log('飞书授权已发起：' + feishuLogin.verification_uri);
  feishuLogin.timer = setInterval(function () { feishuPoll(cfg); }, feishuLogin.interval * 1000);
  return feishuLogin;
}

async function feishuPoll(cfg) {
  if (feishuLogin.state !== 'pending') { return; }
  if (Date.now() > feishuLogin.expires_at) {
    feishuLogin.state = 'expired';
    if (feishuLogin.timer) { clearInterval(feishuLogin.timer); feishuLogin.timer = null; }
    return;
  }
  const body = new URLSearchParams({
    grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
    client_id: cfg.app_id,
    client_secret: cfg.app_secret,
    device_code: feishuLogin.device_code
  }).toString();
  try {
    const r = await httpJson({ url: FEISHU_TOKEN_URL, method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: body });
    let d = null;
    try { d = JSON.parse(r.body); } catch (e) { d = null; }
    if (d && d.access_token) {
      cfg.user_token = d.access_token;
      cfg.refresh_token = d.refresh_token || '';
      cfg.user_expires_at = Date.now() + (Number(d.expires_in) || 7200) * 1000;
      cfg.identity = 'user';
      feishuSave(cfg);
      feishuLogin.state = 'done';
      if (feishuLogin.timer) { clearInterval(feishuLogin.timer); feishuLogin.timer = null; }
      log('飞书授权完成');
      return;
    }
    const err = d && (d.error || d.msg || d.code);
    if (err && String(err).indexOf('authorization_pending') < 0 && String(err).indexOf('slow_down') < 0) {
      feishuLogin.state = 'error';
      feishuLogin.error = String(d.error_description || d.msg || err);
      if (feishuLogin.timer) { clearInterval(feishuLogin.timer); feishuLogin.timer = null; }
    }
  } catch (e) {
    log('飞书授权轮询失败：' + String(e));
  }
}

async function execTool(c, agentId, name, argsJson, session) {
  let def = TOOL_MAP[name];
  if (!def && SKILL_TOOL_DEFS[name]) { def = SKILL_TOOL_DEFS[name].byAgent[agentId]; }
  if (!def) { return '未知工具：' + name; }
  if (!toolAllowed(c, agentId, name)) { return '工具不可用：' + name; }
  let args = {};
  try { args = argsJson ? JSON.parse(argsJson) : {}; } catch (e) {
    recordToolAudit(name, def, 0, false, 'bad json');
    return '参数不是合法 JSON：' + String(argsJson);
  }
  const invalid = validateArgs(def, args);
  if (invalid) { recordToolAudit(name, def, 0, false, invalid); return invalid; }
  const t0 = Date.now();
  try {
    let raw;
    if (def.skill) {
      raw = await withTimeout(executeSkillTool(def, args, session), def.timeoutMs || 30000, name);
    } else {
      raw = await withTimeout(executeToolBody(agentId, name, args, session), def.timeoutMs || 30000, name);
      if ((name === 'use_skill' || name === 'skill') && raw && String(raw).indexOf('没有找到技能') !== 0) {
        const activated = activateSkillTools(agentId, args.name);
        if (activated.length > 0) {
          raw = String(raw) + '\n\n已激活工具：' + activated.join('、');
        }
      }
    }
    const out = session ? spillToolResult(session, name, raw) : String(raw == null ? '' : raw);
    recordToolAudit(name, def, Date.now() - t0, true, out);
    return out;
  } catch (e) {
    const msg = '工具执行失败：' + String(e && e.message ? e.message : e);
    recordToolAudit(name, def, Date.now() - t0, false, msg);
    return msg;
  }
}

async function executeToolBody(agentId, name, args, session) {
  try {
    if (name === 'list_files') {
      const names = fs.readdirSync(await resolveUserPath(args.dir || '.', agentId));
      if (names.length > 200) {
        return names.slice(0, 200).join('\n') + '\n…（共 ' + names.length + ' 项，已显示前 200 项）';
      }
      return names.length ? names.join('\n') : '（空目录）';
    }
    if (name === 'read_file') {
      const p = await resolveUserPath(args.path, agentId);
      const full = readText(p, '');
      const hasRange = (args.offset !== undefined && args.offset !== null) ||
        (args.limit !== undefined && args.limit !== null);
      if (hasRange) {
        const lines = full.split('\n');
        const start = Math.max(0, Number(args.offset) || 0);
        const limit = Math.max(1, Math.min(2000, Number(args.limit) || 200));
        const end = Math.min(lines.length, start + limit);
        let body = lines.slice(start, end).join('\n');
        if (body.length > TOOL_RESULT_INLINE_MAX) {
          body = body.slice(0, TOOL_RESULT_INLINE_MAX) +
            '\n…[本段超过 ' + TOOL_RESULT_INLINE_MAX + ' 字符，已截断；缩小 limit 或再分段]';
        }
        return '[行 ' + (start + 1) + '-' + end + ' / 共 ' + lines.length + ' 行]\n' + body;
      }
      if (full.length > TOOL_RESULT_INLINE_MAX) {
        return full.slice(0, TOOL_RESULT_INLINE_MAX) +
          '\n…[文件共 ' + full.length + ' 字符，已显示前 ' + TOOL_RESULT_INLINE_MAX +
          ' 字符；用 offset/limit 分段读取]';
      }
      return full;
    }
    if (name === 'write_file') {
      const p = await resolveUserPath(args.path, agentId);
      writeText(p, String(args.content == null ? '' : args.content));
      return '已写入 ' + args.path + '（' + String(args.content || '').length + ' 字）';
    }
    if (name === 'send_file') { return sendFileTool(agentId, args, session); }
    if (name === 'remember') { addMemory(agentId, args.text || ''); return '已写入长期记忆：' + args.text; }
    if (name === 'list_skills') {
      const all = listSkills(agentId);
      if (!all.length) { return '（没有技能）'; }
      return all.map(function (s) {
        let line = s.name + '：' + s.description;
        if (s.when) { line += '（适用：' + s.when + '）'; }
        if (s.triggers && s.triggers.length > 0) { line += '（触发：' + s.triggers.join('/') + '）'; }
        if (s.version) { line += ' v' + s.version; }
        return line;
      }).join('\n');
    }
    if (name === 'use_skill' || name === 'skill') {
      const t = readSkill(agentId, args.name || '');
      return t || ('没有找到技能：' + args.name);
    }
    if (name === 'get_time') {
      const now = new Date();
      const pad = function (n) { return ('0' + n).slice(-2); };
      const dstr = function (d) { return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()); };
      const sec = function (d) { return String(Math.floor(d.getTime() / 1000)); };
      const wd = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'][now.getDay()];
      const d0 = new Date(now.getFullYear(), now.getMonth(), now.getDate());
      const d1 = new Date(d0.getTime() + 86400000);
      const d2 = new Date(d0.getTime() + 2 * 86400000);
      return '现在：' + dstr(now) + ' ' + pad(now.getHours()) + ':' + pad(now.getMinutes()) + '（' + wd + '，UTC+8）\n' +
        '今天：' + dstr(d0) + '，0 点秒数 ' + sec(d0) + '\n' +
        '明天：' + dstr(d1) + '，0 点秒数 ' + sec(d1) + '\n' +
        '后天：' + dstr(d2) + '，0 点秒数 ' + sec(d2) + '\n' +
        '查某天日程用：start_time=当天 0 点秒数，end_time=次日 0 点秒数';
    }
    if (name === 'run_script') { return await runScript(agentId, args.name, args.args || []); }
    if (name === 'web_search') { return await webSearch(String(args.query || ''), args.count); }
    if (name === 'web_fetch') { return await webFetchTool(args); }
    if (name === 'feishu_api') {
      return await feishuFetch(agentId, args.method, args.path, args.body);
    }
    if (name === 'calendar') {
      return await calendarTool(agentId, args);
    }
    if (name === 'calendar_delete') {
      return await calendarDeleteTool(agentId, args);
    }
    if (name === 'todo') {
      return await todoTool(agentId, args);
    }
    if (name === 'vault_search') {
      return await vaultSearchTool(agentId, args);
    }
    if (name === 'vault_read') {
      return await vaultReadTool(agentId, args);
    }
    if (name === 'vault_list') {
      return await vaultListTool(agentId, args);
    }
    if (name === 'vault_capture') {
      return await vaultCaptureTool(agentId, args);
    }
    if (name === 'vault_write') {
      return await vaultWriteTool(agentId, args);
    }
    if (name === 'vault_move') {
      return await vaultMoveTool(agentId, args);
    }
    if (name === 'vault_sync') {
      return await vaultSyncTool(agentId, args);
    }
    if (name === 'tasks_query') { return await tasksQueryTool(agentId, args); }
    if (name === 'tasks_get') { return await tasksGetTool(agentId, args); }
    if (name === 'tasks_meta') { return await tasksMetaTool(agentId); }
    if (name === 'tasks_create') { return await tasksCreateTool(agentId, args); }
    if (name === 'tasks_update') { return await tasksUpdateTool(agentId, args); }
    if (name === 'tasks_progress') { return await tasksProgressTool(agentId, args); }
    if (name === 'tasks_status') { return await tasksStatusTool(agentId, args); }
    if (name === 'tasks_due') { return await tasksDueTool(agentId, args); }
    if (name === 'location') {
      return await locationTool(args);
    }
    if (name === 'camera_look') {
      return await cameraLookTool(agentId, args);
    }
    if (name === 'photo_look') {
      return await photoLookTool(agentId, args);
    }
    if (name === 'image_look') {
      return await imageLookTool(agentId, args);
    }
    if (name === 'document_read') {
      return await documentReadTool(agentId, args);
    }
    if (name === 'ssh_exec') {
      return await sshExecTool(agentId, args);
    }
    if (name === 'phone_action') { return await phoneActionTool(args); }
    if (name === 'phone_screen') { return await phoneScreenTool(args); }
    if (name === 'phone_click') { return await phoneClickTool(args); }
    if (name === 'sys_status') { return await sysStatusTool(); }
    if (name === 'sys_files') { return await sysFilesTool(args); }
    if (name === 'sys_photos') { return await sysPhotosTool(args); }
    if (name === 'sys_screen') { return await sysScreenTool(args); }
    if (name === 'sys_apps') { return await sysAppsTool(args); }
    if (name === 'sys_process') { return await sysProcessTool(args); }
    if (name === 'sys_logs') { return await sysLogsTool(args); }
    if (name === 'document_pick') { return await documentPickTool(agentId, args); }
    if (name === 'document_save') { return await documentSaveTool(agentId, args); }
    if (name === 'screen_capture') { return await screenCaptureTool(agentId, args); }
    if (name === 'share_inbox') { return shareInboxTool(args); }
    if (name === 'http_request') {
      const url = String(args.url || '');
      let u = null;
      try { u = new URL(url); } catch (e) { return 'URL 不合法'; }
      if (u.protocol !== 'https:') { return '只允许 https'; }
      const cfg = feishuConfig(agentId);
      const allow = (cfg && Array.isArray(cfg.allow) && cfg.allow.length > 0) ? cfg.allow : ['open.feishu.cn'];
      let ok = false;
      for (let i = 0; i < allow.length; i++) {
        const d = String(allow[i]);
        if (u.hostname === d || u.hostname.endsWith('.' + d)) { ok = true; }
      }
      if (!ok) { return '域名不在白名单：' + u.hostname + '\n在 .feishu.json 的 allow 数组里加'; }
      const r = await httpJson({ url: url, method: String(args.method || 'GET').toUpperCase(),
        headers: args.headers || {}, body: args.body });
      return ('HTTP ' + r.status + '\n' + r.body).slice(0, TOOL_RESULT_CAP);
    }
    return '未知工具：' + name;
  } catch (e) { return '工具执行失败：' + String(e); }
}

// ── 模型调用（provider / 思考强度）──────────────────────────────────────────
function isTransientNetError(e, em) {
  if (em.indexOf('timeout ') === 0) { return false; }
  if (em.indexOf('connect timeout ') === 0) { return true; }
  const code = e && e.code ? String(e.code) : '';
  if (['ECONNREFUSED', 'ECONNRESET', 'ETIMEDOUT', 'EHOSTUNREACH', 'ENETUNREACH', 'EPIPE',
    'EAI_AGAIN', 'ENOTFOUND', 'ECONNABORTED'].indexOf(code) >= 0) { return true; }
  const low = em.toLowerCase();
  return low.indexOf('socket hang up') >= 0 || low.indexOf('econnreset') >= 0 ||
    low.indexOf('econnrefused') >= 0 || low.indexOf('ehostunreach') >= 0 ||
    low.indexOf('enetunreach') >= 0 || low.indexOf('eai_again') >= 0 ||
    low.indexOf('network') >= 0;
}

async function postChat(c, agentId, messages, withTools, maxTokens, effortOverride, onStatus) {
  const p = providerOf(c, agentId);
  const a = agentCfg(c, agentId);
  let url = '';
  try { url = new URL('/v1/chat/completions', p.base).toString(); }
  catch (e) { return Promise.reject(new Error('provider base 不合法：' + p.base)); }
  const payload = { model: a.model, messages: messages, max_tokens: maxTokens || 4096 };
  if (withTools) {
    const schemas = toolSchemas(c, agentId);
    if (schemas.length > 0) { payload.tools = schemas; payload.tool_choice = 'auto'; }
  }
  const effort = (effortOverride !== undefined && effortOverride !== null) ? effortOverride : a.effort;
  if (effort && effort !== 'none') {
    payload.reasoning_effort = effort;
    payload.chat_template_kwargs = { enable_thinking: true };
  } else {
    payload.chat_template_kwargs = { enable_thinking: false };
  }
  const t0 = Date.now();
  const rec = { at: t0, agent: agentId, provider: p.id, base: p.base, model: a.model, url: url };
  facts.lastCall = rec;
  const maxRetries = 2;
  const retryDelayMs = 3000;
  let r = null;
  for (let attempt = 0; ; attempt++) {
    try {
      r = await httpJson({ url: url, method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + (p.key || '') },
        body: payload, timeoutMs: 120000 });
      // 网关瞬时不可用也当网络类错误重试；4xx 等确定性错误不重试
      if ((r.status === 502 || r.status === 503 || r.status === 504) && attempt < maxRetries) {
        throw new Error('HTTP ' + r.status + '（服务暂不可用）');
      }
      break;
    } catch (e) {
      const em = String(e && e.message ? e.message : e);
      const transient = isTransientNetError(e, em) || /^HTTP 50[234]（服务暂不可用）/.test(em);
      if (attempt >= maxRetries || !transient) {
        rec.error = em;
        if (em.indexOf('timeout ') === 0) {
          throw new Error('模型服务无响应（请求超时），请检查 Provider 地址、模型名与网络');
        }
        throw e;
      }
      log('模型请求失败，' + Math.round(retryDelayMs / 1000) + ' 秒后自动重试（' + (attempt + 1) + '/' + maxRetries + '）：' + em);
      if (onStatus) {
        onStatus('网络不稳定，' + Math.round(retryDelayMs / 1000) + ' 秒后自动重试（' + (attempt + 1) + '/' + maxRetries + '）');
      }
      await new Promise(function (resolve) { setTimeout(resolve, retryDelayMs); });
      if (onStatus) { onStatus('正在重试连接模型服务…'); }
    }
  }
  rec.status = r.status; rec.ms = Date.now() - t0;
  if (r.status !== 200) {
    rec.error = 'HTTP ' + r.status;
    throw new Error('HTTP ' + r.status + ': ' + String(r.body).slice(0, 300));
  }
  let d;
  try { d = JSON.parse(r.body); } catch (e) { throw new Error('bad json: ' + String(e)); }
  const msg = d.choices && d.choices[0] && d.choices[0].message;
  if (!msg) { throw new Error('unexpected shape: ' + String(r.body).slice(0, 300)); }
  const u = d.usage || {};
  const cached = (u.prompt_tokens_details && u.prompt_tokens_details.cached_tokens) ? u.prompt_tokens_details.cached_tokens : 0;
  return { message: msg, ms: Date.now() - t0, prompt: u.prompt_tokens || 0, cached: cached, completion: u.completion_tokens || 0 };
}

// ── agent 循环 ──────────────────────────────────────────────────────────────
async function runAgent(c, session, userText, steps, onTool, onStatus, opts) {
  const o = opts || {};
  if (!o.skipPush) {
    const um = { role: 'user', content: userText };
    // 幂等 id 随消息落盘，重试同一条消息时服务端能认出来
    if (o.clientMsgId) { um.clientMsgId = o.clientMsgId; }
    pushMsg(session, um);
    session.turns = (session.turns || 0) + 1;
  }
  if (session.title === '新会话') { session.title = userText.slice(0, 24); }
  session.lastPromptTokens = session.lastPromptTokens || 0;
  resetRepeat(session.id);
  const agentMax = Number(agentCfg(c, session.agent).maxSteps);
  const maxSteps = agentMax > 0 ? agentMax : (HOST.maxSteps || DEFAULT_MAX_STEPS);
  await maybeCompact(c, session, false);
  let overflowRetries = 0;
  for (let turn = 1; turn <= maxSteps; turn++) {
    await maybeCompact(c, session, false);
    let r = null;
    try {
      r = await postChat(c, session.agent, buildMessages(c, session), true, undefined, undefined, onStatus);
    } catch (e) {
      if (isContextOverflow(e) && overflowRetries < 1) {
        overflowRetries++;
        log('上下文溢出，压缩后重试：' + String(e).slice(0, 160));
        const did = await maybeCompact(c, session, true);
        if (!did && !hardTrimToFit(c, session)) { throw e; }
        r = await postChat(c, session.agent, buildMessages(c, session), true, undefined, undefined, onStatus);
      } else {
        throw e;
      }
    }
    session.lastPromptTokens = r.prompt || session.lastPromptTokens || 0;
    steps.push({ type: 'usage', prompt: r.prompt || 0, cached: r.cached || 0, completion: r.completion || 0, ms: r.ms });
    const msg = r.message;
    if (msg.reasoning_content) { steps.push({ type: 'thinking', text: String(msg.reasoning_content).slice(0, 800) }); }
    pushMsg(session, msg);
    const calls = msg.tool_calls || [];
    if (calls.length === 0) { steps.push({ type: 'answer', text: msg.content || '', ms: r.ms }); return msg.content || ''; }
    for (let i = 0; i < calls.length; i++) {
      const tc = calls[i];
      const name = tc.function && tc.function.name;
      const args = tc.function && tc.function.arguments;
      log('工具调用：' + name + ' ' + String(args).slice(0, 160));
      const rep = noteRepeat(session, name, args);
      const result = await execTool(c, session.agent, name, args, session);
      steps.push({ type: 'tool', name: name, args: args, result: String(result).slice(0, 500) });
      if (onTool) { onTool(name, String(result).slice(0, 300)); }
      pushMsg(session, { role: 'tool', tool_call_id: tc.id, content: String(result) });
      if (rep.count >= REPEAT_HARD_STOP) {
        const stop = '（检测到同一工具、同一参数连续调用 ' + rep.count + ' 次，已停止。' +
          '可能卡住了：可以换一种方法，或把问题拆小一点再试。）';
        steps.push({ type: 'answer', text: stop, ms: 0 });
        return stop;
      }
      if (REPEAT_REMIND_AT.indexOf(rep.count) >= 0) {
        facts.repeatReminders = (facts.repeatReminders || 0) + 1;
        const reminder = '【循环提醒】你已连续第 ' + rep.count + ' 次调用 `' + name + '`，参数完全相同。' +
          '请先检查上一次结果，换一种方法、缩小范围，或直接收尾；不要原样再调。';
        steps.push({ type: 'notice', text: reminder });
        pushMsg(session, { role: 'user', content: reminder });
      }
    }
  }
  const stop = '（本轮工具调用达到上限 ' + maxSteps + ' 步，已停止。可以让我把问题拆小一点再试。）';
  steps.push({ type: 'answer', text: stop, ms: 0 });
  return stop;
}

// ── 斜杠命令 ────────────────────────────────────────────────────────────────
function helpText() {
  return ['可用命令：', '/new 新建会话', '/resume [id] 列出或恢复历史会话', '/rename 新标题 重命名当前会话',
    '/compact 立即压缩上下文', '/agent [id] 查看或切换 Agent', '/provider [id] 查看或切换 Provider',
    '/model [名称] 查看或切换模型',
    '/effort [none|low|medium|high] 思考强度（= /think）', '/memory list|add 文本|clear 长期记忆',
    '/skills 技能列表', '/rules 查看 AGENTS.md', '/status 状态', '/clear 清空当前会话', '/help 帮助'].join('\n');
}
async function handleCommand(c, session, text) {
  const m = text.trim().match(/^\/([a-zA-Z]+)\s*([\s\S]*)$/);
  if (!m) { return null; }
  const cmd = m[1].toLowerCase();
  const arg = (m[2] || '').trim();
  const agentId = session.agent;
  if (cmd === 'help') { return helpText(); }
  if (cmd === 'new') { const s = createSession(agentId); return '已新建会话 ' + s.id; }
  if (cmd === 'clear') { session.messages = []; session.summary = ''; session.contextStart = 0; saveSession(session); return '当前会话已清空。'; }
  if (cmd === 'agent') {
    if (!arg) {
      const ids = Object.keys(c.agents);
      return '当前：' + agentId + '\n全部 Agent：\n' + ids.map(function (id) {
        return '- ' + id + '（' + c.agents[id].name + '）' + (id === agentId ? ' ←当前' : '');
      }).join('\n');
    }
    if (!c.agents[arg]) { return '没有这个 Agent：' + arg; }
    c.currentAgent = arg; saveConfig(c);
    return '已切换到 Agent：' + arg + '（' + c.agents[arg].name + '）';
  }
  if (cmd === 'provider') {
    const a = agentCfg(c, agentId);
    if (!arg) {
      return '当前 Provider：' + a.provider + '\n可用：\n' + c.providers.map(function (x) {
        return '- ' + x.id + '（' + x.name + '）';
      }).join('\n');
    }
    let found = null;
    for (let i = 0; i < c.providers.length; i++) { if (c.providers[i].id === arg) { found = c.providers[i]; } }
    if (!found) { return '没有这个 Provider：' + arg; }
    a.provider = arg;
    if (found.models.indexOf(a.model) < 0) { a.model = found.models[0]; }
    c.agents[agentId] = a; saveConfig(c);
    return 'Provider 已切换为：' + arg + '（模型：' + a.model + '）';
  }
  if (cmd === 'model') {
    const p = providerOf(c, agentId); const a = agentCfg(c, agentId);
    if (!arg) {
      return '当前模型：' + a.model + '（provider ' + p.id + '）\n可用：\n' + p.models.map(function (x) { return '- ' + x; }).join('\n');
    }
    if (p.models.indexOf(arg) < 0) { return '该 provider 下没有模型：' + arg; }
    a.model = arg; c.agents[agentId] = a; saveConfig(c);
    return '模型已切换为：' + arg;
  }
  if (cmd === 'rename') {
    if (!arg) { return '当前会话标题：' + session.title; }
    session.title = arg.slice(0, 40);
    saveSession(session);
    return '会话已重命名为：' + session.title;
  }
  if (cmd === 'compact') {
    const before = session.messages.length - (session.contextStart || 0);
    const beforeS = (session.summary || '').length;
    const est = estTokens(buildMessages(c, session));
    const did = await maybeCompact(c, session, true);
    saveSession(session);
    if (!did) { return '当前上下文不大（约 ' + est + ' tokens），无需压缩。'; }
    return '上下文已压缩：模型消息 ' + before + ' → ' +
      (session.messages.length - (session.contextStart || 0)) +
      '，摘要 ' + beforeS + ' → ' + (session.summary || '').length + ' 字（显示历史保留）';
  }
  if (cmd === 'think' || cmd === 'effort') {
    const a = agentCfg(c, agentId);
    if (!arg) { return '当前思考强度：' + (a.effort || 'none') + '\n可选：none / low / medium / high'; }
    if (['none', 'low', 'medium', 'high'].indexOf(arg) < 0) { return '无效强度：' + arg; }
    a.effort = arg; c.agents[agentId] = a; saveConfig(c);
    return '思考强度已设为：' + arg;
  }
  if (cmd === 'memory') {
    if (arg.startsWith('add ')) { addMemory(agentId, arg.slice(4)); return '已记住：' + arg.slice(4); }
    if (arg === 'clear') { clearMemory(agentId); return '长期记忆已清空。'; }
    const text = readMemoryText(agentId).trim();
    return text.length > 0 ? '长期记忆（MEMORY.md）：\n' + text : '长期记忆是空的。';
  }
  if (cmd === 'skills') {
    const all = listSkills(agentId);
    return all.length ? '技能：\n' + all.map(function (s) {
      let line = '- ' + s.name + '：' + s.description;
      if (s.when) { line += '（适用：' + s.when + '）'; }
      if (s.version) { line += ' v' + s.version; }
      return line;
    }).join('\n') : '没有技能。';
  }
  if (cmd === 'rules') {
    return '【Agent ' + agentId + ' AGENTS.md】\n' + (readAgentRules(agentId) || '（空）');
  }
  if (cmd === 'status') {
    const a = agentCfg(c, agentId); const p = providerOf(c, agentId);
    const pol = compactPolicy(c, agentId);
    return ['Agent：' + agentId + '（' + a.name + '）', '模型：' + a.model + ' @ ' + p.name,
      '思考强度：' + (a.effort || 'none'), '会话：' + session.id + '（' + (session.turns || 0) + ' 轮）',
      '上下文：' + (session.lastPromptTokens || 0) + ' / 压缩阈值 ' + pol.threshold + ' / 窗口 ' + pol.window,
      '最大步数：' + (Number(a.maxSteps) > 0 ? a.maxSteps : HOST.maxSteps),
      '工作目录：' + WORKDIR].join('\n');
  }
  return '未知命令：/' + cmd + '\n\n' + helpText();
}

// ── HTTP 服务 ───────────────────────────────────────────────────────────────
function sendJson(res, code, obj) {
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(obj, null, 2));
}
function configView(c) {
  const id = currentAgentId(c);
  const a = agentCfg(c, id);
  return {
    currentAgent: id,
    agentName: a.name,
    model: a.model,
    effort: a.effort || 'none',
    provider: a.provider,
    agentDir: agentRel(id),
    agents: Object.keys(c.agents).map(function (k) {
      return { id: k, name: c.agents[k].name, model: c.agents[k].model, effort: c.agents[k].effort || 'none',
        dir: c.agents[k].dir || ('agents/' + k) };
    }),
    providers: c.providers.map(function (p) {
      return { id: p.id, name: p.name, models: p.models, base: p.base,
        defaultModel: p.defaultModel, modelEffort: p.modelEffort,
        keySet: !!p.key, keyMask: p.key ? ('••••' + String(p.key).slice(-2)) : '' };
    }),
    memory: memoryLines(readMemoryText(id)),
    memoryText: readMemoryText(id),
    skills: listSkills(id)
  };
}

const working = new Set();
// 正在跑的会话 → 当前这一轮的 clientMsgId（同一条消息重复请求时不重复执行）
const inflightMsg = new Map();

function hubConv(s) {
  const name = (loadConfig().agents[s.agent] || {}).name || s.agent;
  return { id: s.id, title: s.title, agentName: name, agentId: s.agent,
    updatedAt: new Date(s.updatedAt || Date.now()).toISOString(),
    messageCount: (s.messages || []).length };
}
function hubMsgs(s) {
  const out = [];
  let n = 0;
  const base = (s.updatedAt || Date.now()) - (s.messages || []).length * 1000;
  const push = function (role, content, meta) {
    n += 1;
    const item = { id: 'm' + n, role: role, content: content, ts: base + n * 1000 };
    if (meta) { item.meta = meta; }
    out.push(item);
  };
  (s.messages || []).forEach(function (m) {
    // 工具调用也回放到聊天历史，避免刷新/重进页面后命令行消失
    if (m.role === 'assistant' && m.tool_calls && m.tool_calls.length > 0) {
      m.tool_calls.forEach(function (tc) {
        const fn = (tc && tc.function) || {};
        push('assistant', '', {
          kind: 'tool',
          name: fn.name || '工具',
          detail: String(fn.arguments == null ? '' : fn.arguments).slice(0, 2000)
        });
      });
      if (m.content) { push('assistant', m.content); }
      return;
    }
    if (m.role !== 'user' && m.role !== 'assistant') { return; }
    if (!m.content) { return; }
    push(m.role, m.content);
  });
  return out;
}

function hubFileDir(s, scope) {
  const root = agentRoot(s.agent);
  return path.join(root, scope === 'inbox' ? 'inbox' : 'outbox', String(s.id || 'default'));
}
function hubListDir(dir) {
  if (!fs.existsSync(dir)) { return []; }
  const out = [];
  fs.readdirSync(dir).forEach(function (name) {
    if (name.charAt(0) === '.') { return; }
    try {
      const st = fs.statSync(path.join(dir, name));
      if (st.isFile()) {
        out.push({ name: name, size: st.size, mtime: new Date(st.mtimeMs).toISOString() });
      }
    } catch (e) { /* ignore */ }
  });
  out.sort(function (a, b) { return a.mtime < b.mtime ? 1 : -1; });
  return out;
}
function safeHubFileName(name) {
  return String(name || '').replace(/[\\/]/g, '_').replace(/^\.+/, '_').slice(0, 180);
}

// 按幂等 id 找之前发过的用户消息；completed=true 表示这一轮已成功产出答案
function findClientMsg(s, cid) {
  if (!s || !cid) { return null; }
  let idx = -1;
  for (let i = s.messages.length - 1; i >= 0; i--) {
    const m = s.messages[i];
    if (m.role === 'user' && m.clientMsgId === cid) { idx = i; break; }
  }
  if (idx < 0) { return null; }
  let completed = false;
  let answer = '';
  for (let k = idx + 1; k < s.messages.length; k++) {
    const m = s.messages[k];
    if (m.role === 'assistant' && !(m.tool_calls && m.tool_calls.length)) {
      completed = true;
      answer = String(m.content || '');
    } else {
      completed = false;
    }
  }
  return { index: idx, completed: completed, answer: answer };
}

// 把会话消息截到 keepLen 条（rollout 只追加，用 truncate 事件表达截断）
function truncateSession(s, keepLen) {
  const n = Math.max(0, Math.min(keepLen, s.messages.length));
  if (n >= s.messages.length) { return; }
  s.messages = s.messages.slice(0, n);
  s.turns = s.messages.filter(function (m) { return m.role === 'user'; }).length;
  appendEvent(s.id, { t: 'truncate', len: n });
}

async function handleAgentApi(req, res, u, c, currentAgent) {
  const p = u.pathname;

  if (p === '/agent/agents') {
    const agents = Object.keys(c.agents).map(function (id) {
      return { id: id, name: c.agents[id].name, framework: 'local', online: true, remote: false,
        working: working.has(id) };
    });
    sendJson(res, 200, { agents: agents });
    return;
  }

  if (p === '/agent/conversations') {
    if (req.method === 'POST') {
      let body = {};
      try { body = JSON.parse(await readBody(req) || '{}'); } catch (e) { body = {}; }
      const agent = (body.agentId && c.agents[body.agentId]) ? body.agentId : currentAgent;
      const s = createSession(agent);
      if (body.title) { s.title = String(body.title).slice(0, 60); saveSession(s); }
      sendJson(res, 200, hubConv(s));
      return;
    }
    const all = [];
    sessionsOf(currentAgent).concat(Object.keys(c.agents).filter(function (x) { return x !== currentAgent; })
      .reduce(function (acc, id) { return acc.concat(sessionsOf(id)); }, [])).forEach(function (x) {
      const s = loadSession(x.id);
      if (s) { all.push(hubConv(s)); }
    });
    all.sort(function (a, b) { return a.updatedAt < b.updatedAt ? 1 : -1; });
    sendJson(res, 200, all);
    return;
  }

  if (p.indexOf('/agent/conversations/') === 0) {
    const rest = p.slice('/agent/conversations/'.length);
    const parts = rest.split('/');
    const id = parts[0];
    const sub = parts[1] || '';
    const s = loadSession(id);
    if (!s) { sendJson(res, 404, { ok: false, error: 'no such conversation' }); return; }

    if (sub === '') {
      if (req.method === 'GET') { sendJson(res, 200, hubConv(s)); return; }
      if (req.method === 'PATCH') {
        let body = {};
        try { body = JSON.parse(await readBody(req) || '{}'); } catch (e) { body = {}; }
        if (body.title) { s.title = String(body.title).slice(0, 60); saveSession(s); }
        sendJson(res, 200, { ok: true });
        return;
      }
      if (req.method === 'DELETE') {
        try { fs.unlinkSync(sessPath(id)); } catch (e) { /* ignore */ }
        writeIndex(readIndex().filter(function (x) { return x.id !== id; }));
        sendJson(res, 200, { ok: true });
        return;
      }
    }

    if (sub === 'messages') {
      if (req.method === 'GET') {
        sendJson(res, 200, { messages: hubMsgs(s) });
        return;
      }
      let body = {};
      try { body = JSON.parse(await readBody(req) || '{}'); } catch (e) { body = {}; }
      const text = String(body.text || '');
      if (!text) { sendJson(res, 400, { ok: false, error: 'missing text' }); return; }
      res.writeHead(200, { 'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache', 'Connection': 'keep-alive' });
      const frame = function (event, obj) {
        try { res.write('event: ' + event + '\ndata: ' + JSON.stringify(obj) + '\n\n'); } catch (e) { /* ignore */ }
      };
      const clientMsgId = String(body.clientMsgId || '').trim().slice(0, 120);
      const replayDone = function (answer) {
        if (answer) { frame('delta', { text: answer }); }
        frame('done', {});
        try { res.end(); } catch (e) { /* ignore */ }
      };
      let sess = s;
      let skipPush = false;
      let userText = text;
      const runToken = clientMsgId || ('__anon_' + Date.now() + '_' + Math.random().toString(36).slice(2));
      const resumeSame = function () {
        if (!clientMsgId) { return false; }
        const row = findClientMsg(sess, clientMsgId);
        if (!row) { return false; }
        // 之前已经成功跑完：直接回放答案，不触发第二次执行
        if (row.completed) {
          replayDone(row.answer);
          return true;
        }
        // 之前到达过但失败了：截回这条用户消息（保留原文），复用重跑，不再追加重复 prompt
        truncateSession(sess, row.index + 1);
        skipPush = true;
        userText = String(sess.messages[row.index].content || text);
        return false;
      };
      if (inflightMsg.has(sess.id)) {
        const sameRun = !!clientMsgId && inflightMsg.get(sess.id) === clientMsgId;
        // 同一会话一次只跑一轮：同一条消息等待原请求；不同消息（客户端可能以为上一条失败）也等上一轮收尾，
        // 否则两轮交错会把 assistant(tool_calls) 和 tool 结果拆开，下一轮请求被 Provider 判 400
        let waited = 0;
        while (inflightMsg.has(sess.id) && waited < 150000) {
          await new Promise(function (r) { setTimeout(r, 500); });
          waited += 500;
        }
        if (inflightMsg.has(sess.id)) {
          frame('error', { message: sameRun ? '这条消息仍在处理中，请稍候再试' : '上一条消息仍在处理中，请稍候再试' });
          try { res.end(); } catch (e) { /* ignore */ }
          return;
        }
        sess = loadSession(sess.id) || sess;
        if (resumeSame()) { return; }
      } else if (resumeSame()) {
        return;
      }
      // 等待期间可能有另一个请求抢先占位，再检查一次
      if (inflightMsg.has(sess.id)) {
        frame('error', { message: '上一条消息仍在处理中，请稍候再试' });
        try { res.end(); } catch (e) { /* ignore */ }
        return;
      }
      working.add(sess.agent);
      inflightMsg.set(sess.id, runToken);
      const steps = [];
      try {
        const answer = await runAgent(c, sess, userText, steps, function (name, detail) {
          frame('tool', { name: name, detail: detail });
        }, function (statusText) {
          frame('status', { text: statusText });
        }, { clientMsgId: clientMsgId, skipPush: skipPush });
        saveSession(sess);
        frame('delta', { text: answer });
        frame('done', {});
      } catch (e) {
        saveSession(sess);
        frame('error', { message: String(e && e.message ? e.message : e) });
      }
      if (inflightMsg.get(sess.id) === runToken) { inflightMsg.delete(sess.id); }
      working.delete(sess.agent);
      try { res.end(); } catch (e) { /* ignore */ }
      return;
    }

    if (sub === 'compact') {
      await maybeCompact(c, s, true);
      saveSession(s);
      sendJson(res, 200, { ok: true });
      return;
    }
    if (sub === 'stop' || sub === 'switch-runtime' || sub === 'terminal' || sub === 'terminal/kill') {
      if (sub === 'terminal' && req.method === 'GET') {
        sendJson(res, 200, { terminal: null, info: null });
      } else {
        sendJson(res, 200, { ok: true });
      }
      return;
    }
    if (sub === 'files') {
      const scope = parts[2] || '';
      const rawName = parts.slice(3).join('/');
      let fileName = '';
      try { fileName = decodeURIComponent(rawName || ''); } catch (e) { fileName = rawName || ''; }
      if (!scope) {
        if (req.method === 'GET') {
          const outbox = hubFileDir(s, 'outbox');
          const inbox = hubFileDir(s, 'inbox');
          sendJson(res, 200, { workspace: agentRoot(s.agent), inbox: hubListDir(inbox), outbox: hubListDir(outbox) });
          return;
        }
        if (req.method === 'POST') {
          let body = {};
          try { body = JSON.parse(await readBody(req) || '{}'); } catch (e) { body = {}; }
          const name = safeHubFileName(body.name);
          if (!name) { sendJson(res, 400, { ok: false, error: '缺 name' }); return; }
          if (String(body.scope || 'inbox') !== 'inbox') { sendJson(res, 400, { ok: false, error: '本地会话只支持上传到 inbox' }); return; }
          let buf = null;
          try { buf = Buffer.from(String(body.data || ''), 'base64'); } catch (e) { buf = null; }
          if (!buf) { sendJson(res, 400, { ok: false, error: 'data 不是 base64' }); return; }
          if (buf.length > 100 * 1024 * 1024) { sendJson(res, 413, { ok: false, error: '文件超过 100MB' }); return; }
          const dir = hubFileDir(s, 'inbox');
          ensureDir(dir);
          fs.writeFileSync(path.join(dir, name), buf);
          sendJson(res, 200, { ok: true, name: name, size: buf.length });
          return;
        }
        sendJson(res, 405, { ok: false, error: 'method not allowed' });
        return;
      }
      if (req.method !== 'GET' || (scope !== 'inbox' && scope !== 'outbox') || !fileName) {
        sendJson(res, 404, { ok: false, error: 'not found' });
        return;
      }
      const name = safeHubFileName(fileName);
      const abs = path.join(hubFileDir(s, scope), name);
      try {
        const st = fs.statSync(abs);
        if (!st.isFile()) { throw new Error('不是文件'); }
        if (st.size > 100 * 1024 * 1024) { sendJson(res, 413, { ok: false, error: '文件超过 100MB' }); return; }
        const data = fs.readFileSync(abs).toString('base64');
        sendJson(res, 200, { name: name, size: st.size, data: data });
      } catch (e) {
        sendJson(res, 404, { ok: false, error: '文件不存在：' + name });
      }
      return;
    }
    sendJson(res, 200, { ok: true });
    return;
  }

  if (p === '/agent/sessions' || p === '/agent/sessions/resume') {
    if (p === '/agent/sessions/resume') {
      if (req.method !== 'POST') { sendJson(res, 405, { ok: false, error: 'method not allowed' }); return; }
      let body = {};
      try { body = JSON.parse(await readBody(req) || '{}'); } catch (e) { body = {}; }
      const aid = (body.agentId && c.agents[body.agentId]) ? body.agentId : currentAgent;
      const s = loadSession(String(body.sessionId || ''));
      if (!s || (s.agent || 'default') !== aid) { sendJson(res, 404, { ok: false, error: 'no such session' }); return; }
      setCurrent(aid, s.id);
      sendJson(res, 200, hubConv(s));
      return;
    }
    // 原生会话列表：直接把本 Agent 的 rollout 会话映射成 Codex 风格的条目
    const aid = u.searchParams.get('agentId') || currentAgent;
    const lim = Math.max(1, Math.min(300, parseInt(u.searchParams.get('limit') || '300', 10) || 300));
    const out = [];
    const list = sessionsOf(aid).slice(0, lim);
    for (let i = 0; i < list.length; i++) {
      const s = loadSession(list[i].id);
      if (!s || (s.agent || 'default') !== aid) { continue; }
      let last = '';
      for (let j = s.messages.length - 1; j >= 0; j--) {
        const m = s.messages[j];
        if ((m.role === 'user' || m.role === 'assistant') && m.content) {
          last = String(m.content).replace(/\s+/g, ' ').slice(0, 120); break;
        }
      }
      out.push({ id: s.id, nativeSessionId: s.id, title: s.title || '会话',
        updatedAt: new Date(s.updatedAt || Date.now()).toISOString(),
        messageCount: (s.messages || []).length,
        source: 'local', framework: 'local', lastMessage: last });
    }
    sendJson(res, 200, out);
    return;
  }
  sendJson(res, 404, { ok: false, error: 'not found' });
}

function requestToken(req) {
  const h = req.headers['x-agent-token'];
  if (typeof h === 'string' && h.length > 0) { return h; }
  const a = req.headers['authorization'];
  if (typeof a === 'string' && a.indexOf('Bearer ') === 0) { return a.slice(7); }
  return '';
}
function authOk(req, u) {
  if (HUB_TOKEN.length === 0) { return true; }
  if (u.pathname === '/health') { return true; }
  return requestToken(req) === HUB_TOKEN;
}

async function handleRequest(req, res) {
  let u;
  try { u = new URL(req.url, 'http://127.0.0.1'); } catch (e) { sendJson(res, 400, { ok: false, error: 'bad url' }); return; }
  if (!authOk(req, u)) {
    sendJson(res, 401, { ok: false, error: 'unauthorized: X-Agent-Token 不匹配' });
    return;
  }
  const p = u.pathname;
  const c = loadConfig();
  const agentId = currentAgentId(c);

  if (p === '/agent/agents' || p.indexOf('/agent/conversations') === 0 || p.indexOf('/agent/sessions') === 0) {
    await handleAgentApi(req, res, u, c, agentId);
    return;
  }

  if (p === '/health') {
    const s = currentSession(agentId);
    sendJson(res, 200, { ok: true, node: process.version, pid: process.pid, agent: agentId,
      session: s.id, turns: s.turns, msgs: s.messages.length, bootTest: facts.bootTest });
    return;
  }
  if (p === '/facts') {
    const out = Object.assign({}, facts, { compact: compactPolicy(c, agentId) });
    sendJson(res, 200, out);
    return;
  }
  if (p === '/file/del' && req.method === 'POST') {
    try {
      const d = JSON.parse(await readBody(req));
      const rel = String(d.path || '');
      if (!rel) { throw new Error('缺 path'); }
      fs.unlinkSync(insideWorkdir(rel));
      sendJson(res, 200, { ok: true, path: rel });
    } catch (e) { sendJson(res, 400, { ok: false, error: String(e) }); }
    return;
  }

  if (p === '/files') {
    const rel = u.searchParams.get('dir') || '.';
    try {
      const dir = insideWorkdir(rel);
      const entries = fs.readdirSync(dir).map(function (name) {
        const fp = path.join(dir, name);
        let st = null;
        try { st = fs.statSync(fp); } catch (e) { st = null; }
        return { name: name, type: st && st.isDirectory() ? 'dir' : 'file', size: st ? st.size : 0 };
      });
      entries.sort(function (a, b) {
        if (a.type !== b.type) { return a.type === 'dir' ? -1 : 1; }
        return a.name < b.name ? -1 : 1;
      });
      sendJson(res, 200, { ok: true, root: WORKDIR, dir: rel, entries: entries });
    } catch (e) { sendJson(res, 400, { ok: false, error: String(e) }); }
    return;
  }
  if (p === '/file') {
    const rel = u.searchParams.get('path') || '';
    try {
      const fp = insideWorkdir(rel);
      const st = fs.statSync(fp);
      if (st.isDirectory()) { sendJson(res, 400, { ok: false, error: '是目录' }); return; }
      if (st.size > 200000) { sendJson(res, 400, { ok: false, error: '文件太大（>200KB）' }); return; }
      sendJson(res, 200, { ok: true, path: rel, content: readText(fp, '') });
    } catch (e) { sendJson(res, 400, { ok: false, error: String(e) }); }
    return;
  }
  if (p === '/file/put' && req.method === 'POST') {
    try {
      const raw = await readBody(req);
      const d = JSON.parse(raw);
      const rel = String(d.path || '');
      if (!rel) { throw new Error('缺 path'); }
      const content = String(d.content == null ? '' : d.content);
      writeText(insideWorkdir(rel), content);
      sendJson(res, 200, { ok: true, path: rel, len: content.length });
    } catch (e) {
      sendJson(res, 400, { ok: false, error: String(e) });
    }
    return;
  }
  if (p === '/config') { sendJson(res, 200, { ok: true, config: configView(c) }); return; }

  if (p === '/agent/switch') {
    const id = u.searchParams.get('id') || '';
    if (!c.agents[id]) { sendJson(res, 404, { ok: false, error: 'no such agent' }); return; }
    c.currentAgent = id; saveConfig(c);
    sendJson(res, 200, { ok: true, currentAgent: id });
    return;
  }
  if (p === '/agent/new') {
    const name = (u.searchParams.get('name') || '新 Agent').slice(0, 24);
    let id = 'a' + Date.now().toString(36);
    let dir = (u.searchParams.get('dir') || ('agents/' + id)).trim();
    dir = dir.replace(/^\.\//, '').replace(/\.\./g, '').replace(/^\/+/, '');
    if (dir.length === 0) { dir = 'agents/' + id; }
    const p0 = c.providers[0];
    const m0 = p0.defaultModel || p0.models[0];
    c.agents[id] = { name: name, provider: p0.id, model: m0, dir: dir,
      effort: (p0.modelEffort && p0.modelEffort[m0]) ? p0.modelEffort[m0] : 'high' };
    c.currentAgent = id; saveConfig(c); ensureAgentDir(id);
    sendJson(res, 200, { ok: true, id: id, name: name });
    return;
  }
  if (p === '/agent/rename') {
    const id = u.searchParams.get('id') || agentId;
    const name = (u.searchParams.get('name') || '').trim();
    if (!c.agents[id] || !name) { sendJson(res, 400, { ok: false, error: 'bad agent or name' }); return; }
    c.agents[id].name = name.slice(0, 24); saveConfig(c);
    sendJson(res, 200, { ok: true, id: id, name: c.agents[id].name });
    return;
  }
  if (p === '/agent/setdir') {
    const id = u.searchParams.get('id') || agentId;
    let dir = (u.searchParams.get('dir') || '').trim();
    dir = dir.replace(/^\.\//, '').replace(/\.\./g, '').replace(/^\/+/, '');
    if (!c.agents[id] || dir.length === 0) { sendJson(res, 400, { ok: false, error: 'bad agent or dir' }); return; }
    c.agents[id].dir = dir; saveConfig(c);
    ensureAgentDir(id);
    sendJson(res, 200, { ok: true, dir: dir });
    return;
  }
  if (p === '/agent/del') {
    const id = u.searchParams.get('id') || '';
    if (id === 'default') { sendJson(res, 400, { ok: false, error: '默认 Agent 不能删除' }); return; }
    delete c.agents[id];
    if (c.currentAgent === id) { c.currentAgent = Object.keys(c.agents)[0]; }
    saveConfig(c);
    sendJson(res, 200, { ok: true });
    return;
  }
  if (p === '/provider/test') {
    const id = u.searchParams.get('id') || agentCfg(c, agentId).provider;
    let prov = null;
    for (let i = 0; i < c.providers.length; i++) { if (c.providers[i].id === id) { prov = c.providers[i]; } }
    if (!prov) { sendJson(res, 404, { ok: false, error: 'no such provider' }); return; }
    const model = prov.defaultModel || (prov.models && prov.models[0]) || '';
    if (!model) { sendJson(res, 400, { ok: false, error: 'Provider 没有模型' }); return; }
    const t0 = Date.now();
    try {
      let url = '';
      try { url = new URL('/v1/chat/completions', prov.base).toString(); } catch (e) { url = ''; }
      const r = await httpJson({ url: url, method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + (prov.key || '') },
        body: { model: model, messages: [{ role: 'user', content: '只回复两个字：可以' }], max_tokens: 64 } });
      const ms = Date.now() - t0;
      let text = '';
      let err = '';
      try {
        const d = JSON.parse(r.body);
        if (d && d.choices && d.choices[0] && d.choices[0].message) {
          text = String(d.choices[0].message.content || '').slice(0, 60);
        } else if (d && d.error) {
          err = String(d.error.message || d.error).slice(0, 200);
        }
      } catch (e) { err = String(r.body).slice(0, 200); }
      sendJson(res, 200, { ok: r.status === 200 && !err, status: r.status, ms: ms,
        provider: id, model: model, text: text, error: err });
    } catch (e) {
      sendJson(res, 200, { ok: false, status: 0, ms: Date.now() - t0, provider: id, model: model,
        text: '', error: String(e && e.message ? e.message : e) });
    }
    return;
  }

  if (p === '/provider/add' || p === '/provider/update') {
    const id = (u.searchParams.get('id') || ('p' + Date.now().toString(36))).replace(/[^a-zA-Z0-9_-]/g, '');
    const name = (u.searchParams.get('name') || id).trim();
    const base = (u.searchParams.get('base') || '').trim();
    const key = u.searchParams.get('key') || '';
    const models = (u.searchParams.get('models') || '').split(',').map(function (x) { return x.trim(); })
      .filter(function (x) { return x.length > 0; });
    const defaultModel = u.searchParams.get('defaultModel') || models[0] || '';
    let modelEffort = {};
    try { modelEffort = JSON.parse(u.searchParams.get('effortMap') || '{}'); } catch (e) { modelEffort = {}; }
    models.forEach(function (m) { if (!modelEffort[m]) { modelEffort[m] = 'high'; } });
    if (!base || models.length === 0) { sendJson(res, 400, { ok: false, error: 'base 和 models 不能为空' }); return; }
    const idx = c.providers.findIndex(function (x) { return x.id === id; });
    let oldDefault = '';
    if (p === '/provider/add') {
      if (idx >= 0) { sendJson(res, 400, { ok: false, error: 'Provider 已存在：' + id }); return; }
      c.providers.push({ id: id, name: name, base: base, key: key, models: models,
        defaultModel: defaultModel, modelEffort: modelEffort });
    } else {
      if (idx < 0) { sendJson(res, 404, { ok: false, error: '没有这个 Provider：' + id }); return; }
      const old = c.providers[idx];
      oldDefault = old.defaultModel || '';
      c.providers[idx] = { id: id, name: name, base: base, key: key.length > 0 ? key : old.key, models: models,
        defaultModel: defaultModel, modelEffort: modelEffort };
    }
    // 把 Provider 的默认模型同步到正在用它的 Agent：
    // 模型被删掉、或默认模型被改过，都跟着走，避免设置页切了模型实际还在用旧的
    Object.keys(c.agents).forEach(function (k) {
      const ag = c.agents[k];
      if (ag.provider !== id) { return; }
      const followed = oldDefault.length > 0 && ag.model === oldDefault && defaultModel !== oldDefault;
      if (models.indexOf(ag.model) < 0 || followed) { ag.model = defaultModel; }
      if (modelEffort[ag.model]) { ag.effort = modelEffort[ag.model]; }
    });
    saveConfig(c);
    sendJson(res, 200, { ok: true, id: id });
    return;
  }
  if (p === '/provider/del') {
    const id = u.searchParams.get('id') || '';
    if (c.providers.length <= 1) { sendJson(res, 400, { ok: false, error: '至少保留一个 Provider' }); return; }
    c.providers = c.providers.filter(function (x) { return x.id !== id; });
    Object.keys(c.agents).forEach(function (k) {
      if (c.agents[k].provider === id) {
        c.agents[k].provider = c.providers[0].id;
        if (c.providers[0].models.indexOf(c.agents[k].model) < 0) { c.agents[k].model = c.providers[0].models[0]; }
      }
    });
    saveConfig(c);
    sendJson(res, 200, { ok: true });
    return;
  }
  if (p === '/provider') {
    const id = u.searchParams.get('id') || '';
    const a = agentCfg(c, agentId);
    if (!id) {
      sendJson(res, 200, { ok: true, provider: a.provider, providers: c.providers.map(function (x) {
        return { id: x.id, name: x.name }; }) });
      return;
    }
    let found = null;
    for (let i = 0; i < c.providers.length; i++) { if (c.providers[i].id === id) { found = c.providers[i]; } }
    if (!found) { sendJson(res, 404, { ok: false, error: 'no such provider' }); return; }
    a.provider = id;
    if (found.models.indexOf(a.model) < 0) { a.model = found.defaultModel || found.models[0]; }
    if (found.modelEffort && found.modelEffort[a.model]) { a.effort = found.modelEffort[a.model]; }
    c.agents[agentId] = a; saveConfig(c);
    sendJson(res, 200, { ok: true, provider: id, model: a.model, effort: a.effort });
    return;
  }
  if (p === '/model') {
    const name = u.searchParams.get('name') || '';
    const wantProv = u.searchParams.get('provider') || '';
    const a = agentCfg(c, agentId);
    const prov = providerOf(c, agentId);
    if (!name) {
      // 列出所有 Provider 下的模型，前端可以直接选，不用先切 Provider
      const options = [];
      c.providers.forEach(function (pp) {
        (pp.models || []).forEach(function (m) {
          options.push({ provider: pp.id, providerName: pp.name, model: m,
            current: pp.id === a.provider && m === a.model });
        });
      });
      sendJson(res, 200, { ok: true, provider: prov.id, model: a.model, models: prov.models, options: options });
      return;
    }
    let target = null;
    if (wantProv.length > 0) {
      for (let i = 0; i < c.providers.length; i++) {
        if (c.providers[i].id === wantProv) { target = c.providers[i]; }
      }
    }
    // 没指定 Provider 时，按模型名自动找；当前 Provider 优先
    if (!target && prov.models.indexOf(name) < 0) {
      for (let i = 0; i < c.providers.length; i++) {
        if (c.providers[i].models.indexOf(name) >= 0) { target = c.providers[i]; break; }
      }
    }
    if (!target) { target = prov; }
    if (target.models.indexOf(name) < 0) { sendJson(res, 400, { ok: false, error: 'unknown model' }); return; }
    a.provider = target.id;
    a.model = name;
    if (target.modelEffort && target.modelEffort[name]) { a.effort = target.modelEffort[name]; }
    c.agents[agentId] = a; saveConfig(c);
    sendJson(res, 200, { ok: true, provider: a.provider, model: name, effort: a.effort });
    return;
  }
  if (p === '/think') {
    const level = u.searchParams.get('level') || '';
    const a = agentCfg(c, agentId);
    if (!level) { sendJson(res, 200, { ok: true, effort: a.effort || 'none' }); return; }
    if (['none', 'low', 'medium', 'high'].indexOf(level) < 0) { sendJson(res, 400, { ok: false, error: 'bad level' }); return; }
    a.effort = level; c.agents[agentId] = a; saveConfig(c);
    sendJson(res, 200, { ok: true, effort: level });
    return;
  }
  if (p === '/memory') {
    const op = u.searchParams.get('op') || 'list';
    if (op === 'add') { addMemory(agentId, u.searchParams.get('text') || ''); }
    if (op === 'clear') { clearMemory(agentId); }
    sendJson(res, 200, { ok: true, memory: memoryLines(readMemoryText(agentId)), text: readMemoryText(agentId) });
    return;
  }
  if (p === '/vault/cache/status') { sendJson(res, 200, vaultCacheStatus()); return; }
  if (p === '/vault/cache/sync' && req.method === 'POST') {
    if (vaultCache.syncing) { sendJson(res, 202, vaultCacheStatus()); return; }
    let body = {};
    try { body = JSON.parse(await readBody(req) || '{}'); } catch (e) { body = {}; }
    syncVaultCache(body.mode === 'incremental' ? 'incremental' : 'full').catch(function (e) { log('vault 缓存同步异常：' + String(e)); });
    sendJson(res, 202, vaultCacheStatus());
    return;
  }
  if (p === '/vault/cache/cancel' && req.method === 'POST') {
    if (vaultCache.syncing) { vaultCache.cancel = true; }
    sendJson(res, 200, vaultCacheStatus());
    return;
  }
  if (p === '/vault/cache/clear' && req.method === 'POST') {
    sendJson(res, 200, clearVaultCache());
    return;
  }
  if (p === '/skills') { sendJson(res, 200, { ok: true, skills: listSkills(agentId) }); return; }
  if (p === '/tools') {
    sendJson(res, 200, { ok: true, tools: activeToolDefs(c, agentId).map(function (d) {
      return { name: d.name, description: d.description, risk: d.risk,
        timeoutMs: d.timeoutMs || 30000, parallelSafe: !!d.parallelSafe,
        feature: d.feature || '', skill: d.skill ? d.skill.skillId : '' };
    }) });
    return;
  }

  if (p === '/feishu/login/start' && req.method === 'POST') {
    try {
      const st = await feishuLoginStart();
      sendJson(res, 200, { ok: true, user_code: st.user_code, verification_uri: st.verification_uri,
        expires_in: Math.round((st.expires_at - Date.now()) / 1000) });
    } catch (e) { sendJson(res, 400, { ok: false, error: String(e && e.message ? e.message : e) }); }
    return;
  }
  if (p === '/feishu/login/status') {
    const cfg = feishuConfig(agentId);
    sendJson(res, 200, { ok: true, state: feishuLogin.state, user_code: feishuLogin.user_code,
      verification_uri: feishuLogin.verification_uri, error: feishuLogin.error,
      authorized: !!(cfg && (cfg.user_token || cfg.refresh_token)) });
    return;
  }

  if (p === '/session/list') {
    sendJson(res, 200, { ok: true, current: currentSession(agentId).id, sessions: sessionsOf(agentId) });
    return;
  }
  if (p === '/session/new') {
    const s = createSession(agentId);
    sendJson(res, 200, { ok: true, id: s.id, title: s.title });
    return;
  }
  if (p === '/session/switch') {
    const id = u.searchParams.get('id') || '';
    const s = loadSession(id);
    if (!s) { sendJson(res, 404, { ok: false, error: 'no such session' }); return; }
    setCurrent(agentId, id);
    sendJson(res, 200, { ok: true, id: id });
    return;
  }
  if (p === '/session/del') {
    const id = u.searchParams.get('id') || '';
    try { fs.unlinkSync(sessPath(id)); } catch (e) { /* ignore */ }
    writeIndex(readIndex().filter(function (x) { return x.id !== id; }));
    sendJson(res, 200, { ok: true });
    return;
  }
  if (p === '/session/get') {
    const id = u.searchParams.get('id') || '';
    const s = (id ? loadSession(id) : null) || currentSession(agentId);
    sendJson(res, 200, { ok: true, id: s.id, title: s.title, agent: s.agent, turns: s.turns || 0,
      summary: s.summary || '', contextStart: s.contextStart || 0, messages: s.messages });
    return;
  }

  if (p === '/ask') {
    const q = u.searchParams.get('q') || '';
    if (!q) { sendJson(res, 400, { ok: false, error: 'missing q' }); return; }
    const sid = u.searchParams.get('sid') || '';
    let s = sid ? loadSession(sid) : null;
    if (!s || s.agent !== agentId) { s = currentSession(agentId); }

    const resumeM = q.trim().match(/^\/resume(?:\s+(\S+))?$/);
    if (resumeM) {
      const arg = resumeM[1] || '';
      if (!arg) {
        const all = sessionsOf(agentId);
        const list = all.slice(0, 50);
        const text = '历史会话（共 ' + all.length + ' 个，当前：' + s.id + '）：\n' + list.map(function (x) {
          return '- ' + x.id + '  ' + x.title + '（' + (x.turns || 0) + ' 轮）';
        }).join('\n') + (all.length > list.length ? '\n…（只显示前 50 个）' : '') + '\n\n用 /resume <id> 恢复。';
        s.messages.push({ role: 'user', content: q });
        s.messages.push({ role: 'assistant', content: text });
        saveSession(s);
        sendJson(res, 200, { ok: true, answer: text, sid: s.id, title: s.title, command: true, steps: [] });
        return;
      }
      const target = loadSession(arg);
      if (!target || target.agent !== agentId) {
        sendJson(res, 200, { ok: true, answer: '没有找到该会话：' + arg, sid: s.id, title: s.title, command: true, steps: [] });
        return;
      }
      setCurrent(agentId, target.id);
      sendJson(res, 200, { ok: true, answer: '已恢复会话：' + target.title, sid: target.id, title: target.title,
        command: true, resumed: true, steps: [] });
      return;
    }

    const cmdOut = await handleCommand(c, s, q);
    if (cmdOut !== null) {
      s.messages.push({ role: 'user', content: q });
      s.messages.push({ role: 'assistant', content: cmdOut });
      saveSession(s);
      sendJson(res, 200, { ok: true, answer: cmdOut, sid: s.id, title: s.title, command: true, steps: [] });
      return;
    }

    log('ask[' + s.id + ']: ' + q.slice(0, 120));
    const steps = [];
    runAgent(c, s, q, steps).then(function (answer) {
      saveSession(s);
      log('ask 完成：' + answer.length + ' 字，' + steps.length + ' 步，会话 ' + s.id);
      sendJson(res, 200, { ok: true, answer: answer, sid: s.id, title: s.title, steps: steps });
    }).catch(function (e) {
      log('ask 失败：' + String(e));
      sendJson(res, 502, { ok: false, error: String(e), sid: s.id });
    });
    return;
  }

  sendJson(res, 404, { ok: false, error: 'not found' });
}

const server = http.createServer(function (req, res) {
  handleRequest(req, res).catch(function (e) {
    log('request error: ' + String(e));
    try { sendJson(res, 500, { ok: false, error: String(e) }); } catch (err) { /* ignore */ }
  });
});

server.on('error', function (e) { log('server error: ' + String(e)); });
server.listen(PORT, '127.0.0.1', function () {
  facts.port = PORT;
  const c = loadConfig();
  Object.keys(c.agents).forEach(function (id) {
    ensureAgentDir(id);
    try {
      const target = path.join(agentRoot(id), '.current');
      if (!fs.existsSync(target)) {
        const cands = [path.join(agentRoot(id), 'current'), path.join(AGENTS_DIR, id, 'current')];
        for (let i = 0; i < cands.length; i++) {
          if (fs.existsSync(cands[i])) { fs.renameSync(cands[i], target); break; }
        }
      }
    } catch (e) { log('迁移 .current 失败：' + String(e)); }
  });
  migrateGlobalRules();
  if (featureOn('feishu')) {
    const fcfg = path.join(WORKDIR, '.feishu.json');
    if (!fs.existsSync(fcfg)) {
      writeText(fcfg, JSON.stringify({ app_id: '', app_secret: '', allow: ['open.feishu.cn'] }, null, 2) + '\n');
    }
  }
  if (featureOn('webSearch')) {
    const scfg = path.join(WORKDIR, '.search.json');
    if (!fs.existsSync(scfg)) {
      writeText(scfg, JSON.stringify({ provider: 'bing', key: '' }, null, 2) + '\n');
    }
  }
  log('本地服务已启动：http://127.0.0.1:' + PORT);
  const pol0 = compactPolicy(c, c.currentAgent);
  log('agent=' + c.currentAgent + ' workdir=' + WORKDIR + ' compact=' + pol0.threshold + '/' + pol0.window +
    ' maxSteps=' + (HOST.maxSteps || DEFAULT_MAX_STEPS));
});

// ── 启动自检 ────────────────────────────────────────────────────────────────
log('boot node=' + process.version + ' platform=' + process.platform + ' arch=' + process.arch);
repairSessionIndex();
loadVaultCacheMeta();
(function bootTest() {
  const c = loadConfig();
  postChat(c, c.currentAgent, [{ role: 'user', content: '只回复两个字：可以' }], false, 200).then(function (r) {
    facts.bootTest = { ok: true, text: r.message.content || '', ms: r.ms };
    log('自检通过：' + JSON.stringify(r.message.content || '') + ' (' + r.ms + 'ms)');
  }).catch(function (e) {
    facts.bootTest = { ok: false, error: String(e) };
    log('自检失败：' + String(e));
  });
})();

process.on('uncaughtException', function (e) {
  log('uncaughtException: ' + (e && e.stack ? e.stack : String(e)));
});
process.on('unhandledRejection', function (e) { log('unhandledRejection: ' + String(e)); });
