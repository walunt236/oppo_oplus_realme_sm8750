### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers — 一加13

### AnyKernel setup
# global properties
properties() { '
kernel.string=AnyKernel3 by walunt236
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=
device.name2=
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

# boot shell variables
BLOCK=boot;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;
NO_MAGISK_CHECK=1;

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh;

# boot install（一加13：仅替换内核镜像，直接 flash_boot 原样保留 ramdisk 与 Magisk/KSU 元数据）
chmod -R 755 "$AKHOME/tools"
split_boot
flash_boot
## end boot install

ui_print "内核构建者: walunt236"
sync


