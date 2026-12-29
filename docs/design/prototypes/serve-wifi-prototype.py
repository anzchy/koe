#!/usr/bin/env python3
"""Throwaway static Wi-Fi prototype server. No device APIs or network switching."""
import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=8798)
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent
    server = ThreadingHTTPServer(('127.0.0.1', args.port),
                                 partial(SimpleHTTPRequestHandler, directory=str(directory)))
    origin = f'http://127.0.0.1:{server.server_port}'
    print('THROWAWAY / simulated / undecided. No real Wi-Fi or Bluetooth operations.', flush=True)
    for variant in ('A', 'B', 'C'):
        print(f'Card {variant}: {origin}/card.html?prototype=wifi&variant={variant}', flush=True)
    print(f'Journey (canonical, full): {origin}/user-journey.html', flush=True)
    print(f'Journey (A comparison alias): {origin}/user-journey.html?prototype=wifi&variant=A', flush=True)
    print('Normal Card (unchanged): ' + origin + '/card.html', flush=True)
    server.serve_forever()


if __name__ == '__main__':
    main()
