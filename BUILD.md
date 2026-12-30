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
