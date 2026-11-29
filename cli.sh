#!/system/bin/sh
# ca-cert-merger CLI —— 供 WebUI 与 adb 共用
#
# 用法:
#   cli.sh status                 状态
#   cli.sh users                  用户证书列表（含元数据，带开关状态）
#   cli.sh system [N]             系统证书文件名列表（快，不解析）
#   cli.sh sysmeta <hash>         解析单张系统证书（按 hash）
#   cli.sh warm                   后台预热元数据到缓存（带指纹校验/增量/全量）
#   cli.sh syslist                返回预热进度与当前缓存内容
#   cli.sh meta <path>            单个证书元数据
#   cli.sh toggle <hash>          开关某张用户证书
#   cli.sh apply                  立即重新合并（当前挂载）
#   cli.sh reboot soft|full       软重启(KernelSU 重跑 post-fs-data) / 完整重启
#   cli.sh log [n]                日志
#
# 约定：所有列表以 END 结尾，出错以 ERR 开头

MODDIR=${0%/*}
. "$MODDIR/lib.sh" 2>/dev/null || . /data/local/tmp/lib.sh

LOG=/data/local/tmp/ca-cert-merger.log
T=/data/local/tmp/.ccm-cli
WARM_DIR=/data/local/tmp/.ccm-warm
WARM_OUT="$WARM_DIR/meta.tsv"          # 缓存正文: hash \t CN \t issuer \t notAfter
WARM_LOCK="$WARM_DIR/lock.d"           # 原子 mkdir 锁
WARM_DONE="$WARM_DIR/done"             # 完成标记
WARM_INDEX="$WARM_DIR/index.tsv"       # 指纹索引: hash \t size \t source
WARM_VER="$WARM_DIR/ver"               # 格式版本: CACHE_VER=1
CACHE_VER=1
WARM_DONE="$WARM_DIR/done"

cmd_status() {
    echo "src_dir=$( [ -d "$CCM_SRC" ] && echo 1 || echo 0 )"
    echo "src_count=$(find "$CCM_SRC" -maxdepth 1 -type f -size +0c ! -name ".*" 2>/dev/null | wc -l | tr -d ' ')"
    echo "disabled_count=$( [ -f "$CCM_DISABLED" ] && grep -c . "$CCM_DISABLED" 2>/dev/null || echo 0 )"
    if [ -d /apex/com.android.conscrypt/cacerts ]; then
        echo "apex_count=$(ls -1 /apex/com.android.conscrypt/cacerts 2>/dev/null | wc -l | tr -d ' ')"
        grep -q " /apex/com.android.conscrypt/cacerts " /proc/self/mountinfo && echo "apex_mounted=1" || echo "apex_mounted=0"
    else
        echo "apex_count=na"; echo "apex_mounted=0"
    fi
    if [ -d /system/etc/security/cacerts ]; then
        echo "sys_count=$(ls -1 /system/etc/security/cacerts 2>/dev/null | wc -l | tr -d ' ')"
        grep -q " /system/etc/security/cacerts " /proc/self/mountinfo && echo "sys_mounted=1" || echo "sys_mounted=0"
    else
        echo "sys_count=na"; echo "sys_mounted=0"
    fi
    echo "END"
}

# 用户证书：name \t hash \t 开关(1=启用) \t CN \t issuer \t notAfter
cmd_users() {
    [ -d "$CCM_SRC" ] || { echo "END"; return 0; }
    rm -rf "$T"; mkdir -p "$T"

    find "$CCM_SRC" -maxdepth 1 -type f -size +0c ! -name ".*" 2>/dev/null | sort | while read -r f; do
        _m=$(ccm_meta "$f" "$T/m" 2>/dev/null)
        if [ -z "$_m" ]; then
            # 解析失败也列出来，让用户能看到坏文件
            printf '%s\t-\t0\t(无法解析)\t-\t-\n' "$(basename "$f")"
            continue
        fi
        _h=$(printf '%s' "$_m" | cut -f1)
        _cn=$(printf '%s' "$_m" | cut -f2)
        _icn=$(printf '%s' "$_m" | cut -f3)
        _na=$(printf '%s' "$_m" | cut -f4)
        ccm_is_disabled "$_h" && _on=0 || _on=1
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(basename "$f")" "$_h" "$_on" "$_cn" "$_icn" "$_na"
    done
    echo "END"
}

# 系统证书：只给文件名，不解析内容
#
# 布局策略：
#   1. 先列 /system/etc/security/cacerts —— 基础库（老设备也有，是共同基线）
#   2. 若 APEX 库存在，追加只在 APEX 里出现的条目，标记来源为 apex
#   3. APEX 是 Android 14+ 才引入的库，正常情况下两者一致，第二段为空
#
# 只做两次 find（每个库一次），基础库的 hash 集合由同一次输出顺带产出。
# 输出字段：hash 	 文件名 	 来源(system|apex)
cmd_system() {
    SYS_STORE=/system/etc/security/cacerts
    APEX_STORE=/apex/com.android.conscrypt/cacerts
    _basef="${TMPBASE:-/data/local/tmp}/.ccm-base.$$"

    # --- 基础库：一次 find，同时输出列表与 hash 集合 ---
    if [ -d "$SYS_STORE" ]; then
        find "$SYS_STORE" -maxdepth 1 -name "*.0" -type f 2>/dev/null \
            | sort \
            | awk -F/ -v basef="$_basef" '
                { n = $NF; sub(/\.0$/, "", n)
                  print n "\t" $NF "\tsystem"
                  print n > basef }
              '
    else
        : > "$_basef"
    fi

    # --- APEX 独有部分（目录不存在则整段跳过）---
    if [ -d "$APEX_STORE" ]; then
        find "$APEX_STORE" -maxdepth 1 -name "*.0" -type f 2>/dev/null \
            | sort \
            | awk -F/ -v basef="$_basef" '
                BEGIN { while ((getline l < basef) > 0) seen[l] = 1 }
                { n = $NF; sub(/\.0$/, "", n)
                  if (!(n in seen)) print n "\t" $NF "\tapex" }
              '
    fi

    rm -f "$_basef" 2>/dev/null
    echo "END"
}

# 解析系统库里的某一张（按 hash），供列表点开时调用
cmd_sysmeta() {
    _h="$1"
    [ -n "$_h" ] || { echo "ERR no hash"; return 1; }
    for d in /apex/com.android.conscrypt/cacerts /system/etc/security/cacerts; do
        [ -f "$d/$_h.0" ] || continue
        rm -rf "$T"; mkdir -p "$T"
        _m=$(ccm_meta "$d/$_h.0" "$T/m" 2>/dev/null)
        [ -n "$_m" ] || continue
        _sep=$(printf '\t')
        echo "hash=$(printf '%s' "$_m" | cut -f1)"
        echo "cn=$(printf '%s' "$_m" | cut -f2)"
        echo "issuer=$(printf '%s' "$_m" | cut -f3)"
        echo "notafter=$(printf '%s' "$_m" | cut -f4)"
        echo "store=$d"
        echo "END"
        return 0
    done
    echo "ERR not found"
    return 1
}

# ── 预热缓存：公共片段 ──────────────────────────────────────────────

# 生成当前系统证书的指纹索引: hash \t size \t source
# 顺序: /system 基线 + apex 独有，按 hash 去重（与 cmd_system 一致）
warm_make_index() {
    _out="$1"; _base="$2"

    # find -printf 一次拿到 文件名+大小，避免 awk 里逐文件 stat（150 次 fork 要 6.7s）
    # 先 system 基线，再 apex 独有
    : > "$_out"; : > "$_base"
    if [ -d /system/etc/security/cacerts ]; then
        find /system/etc/security/cacerts -maxdepth 1 -name "*.0" -type f \
            -printf '%f\t%s\tsystem\n' 2>/dev/null \
            | awk -F'\t' '{n=$1; sub(/\.0$/,"",n); print n"\t"$2"\t"$3}' >> "$_out"
        find /system/etc/security/cacerts -maxdepth 1 -name "*.0" -type f \
            -printf '%f\n' 2>/dev/null | sed 's/\.0$//' > "$_base"
    fi
    if [ -d /apex/com.android.conscrypt/cacerts ]; then
        find /apex/com.android.conscrypt/cacerts -maxdepth 1 -name "*.0" -type f \
            -printf '%f\t%s\n' 2>/dev/null \
            | awk -F'\t' -v base="$_base" -v idx="$_out" '
                BEGIN { while ((getline l < base) > 0) seen[l] = 1 }
                { n=$1; sub(/\.0$/,"",n); if (!(n in seen)) print n"\t"$2"\tapex" >> idx }
              '
    fi
}

# 解析单个证书，输出 4 列 meta 行；失败输出 "- \t - \t - \t -"
warm_meta_line() {
    _path="$1"; _h="$2"; _wt="$3"
    _m=$(ccm_meta "$_path" "$_wt" 2>/dev/null)
    if [ -n "$_m" ]; then
        # ccm_meta 输出: hash \t CN \t issuer \t notAfter —— 正好是缓存格式
        printf '%s\n' "$_m"
    else
        printf '%s\t-\t-\t-\n' "$_h"
    fi
}

# 后台任务公共收尾：写版本、写完成、删锁
warm_finish() {
    echo "CACHE_VER=$CACHE_VER" > "$WARM_VER"
    date +%s > "$WARM_DONE"
    rm -rf "$WARM_LOCK" 2>/dev/null
}

# 全量重建：按 index.new 顺序逐张解析
warm_rebuild_bg() {
    (
        _wt="$WARM_DIR/work"; mkdir -p "$_wt" 2>/dev/null
        : > "$WARM_OUT"
        cp -f "$WARM_DIR/index.new" "$WARM_INDEX"
        while IFS="$(printf '\t')" read -r h sz src; do
            [ -n "$h" ] || continue
            _path=""
            for d in /system/etc/security/cacerts /apex/com.android.conscrypt/cacerts; do
                [ -f "$d/$h.0" ] && { _path="$d/$h.0"; break; }
            done
            [ -n "$_path" ] || continue
            warm_meta_line "$_path" "$h" "$_wt/m" >> "$WARM_OUT"
        done < "$WARM_DIR/index.new"
        warm_finish
    ) > /dev/null 2>&1 &
}

# 增量更新：保留未变行，只解析新增/变化项
warm_incremental_bg() {
    (
        _wt="$WARM_DIR/work"; mkdir -p "$_wt" 2>/dev/null
        _new="$WARM_DIR/meta.new"; : > "$_new"

        # 先把缓存里 hash+size 都未变的原样搬过来
        awk -F'\t' -v idx="$WARM_DIR/index.new" '
            BEGIN {
                while ((getline l < idx) > 0) { split(l, a, "\t"); keep[a[1]] = a[2] }
            }
            NF >= 4 { if (keep[$1] != "" && !used[$1]++) print }
        ' "$WARM_OUT" > "$_new"

        # 找出真正需要解析的 hash（新增或 size 变化）
        awk -F'\t' -v old="$WARM_INDEX" '
            BEGIN {
                while ((getline l < old) > 0) { split(l, a, "\t"); osize[a[1]] = a[2] }
            }
            { if (osize[$1] != $2) print $1 }
        ' "$WARM_DIR/index.new" > "$WARM_DIR/.need.$$"

        # 按 index.new 顺序追加解析，保持列表顺序稳定
        while IFS="$(printf '\t')" read -r h sz src; do
            grep -qxF "$h" "$WARM_DIR/.need.$$" 2>/dev/null || continue
            _path=""
            for d in /system/etc/security/cacerts /apex/com.android.conscrypt/cacerts; do
                [ -f "$d/$h.0" ] && { _path="$d/$h.0"; break; }
            done
            [ -n "$_path" ] || continue
            warm_meta_line "$_path" "$h" "$_wt/m" >> "$_new"
        done < "$WARM_DIR/index.new"

        # 原子替换正文与索引
        mv -f "$_new" "$WARM_OUT"
        cp -f "$WARM_DIR/index.new" "$WARM_INDEX"
        rm -f "$WARM_DIR/.need.$$" 2>/dev/null
        warm_finish
    ) > /dev/null 2>&1 &
}

# ── 预热入口 ────────────────────────────────────────────────────────
cmd_warm() {
    mkdir -p "$WARM_DIR" 2>/dev/null

    # 原子 mkdir 抢锁
    if ! mkdir "$WARM_LOCK" 2>/dev/null; then
        _stamp="$WARM_LOCK/stamp"
        if [ -f "$_stamp" ]; then
            _age=$(( $(date +%s) - $(stat -c %Y "$_stamp" 2>/dev/null || echo 0) ))
            if [ "$_age" -lt 300 ]; then
                echo "already running"; return 0
            fi
        fi
        rm -rf "$WARM_LOCK" 2>/dev/null
        mkdir "$WARM_LOCK" 2>/dev/null || { echo "already running"; return 0; }
    fi
    date +%s > "$WARM_LOCK/stamp" 2>/dev/null

    # 生成当前指纹索引
    warm_make_index "$WARM_DIR/index.new" "$WARM_DIR/.base.$$"

    _total=$(awk 'NF{n++} END{print n+0}' "$WARM_DIR/index.new")
    [ "$_total" -gt 0 ] || { rm -rf "$WARM_LOCK"; echo "no certs"; return 0; }

    # 缓存有效性：版本 / 索引 / 正文三者齐全
    _ver=$(cat "$WARM_VER" 2>/dev/null)
    if [ "$_ver" != "CACHE_VER=$CACHE_VER" ] || [ ! -f "$WARM_INDEX" ] || [ ! -f "$WARM_OUT" ]; then
        rm -f "$WARM_DONE" 2>/dev/null
        warm_rebuild_bg
        echo "started rebuild"
        return 0
    fi

    # 对比新旧索引：hash+size 逐行比对（两者都已排序）
    if cmp -s "$WARM_INDEX" "$WARM_DIR/index.new"; then
        _lines=$(awk 'NF{n++} END{print n+0}' "$WARM_OUT")
        if [ "$_lines" -eq "$_total" ]; then
            # 完全命中：清理临时文件与锁，直接结束
            rm -f "$WARM_DIR/index.new" "$WARM_DIR/.base.$$" 2>/dev/null
            rm -rf "$WARM_LOCK" 2>/dev/null
            echo "already done"
        else
            # 索引一致但正文行数不符（脏数据/残缺）→ 全量重建，锁仍持有
            rm -f "$WARM_DONE" 2>/dev/null
            warm_rebuild_bg
            echo "started rebuild"
        fi
        return 0
    fi

    # 统计差异数：忽略两边共同行后的新增/删除总数
    _diff=$(diff "$WARM_INDEX" "$WARM_DIR/index.new" 2>/dev/null | grep -c '^[<>]')
    _thresh=$(( _total / 4 ))
    [ "$_thresh" -lt 20 ] && _thresh=20

    rm -f "$WARM_DONE" 2>/dev/null
    if [ "$_diff" -gt "$_thresh" ]; then
        warm_make_index "$WARM_DIR/index.new" "$WARM_DIR/.base.$$"
        warm_rebuild_bg
        echo "started rebuild"
    else
        warm_incremental_bg
        echo "started incremental"
    fi
}

# 返回预热进度与当前已解析内容（只输出 4 列完整行，避免半行）
cmd_syslist() {
    mkdir -p "$WARM_DIR" 2>/dev/null
    [ -f "$WARM_OUT" ] || : > "$WARM_OUT"

    _total=$(awk 'NF{n++} END{print n+0}' "$WARM_DIR/index.new" 2>/dev/null)
    [ -z "$_total" ] || [ "$_total" -eq 0 ] && \
        _total=$(ls -1 /system/etc/security/cacerts/*.0 /apex/com.android.conscrypt/cacerts/*.0 2>/dev/null \
            | awk -F/ '{n=$NF; if(!(n in s)){s[n]=1;c++}} END{print c+0}')
    _done=$(awk -F'\t' 'NF>=4{n++} END{print n+0}' "$WARM_OUT" 2>/dev/null)
    echo "PROGRESS=$_done/$_total"
    [ -f "$WARM_DONE" ] && echo "DONE=1" || echo "DONE=0"
    awk -F'\t' 'NF>=4 { print $1"\t"$2"\t"$3"\t"$4 }' "$WARM_OUT" 2>/dev/null
    echo "END"
}

cmd_meta() {
    [ -f "$1" ] || { echo "ERR not found"; return 1; }
    rm -rf "$T"; mkdir -p "$T"
    ccm_meta "$1" "$T/m" || { echo "ERR parse"; return 1; }
    echo "END"
}

cmd_toggle() {
    [ -n "$1" ] || { echo "ERR no hash"; return 1; }
    ccm_toggle "$1"
}

cmd_apply() {
    sh "$MODDIR/post-fs-data.sh" >/dev/null 2>&1
    echo "applied"
}

cmd_log() {
    [ -f "$LOG" ] || { echo "NO LOG"; return 0; }
    tail -n "${1:-60}" "$LOG"
    echo "END"
}

# 重启：$1 = soft | full
# 必须脱离当前进程，否则 WebUI 的 exec 桥会因系统停止而收不到回调/被中断
cmd_reboot() {
    _mode="$1"
    case "$_mode" in
        soft)
            # KernelSU 软重启：会重跑 post-fs-data，证书变更立即重建
            nohup sh -c 'sleep 1; /data/adb/ksud soft-reboot' >/dev/null 2>&1 &
            echo "soft reboot scheduled"
            ;;
        full)
            nohup sh -c 'sleep 1; /system/bin/reboot' >/dev/null 2>&1 &
            echo "full reboot scheduled"
            ;;
        *)
            echo "ERR mode (soft|full)"; return 1
            ;;
    esac
}

case "$1" in
    status) cmd_status ;;
    users)  cmd_users ;;
    system) cmd_system "$2" ;;
    sysmeta) cmd_sysmeta "$2" ;;
    warm)   cmd_warm ;;
    syslist) cmd_syslist ;;
    meta)   cmd_meta "$2" ;;
    toggle) cmd_toggle "$2" ;;
    apply)  cmd_apply ;;
    reboot) cmd_reboot "$2" ;;
    log)    cmd_log "$2" ;;
    *) echo "usage: cli.sh <status|users|system|sysmeta|warm|syslist|meta|toggle|apply|reboot soft|full|log>" ;;
esac
