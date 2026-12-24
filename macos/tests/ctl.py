#!/usr/bin/env python3
"""Sends one command to the test module in a running program, prints the reply."""
import os
import shlex
import socket
import sys

program = {'preferences': 'gnome-terminal-preferences'}.get(os.environ.get('P'), 'gnome-terminal-server')
with socket.socket(socket.AF_UNIX) as s:
    try:
        s.connect(os.path.join(os.environ['GT_TEST_SOCKET_DIR'], program + '.sock'))
    except OSError as e:
        sys.exit(f'{program} is not running ({e.strerror})')
    s.sendall((shlex.join(sys.argv[1:]) + '\n').encode())
    reply = b''
    while data := s.recv(65536):
        reply += data
sys.stdout.write(reply.decode('utf8', 'replace'))
