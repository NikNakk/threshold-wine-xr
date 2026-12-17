#!/usr/bin/env python3
# Copyright 2026 Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Package only the reviewed bridge payload; never walk or bundle a Wine runtime."""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

COMPONENT='threshold-wine-xr'
REPOSITORY='NikNakk/threshold-wine-xr'
TOKEN=re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,159}\Z')
# macos-arm64 is the native half FEX runners (CrossOver Preview) load; they emulate the
# x86_64 PE half, so there is no arm64 Windows build.
PLATFORMS={'macos-x86_64':'wine-unix','macos-arm64':'wine-unix','windows-x86_64':'wine-dlls'}
UNIX_ARCHES={'macos-x86_64':('x86_64','x86_64-unix'),'macos-arm64':('arm64','aarch64-unix')}
UEVR_FILES=('mwxr-uevr-inject.exe','mwxr-uevr-exit-guard.dll')
# Per-game Wine DLL fixes (release/game-fixes.json), shipped in the Windows half under
# game-fixes/<id>/<arch>/. FEX runners need ARM64X builds; Rosetta runners take x86_64.
GAME_FIXES='release/game-fixes.json'
GAME_FIX_ARCHES={'x86_64-windows':'x86_64','aarch64-windows':'arm64x'}
DENIED={'steam.exe','steam_osx','steamclient.dll','steamclient64.dll','steamclient.dylib',
        'lsteamclient.dll','lsteamclient.so','steam_api.dll','steam_api64.dll','libsteam_api.dylib','ntdll.so','ntdll.dll'}

def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

def validate_tree(root):
    for path in Path(root).rglob('*'):
        parts=path.relative_to(root).parts
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError('Release payload must contain only regular files/directories')
        if any(any(ord(c)<32 or c=='\\' for c in part) for part in parts):
            raise ValueError('Unsafe archive path')
        if path.name.lower() in DENIED or any(p.lower() in ('steamworks_sdk','steam.app','crossover.app','d3dmetal.framework') for p in parts):
            raise ValueError('Excluded release payload: '+str(path.relative_to(root)))

def copy_file(source,target):
    source=Path(source)
    if source.is_symlink() or not source.is_file():
        raise ValueError('Missing or symlinked release input: '+source.name)
    target.parent.mkdir(parents=True,exist_ok=True)
    shutil.copy2(source,target)

def relocate_native(root,platform='macos-x86_64'):
    arch,unix=UNIX_ARCHES[platform]
    binary=root/unix/'wineopenxr.so'
    loader=root/'lib/libopenxr_loader.dylib'
    for path in (binary,loader):
        if subprocess.check_output(['lipo','-archs',str(path)],text=True).strip()!=arch:
            raise ValueError('Native artifact must be '+arch)
        dependencies=subprocess.check_output(['otool','-L',str(path)],text=True).splitlines()[1:]
        identity=subprocess.check_output(['otool','-D',str(path)],text=True).splitlines()[1:]
        for row in dependencies:
            dependency=row.strip().split(' (compatibility')[0]
            if dependency in identity or dependency.startswith(('/usr/lib/','/System/Library/')):continue
            if Path(dependency).name=='ntdll.so' and path==binary:
                target='@rpath/ntdll.so'  # supplied by the selected Wine runtime
            elif Path(dependency).name=='libopenxr_loader.dylib' and path==binary:
                # Found through the rpaths below: ../lib in this archive, or beside the module
                # once it is laid into a runner's lib/wine/<arch>-unix (NotProton variants).
                target='@rpath/libopenxr_loader.dylib'
            else:raise ValueError('Unexpected native dependency: '+dependency)
            subprocess.run(['install_name_tool','-change',dependency,target,str(path)],check=True)
        commands=subprocess.check_output(['otool','-l',str(path)],text=True).splitlines()
        rpaths=[commands[i+2].strip().split('path ',1)[1].rsplit(' (offset',1)[0]
                for i,line in enumerate(commands) if line.strip()=='cmd LC_RPATH']
        for value in set(rpaths):
            subprocess.run(['install_name_tool','-delete_rpath',value,str(path)],check=True)
        if path==binary:
            # Supported composed layout: <wine>/bridge/<arch>-unix; no Wine binary is bundled.
            subprocess.run(['install_name_tool','-add_rpath','@loader_path/../../lib/wine/'+unix,str(path)],check=True)
            subprocess.run(['install_name_tool','-add_rpath','@loader_path',str(path)],check=True)
            subprocess.run(['install_name_tool','-add_rpath','@loader_path/../lib',str(path)],check=True)
        subprocess.run(['install_name_tool','-id','@rpath/'+path.name,str(path)],check=True)
        subprocess.run(['codesign','--force','--sign','-',str(path)],check=True)
        subprocess.run(['codesign','--verify',str(path)],check=True)

def pe_arch(path):
    """x86_64, arm64x (ARM64 header plus CHPE metadata, as Wine's arm64ec builds are), arm64 or other."""
    data=Path(path).read_bytes()
    offset=int.from_bytes(data[0x3c:0x40],'little') if data[:2]==b'MZ' else -1
    if offset<0 or data[offset:offset+4]!=b'PE\0\0':raise ValueError('Not a PE image: '+str(path))
    machine=int.from_bytes(data[offset+4:offset+6],'little')
    if machine==0x8664:return 'x86_64'
    if machine!=0xAA64:return 'other'
    sections=int.from_bytes(data[offset+6:offset+8],'little');optional=offset+24
    optional_size=int.from_bytes(data[offset+20:offset+22],'little')
    if int.from_bytes(data[optional:optional+2],'little')!=0x20b:return 'arm64'
    load_rva,load_size=(int.from_bytes(data[optional+112+10*8+i:optional+112+10*8+i+4],'little') for i in (0,4))
    for index in range(sections):
        header=optional+optional_size+40*index
        size,rva,raw_size,raw=(int.from_bytes(data[header+i:header+i+4],'little') for i in (8,12,16,20))
        if load_size>0xC8 and rva<=load_rva<rva+max(size,raw_size):
            chpe=raw+load_rva-rva+0xC8
            return 'arm64x' if int.from_bytes(data[chpe:chpe+8],'little') else 'arm64'
    return 'arm64'

def copy_game_fixes(built,stage,root):
    descriptor=json.loads((Path(root)/GAME_FIXES).read_text())
    if descriptor.get('schema')!='threshold-wine-xr/game-fixes-1':raise ValueError('Unknown game-fixes schema')
    for fix in descriptor['fixes']:
        if not TOKEN.fullmatch(fix['id']) or not fix['modules'] or not fix['apps']:raise ValueError('Invalid game fix')
        for module in fix['modules']:
            if not TOKEN.fullmatch(module):raise ValueError('Invalid game-fix module')
            for arch,expected in GAME_FIX_ARCHES.items():
                target=stage/'game-fixes'/fix['id']/arch/f'{module}.dll'
                copy_file(Path(built)/fix['id']/arch/target.name,target)
                if pe_arch(target)!=expected:raise ValueError(f'Expected the {arch} build of {module}.dll for {fix["id"]}')
    copy_file(Path(root)/GAME_FIXES,stage/'game-fixes/game-fixes.json')

def archive_tree(root,target):
    validate_tree(root)
    def normalize(info):
        info.uid=info.gid=0;info.uname=info.gname='';info.mtime=0
        info.mode=0o755 if info.isdir() or info.mode&0o111 else 0o644
        return info
    with tarfile.open(target,'w:xz') as archive:
        archive.add(root,arcname=COMPONENT,filter=normalize)

def make_manifest(version,commit,workflow_run,entries):
    if not TOKEN.fullmatch(version) or version in ('.','..') or not re.fullmatch('[0-9a-f]{40}',commit):
        raise ValueError('Invalid release identity')
    if not re.fullmatch(r'https://github\.com/NikNakk/threshold-wine-xr/actions/runs/[0-9]+',workflow_run):
        raise ValueError('Wrong workflow provenance')
    if len(entries)!=len(PLATFORMS) or {e['platform'] for e in entries}!=set(PLATFORMS):
        raise ValueError('Every bridge half must come from the same release')
    for entry in entries:
        if entry['name']!=f"{COMPONENT}-{version}-{entry['platform']}.tar.xz" or entry['role']!=PLATFORMS[entry['platform']]:
            raise ValueError('Unexpected archive identity')
    inputs=json.loads((Path(__file__).parent/'inputs.json').read_text())
    return dict(schema='threshold-xr/release-1',component=COMPONENT,repository=REPOSITORY,
        version=version,commit=commit,built=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        workflow_run=workflow_run,provides={'integration':'windows-steam',**{k+'_revision':v['revision'] for k,v in inputs.items()}},artifacts=entries)

LAYER_FILES=('libVkLayer_txr_metal_interop.dylib','VkLayer_txr_metal_interop.json')

def copy_layer(build,stage,platform):
    # The Vulkan Metal interop layer for runners with an unmodified Wine
    # (docs/vulkan-runner-independent.md). It needs only the system's frameworks.
    arch,unix=UNIX_ARCHES[platform]
    for name in LAYER_FILES:copy_file(Path(build)/unix/name,stage/'vulkan-layer'/name)
    layer=stage/'vulkan-layer'/LAYER_FILES[0]
    if subprocess.check_output(['lipo','-archs',str(layer)],text=True).strip()!=arch:
        raise ValueError('Vulkan layer must be '+arch)
    for row in subprocess.check_output(['otool','-L',str(layer)],text=True).splitlines()[2:]:
        dependency=row.strip().split(' (compatibility')[0]
        if not dependency.startswith(('/usr/lib/','/System/Library/')):
            raise ValueError('Unexpected Vulkan layer dependency: '+dependency)
    subprocess.run(['codesign','--force','--sign','-',str(layer)],check=True)

def package(build,native_loader,native_loader_arm64,windows_loader,game_fixes,source_archives,version,commit,workflow_run,output):
    root=Path(__file__).resolve().parents[1]
    if not TOKEN.fullmatch(version):raise ValueError('Invalid version')
    if subprocess.check_output(['git','rev-parse','HEAD'],cwd=root,text=True).strip()!=commit:
        raise ValueError('Source commit does not match this checkout')
    output=Path(output)
    output.mkdir(parents=True,exist_ok=False)
    entries=[]
    for platform,role in PLATFORMS.items():
        with tempfile.TemporaryDirectory(prefix='bridge-release-') as temporary:
            stage=Path(temporary)/COMPONENT;stage.mkdir()
            if platform=='macos-x86_64':
                copy_file(Path(build)/'wow64/x86_64-unix/wineopenxr.so',stage/'x86_64-unix/wineopenxr.so')
                copy_file(native_loader,stage/'lib/libopenxr_loader.dylib')
                for folder in ('scripts','tools'):
                    for path in (root/folder).glob('*'):
                        if path.is_file() and path.suffix in ('.zsh','.py'):copy_file(path,stage/folder/path.name)
                relocate_native(stage)
                copy_layer(build,stage,platform)
            elif platform=='macos-arm64':
                copy_file(Path(build)/'wow64/aarch64-unix/wineopenxr.so',stage/'aarch64-unix/wineopenxr.so')
                copy_file(native_loader_arm64,stage/'lib/libopenxr_loader.dylib')
                relocate_native(stage,platform)
                copy_layer(build,stage,platform)
            else:
                for source in ('i386-windows/wineopenxr.dll','openxr_loader.dll'):
                    binary=stage/'i386-windows'/Path(source).name
                    copy_file(Path(build)/'wow64'/source,binary)
                    if 'PE32 executable' not in subprocess.check_output(['file',str(binary)],text=True):
                        raise ValueError('Expected Win32 binary')
                    imports=subprocess.check_output(['i686-w64-mingw32-objdump','-p',str(binary)],text=True)
                    if re.search(r'DLL Name:\s*lib(gcc|stdc\+\+|winpthread)',imports,re.I):
                        raise ValueError('Unbundled Win32 MinGW runtime')
                for name in ('wineopenxr.dll',):
                    copy_file(Path(build)/'x86_64-windows'/name,stage/'x86_64-windows'/name)
                copy_file(Path(build)/'offscreen_unity_window.exe',stage/'offscreen_unity_window.exe')
                copy_file(windows_loader,stage/'openxr_loader.dll')
                # The UEVR injector and the exit guard it loads into the game (docs/uevr.md).
                uevr=[stage/'uevr'/name for name in UEVR_FILES]
                for path in uevr:copy_file(Path(build)/'uevr'/path.name,path)
                copy_game_fixes(game_fixes,stage,root)
                for path in [stage/'x86_64-windows/wineopenxr.dll',stage/'openxr_loader.dll',stage/'offscreen_unity_window.exe',*uevr]:
                    if 'PE32+ executable' not in subprocess.check_output(['file',str(path)],text=True):
                        raise ValueError('Expected Win64 binary')
                    imports=subprocess.check_output(['x86_64-w64-mingw32-objdump','-p',str(path)],text=True)
                    for library in re.findall(r'DLL Name:\s*(\S+)',imports):
                        if library.lower().startswith(('libgcc','libstdc++','libwinpthread')):
                            raise ValueError('Unbundled MinGW runtime dependency: '+library)
            for name in ('LICENSE','NOTICE.md','README.md'):copy_file(root/name,stage/name)
            for path in (root/'LICENSES').glob('*'):copy_file(path,stage/'LICENSES'/path.name)
            inputs_root=Path(source_archives).parent/'inputs'
            for checkout in inputs_root.iterdir():
                for path in checkout.rglob('*'):
                    relative=path.relative_to(checkout)
                    if '.git' not in relative.parts and path.is_file() and path.name.upper().startswith(('LICENSE','COPYING','NOTICE','AUTHORS')):
                        copy_file(path,stage/'LICENSES/dependencies'/checkout.name/relative)
            copy_file(root/'release/inputs.json',stage/'build-inputs.json')
            name=f'{COMPONENT}-{version}-{platform}.tar.xz'
            archive_tree(stage,output/name)
            entries.append(dict(name=name,platform=platform,role=role,sha256=digest(output/name),size=(output/name).stat().st_size))
    # Source and build recipe accompany binaries; development caches/SDKs never do.
    subprocess.run(['git','archive','--format=tar.gz','--prefix='+COMPONENT+'/', '-o',str(output.resolve()/f'{COMPONENT}-{version}-source.tar.gz'),commit],cwd=root,check=True)
    for path in Path(source_archives).glob('*-source.tar.gz'):copy_file(path,output/path.name)
    required={f"{name}-{value['revision']}-source.tar.gz" for name,value in json.loads((root/'release/inputs.json').read_text()).items()}
    if not required.issubset({p.name for p in output.iterdir()}):raise ValueError('Missing corresponding dependency source')
    manifest=make_manifest(version,commit,workflow_run,entries)
    (output/'threshold-release.json').write_text(json.dumps(manifest,indent=2)+'\n')
    (output/'SHA256SUMS').write_text(''.join(digest(p)+'  '+p.name+'\n' for p in sorted(output.iterdir()) if p.is_file()))
    return manifest

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for name in ('build','native-loader','native-loader-arm64','windows-loader','game-fixes','source-archives','version','commit','workflow-run','output'):parser.add_argument('--'+name,required=True)
    package(**vars(parser.parse_args()))
