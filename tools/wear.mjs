// 把手表 AGC Client ID / Watch App ID 从本机 wear.local.json 临时注入源码，
// 构建结束再还原，避免把个人应用标识提交到仓库。
// 用法：node tools/wear.mjs apply|restore
import fs from "node:fs";
import path from "node:path";

const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const local = path.join(root, "wear.local.json");
const backupDir = path.join(root, ".wear.local.bak");
const targets = [
  {
    file: path.join(root, "src/entry/src/main/module.json5"),
    placeholder: '"value": "REPLACE_WITH_YOUR_AGC_CLIENT_ID"',
    replace: (v) => `"value": "${v}"`,
    key: "clientId",
  },
  {
    file: path.join(root, "src/entry/src/main/ets/services/WatchBridge.ets"),
    placeholder: "'REPLACE_WITH_YOUR_WATCH_APP_ID'",
    replace: (v) => `'${v}'`,
    key: "watchAppId",
  },
];

const mode = process.argv[2];

if (mode === "apply") {
  if (!fs.existsSync(local)) {
    console.error("没有 wear.local.json，跳过手表标识注入");
    process.exit(0);
  }
  const cfg = JSON.parse(fs.readFileSync(local, "utf8"));
  fs.mkdirSync(backupDir, { recursive: true });
  for (const t of targets) {
    const text = fs.readFileSync(t.file, "utf8");
    const bak = path.join(backupDir, path.basename(t.file) + ".bak");
    if (!fs.existsSync(bak)) {
      fs.copyFileSync(t.file, bak);
    }
    const val = String(cfg[t.key] || "").trim();
    if (!val) {
      continue;
    }
    if (!text.includes(t.placeholder)) {
      // 已经是注入后的值（或自定义值），跳过
      continue;
    }
    fs.writeFileSync(t.file, text.replace(t.placeholder, t.replace(val)));
  }
  console.log("已注入手表 AGC 标识");
} else if (mode === "restore") {
  if (!fs.existsSync(backupDir)) {
    process.exit(0);
  }
  for (const t of targets) {
    const bak = path.join(backupDir, path.basename(t.file) + ".bak");
    if (fs.existsSync(bak)) {
      fs.copyFileSync(bak, t.file);
    }
  }
  fs.rmSync(backupDir, { recursive: true, force: true });
  console.log("已还原手表标识占位符");
} else {
  console.error("用法：node tools/wear.mjs apply|restore");
  process.exit(1);
}
