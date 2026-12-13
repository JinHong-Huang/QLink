.PHONY: help build release test check run-rendezvous run-agent flutter-test flutter-run loong64 android-libs android-apk

help:
	@echo "QLink Pure Rust Workspace + Flutter UI"
	@echo "  make build           - 编译全部 Rust 二进制 (debug)"
	@echo "  make release         - 编译全部 Rust 二进制 (release)"
	@echo "  make test            - 运行全部 Rust 单元测试与端到端测试"
	@echo "  make flutter-test    - 运行 Flutter 界面分析与测试"
	@echo "  make flutter-run     - 在本机启动 Flutter 桌面端"
	@echo "  make run-rendezvous  - 启动自建公网信令/STUN/中继服务 (:21115)"
	@echo "  make run-agent       - 启动本机被控端 (:21116)"
	@echo "  make loong64         - 交叉编译龙芯 LoongArch64 musl 静态包 (需安装 zig + cargo-zigbuild)"
	@echo "  make android-libs    - 交叉编译 Android JNI 原生库 libqlink_ffi.so (arm64-v8a + x86_64)"
	@echo "  make android-apk     - 编译 Android 远控 APK (含 Rust QUIC + MediaCodec 硬解)"

build:
	cargo build --workspace

release:
	cargo build --workspace --release

check:
	cargo check --workspace --all-targets

test:
	cargo test --workspace

flutter-test:
	cd apps/flutter_ui && flutter analyze && flutter test

flutter-run: release
	cd apps/flutter_ui && flutter run -d macos

run-rendezvous:
	cargo run --bin qlink-rendezvous -- --bind 0.0.0.0:21115

run-agent:
	cargo run --bin qlink-agent -- --bind 0.0.0.0:21116

# 龙芯 64 位静态单文件交叉编译（仅编译 lite-media，零重型 C 音视频依赖）
loong64:
	rustup target add loongarch64-unknown-linux-musl
	cargo zigbuild --release --target loongarch64-unknown-linux-musl --bin qlink-agent --bin qlink-cli --bin qlink-rendezvous

android-libs:
	cargo ndk -t arm64-v8a -t x86_64 -o apps/flutter_ui/android/app/src/main/jniLibs build -p qlink-ffi --release --platform 24

android-apk: android-libs
	cd apps/flutter_ui && flutter build apk --release
