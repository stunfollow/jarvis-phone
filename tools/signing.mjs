// 把 signing.local.json 里的签名材料临时注入 build-profile.json5，
// 构建结束再还原，避免把证书路径和口令提交到仓库。
// 用法：node tools/signing.mjs apply|restore
import fs from "node:fs";
import path from "node:path";

const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const profile = path.join(root, "src/build-profile.json5");
const local = path.join(root, "signing.local.json");
const backup = path.join(root, ".build-profile.local.bak");

const mode = process.argv[2];

if (mode === "apply") {
  if (!fs.existsSync(local)) {
    console.error("没有 signing.local.json，跳过签名注入");
    process.exit(0);
  }
  const { signingConfigs } = JSON.parse(fs.readFileSync(local, "utf8"));
  const text = fs.readFileSync(profile, "utf8");
  if (text.includes('"signingConfigs"')) {
    console.log("build-profile 已有 signingConfigs，跳过");
    process.exit(0);
  }
  fs.writeFileSync(backup, text);
  const injected = text.replace(
    '"app": {',
    `"app": {\n    "signingConfigs": ${JSON.stringify(signingConfigs, null, 2).replace(/\n/g, "\n    ")},`,
  );
  const linked = injected.replace(
    '"name": "default",\n        "runtimeOS"',
    '"name": "default",\n        "signingConfig": "default",\n        "runtimeOS"',
  );
  fs.writeFileSync(profile, linked);
  console.log("已注入签名配置");
} else if (mode === "restore") {
  if (fs.existsSync(backup)) {
    fs.copyFileSync(backup, profile);
    fs.unlinkSync(backup);
    console.log("已还原 build-profile.json5");
  }

} else if (mode === "extract") {
  // DevEco 自动签名后，把 signingConfigs 抽到 signing.local.json，build-profile 恢复干净
  const text = fs.readFileSync(profile, "utf8");
  const key = text.indexOf('"signingConfigs"');
  if (key < 0) {
    console.error("build-profile 里没有 signingConfigs");
    process.exit(1);
  }
  const start = text.indexOf("[", key);
  let depth = 0;
  let end = -1;
  let inString = false;
  let escape = false;
  for (let i = start; i < text.length; i += 1) {
    const ch = text[i];
    if (inString) {
      if (escape) escape = false;
      else if (ch === "\\") escape = true;
      else if (ch === '"') inString = false;
      continue;
    }
    if (ch === '"') inString = true;
    else if (ch === "[") depth += 1;
    else if (ch === "]") {
      depth -= 1;
      if (depth === 0) {
        end = i + 1;
        break;
      }
    }
  }
  if (end < 0) {
    console.error("signingConfigs 解析失败");
    process.exit(1);
  }
  const signingConfigs = JSON.parse(text.slice(start, end));
  fs.writeFileSync(local, JSON.stringify({ signingConfigs, productSigningConfig: "default" }, null, 2));
  const lineStart = text.lastIndexOf("\n", key) + 1;
  let after = end;
  if (text[after] === ",") after += 1;
  let cleaned = text.slice(0, lineStart) + text.slice(after);
  cleaned = cleaned.replace(/\n\s*"signingConfig": "default",/, "");
  fs.writeFileSync(profile, cleaned);
  console.log("已抽取签名配置到 signing.local.json");
} else {
  console.error("用法：node tools/signing.mjs apply|restore|extract");
  process.exit(1);
}
