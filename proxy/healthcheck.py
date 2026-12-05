#!/usr/bin/env python3

import os
import socket
import sys


def _env(name: str, default: str = '') -> str:
    return os.environ.get(name, '').strip() or default


def _env_int(name: str, default: int) -> int:
    try:
        return int(os.environ.get(name, '').strip() or default)
    except ValueError:
        return default


def _check_tcp(host: str, port: int, timeout: float = 3.0) -> bool:
    if host in ('0.0.0.0', ''):
        host = '127.0.0.1'
    elif host == '::':
        host = '::1'
    try:
        with socket.create_connection((host, port), timeout):
            return True
    except OSError:
        return False


def _process_alive(script: str) -> bool:
    for pid in os.listdir('/proc'):
        if not pid.isdigit():
            continue
        try:
            with open(f'/proc/{pid}/cmdline', 'rb') as f:
                cmdline = f.read().decode('utf-8', errors='replace')
        except OSError:
            continue
        if script in cmdline:
            return True
    return False


def main() -> int:
    failures = []

    proxy_host = _env('PROXY_HOST', '0.0.0.0')
    proxy_port = _env_int('PROXY_PORT', 1443)
    if not _check_tcp(proxy_host, proxy_port):
        failures.append(f'MTProto {proxy_host}:{proxy_port}')

    worker_domains = _env('CFPROXY_WORKER_DOMAIN')

    if _env('SOCKS_ENABLED', 'false').lower() == 'true' and worker_domains:
        socks_host = _env('SOCKS_HOST', '0.0.0.0')
        socks_port = _env_int('SOCKS_PORT', 1080)
        if not _check_tcp(socks_host, socks_port):
            failures.append(f'SOCKS5 {socks_host}:{socks_port}')

    if _env('KEEPALIVE', 'false').lower() == 'true' and worker_domains:
        if not _process_alive('proxy/keepalive.py'):
            failures.append('KeepAlive process')

    if failures:
        print('unhealthy: ' + ', '.join(failures))
        return 1
    print('healthy')
    return 0


if __name__ == '__main__':
    sys.exit(main())
