# Copyright 2026 Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
import importlib.util
import subprocess
import sys
from pathlib import Path
import tempfile
import unittest
ROOT=Path(__file__).resolve().parents[2]
spec=importlib.util.spec_from_file_location('link_stub',ROOT/'release/link_stub.py')
link_stub=importlib.util.module_from_spec(spec);spec.loader.exec_module(link_stub)
spec=importlib.util.spec_from_file_location('release_package',ROOT/'release/package.py')
package=importlib.util.module_from_spec(spec);spec.loader.exec_module(package)

class Release(unittest.TestCase):
    def test_public_payload_rejects_steam_wine_and_symlink_escape(self):
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary)
            for name in ['lsteamclient.dll','steam.exe','ntdll.so']:
                path=root/name;path.write_bytes(b'private')
                with self.assertRaises(ValueError):package.validate_tree(root)
                path.unlink()
            (root/'escape').symlink_to('/etc/passwd')
            with self.assertRaises(ValueError):package.validate_tree(root)

    def test_game_fixes_ship_both_architectures_with_their_descriptor(self):
        def pe(path,arch):
            # A PE32+ header, one section and a load config whose CHPE pointer marks ARM64X.
            path.parent.mkdir(parents=True,exist_ok=True)
            data=bytearray(0x400);put=lambda at,value,size:data.__setitem__(slice(at,at+size),value.to_bytes(size,'little'))
            data[:2]=b'MZ';put(0x3c,0x40,4);data[0x40:0x44]=b'PE\0\0'
            put(0x44,0x8664 if arch=='x86_64' else 0xAA64,2);put(0x46,1,2);put(0x54,240,2)
            optional=0x58;put(optional,0x20b,2);put(optional+112+80,0x1000,4);put(optional+112+84,0x140,4)
            section=optional+240;put(section+8,0x200,4);put(section+12,0x1000,4);put(section+16,0x200,4);put(section+20,0x200,4)
            put(0x200+0xC8,0x180001000 if arch=='arm64x' else 0,8)
            path.write_bytes(bytes(data))
        with tempfile.TemporaryDirectory() as temporary:
            built,stage=Path(temporary)/'built',Path(temporary)/'stage'
            pe(built/'earth-vr-wininet/x86_64-windows/wininet.dll','x86_64')
            pe(built/'earth-vr-wininet/aarch64-windows/wininet.dll','arm64x')
            package.copy_game_fixes(built,stage,ROOT)
            self.assertEqual(sorted(str(p.relative_to(stage)) for p in stage.rglob('*') if p.is_file()),
                ['game-fixes/earth-vr-wininet/aarch64-windows/wininet.dll','game-fixes/earth-vr-wininet/x86_64-windows/wininet.dll',
                 'game-fixes/game-fixes.json'])
            package.validate_tree(stage)
            # An x86_64 DLL in the arm64 slot breaks Wine's own arm64 callers on FEX runners,
            # and a pure ARM64 one cannot serve the x64 game.
            for wrong in ('x86_64','arm64'):
                pe(built/'earth-vr-wininet/aarch64-windows/wininet.dll',wrong)
                with self.assertRaises(ValueError):package.copy_game_fixes(built,Path(temporary)/wrong,ROOT)

    def entries(self):
        return [dict(name=f'threshold-wine-xr-test-{platform}.tar.xz',platform=platform,role=role,sha256='a'*64,size=1)
            for platform,role in package.PLATFORMS.items()]

    def test_manifest_requires_both_halves_and_own_provenance(self):
        url='https://github.com/NikNakk/threshold-wine-xr/actions/runs/1'
        result=package.make_manifest('test','a'*40,url,self.entries())
        self.assertEqual(result['provides']['integration'],'windows-steam')
        with self.assertRaises(ValueError):package.make_manifest('test','a'*40,url,self.entries()[:1])
        # The FEX runners' arm64 native half comes from the same release as the others.
        self.assertEqual({e['platform'] for e in result['artifacts']},{'macos-x86_64','macos-arm64','windows-x86_64'})
        with self.assertRaises(ValueError):
            package.make_manifest('test','a'*40,url,[e for e in self.entries() if e['platform']!='macos-arm64'])
        with self.assertRaises(ValueError):package.make_manifest('test','a'*40,url.replace('threshold-wine-xr','macos-wine-xr'),self.entries())
        with self.assertRaises(ValueError):package.make_manifest('../escape','a'*40,url,self.entries())

    @unittest.skipUnless(sys.platform=='darwin','needs clang, otool and install_name_tool')
    def test_arm64_half_links_a_stub_ntdll_and_relocates_for_fex_runners(self):
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary)
            def dylib(path,arch,code,*extra):
                path.parent.mkdir(parents=True,exist_ok=True)
                subprocess.run(['clang','-arch',arch,'-dynamiclib','-x','c','-','-x','none','-o',str(path),*map(str,extra)],
                               input=code.encode(),check=True)
                return path
            # x86_64 ntdll.so from the SDK; its exports make the arm64 stub.
            sdk_ntdll=dylib(root/'sdk/ntdll.so','x86_64','int __wine_dbg_header(void){return 0;} int wine_data=1;',
                            '-Wl,-install_name,@rpath/ntdll.so')
            stub=link_stub.write_stub(sdk_ntdll,root/'stub/lib/wine/aarch64-unix/ntdll.so')
            self.assertEqual(subprocess.check_output(['lipo','-archs',str(stub)],text=True).strip(),'arm64')
            loader=dylib(root/'loader/libopenxr_loader.dylib','arm64','int xrNegotiate(void){return 0;}')
            stage=root/'stage'
            dylib(stage/'aarch64-unix/wineopenxr.so','arm64',
                  'extern int __wine_dbg_header(void); extern int xrNegotiate(void); int f(void){return __wine_dbg_header()+xrNegotiate();}',
                  stub,loader,'-Wl,-rpath,'+str(stub.parent))
            (stage/'lib').mkdir()
            (stage/'lib/libopenxr_loader.dylib').write_bytes(loader.read_bytes())
            package.relocate_native(stage,'macos-arm64')
            binary=stage/'aarch64-unix/wineopenxr.so'
            libraries=subprocess.check_output(['otool','-L',str(binary)],text=True)
            self.assertIn('@rpath/ntdll.so',libraries)
            self.assertIn('@rpath/libopenxr_loader.dylib',libraries)
            commands=subprocess.check_output(['otool','-l',str(binary)],text=True).split('\n',1)[1]
            self.assertIn('@loader_path/../../lib/wine/aarch64-unix',commands)
            self.assertNotIn(str(root),commands)
            # An arm64 module in the x86_64 slot is refused.
            (stage/'x86_64-unix').mkdir()
            (stage/'x86_64-unix/wineopenxr.so').write_bytes(binary.read_bytes())
            with self.assertRaisesRegex(ValueError,'x86_64'):package.relocate_native(stage)

    @unittest.skipUnless(sys.platform=='darwin','needs clang, otool and codesign')
    def test_vulkan_layer_ships_per_architecture_with_system_dependencies_only(self):
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary)
            def layer(arch,*extra):
                build=root/('build-'+arch)
                (build/'aarch64-unix').mkdir(parents=True,exist_ok=True); (build/'x86_64-unix').mkdir(exist_ok=True)
                unix='aarch64-unix' if arch=='arm64' else 'x86_64-unix'
                subprocess.run(['clang','-arch',arch,'-dynamiclib','-x','c','-','-x','none','-o',
                                str(build/unix/package.LAYER_FILES[0]),*extra],input=b'int f(void){return 0;}',check=True)
                (build/unix/package.LAYER_FILES[1]).write_text('{}')
                return build
            build=layer('arm64')
            package.copy_layer(build,root/'arm64',"macos-arm64")
            self.assertTrue((root/'arm64/vulkan-layer'/package.LAYER_FILES[1]).is_file())
            # The wrong architecture, or a library outside the system, is refused.
            with self.assertRaises(ValueError):package.copy_layer(build,root/'x86',"macos-x86_64")
            other=root/'libother.dylib'
            subprocess.run(['clang','-arch','x86_64','-dynamiclib','-x','c','-','-o',str(other)],input=b'int g(void){return 0;}',check=True)
            build=layer('x86_64',str(other))
            with self.assertRaisesRegex(ValueError,'dependency'):package.copy_layer(build,root/'x86b',"macos-x86_64")
