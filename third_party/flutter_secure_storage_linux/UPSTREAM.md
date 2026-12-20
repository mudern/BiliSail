# flutter_secure_storage_linux 3.0.3

来源：[pub.dev flutter_secure_storage_linux 3.0.3](https://pub.dev/packages/flutter_secure_storage_linux/versions/3.0.3)，上游仓库 [mogol/flutter_secure_storage](https://github.com/mogol/flutter_secure_storage)，BSD-3-Clause（见同目录 `LICENSE`）。

唯一本地变更：`linux/include/Secret.hpp` 与 `linux/flutter_secure_storage_linux_plugin.cc` 不再通过 C++ 异常传递 libsecret／Secret Service 错误，改为记录错误并通过平台通道返回 `FlMethodErrorResponse`。Flutter Linux 引擎导出的 unwinder 符号会拦截 libstdc++ 异常展开，导致没有可用 Secret Service 或密钥环锁定（`LibsecretError`）时进程直接 `abort`；改为普通错误响应后由 Dart 侧按既有逻辑回退游客模式。其余 Dart 接口、密钥环 schema 与操作语义保持不变。未修改 Pub 缓存。
