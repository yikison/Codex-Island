# 本地构建

在 Apple Silicon Mac 上使用 Swift 6 工具链、当前 macOS SDK、Python 3 与 zsh。首次构建需联网下载 SwiftTerm 和 Swift Argument Parser，依赖锁定在 TerminalDependency/Package.resolved。终端组件的许可证随应用放入 Resources/SwiftTerm-LICENSE.txt。

```sh
./build.zsh
```

脚本输出应用路径，默认在 .build 下创建独立目录。运行前先打开 Codex 桌面应用。默认临时签名仅用于开发，不包含保存登录信息的钥匙串 XPC 服务。要构建带该服务的版本，请在本机用 `security find-identity -v -p codesigning` 查找自己的有效签名证书，使用其 40 位十六进制指纹。

```sh
SIGN_IDENTITY='替换为自己的证书指纹' DMG=1 ./build.zsh
```

DMG=1 会额外生成并校验磁盘映像，已有同名文件时不会覆盖。构建不会自动安装、启动后台服务或提交公证。自行签名与发布版签名不同，不能保证沿用发布版的钥匙串授权。请勿将证书私钥、登录资料或构建缓存提交到仓库。

## 发布更新

0.29.15 的 CFBundleVersion 为 200。每次发布递增构建号，同步 Info.plist、构建脚本和 ReleaseNotes.json 首条记录，时间用北京时间。

独立发行前，替换 AppUpdater.swift 中的仓库地址和公钥。将 KEY 指向仓库外的私钥文件。首次用 `umask 077` 后执行 `swift Sign.swift "$KEY"` 生成密钥，离线备份并沿用。更新签名使用 CryptoKit Ed25519，与应用自签名及 Apple 公证分开。

```sh
swift Sign.swift "$KEY" 0.29.15 200 Codex-Island-0.29.15-arm64.dmg > update.txt
swift Sign.swift "$KEY" --notes ReleaseNotes.json 200 > notes.txt
```

两条命令均输出 `Base64(正文).Base64(签名)`。保留 update.txt 的五字段正文（文件名、版本、构建号、字节数、SHA-256 的 Base64 值，按换行分隔），供 0.29.0 校验。第二条取日志首条生成 UTF-8 JSON，包含 version、整数 build、title 和字符串数组 changes。将其输出单独保存为 notes.txt。

小版本将 DMG、update.txt 和签名说明上传至 GitHub Release v0.29.15，核对附件和摘要后更新原 Latest 锚点的签名清单，保留 Latest 安装器版本。只有大版本才切换 Latest 安装器。仅推送源码不会触发更新。

Intel 兼容预览可使用支持 macOS 10.15 部署目标的 Swift 6 工具链运行 `zsh Catalina/build.sh`，产物在 `.build/catalina`。

### 自动安装

构建脚本下载 Sparkle 2.11.2 的官方二进制包并验证 SHA-256。保留框架的原始嵌套签名和许可文件。签完最终 DMG 后，在仓库根目录运行以下命令，沿用清单密钥。将 appcast.xml 和上述附件一起上传，保持 Latest 地址不变。请在独立安装中验证从旧构建到新构建的退出安装，避免覆盖日用版。

```sh
swift Appcast.swift "$KEY" Codex-Island-0.29.15-arm64.dmg ReleaseNotes.json Info.plist > appcast.xml
```
