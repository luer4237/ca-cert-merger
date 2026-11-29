#!/system/bin/sh
# CA Cert Merger 共享函数库（被 post-fs-data.sh / cli.sh source）
#
# 解析策略：纯 shell 手写 DER(BER) 解析，不依赖 openssl（原版 Android 没有）。
# 性能约定：每张证书只走一条 od|awk 管道，用 read 接字段；
#           subject 直接以原始字节喂给 md5sum，避免 hex 往返。

CCM_SRC=/data/local/cacerts
CCM_DISABLED="$CCM_SRC/.disabled"

# PEM -> DER。输出成功返回 0
ccm_pem2der() {
    if grep -q -- "-----BEGIN CERTIFICATE-----" "$1" 2>/dev/null; then
        # 单次 awk 剥掉首尾行，比 sed×2 快约 40%
        awk '/-----BEGIN CERTIFICATE-----/{f=1;next}
             /-----END CERTIFICATE-----/{f=0}
             f' "$1" 2>/dev/null | base64 -d > "$2" 2>/dev/null
    else
        cp -f "$1" "$2" 2>/dev/null
    fi
    [ -s "$2" ]
}

# 解析 DER，参数：<der> <输出目录>
# 输出一行（\037 分隔）: hash | CN | issuerCN | notAfter | subject偏移 | subject总长
# 失败返回 1
#
# 依赖 awk 全局 TAG/LEN/HDR/CONT —— oid() 内部也调 tlv()，会覆盖它们，
# 所以 subject 的 sHdr 必须在调用 oid() 之前存好。
ccm_parse() {
    _der="$1"; _out="$2"
    [ -s "$_der" ] || return 1
    mkdir -p "$_out" 2>/dev/null

    # 第一遍：解结构 + 取出 subject 字节写文件 + 输出文本字段
    # subject 原始字节直接 printf "%c"，避免 hex/xxd 往返
    od -An -tu1 -v -N 2048 "$_der" | awk '
    { for (i = 1; i <= NF; i++) a[n++] = $i + 0 }
    function tlv(o,   b, len, k, i) {
        TAG = a[o]; b = a[o + 1]
        if (b < 128) { LEN = b; HDR = 2 }
        else { k = b - 128; LEN = 0; for (i = 0; i < k; i++) LEN = LEN * 256 + a[o + 2 + i]; HDR = 2 + k }
        CONT = o + HDR
    }
    function txt(o, len,   i, c, s) {
        s = ""
        for (i = 0; i < len; i++) {
            c = a[o + i]
            if (c >= 32 && c < 127) s = s sprintf("%c", c)
        }
        return s
    }
    function oid(s, e, last,   i) {
        for (i = s; i < e - 5; i++)
            if (a[i] == 6 && a[i+1] == 3 && a[i+2] == 85 && a[i+3] == 4 && a[i+4] == last) {
                tlv(i + 5)
                if (TAG == 12 || TAG == 19 || TAG == 20 || TAG == 22 || TAG == 30) return txt(CONT, LEN)
            }
        return ""
    }
    function ymd(o, len,   i, c, s, y) {
        s = ""
        for (i = 0; i < len; i++) { c = a[o + i]; if (c >= 48 && c <= 57) s = s sprintf("%c", c) }
        if (length(s) >= 14) return substr(s,1,4) "-" substr(s,5,2) "-" substr(s,7,2)
        if (length(s) >= 12) { y = substr(s,1,2) + 0; y = (y < 50) ? 2000 + y : 1900 + y
                               return y "-" substr(s,3,2) "-" substr(s,5,2) }
        return ""
    }
    END {
        if (n < 64) { print "ERR"; exit 1 }
        tlv(0);    if (TAG != 48) { print "ERR"; exit 1 }
        tlv(CONT); if (TAG != 48) { print "ERR"; exit 1 }
        p = CONT
        tlv(p); if (TAG == 160) p = CONT + LEN
        tlv(p); p = CONT + LEN                               # serial
        tlv(p); p = CONT + LEN                               # sig alg
        tlv(p); iOff = p; iLen = LEN; p = CONT + LEN         # issuer
        tlv(p); vOff = p; vCont = CONT; p = CONT + LEN       # validity
        tlv(p); sOff = p; sHdr = HDR; sLen = LEN             # subject

        cn  = oid(sOff, sOff + sLen + 8, 3)
        icn = oid(iOff, iOff + iLen + 8, 3)
        tlv(vCont); tlv(CONT + LEN); na = ymd(CONT, LEN)

        printf "%s\037%s\037%s\037%d\037%d\n",
               (cn == "" ? "-" : cn), (icn == "" ? "-" : icn), (na == "" ? "-" : na),
               sOff, sHdr + sLen
    }' > "$_out/meta.txt" 2>/dev/null

    [ -s "$_out/meta.txt" ] || return 1
    case "$(cat "$_out/meta.txt")" in ERR*|"") return 1 ;; esac

    [ -s "$_out/meta.txt" ] || return 1

    # 只读 subject 那一小段（od -j 跳过前缀），避免整文件二次展开
    _off=$(cut -d"$(printf '\037')" -f4 "$_out/meta.txt")
    _len=$(cut -d"$(printf '\037')" -f5 "$_out/meta.txt")
    [ -n "$_off" ] && [ -n "$_len" ] || return 1
    od -An -tu1 -v -j "$_off" -N "$_len" "$_der" 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) printf "%c", $i + 0 }
    ' > "$_out/subj.bin" 2>/dev/null
    [ -s "$_out/subj.bin" ] || return 1

    # md5(subject) 取前 4 字节小端 -> subject_hash_old
    _h=$(md5sum "$_out/subj.bin" | awk '{h=substr($1,1,8); print substr(h,7,2) substr(h,5,2) substr(h,3,2) substr(h,1,2)}')
    [ -n "$_h" ] || return 1

    printf '%s\037' "$_h"
    cat "$_out/meta.txt"
}

# 取 ccm_parse 输出的第 N 个字段（1-based）
ccm_field() {
    printf '%s' "$1" | tr '\037' '\n' | sed -n "${2}p"
}

# 只要 hash
ccm_hash() {
    _t="$2"; mkdir -p "$_t" 2>/dev/null
    ccm_pem2der "$1" "$_t/h.der" || return 1
    _r=$(ccm_parse "$_t/h.der" "$_t")
    case "$_r" in ERR*|"") return 1 ;; esac
    printf '%s' "$_r" | cut -d"$(printf '\037')" -f1
}

# 元数据: hash \t CN \t issuerCN \t notAfter
ccm_meta() {
    _t="$2"; mkdir -p "$_t" 2>/dev/null
    ccm_pem2der "$1" "$_t/m.der" || return 1
    _r=$(ccm_parse "$_t/m.der" "$_t")
    case "$_r" in ERR*|"") return 1 ;; esac
    _sep=$(printf '\037')
    _h=$(printf '%s' "$_r"   | cut -d"$_sep" -f1)
    _cn=$(printf '%s' "$_r"  | cut -d"$_sep" -f2)
    _icn=$(printf '%s' "$_r" | cut -d"$_sep" -f3)
    _na=$(printf '%s' "$_r"  | cut -d"$_sep" -f4)
    printf '%s\t%s\t%s\t%s\n' "$_h" "$_cn" "$_icn" "$_na"
}

# 是否被禁用（按 hash 记录）
ccm_is_disabled() {
    [ -f "$CCM_DISABLED" ] || return 1
    grep -qxF "$1" "$CCM_DISABLED" 2>/dev/null
}

# 切换：输出 enabled / disabled
ccm_toggle() {
    _h="$1"
    mkdir -p "$CCM_SRC" 2>/dev/null
    [ -f "$CCM_DISABLED" ] || : > "$CCM_DISABLED"
    if ccm_is_disabled "$_h"; then
        grep -vxF "$_h" "$CCM_DISABLED" > "$CCM_DISABLED.tmp" 2>/dev/null
        mv -f "$CCM_DISABLED.tmp" "$CCM_DISABLED" 2>/dev/null
        echo enabled
    else
        echo "$_h" >> "$CCM_DISABLED"
        echo disabled
    fi
}

# 把用户目录里的证书规范化成 <hash>.0 落进 dest
# 支持 PEM / DER / PEM bundle / 任意文件名
ccm_normalize() {
    _dest="$1"; _tmp="${2:-/data/local/tmp/.ccm-norm}"
    rm -rf "$_tmp"; mkdir -p "$_tmp/parts"

    find "$CCM_SRC" -maxdepth 1 -type f -size +0c ! -name ".*" 2>/dev/null | sort | while read -r f; do
        rm -f "$_tmp"/parts/*
        if grep -q -- "-----BEGIN CERTIFICATE-----" "$f" 2>/dev/null; then
            awk -v d="$_tmp/parts" '
                /-----BEGIN CERTIFICATE-----/ { n++; out = d "/p" n ".pem" }
                n > 0 { print >> out }
            ' "$f"
        else
            cp -f "$f" "$_tmp/parts/p1.pem" 2>/dev/null
        fi

        for p in "$_tmp"/parts/*.pem; do
            [ -s "$p" ] || continue
            _h=$(ccm_hash "$p" "$_tmp/w" 2>/dev/null)
            [ -n "$_h" ] || continue
            ccm_is_disabled "$_h" && continue
            cp -f "$p" "$_dest/$_h.0" 2>/dev/null && echo "$_h"
        done
    done
}
