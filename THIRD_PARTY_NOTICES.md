# Third-Party Notices

This project uses the following third-party components and models; copyright and licenses belong to their respective upstream authors:

| Component | Location | License | Upstream |
|---|---|---|---|
| xterm.js | `src/entry/src/main/resources/rawfile/term/` | MIT (see `LICENSE` in that directory) | https://github.com/xtermjs/xterm.js |
| ssh2 (bundled artifact, including asn1 and other dependencies) | `assets/ssh2.bundle.v2.js` | MIT | https://github.com/mscdex/ssh2 |
| sherpa_onnx (HarmonyOS HAR) | `src/entry/oh-package.json5` dependency | Apache-2.0 | https://github.com/k2-fsa/sherpa-onnx |
| sherpa-onnx KWS model | `src/entry/src/main/resources/rawfile/kws/` | Apache-2.0 | https://github.com/k2-fsa/sherpa-onnx |
| 3D-Speaker / Campplus voiceprint model | `src/entry/src/main/resources/rawfile/campplus_zh_en.onnx` | Apache-2.0 | https://github.com/modelscope/3D-Speaker |
| @fellow99/node-bridge | ohpm dependency | MIT | https://github.com/fellow99/ohos-node-bridge |
| @fellow99/node-runtime | ohpm dependency | MIT | https://github.com/fellow99/ohos-node-runtime |

`assets/ssh2.bundle.v2.js` contains the public test key used by upstream ssh2 for EdDSA capability detection; it does not belong to this project or constitute any real credential.

If you have questions about the upstream license for a specific version, refer to the LICENSE published by the upstream repository.
