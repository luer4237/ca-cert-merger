#!/system/bin/sh
# 把 /data/local/cacerts 下的所有证书合并进系统 CA 库
#
# 在 tmpfs 里拼一份「系统原有 N 张 + 自定义 M 张」的目录，
# 再 bind 进 init / zygote 的 mount namespace。
# 物理分区零改动，重启即失效。
#
# 与参考实现的差异：
#   1. 证书来源改为扫描 /data/local/cacerts 整个目录（非模块内置）
#   2. 该目录为空时直接跳过，不碰系统 CA 库
#   3. 挂载点权限从 tmpfs 默认的 1777 收回 0755
#   4. 上一次残留的挂载会先摘掉，且只摘自己那种 tmpfs 层，不误摘 ROM 真实挂载
#   5. 用户证书自动解析并规范化为 <subject_hash_old>.0，无需手工改名
#   6. 支持 PEM / DER / PEM bundle；可在 WebUI 里逐张开关

exec > /data/local/tmp/ca-cert-merger.log
exec 2>&1

set -x

SRC_DIR=/data/local/cacerts
TMP_BASE=/data/local/tmp

# 解析库：提供 ccm_normalize / ccm_meta / ccm_is_disabled 等
MODDIR=${0%/*}
if [ -f "$MODDIR/lib.sh" ]; then
    . "$MODDIR/lib.sh"
else
    . /data/local/tmp/lib.sh
fi

set_context() {
    [ "$(getenforce)" = "Enforcing" ] || return 0

    default_selinux_context=u:object_r:system_file:s0
    selinux_context=$(ls -Zd $1 | awk '{print $1}')

    if [ -n "$selinux_context" ] && [ "$selinux_context" != "?" ]; then
        chcon -R $selinux_context $2
    else
        chcon -R $default_selinux_context $2
    fi
}

# 首次创建投放目录：shell 属主 + 0775 + shell_data_file
# 这样 adb push 能直接写，普通 app 写不进来
prepare_src_dir() {
    [ -d "$SRC_DIR" ] && return 0

    mkdir -p "$SRC_DIR"
    chown shell:shell "$SRC_DIR"
    chmod 0775 "$SRC_DIR"
    chcon u:object_r:shell_data_file:s0 "$SRC_DIR" 2>/dev/null

    echo "Created $SRC_DIR (shell:shell 0775) - push certs there and reboot"
}

# 列出可用证书：一层深、普通文件、非空
list_certs() {
    find "$SRC_DIR" -maxdepth 1 -type f -size +0c ! -name ".*" 2>/dev/null
}

# 判断某路径上挂的到底是不是我们自己的 tmpfs 层
# 只摘自己的层，绝不误摘 ROM 自带的真实挂载
is_our_tmpfs() {
    p="$1"
    awk -v p="$p" '
        $5 == p {
            for (i = 6; i <= NF; i++) if ($i == "-") { if ($(i+1) == "tmpfs") found = 1 }
        }
        END { exit(found ? 0 : 1) }
    ' /proc/self/mountinfo
}

# 循环摘掉指定路径上的自有 tmpfs 层
drop_own_mounts() {
    i=0
    while [ $i -lt 8 ] && is_our_tmpfs "$1"; do
        umount "$1" 2>/dev/null || break
        i=$((i + 1))
    done
}

merge_ca_certs() {
    target_path="$1"
    tmpfs_path="$2"

    # 清掉上一次运行的残留（手动重跑会叠层）
    drop_own_mounts "${target_path}"
    drop_own_mounts "${tmpfs_path}"

    rm -rf "${tmpfs_path}"
    mkdir -p "${tmpfs_path}"

    mount -t tmpfs tmpfs "${tmpfs_path}" || return 1

    # 1) 系统原有证书全部捞进来，少一张就会让对应站点断链
    cp -f "${target_path}"/* "${tmpfs_path}/" 2>/dev/null

    # 2) 用户关掉的证书：即使系统库里有，也要从合并结果里剔掉
    #    （开关既作用于用户导入的证书，也作用于系统自带证书）
    if [ -f "$CCM_DISABLED" ]; then
        while read -r h; do
            [ -n "$h" ] || continue
            rm -f "${tmpfs_path}/${h}.0" 2>/dev/null
        done < "$CCM_DISABLED"
    fi

    # 3) 叠加用户证书：解析 + 按 <hash>.0 规范化 + 过滤掉被关闭的
    #    支持 PEM / DER / PEM bundle / 任意文件名
    ccm_normalize "${tmpfs_path}" "${TMP_BASE}/.ccm-norm-$$" > /dev/null 2>&1

    chown -R 0:0 "${tmpfs_path}"
    chmod 0755 "${tmpfs_path}"
    chmod 0644 "${tmpfs_path}"/* 2>/dev/null
    set_context "${target_path}" "${tmpfs_path}"

    # 防火墙：合并后证书数明显少于系统原有数量，说明拷贝失败，宁可不生效
    CERTS_NUM="$(ls -1 "${tmpfs_path}" | wc -l)"
    if [ "$CERTS_NUM" -gt 10 ]; then
        if mount --bind "${tmpfs_path}" "${target_path}"; then
            # tmpfs 根默认 1777，绑定后收回 0755（此处已是我们自己的层）
            chmod 0755 "${target_path}" 2>/dev/null
        else
            echo "bind to ${target_path} failed, skip"
            umount "${tmpfs_path}" 2>/dev/null
            rmdir "${tmpfs_path}" 2>/dev/null
            return 1
        fi

        for pid in 1 $(pgrep zygote) $(pgrep zygote64); do
            nsenter --mount=/proc/${pid}/ns/mnt -- \
                mount --bind "${tmpfs_path}" "${target_path}"
        done
        echo "Merged ${CERTS_NUM} certs into ${target_path}"
    else
        echo "Cancelling replacing ${target_path} due to safety (only ${CERTS_NUM} certs)"
        umount "${tmpfs_path}" 2>/dev/null
        rmdir "${tmpfs_path}" 2>/dev/null
        return 1
    fi

    # bind 已持有引用，源目录可以拆掉，系统内只剩一条自挂记录
    for pid in 1 $(pgrep zygote) $(pgrep zygote64); do
        nsenter --mount=/proc/${pid}/ns/mnt -- \
            umount "${tmpfs_path}" 2>/dev/null
    done
    umount "${tmpfs_path}" 2>/dev/null
    rmdir "${tmpfs_path}" 2>/dev/null

    return 0
}

prepare_src_dir

CUSTOM_NUM="$(list_certs | wc -l)"
echo "Found ${CUSTOM_NUM} certificate(s) in ${SRC_DIR}"

if [ "$CUSTOM_NUM" -eq 0 ]; then
    echo "No certificate found, skip merging. System CA store left untouched."
    exit 0
fi

DISABLED_NUM=0
[ -f "$CCM_DISABLED" ] && DISABLED_NUM=$(grep -c . "$CCM_DISABLED" 2>/dev/null || echo 0)
echo "Disabled by user: ${DISABLED_NUM} hash(es)"

# Android 14+ APEX Conscrypt store（系统主库）
if [ -d /apex/com.android.conscrypt/cacerts ]; then
    merge_ca_certs /apex/com.android.conscrypt/cacerts "${TMP_BASE}/ca-cert-merger-apex"
fi

# System CA store（Flutter/dart:io HttpClient 等硬编码该路径的客户端）
if [ -d /system/etc/security/cacerts ]; then
    merge_ca_certs /system/etc/security/cacerts "${TMP_BASE}/ca-cert-merger-system"
fi

echo "Done"
