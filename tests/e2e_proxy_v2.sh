#!/usr/bin/env bash
# sigix の PROXY protocol v2 受付（Issue #9）の結合テスト。
# 前段（aegis-waf）の代わりに Python が PROXY v2 ヘッダー（TLS 1.3 の SSL TLV 付き）+ HTTP/1.1 を送り、ネイティブの sigix と上流（Python）で確かめる。
# 使い方: tests/e2e_proxy_v2.sh <sigix の実行ファイル>
# 前提: bash・python3・coreutils。
set -euo pipefail

BIN="${1:?usage: tests/e2e_proxy_v2.sh <sigix executable>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
PIDS=()
PASS=0

cleanup() {
  local p
  for p in "${PIDS[@]:-}"; do
    [ -n "$p" ] && { kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; }
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; for f in "$WORK"/server*.log; do [ -f "$f" ] && { echo "--- $f ---" >&2; cat "$f" >&2; }; done; exit 1; }
ok() { PASS=$((PASS + 1)); echo "ok: $*"; }
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }

mkdir -p "$WORK/www"
echo "root-index" > "$WORK/www/index.html"
PA="$(free_port)"
python3 "$HERE/fixtures/backend.py" "$PA" A & PIDS+=($!)
for _ in $(seq 1 50); do python3 -c "import socket,sys; socket.create_connection(('127.0.0.1',$PA),1).close()" 2>/dev/null && break; sleep 0.1; done

# PROXY v2 クライアント: client.py <port> <モード> <メソッド+経路>。応答の状態行（無ければ CLOSED）と本文を出力する。
cat > "$WORK/client.py" <<'PY'
import socket, struct, sys, time
port, mode, path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
SIG = b'\r\n\r\n\x00\r\nQUIT\n'
def tlvs(ssl=True):
    out = b'\x02' + struct.pack('>H', 11) + b'example.com'
    if ssl:
        sub = b'\x21' + struct.pack('>H', 7) + b'TLSv1.3'
        val = b'\x01' + b'\x00\x00\x00\x00' + sub
        out += b'\x20' + struct.pack('>H', len(val)) + val
    return out
def v4(src, ssl=True):
    addr = socket.inet_aton(src) + socket.inet_aton('10.0.0.2') + struct.pack('>HH', 40000, 443)
    body = addr + tlvs(ssl)
    return SIG + b'\x21\x11' + struct.pack('>H', len(body)) + body
def v6(src):
    addr = socket.inet_pton(socket.AF_INET6, src) + socket.inet_pton(socket.AF_INET6, '::2') + struct.pack('>HH', 40000, 443)
    body = addr + tlvs(True)
    return SIG + b'\x21\x21' + struct.pack('>H', len(body)) + body
req = ('GET %s HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n' % path).encode()
s = socket.create_connection(('127.0.0.1', port), 5)
s.settimeout(6)
if mode == 'v4':        data = v4('203.0.113.9') + req
elif mode == 'v4plain': data = v4('203.0.113.10', ssl=False) + req
elif mode == 'v6':      data = v6('2001:db8::1') + req
elif mode == 'local':   data = SIG + b'\x20\x00\x00\x00' + req
elif mode == 'unspec':  data = SIG + b'\x21\x00\x00\x00' + req
elif mode == 'none':    data = req
elif mode == 'badsig':  data = b'\r\n\r\n\x00\r\nQUIX\n' + b'\x21\x11\x00\x00' + req
elif mode == 'udp':     data = SIG + b'\x21\x12\x00\x0c' + b'\x00' * 12 + req
elif mode == 'v1':      data = b'PROXY TCP4 1.2.3.4 5.6.7.8 1 2\r\n' + req
elif mode == 'split':
    for b in v4('203.0.113.9') + req:
        s.sendall(bytes([b])); time.sleep(0.002)
    data = b''
elif mode == 'probe':   data = v4('203.0.113.9')[:0] + SIG + b'\x20\x00\x00\x00' + req
else: raise SystemExit('mode?')
if data:
    s.sendall(data)
buf = b''
try:
    while True:
        x = s.recv(65536)
        if not x: break
        buf += x
except Exception:
    pass
if not buf:
    print('CLOSED')
else:
    head, _, body = buf.partition(b'\r\n\r\n')
    print(head.split(b'\r\n')[0].decode())
    print(body.decode(errors='replace'))
PY

SERVER_PID=""
start_sigix() { # $1: ファイル名の接尾辞 $2: 設定 JSON（@SERVER@ をポートに置換）
  PSERVER="$(free_port)"
  printf '%s' "$2" | sed "s/@SERVER@/$PSERVER/g" > "$WORK/config$1.json"
  : > "$WORK/server$1.log"
  "$BIN" "[--config=$WORK/config$1.json]" >> "$WORK/server$1.log" 2>&1 &
  SERVER_PID=$!
  PIDS+=($SERVER_PID)
  local i
  for i in $(seq 1 50); do
    if [ "$(python3 "$WORK/client.py" "$PSERVER" probe / 2>/dev/null | head -1)" != "CLOSED" ] 2>/dev/null; then return 0; fi
    kill -0 "$SERVER_PID" 2>/dev/null || break
    sleep 0.2
  done
  fail "sigix を起動できなかった ($1)"
}
jfield() { printf '%s' "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"; }
body_of() { printf '%s\n' "$1" | tail -n +2; }
status_of() { printf '%s\n' "$1" | head -1; }

CONFIG='{"listen":"127.0.0.1:@SERVER@","proxy_protocol":true,"connect_timeout_ms":1000,"read_timeout_ms":1500,"routes":[
 {"prefix":"/api/","type":"proxy","backends":["127.0.0.1:'"$PA"'"]},
 {"prefix":"/","type":"static","root":"'"$WORK"'/www"}]}'
start_sigix "" "$CONFIG"
BASE_PORT="$PSERVER"

# 1. IPv4 + SSL TLV: 元の接続元と https が上流へ届く
r="$(python3 "$WORK/client.py" "$BASE_PORT" v4 /api/x)"
[ "$(status_of "$r")" = "HTTP/1.1 200 OK" ] || fail "v4: 200 でない: $r"
b="$(body_of "$r")"
[ "$(jfield "$b" 'd["headers"].get("x-forwarded-for")')" = "203.0.113.9" ] || fail "v4: X-Forwarded-For が元の接続元でない: $b"
[ "$(jfield "$b" 'd["headers"].get("x-forwarded-proto")')" = "https" ] || fail "v4: X-Forwarded-Proto が https でない: $b"
ok "PROXY v2（IPv4 + SSL TLV）: 元の接続元 203.0.113.9 と https を上流へ渡す"

# 2. SSL TLV なしなら http
r="$(python3 "$WORK/client.py" "$BASE_PORT" v4plain /api/x)"
b="$(body_of "$r")"
[ "$(jfield "$b" 'd["headers"].get("x-forwarded-for")')" = "203.0.113.10" ] || fail "v4plain: X-Forwarded-For: $b"
[ "$(jfield "$b" 'd["headers"].get("x-forwarded-proto")')" = "http" ] || fail "v4plain: X-Forwarded-Proto が http でない: $b"
ok "SSL TLV なしの PROXY v2: X-Forwarded-Proto は http"

# 3. IPv6
r="$(python3 "$WORK/client.py" "$BASE_PORT" v6 /api/x)"
b="$(body_of "$r")"
[ "$(jfield "$b" 'd["headers"].get("x-forwarded-for")')" = "2001:db8::1" ] || fail "v6: X-Forwarded-For: $b"
ok "PROXY v2（IPv6）: 元の接続元を標準形で渡す"

# 4. 静的配信も PROXY v2 の後ろで動く
r="$(python3 "$WORK/client.py" "$BASE_PORT" v4 /)"
[ "$(status_of "$r")" = "HTTP/1.1 200 OK" ] && [ "$(body_of "$r")" = "root-index" ] || fail "静的配信: $r"
ok "静的配信も PROXY v2 の後ろで動く"

# 5. ヘッダーを 1 バイトずつ送っても、ヘッダー + 要求を 1 回で送っても動く（読み過ぎない）
r="$(python3 "$WORK/client.py" "$BASE_PORT" split /api/x)"
[ "$(status_of "$r")" = "HTTP/1.1 200 OK" ] || fail "split: $r"
ok "ヘッダーが 1 バイトずつ届いても処理できる（ヘッダー + 要求の同時送信は 1〜4 で確認済み）"

# 6. LOCAL / UNSPEC は直前の接続元（127.0.0.1）のまま
for m in local unspec; do
  r="$(python3 "$WORK/client.py" "$BASE_PORT" $m /api/x)"
  b="$(body_of "$r")"
  [ "$(jfield "$b" 'd["headers"].get("x-forwarded-for")')" = "127.0.0.1" ] || fail "$m: $r"
  [ "$(jfield "$b" 'd["headers"].get("x-forwarded-proto")')" = "http" ] || fail "$m: proto: $r"
done
ok "LOCAL・UNSPEC は接続元を変えない（直前の接続元のまま・http）"

# 7. ヘッダーなし・署名違い・UDP・PROXY v1 は応答せず閉じる（fail-closed）
for m in none badsig udp v1; do
  r="$(python3 "$WORK/client.py" "$BASE_PORT" $m /)"
  [ "$(status_of "$r")" = "CLOSED" ] || fail "$m: 閉じられない: $r"
done
ok "PROXY v2 でない・不正・未対応（UDP・v1）の接続は、応答せず閉じる"

# 8. 直前の接続元が trusted_proxies に無ければ、正しいヘッダーでも閉じる（なりすまし防止）
CONFIG2='{"listen":"127.0.0.1:@SERVER@","proxy_protocol":true,"trusted_proxies":["10.9.9.9"],"routes":[{"prefix":"/","type":"static","root":"'"$WORK"'/www"}]}'
PSERVER="$(free_port)"
printf '%s' "$CONFIG2" | sed "s/@SERVER@/$PSERVER/g" > "$WORK/config2.json"
"$BIN" "[--config=$WORK/config2.json]" > "$WORK/server2.log" 2>&1 & PIDS+=($!)
sleep 1.5
r="$(python3 "$WORK/client.py" "$PSERVER" v4 /)"
[ "$(status_of "$r")" = "CLOSED" ] || fail "信頼しない接続元の PROXY v2 を受け付けた: $r"
ok "直前の接続元が trusted_proxies に無ければ、正しい PROXY v2 でも閉じる"

# 9. proxy_protocol 無効（既定）では、PROXY v2 ヘッダーは HTTP として不正（400 か切断）で、通常の HTTP は動く
CONFIG3='{"listen":"127.0.0.1:@SERVER@","routes":[{"prefix":"/","type":"static","root":"'"$WORK"'/www"}]}'
PSERVER="$(free_port)"
printf '%s' "$CONFIG3" | sed "s/@SERVER@/$PSERVER/g" > "$WORK/config3.json"
"$BIN" "[--config=$WORK/config3.json]" > "$WORK/server3.log" 2>&1 & PIDS+=($!)
sleep 1.5
r="$(python3 "$WORK/client.py" "$PSERVER" none /)"
[ "$(status_of "$r")" = "HTTP/1.1 200 OK" ] || fail "無効時に通常の HTTP が動かない: $r"
r="$(python3 "$WORK/client.py" "$PSERVER" v4 /)"
[ "$(status_of "$r")" != "HTTP/1.1 200 OK" ] || fail "無効なのに PROXY v2 を受け付けた: $r"
ok "proxy_protocol が無効（既定）なら、従来どおり素の HTTP だけ"

# 10. proxy_protocol の型が不正な設定は起動時に拒否する
printf '%s' '{"listen":"127.0.0.1:1","proxy_protocol":"yes","routes":[{"prefix":"/","type":"static","root":"'"$WORK"'/www"}]}' > "$WORK/bad.json"
out="$("$BIN" "[--config=$WORK/bad.json]" 2>&1 | tail -n 2 | tr '\n' ' ')"
case "$out" in *proxy_protocol*) ok "proxy_protocol が真偽値でなければ起動拒否" ;; *) fail "不正な proxy_protocol を拒否しない: $out" ;; esac

echo "e2e (proxy v2): $PASS 件すべて成功"
