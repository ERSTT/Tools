#!/bin/sh
set -u

NODES="
223.5.5.5
223.6.6.6
120.55.203.44
47.103.166.57
47.108.0.63
39.103.26.204
139.129.137.137
123.184.198.22
113.142.83.132
123.151.107.5
182.40.70.12
8.129.152.230
1.71.20.37
139.95.65.56
2400:3200::1
2400:3200:baba::1
"

TMP_RAW=$(mktemp 2>/dev/null || printf "/tmp/dns_bench_raw.%s" "$$")
TMP_NUM=$(mktemp 2>/dev/null || printf "/tmp/dns_bench_num.%s" "$$")
TMP_TXT=$(mktemp 2>/dev/null || printf "/tmp/dns_bench_txt.%s" "$$")

cleanup() {
  rm -f "$TMP_RAW" "$TMP_NUM" "$TMP_TXT"
}
trap cleanup EXIT INT TERM

now_ms() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
    return
  fi
  ms=$(date +%s%3N 2>/dev/null || true)
  case "$ms" in
    *[!0-9]*|"")
      printf "%s000\n" "$(date +%s)"
      ;;
    *)
      printf "%s\n" "$ms"
      ;;
  esac
}

calc_h3_support() {
  if command -v curl >/dev/null 2>&1 && curl --help all 2>/dev/null | grep -q -- "--http3-only"; then
    H3_SUPPORTED=1
  else
    H3_SUPPORTED=0
    printf "⚠️  提示: 当前系统自带的 curl 未编译 HTTP/3 支持，H3 列将显示“缺H3模块”。\n\n"
  fi
}

check_deps() {
  for cmd in curl ping awk; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      printf "❌ 缺少必要命令: %s\n" "$cmd" >&2
      exit 1
    fi
  done
}

run_test() {
  check_deps
  calc_h3_support

  total=$(printf "%s\n" "$NODES" | awk 'NF {c++} END {print c+0}')
  idx=0

  printf "⏳ 正在开始测试 %s 个 DNS 节点（单节点超时约 2~5s，请稍候）...\n" "$total"

  for ip in $NODES; do
    idx=$((idx + 1))
    # 实时反馈（终端支持 \r 原地刷新，管道/重定向时退化为换行）
    if [ -t 1 ]; then
      printf "\r[%d/%d] 正在测试节点: %-22s (Ping / DoH-H2 / DoH-H3 / DoT)..." "$idx" "$total" "$ip"
    else
      printf "[%d/%d] 正在测试节点: %s\n" "$idx" "$total" "$ip"
    fi

    # 1. Ping 延迟
    p=$(ping -c 3 -i 0.2 -W 1 "$ip" 2>/dev/null | awk -F'/' 'END {print ($5 != "" ? sprintf("%.1f", $5) : "超时")}')
    [ -z "$p" ] && p="超时"

    case "$ip" in
      *:*) url_ip="[$ip]" ;;
      *)   url_ip="$ip" ;;
    esac

    # 2. DoH (HTTP/2) 延迟
    h2_s=$(curl -g -s -o /dev/null -w "%{time_total}" --connect-timeout 2 -m 2 \
      -H "accept: application/dns-json" \
      "https://${url_ip}/dns-query?name=baidu.com&type=A" 2>/dev/null || true)
    if [ -n "$h2_s" ] && [ "$h2_s" != "0.000000" ] && [ "$h2_s" != "0" ]; then
      h2=$(awk -v t="$h2_s" 'BEGIN {printf "%.1f", t*1000}')
    else
      h2="不支持/超时"
    fi

    # 3. DoH (HTTP/3 / QUIC) 延迟
    if [ "$H3_SUPPORTED" -eq 1 ]; then
      h3_s=$(curl -g --http3-only -s -o /dev/null -w "%{time_total}" --connect-timeout 2 -m 2 \
        -H "accept: application/dns-json" \
        "https://${url_ip}/dns-query?name=baidu.com&type=A" 2>/dev/null || true)
      if [ -n "$h3_s" ] && [ "$h3_s" != "0.000000" ] && [ "$h3_s" != "0" ]; then
        h3=$(awk -v t="$h3_s" 'BEGIN {printf "%.1f", t*1000}')
      else
        h3="不支持/超时"
      fi
    else
      h3="缺H3模块"
    fi

    # 4. DoT (853端口) TLS 握手延迟
    if command -v openssl >/dev/null 2>&1; then
      t1=$(now_ms)
      if command -v timeout >/dev/null 2>&1; then
        tls_cmd="timeout 2 openssl s_client -connect ${url_ip}:853 -servername dns.alidns.com"
      else
        tls_cmd="openssl s_client -connect ${url_ip}:853 -servername dns.alidns.com"
      fi
      if sh -c "$tls_cmd" </dev/null >/dev/null 2>&1; then
        t2=$(now_ms)
        dot=$((t2 - t1))
        [ "$dot" -lt 0 ] 2>/dev/null && dot="0"
      else
        dot="不支持/超时"
      fi
    else
      dot="缺openssl"
    fi

    printf "%s\t%s\t%s\t%s\t%s\n" "$ip" "$p" "$h2" "$h3" "$dot" >> "$TMP_RAW"
  done

  [ -t 1 ] && printf "\r\033[K"
  printf "✅ 测试完成，正在按 DoH-H3 延迟排序...\n\n"

  # 按第 4 列 (DoH-H3) 数值升序；非数值放最后
  awk -F'\t' '{
    if ($4 ~ /^[0-9]+(\.[0-9]+)?$/) print $0 > "'"$TMP_NUM"'"
    else print $0 > "'"$TMP_TXT"'"
  }' "$TMP_RAW"

  printf "%-24s %-10s %-14s %-14s %-14s\n" "节点IP" "Ping(ms)" "DoH-H2(ms)" "DoH-H3(ms)" "DoT握手(ms)"
  printf "%-24s %-10s %-14s %-14s %-14s\n" "----------------------" "--------" "------------" "------------" "------------"

  if [ -s "$TMP_NUM" ]; then
    sort -t "$(printf '\t')" -k4,4n "$TMP_NUM" | awk -F'\t' '{printf "%-24s %-10s %-14s %-14s %-14s\n", $1, $2, $3, $4, $5}'
  fi
  if [ -s "$TMP_TXT" ]; then
    awk -F'\t' '{printf "%-24s %-10s %-14s %-14s %-14s\n", $1, $2, $3, $4, $5}' "$TMP_TXT"
  fi
}

run_test
