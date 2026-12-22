# Swift 代码检查

在仓库根目录执行 `scripts/lint.sh`，默认检查 `SelfRead` 和 `SelfReadTests`。也可以传入文件或目录，例如 `scripts/lint.sh SelfReadTests/ReadingStateTests.swift`。脚本只运行工具链自带的 `swift format lint`，发现违规时返回非零状态，不修改文件。
