# Third-Party Notices

本项目使用了以下第三方组件与模型，其版权与许可归各上游作者所有：

| 组件 | 位置 | 许可 | 上游 |
|---|---|---|---|
| xterm.js | `src/entry/src/main/resources/rawfile/term/` | MIT（见该目录 `LICENSE`） | https://github.com/xtermjs/xterm.js |
| ssh2（打包产物，含 asn1 等依赖） | `assets/ssh2.bundle.v2.js` | MIT | https://github.com/mscdex/ssh2 |
| sherpa_onnx（HarmonyOS HAR） | `src/entry/oh-package.json5` 依赖 | Apache-2.0 | https://github.com/k2-fsa/sherpa-onnx |
| sherpa-onnx KWS 模型 | `src/entry/src/main/resources/rawfile/kws/` | Apache-2.0 | https://github.com/k2-fsa/sherpa-onnx |
| 3D-Speaker / Campplus 声纹模型 | `src/entry/src/main/resources/rawfile/campplus_zh_en.onnx` | Apache-2.0 | https://github.com/modelscope/3D-Speaker |
| @fellow99/node-bridge | ohpm 依赖 | MIT | https://github.com/fellow99/ohos-node-bridge |
| @fellow99/node-runtime | ohpm 依赖 | MIT | https://github.com/fellow99/ohos-node-runtime |

`assets/ssh2.bundle.v2.js` 中包含 ssh2 上游用于 EdDSA 能力探测的公开测试密钥，不属于本项目或任何真实凭据。

如对具体版本的上游许可有疑问，请以上游仓库发布的 LICENSE 为准。
