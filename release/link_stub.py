#!/usr/bin/env python3
# Copyright 2026 Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Write an arm64 link-only stub of a Wine Unix library from another build's exports.

An arm64 Unix module for a FEX runner links against that runner's aarch64-unix
ntdll.so, which CI has no build of. The stub exports the same global names under the
same install name (@rpath/<name>), so the module records a two-level binding the real
runner library satisfies at load. The stub is a build input only and never shipped.
"""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

# C names, and Objective-C class symbols such as _OBJC_CLASS_$_MacDrvEvent (quoted below).
SYMBOL=re.compile(r'_[A-Za-z_][A-Za-z0-9_$.]*\Z')


def exports(library):
    """Global symbols defined by a Mach-O library, as (name, is_data)."""
    rows=subprocess.check_output(['nm','-gUj',str(library)],text=True).split()
    kinds=dict(line.split()[1:3][::-1] for line in
               subprocess.check_output(['nm','-gU',str(library)],text=True).splitlines() if len(line.split())==3)
    result=[]
    for name in rows:
        if not SYMBOL.fullmatch(name):raise ValueError('Unexpected export name: '+name)
        result.append((name,kinds.get(name,'T') in ('D','S','B')))
    if not result:raise ValueError('No exports in '+str(library))
    return result


def assembly(symbols):
    lines=['.text','.p2align 2']
    for name,data in symbols:
        if not data:lines+=[f'.globl "{name}"',f'"{name}":','  ret']
    lines+=['.data','.p2align 3']
    for name,data in symbols:
        if data:lines+=[f'.globl "{name}"',f'"{name}":','  .quad 0']
    return '\n'.join(lines)+'\n'


def write_stub(source,output):
    output=Path(output)
    output.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory() as temporary:
        asm=Path(temporary)/'stub.s'
        asm.write_text(assembly(exports(source)))
        subprocess.run(['clang','-arch','arm64','-dynamiclib','-o',str(output),str(asm),
                        '-Wl,-install_name,@rpath/'+output.name],check=True)
    return output


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source',type=Path,help='a build of the library whose exports the stub copies')
    parser.add_argument('output',type=Path,help='the stub to write; its file name becomes the install name')
    args=parser.parse_args()
    print(write_stub(args.source,args.output))
