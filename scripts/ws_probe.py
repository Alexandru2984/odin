#!/usr/bin/env python3
"""Minimal WebSocket handshake probe with no third-party dependency."""

import argparse
import base64
import os
import socket
import ssl


def status(host: str, port: int, origin: str | None, use_tls: bool) -> int:
    raw = socket.create_connection((host, port), timeout=8)
    conn = ssl.create_default_context().wrap_socket(raw, server_hostname=host) if use_tls else raw
    try:
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        headers = [
            "GET /ws HTTP/1.1",
            f"Host: {host}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {key}",
            "Sec-WebSocket-Version: 13",
        ]
        if origin is not None:
            headers.append(f"Origin: {origin}")
        conn.sendall(("\r\n".join(headers) + "\r\n\r\n").encode("ascii"))
        response = b""
        while b"\r\n" not in response and len(response) < 4096:
            chunk = conn.recv(4096)
            if not chunk:
                break
            response += chunk
        first = response.split(b"\r\n", 1)[0].split()
        if len(first) < 2 or not first[1].isdigit():
            raise RuntimeError("invalid HTTP status line")
        return int(first[1])
    finally:
        conn.close()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", required=True)
    parser.add_argument("--port", required=True, type=int)
    parser.add_argument("--origin")
    parser.add_argument("--tls", action="store_true")
    parser.add_argument("--expect", required=True, type=int)
    args = parser.parse_args()

    actual = status(args.host, args.port, args.origin, args.tls)
    if actual != args.expect:
        raise SystemExit(f"expected HTTP {args.expect}, got {actual}")
    print(f"websocket_probe=passed status={actual}")


if __name__ == "__main__":
    main()
