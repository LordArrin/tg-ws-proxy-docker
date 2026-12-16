ARG ALPINE_VERSION=3.25
ARG IMAGE_VERSION=1.15.1

ARG PYTHON_VERSION=3.15.3
ARG OPENSSL_VERSION=4.1.1
ARG ZLIB_NG_VERSION=2.3.3
ARG LIBFFI_VERSION=3.8.3
ARG XZ_VERSION=5.8.5
ARG BZIP2_VERSION=1.0.8
ARG TINI_VERSION=0.19.0

ARG X86_MARCH=x86-64
ARG X86_MTUNE=generic
ARG X86_CFI_FLAGS="-fcf-protection=full"
ARG ARM_MARCH=armv8-a
ARG ARM_MTUNE=generic
ARG ARM_CFI_FLAGS="-mbranch-protection=standard"

ARG BUILD_JOBS=0
ARG ENABLE_LTO=ON
ARG ENABLE_PGO=ON
ARG ENABLE_TAIL_CALL=OFF
ARG CRYPTOGRAPHY_FROM_SOURCE=ON

FROM alpine:${ALPINE_VERSION} AS builder

ARG PYTHON_VERSION OPENSSL_VERSION ZLIB_NG_VERSION LIBFFI_VERSION XZ_VERSION BZIP2_VERSION TINI_VERSION
ARG X86_MARCH X86_MTUNE X86_CFI_FLAGS ARM_MARCH ARM_MTUNE ARM_CFI_FLAGS
ARG BUILD_JOBS ENABLE_LTO ENABLE_PGO ENABLE_TAIL_CALL CRYPTOGRAPHY_FROM_SOURCE

SHELL ["/bin/ash", "-euo", "pipefail", "-c"]
WORKDIR /tmp

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_ROOT_USER_ACTION=ignore \
    PYTHONDONTWRITEBYTECODE=1

RUN apk update && apk upgrade --no-cache && \
    apk add --no-cache \
        build-base linux-headers fortify-headers \
        cmake perl pkgconf mold file wget ca-certificates \
        rust cargo && \
    update-ca-certificates

# CPython needs -fwrapv; -ftrapv and -fno-math-errno would break it.
# OPT_LDFLAGS_BASE carries no -pie/-z,defs: those must not reach module links.
RUN <<'SCRIPT'
set -eu
if [ "$BUILD_JOBS" = "0" ]; then NB_PROC="$(nproc)"; else NB_PROC="$BUILD_JOBS"; fi
if [ "$ENABLE_LTO" = "ON" ]; then LTO_FLAG="-flto=$NB_PROC"; PY_LTO="--with-lto"; else LTO_FLAG=""; PY_LTO=""; fi
if [ "$ENABLE_PGO" = "ON" ]; then PY_PGO="--enable-optimizations"; else PY_PGO=""; fi
if [ "$ENABLE_TAIL_CALL" = "ON" ]; then PY_TAILCALL="--with-tail-call-interp=yes"; else PY_TAILCALL=""; fi

case "$(uname -m)" in
    x86_64)  MARCH="$X86_MARCH"; MTUNE="$X86_MTUNE"; CFI_FLAGS="$X86_CFI_FLAGS" ;;
    aarch64) MARCH="$ARM_MARCH"; MTUNE="$ARM_MTUNE"; CFI_FLAGS="$ARM_CFI_FLAGS" ;;
    *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;;
esac

HARDENING_CFLAGS="-fstack-protector-strong -fstack-clash-protection --param=ssp-buffer-size=4 \
-Wp,-U_FORTIFY_SOURCE,-D_FORTIFY_SOURCE=3 -Wformat -Werror=format-security ${CFI_FLAGS} \
-fno-plt -fno-semantic-interposition -ftrivial-auto-var-init=zero -fzero-call-used-regs=used-gpr \
-fno-delete-null-pointer-checks -fipa-pta -fomit-frame-pointer -fwrapv"

# Compute PY_MAJMIN (e.g., "3.15" from "3.15.3") for path parameterization
PY_MAJMIN="${PYTHON_VERSION%.*}"

cat > /tmp/env.sh <<EOF
export PYTHON_VERSION='$PYTHON_VERSION'
export PY_MAJMIN='$PY_MAJMIN'
export NB_PROC='$NB_PROC'
export LTO_FLAG='$LTO_FLAG' PY_LTO='$PY_LTO' PY_PGO='$PY_PGO' PY_TAILCALL='$PY_TAILCALL'
export MARCH='$MARCH' MTUNE='$MTUNE' CFI_FLAGS='$CFI_FLAGS'
export HARDENING_CFLAGS='$HARDENING_CFLAGS'
export OPT_CFLAGS='-O3 -march=$MARCH -mtune=$MTUNE -pipe -g0 $LTO_FLAG $HARDENING_CFLAGS'
export OPT_CFLAGS_NOLTO='-O3 -march=$MARCH -mtune=$MTUNE -pipe -g0 $HARDENING_CFLAGS'
export OPT_LDFLAGS='-Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack -Wl,-z,defs -Wl,--build-id=sha1 -Wl,--as-needed $CFI_FLAGS $LTO_FLAG'
export OPT_LDFLAGS_BASE='-Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack -Wl,--build-id=sha1 -Wl,--as-needed $CFI_FLAGS'
export ALL_PKG_CONFIG_PATH='/usr/local/libffi/lib/pkgconfig:/usr/local/xz/lib/pkgconfig:/usr/local/zlib-ng/lib/pkgconfig:/usr/local/ssl/lib64/pkgconfig:/usr/local/ssl/lib/pkgconfig'
export ALL_CPPFLAGS='-I/usr/local/zlib-ng/include -I/usr/local/libffi/include -I/usr/local/xz/include -I/usr/local/bzip2/include'
export ALL_LDFLAGS='-L/usr/local/zlib-ng/lib -L/usr/local/libffi/lib -L/usr/local/xz/lib -L/usr/local/bzip2/lib -L/usr/local/ssl/lib64 -L/usr/local/ssl/lib -Wl,-rpath,/usr/local/ssl/lib64 -Wl,-rpath,/usr/local/ssl/lib'
EOF

echo "build-env: $(uname -m) march=$MARCH mtune=$MTUNE jobs=$NB_PROC lto='$LTO_FLAG' pgo='$PY_PGO'"
SCRIPT

# zlib-ng (static, PIC, compat)
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh
wget -O - --tries=3 "https://github.com/zlib-ng/zlib-ng/archive/refs/tags/${ZLIB_NG_VERSION}.tar.gz" | tar xzf - -C /tmp
cd "/tmp/zlib-ng-${ZLIB_NG_VERSION}"
cmake -B build \
    -DCMAKE_INSTALL_PREFIX=/usr/local/zlib-ng -DCMAKE_INSTALL_LIBDIR=lib \
    -DZLIB_COMPAT=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
    -DWITH_OPTIM=ON -DWITH_NEW_STRATEGIES=ON \
    -DCMAKE_C_FLAGS="$OPT_CFLAGS -fPIC" -DCMAKE_EXE_LINKER_FLAGS="$OPT_LDFLAGS"
cmake --build build --parallel "$NB_PROC"
cmake --install build
ln -sf /usr/local/zlib-ng/include/zlib.h /usr/include/zlib.h
ln -sf /usr/local/zlib-ng/include/zconf.h /usr/include/zconf.h
test -f /usr/local/zlib-ng/lib/libz.a || { echo "GATE: libz.a missing" >&2; exit 1; }
rm -rf "/tmp/zlib-ng-${ZLIB_NG_VERSION}"
echo "zlib-ng gates: OK"
SCRIPT

# libffi (static, PIC)
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh
wget -O - --tries=3 "https://github.com/libffi/libffi/releases/download/v${LIBFFI_VERSION}/libffi-${LIBFFI_VERSION}.tar.gz" | tar xzf - -C /tmp
cd "/tmp/libffi-${LIBFFI_VERSION}"
./configure --prefix=/usr/local/libffi --libdir=/usr/local/libffi/lib --includedir=/usr/local/libffi/include \
    --disable-shared --enable-static --with-pic \
    CFLAGS="$OPT_CFLAGS -fPIC" LDFLAGS="$OPT_LDFLAGS"
make -j "$NB_PROC" && make install
test -f /usr/local/libffi/lib/libffi.a || { echo "GATE: libffi.a missing" >&2; exit 1; }
test -f /usr/local/libffi/include/ffi.h || { echo "GATE: ffi.h missing" >&2; exit 1; }
test -f /usr/local/libffi/lib/pkgconfig/libffi.pc || { echo "GATE: libffi.pc missing" >&2; exit 1; }
rm -rf "/tmp/libffi-${LIBFFI_VERSION}"
echo "libffi gates: OK"
SCRIPT

# xz / liblzma (static, PIC)
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh
wget -O - --tries=3 "https://github.com/tukaani-project/xz/releases/download/v${XZ_VERSION}/xz-${XZ_VERSION}.tar.gz" | tar xzf - -C /tmp
cd "/tmp/xz-${XZ_VERSION}"
./configure --prefix=/usr/local/xz --libdir=/usr/local/xz/lib \
    --disable-shared --enable-static --with-pic \
    --disable-xz --disable-xzdec --disable-lzmadec --disable-lzmainfo --disable-scripts --disable-doc \
    CFLAGS="$OPT_CFLAGS -fPIC" LDFLAGS="$OPT_LDFLAGS"
make -j "$NB_PROC" && make install
test -f /usr/local/xz/lib/liblzma.a || { echo "GATE: liblzma.a missing" >&2; exit 1; }
rm -rf "/tmp/xz-${XZ_VERSION}"
echo "xz gates: OK"
SCRIPT

# bzip2 (static, PIC)
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh
wget -O - --tries=3 "https://sourceware.org/pub/bzip2/bzip2-${BZIP2_VERSION}.tar.gz" | tar xzf - -C /tmp
cd "/tmp/bzip2-${BZIP2_VERSION}"
make -j "$NB_PROC" CC="gcc" CFLAGS="$OPT_CFLAGS -fPIC -D_FILE_OFFSET_BITS=64" libbz2.a
install -Dm644 libbz2.a /usr/local/bzip2/lib/libbz2.a
install -Dm644 bzlib.h  /usr/local/bzip2/include/bzlib.h
test -f /usr/local/bzip2/lib/libbz2.a || { echo "GATE: libbz2.a missing" >&2; exit 1; }
rm -rf "/tmp/bzip2-${BZIP2_VERSION}"
echo "bzip2 gates: OK"
SCRIPT

# OpenSSL (shared, private prefix, RPATH)
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh
wget -O - --tries=3 "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz" | tar xzf - -C /tmp
cd "/tmp/openssl-${OPENSSL_VERSION}"
LDFLAGS="$OPT_LDFLAGS -Wl,-rpath,/usr/local/ssl/lib64 -Wl,-rpath,/usr/local/ssl/lib" ./config \
    --prefix=/usr/local/ssl --openssldir=/etc/ssl \
    shared enable-quic enable-tfo enable-ktls no-tests \
    -O3 -march="${MARCH}" -mtune="${MTUNE}" -pipe -fomit-frame-pointer -fPIC \
    ${HARDENING_CFLAGS} -DOPENSSL_TLS_SECURITY_LEVEL=3 -fuse-ld=mold ${LTO_FLAG}
make -j "$NB_PROC"
make install_sw install_ssldirs
strings /usr/local/ssl/lib*/libcrypto.so | grep "OpenSSL ${OPENSSL_VERSION}" >/dev/null \
    || { echo "GATE: OpenSSL ${OPENSSL_VERSION} not in libcrypto" >&2; exit 1; }
rm -rf "/tmp/openssl-${OPENSSL_VERSION}"
echo "openssl gates: OK"
SCRIPT

# tini (static)
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh
wget -O - --tries=3 "https://github.com/krallin/tini/archive/refs/tags/v${TINI_VERSION}.tar.gz" | tar xzf - -C /tmp
cd "/tmp/tini-${TINI_VERSION}"

# CMake 4 dropped <3.5 compat; keep our CFLAGS authoritative.
sed -i -e 's/ -Werror//' -e 's/ -pedantic-errors//' -e 's/ -O2//' -e 's/ -fstack-protector / /' CMakeLists.txt
if grep -Eq 'Werror|pedantic-errors' CMakeLists.txt; then
    echo "GATE: -Werror/-pedantic-errors still present" >&2; exit 1
fi

# musl: basename() lives in libgen.h, not string.h.
sed -i 's/^#include <string.h>$/#include <string.h>\n#include <libgen.h>/' src/tini.c
grep -q '^#include <libgen.h>' src/tini.c || { echo "GATE: libgen.h include missing" >&2; exit 1; }

cmake -B build \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_C_FLAGS="$OPT_CFLAGS_NOLTO" \
    -DCMAKE_EXE_LINKER_FLAGS="$OPT_LDFLAGS_BASE"
cmake --build build --target tini-static --parallel "$NB_PROC"

file build/tini-static | grep -E 'statically linked|static-pie linked' >/dev/null \
    || { echo "GATE: tini not static" >&2; exit 1; }
strip --strip-unneeded build/tini-static
install -Dm755 build/tini-static /sbin/tini
rm -rf "/tmp/tini-${TINI_VERSION}"
echo "tini gates: OK"
SCRIPT

# CPython
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh

# No -pie/-z,defs here: BLDSHARED applies LDFLAGS to every stdlib module.
# Interpreter PIE comes from the default-pie toolchain.
export CFLAGS="$OPT_CFLAGS_NOLTO -fPIC"
export CXXFLAGS="$CFLAGS"
export CPPFLAGS="$ALL_CPPFLAGS"
export LDFLAGS="$OPT_LDFLAGS_BASE $ALL_LDFLAGS -fuse-ld=mold"
export PKG_CONFIG_PATH="$ALL_PKG_CONFIG_PATH"

wget -O /tmp/python.tar.xz --tries=3 "https://www.python.org/ftp/python/${PYTHON_VERSION}/Python-${PYTHON_VERSION}.tar.xz"
tar xJf /tmp/python.tar.xz -C /tmp
cd "/tmp/Python-${PYTHON_VERSION}"

./configure \
    --prefix=/opt/python \
    --with-openssl=/usr/local/ssl \
    --with-openssl-rpath=auto \
    ${PY_PGO} ${PY_LTO} ${PY_TAILCALL} \
    --disable-test-modules \
    --with-ensurepip=install
make -j "$NB_PROC"
make install

PY=/opt/python/bin/python3
PY_BIN="/opt/python/bin/python${PY_MAJMIN}"
fail() { echo "PYTHON GATE FAILED: $*" >&2; exit 1; }

"$PY" -c 'import sys,os; assert sys.version.split()[0]==os.environ["PYTHON_VERSION"], sys.version' || fail "version"
"$PY" -c 'import ssl,os; assert os.environ["OPENSSL_VERSION"] in ssl.OPENSSL_VERSION, ssl.OPENSSL_VERSION' || fail "OpenSSL identity"
"$PY" -c 'import zlib; assert "zlib-ng" in zlib.ZLIB_VERSION, zlib.ZLIB_VERSION' || fail "zlib-ng identity"
for m in ssl hashlib zlib ctypes bz2 lzma socket select asyncio multiprocessing; do
    "$PY" -c "import $m" || fail "module missing: $m"
done
"$PY" -c 'import importlib.util as u; assert u.find_spec("_sqlite3") is None' || fail "_sqlite3 must not be built"
"$PY" -c 'import ssl; assert ssl.create_default_context().cert_store_stats()["x509_ca"]>0' || fail "system CA not visible"

file "$PY_BIN" | grep 'pie executable' >/dev/null || fail "not PIE"
readelf -lW "$PY_BIN" | grep 'GNU_RELRO' >/dev/null || fail "no RELRO"
readelf -dW "$PY_BIN" | grep 'NOW' >/dev/null || fail "no BIND_NOW"
if readelf -lW "$PY_BIN" | grep 'GNU_STACK' | grep 'RWE'; then fail "executable stack"; fi
readelf -sW "$PY_BIN" | grep '__stack_chk_fail' >/dev/null || fail "no stack protector"

# OpenSSL is linked into the _ssl module, not the interpreter binary.
set -- /opt/python/lib/python${PY_MAJMIN}/lib-dynload/_ssl*.so
SSL_SO="$1"
test -e "$SSL_SO" || fail "_ssl module not found"
file "$SSL_SO" | grep 'shared object' >/dev/null || fail "_ssl is not a9 shared object"
readelf -sW "$SSL_SO" | grep '__stack_chk_fail' >/dev/null || fail "hardening not applied to _ssl"
readelf -dW "$SSL_SO" | grep -E 'libssl|libcrypto' >/dev/null || fail "OpenSSL not linked into _ssl"
readelf -dW "$SSL_SO" | grep -E 'RUNPATH|RPATH' | grep '/usr/local/ssl' >/dev/null || fail "_ssl missing OpenSSL rpath"
if find /opt/python/lib/python${PY_MAJMIN}/lib-dynload -name '*.so' -exec readelf -dW {} + \
   | grep -E 'NEEDED.*(libz\.so|libffi\.so|liblzma\.so|libbz2\.so)'; then
    fail "expected static zlib/libffi/lzma/bz2"
fi

if [ -n "$PY_LTO" ]; then
    readelf -SW Objects/object.o | grep '\.gnu\.lto_' >/dev/null || fail "no LTO bytecode"
fi

if [ -n "$PY_TAILCALL" ]; then
    grep -Eq '^#define[[:space:]]+_Py_TAIL_CALL_INTERP[[:space:]]+1' \
        /opt/python/include/python${PY_MAJMIN}/pyconfig.h || fail "tail-call interpreter not in pyconfig.h"
fi

cat > /tmp/fortify-probe.c <<'EOF'
#include <stdlib.h>
#include <string.h>
int main(void){char*b=malloc(4);volatile char s;if(!b)return 2;memcpy(b,"aaaaaaaa",8);s=b[0];(void)s;return 0;}
EOF
cc $OPT_CFLAGS_NOLTO -o /tmp/fortify-probe /tmp/fortify-probe.c
if /tmp/fortify-probe; then fail "FORTIFY probe survived OOB copy"; fi

# Keep include/ and config-*: the venv stage builds C extensions against them.
find /opt/python/lib/python${PY_MAJMIN} -depth -type d \( -name test -o -name tests -o -name idle_test \) -exec rm -rf {} +
strip --strip-unneeded "$PY_BIN"
find /opt/python/lib/python${PY_MAJMIN}/lib-dynload -name '*.so' -exec strip --strip-unneeded {} +
rm -rf "/tmp/Python-${PYTHON_VERSION}" /tmp/python.tar.xz /tmp/fortify-probe /tmp/fortify-probe.c
echo "python gates: OK"
SCRIPT

COPY requirements.txt /tmp/requirements.txt
RUN <<'SCRIPT'
set -eu
. /tmp/env.sh

/opt/python/bin/python3 -m venv /opt/venv
/opt/venv/bin/pip install --no-cache-dir --no-compile --upgrade pip

# Each RUN is a fresh shell: re-export paths for cffi/uvloop.
export CFLAGS="$OPT_CFLAGS_NOLTO -fPIC"
export CPPFLAGS="$ALL_CPPFLAGS"
export LDFLAGS="$OPT_LDFLAGS_BASE $ALL_LDFLAGS -fuse-ld=mold"
export PKG_CONFIG_PATH="$ALL_PKG_CONFIG_PATH"

set -- /usr/local/ssl/lib*/libcrypto.so
test -e "$1" || { echo "libcrypto.so not found" >&2; exit 1; }
export OPENSSL_DIR=/usr/local/ssl
export OPENSSL_LIB_DIR="$(dirname "$1")"
export OPENSSL_INCLUDE_DIR=/usr/local/ssl/include
export OPENSSL_NO_VENDOR=1
# cargo ignores LDFLAGS: rpath and hardening go through RUSTFLAGS.
export RUSTFLAGS="-C link-arg=-Wl,-z,relro -C link-arg=-Wl,-z,now -C link-arg=-Wl,-z,noexecstack -C link-arg=-Wl,-rpath,/usr/local/ssl/lib64 -C link-arg=-Wl,-rpath,/usr/local/ssl/lib"

if [ "$CRYPTOGRAPHY_FROM_SOURCE" = "ON" ]; then
    /opt/venv/bin/pip install --no-cache-dir --no-compile --no-binary :all: -r /tmp/requirements.txt
else
    /opt/venv/bin/pip install --no-cache-dir --no-compile --only-binary cryptography --prefer-binary -r /tmp/requirements.txt
fi

fail() { echo "VENV GATE FAILED: $*" >&2; exit 1; }

/opt/venv/bin/python - <<'EOF' || fail "dependency smoke"
import os, asyncio, ssl, cryptography, uvloop, httpx, h2, certifi
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
k=AESGCM.generate_key(bit_length=256); a=AESGCM(k); n=os.urandom(12)
assert a.decrypt(n, a.encrypt(n, b"probe", b"aad"), b"aad")==b"probe"
assert os.environ["OPENSSL_VERSION"] in ssl.OPENSSL_VERSION

async def main():
    loop = asyncio.get_running_loop()
    assert isinstance(loop, uvloop.Loop), type(loop)
    async def handle(r, w):
        data = await r.readexactly(5); w.write(data); await w.drain()
        w.close(); await w.wait_closed()
    srv = await asyncio.start_server(handle, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    async def client():
        r, w = await asyncio.open_connection("127.0.0.1", port)
        w.write(b"probe"); await w.drain()
        assert await r.readexactly(5) == b"probe"
        w.close(); await w.wait_closed()
    async with srv:
        await asyncio.wait_for(client(), timeout=5)
    await asyncio.sleep(0)
uvloop.run(main())
print("uvloop", uvloop.__version__, "I/O OK")
EOF

set -- /opt/venv/lib/python${PY_MAJMIN}/site-packages/cryptography/hazmat/bindings/_rust*.so
RUST_SO="$1"
test -e "$RUST_SO" || fail "_rust extension not found"
if readelf -dW "$RUST_SO" | grep -E 'NEEDED.*libcrypto'; then
    # No ldd: musl relocates the .so standalone and fails on Py* symbols.
    readelf -dW "$RUST_SO" | grep -E 'RUNPATH|RPATH' | grep '/usr/local/ssl' >/dev/null \
        || fail "_rust dynamic libcrypto without OpenSSL rpath"
else
    strings "$RUST_SO" | grep "OpenSSL ${OPENSSL_VERSION}" >/dev/null || fail "_rust static OpenSSL mismatch"
fi

/opt/venv/bin/python -m pip uninstall -y pip
rm -rf /opt/python/lib/python${PY_MAJMIN}/ensurepip /opt/python/lib/python${PY_MAJMIN}/site-packages
rm -rf /opt/venv/lib/python${PY_MAJMIN}/site-packages/setuptools* \
       /opt/venv/lib/python${PY_MAJMIN}/site-packages/wheel* \
       /opt/venv/lib/python${PY_MAJMIN}/site-packages/pkg_resources*
/opt/venv/bin/python -c 'import importlib.util as u; assert u.find_spec("pip") is None and u.find_spec("setuptools") is None' || fail "pip/setuptools present"

find /opt/venv -name '*.so' -exec strip --strip-unneeded {} +
rm -rf /root/.cargo/registry /root/.cargo/git /tmp/pip-*
echo "venv gates: OK"
SCRIPT

# Slim artifacts BEFORE COPY: deleting them in a later runtime layer would NOT
# shrink the image (the COPY layer keeps the data). Ship sources only: drop all
# bytecode here; runtime sets PYTHONDONTWRITEBYTECODE=1 and compiles in memory.
RUN rm -rf /usr/local/ssl/include /usr/local/ssl/bin \
           /usr/local/ssl/lib*/pkgconfig /usr/local/ssl/lib*/engines-* \
           /usr/local/ssl/lib*/ossl-modules && \
    rm -f /usr/local/ssl/lib*/lib*.a && \
    find /opt/python -name 'libpython*.a' -delete && \
    rm -rf /opt/python/include /opt/python/share \
           /opt/python/lib/python${PY_MAJMIN}/config-* \
           /opt/python/lib/python${PY_MAJMIN}/sqlite3 \
           /opt/python/lib/python${PY_MAJMIN}/tkinter \
           /opt/python/lib/python${PY_MAJMIN}/curses \
           /opt/python/lib/python${PY_MAJMIN}/dbm \
           /opt/python/lib/python${PY_MAJMIN}/venv \
           /opt/python/lib/python${PY_MAJMIN}/unittest \
           /opt/python/lib/python${PY_MAJMIN}/pydoc_data \
           /opt/python/lib/python${PY_MAJMIN}/wsgiref \
           /opt/python/lib/python${PY_MAJMIN}/xmlrpc \
           /opt/python/lib/python${PY_MAJMIN}/idlelib \
           /opt/python/lib/python${PY_MAJMIN}/turtledemo && \
    for f in pydoc doctest pdb profile pstats timeit trace turtle zipapp tabnanny ftplib imaplib poplib smtplib; do \
        rm -f "/opt/python/lib/python${PY_MAJMIN}/$f.py"; \
    done && \
    rm -f /opt/python/bin/pip* /opt/python/bin/idle* /opt/python/bin/pydoc* \
          /opt/python/bin/python${PY_MAJMIN}-config \
          /opt/venv/bin/pip* /opt/venv/bin/activate* && \
    find /opt/python /opt/venv -depth -type d -name '__pycache__' -exec rm -rf {} + && \
    find /opt/python /opt/venv -type f \( -name '*.pyc' -o -name '*.pyo' \) -delete && \
    echo "slim gates: OK"

FROM alpine:${ALPINE_VERSION} AS runtime

ARG PYTHON_VERSION
ARG IMAGE_VERSION

SHELL ["/bin/ash", "-euo", "pipefail", "-c"]

LABEL org.opencontainers.image.title="Telegram WebSocket Proxy" \
      org.opencontainers.image.description="MTProto proxy with WebSocket transport" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.source="https://github.com/LordArrin/tg-ws-proxy-docker"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONWARNINGS="ignore:OpenSSL 3's legacy provider failed to load" \
    PATH=/opt/venv/bin:$PATH \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    PROXY_HOST=0.0.0.0 \
    PROXY_PORT=1443 \
    PROXY_DC_IPS="2:149.154.167.220 4:149.154.167.220" \
    PROXY_BUF=1024 \
    PROXY_POOL_SIZE=2 \
    NO_CFPROXY= \
    CFPROXY_DOMAIN= \
    CFPROXY_WORKER_DOMAIN=

# ca-certificates-bundle is smaller and doesn't need update-ca-certificates
RUN apk update && apk upgrade --no-cache && \
    apk add --no-cache ca-certificates-bundle libgcc libstdc++ libatomic && \
    addgroup -S -g 1001 app && \
    adduser -S -u 1001 -G app -h /home/app -s /sbin/nologin app && \
    mkdir -p /home/app/.local /tmp/tg-proxy && \
    chown -R app:app /home/app /tmp/tg-proxy && \
    rm -rf /var/cache/apk/*

COPY --from=builder /usr/local/ssl/ /usr/local/ssl/
COPY --from=builder /opt/python/ /opt/python/
COPY --from=builder /opt/venv/ /opt/venv/
COPY --from=builder /sbin/tini /sbin/tini

# Artifacts arrive already slim from builder; only base-OS cleanup remains here.
RUN rm -f /usr/bin/openssl && \
    rm -f /usr/bin/wget /usr/bin/curl /usr/bin/nc /usr/bin/telnet /usr/bin/ftp /usr/bin/vi /usr/bin/nano /usr/bin/less /usr/bin/more /usr/bin/awk /usr/bin/perl /usr/bin/sed && \
    PY_MAJMIN="${PYTHON_VERSION%.*}" && \
    ln -sf "/opt/python/bin/python${PY_MAJMIN}" /usr/local/bin/python3 && \
    /opt/venv/bin/python -c 'import ssl,hashlib,zlib,ctypes,bz2,lzma,cryptography,uvloop,httpx,h2,certifi; print(ssl.OPENSSL_VERSION); print(zlib.ZLIB_VERSION)'

WORKDIR /app
COPY --chown=app:app proxy ./proxy
COPY --chown=app:app LICENSE ./
COPY --chown=app:app entrypoint.sh /entrypoint.sh

RUN chmod +x /entrypoint.sh && \
    /opt/venv/bin/python -c "import sys; d=open('/entrypoint.sh','rb').read(); open('/entrypoint.sh','wb').write(d.replace(b'\r\n', b'\n').replace(b'\r', b'\n'))" && \
    find /app -name '*.py' -exec /opt/venv/bin/python -c "import sys; d=open(sys.argv[1],'rb').read(); open(sys.argv[1],'wb').write(d.replace(b'\r\n', b'\n').replace(b'\r', b'\n'))" {} \; && \
    /opt/venv/bin/python -c "import pathlib; fs=list(pathlib.Path('/app/proxy').rglob('*.py')); assert len(fs)>=10 and all(p.stat().st_size>0 for p in fs), 'proxy files missing/empty'; [compile(p.read_bytes(), str(p), 'exec') for p in fs]; print('proxy syntax OK:', len(fs))" && \
    test -s /app/proxy/healthcheck.py && \
    test -s /entrypoint.sh && \
    test -s /app/proxy/tg_ws_proxy.py && \
    grep -q 'exec /opt/venv/bin/python' /entrypoint.sh

# No package manager at runtime; also drops the apk DB.
RUN rm -rf /sbin/apk /usr/bin/apk /usr/sbin/apk /lib/libapk.so* /usr/lib/libapk* /etc/apk /lib/apk /var/cache/apk

HEALTHCHECK --interval=30s --timeout=10s --start-period=20s --retries=3 \
  CMD ["/opt/venv/bin/python", "/app/proxy/healthcheck.py"]

USER app

RUN /opt/venv/bin/python - <<'PY'
import asyncio, os, uvloop
async def main():
    loop = asyncio.get_running_loop()
    assert isinstance(loop, uvloop.Loop), type(loop)
    async def handle(r, w):
        data = await r.readexactly(5); w.write(data); await w.drain()
        w.close(); await w.wait_closed()
    srv = await asyncio.start_server(handle, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    async def client():
        r, w = await asyncio.open_connection("127.0.0.1", port)
        w.write(b"probe"); await w.drain()
        assert await r.readexactly(5) == b"probe"
        w.close(); await w.wait_closed()
    async with srv:
        await asyncio.wait_for(client(), timeout=5)
    await asyncio.sleep(0)
uvloop.run(main())
print("final-image uvloop", uvloop.__version__, "OK as uid", os.getuid())
PY

EXPOSE 1443/tcp 1080/tcp
ENTRYPOINT ["/sbin/tini", "--", "/bin/sh", "/entrypoint.sh"]
