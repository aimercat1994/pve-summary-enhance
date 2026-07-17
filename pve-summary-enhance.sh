#!/bin/bash
# PVE Summary Enhancement Script - GPU/SR-IOV/温度/频率/硬盘容量监控
# 用法: bash pve-summary-enhance.sh [install|remove]
# 作者: Hermes Agent for aimercat
# 日期: 2026-07-17

set -e

# ─── 配置 ───────────────────────────────────────────────
NODES_PM="/usr/share/perl5/PVE/API2/Nodes.pm"
PVEMANAGER_JS="/usr/share/pve-manager/js/pvemanagerlib.js"
PROXMOXLIB_JS="/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js"
GPU_SCRIPT="/usr/local/bin/gpu-info.sh"
MARKER="modbyshowtempfreq"

# ─── 颜色输出 ──────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[✓]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
err()   { echo -e "${RED}[✗]${NC} $*"; }

# ─── 检查环境 ──────────────────────────────────────────
check_env() {
    if [ "$(id -u)" -ne 0 ]; then
        err "请用 root 运行此脚本"
        exit 1
    fi
    if ! command -v pveversion &>/dev/null; then
        err "未检测到 PVE 环境"
        exit 1
    fi
    info "PVE 版本: $(pveversion | head -n1)"
}

# ─── 备份 ──────────────────────────────────────────────
backup_file() {
    local f="$1"
    local ts
    ts=$(date +%Y%m%d%H%M%S)
    if [ -f "$f" ]; then
        cp "$f" "${f}.bak.${ts}"
        info "已备份 $f"
    fi
}

# ─── 安装依赖 ──────────────────────────────────────────
install_deps() {
    info "安装依赖包..."
    apt-get update -qq
    local packages=(lm-sensors nvme-cli sysstat linux-cpupower hdparm smartmontools)
    apt-get install -y -qq "${packages[@]}" 2>/dev/null || true
    chmod +s /usr/sbin/nvme 2>/dev/null || true
    chmod +s /usr/sbin/smartctl 2>/dev/null || true
    chmod +s /usr/sbin/linux-cpupower 2>/dev/null || true
    chmod +s /usr/sbin/turbostat 2>/dev/null || true
    modprobe msr 2>/dev/null || true
    echo msr > /etc/modules-load.d/turbostat-msr.conf 2>/dev/null || true
    info "依赖安装完成"
}

# ─── 创建 GPU 信息采集脚本 ──────────────────────────────
create_gpu_script() {
    info "创建 GPU 信息采集脚本: $GPU_SCRIPT"
    cat > "$GPU_SCRIPT" << 'GPU_SCRIPT_EOF'
#!/bin/bash
# GPU info collector for PVE summary (SR-IOV + passthrough VM lookup)
first=1
printf '['
lspci -D 2>/dev/null | grep -iE 'VGA|3D|Display' | while read line; do
    bus=$(echo "$line" | cut -d' ' -f1)
    func=$(echo "$bus" | grep -oP '\.\K[0-9a-f]+$')
    # Intel GPU: only show PF (func=0), skip VFs
    if echo "$line" | grep -qiE 'intel|iris|uhd' && [ "$func" != "0" ]; then
        continue
    fi
    name=$(echo "$line" | sed 's/^[^ ]* //' | sed 's/ (rev [^)]*)//')
    driver=$(lspci -k -s "$bus" 2>/dev/null | grep 'Kernel driver in use' | awk -F': ' '{print $2}')
    [ -z "$driver" ] && driver="none"
    if echo "$name" | grep -qi nvidia; then gputype="nvidia"
    elif echo "$name" | grep -qiE 'intel|iris|uhd'; then gputype="intel"
    else gputype="other"; fi
    if [ "$driver" = "vfio-pci" ]; then status="passthrough"
    elif [ "$driver" != "none" ]; then status="active"
    else status="unused"; fi
    freq_cur=""; freq_max=""
    if [ "$gputype" = "intel" ] && [ "$status" = "active" ]; then
        for card in /sys/class/drm/card*/; do
            if [ -f "${card}gt_cur_freq_mhz" ]; then
                freq_cur=$(cat ${card}gt_cur_freq_mhz 2>/dev/null)
                freq_max=$(cat ${card}gt_max_freq_mhz 2>/dev/null)
                break
            fi
        done
    fi
    # Passthrough GPU -> find VM
    passthrough_vm=""
    if [ "$status" = "passthrough" ]; then
        bus_dbd=$(echo "$bus" | sed 's/\.[0-9a-f]*$//')
        for conf in /etc/pve/qemu-server/*.conf; do
            [ -f "$conf" ] || continue
            vmid=$(basename "$conf" .conf)
            if grep -qE "hostpci[0-9]+:.*${bus_dbd}" "$conf" 2>/dev/null; then
                vmname=$(grep '^name:' "$conf" 2>/dev/null | awk '{print $2}')
                [ -z "$vmname" ] && vmname="VM${vmid}"
                [ -n "$passthrough_vm" ] && passthrough_vm="${passthrough_vm},"
                passthrough_vm="${passthrough_vm}${vmname}(${vmid})"
            fi
        done
    fi
    # SR-IOV info for Intel
    sriov_info=""
    if [ "$gputype" = "intel" ]; then
        sriov_path="/sys/bus/pci/devices/${bus}/sriov_numvfs"
        if [ -f "$sriov_path" ]; then
            numvfs=$(cat $sriov_path 2>/dev/null)
            totalvfs=$(cat /sys/bus/pci/devices/${bus}/sriov_totalvfs 2>/dev/null)
            if [ "$numvfs" -gt 0 ] 2>/dev/null; then
                pf_prefix=$(echo "$bus" | sed 's/\.[0-9a-f]*$//')
                vf_passthrough=0; vf_host=0
                for vfbus in $(lspci -D 2>/dev/null | grep -E "${pf_prefix}\.[1-9a-f]" | awk '{print $1}'); do
                    vfdrv=$(lspci -k -s "$vfbus" 2>/dev/null | grep 'Kernel driver in use' | awk -F': ' '{print $2}')
                    if [ "$vfdrv" = "vfio-pci" ]; then vf_passthrough=$((vf_passthrough + 1))
                    else vf_host=$((vf_host + 1)); fi
                done
                vm_list=""
                for conf in /etc/pve/qemu-server/*.conf; do
                    [ -f "$conf" ] || continue
                    vmid=$(basename "$conf" .conf)
                    matched_vfs=""
                    while IFS= read -r hpci_line; do
                        vf_pci=$(echo "$hpci_line" | grep -oP '[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]+')
                        if [ -n "$vf_pci" ]; then
                            vf_short=$(echo "$vf_pci" | sed 's/^[0-9a-f]*:[0-9a-f]*://')
                            [ -n "$matched_vfs" ] && matched_vfs="${matched_vfs}+"
                            matched_vfs="${matched_vfs}${vf_short}"
                        fi
                    done < <(grep -E "hostpci[0-9]+:.*${pf_prefix}\.[1-9]" "$conf" 2>/dev/null)
                    if [ -n "$matched_vfs" ]; then
                        vmname=$(grep '^name:' "$conf" 2>/dev/null | awk '{print $2}')
                        [ -z "$vmname" ] && vmname="VM${vmid}"
                        [ -n "$vm_list" ] && vm_list="${vm_list},"
                        vm_list="${vm_list}${vmname}(${vmid})[${matched_vfs}]"
                    fi
                done
                sriov_info="sriov:${numvfs}/${totalvfs}:${vf_passthrough}:${vf_host}:${vm_list}"
            fi
        fi
    fi
    if [ $first -eq 0 ]; then printf ','; fi
    first=0
    printf '{"name":"%s","driver":"%s","type":"%s","status":"%s","freq_cur":"%s","freq_max":"%s","sriov":"%s","pt_vm":"%s"}' \
        "$name" "$driver" "$gputype" "$status" "$freq_cur" "$freq_max" "$sriov_info" "$passthrough_vm"
done
printf ']'
GPU_SCRIPT_EOF
    chmod +x "$GPU_SCRIPT"
    info "GPU 脚本已创建"
}

# ─── 修改 Nodes.pm (后端变量) ───────────────────────────
patch_nodes_pm() {
    info "修改 Nodes.pm 添加后端变量..."
    backup_file "$NODES_PM"

    # 检查是否已打过补丁
    if grep -q "$MARKER" "$NODES_PM" 2>/dev/null; then
        warn "Nodes.pm 已包含 $MARKER 标记，跳过"
        return
    fi

    # 在 PVE::pvecfg::version_text 之后插入
    local ln
    ln=$(expr $(sed -n -e '/PVE::pvecfg::version_text/=' "$NODES_PM") + 1)
    if [ -z "$ln" ] || [ "$ln" -lt 2 ]; then
        err "找不到 PVE::pvecfg::version_text，请检查 Nodes.pm"
        return 1
    fi

    local tmpf
    tmpf=$(mktemp)
    cat > "$tmpf" << 'NODES_PATCH_EOF'
#modbyshowtempfreq
        $res->{thermalstate} = `sensors -A`;
        $res->{cpuFreq} = `
            goverf=/sys/devices/system/cpu/cpufreq/policy0/scaling_governor
            maxf=/sys/devices/system/cpu/cpufreq/policy0/cpuinfo_max_freq
            minf=/sys/devices/system/cpu/cpufreq/policy0/cpuinfo_min_freq
            cat /proc/cpuinfo | grep -i "cpu mhz"
            echo -n 'gov:'
            [ -f $goverf ] && cat $goverf || echo none
            echo -n 'min:'
            [ -f $minf ] && cat $minf || echo none
            echo -n 'max:'
            [ -f $maxf ] && cat $maxf || echo none
            echo -n 'pkgwatt:'
            [ -e /usr/sbin/turbostat ] && turbostat --quiet --cpu package --show "PkgWatt" -S sleep 0.25 2>&1 | tail -n1
        `;
NODES_PATCH_EOF

    # 动态添加 NVME 硬盘变量
    for nvme in /dev/nvme[0-9]; do
        [ -b "$nvme" ] || continue
        echo "        \$res->{nvme$(echo $nvme | grep -o '[0-9]\+$')} = \`smartctl $nvme -a -j\`;" >> "$tmpf"
    done

    # 动态添加 SATA 硬盘变量
    for sd in /dev/sd[a-z]; do
        [ -b "$sd" ] || continue
        local sdsn hddisk sdcr
        sdsn=$(basename $sd)
        sdcr="/sys/block/$sdsn/queue/rotational"
        [ -f "$sdcr" ] || continue
        if [ "$(cat $sdcr)" = "0" ]; then hddisk=false; else hddisk=true; fi
        cat >> "$tmpf" << SD_EOF
        \$res->{sd$(echo $sd | grep -o '[a-z]\+$')} = \`
            if [ -b $sd ]; then
                if $hddisk && ! smartctl -i $sd | grep -q "Transport protocol:.*SAS" && hdparm -C $sd 2>/dev/null | grep -iq 'standby'; then
                    echo '{"standy": true}'
                fi
                smartctl $sd -a -j
            else
                echo '{}'
            fi
        \`;
SD_EOF
    done

    # 添加 GPU 信息变量
    echo '        $res->{gpuinfo} = `/usr/local/bin/gpu-info.sh`;' >> "$tmpf"

    sed -i "${ln}r $tmpf" "$NODES_PM"
    rm "$tmpf"
    info "Nodes.pm 修改完成"
}

# ─── 修改 pvemanagerlib.js (前端渲染器) ────────────────
patch_pvemanager_js() {
    info "修改 pvemanagerlib.js 添加前端渲染器..."
    backup_file "$PVEMANAGER_JS"

    # 检查是否已打过补丁
    if grep -q "itemId: 'cpumhz'" "$PVEMANAGER_JS" 2>/dev/null; then
        warn "pvemanagerlib.js 已包含 cpumhz 项，跳过"
        return
    fi

    # 找到插入点: pveversion 附近的 }, 后面
    local ln
    ln=$(sed -n '/pveversion/,+10{/},/{=;q}}' "$PVEMANAGER_JS")
    if [ -z "$ln" ] || [ "$ln" -lt 2 ]; then
        err "找不到 pveversion 插入点"
        return 1
    fi

    local tmpf
    tmpf=$(mktemp)
    cat > "$tmpf" << 'JS_PATCH_EOF'
          itemId: 'cpumhz',
          colspan: 2,
          printBar: false,
          title: gettext('CPU频率(GHz)'),
          textField: 'cpuFreq',
          renderer:function(v){
              var m = v.match(/(?<=^cpu[^\d]+)\d+/img);
              if (!m || m.length === 0) { return '无法获取CPU频率信息'; }
              var freqs = m.map(function(e){ return parseFloat((e / 1000).toFixed(1)); });
              var avgFreq = (freqs.reduce(function(a,b){return a+b;},0) / freqs.length).toFixed(1);
              var minFreq = Math.min.apply(null,freqs).toFixed(1);
              var maxFreq = Math.max.apply(null,freqs).toFixed(1);
              var coreCount = freqs.length;
              var sysMin = v.match(/(?<=^min:).+/im)[0];
              if (sysMin !== 'none') { sysMin = (sysMin / 1000000).toFixed(1); }
              var sysMax = v.match(/(?<=^max:).+/im)[0];
              if (sysMax !== 'none') { sysMax = (sysMax / 1000000).toFixed(1); }
              var gov = v.match(/(?<=^gov:).+/im)[0].toUpperCase();
              var watt = v.match(/(?<=^pkgwatt:)[\d.]+$/im);
              watt = watt ? " | 功耗: " + (watt[0]/1).toFixed(1) + 'W' : '';
              return coreCount + '核心 平均: ' + avgFreq + ' GHz (当前: ' + minFreq + '~' + maxFreq + ') | 范围: ' + sysMin + '~' + sysMax + ' GHz' + watt + ' | 调速器: ' + gov;
          }
    },

    {
          itemId: 'thermal',
          colspan: 2,
          printBar: false,
          title: gettext('CPU温度'),
          textField: 'thermalstate',
          renderer:function(val){
              function colorizeTemp(temp) {
                  var tempNum = Number(temp);
                  if (Number.isNaN(tempNum)) { return temp + '\u00B0C'; }
                  if (tempNum < 60) { return '<span style="color: #27ae60; font-weight: 600;">' + tempNum.toFixed(0) + '\u00B0C</span>'; }
                  if (tempNum < 80) { return '<span style="color: #f39c12; font-weight: 600;">' + tempNum.toFixed(0) + '\u00B0C</span>'; }
                  return '<span style="color: #e74c3c; font-weight: 600;">' + tempNum.toFixed(0) + '\u00B0C</span>';
              }
              var b = val.trim().split(/\s+(?=^\w+-)/m).sort();
              var cpuResults = [];
              var cpuSensorRegex = /(CORETEMP|K10TEMP|ZENPOWER|ZENPOWER3|K8TEMP|FAM15H|ZENPROBE)/i;
              var amdLabelRegex = /\bT(CTL|DIE|CCD|CCD\d+|Sx|LOOP)\b/i;
              b.forEach(function(v){
                  var name = v.match(/^[^-]+/);
                  if (!name) return;
                  name = name[0].toUpperCase();
                  var temps = v.match(/(?<=:\s+)[+-][\d.]+(?=.?\u00B0C)/g);
                  if (!temps) return;
                  temps = temps.map(function(t){ return parseFloat(t); });
                  var isCpuSensor = cpuSensorRegex.test(name) || amdLabelRegex.test(v);
                  if (isCpuSensor) {
                      var packageTemp = temps[0];
                      if (temps.length > 1) {
                          var coreTemps = temps.slice(1);
                          var avgCore = coreTemps.reduce(function(a,b){return a+b;},0) / coreTemps.length;
                          var maxCore = Math.max.apply(null,coreTemps);
                          var minCore = Math.min.apply(null,coreTemps);
                          cpuResults.push('封装: ' + colorizeTemp(packageTemp) + ' | 核心: 平均 ' + colorizeTemp(avgCore) + ' (' + colorizeTemp(minCore) + '~' + colorizeTemp(maxCore) + ')');
                      } else {
                          cpuResults.push('封装: ' + colorizeTemp(packageTemp));
                      }
                  }
              });
              if (cpuResults.length === 0) { return '未获取到CPU温度信息'; }
              if (cpuResults.length > 1) {
                  return cpuResults.map(function(temp,idx){ return 'CPU' + idx + ': ' + temp; }).join(' | ');
              }
              return cpuResults[0];
          }
    },

    {
          itemId: 'gpuinfo',
          colspan: 2,
          printBar: false,
          title: gettext('GPU'),
          textField: 'gpuinfo',
          renderer: function(val) {
              try {
                  var gpus = JSON.parse(val);
                  if (!gpus || gpus.length === 0) {
                      return '<span style="color: #888;">\u672a\u68c0\u6d4b\u5230 GPU</span>';
                  }
                  return gpus.map(function(g) {
                      var name = g.name;
                      name = name.replace(/^VGA compatible controller: /, '');
                      name = name.replace(/^Display controller: /, '');
                      if (g.status === 'passthrough') {
                          var ptText = g.pt_vm && g.pt_vm.length > 0
                              ? '<span style="color: #f39c12;">\u5df2\u76f4\u901a ' + g.pt_vm + '</span>'
                              : '<span style="color: #f39c12;">(\u5df2\u76f4\u901a)</span>';
                          return name + ' ' + ptText;
                      }
                      var parts = [name];
                      if (g.freq_cur && g.freq_max) {
                          var cur = (parseInt(g.freq_cur) / 1000).toFixed(2);
                          var max = (parseInt(g.freq_max) / 1000).toFixed(2);
                          var pct = Math.round(parseInt(g.freq_cur) / parseInt(g.freq_max) * 100);
                          var color = pct > 70 ? '#e74c3c' : (pct > 30 ? '#f39c12' : '#27ae60');
                          parts.push('<span style="color: ' + color + ';">' + cur + '/' + max + ' GHz (' + pct + '%)</span>');
                      }
                      if (g.sriov && g.sriov.length > 0) {
                          var s = g.sriov.split(':');
                          if (s.length >= 4) {
                              var total = s[1];
                              var pt = parseInt(s[2]);
                              var host = parseInt(s[3]);
                              var vmList = s.length >= 5 ? s.slice(4).join(':') : '';
                              var sp = ['SR-IOV ' + total + ' VF'];
                              if (pt > 0) {
                                  var ptext = pt + ' \u76f4\u901a';
                                  if (vmList.length > 0) {
                                      var vmParts = vmList.split(',').map(function(v) {
                                          var m = v.match(/^(.+)\(([0-9]+)\)\[(.+)\]$/);
                                          if (m) {
                                              return '<span style="color: #f39c12;">' + m[1] + '(' + m[2] + ') ' + m[3] + '</span>';
                                          }
                                          return '<span style="color: #f39c12;">' + v + '</span>';
                                      });
                                      ptext += ': ' + vmParts.join(', ');
                                  }
                                  sp.push(ptext);
                              }
                              if (host > 0) {
                                  sp.push('<span style="color: #27ae60;">' + host + ' \u5bbf\u4e3b\u673a</span>');
                              }
                              parts.push(sp.join(' '));
                          }
                      }
                      return parts.join(' | ');
                  }).join('<br>');
              } catch(e) {
                  return '<span style="color: #888;">GPU \u4fe1\u606f\u89e3\u6790\u5931\u8d25</span>';
              }
          }
    },

JS_PATCH_EOF

    # 动态添加 NVME 渲染器
    local nvi=0
    for nvme in /dev/nvme[0-9]; do
        [ -b "$nvme" ] || continue
        cat >> "$tmpf" << NVME_EOF
    {
          itemId: 'nvme${nvi}0',
          colspan: 2,
          printBar: false,
          title: gettext('NVME${nvi}'),
          textField: 'nvme${nvi}',
          renderer: function(val) {
              function colorizeTemp(temp) {
                  var t = Number(temp);
                  if (Number.isNaN(t)) return temp + '\u00B0C';
                  if (t < 50) return '<span style="color:#27ae60;font-weight:600;">' + t + '\u00B0C</span>';
                  if (t < 70) return '<span style="color:#f39c12;font-weight:600;">' + t + '\u00B0C</span>';
                  return '<span style="color:#e74c3c;font-weight:600;">' + t + '\u00B0C</span>';
              }
              function colorizeHealth(p) {
                  var h = Number(p);
                  if (Number.isNaN(h)) return p + '%';
                  if (h >= 80) return '<span style="color:#27ae60;font-weight:600;">' + h + '%</span>';
                  if (h >= 50) return '<span style="color:#f39c12;font-weight:600;">' + h + '%</span>';
                  return '<span style="color:#e74c3c;font-weight:600;">' + h + '%</span>';
              }
              try {
                  var v = JSON.parse(val);
                  if (Object.keys(v).length === 0) return '<span style="color:#888;">\u672a\u68c0\u6d4b\u5230 NVME\uff08\u53ef\u80fd\u5df2\u76f4\u901a\u6216\u79fb\u9664\uff09</span>';
                  var model = v.model_name;
                  if (!model) return '<span style="color:#f39c12;">NVME \u4fe1\u606f\u4e0d\u5b8c\u6574</span>';
                  // 硬盘容量
                  var capB = v.user_capacity && v.user_capacity.bytes;
                  var capStr = capB ? (capB >= 1e12 ? (capB/1e12).toFixed(1) + ' TB' : (capB/1e9).toFixed(0) + ' GB') : '';
                  var parts = capStr ? [model + ' <span style="color:#4fc3f7;">(' + capStr + ')</span>'] : [model];
                  var hasData = false;
                  if (v.temperature && v.temperature.current !== undefined) { parts.push('\u6e29\u5ea6: ' + colorizeTemp(v.temperature.current)); hasData = true; }
                  var log = v.nvme_smart_health_information_log;
                  if (log) {
                      if (log.percentage_used !== undefined) {
                          var hl = 100 - log.percentage_used;
                          var h = '\u5065\u5eb7: ' + colorizeHealth(hl);
                          if (log.media_errors !== undefined && log.media_errors > 0) h += ' <span style="color:#e74c3c;">(0E: ' + log.media_errors + ')</span>';
                          parts.push(h); hasData = true;
                      }
                      if (log.unsafe_shutdowns !== undefined) {
                          var sc = Number(log.unsafe_shutdowns) > 0 ? '#e74c3c' : '#27ae60';
                          parts.push('\u5f02\u5e38\u65ad\u7535: <span style="color:' + sc + ';font-weight:600;">' + log.unsafe_shutdowns + '</span>');
                          hasData = true;
                      }
                      if (log.data_units_read && log.data_units_written) {
                          parts.push('\u8bfb\u5199: ' + (log.data_units_read/1956882).toFixed(1) + 'T / ' + (log.data_units_written/1956882).toFixed(1) + 'T');
                          hasData = true;
                      }
                  }
                  if (v.power_on_time && v.power_on_time.hours !== undefined) {
                      var pot = '\u901a\u7535: ' + v.power_on_time.hours + '\u65f6';
                      if (v.power_cycle_count) pot += ' (\u6b21: ' + v.power_cycle_count + ')';
                      parts.push(pot); hasData = true;
                  }
                  if (v.smart_status && v.smart_status.passed !== undefined) {
                      parts.push('SMART: ' + (v.smart_status.passed ? '<span style="color:#27ae60;">\u6b63\u5e38</span>' : '<span style="color:#e74c3c;">\u8b66\u544a!</span>'));
                      hasData = true;
                  }
                  if (!hasData) return model + ' <span style="color:#888;">| \u65e0\u6cd5\u83b7\u53d6\u8be6\u7ec6\u4fe1\u606f</span>';
                  return parts.join(' | ');
              } catch(e) { return '<span style="color:#888;">\u65e0\u6cd5\u89e3\u6790 NVME \u4fe1\u606f</span>'; }
          }
    },
NVME_EOF
        nvi=$((nvi + 1))
    done

    # 动态添加 SATA 渲染器
    local sdi=0
    for sd in /dev/sd[a-z]; do
        [ -b "$sd" ] || continue
        local sdsn sdcr sdtype
        sdsn=$(basename $sd)
        sdcr="/sys/block/$sdsn/queue/rotational"
        [ -f "$sdcr" ] || continue
        if [ "$(cat $sdcr)" = "0" ]; then sdtype="固态硬盘${sdi}"; else sdtype="机械硬盘${sdi}"; fi
        cat >> "$tmpf" << SD_JS_EOF
    {
          itemId: 'sd${sdi}0',
          colspan: 2,
          printBar: false,
          title: gettext('${sdtype}'),
          textField: 'sd${sdi}',
          renderer: function(val) {
              function colorizeTemp(t) {
                  var n = Number(t);
                  if (Number.isNaN(n)) return t + '\u00B0C';
                  if (n < 40) return '<span style="color:#27ae60;font-weight:600;">' + n + '\u00B0C</span>';
                  if (n < 50) return '<span style="color:#f39c12;font-weight:600;">' + n + '\u00B0C</span>';
                  return '<span style="color:#e74c3c;font-weight:600;">' + n + '\u00B0C</span>';
              }
              function findAtaSmartRawValue(table, ids) {
                  if (!Array.isArray(table)) return null;
                  var found = table.find(function(item){ return ids.includes(item && item.id); });
                  if (!found || !found.raw) return null;
                  return found.raw.str || found.raw.val || null;
              }
              try {
                  var v = JSON.parse(val);
                  if (v.standy === true) return '<span style="color:#27ae60;">\u786c\u76d8\u4f11\u7720\u4e2d</span>';
                  if (Object.keys(v).length === 0) return '<span style="color:#888;">\u672a\u68c0\u6d4b\u5230\u786c\u76d8</span>';
                  var model = v.model_name;
                  if (!model) return '<span style="color:#f39c12;">\u786c\u76d8\u4fe1\u606f\u4e0d\u5b8c\u6574</span>';
                  var capB = v.user_capacity && v.user_capacity.bytes;
                  var capStr = capB ? (capB >= 1e12 ? (capB/1e12).toFixed(1) + ' TB' : (capB/1e9).toFixed(0) + ' GB') : '';
                  var parts = capStr ? [model + ' <span style="color:#4fc3f7;">(' + capStr + ')</span>'] : [model];
                  if (v.temperature && v.temperature.current !== undefined) parts.push('\u6e29\u5ea6: ' + colorizeTemp(v.temperature.current));
                  if (v.power_on_time && v.power_on_time.hours !== undefined) {
                      var pot = '\u901a\u7535: ' + v.power_on_time.hours + '\u65f6';
                      if (v.power_cycle_count) pot += ',\u6b21: ' + v.power_cycle_count;
                      parts.push(pot);
                  }
                  if (v.smart_status && v.smart_status.passed !== undefined) {
                      parts.push('SMART: ' + (v.smart_status.passed ? '<span style="color:#27ae60;">\u6b63\u5e38</span>' : '<span style="color:#e74c3c;">\u8b66\u544a!</span>'));
                  }
                  var us = findAtaSmartRawValue(v.ata_smart_attributes && v.ata_smart_attributes.table, [174, 192]);
                  if (us !== null && us !== undefined && us !== '') {
                      var sc = String(us).trim();
                      parts.push('\u5f02\u5e38\u65ad\u7535: <span style="color:' + (Number(sc) > 0 ? '#e74c3c' : '#27ae60') + ';font-weight:600;">' + sc + '</span>');
                  }
                  return parts.join(' | ');
              } catch(e) { return '<span style="color:#888;">\u65e0\u6cd5\u83b7\u53d6\u786c\u76d8\u4fe1\u606f</span>'; }
          }
    },
SD_JS_EOF
        sdi=$((sdi + 1))
    done

    sed -i "${ln}r $tmpf" "$PVEMANAGER_JS"
    rm "$tmpf"

    # 调整页面高度 (每项 28px)
    local addRs=$((2 + nvi + sdi + 1))  # +1 for GPU
    local addHei=$((28 * addRs))
    local wph
    wph=$(sed -n -E '/widget\.pveNodeStatus/,+4{/height:/{s/[^0-9]*([0-9]+).*/\1/p;q}}' "$PVEMANAGER_JS")
    if [ -n "$wph" ]; then
        sed -i -E "/widget\.pveNodeStatus/,+4{/height:/{s#[0-9]+#$((wph + addHei))#}}" "$PVEMANAGER_JS"
        info "页面高度: ${wph} -> $((wph + addHei))px (+${addRs}项)"
    fi

    info "pvemanagerlib.js 修改完成 (NVME: ${nvi}, SATA: ${sdi})"
}

# ─── 移除补丁 (还原) ───────────────────────────────────
remove_patch() {
    warn "即将还原 PVE Web UI..."

    # 找最新的备份文件
    local f
    for f in "$NODES_PM" "$PVEMANAGER_JS" "$PROXMOXLIB_JS"; do
        local latest
        latest=$(ls -t "${f}.bak."* 2>/dev/null | head -1)
        if [ -n "$latest" ]; then
            cp "$latest" "$f"
            info "已还原 $f (从 $latest)"
        fi
    done

    rm -f "$GPU_SCRIPT"
    info "已删除 $GPU_SCRIPT"

    systemctl restart pveproxy
    info "pveproxy 已重启，请 Shift+F5 刷新浏览器"
}

# ─── 主流程 ────────────────────────────────────────────
main() {
    local action="${1:-install}"

    echo ""
    echo "╔══════════════════════════════════════════════╗"
    echo "║   PVE Summary Enhancement Script v1.0       ║"
    echo "║   GPU/SR-IOV/温度/频率/硬盘容量监控          ║"
    echo "╚══════════════════════════════════════════════╝"
    echo ""

    check_env

    case "$action" in
        install)
            info "开始安装..."
            install_deps
            create_gpu_script
            patch_nodes_pm
            patch_pvemanager_js
            systemctl restart pveproxy
            echo ""
            info "========================================="
            info "安装完成！请 Shift+F5 刷新浏览器缓存"
            info "========================================="
            info "还原命令: bash $0 remove"
            ;;
        remove)
            remove_patch
            ;;
        *)
            echo "用法: bash $0 [install|remove]"
            exit 1
            ;;
    esac
}

main "$@"
