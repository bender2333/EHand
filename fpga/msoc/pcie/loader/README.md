# 下载器源码和构建

上游 [openFPGALoader v1.2.0](https://github.com/trabucayre/openFPGALoader/releases/tag/v1.2.0) 采用 Apache 2.0 许可证，见 LICENSE。本目录提供项目补丁，原始归档需从上游获取。实测的 buildsvf/openFPGALoader 是本次实测的 aarch64 Linux 可执行文件，动态依赖 libftdi1、libusb、zlib、libstdc++ 等系统库。本次使用板端已有的 cmake、g++、make、pkg-config 和开发库。未安装系统服务或修改驱动配置。

以下为 2026-12-22 的本地改动，按顺序应用。board.patch 增加本板精确 ID 的识别和对该 ID 的 Flash 读写模式拒绝。ug.patch 和 timing.patch 记录 FS 直载诊断中试用的配置及擦除时序调整。FS 直载未通过，请仅复现实测的厂商 SRAM SVF 路径。tdo.patch 打印 SVF 的两个 32 位回读，原掩码比较逻辑不变。原项目包含多种硬件操作，本机补丁不能替代对 SVF 文件本身的核验。只运行已审核且哈希一致的 SRAM 操作文件。

在 Linux 上从本目录的独立副本构建。无需安装到系统路径。

```bash
set -e
tar xzf openFPGALoader-v1.2.0.tar.gz
d=openFPGALoader-1.2.0
patch --fuzz=0 -d "$d" -p0 <board.patch
for p in ug.patch timing.patch tdo.patch; do
    patch --fuzz=0 -d "$d" -p1 <"$p"
done
cmake -S "$d" -B buildsvf -DENABLE_OPTIM=OFF -DENABLE_VENDORS_ALL=OFF -DENABLE_GOWIN_SUPPORT=ON -DENABLE_CABLE_ALL=OFF -DENABLE_FTDI_BASED_CABLE=ON -DENABLE_SVF_JTAG=ON
cmake --build buildsvf -j3
sha256sum buildsvf/openFPGALoader
```

编译环境不同可能改变二进制哈希。运行脚本核对实测二进制的固定 SHA-256。请保留该核验，使用源码构建的版本需另行验收。
