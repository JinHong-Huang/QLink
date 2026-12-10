# QLink — 纯 Rust 跨平台远程控制、文件传输、SSH 与电子教室互联平台

100% 纯 Rust 核心（MIT / Apache-2.0 洁净许可）+ Flutter 跨端主控 UI（支持 x86 / ARM64 / Android / iOS；龙芯 LoongArch64 走纯 Rust `musl` 静态编译）。原旧版 Go 代码已归档保留在 `legacy-go/`。

## 核心架构亮点

- **全线统一 QUIC（加密 + 无加密双模式，单端口共存）**：
  - **QUIC 加密模式（默认）**：`quinn` + `rustls` + `ring`（TLS 1.3 + 自签名 Ed25519 SPKI 指纹双向校验 + **RFC 9221 Unreliable Datagram Extension**）。
  - **QUIC 无加密模式（`--plaintext`）**：基于 `quinn-proto` 自定义零加密 **`PlaintextCrypto`**（`NoOpPacketKey` + `NoOpHeaderKey`，零 AEAD/包头保护 CPU 开销），依然保留完整 QUIC 多路复用、BBR/Cubic 拥塞控制、连接迁移与 **RFC 9221 Datagram**！
- **单 UDP Socket 首字节复分（`DemuxUdpHub`）**：
  - `0x00..0x03` (+ STUN Magic)：RFC 5389 STUN 探测与 NAT 地址发现
  - `0x12`：P2P 信令、双向打洞探测与保活
  - `0x13` (+ 16B Token)：盲转发 UDP Relay（在 QUIC 加密模式下端到端依旧全程加密，中继无法解密）
  - `0x40..0x7F` / `0xC0..0xFF`：标准加密 QUIC
  - `0x10` + QUIC：无加密 QUIC
- **智能连接（IP 直连优先 → NAT 打洞 → 中继兜底）**：
  - 支持直接输入 **IP + 密码** 或 **设备 ID + 密码**；
  - 同局域网 **1–5ms 直接直连（跳过打洞，不依赖公网服务器）**；
  - 直连失败且用户配置了自建公网 `qlink-rendezvous` 时，自动按 `KnownPeersBook` 记住的设备 ID 或内网 IP 查询对端 → 0–280ms 局域网优先竞速 → 双向 NAT 打洞 → 盲中继兜底。
- **内置核心业务**：
  - **统一分片 + XOR Group FEC**（`crates/proto/src/framepkt.rs`）：同时服务于 QUIC RFC 9221 Datagram 与局域网 UDP 组播，单组丢包 0-RTT 瞬时恢复。
  - **高速文件传输**（`crates/svc-file`）：新文件**零前置扫描直接全速走 QUIC 流**（边传边在内存中顺带算完整性校验尾，兼容加密与无加密 QUIC），仅当目标存在残片或同名文件时按需偏移断点续传/秒过，配合 Zstd 智能压缩与 RTT 感知限速。
  - **内置 PTY 终端 & TCP 穿透**（`crates/svc-terminal`）：无需目标机装 `sshd` 即可交互式 Shell；支持本地端口转发与 `ssh -o ProxyCommand` / VS Code Remote-SSH。
  - **远控与电子教室**（`crates/svc-desktop`、`crates/svc-classroom`）：`hw-media` / `lite-media` 特性隔离、P0 可靠按键 + 不可靠鼠标分流、组播与教室名册。

## 目录结构

```text
Cargo.toml               Rust Workspace 根配置
crates/
  proto/                 协议、QoS 通道分级、统一分片 + XOR FEC、STUN 与信令
  net-core/              DemuxUdpHub、QUIC TLS / PlaintextCrypto、SmartConnector、RendezvousServer
  svc-file/              BLAKE3 分块断点续传 + Zstd 智能压缩文件引擎
  svc-terminal/          Unix PTY 终端 + 通用 TCP 端口转发 / SSH ProxyCommand
  svc-desktop/           MediaPipeline Trait、P0 键鼠输入、RFC 9221 媒体流
  svc-classroom/         1对N 电子教室组播（含 XOR FEC）与学生名册
bins/
  rendezvous/            自建单端口公网服务器（STUN + 信令 + 盲中继）
  agent/                 被控端常驻守护进程
  cli/                   命令行智能客户端
apps/
  flutter_ui/            Flutter 跨端主控 UI（支持 Win/Mac/Linux/ARM/Android/iOS）
legacy-go/               原 Go 版本代码归档
```

## 快速体验

### 1. 构建与测试
```bash
cargo build --workspace
cargo test --workspace
```

### 2. 纯局域网直连（无需公网服务器）
```bash
# 终端 1：启动被控端（单端口同时开启 QUIC 加密 + QUIC 无加密）
cargo run --bin qlink-agent -- --bind 0.0.0.0:21116 --password admin

# 终端 2：局域网自动发现
cargo run --bin qlink-cli -- discover

# 终端 2：加密 QUIC 直连测速 + RFC 9221 Datagram 媒体帧测试
cargo run --bin qlink-cli -- --password admin ping 127.0.0.1:21116 --media-test

# 终端 2：无加密 QUIC 直连测速（PlaintextCrypto，零加解密开销）
cargo run --bin qlink-cli -- --password admin --plaintext ping 127.0.0.1:21116 --media-test

# 终端 2：免 sshd 远程交互式终端 / 命令执行
cargo run --bin qlink-cli -- --password admin exec 127.0.0.1:21116 "uname -a"
cargo run --bin qlink-cli -- --password admin shell 127.0.0.1:21116

# 终端 2：BLAKE3 断点续传文件上传/下载
cargo run --bin qlink-cli -- --password admin push 127.0.0.1:21116 ./Cargo.toml /tmp/Cargo.toml

# 终端 2：TCP 端口转发 / VS Code Remote-SSH 穿透
cargo run --bin qlink-cli -- --password admin forward 127.0.0.1:21116 127.0.0.1:2222 127.0.0.1:22
# 或在 ~/.ssh/config 中使用：ProxyCommand qlink-cli --password admin proxy <IP或设备ID> 127.0.0.1:22
```

### 3. 自建公网服务器 + 跨 NAT 打洞 / 中继
```bash
# 公网服务器：单端口运行 STUN + 信令 + 盲中继，并打印一键分享配置码
cargo run --bin qlink-rendezvous -- --bind 0.0.0.0:21115 --key mysecret --public-addr <公网IP>:21115

# 被控端接入自建公网服务
cargo run --bin qlink-agent -- --password admin --rendezvous <公网IP>:21115 --server-key mysecret

# 主控端通过设备 ID 或局域网 IP（直连失败自动回退打洞）连接
cargo run --bin qlink-cli -- --password admin --rendezvous <公网IP>:21115 --server-key mysecret ping <设备ID>
```

### 4. 启动 Flutter 跨端主控 UI
```bash
cargo build --workspace
cd apps/flutter_ui && flutter run
```

### 5. 龙芯 LoongArch64 交叉编译
```bash
# 安装 zig 与 cargo-zigbuild 后一条命令打出静态单文件：
rustup target add loongarch64-unknown-linux-musl
cargo zigbuild --release --target loongarch64-unknown-linux-musl --bin qlink-agent --bin qlink-cli --bin qlink-rendezvous
```
