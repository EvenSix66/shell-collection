#!/usr/bin/env python3
"""Build a registry-free test image from the host Node binary and its shared libraries.
Requires Linux, node, ldd, rootful Podman. Does not run or expose the container.
"""
import pathlib
import re
import shutil
import subprocess
import tempfile

node = shutil.which('node')
if not node:
    raise SystemExit('Node.js must already be installed on the host')
with tempfile.TemporaryDirectory(prefix='podman-http-build-') as work:
    base = pathlib.Path(work)
    root = base / 'rootfs'
    (root / 'usr/bin').mkdir(parents=True)
    shutil.copy2(pathlib.Path(node).resolve(), root / 'usr/bin/node')
    output = subprocess.check_output(['ldd', node], text=True)
    if 'not found' in output:
        raise SystemExit('Unresolved Node shared library')
    for name in set(re.findall(r'(/[^\s()]+)', output)):
        path = pathlib.Path(name)
        target = root / path.relative_to('/')
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, target)
    (root / 'tmp').mkdir(mode=0o1777)
    (root / 'server.cjs').write_text(
        "require('node:http').createServer((req,res)=>{"
        "res.writeHead(200,{'Content-Type':'text/plain; charset=utf-8'});"
        "res.end('Podman HTTP test is running on container port 8888.\\n');"
        "}).listen(8888,'0.0.0.0');\n"
    )
    (base / 'Containerfile').write_text(
        'FROM scratch\nCOPY rootfs/ /\nUSER 10000:10000\n'
        'EXPOSE 8888\nENTRYPOINT ["/usr/bin/node","/server.cjs"]\n'
    )
    subprocess.run(['podman','build','--pull=never','--network=none',
                    '-t','localhost/podman-http-test:1',str(base)],check=True)
